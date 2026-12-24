import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Root application state: stores, live connections, pane routing, and modals.
@MainActor
@Observable
final class AppModel {
    let preferences: AppPreferences
    let servers: ServerStore
    let transfers: TransferCenter
    let transferCoordinator: TransferCoordinator
    let preview: PreviewCoordinator
    private let deviceFiles: DeviceFileService
    private let clientFactory: any SMBClientFactory

    /// Connection status per server, shown as the sidebar dot.
    private(set) var connectionStates: [UUID: ConnectionState] = [:]

    /// Collapsed on every launch by requirement, so this is intentionally not
    /// persisted to UserDefaults.
    var isDeviceFilesExpanded = false

    var selectedLocation: BrowserLocation?
    /// Second pane, used for side-by-side browsing on iPad and Mac.
    var secondaryLocation: BrowserLocation?
    var isDualPaneEnabled = false

    // Routing for sheets and the failure modal.
    var editingServer: ServerProfile?
    var isAddingServer = false
    var isShowingSettings = false
    var isShowingTransfers = false
    /// The failure currently presented full-screen, with the pane it came from.
    var presentedFailure: PresentedFailure?

    struct PresentedFailure: Identifiable {
        let id = UUID()
        let failure: BrowseFailure
        let serverID: UUID?
    }

    private var browsers: [String: FileBrowserViewModel] = [:]
    private var services: [UUID: SMBService] = [:]
    /// Passwords for servers that don't save theirs. Memory only, gone when the
    /// app closes.
    private var sessionPasswords: [UUID: String] = [:]

    // Defaults are nil rather than constructed inline: default-argument
    // expressions are evaluated in a nonisolated context, and these types are
    // main-actor isolated.
    init(
        preferences: AppPreferences? = nil,
        servers: ServerStore? = nil,
        deviceFiles: DeviceFileService = DeviceFileService(),
        clientFactory: any SMBClientFactory = AMSMB2ClientFactory()
    ) {
        let transfers = TransferCenter()
        self.preferences = preferences ?? AppPreferences()
        self.servers = servers ?? ServerStore()
        self.transfers = transfers
        self.transferCoordinator = TransferCoordinator(center: transfers)
        self.preview = PreviewCoordinator(center: transfers)
        self.deviceFiles = deviceFiles
        self.clientFactory = clientFactory
    }

    // MARK: - Launch

    /// Auto-connects to the saved default server, silently, so the app opens
    /// straight into the browser rather than an onboarding screen.
    func performLaunchConnect() async {
        TemporaryFiles.removeLeftovers()
        guard let profile = servers.launchServer else { return }
        selectedLocation = .server(profile.id)
        await connect(to: profile.id)
    }

    var hasNoServers: Bool { servers.isEmpty }

    // MARK: - Connections

    func connectionState(for id: UUID) -> ConnectionState {
        connectionStates[id] ?? .disconnected
    }

    func connect(to id: UUID) async {
        guard let profile = servers.profile(id: id) else { return }
        connectionStates[id] = .connecting

        let service = service(for: profile)
        do {
            try await service.connect()
            connectionStates[id] = .connected
        } catch {
            let failure = BrowseFailure(error: error, target: profile.host)
            connectionStates[id] = .failed(failure)
            presentedFailure = PresentedFailure(failure: failure, serverID: id)
        }
    }

    func disconnect(from id: UUID) async {
        if let service = services[id] {
            await service.disconnect()
        }
        connectionStates[id] = .disconnected
    }

    /// Retries a failed connection and reloads the pane showing it.
    func retryConnection(for id: UUID?) async {
        presentedFailure = nil
        guard let id else {
            if let location = selectedLocation {
                await browser(for: location)?.retry()
            }
            return
        }
        await services[id]?.disconnect()
        services[id] = nil
        browsers[BrowserLocation.server(id).id] = nil
        await connect(to: id)
        if connectionStates[id]?.isConnected == true {
            await browser(for: .server(id))?.load()
        }
    }

    /// The saved password, or the one typed earlier in this session.
    func password(for profile: ServerProfile) -> String? {
        servers.password(for: profile) ?? sessionPasswords[profile.id]
    }

    private func service(for profile: ServerProfile) -> SMBService {
        if let existing = services[profile.id] { return existing }
        let service = SMBService(
            profile: profile,
            password: password(for: profile),
            factory: clientFactory
        )
        services[profile.id] = service
        return service
    }

    // MARK: - Browsers

    /// The view model for a location, created on demand and cached so a pane
    /// keeps its path and selection while the user switches around.
    func browser(for location: BrowserLocation) -> FileBrowserViewModel? {
        if let existing = browsers[location.id] { return existing }
        guard let provider = makeProvider(for: location) else { return nil }
        let model = FileBrowserViewModel(
            provider: provider, location: location, preferences: preferences
        )
        browsers[location.id] = model
        return model
    }

    private func makeProvider(for location: BrowserLocation) -> (any FileProviding)? {
        switch location {
        case .server(let id):
            guard let profile = servers.profile(id: id) else { return nil }
            return SMBFileProvider(
                service: service(for: profile),
                label: profile.displayName,
                profileID: profile.id
            )
        case .device(let deviceLocation):
            return DeviceFileProvider(
                service: deviceFiles,
                location: deviceLocation,
                rootPath: deviceRootPath(for: deviceLocation)
            )
        }
    }

    /// Resolved eagerly and synchronously so the provider has a root before its
    /// first listing. iCloud falls back to the local root when unavailable,
    /// which the browser surfaces as an empty directory rather than a crash.
    private var cachedDeviceRoots: [DeviceLocation: String] = [:]

    private func deviceRootPath(for location: DeviceLocation) -> String {
        if let cached = cachedDeviceRoots[location] { return cached }
        let fileManager = FileManager.default
        let url: URL
        switch location {
        case .onMyDevice:
            url = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
        case .iCloudDrive:
            if let container = fileManager.url(forUbiquityContainerIdentifier: nil) {
                let documents = container.appendingPathComponent("Documents", isDirectory: true)
                try? fileManager.createDirectory(at: documents, withIntermediateDirectories: true)
                url = documents
            } else {
                url = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
                    ?? fileManager.temporaryDirectory
            }
        }
        cachedDeviceRoots[location] = url.path
        return url.path
    }

    var isICloudAvailable: Bool {
        FileManager.default.url(forUbiquityContainerIdentifier: nil) != nil
    }

    // MARK: - Server management

    /// `password` is always what the user typed. Whether it goes to the Keychain
    /// or stays in memory follows from the profile.
    func saveServer(_ profile: ServerProfile, password: String?, makeDefault: Bool) async {
        do {
            try servers.save(profile, password: password, makeDefault: makeDefault)
            sessionPasswords[profile.id] = profile.saveCredentials ? nil : password
            // Drop cached state so the next connect picks up new credentials.
            await services[profile.id]?.disconnect()
            services[profile.id] = nil
            browsers[BrowserLocation.server(profile.id).id] = nil
            connectionStates[profile.id] = .disconnected
            selectedLocation = .server(profile.id)
            await connect(to: profile.id)
        } catch {
            presentedFailure = PresentedFailure(
                failure: BrowseFailure(localError: error, target: profile.displayName),
                serverID: profile.id
            )
        }
    }

    func removeServer(id: UUID) async {
        do {
            try servers.remove(id: id)
        } catch {
            // The password is still in the Keychain, so keep the server listed
            // where removing it can be tried again.
            presentedFailure = PresentedFailure(
                failure: BrowseFailure(localError: error, target: servers.profile(id: id)?.displayName ?? ""),
                serverID: id
            )
            return
        }
        await disconnect(from: id)
        services[id] = nil
        sessionPasswords[id] = nil
        browsers[BrowserLocation.server(id).id] = nil
        connectionStates[id] = nil
        if selectedLocation?.serverID == id { selectedLocation = servers.launchServer.map { .server($0.id) } }
        if secondaryLocation?.serverID == id { secondaryLocation = nil }
    }

    // MARK: - Uploads

    /// Uploads files or folders picked from this device into `directory`.
    @discardableResult
    func upload(
        _ urls: [URL], to destination: any FileProviding, directory: String
    ) async -> [BrowseFailure] {
        // Picked items can be anywhere the user has granted access to, so this
        // source isn't tied to one of the sidebar's device locations.
        let source = PickedFilesProvider(service: deviceFiles)
        return await transferCoordinator.transfer(
            urls.compactMap(FileItem.init(localURL:)), from: source, to: destination,
            destinationDirectory: directory, mode: .copy, direction: .upload
        )
    }

    // MARK: - Download destination

    /// Where "Download" puts files: a Downloads folder inside the on-device
    /// location. A fixed, predictable destination rather than a save panel per
    /// file, so a batch download of twenty files asks nothing.
    func downloadDestination() -> (provider: any FileProviding, directory: String)? {
        guard let provider = makeProvider(for: .device(.onMyDevice)) else { return nil }
        let directory = provider.joining("Downloads", to: provider.rootPath)
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: directory), withIntermediateDirectories: true
        )
        return (provider, directory)
    }

    /// Resolves a provider by its `providerID`, used when a drop arrives and
    /// only the source pane's identifier travelled with it.
    func provider(withID id: String) -> (any FileProviding)? {
        if id.hasPrefix("smb:") {
            let raw = String(id.dropFirst("smb:".count))
            guard let uuid = UUID(uuidString: raw) else { return nil }
            return makeProvider(for: .server(uuid))
        }
        if id.hasPrefix("device:") {
            let raw = String(id.dropFirst("device:".count))
            guard let location = DeviceLocation(rawValue: raw) else { return nil }
            return makeProvider(for: .device(location))
        }
        return nil
    }

    // MARK: - Dual pane

    /// Side-by-side browsing is offered on iPad and Mac only; an iPhone has no
    /// room for two panes.
    var isDualPaneSupported: Bool {
        #if os(macOS)
        return true
        #else
        return UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    func openInSecondPane(_ location: BrowserLocation) {
        guard isDualPaneSupported else { return }
        secondaryLocation = location
        isDualPaneEnabled = true
        if let id = location.serverID, connectionState(for: id).isConnected == false {
            Task { await connect(to: id) }
        }
    }

    func closeSecondPane() {
        isDualPaneEnabled = false
        secondaryLocation = nil
    }

    // MARK: - Recovery app

    var recoveryApp: RecoveryApp? { preferences.recoveryApp }

    @discardableResult
    func launchRecoveryApp() async -> Bool {
        guard let url = preferences.recoveryApp?.launchURL else { return false }
        return await AppLauncher.open(url)
    }
}
