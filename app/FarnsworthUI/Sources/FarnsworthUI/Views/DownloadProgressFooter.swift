import SwiftUI
import MailStore

/// "Downloading mail · 34%" at the foot of the sidebar while any account's history is still
/// downloading (founder, 2026-11-10: the mailbox now opens after the newest 250 messages, so a tester
/// needs to see that the rest is on its way). Gone once every account has completed. In a reserved
/// strip, not over the rows; the transient status line still draws over it.
struct DownloadProgressFooter: View {
    @Environment(\.palette) private var palette
    let progress: [String: BackfillProgress]
    let accounts: [Account]
    let leadingInset: CGFloat

    var body: some View {
        if let summary = Self.summary(progress, accounts: accounts) {
            VStack(alignment: .leading, spacing: Space.s1) {
                Text(summary.line)
                    .font(.system(size: MailboxStatusBarContent.fontSize - 1))
                    .foregroundStyle(palette.textMuted.color)
                    .lineLimit(1)
                Group {
                    if let fraction = summary.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()   // listing the mailbox: no count yet
                    }
                }
                .progressViewStyle(.linear)
                .controlSize(.mini)
                .tint(palette.accent.color)
            }
            .padding(.horizontal, leadingInset)
            .padding(.vertical, Space.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Opaque, with a hairline above, as the status line is: without it the sidebar's rows
            // scrolled underneath and showed through the text (founder, live, 2026-11-10).
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            .help(summary.detail)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(summary.line)
            .accessibilityValue(summary.detail)
        }
    }

    struct Summary: Equatable {
        let line: String
        /// Nil while no account has a count yet (the download is still listing the mailbox).
        let fraction: Double?
        /// Per account, for the tooltip and VoiceOver: "lee@example.com: 26,560 of 135,000".
        let detail: String
    }

    /// Nil when nothing is downloading. One percentage across every account still downloading, so the
    /// line stays one line however many accounts there are; the counts per account are in `detail`.
    static func summary(_ progress: [String: BackfillProgress], accounts: [Account]) -> Summary? {
        guard !progress.isEmpty else { return nil }
        // "Updating mail" only when every account is re-checking mail already here; a first download
        // anywhere is the news (2026-12-10).
        let updating = progress.values.allSatisfy(\.updating)
        let running = progress.filter { $0.value.total > 0 }
        // Started, still listing the mailbox: no count to show yet.
        guard !running.isEmpty else {
            return Summary(line: line(fraction: nil, updating: updating), fraction: nil, detail: "Listing your mail in Gmail")
        }
        let done = running.values.reduce(0) { $0 + min($1.done, $1.total) }
        let total = running.values.reduce(0) { $0 + $1.total }
        let fraction = Double(done) / Double(total)
        let ordered = accounts.filter { running[$0.id] != nil }.map(\.id)
            + running.keys.filter { id in !accounts.contains { $0.id == id } }.sorted()
        let detail = ordered.compactMap { id -> String? in
            guard let p = running[id] else { return nil }
            let name = accounts.first { $0.id == id }?.title ?? id
            return "\(name): \(min(p.done, p.total).formatted()) of \(p.total.formatted())"
        }.joined(separator: "\n")
        return Summary(line: line(fraction: fraction, updating: updating), fraction: fraction, detail: detail)
    }

    /// The words, here and in Settings > Accounts (GRE-556), which says one account's download the
    /// way this says all of them: "Downloading mail · 34%", or "Downloading mail…" with no count yet.
    /// "Updating mail" instead while the pass re-checks mail already here after Gmail lost the
    /// account's history (founder, 2026-12-10): nothing is being downloaded then.
    static func line(fraction: Double?, updating: Bool = false) -> String {
        let words = updating ? "Updating mail" : "Downloading mail"
        guard let fraction else { return "\(words)…" }
        return "\(words) · \(percentText(fraction))"
    }

    /// Whole percents from 10% up; one decimal below, so a large mailbox (about 5 minutes per percent
    /// at the backfill's pace) visibly moves instead of reading "0%" for the first stretch. Rounded
    /// down, so it never claims more than is there.
    static func percentText(_ fraction: Double) -> String {
        let percent = fraction * 100
        if percent >= 10 { return "\(Int(percent.rounded(.down)))%" }
        let tenths = (percent * 10).rounded(.down) / 10
        return tenths.formatted(.number.precision(.fractionLength(1))) + "%"
    }
}
