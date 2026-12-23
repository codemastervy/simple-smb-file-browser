import Foundation

/// One live connection to one SMB share.
///
/// Every method translates thrown errors into `BrowseFailure`, so callers never
/// see a raw `POSIXError` and the UI always has a sentence to show. The client
/// is created through an injected factory, which is what makes the failure
/// paths (auth rejected, host unreachable, timeout) testable without a server.
actor SMBService {
    /// Default per-operation timeout. AMSMB2's own default is considerably
    /// longer, which makes an unreachable host feel like a hang.
    static let defaultTimeout: TimeInterval = 15

    let profile: ServerProfile

    private let factory: any SMBClientFactory
    private let timeout: TimeInterval
    private var password: String?
    private var client: (any SMBClient)?
    /// The connection being set up, so callers that arrive together share it.
    private var connecting: Task<any SMBClient, any Error>?
    /// Bumped by `disconnect()`. A connection that finishes afterwards is stale.
    private var generation = 0

    init(
        profile: ServerProfile,
        password: String?,
        factory: any SMBClientFactory = AMSMB2ClientFactory(),
        timeout: TimeInterval = SMBService.defaultTimeout
    ) {
        self.profile = profile
        self.password = password
        self.factory = factory
        self.timeout = timeout
    }

    var isConnected: Bool { client != nil }

    /// Replaces the password used for subsequent connections, e.g. after the
    /// user corrects it in the failure modal.
    func updatePassword(_ newPassword: String?) {
        password = newPassword
    }

    // MARK: - Connection lifecycle

    func connect() async throws {
        if client != nil { return }
        if let error = profile.validationError {
            throw BrowseFailure(
                kind: .invalidConfiguration, target: profile.host, underlyingDescription: error
            )
        }
        if password == nil, !profile.saveCredentials, !profile.username.isEmpty {
            throw BrowseFailure(kind: .passwordRequired, target: profile.host)
        }

        // Actors are re-entrant: the launch connect and the first listing arrive
        // together, and each used to open its own session and leak one.
        let task: Task<any SMBClient, any Error>
        if let connecting {
            task = connecting
        } else {
            let (factory, profile, password, timeout) = (factory, profile, password, timeout)
            task = Task {
                let newClient = try factory.makeClient(for: profile, password: password, timeout: timeout)
                try await newClient.connect()
                return newClient
            }
            connecting = task
        }

        let started = generation
        do {
            let newClient = try await task.value
            guard started == generation else {
                await newClient.disconnect()
                throw BrowseFailure(kind: .cancelled, target: profile.host)
            }
            client = newClient
            connecting = nil
        } catch {
            if started == generation { connecting = nil }
            throw BrowseFailure(error: error, target: profile.host)
        }
    }

    func disconnect() async {
        generation += 1
        connecting = nil
        guard let client else { return }
        self.client = nil
        await client.disconnect()
    }

    /// Drops the connection and establishes a fresh one.
    func reconnect() async throws {
        await disconnect()
        try await connect()
    }

    // MARK: - Browsing

    func listShares() async throws -> [String] {
        try await withClient(retrying: true) { try await $0.listShares() }
    }

    /// Lists the server's shares without opening one, so a share can be picked
    /// before its name is known. AMSMB2 uses the server's IPC$ share for this.
    func discoverShares() async throws -> [String] {
        guard profile.smbURL != nil else {
            throw BrowseFailure(kind: .invalidConfiguration, target: profile.host)
        }
        do {
            let probe = try factory.makeClient(for: profile, password: password, timeout: timeout)
            return try await probe.listShares()
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
            throw BrowseFailure(error: error, target: profile.host)
        }
    }

    func listDirectory(at path: String, recursive: Bool = false) async throws -> [FileItem] {
        try await withClient(retrying: true) { try await $0.listDirectory(at: path, recursive: recursive) }
    }

    func attributes(at path: String) async throws -> FileItem {
        try await withClient(retrying: true) { try await $0.attributes(at: path) }
    }

    // MARK: - Mutations

    func createDirectory(at path: String) async throws {
        try await withClient { try await $0.createDirectory(at: path) }
    }

    /// Deletes a file or directory, choosing the right call for the item type.
    func delete(_ item: FileItem) async throws {
        try await withClient {
            if item.isDirectory {
                try await $0.removeDirectory(at: item.path, recursive: true)
            } else {
                try await $0.removeFile(at: item.path)
            }
        }
    }

    /// Renames within the same directory. SMB has no distinct rename call —
    /// it is a move to a sibling path.
    func rename(_ item: FileItem, to newName: String) async throws {
        let parent = BrowsePath.parent(of: item.path) ?? BrowsePath.smbRoot
        let destination = BrowsePath.appending(newName, to: parent)
        try await move(from: item.path, to: destination)
    }

    func move(from source: String, to destination: String) async throws {
        try await withClient { try await $0.move(from: source, to: destination) }
    }

    func copy(
        from source: String,
        to destination: String,
        recursive: Bool = true,
        progress: TransferProgress? = nil
    ) async throws {
        try await withClient {
            try await $0.copy(from: source, to: destination, recursive: recursive, progress: progress)
        }
    }

    // MARK: - Transfers

    func upload(from localURL: URL, to path: String, progress: TransferProgress? = nil) async throws {
        try await withClient { try await $0.upload(from: localURL, to: path, progress: progress) }
    }

    func download(from path: String, to localURL: URL, progress: TransferProgress? = nil) async throws {
        try await withClient { try await $0.download(from: path, to: localURL, progress: progress) }
    }

    /// Streaming read for previews. Connects first if needed; the stream itself
    /// surfaces raw errors, since a partially consumed stream has no single
    /// failure point to translate.
    func readStream(at path: String) async throws -> AsyncThrowingStream<Data, any Error> {
        try await connect()
        guard let client else {
            throw BrowseFailure(kind: .other, target: profile.host)
        }
        return client.readStream(at: path)
    }

    // MARK: - Plumbing

    /// Runs `body` against a connected client, connecting on demand.
    ///
    /// A server that restarts or a laptop that sleeps leaves a dead session
    /// behind. It is dropped so the next call reconnects, and read-only calls
    /// (`retrying`) reconnect and try again straight away. Changes are never
    /// repeated: the first attempt may have worked before the link dropped.
    private func withClient<T>(
        retrying: Bool = false,
        _ body: (any SMBClient) async throws -> T
    ) async throws -> T {
        try await connect()
        guard let client else {
            throw BrowseFailure(kind: .other, target: profile.host)
        }
        do {
            return try await body(client)
        } catch {
            guard BrowseFailure.isConnectionLoss(error) else {
                throw BrowseFailure(operationError: error, target: profile.host)
            }
            await discard(client)
            guard retrying else {
                throw BrowseFailure(operationError: error, target: profile.host)
            }
        }

        try await connect()
        guard let fresh = self.client else {
            throw BrowseFailure(kind: .connectionLost, target: profile.host)
        }
        do {
            return try await body(fresh)
        } catch {
            if BrowseFailure.isConnectionLoss(error) { await discard(fresh) }
            throw BrowseFailure(operationError: error, target: profile.host)
        }
    }

    /// Forgets `dead`, unless another call has already replaced it.
    private func discard(_ dead: any SMBClient) async {
        if let client, client as AnyObject === dead as AnyObject { self.client = nil }
        await dead.disconnect()
    }
}
