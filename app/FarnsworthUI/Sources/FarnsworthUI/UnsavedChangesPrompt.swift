import AppKit

/// What the user chose when told their vacation settings are not saved.
public enum UnsavedChangesAnswer: Equatable, Sendable {
    case save
    case discard
    case cancel
}

/// The Apple-standard "do you want to save" alert, as data.
///
/// Settings panes normally autosave, so this only exists because this one deliberately does not:
/// `updateVacation` is a full PUT to the live account, so an explicit Save is the founder's decision
/// (2026-09-23). The cost of that decision is exactly this: the window must never close on unsaved
/// work without saying so.
///
/// The titles AND the mapping back from `NSAlert`'s return codes live here together, because they are
/// one fact. `NSAlert` answers by POSITION (`alertFirstButtonReturn` is whatever was added first), so a
/// button list and a response switch written apart drift into "Don't Save" running Cancel the moment a
/// button is inserted. Nothing here touches AppKit beyond that enum, so all of it is testable.
/// The same alert, asked about a draft (founder, 2026-09-23: put the prompt on the window close).
///
/// Only the two sentences differ; the buttons and the mapping back from `NSAlert`'s return codes are
/// `UnsavedChangesPrompt`'s, because that pairing is the part with a defect in it and it must not be
/// written twice. A draft can always be saved, so there is no blocked variant.
public enum UnsavedDraftPrompt {
    public static let title = "Do you want to save this message as a draft?"
    public static let message = "Your message will be lost if you don't save it."
}

public enum UnsavedChangesPrompt {
    public static let title = "Do you want to save the changes to your vacation responder?"

    /// The explanation, which is different when the form cannot be saved at all: telling someone their
    /// changes will be lost without saying why they cannot keep them is the unhelpful half of the truth.
    public static func message(blocker: String?) -> String {
        if let blocker {
            return "Your changes will be lost if you don't save them, and they can't be saved yet: "
                + blocker.prefix(1).lowercased() + blocker.dropFirst()
        }
        return "Your changes will be lost if you don't save them."
    }

    /// In the order they are added to the alert, which is right to left on macOS: the first is the
    /// default button. Save is OMITTED, not disabled, when the form is blocked — a Save that cannot
    /// run is a dead button, and the user still needs a way out of the window.
    public static func buttons(canSave: Bool) -> [String] {
        canSave ? ["Save", "Cancel", "Don't Save"] : ["Cancel", "Don't Save"]
    }

    /// The reverse of `buttons`, by position. Anything unrecognised is Cancel: an alert dismissed by a
    /// route nobody anticipated must never be read as permission to throw work away.
    public static func answer(forResponse response: NSApplication.ModalResponse, canSave: Bool) -> UnsavedChangesAnswer {
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard index >= 0, index < buttons(canSave: canSave).count else { return .cancel }
        switch buttons(canSave: canSave)[index] {
        case "Save": return .save
        case "Don't Save": return .discard
        default: return .cancel
        }
    }
}
