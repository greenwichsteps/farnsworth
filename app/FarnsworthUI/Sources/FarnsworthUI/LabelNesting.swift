import Foundation

/// Gmail's "Nest label under" (2026-11-24). The label dialogs ask for a name and, optionally, a parent
/// label; Gmail keeps the two as one name joined by "/", which is all a nested label is.
public enum LabelNesting {
    /// The name Gmail is given: `name` alone, or the parent's full name, a "/", then `name`.
    public static func name(_ name: String, under parent: UserLabel?) -> String {
        parent.map { "\($0.name)/\(name)" } ?? name
    }

    /// What the rename dialog starts from, as Gmail's Edit dialog does: the label's own part of the
    /// name, and the label it is nested under (the sidebar tree's parent). A label whose parent label
    /// does not exist has none, and keeps its full name in the field.
    public static func parts(of label: UserLabel, in tree: [LabelNode]) -> (parent: UserLabel?, name: String) {
        func find(_ nodes: [LabelNode], parent: UserLabel?) -> (UserLabel?, Bool) {
            for n in nodes {
                if n.id == label.id { return (parent, true) }
                let below = find(n.children, parent: n.label)
                if below.1 { return below }
            }
            return (nil, false)
        }
        guard let parent = find(tree, parent: nil).0 else { return (nil, label.name) }
        return (parent, String(label.name.dropFirst(parent.name.count + 1)))
    }

    /// The labels `account`'s labels may nest under, in sidebar order: its own labels only, since a
    /// label lives in one mailbox, and never `excluding` or anything under it (a label cannot be put
    /// inside itself).
    public static func parentChoices(account: String, in tree: [LabelNode], excluding: UserLabel? = nil) -> [UserLabel] {
        func walk(_ nodes: [LabelNode]) -> [UserLabel] {
            nodes.flatMap { n -> [UserLabel] in
                if n.id == excluding?.id { return [] }
                return (n.label.account == account ? [n.label] : []) + walk(n.children)
            }
        }
        return walk(tree)
    }
}
