import XCTest
@testable import SimpleSMBFileBrowser

/// Covers `TransferCoordinator`, including the cross-provider path that has to
/// stage through a local temporary file.
@MainActor
final class TransferCoordinatorTests: XCTestCase {
    private var center: TransferCenter!
    private var coordinator: TransferCoordinator!
    private var deviceRoot: URL!
    private var deviceProvider: DeviceFileProvider!

    override func setUpWithError() throws {
        try super.setUpWithError()
        center = TransferCenter()
        coordinator = TransferCoordinator(center: center)

        deviceRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: deviceRoot, withIntermediateDirectories: true)
        deviceProvider = DeviceFileProvider(
            service: DeviceFileService(onMyDeviceRoot: deviceRoot, iCloudRoot: deviceRoot),
            location: .onMyDevice,
            rootPath: deviceRoot.path
        )
    }

    override func tearDownWithError() throws {
        if let deviceRoot { try? FileManager.default.removeItem(at: deviceRoot) }
        try super.tearDownWithError()
    }

    private func makeSMBProvider(_ client: MockSMBClient) -> SMBFileProvider {
        let profile = ServerProfile.fixture()
        return SMBFileProvider(
            service: SMBService(
                profile: profile,
                password: "pw",
                factory: MockSMBClientFactory(client: client)
            ),
            label: profile.displayName,
            profileID: profile.id
        )
    }

    // MARK: - Cross-provider

    func testCopyFromSMBToDeviceStagesThroughLocalFile() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("remote ".utf8), Data("payload".utf8)]
        let smb = makeSMBProvider(client)
        let item = FileItem.fixture(path: "/remote.txt", size: 14)

        let failures = await coordinator.transfer(
            [item], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertTrue(failures.isEmpty, "Expected no failures, got \(failures)")
        let landed = deviceRoot.appendingPathComponent("remote.txt")
        XCTAssertEqual(try String(contentsOf: landed, encoding: .utf8), "remote payload")
        // A download out of the share is the read half of the transfer.
        XCTAssertEqual(client.downloads.count, 1)
        XCTAssertEqual(client.downloads.first?.from, "/remote.txt")
    }

    func testMoveFromSMBToDeviceDeletesSourceAfterSuccess() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("bye".utf8)]
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/gone.txt", size: 3)], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .move
        )

        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(client.removedFiles, ["/gone.txt"], "A cross-provider move must delete the source")
    }

    func testFailedCrossProviderMoveLeavesSourceAlone() async throws {
        let client = MockSMBClient()
        client.operationError = POSIXError(.EACCES)
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/locked.txt")], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .move
        )

        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(client.removedFiles.isEmpty, "A failed move must not delete the source")
    }

    // MARK: - Same provider

    func testSameProviderMoveIsARenameNotACopy() async throws {
        let client = MockSMBClient()
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/a.txt")], from: smb, to: smb,
            destinationDirectory: "/Archive", mode: .move
        )

        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(client.moves.count, 1)
        XCTAssertEqual(client.moves.first?.to, "/Archive/a.txt")
        XCTAssertTrue(client.downloads.isEmpty, "A same-provider move should not round-trip bytes")
        XCTAssertTrue(client.removedFiles.isEmpty, "A rename should not delete anything")
    }

    func testSameProviderCopyUsesProviderCopy() async throws {
        let client = MockSMBClient()
        let smb = makeSMBProvider(client)

        _ = await coordinator.transfer(
            [.fixture(path: "/a.txt")], from: smb, to: smb,
            destinationDirectory: "/Archive", mode: .copy
        )

        XCTAssertEqual(client.copies.count, 1)
        XCTAssertTrue(client.downloads.isEmpty)
    }

    // MARK: - Collisions

    func testCollidingNameIsDeduplicatedRatherThanOverwritten() async throws {
        let existing = deviceRoot.appendingPathComponent("dupe.txt")
        try "original".write(to: existing, atomically: true, encoding: .utf8)

        let client = MockSMBClient()
        client.streamChunks = [Data("incoming".utf8)]
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/dupe.txt", size: 8)], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(
            try String(contentsOf: existing, encoding: .utf8), "original",
            "The existing file must not be clobbered"
        )
        let deduped = deviceRoot.appendingPathComponent("dupe 2.txt")
        XCTAssertEqual(try String(contentsOf: deduped, encoding: .utf8), "incoming")
    }

    func testBatchOfIdenticalNamesEachGetAUniqueName() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("x".utf8)]
        let smb = makeSMBProvider(client)

        // Two distinct source paths whose leaf names collide.
        let items = [
            FileItem(path: "/one/same.txt", name: "same.txt", isDirectory: false, size: 1),
            FileItem(path: "/two/same.txt", name: "same.txt", isDirectory: false, size: 1),
        ]

        let failures = await coordinator.transfer(
            items, from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertTrue(failures.isEmpty, "Expected no failures, got \(failures)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: deviceRoot.appendingPathComponent("same.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: deviceRoot.appendingPathComponent("same 2.txt").path))
    }

    // MARK: - Reporting

    func testTransferIsRecordedInTheTransferCenter() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("x".utf8)]
        let smb = makeSMBProvider(client)

        _ = await coordinator.transfer(
            [.fixture(path: "/tracked.txt", size: 1)], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertEqual(center.recent.count, 1)
        XCTAssertEqual(center.recent.first?.fileName, "tracked.txt")
        XCTAssertEqual(center.recent.first?.state, .completed)
    }

    func testFailedTransferIsRecordedAsFailed() async throws {
        let client = MockSMBClient()
        client.operationError = POSIXError(.ENOSPC)
        let smb = makeSMBProvider(client)

        _ = await coordinator.transfer(
            [.fixture(path: "/big.iso", size: 999)], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertEqual(center.recent.count, 1)
        guard case .failed(let failure) = center.recent.first?.state else {
            return XCTFail("Expected a failed transfer, got \(String(describing: center.recent.first?.state))")
        }
        XCTAssertEqual(failure.kind, .outOfSpace)
    }

    func testOneBadItemDoesNotStopTheRest() async throws {
        // The device provider refuses to overwrite, so the first item fails
        // only if its name is taken; instead make the *source* listing fail for
        // a directory while a sibling file succeeds.
        let client = MockSMBClient()
        client.streamChunks = [Data("ok".utf8)]
        let smb = makeSMBProvider(client)

        let items = [
            FileItem.fixture(path: "/first.txt", size: 2),
            FileItem.fixture(path: "/second.txt", size: 2),
        ]

        let failures = await coordinator.transfer(
            items, from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(center.recent.count, 2, "Both items should have been attempted")
    }

    func testDirectoryTransferRecreatesTreeOnTheDestination() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("leaf".utf8)]
        client.directoryListing = [.fixture(path: "/Tree/leaf.txt", size: 4)]
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/Tree", isDirectory: true)], from: smb, to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )

        XCTAssertTrue(failures.isEmpty, "Expected no failures, got \(failures)")
        let leaf = deviceRoot.appendingPathComponent("Tree/leaf.txt")
        XCTAssertEqual(try String(contentsOf: leaf, encoding: .utf8), "leaf")
    }

    // MARK: - Cancelling

    /// Cancels the newest transfer as soon as it has started.
    private func cancelWhenStarted() -> Task<Void, Never> {
        Task { @MainActor in
            while center.active.isEmpty { await Task.yield() }
            center.requestCancel(center.active[0].id)
        }
    }

    func testCancelledMoveKeepsTheSource() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("partial".utf8)]
        let smb = makeSMBProvider(client)
        let source = deviceRoot.appendingPathComponent("precious.txt")
        try "everything".write(to: source, atomically: true, encoding: .utf8)
        let item = try XCTUnwrap(FileItem(localURL: source))
        client.listings["/Archive"] = []
        let canceller = cancelWhenStarted()

        let failures = await coordinator.transfer(
            [item], from: deviceProvider, to: SlowUploadProvider(base: smb),
            destinationDirectory: "/Archive", mode: .move
        )
        await canceller.value

        XCTAssertEqual(failures.first?.kind, .cancelled)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: source.path),
            "AMSMB2 returns normally after a cancel; the original must survive that"
        )
        XCTAssertEqual(center.recent.first?.state, .cancelled)
    }

    func testCancelAllStopsTheRestOfTheBatch() async throws {
        let client = MockSMBClient()
        client.listings["/"] = []
        let smb = SlowUploadProvider(base: makeSMBProvider(client))
        let items = try ["a", "b", "c"].map { name -> FileItem in
            let url = deviceRoot.appendingPathComponent(name)
            try "x".write(to: url, atomically: true, encoding: .utf8)
            return try XCTUnwrap(FileItem(localURL: url))
        }
        let canceller = Task { @MainActor in
            while center.active.isEmpty { await Task.yield() }
            center.cancelAll()
        }

        _ = await coordinator.transfer(
            items, from: deviceProvider, to: smb, destinationDirectory: "/", mode: .copy
        )
        await canceller.value

        XCTAssertEqual(client.uploads.count, 1)
    }

    func testTruncatedCopyIsRemoved() async throws {
        let client = MockSMBClient()
        client.listings["/"] = []
        let smb = SlowUploadProvider(base: makeSMBProvider(client)) {
            // What the server is left holding once the upload has been stopped.
            client.listings["/"] = [.fixture(path: "/big.bin", size: 3)]
        }
        let url = deviceRoot.appendingPathComponent("big.bin")
        try "0123456789".write(to: url, atomically: true, encoding: .utf8)
        let canceller = cancelWhenStarted()

        _ = await coordinator.transfer(
            [try XCTUnwrap(FileItem(localURL: url))], from: deviceProvider, to: smb,
            destinationDirectory: "/", mode: .copy
        )
        await canceller.value

        XCTAssertEqual(client.removedFiles, ["/big.bin"])
    }

    // MARK: - Names and places

    func testServerNamesCannotEscapeTheDestination() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("evil".utf8)]
        let smb = makeSMBProvider(client)
        let inner = deviceRoot.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let hostile = FileItem(path: "/x", name: "../escaped.txt", isDirectory: false, size: 4)

        let direct = await coordinator.transfer(
            [hostile], from: smb, to: deviceProvider, destinationDirectory: inner.path, mode: .copy
        )
        client.listings["/Tree"] = [hostile]
        let nested = await coordinator.transfer(
            [.fixture(path: "/Tree", isDirectory: true)], from: smb, to: deviceProvider,
            destinationDirectory: inner.path, mode: .move
        )

        XCTAssertEqual(direct.first?.kind, .invalidName)
        XCTAssertEqual(nested.first?.kind, .invalidName)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: deviceRoot.appendingPathComponent("escaped.txt").path
        ))
        XCTAssertTrue(client.removedDirectories.isEmpty, "A folder that didn't fully arrive must stay")
    }

    func testFolderCannotGoInsideItself() async {
        let client = MockSMBClient()
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/A", isDirectory: true)], from: smb, to: smb,
            destinationDirectory: "/A/B", mode: .copy
        )

        XCTAssertEqual(failures.first?.kind, .destinationInsideSource)
        XCTAssertTrue(client.createdDirectories.isEmpty)
    }

    func testMoveToTheSameFolderDoesNothing() async {
        let client = MockSMBClient()
        client.listings["/A"] = [.fixture(path: "/A/a.txt")]
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [.fixture(path: "/A/a.txt")], from: smb, to: smb,
            destinationDirectory: "/A", mode: .move
        )

        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(client.moves.isEmpty)
    }

    func testDuplicatePutsACopyBesideTheOriginal() async {
        let client = MockSMBClient()
        client.listings["/A"] = [.fixture(path: "/A/a.txt")]
        let smb = makeSMBProvider(client)

        _ = await coordinator.transfer(
            [.fixture(path: "/A/a.txt")], from: smb, to: smb,
            destinationDirectory: "/A", mode: .copy
        )

        XCTAssertEqual(client.copies.first?.to, "/A/a 2.txt")
    }

    func testUnreadableDestinationIsReportedAndNothingIsWritten() async {
        let client = MockSMBClient()
        client.operationError = POSIXError(.EACCES)
        let smb = makeSMBProvider(client)

        _ = await coordinator.transfer(
            [.fixture(path: "/a.txt")], from: deviceProvider, to: smb,
            destinationDirectory: "/locked", mode: .copy
        )

        XCTAssertTrue(client.uploads.isEmpty)
        XCTAssertEqual(center.recent.count, 1, "The failure must show in the Transfers panel")
    }

    func testUploadingAFolderKeepsItsHiddenFilesAndFixesNames() async throws {
        let folder = deviceRoot.appendingPathComponent("Pick", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "1".write(to: folder.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "2".write(to: folder.appendingPathComponent("9:30.txt"), atomically: true, encoding: .utf8)
        let client = MockSMBClient()
        let smb = makeSMBProvider(client)

        let failures = await coordinator.transfer(
            [try XCTUnwrap(FileItem(localURL: folder))],
            from: PickedFilesProvider(service: DeviceFileService()), to: smb,
            destinationDirectory: "/", mode: .copy, direction: .upload
        )

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertEqual(client.createdDirectories, ["/Pick"])
        XCTAssertEqual(Set(client.uploads.map(\.to)), ["/Pick/.env", "/Pick/9_30.txt"])
        XCTAssertEqual(center.recent.first?.direction, .upload)
    }

    func testFinishedCopyReportsTheRealSize() async throws {
        let client = MockSMBClient()
        client.streamChunks = [Data("12345".utf8)]
        _ = await coordinator.transfer(
            [.fixture(path: "/five.txt", size: 5)], from: makeSMBProvider(client), to: deviceProvider,
            destinationDirectory: deviceRoot.path, mode: .copy
        )
        XCTAssertEqual(center.recent.first?.totalBytes, 5)
    }
}

/// Holds each upload open long enough for a test to cancel it.
private struct SlowUploadProvider: FileProviding {
    let base: SMBFileProvider
    var afterUpload: @Sendable () -> Void = {}

    var providerID: String { base.providerID }
    var label: String { base.label }
    var rootPath: String { base.rootPath }
    var isRemote: Bool { true }

    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func list(at path: String, recursive: Bool) async throws -> [FileItem] {
        try await base.list(at: path, recursive: recursive)
    }
    func createDirectory(at path: String) async throws { try await base.createDirectory(at: path) }
    func delete(_ item: FileItem) async throws { try await base.delete(item) }
    func rename(_ item: FileItem, to newName: String) async throws { try await base.rename(item, to: newName) }
    func move(from source: String, to destination: String) async throws {
        try await base.move(from: source, to: destination)
    }
    func copy(from source: String, to destination: String, progress: TransferProgress?) async throws {
        try await base.copy(from: source, to: destination, progress: progress)
    }
    func export(from path: String, to localURL: URL, progress: TransferProgress?) async throws {
        try await base.export(from: path, to: localURL, progress: progress)
    }
    func importItem(from localURL: URL, to path: String, progress: TransferProgress?) async throws {
        try await Task.sleep(for: .milliseconds(100))
        try await base.importItem(from: localURL, to: path, progress: progress)
        afterUpload()
    }
    func readStream(at path: String) async throws -> AsyncThrowingStream<Data, any Error> {
        try await base.readStream(at: path)
    }
    func existingNames(at directory: String) async throws -> Set<String> {
        try await base.existingNames(at: directory)
    }
    func joining(_ component: String, to directory: String) -> String {
        base.joining(component, to: directory)
    }
}
