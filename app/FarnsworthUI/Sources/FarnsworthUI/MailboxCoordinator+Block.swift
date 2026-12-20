import Foundation
import MailStore

/// Block and Unblock a sender (GRE-577). A block is a Gmail filter (from the address: add SPAM, remove
/// INBOX), so it lives in Gmail and works on every client (A-001). See `BlockFilter` for which filters
/// count as blocks, and `gre-577-block-sender-design.md`.
extension MailboxCoordinator {
    /// The Block or Unblock entry for a message's sender, or nil where blocking makes no sense: a draft,
    /// mail the user sent, no address, one of the user's own accounts, or an address the allowlist
    /// refuses (so a crafted From can never become a broader filter).
    public func blockAction(for message: ReadingMessage) -> BlockSenderAction? {
        blockAction(senderAddress: message.senderAddressDisplay, accountId: message.accountId,
                    isSent: message.isSent, isDraft: message.isDraft)
    }

    func blockAction(senderAddress: String, accountId: String, isSent: Bool, isDraft: Bool) -> BlockSenderAction? {
        let address = senderAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !isSent, !isDraft, BlockFilter.isBlockableAddress(address) else { return nil }
        let own = Set(knownAccounts.compactMap { $0.email?.lowercased() })
        guard !own.contains(address) else { return nil }
        return blocked.isBlocked(address, accountId: accountId)
            ? .unblock(address: address, accountId: accountId)
            : .block(address: address, accountId: accountId)
    }

    /// Block asks first (founder, 2026-11-06); Unblock does not, because it restores rather than
    /// destroys (the GRE-481 rule).
    public func perform(_ action: BlockSenderAction) async {
        switch action {
        case .block(let address, let accountId):
            blockPending = BlockRequest(address: address, accountId: accountId)
        case .unblock(let address, let accountId):
            await unblock(address: address, accountId: accountId)
        }
    }

    public func cancelBlock() { blockPending = nil }

    /// How long a Block or Unblock result stays on the status line: the error lines' 5 s, not the
    /// 1.2 s of a triage line. It reports a change to the account's Gmail settings, made after a
    /// confirmation, and "Blocked x." flashed past unread (founder, 2026-11-09).
    var blockStatusDuration: Duration { revertStatusDuration }

    /// The confirmation's buttons. `request` is read by the dialog synchronously and handed in, because
    /// confirming dismisses the dialog, which clears `blockPending` before this runs (the
    /// `trashDraft` lesson).
    ///
    /// Lists the account's filters first and creates the block only if Gmail does not already have it,
    /// so a stale caption or a block made elsewhere never yields a duplicate. Existing mail moves only
    /// after the filter is in place: a failed block moves nothing.
    public func confirmBlock(_ request: BlockRequest, moveExisting: Bool) async {
        blockPending = nil
        let address = request.address, accountId = request.accountId
        guard BlockFilter.isBlockableAddress(address) else { return }
        do {
            let listed = try await filters.list(accountId: accountId)
            blocked.record(listed, accountId: accountId, at: now())
            if !listed.contains(where: { BlockFilter.address(of: $0) == address }) {
                try await filters.create(BlockFilter.spec(blocking: address, accountId: accountId),
                                         accountId: accountId)
            }
            blocked.insert(address, accountId: accountId)
        } catch {
            showStatus("Couldn't block \(address): \(error.localizedDescription)", duration: revertStatusDuration)
            return
        }
        let blockedLine = "Blocked \(address)."
        guard moveExisting else { showStatus(blockedLine, duration: blockStatusDuration); return }
        await moveExistingMailToTrash(from: address, accountId: accountId, blockedLine: blockedLine)
    }

    /// The confirmation's offer: the sender's mail already in this account goes to Trash too, as ONE
    /// undoable change through the app's own Move to Trash (⌘Z puts it back; the filter stays, and
    /// Unblock is its inverse).
    ///
    /// Found with the same hybrid search Enter runs (`from:addr`, this account only), which also brings
    /// in server-only hits. The local half of `from:` is looser than an exact address, so each hit is
    /// kept only when its stored sender IS this address. Mail already in the Trash needs nothing, and mail in
    /// Spam is left there (it is already out of the Inbox; Trash would only move it). Per
    /// MESSAGE: a conversation's replies from other people stay where they are.
    ///
    /// Every line it ends on still says the block happened (review I3): the filter is in Gmail by the
    /// time this runs, whatever becomes of the move.
    private func moveExistingMailToTrash(from address: String, accountId: String, blockedLine: String) async {
        let outcome: SearchOutcome
        do {
            outcome = try await search.search("from:\(address)", localOnly: false, accounts: [accountId])
        } catch {
            showStatus("\(blockedLine) Couldn't find their existing mail: \(error.localizedDescription)",
                       duration: revertStatusDuration)
            return
        }
        var targets: [MailTarget] = []
        for ref in outcome.messages where ref.accountId == accountId {
            guard let message = try? await store.message(id: ref.id, accountId: accountId),
                  let sender = message.sender,
                  AddressParser.emails(sender).first?.lowercased() == address else { continue }
            let labels = (try? await store.labelIDs(forMessage: ref.id, accountId: accountId)) ?? []
            guard !labels.contains("TRASH"), !labels.contains("SPAM") else { continue }
            targets.append(.message(account: accountId, id: ref.id))
        }
        // Said, not dropped: with Gmail unreachable the search answered from the local copy alone, so
        // older mail that was never downloaded stayed where it is (review I3).
        let searchCaveat = outcome.failures.isEmpty ? "" : " Couldn't search Gmail for older mail."
        var line = blockedLine
        if !targets.isEmpty {
            line += " Moved \(targets.count) \(targets.count == 1 ? "message" : "messages") to Trash."
        }
        if outcome.truncatedAt != nil { line += " Older mail from them was not moved." }
        line += searchCaveat
        guard !targets.isEmpty else {
            showStatus(line, duration: blockStatusDuration)
            return
        }
        // The open conversation, as it stands before the move: these targets are MESSAGES, and the
        // selection in threaded mode is a CONVERSATION, so `mutate`'s own clear-and-advance never sees
        // the match (review M4).
        let openBefore = selectedTargets.count == 1 ? selectedTargets.first : nil
        let rowsBefore = list.rows.map(\.id)
        let reverted = await trash(targets)
        if reverted {
            showStatus("\(blockedLine) Couldn't move all existing mail to Trash.\(searchCaveat)",
                       duration: revertStatusDuration)
        } else {
            showStatus(line, duration: blockStatusDuration)
        }
        await advanceIfOpenConversationLeft(openBefore, rowsBefore: rowsBefore)
    }

    /// When the move took the open conversation out of the list, open the next row, as Move to Trash
    /// does (founder, 2026-09-29: "row below"). `pruneSelectionToVisibleRows` has already cleared the
    /// pane and the selection by then; this only does the advance it cannot.
    private func advanceIfOpenConversationLeft(_ open: MailTarget?, rowsBefore: [MailTarget]) async {
        guard let open, selectedTargets.isEmpty, !list.rows.contains(where: { $0.id == open }),
              let next = Self.successor(removing: [open], in: rowsBefore, toward: nextSelection),
              list.rows.contains(where: { $0.id == next }) else { return }
        selectFromList([next])
        await loadOpened(next)
    }

    /// Deletes every filter that is a block of exactly this address in this account (duplicates too),
    /// read fresh from Gmail, and nothing else: a filter one field different is the user's own.
    ///
    /// Each copy is deleted on its own, so one refusal does not hide the others' success, and the line
    /// says when a copy remains, since the sender is then still blocked (review M6). The cache keeps
    /// exactly the copies that were not deleted.
    func unblock(address: String, accountId: String) async {
        let listed: [MailFilterSpec]
        do {
            listed = try await filters.list(accountId: accountId)
        } catch {
            showStatus("Couldn't unblock \(address): \(error.localizedDescription)", duration: revertStatusDuration)
            return
        }
        let blocks = listed.filter { BlockFilter.address(of: $0) == address && $0.id != nil }
        var deleted: Set<String> = []
        var firstError: Error?
        for spec in blocks {
            guard let id = spec.id else { continue }
            do {
                try await filters.delete(id: id, accountId: accountId)
                deleted.insert(id)
            } catch {
                firstError = firstError ?? error
            }
        }
        blocked.record(listed.filter { !deleted.contains($0.id ?? "") }, accountId: accountId, at: now())
        let remaining = blocks.count - deleted.count
        if blocks.isEmpty {
            showStatus("\(address) isn't blocked.", duration: blockStatusDuration)
        } else if remaining == 0 {
            showStatus("Unblocked \(address).", duration: blockStatusDuration)
        } else if deleted.isEmpty {
            showStatus("Couldn't unblock \(address): \(firstError?.localizedDescription ?? "")",
                       duration: revertStatusDuration)
        } else {
            showStatus("Couldn't fully unblock \(address): \(remaining == 1 ? "one copy" : "\(remaining) copies") "
                       + "of the block \(remaining == 1 ? "remains" : "remain") in Gmail.",
                       duration: revertStatusDuration)
        }
    }

    /// Reads each account's blocks from Gmail when its read is due (never read, invalidated, five
    /// minutes after a good read, thirty seconds after a failed one). Run when a conversation is shown.
    ///
    /// Each read runs in its OWN unstructured task (review I1): the view's `.task(id:)` is cancelled on
    /// every conversation change, and a read cancelled with it used to count as done, hiding Unblock
    /// for five minutes while paging with j/k. Awaiting the task's value does not pass a cancellation
    /// into it, so the read finishes and lands whatever happens to the view that asked.
    public func refreshBlockedSenders(accountIds: Set<String>) async {
        var reads: [Task<Void, Never>] = []
        for accountId in accountIds.sorted() {
            guard let token = blocked.beginReadIfDue(accountId: accountId, now: now()) else { continue }
            let filters = self.filters
            reads.append(Task { @MainActor [weak self] in
                let result: BlockedSenders.ReadResult
                do {
                    result = .listed(try await filters.list(accountId: accountId))
                } catch is CancellationError {
                    result = .cancelled
                } catch {
                    result = .failed
                }
                guard let self else { return }
                self.blocked.finishRead(token, result, at: self.now())
            })
        }
        for read in reads { await read.value }
    }

    /// Settings > Filters wrote to this account's filters (review M5): forget what the menus believed
    /// and read again now, so an Unblock there shows here without waiting out the five minutes.
    public func filtersChanged(accountId: String) async {
        blocked.invalidate(accountId: accountId)
        await refreshBlockedSenders(accountIds: [accountId])
    }
}
