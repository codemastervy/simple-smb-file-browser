import Foundation

enum SortField: String, CaseIterable, Codable, Sendable {
    case name, dateModified, size, type

    var title: String {
        switch self {
        case .name: return "Name"
        case .dateModified: return "Date Modified"
        case .size: return "Size"
        case .type: return "Type"
        }
    }

    var symbolName: String {
        switch self {
        case .name: return "textformat"
        case .dateModified: return "calendar"
        case .size: return "arrow.up.arrow.down.square"
        case .type: return "tag"
        }
    }
}

enum SortDirection: String, CaseIterable, Codable, Sendable {
    case ascending, descending

    var toggled: SortDirection { self == .ascending ? .descending : .ascending }
    var symbolName: String { self == .ascending ? "chevron.up" : "chevron.down" }
}

struct SortOption: Equatable, Codable, Sendable {
    var field: SortField = .name
    var direction: SortDirection = .ascending

    static let `default` = SortOption()
}

enum BrowserViewMode: String, CaseIterable, Codable, Sendable {
    case list, grid

    var symbolName: String { self == .list ? "list.bullet" : "square.grid.2x2" }
    var toggled: BrowserViewMode { self == .list ? .grid : .list }
}

extension Array where Element == FileItem {
    /// Sorts with directories pinned above files, which is what every file
    /// browser does and what users expect regardless of the active sort field.
    func sorted(by option: SortOption) -> [FileItem] {
        let ascending = option.direction == .ascending
        return sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            // Compare, don't negate. `!(a < b)` is true for equal items, which
            // isn't a valid ordering and leaves ties in a random order.
            let byName = lhs.name.localizedStandardCompare(rhs.name)
            let order: ComparisonResult
            switch option.field {
            case .name:
                order = byName
            case .dateModified:
                order = Self.compare(lhs.modifiedDate ?? .distantPast, rhs.modifiedDate ?? .distantPast)
            case .size:
                order = Self.compare(lhs.size, rhs.size)
            case .type:
                order = lhs.fileExtension.localizedStandardCompare(rhs.fileExtension)
            }
            guard order != .orderedSame else {
                return byName == .orderedSame ? lhs.path < rhs.path : byName == .orderedAscending
            }
            return order == (ascending ? .orderedAscending : .orderedDescending)
        }
    }

    private static func compare<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
        lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
    }
}
