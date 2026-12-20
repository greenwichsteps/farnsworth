import MailStore

// This file imports only MailStore (not Foundation), so `Thread` resolves
// unambiguously to MailStore's Thread. Files that also import Foundation use
// `StoredThread` to avoid the clash with Foundation.Thread.
public typealias StoredThread = Thread
