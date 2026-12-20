import Foundation

/// One user label in the sidebar's tree, with the labels nested under it.
///
/// Gmail nests labels by "/" in the name: "Travel/2026 Lisbon" is a label called "2026 Lisbon" inside
/// "Travel". There is no parent field anywhere in the API, so the tree is read off the names, the way
/// Gmail's own sidebar does it (founder, 2026-11-24: "just build it like gmail").
public struct LabelNode: Identifiable, Hashable, Sendable {
    public let label: UserLabel
    /// What the sidebar row says: the part of the name below its parent ("2026 Lisbon"), the whole name
    /// for a label with no parent, plus the account's address when two visible labels share a name.
    public let title: String
    public let children: [LabelNode]

    public var id: String { label.id }

    /// Every label under this one, depth first, in drawing order. What a rename has to carry along.
    public var descendants: [UserLabel] { children.flatMap { [$0.label] + $0.descendants } }
}

public enum LabelTree {
    /// Builds the tree from one sidebar's worth of user labels.
    ///
    /// - A label's parent is the label in the SAME account whose name is its name up to a "/",
    ///   matched case-insensitively, as Gmail matches names. Another account's "Travel" is never a
    ///   parent: each account's labels nest only among themselves.
    /// - With a level missing ("A/B/C" with no "A/B"), the label hangs off the nearest level that does
    ///   exist and is titled with the rest of its path ("B/C"); with none, it stays at the top under its
    ///   full name. A label is never hidden for lack of a parent.
    /// - Siblings sort by their title, case-insensitively, so a parent's children always follow it
    ///   directly; same titles keep the input's order (the account order the flat list used).
    public static func build(_ labels: [UserLabel]) -> [LabelNode] {
        func key(_ account: String, _ name: String) -> String { UserLabel.key(account: account, labelID: name.lowercased()) }
        var index: [String: Int] = [:]
        for (i, label) in labels.enumerated() where index[key(label.account, label.name)] == nil {
            index[key(label.account, label.name)] = i
        }

        var parent = [Int?](repeating: nil, count: labels.count)
        var leaf = labels.map(\.name)
        for (i, label) in labels.enumerated() {
            let parts = label.name.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count > 1 else { continue }
            for k in stride(from: parts.count - 1, through: 1, by: -1) {
                let prefix = parts[..<k].joined(separator: "/")
                if let p = index[key(label.account, prefix)], p != i {
                    parent[i] = p
                    leaf[i] = parts[k...].joined(separator: "/")
                    break
                }
            }
        }

        var children: [Int?: [Int]] = [:]
        for i in labels.indices { children[parent[i], default: []].append(i) }

        func node(_ i: Int) -> LabelNode {
            let title = labels[i].accountSuffix.map { "\(leaf[i]) (\($0))" } ?? leaf[i]
            return LabelNode(label: labels[i], title: title, children: nodes(under: i))
        }
        func nodes(under p: Int?) -> [LabelNode] {
            (children[p] ?? [])
                .sorted {
                    switch leaf[$0].localizedCaseInsensitiveCompare(leaf[$1]) {
                    case .orderedAscending: return true
                    case .orderedDescending: return false
                    case .orderedSame: return $0 < $1
                    }
                }
                .map(node)
        }
        return nodes(under: nil)
    }

    /// The tree's labels in drawing order: a parent, then everything under it, then its next sibling.
    public static func flattened(_ nodes: [LabelNode]) -> [UserLabel] {
        nodes.flatMap { [$0.label] + $0.descendants }
    }
}
