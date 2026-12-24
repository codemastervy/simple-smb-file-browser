import Foundation

/// Runs copy/move operations, including between two different providers.
///
/// A same-provider copy is handed to the provider directly (SMB can do a
/// server-side copy). A cross-provider copy has to round-trip through a local
/// temporary file, because there is no path that lets a share write straight
/// into iCloud. Directories recurse.
@MainActor
final class TransferCoordinator {
    enum Mode {
        case copy
        case move

        var direction: TransferDirection { self == .copy ? .copy : .move }
    }

    private let center: TransferCenter

    init(center: TransferCenter) {
        self.center = center
    }

    /// Transfers `items` into `destinationDirectory` of `destination`.
    /// Returns the failures encountered; an empty array means everything
    /// succeeded. One bad item does not abort the rest.
    ///
    /// `direction` only changes how the rows read in the Transfers panel, e.g.
    /// "Uploading" for files picked on this device.
    @discardableResult
    func transfer(
        _ items: [FileItem],
        from source: any FileProviding,
        to destination: any FileProviding,
        destinationDirectory: String,
        mode: Mode,
        direction: TransferDirection? = nil
    ) async -> [BrowseFailure] {
        let batch = Batch(
            source: source,
            destination: destination,
            mode: mode,
            direction: direction ?? mode.direction,
            cancelAllCount: center.cancelAllCount
        )

        // Read the destination listing once per batch so a batch of ten files
        // does not re-list ten times, and so names stay unique within the batch.
        var taken: Set<String>
        do {
            taken = try await destination.existingNames(at: destinationDirectory)
        } catch {
            // Without the listing there is no telling what is already there.
            let failure = BrowseFailure(error: error, target: destination.label)
            for item in items { recordFailure(failure, for: item, in: batch) }
            return [failure]
        }

        var failures: [BrowseFailure] = []
        for item in items {
            guard !isStopped(batch) else {
                failures.append(BrowseFailure(kind: .cancelled, target: source.label))
                break
            }
            if let failure = refusal(for: item, into: destinationDirectory, in: batch) {
                recordFailure(failure, for: item, in: batch)
                failures.append(failure)
                continue
            }
            // Already where it is being moved to. Carrying on would only rename
            // it to "name 2".
            if mode == .move, isSameProvider(batch),
               BrowsePath.isSameDirectory(parentPath(of: item.path), destinationDirectory) {
                continue
            }

            let name = BrowsePath.uniqueName(for: destinationName(for: item, in: batch), avoiding: taken)
            taken.insert(name)
            do {
                try await transferOne(
                    item, to: destination.joining(name, to: destinationDirectory), in: batch
                )
            } catch {
                failures.append(BrowseFailure(error: error, target: source.label))
            }
        }
        return failures
    }

    /// What stays the same for every item in one call to `transfer`.
    private struct Batch {
        let source: any FileProviding
        let destination: any FileProviding
        let mode: Mode
        let direction: TransferDirection
        let cancelAllCount: Int
    }

    /// Set from the write half of a transfer, off the main actor.
    private final class WriteMarker: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        var hasStarted: Bool { lock.withLock { started } }
        func mark() { lock.withLock { started = true } }
    }

    // MARK: - One item

    private func transferOne(_ item: FileItem, to destinationPath: String, in batch: Batch) async throws {
        if item.isDirectory {
            try await transferDirectory(item, to: destinationPath, in: batch)
            return
        }

        let (source, destination) = (batch.source, batch.destination)
        let transferID = center.begin(
            fileName: item.name,
            direction: batch.direction,
            destinationLabel: destination.label,
            totalBytes: item.size
        )
        let progress = center.progressHandler(for: transferID)
        let marker = WriteMarker()

        do {
            if isSameProvider(batch), batch.mode == .move {
                // A same-provider move is a rename, not a copy-then-delete.
                try await source.move(from: item.path, to: destinationPath)
            } else {
                if isSameProvider(batch) {
                    let report = scaled(progress, size: item.size, half: nil)
                    try await source.copy(from: item.path, to: destinationPath) { transferred, total in
                        marker.mark()
                        return report(transferred, total)
                    }
                } else {
                    try await transferAcrossProviders(
                        item, to: destinationPath, in: batch, progress: progress, marker: marker
                    )
                }
                // AMSMB2 returns normally when a progress callback stops it, so
                // a cancelled copy looks finished. Without this check a cancelled
                // move went on to delete the only complete copy.
                if center.cancellation.isCancelled(transferID) { throw CancellationError() }
                if batch.mode == .move {
                    try await source.delete(item)
                }
            }
        } catch {
            let isCancelled = center.cancellation.isCancelled(transferID)
            let failure = isCancelled
                ? BrowseFailure(kind: .cancelled, target: destination.label)
                : BrowseFailure(error: error, target: destination.label)
            // Once every byte has arrived the copy is good, even if removing the
            // original then failed. Anything less is a truncated file.
            if marker.hasStarted, !(await isComplete(item, at: destinationPath, in: batch)) {
                try? await destination.delete(
                    FileItem(path: destinationPath, name: item.name, isDirectory: false)
                )
            }
            center.finish(transferID, state: isCancelled ? .cancelled : .failed(failure))
            throw failure
        }

        center.finish(transferID, state: .completed)
    }

    /// Whether the file at `path` is as long as `item`.
    private func isComplete(_ item: FileItem, at path: String, in batch: Batch) async -> Bool {
        guard let siblings = try? await batch.destination.list(at: parentPath(of: path)) else {
            // It can't be checked, so it isn't ours to remove.
            return true
        }
        guard let copy = siblings.first(where: { $0.name == (path as NSString).lastPathComponent }) else {
            return true
        }
        return copy.size == item.size
    }

    /// Staging through a temporary file: the only way to get bytes from one
    /// provider to another.
    private func transferAcrossProviders(
        _ item: FileItem,
        to destinationPath: String,
        in batch: Batch,
        progress: @escaping TransferProgress,
        marker: WriteMarker
    ) async throws {
        // A file already on this device can be read where it is.
        if !batch.source.isRemote {
            let writing = scaled(progress, size: item.size, half: nil)
            try await batch.destination.importItem(
                from: URL(fileURLWithPath: item.path), to: destinationPath
            ) { transferred, total in
                marker.mark()
                return writing(transferred, total)
            }
            return
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent(TemporaryFiles.transferPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        // A fixed name: the item's own came from the server.
        let stagedFile = staging.appendingPathComponent("payload")

        // Split the reported progress: the read is the first half, the write the
        // second, so the bar doesn't jump to 100% then sit there during upload.
        let reading = scaled(progress, size: item.size, half: 0)
        let writing = scaled(progress, size: item.size, half: 1)
        let stopped = StopFlag()
        try await batch.source.export(from: item.path, to: stagedFile) { transferred, total in
            stopped.pass(reading(transferred, total))
        }
        // Don't create a file at the far end from a half-read one.
        guard !stopped.isStopped else { throw CancellationError() }
        try await batch.destination.importItem(from: stagedFile, to: destinationPath) { transferred, total in
            marker.mark()
            return writing(transferred, total)
        }
    }

    /// Remembers that a progress callback asked for a stop.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.withLock { stopped } }
        func pass(_ shouldContinue: Bool) -> Bool {
            if !shouldContinue { lock.withLock { stopped = true } }
            return shouldContinue
        }
    }

    /// Converts a provider's own progress into bytes of `size`.
    ///
    /// Providers report in different units: a local copy says "1 of 1". Passing
    /// that straight on made a finished 2 GB file read "1 byte". `half` places a
    /// report in the first (0) or second (1) half of the bar; nil uses all of it.
    private func scaled(_ progress: @escaping TransferProgress, size: Int64, half: Int?) -> TransferProgress {
        { transferred, total in
            guard size > 0 else { return progress(0, 0) }
            var fraction = total > 0 ? min(1, Double(transferred) / Double(total)) : 0
            if let half { fraction = (Double(half) + fraction) / 2 }
            return progress(Int64(Double(size) * fraction), size)
        }
    }

    // MARK: - Folders

    private func transferDirectory(_ item: FileItem, to destinationPath: String, in batch: Batch) async throws {
        let (source, destination) = (batch.source, batch.destination)
        let children: [FileItem]
        do {
            // Same-provider directory moves are a single rename; no need to walk.
            if isSameProvider(batch), batch.mode == .move {
                try await source.move(from: item.path, to: destinationPath)
                return
            }
            // List before creating, so an unreadable folder leaves nothing behind.
            children = try await source.list(at: item.path)
            try await destination.createDirectory(at: destinationPath)
        } catch {
            // Files get their own rows. A folder that fails outright has none, so
            // it is recorded here or it would never be seen.
            let failure = BrowseFailure(error: error, target: destination.label)
            recordFailure(failure, for: item, in: batch)
            throw failure
        }

        var failures: [BrowseFailure] = []
        var taken: Set<String> = []
        for child in children {
            guard !isStopped(batch) else {
                failures.append(BrowseFailure(kind: .cancelled, target: source.label))
                break
            }
            guard BrowsePath.isSafeComponent(child.name) else {
                let failure = Self.unsafeName(child.name, target: source.label)
                recordFailure(failure, for: child, in: batch)
                failures.append(failure)
                continue
            }
            let name = BrowsePath.uniqueName(for: destinationName(for: child, in: batch), avoiding: taken)
            taken.insert(name)
            do {
                try await transferOne(
                    child, to: destination.joining(name, to: destinationPath), in: batch
                )
            } catch {
                failures.append(BrowseFailure(error: error, target: source.label))
            }
        }

        // Only remove the source directory if everything inside it made it.
        if batch.mode == .move, failures.isEmpty {
            try await source.delete(item)
        }
        if let first = failures.first { throw first }
    }

    // MARK: - Helpers

    private func isSameProvider(_ batch: Batch) -> Bool {
        batch.source.providerID == batch.destination.providerID
    }

    private func isStopped(_ batch: Batch) -> Bool {
        center.cancelAllCount != batch.cancelAllCount
    }

    private func parentPath(of path: String) -> String {
        BrowsePath.parent(of: path) ?? BrowsePath.smbRoot
    }

    /// Reasons not to start on `item` at all.
    private func refusal(for item: FileItem, into directory: String, in batch: Batch) -> BrowseFailure? {
        guard BrowsePath.isSafeComponent(item.name) else {
            return Self.unsafeName(item.name, target: batch.source.label)
        }
        // Copying a folder into itself would never finish: each pass finds the
        // copy it has just made.
        if item.isDirectory, isSameProvider(batch), BrowsePath.contains(directory, in: item.path) {
            return BrowseFailure(kind: .destinationInsideSource, target: batch.source.label)
        }
        return nil
    }

    /// Local names can hold characters a share refuses.
    private func destinationName(for item: FileItem, in batch: Batch) -> String {
        batch.destination.isRemote && !batch.source.isRemote
            ? BrowsePath.shareSafeName(for: item.name)
            : item.name
    }

    private static func unsafeName(_ name: String, target: String) -> BrowseFailure {
        BrowseFailure(
            kind: .invalidName, target: target,
            underlyingDescription: "\u{201C}\(name)\u{201D} isn't a usable file name, so it was skipped."
        )
    }

    private func recordFailure(_ failure: BrowseFailure, for item: FileItem, in batch: Batch) {
        let id = center.begin(
            fileName: item.name,
            direction: batch.direction,
            destinationLabel: batch.destination.label,
            totalBytes: item.size
        )
        center.finish(id, state: .failed(failure))
    }
}
