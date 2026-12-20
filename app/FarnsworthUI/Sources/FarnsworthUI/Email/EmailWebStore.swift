import WebKit

/// The website data store every email web view uses (GRE-188).
///
/// Before GRE-188 no email could make a network request, so the default persistent store was inert.
/// Now an allowed message really does fetch remote images, and a tracking pixel answering that fetch
/// can hand back an identifier three ways: a `Set-Cookie`, an `ETag` it revalidates against later, or
/// an HSTS entry. In the app's shared persistent store all three survive a relaunch and are re-sent
/// on every later allowed message, so one "Always load from this address" would become a durable
/// cross-message tracking handle. That is not what the bar tells the user it is agreeing to.
///
/// So cookies, caches and HSTS for email content live only for this run of the app. The accepted
/// cost is that images re-download after a relaunch.
///
/// This is ONE store shared by every email web view rather than one per message: within a single run
/// a tracker can still correlate the messages the user allowed. Per-message isolation is the stricter
/// option and was considered and declined, because a fresh store per web view re-downloads on every
/// re-render (GRE-188 Task 7, ruling T7-1).
@MainActor
enum EmailWebStore {
    static let shared = WKWebsiteDataStore.nonPersistent()
}
