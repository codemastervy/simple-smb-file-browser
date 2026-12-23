import Foundation
import Observation

/// Names for this app's folders in the temporary directory, and the clean-up of
/// any left behind.
enum TemporaryFiles {
    static let previewPrefix = "preview-"
    static let transferPrefix = "transfer-"

    /// Removes staged copies from an earlier run that was quit or crashed
    /// part-way. They are copies of files from a share, so they shouldn't stay.
    ///
    /// Only folders older than `age` go: another window may be using a new one.
    static func removeLeftovers(
        in directory: URL = FileManager.default.temporaryDirectory,
        olderThan age: TimeInterval = 24 * 60 * 60,
        now: Date = Date()
    ) {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for url in contents {
            let name = url.lastPathComponent
            guard name.hasPrefix(previewPrefix) || name.hasPrefix(transferPrefix),
                  let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                      .contentModificationDate,
                  now.timeIntervalSince(modified) >= age else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Prepares a file for QuickLook.
///
/// QuickLook needs a file URL, so a remote file has to land on disk before it
/// can be shown. What this avoids is buffering the whole file in memory: it
/// consumes `FileProviding.readStream` and appends each chunk to a temporary
/// file, so previewing a 4 GB video costs one chunk of RAM, and the transfer is
/// cancellable and reports progress like any other.
///
/// It is not partial-file preview — QuickLook cannot render an incomplete file.
/// See README "Known limitations".
@MainActor
@Observable
final class PreviewCoordinator {
    struct Request: Identifiable {
        let id = UUID()
        let item: FileItem
        let url: URL
    }

    private(set) var request: Request?
    private(set) var isPreparing = false
    private(set) var failure: BrowseFailure?
    private(set) var preparingItemName: String?

    private let center: TransferCenter
    private var task: Task<Void, Never>?
    /// Identifies the preview being prepared, so an earlier one that is still
    /// winding down can't clear the newer one's progress.
    private var currentID: UUID?
    /// Temporary files to remove when the preview closes.
    private var scratchDirectories: [URL] = []

    init(center: TransferCenter) {
        self.center = center
    }

    /// Chunk size for streamed reads. 256 KB keeps syscall overhead low without
    /// holding much memory.
    private static let chunkSize = 1 << 18

    func preview(_ item: FileItem, using provider: any FileProviding) {
        cancel()
        guard !item.isDirectory else { return }

        // Local files are already on disk — no copy needed.
        if !provider.isRemote {
            request = Request(item: item, url: URL(fileURLWithPath: item.path))
            return
        }

        isPreparing = true
        preparingItemName = item.name
        failure = nil

        let transferID = center.begin(
            fileName: item.name,
            direction: .download,
            destinationLabel: "Preview",
            totalBytes: item.size
        )

        currentID = transferID
        task = Task { @MainActor in
            defer {
                if currentID == transferID {
                    isPreparing = false
                    preparingItemName = nil
                }
            }
            do {
                let url = try await stage(item, using: provider, transferID: transferID)
                guard !Task.isCancelled else {
                    center.finish(transferID, state: .cancelled)
                    return
                }
                center.finish(transferID, state: .completed)
                removeScratch(keeping: url.deletingLastPathComponent())
                request = Request(item: item, url: url)
            } catch is CancellationError {
                center.finish(transferID, state: .cancelled)
            } catch {
                let browseFailure = BrowseFailure(operationError: error, target: provider.label)
                center.finish(transferID, state: .failed(browseFailure))
                if currentID == transferID { failure = browseFailure }
            }
        }
    }

    private func stage(
        _ item: FileItem,
        using provider: any FileProviding,
        transferID: UUID
    ) async throws -> URL {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent(TemporaryFiles.previewPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        scratchDirectories.append(scratch)
        // A failed or cancelled preview is never shown, so nothing would remove it.
        var isStaged = false
        defer {
            if !isStaged {
                try? FileManager.default.removeItem(at: scratch)
                scratchDirectories.removeAll { $0 == scratch }
            }
        }

        // The name comes from the server and QuickLook needs its extension, so
        // use it only when it can't climb out of the scratch folder.
        let destination = scratch.appendingPathComponent(
            BrowsePath.isSafeComponent(item.name) ? item.name : "Preview"
        )
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var written: Int64 = 0
        let stream = try await provider.readStream(at: item.path)
        for try await chunk in stream {
            if Task.isCancelled || center.cancellation.isCancelled(transferID) {
                throw CancellationError()
            }
            try handle.write(contentsOf: chunk)
            written += Int64(chunk.count)
            center.update(transferID, transferred: written, total: item.size)
        }
        try Task.checkCancellation()
        isStaged = true
        return destination
    }

    func cancel() {
        task?.cancel()
        task = nil
        currentID = nil
        isPreparing = false
        preparingItemName = nil
    }

    /// Called when the preview sheet closes.
    func dismiss() {
        cancel()
        request = nil
        removeScratch()
    }

    private func removeScratch(keeping kept: URL? = nil) {
        for directory in scratchDirectories where directory.path != kept?.path {
            try? FileManager.default.removeItem(at: directory)
        }
        scratchDirectories.removeAll { $0.path != kept?.path }
    }

    func clearFailure() {
        failure = nil
    }
}
