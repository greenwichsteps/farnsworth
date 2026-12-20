import os

/// Sign-in's own log category, so a sign-in that fails can be diagnosed instead of inferred
/// (founder, 2026-12-16: a redirect hit a closed port and nothing recorded when the wait started or
/// ended). It never carries an address, a state value, a code or a token: only what happened.
enum SignInLog {
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "signin")
}
