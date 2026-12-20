import Foundation

/// One entry in a message list row's participant column (GRE-475).
///
/// A marker is its own case rather than a name spelled "Draft", because it is drawn differently and,
/// more importantly, because the degradation ladder has to be able to tell the two apart: a naive tail
/// truncation drops the Draft marker first, exactly when the row is narrow and the hint is most wanted.
/// That is the defect the founder's ladder exists to prevent.
enum Participant: Equatable {
    case name(String)
    /// Stands for the participants that did not fit. Rendered "…", and comma-separated like a name, so
    /// the row reads `Morgan, …, Draft`.
    case elision
    case draft
}

/// The message list's participant column: Gmail's `Morgan, me, Riley, Draft, Draft`, and how it
/// gives way as the column narrows (founder decision, 2026-09-21).
///
/// Pure, and it returns the WHOLE ladder rather than picking a rung, because only the view knows the
/// width it was given. The view hands the rungs to a `ViewThatFits`, which takes the first that fits.
enum ParticipantList {
    /// The display names, with the user's own address shown as "me".
    ///
    /// Deduplicated by address rather than by the raw header the store aggregates on, so a thread you
    /// replied to from two spellings of your own address ("Lee <lee@x>" and "lee@X") reads "me" once.
    /// An entry with no parseable address falls back to its name as the key, which is the best that can
    /// be done for a `From` header carrying no address at all.
    static func names(_ people: [Person], selfAddress: String?) -> [String] {
        let me = (selfAddress?.isEmpty == false) ? selfAddress! : nil
        var seen = Set<String>(), out: [String] = []
        for p in people {
            let isSelf = me != nil && !p.address.isEmpty
                && p.address.caseInsensitiveCompare(me!) == .orderedSame
            let key = isSelf ? "\u{1}me"
                             : (p.address.isEmpty ? "\u{2}\(p.name)" : p.address.lowercased())
            guard seen.insert(key).inserted else { continue }
            out.append(isSelf ? "me" : p.name)
        }
        return out
    }

    /// Every rendering of the column, widest first.
    ///
    /// The founder's ladder: **names give way before markers**, then multiple Draft markers collapse
    /// into one, and the floor is the first participant plus a single marker (`Morgan, …, Draft`).
    /// Below the floor the row truncates in the ordinary way, which is why the last rung is a real
    /// rendering and not an empty one.
    ///
    /// **Ordinary truncation can therefore eat the marker**, and that is accepted rather than
    /// overlooked. A first participant whose name alone overflows the column (`Lydia from Claude
    /// Code`) leaves no room for `, …, Draft`, so the row shows a truncated name and no marker at
    /// all — which reads as a contradiction of "names give way before markers" one line above. It
    /// was put to the founder on 2026-09-21, live, against that exact row, with the alternative
    /// spelled out: render the names as a truncating element and the marker as a separate one that
    /// never truncates, so the name gives way and `Draft` always survives. They chose to leave it
    /// ("truncates fine"). Do not "fix" it without asking them again.
    ///
    /// Rungs that would repeat their predecessor are left out, so a one-participant thread with no
    /// draft returns a single rung rather than four copies of it.
    static func ladder(names: [String], draftCount: Int) -> [[Participant]] {
        let drafts = max(0, draftCount)
        func rung(_ people: [Participant], markers: Int) -> [Participant] {
            people + Array(repeating: .draft, count: markers)
        }
        let all = names.map { Participant.name($0) }
        let first = names.first.map { [Participant.name($0)] } ?? []

        var rungs: [[Participant]] = [rung(all, markers: drafts)]
        // Names give way: the middle of the list goes first, then everything but the first participant.
        if names.count >= 3, let last = names.last {
            rungs.append(rung([.name(names[0]), .elision, .name(last)], markers: drafts))
        }
        if names.count >= 2 {
            rungs.append(rung(first + [.elision], markers: drafts))
        }
        // Only now do the markers collapse.
        if drafts > 1 {
            rungs.append(rung(names.count >= 2 ? first + [.elision] : first, markers: 1))
        }
        return rungs.reduce(into: []) { acc, r in if acc.last != r { acc.append(r) } }
    }
}
