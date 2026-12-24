import Foundation

/// Path arithmetic for browser locations.
///
/// SMB and POSIX paths differ in one annoying way: AMSMB2 treats `"/"` as the
/// share root and accepts share-relative paths without a leading slash, while
/// local paths are absolute. Centralising the joins here keeps that difference
/// from leaking into every view model.
enum BrowsePath {
    static let smbRoot = "/"

    /// Appends a single component to a directory path.
    ///
    /// Joining onto the root yields an absolute path ("/Movies"), matching the
    /// `.pathKey` values AMSMB2 returns from a listing. Keeping the two forms
    /// identical means a path the app builds and a path the server reported are
    /// interchangeable.
    static func appending(_ component: String, to directory: String) -> String {
        guard !directory.isEmpty else { return component }
        guard directory != smbRoot else { return smbRoot + component }
        return directory.hasSuffix("/") ? directory + component : directory + "/" + component
    }

    /// The parent of `path`, or `nil` when already at the root.
    static func parent(of path: String) -> String? {
        guard path != smbRoot, !path.isEmpty else { return nil }
        var components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return nil }
        components.removeLast()
        if components.isEmpty {
            return path.hasPrefix("/") ? smbRoot : ""
        }
        let joined = components.joined(separator: "/")
        return path.hasPrefix("/") ? "/" + joined : joined
    }

    /// Breadcrumb trail from the root down to `path`, as `(title, path)` pairs.
    /// The first element is always the root, labelled by `rootTitle`.
    static func breadcrumbs(for path: String, rootTitle: String) -> [(title: String, path: String)] {
        var trail: [(title: String, path: String)] = [(rootTitle, smbRoot)]
        let absolute = path.hasPrefix("/")
        var accumulated = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            accumulated = accumulated.isEmpty ? String(component) : accumulated + "/" + component
            trail.append((String(component), absolute ? "/" + accumulated : accumulated))
        }
        return trail
    }

    /// Splits a filename into base and extension so "report.pdf" can be renamed
    /// to "report 2.pdf" when resolving a collision.
    ///
    /// Case is ignored: SMB servers and the default macOS volume format both
    /// treat "Report.pdf" and "report.pdf" as the same file.
    static func uniqueName(for name: String, avoiding existing: Set<String>) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            if !taken.contains(candidate.lowercased()) { return candidate }
            counter += 1
        }
    }

    // MARK: - Names

    /// Characters Windows and Samba don't accept in a file name. `/` and `\\`
    /// are separators, and `:` addresses an alternate data stream.
    private static let reservedOnShares: Set<Character> = ["\\", ":", "*", "?", "\"", "<", ">", "|"]

    /// Whether `name` is a single path component.
    ///
    /// Names come from servers as well as from the keyboard. Joining a name such
    /// as "../../Library/x" onto a local folder would write outside it, so every
    /// name is checked before it becomes part of a path.
    static func isSafeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
    }

    /// Explains why `name` can't be used for a new item, or nil when it can.
    static func validationError(forNewName name: String, onShare: Bool) -> String? {
        if name.isEmpty { return "Enter a name." }
        if name == "." || name == ".." { return "\u{201C}\(name)\u{201D} is reserved. Choose a different name." }
        if name.contains("/") || name.contains("\0") { return "Names can't contain a slash (/)." }
        guard onShare else { return nil }
        if let bad = name.first(where: { reservedOnShares.contains($0) }) {
            return "Names on a share can't contain \(bad)."
        }
        if name.hasSuffix(".") { return "Names on a share can't end with a full stop." }
        return nil
    }

    /// A version of a local file name that a share will accept.
    static func shareSafeName(for name: String) -> String {
        var result = String(name.map { reservedOnShares.contains($0) ? "_" : $0 })
        while result.hasSuffix(".") || result.hasSuffix(" ") { result.removeLast() }
        return result.isEmpty ? "_" : result
    }

    /// Whether `path` is `directory` or somewhere below it.
    static func contains(_ path: String, in directory: String) -> Bool {
        let folder = directory.lowercased()
        let candidate = path.lowercased()
        return candidate == folder
            || candidate.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    /// Whether two directory paths name the same place.
    static func isSameDirectory(_ lhs: String, _ rhs: String) -> Bool {
        func key(_ path: String) -> [Substring] {
            path.split(separator: "/", omittingEmptySubsequences: true)
        }
        return key(lhs) == key(rhs)
    }
}
