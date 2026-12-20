import Foundation
import MailStore

/// Seam for managing the label SET itself — creating, renaming, recolouring, deleting (GRE-192, and
/// GRE-217's write half). The app injects a live implementation wrapping the foundation
/// `LabelManager`; `FarnsworthUI` stays `MailStore`-only, the same wall as `VacationResponding`.
///
/// Distinct from `MailboxCoordinator.applyLabel`, which puts an EXISTING label on a message. This is
/// about the labels themselves, and none of it is queued: `create` needs the server-assigned id back,
/// and every one of these writes is a deliberate act the user is watching rather than a triage action
/// that must survive being offline.
///
/// **Every method takes the account (GRE-511 Task 2).** A label id is unique only within one mailbox
/// (`Label_3` exists in every account), so the account is not optional context, it is part of WHICH
/// label is being written. The live implementation builds that account's own credentials per call
/// (`LiveLabels`); nothing here falls back to another account.
public protocol LabelManaging: Sendable {
    /// Returns the new label's server-assigned id, so a caller that made it in order to USE it
    /// does not have to go looking for it afterwards.
    @discardableResult
    func create(name: String, accountId: String) async throws -> String
    func rename(id: String, accountId: String, to name: String) async throws
    /// Nil clears nothing — Gmail has no "no colour" in this API, so the UI never offers it. The hex
    /// must be one `LabelPalette` accepts; anything else is a 400.
    func setColour(id: String, accountId: String, background: String) async throws
    /// Nil leaves that setting as Gmail has it.
    func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                       inMessageList: LabelVisibility.InMessageList?) async throws
    func delete(id: String, accountId: String) async throws
}

/// The no-op, for tests, previews, and every session before sign-in.
public struct NoLabelManaging: LabelManaging {
    public init() {}
    public func create(name: String, accountId: String) async throws -> String { "" }
    public func rename(id: String, accountId: String, to name: String) async throws {}
    public func setColour(id: String, accountId: String, background: String) async throws {}
    public func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                              inMessageList: LabelVisibility.InMessageList?) async throws {}
    public func delete(id: String, accountId: String) async throws {}
}

/// Whether a name can be used for a new label, or for a rename.
///
/// Pure, so the rules are tested without a network — and they exist at all because Gmail answers a
/// duplicate with a 409 and an empty name with a 400, neither of which says anything a user can act
/// on. Checking here turns both into a sentence next to the field.
public enum LabelNameRules {
    /// Gmail's own limit.
    public static let maxLength = 225

    public enum Problem: Equatable {
        case empty
        case tooLong
        case duplicate(String)
        /// Gmail builds nesting out of "/" in the name, so a leading, trailing or doubled separator
        /// makes a label with an unnamed level. Gmail's own picker refuses these too.
        case malformedNesting

        public var message: String {
            switch self {
            case .empty: return "Give the label a name."
            case .tooLong: return "That name is longer than Gmail allows."
            case .duplicate(let name): return "A label called \(name) already exists."
            case .malformedNesting: return "Use / to nest a label, but not at the start or end."
            }
        }
    }

    /// The name as it would be sent, with surrounding whitespace removed on every nesting level —
    /// `" Work / Urgent "` is `Work/Urgent`, which is what Gmail's own picker produces.
    public static func normalised(_ raw: String) -> String {
        raw.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "/")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Nil when the name is usable. `existing` is every label name already on the account; `renaming`
    /// is the id being renamed, so a label keeping its own name is not a duplicate of itself.
    public static func problem(with raw: String, existing: [(id: String, name: String)],
                               renaming: String? = nil) -> Problem? {
        let name = normalised(raw)
        guard !name.isEmpty else { return .empty }
        guard name.count <= maxLength else { return .tooLong }
        // After normalising, an empty level can only come from "//" or a separator at an edge.
        guard !name.split(separator: "/", omittingEmptySubsequences: false).contains(where: \.isEmpty) else {
            return .malformedNesting
        }
        // Case-insensitively, because Gmail refuses "work" when "Work" exists.
        if let clash = existing.first(where: {
            $0.id != renaming && $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }) {
            return .duplicate(clash.name)
        }
        return nil
    }
}
