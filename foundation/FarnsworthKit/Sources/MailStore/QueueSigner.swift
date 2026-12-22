import Foundation
import CryptoKit
import GRDB
import os
import Synchronization

/// Proof that Farnsworth itself wrote a queued send or a queued change, and that the row has not
/// been used before (security review 2026-12-18, display security #4; design
/// `app/signed-queue-design.md`).
///
/// The mail store is a plain SQLite file any program running as the user can write. Without this,
/// one INSERT into `send_outbox` made the next flush send a draft as the user (no Touch ID, no
/// Undo hold, the scripting Send switch off), and one into `pending_mutation` trashed mail.
///
/// Two checks, both needed before a flusher may act on a row:
/// - **A MAC** (HMAC-SHA256) under a key kept in the data-protection keychain, over the fields that
///   decide what the row does: for `send_outbox` the row id, account, draft id, creation time, Undo
///   hold, and the recipients and subject the Outbox shows; for `pending_mutation` the row id,
///   account, message id, operation, both label lists and creation time. Status, attempts and
///   backoff times are not signed: they change on every attempt and choose neither what is sent
///   nor where.
/// - **The ledger**: the ids of the rows still live, kept in the keychain beside the key
///   (`QueueLedgerStore`). A row's id is SAVED there before the row is written (a reserved id,
///   `takeID`, or `registerDurably`) and leaves it when the row is sent, applied, undone, canceled
///   or refused. A signed row saved by another program and put back later has a valid MAC and an
///   id the ledger no longer holds, so it is refused. The database cannot roll the ledger back.
///
/// **One writer.** The app holds `instance.lock` beside the store, so one process owns it. The
/// ledger is therefore a plain set in memory, read once at open and written whole. If the stored
/// item's generation is not the one this process last read or wrote, another copy got in: this one
/// stops queueing (`QueueLedgerError.anotherCopy`) and never writes over the other's set.
///
/// **Fail visible, never silent** (founder, 2026-12-20): a refused send is never deleted; it waits
/// in the Outbox for the user's OK. A refused change is removed and the user is told how many.
///
/// **Keychain writes** never happen under `state`; they are serialized by `saveLock`, which also
/// holds the generation. Inside `queueBatch` a change's ledger save waits for the end of the batch;
/// the ids it needs are reserved in blocks.
public final class QueueSigner: Sendable {
    // `SymmetricKey` holds its bytes immutably; it is safe to share.
    nonisolated(unsafe) let key: SymmetricKey
    public let mode: QueueProtectionMode
    private let ledger: any QueueLedgerStore
    private let state: Mutex<State>
    /// Serializes ledger saves, and holds the generation this process last read or wrote. Taken
    /// BEFORE `state` whenever both are held, never inside it.
    private let saveLock: Mutex<Int>
    /// In a stand-in launch (`temporary`, `keyUnreadable`): the real ledger, never read as this
    /// launch's set, only to take out what this launch revoked (`settleHeld`), so a row from an
    /// earlier launch that was discarded or removed here cannot replay after a relaunch.
    private let heldLedger: (any QueueLedgerStore)?

    /// Set by `MailStore.queueBatch` for the task running one user action or one flush.
    @TaskLocal static var batching = false

    /// The first block of reserved ids; each block after is `growth` times larger, up to `maxReserve`.
    static let firstReserve = 32
    static let growth = 8
    static let maxReserve = 1024

    struct State {
        /// The live ids, with what the ledger keeps for each.
        var live: [String: QueueLedgerRow] = [:]
        /// Bumped on every change to `live`; `saved` is its value as of the last stored save. They
        /// differ while a change (an add, or a removal whose save failed) is still to be written.
        var changes = 0
        var saved = 0
        /// Outbox rows THIS process has claimed for sending and not yet finished. In memory, never
        /// read from a row's status: a program can write 'sending' into a row.
        var inFlight: Set<String> = []
        /// Outbox rows a Discard is storing the revocation of: no claim may start on them meanwhile
        /// (`beginSend`), so a send cannot begin between Discard's check and its revocation.
        var discarding: Set<String> = []
        /// Reserved ids (already in the stored ledger) not yet used.
        var pool: [String] = []
        var nextReserve = QueueSigner.firstReserve
        /// What the user is still to be told (`MailStore.takeQueueNotices`).
        var notices: [QueueNotice] = []
        /// Refused outbox rows already logged, so a row waiting for the user's OK is logged once.
        var loggedRefused: Set<String> = []
        /// Another copy wrote the stored ledger since this one last did: nothing more is queued, sent
        /// or applied, and nothing this copy does not know is removed.
        var anotherCopy = false
        /// A stand-in launch: what it revoked, still to be taken out of the real ledger.
        var holding = false
        var owedIDs: Set<String> = []
        var owedScopes: [(accountId: String, messageIds: Set<String>?)] = []

        mutating func owe<S: Sequence>(_ ids: S) where S.Element == String {
            if holding { owedIDs.formUnion(ids) }
        }

        /// Another copy's write found: from now on nothing is queued, sent, applied or removed, and
        /// the status line says so once.
        mutating func markAnotherCopy() {
            guard !anotherCopy else { return }
            anotherCopy = true
            notices.append(.anotherCopyOpen)
        }

        mutating func set(_ id: String, _ row: QueueLedgerRow) {
            live[id] = row; changes += 1
        }

        mutating func remove(_ id: String) {
            if live.removeValue(forKey: id) != nil { changes += 1 }
        }
    }

    /// `protection` must already have its key (`QueueProtection.resolvingKey`, which `MailStore`
    /// runs at open). A ledger that cannot be read here is never written over: this process then
    /// signs with a stand-in key and keeps its ledger in memory (`QueueProtectionMode.temporary`),
    /// so rows from earlier launches wait.
    init(_ protection: QueueProtection) {
        var p = protection
        var s = State()
        var generation = 0
        if p.mode == .protected {
            switch p.ledger.load() {
            case .rows(let rows, let g): s.live = rows; generation = g
            case .absent: break
            case .unavailable:
                Self.log.error("queue ledger unreadable at open; queued work waits")
                p = .ephemeral(mode: .temporary, holding: p.ledger)
            }
        }
        heldLedger = p.mode == .temporary || p.mode == .keyUnreadable ? p.heldLedger : nil
        s.holding = heldLedger != nil
        if p.mode == .temporary || p.mode == .keyUnreadable { s.notices.append(.protectionUnreadable) }
        key = p.key
        mode = p.mode
        ledger = p.ledger
        state = Mutex(s)
        saveLock = Mutex(generation)
    }

    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "security")

    fileprivate static func matches(_ row: QueueLedgerRow, _ accountId: String, _ messageIds: Set<String>?) -> Bool {
        row.accountId == accountId && (messageIds.map { set in row.messageId.map(set.contains) ?? false } ?? true)
    }

    /// Another copy wrote the ledger since this one did (`QueueLedgerError.anotherCopy`).
    public var anotherCopyDetected: Bool { state.withLock { $0.anotherCopy } }

    /// A stand-in launch that keeps the real ledger to take revocations out of (`settleHeld`).
    var holdsRealLedger: Bool { heldLedger != nil }

    /// At the start of a flush, on a protected launch: the stored generation read back. Another
    /// copy's write sets `anotherCopy`, after which nothing is accepted; false when the ledger cannot
    /// be read, and then the flush accepts nothing.
    func checkStoredGeneration() -> Bool {
        guard mode == .protected else { return true }
        return saveLock.withLock { generation in
            let stored: Int
            switch ledger.load() {
            case .rows(_, let g): stored = g
            case .absent: stored = 0
            case .unavailable: return false
            }
            if stored != generation {
                Self.log.error("queue ledger written by another copy; this copy stops sending and queueing")
                state.withLock { $0.markAnotherCopy() }
            }
            return true
        }
    }

    // MARK: Ledger

    /// An id for a new row, already in the STORED ledger, recorded for `row`. Taken from a block
    /// reserved in one save; a block is reserved when none is left, and if that save fails this
    /// throws and no row may be written. Called inside the enqueue's write, so a failure rolls the
    /// whole action back.
    func takeID(for row: QueueLedgerRow) throws -> String {
        guard mode != .unprotected else { return UUID().uuidString }
        for _ in 0..<2 {
            let taken: String? = try state.withLock { s throws(QueueLedgerError) in
                if s.anotherCopy { throw .anotherCopy }
                guard !s.pool.isEmpty else { return nil }
                let id = s.pool.removeFirst()
                s.set(id, row)
                return id
            }
            if let taken { return taken }
            try reserve()
        }
        throw QueueLedgerError.notSaved
    }

    private func reserve() throws {
        let at = QueueLedgerRow.wholeSeconds(Date())
        let ids: [String] = state.withLock { s in
            let ids = (0..<s.nextReserve).map { _ in UUID().uuidString }
            for id in ids { s.set(id, .reserved(at: at)) }
            s.nextReserve = min(s.nextReserve * Self.growth, Self.maxReserve)
            return ids
        }
        try persist(withdrawing: Set(ids))
        state.withLock { s in s.pool += ids }
    }

    /// Records ids the caller chose (a send's id, a change's) and SAVES the ledger before returning.
    /// Throws when the save fails; the caller must then not write the row.
    func registerDurably(_ rows: [(String, QueueLedgerRow)]) throws {
        guard mode != .unprotected, !rows.isEmpty else { return }
        try state.withLock { s throws(QueueLedgerError) in
            if s.anotherCopy { throw .anotherCopy }
            for (id, row) in rows { s.set(id, row) }
        }
        try persist(withdrawing: Set(rows.map(\.0)))
    }

    /// Takes ids out of the ledger: in memory at once, so this process refuses them from now on, and
    /// stored by the caller's `persist` (or the next one, if that save fails).
    func revoke<S: Sequence>(_ ids: S) where S.Element == String {
        guard mode != .unprotected else { return }
        state.withLock { s in
            for id in ids { s.remove(id) }
            s.owe(ids)
        }
    }

    /// Revokes `ids` (and, with `scope`, every id the ledger records for that account) and STORES
    /// that before anything changes in memory: in this launch's ledger, or in the real ledger on a
    /// stand-in launch. Throws when it was not stored (or another copy wrote the ledger), and then
    /// nothing is revoked: the caller must keep the rows and not report the action done (third
    /// review, 2026-12-21: Discard and Remove Account).
    ///
    /// With `refusingInFlight` (Discard), an id this process is sending throws `.sending`, checked in
    /// the same step that bars new claims on the ids until this returns (`State.discarding`).
    func revokeDurably(_ ids: Set<String>, scope: (accountId: String, messageIds: Set<String>?)? = nil,
                       refusingInFlight: Bool = false) throws(QueueLedgerError) {
        if refusingInFlight {
            try state.withLock { s throws(QueueLedgerError) in
                guard s.inFlight.isDisjoint(with: ids) else { throw .sending }
                s.discarding.formUnion(ids)
            }
        }
        defer { if refusingInFlight { state.withLock { s in s.discarding.subtract(ids) } } }
        guard mode != .unprotected else { return }
        if heldLedger != nil {
            guard settleHeld(adding: ids, scope: scope) else { throw .notSaved }
            return
        }
        try saveLock.withLock { generation throws(QueueLedgerError) in
            let snapshot: (rows: [String: QueueLedgerRow], changes: Int)? = state.withLock { s in
                guard !s.anotherCopy else { return nil }
                var rows = s.live
                for id in ids { rows[id] = nil }
                if let scope { rows = rows.filter { !Self.matches($0.value, scope.accountId, scope.messageIds) } }
                return (rows, s.changes)
            }
            guard let snapshot else { throw .anotherCopy }
            let stored: Int
            switch ledger.load() {
            case .rows(_, let g): stored = g
            case .absent: stored = 0
            case .unavailable: throw .notSaved
            }
            guard stored == generation else {
                Self.log.error("queue ledger written by another copy; this copy stops queueing")
                state.withLock { $0.markAnotherCopy() }
                throw .anotherCopy
            }
            guard ledger.save(snapshot.rows, generation: generation + 1) else {
                Self.log.error("queue revocation not saved; the action is refused")
                throw .notSaved
            }
            generation += 1
            state.withLock { s in
                let untouched = s.changes == snapshot.changes
                for id in ids { s.remove(id) }
                if let scope {
                    for (id, row) in s.live where Self.matches(row, scope.accountId, scope.messageIds) { s.remove(id) }
                }
                if untouched { s.saved = s.changes }
            }
        }
    }

    /// Revokes by what the ledger itself recorded, never by rows read from the database.
    func revoke(accountId: String, messageIds: Set<String>? = nil) {
        guard mode != .unprotected else { return }
        state.withLock { s in
            for (id, row) in s.live where Self.matches(row, accountId, messageIds) { s.remove(id) }
            if s.holding { s.owedScopes.append((accountId, messageIds)) }
        }
    }

    /// Reserved ids this process did not use go back (quit).
    func releasePool() {
        state.withLock { s in
            for id in s.pool { s.remove(id) }
            s.pool = []
        }
    }

    func isLive(_ id: String) -> Bool { state.withLock { $0.live[id] != nil } }

    /// At open: the ledger keeps only ids whose rows exist. A row deleted with its message by the
    /// cascade, by Remove Account, or by a run that ended before saving leaves its id here; pruned,
    /// a copy of that row put back later fails. A reserved id with no row goes too (no other process
    /// can be using it); one whose row exists takes the row's account (and message), from a row whose
    /// MAC covers them.
    func prune(outbox: [OutboxEntry], changes: [PendingMutation]) {
        guard mode != .unprotected else { return }
        var rows: [String: QueueLedgerRow?] = [:]
        for e in outbox {
            rows.updateValue(verifies(e) ? QueueLedgerRow(accountId: e.accountId) : nil, forKey: e.id)
        }
        for m in changes {
            rows.updateValue(verifies(m) ? QueueLedgerRow(accountId: m.accountId, messageId: m.messageId) : nil,
                             forKey: m.id)
        }
        let gone: Int = state.withLock { s in
            var gone = 0
            for (id, row) in s.live {
                guard let present = rows[id] else { s.remove(id); gone += 1; continue }
                if row.isReserved, let real = present { s.set(id, real) }
            }
            return gone
        }
        if gone > 0 { Self.log.notice("queue ledger pruned n=\(gone, privacy: .public)") }
    }

    /// Saves the ledger if it changed since the last save. False when it was not stored (the keychain
    /// refused, or another copy wrote it); the change stays in memory and the next save retries it.
    @discardableResult
    func persist() -> Bool {
        let ok = (try? persist(withdrawing: [])) != nil
        if heldLedger != nil { settleHeld() }
        return ok
    }

    /// A stand-in launch's revocations, taken out of the real ledger: one read and, if anything is
    /// in it to take out, one write with its generation plus one. False while it cannot be read or
    /// written; what is owed stays for the next save and quit.
    ///
    /// `adding` and `scope` are taken out in the same write, and recorded only if it lands
    /// (`revokeDurably`).
    @discardableResult
    func settleHeld(adding extra: Set<String> = [],
                    scope extraScope: (accountId: String, messageIds: Set<String>?)? = nil) -> Bool {
        guard let heldLedger else { return true }
        return saveLock.withLock { _ in
            let owed = state.withLock { (ids: $0.owedIDs, scopes: $0.owedScopes) }
            let ids = owed.ids.union(extra)
            let scopes = owed.scopes + (extraScope.map { [$0] } ?? [])
            guard !ids.isEmpty || !scopes.isEmpty else { return true }
            switch heldLedger.load() {
            case .unavailable:
                Self.log.error("queue revocations not yet in the real ledger: it could not be read")
                return false
            case .absent: break
            case .rows(let rows, let generation):
                var kept = rows
                for id in ids { kept[id] = nil }
                for scope in scopes {
                    kept = kept.filter { !Self.matches($0.value, scope.accountId, scope.messageIds) }
                }
                if kept != rows {
                    guard heldLedger.save(kept, generation: generation + 1) else {
                        Self.log.error("queue revocations not yet in the real ledger: it was not saved")
                        return false
                    }
                }
            }
            state.withLock { s in
                s.owedIDs.subtract(owed.ids)
                s.owedScopes.removeFirst(min(owed.scopes.count, s.owedScopes.count))
                for id in extra { s.remove(id) }
                if let extraScope {
                    for (id, row) in s.live where Self.matches(row, extraScope.accountId, extraScope.messageIds) {
                        s.remove(id)
                    }
                }
            }
            return true
        }
    }

    /// One read-back and one write, under `saveLock`. Before writing it reads the stored item: a
    /// generation other than the one this process last read or wrote means another copy wrote it,
    /// and then nothing is written, ever again in this process. On failure, `withdrawing` (adds whose
    /// rows must not be written) leaves memory under the same lock, so no later save stores them.
    private func persist(withdrawing ids: Set<String>) throws(QueueLedgerError) {
        guard mode != .unprotected else { return }
        try saveLock.withLock { generation throws(QueueLedgerError) in
            let snapshot: (rows: [String: QueueLedgerRow], changes: Int)? = state.withLock { s in
                guard !s.anotherCopy, s.changes != s.saved else { return nil }
                return (s.live, s.changes)
            }
            guard let snapshot else {
                if state.withLock({ $0.anotherCopy }) {
                    withdraw(ids)
                    throw .anotherCopy
                }
                return
            }
            let stored: Int
            switch ledger.load() {
            case .rows(_, let g): stored = g
            case .absent: stored = 0
            case .unavailable:
                Self.log.error("queue ledger not saved: it could not be read back")
                withdraw(ids)
                throw .notSaved
            }
            guard stored == generation else {
                Self.log.error("queue ledger written by another copy; this copy stops queueing")
                state.withLock { $0.markAnotherCopy() }
                withdraw(ids)
                throw .anotherCopy
            }
            guard ledger.save(snapshot.rows, generation: generation + 1) else {
                let n = snapshot.rows.count
                Self.log.error("queue ledger not saved n=\(n, privacy: .public)")
                withdraw(ids)
                throw .notSaved
            }
            generation += 1
            state.withLock { s in s.saved = max(s.saved, snapshot.changes) }
        }
    }

    /// Takes back adds whose save failed, so they are never saved later for rows never written.
    private func withdraw(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        state.withLock { s in for id in ids { s.remove(id) } }
    }

    /// `persist`, unless this task is inside `MailStore.queueBatch`, whose end saves once.
    func persistSoon() {
        if !Self.batching { persist() }
    }

    // MARK: Notices

    func noteRefusedChanges(_ n: Int) {
        guard n > 0 else { return }
        state.withLock { s in
            if let i = s.notices.firstIndex(where: { if case .changesNotSent = $0 { return true }; return false }),
               case .changesNotSent(let had) = s.notices[i] {
                s.notices[i] = .changesNotSent(had + n)
            } else {
                s.notices.append(.changesNotSent(n))
            }
        }
    }

    func takeNotices() -> [QueueNotice] {
        state.withLock { s in defer { s.notices = [] }; return s.notices }
    }

    /// The refused outbox ids not logged before (so a row waiting for the user is logged once).
    func newlyRefused(_ ids: [String]) -> Int {
        state.withLock { s in
            let fresh = ids.filter { !s.loggedRefused.contains($0) }
            s.loggedRefused.formUnion(fresh)
            return fresh.count
        }
    }

    // MARK: Sending and Undo (one lock, so neither can slip between the other's check and change)

    /// Marks `e` in flight if it is accepted and not already in flight. Called inside the claim's
    /// write, so it is serialized with Undo on the single writer as well.
    func beginSend(_ e: OutboxEntry) -> Bool {
        let macOK = verifies(e)
        return state.withLock { s in
            guard mode == .unprotected || (macOK && s.live[e.id] != nil && !s.anotherCopy),
                  !s.inFlight.contains(e.id), !s.discarding.contains(e.id) else { return false }
            s.inFlight.insert(e.id)
            return true
        }
    }

    func isInFlight(_ id: String) -> Bool { state.withLock { $0.inFlight.contains(id) } }

    /// The send failed; the row stays queued (and live) for a retry.
    func abortSend(_ id: String) { state.withLock { _ = $0.inFlight.remove(id) } }

    /// The send finished: out of flight and out of the ledger together.
    func finishSend(_ id: String) {
        state.withLock { s in
            s.inFlight.remove(id)
            if mode != .unprotected { s.remove(id); s.owe([id]) }
        }
    }

    func abortAllSends() { state.withLock { $0.inFlight.removeAll() } }

    enum TakeBack { case revoked, inFlight, notLive, anotherCopy }

    /// Undo, decided only by what this process has in flight, never by a row's status: refused
    /// while this process is sending the row, `.notLive` once its id is no longer live (sent, or
    /// already undone), `.anotherCopy` in a stale copy (third review: it must not take back, or
    /// delete, a row the other copy holds), and otherwise the id is revoked in the same step.
    func takeBack(_ id: String) -> TakeBack {
        state.withLock { s in
            if s.anotherCopy { return .anotherCopy }
            if s.inFlight.contains(id) { return .inFlight }
            guard s.live[id] != nil else { return .notLive }
            s.remove(id); s.owe([id])
            return .revoked
        }
    }

    // MARK: MACs

    /// The row's MAC, or nil when this build does not sign (`QueueProtectionMode.unprotected`).
    func mac(for e: OutboxEntry) -> String? { mode == .unprotected ? nil : mac(Self.fields(e)) }

    func mac(for m: PendingMutation) -> String? { mode == .unprotected ? nil : mac(Self.fields(m)) }

    func mac(mutationID: String, accountId: String, messageId: String, operation: String,
             addLabels: String, removeLabels: String, createdAt: Date) -> String? {
        guard mode != .unprotected else { return nil }
        return mac(["pending_mutation.v2", mutationID, accountId, messageId, operation, addLabels, removeLabels,
                    Self.millis(createdAt)])
    }

    func verifies(_ e: OutboxEntry) -> Bool { verify(e.mac, Self.fields(e)) }
    func verifies(_ m: PendingMutation) -> Bool { verify(m.mac, Self.fields(m)) }

    /// What a flusher may do with a row.
    func verdict(_ e: OutboxEntry) -> QueueVerdict { verdict(macValid: verifies(e), id: e.id) }
    func verdict(_ m: PendingMutation) -> QueueVerdict { verdict(macValid: verifies(m), id: m.id) }

    private func verdict(macValid: Bool, id: String) -> QueueVerdict {
        if mode == .unprotected { return .accepted }
        // A stand-in key (the real key or the ledger could not be read): the real one may verify it
        // on a later launch, so it waits.
        guard macValid else { return mode == .protected ? .refused : .undecided }
        return state.withLock { s in
            // Another copy got in: this one acts on nothing, and removes nothing (it may be the
            // other's row, or one the other already used).
            if s.anotherCopy { return .undecided }
            return s.live[id] != nil ? .accepted : .notLive
        }
    }

    /// Signed by Farnsworth AND still live.
    func accepts(_ e: OutboxEntry) -> Bool { verdict(e) == .accepted }

    func accepts(_ m: PendingMutation) -> Bool { verdict(m) == .accepted }

    private static func fields(_ e: OutboxEntry) -> [String?] {
        ["send_outbox.v3", e.id, e.accountId, e.draftId, millis(e.createdAt), e.sendAfter.map(millis),
         e.toSummary, e.subject]
    }

    private static func fields(_ m: PendingMutation) -> [String?] {
        ["pending_mutation.v2", m.id, m.accountId, m.messageId, m.operation, m.addLabels, m.removeLabels,
         millis(m.createdAt)]
    }

    private func mac(_ fields: [String?]) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Self.encode(fields), using: key)).base64EncodedString()
    }

    private func verify(_ stored: String?, _ fields: [String?]) -> Bool {
        guard let stored, let code = Data(base64Encoded: stored) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Self.encode(fields), using: key)
    }

    /// A date as the store will give it back: SQLite keeps milliseconds, so a value is signed
    /// after the same round trip it makes through the column.
    static func stored(_ d: Date) -> Date { Date.fromDatabaseValue(d.databaseValue) ?? d }

    private static func millis(_ d: Date) -> String {
        String(Int64((stored(d).timeIntervalSince1970 * 1000).rounded()))
    }

    /// Each field as a marker byte, a 4-byte big-endian length and its UTF-8 bytes, so no two
    /// different lists of fields encode the same (a comma in a label list cannot shift a boundary,
    /// and nil differs from "").
    static func encode(_ fields: [String?]) -> Data {
        var out = Data()
        for f in fields {
            guard let f else { out.append(0); continue }
            let bytes = Data(f.utf8)
            out.append(1)
            var n = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &n) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        return out
    }
}

/// How this launch protects the queue (design table, section 4).
public enum QueueProtectionMode: Sendable, Equatable {
    /// The keychain group's key and ledger: rows are signed and checked across launches.
    case protected
    /// The keychain or the stored ledger could not be read this launch (locked, or a read that
    /// failed): a stand-in key and ledger for this process. Neither stored item is replaced. Rows
    /// from earlier launches wait: sends as "Needs your OK", changes kept and not applied.
    case temporary
    /// The stored key is not a key, or there is no key while signed rows exist. A stand-in key for
    /// this process; no key is ever made or replaced (a new key would refuse every row). Rows from
    /// earlier launches wait, as for `temporary`, and the user is told once.
    case keyUnreadable
    /// This build has no keychain group (an outside, ad-hoc build): no signing and no refusal, as
    /// before the signed queue. Settings says this build cannot protect queued mail.
    case unprotected
}

/// What a store needs to sign its queue: the key, where the ledger of live rows is kept, and how
/// protected this launch is.
public struct QueueProtection: Sendable {
    // `SymmetricKey` holds its bytes immutably; it is safe to share.
    nonisolated(unsafe) public var key: SymmetricKey
    public var ledger: any QueueLedgerStore
    public var mode: QueueProtectionMode
    /// Set when the keychain has no key: makes, stores and returns one, or nil when it could not.
    /// `MailStore` calls it at open only when no queued row carries a MAC (`resolvingKey`); `key`
    /// is not used until then.
    public var makeKey: (@Sendable () -> SymmetricKey?)?
    /// For a stand-in (`temporary`, `keyUnreadable`): the real ledger, kept only to take out what
    /// this launch revokes (`QueueSigner.settleHeld`).
    public var heldLedger: (any QueueLedgerStore)?

    public init(key: SymmetricKey, ledger: any QueueLedgerStore, mode: QueueProtectionMode,
                makeKey: (@Sendable () -> SymmetricKey?)? = nil, heldLedger: (any QueueLedgerStore)? = nil) {
        self.key = key; self.ledger = ledger; self.mode = mode; self.makeKey = makeKey
        self.heldLedger = heldLedger
    }

    /// No key in the keychain yet: `make` is asked for one at open (`resolvingKey`).
    public static func keyToMake(ledger: any QueueLedgerStore,
                                 make: @escaping @Sendable () -> SymmetricKey?) -> QueueProtection {
        QueueProtection(key: SymmetricKey(size: .bits256), ledger: ledger, mode: .protected, makeKey: make)
    }

    /// The protection with its key, decided with the store open (design section 4): a key is made
    /// only when no queued row carries a MAC. With signed rows and no key, nothing is made and the
    /// launch is `keyUnreadable` (the rows wait); a key that could not be stored is `temporary`.
    func resolvingKey(signedRowsExist: Bool) -> QueueProtection {
        guard let makeKey else { return self }
        if signedRowsExist {
            QueueSigner.log.error("queue key missing while signed rows exist; none is made, and queued work waits")
            return .ephemeral(mode: .keyUnreadable, holding: ledger)
        }
        guard let key = makeKey() else {
            QueueSigner.log.error("queue key could not be made; queued work is protected for this run only")
            return .ephemeral(mode: .temporary, holding: ledger)
        }
        QueueSigner.log.notice("queue key created")
        return QueueProtection(key: key, ledger: ledger, mode: mode)
    }

    /// A key and ledger for this process only: tests, the sample mailbox, the developer harness, and
    /// a launch whose keychain could not be read (`mode`).
    /// `holding` is the real ledger, for a stand-in.
    public static func ephemeral(mode: QueueProtectionMode = .protected,
                                 holding real: (any QueueLedgerStore)? = nil) -> QueueProtection {
        QueueProtection(key: SymmetricKey(size: .bits256), ledger: InMemoryQueueLedger(), mode: mode, heldLedger: real)
    }

    /// A build without the keychain group.
    public static var unprotected: QueueProtection { .ephemeral(mode: .unprotected) }
}

/// What a flusher may do with a queued row.
public enum QueueVerdict: Sendable, Equatable {
    case accepted
    /// Signed by another key, edited since, or not Farnsworth's.
    case refused
    /// Signed, but its id is not live: used before (sent, applied, undone), or pruned at open.
    /// Refused, visibly.
    case notLive
    /// Cannot be judged this launch (a stand-in key, or another copy's row): kept, not used.
    case undecided
}

/// A queue write that could not be kept safely: nothing was written.
public enum QueueLedgerError: Error, LocalizedError, Equatable {
    /// The keychain did not take the ledger.
    case notSaved
    /// Another copy of Farnsworth wrote the ledger (`QueueSigner`): this copy queues nothing more.
    case anotherCopy
    /// The row is being sent right now (Discard refused: the send may already be on its way).
    case sending

    public var errorDescription: String? {
        switch self {
        case .notSaved: "Farnsworth couldn't save that safely. Try again."
        case .anotherCopy: "Another copy of Farnsworth is open, so this one can't send or change mail. Quit both, then open Farnsworth again."
        case .sending: "That message is being sent right now, so it can't be discarded."
        }
    }
}

/// What the user must be told about the queue (`MailStore.takeQueueNotices`), once each.
public enum QueueNotice: Equatable, Sendable {
    /// This many queued changes failed the check and were removed without reaching Gmail.
    case changesNotSent(Int)
    /// The key or the ledger that protects the queue could not be read this launch (or the key is
    /// missing while signed rows exist): queued sends and changes wait.
    case protectionUnreadable
    /// Another copy of Farnsworth wrote the queue's ledger: this copy stopped sending, changing and
    /// queueing mail (`QueueLedgerError.anotherCopy`).
    case anotherCopyOpen
}

/// What the ledger keeps for each live row: whose it is, and for a queued change, which message.
/// Kept so removing an account or deleting messages revokes by what the ledger recorded, not by
/// what the database (which a program can edit) says.
public struct QueueLedgerRow: Hashable, Sendable {
    public var accountId: String
    public var messageId: String?
    /// Set for an id reserved before its row exists (`QueueSigner.takeID`); such a row has no
    /// account yet. Whole seconds, as the keychain keeps it.
    public var reservedAt: Date?
    public init(accountId: String, messageId: String? = nil) {
        self.accountId = accountId; self.messageId = messageId
    }
    public static func reserved(at: Date) -> QueueLedgerRow {
        var row = QueueLedgerRow(accountId: "")
        row.reservedAt = wholeSeconds(at)
        return row
    }
    public var isReserved: Bool { reservedAt != nil }
    static func wholeSeconds(_ d: Date) -> Date { Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.down)) }
}

public enum QueueLedgerLoad: Sendable, Equatable {
    /// The live rows, and the generation of the write that stored them.
    case rows([String: QueueLedgerRow], generation: Int)
    /// No ledger saved yet (generation 0).
    case absent
    /// It could not be read (locked keychain, no entitlement).
    case unavailable
}

/// Where the ids of the live queued rows are kept between launches: the data-protection keychain
/// in the app (`KeychainQueueLedger` in GmailSync), memory in tests. One item, written whole, with
/// the generation of each write (`QueueSigner.persist` reads it back before writing).
public protocol QueueLedgerStore: Sendable {
    func load() -> QueueLedgerLoad
    @discardableResult func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool
}

public final class InMemoryQueueLedger: QueueLedgerStore {
    private let stored = Mutex<(rows: [String: QueueLedgerRow], generation: Int)?>(nil)
    public init() {}
    public func load() -> QueueLedgerLoad {
        stored.withLock { $0.map { QueueLedgerLoad.rows($0.rows, generation: $0.generation) } ?? .absent }
    }
    public func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool {
        stored.withLock { $0 = (rows, generation) }
        return true
    }
}
