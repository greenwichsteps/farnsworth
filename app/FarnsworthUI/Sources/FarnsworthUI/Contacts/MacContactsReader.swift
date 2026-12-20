import Foundation
import Contacts
import MailStore

public protocol MacContactsReading: Sendable {
    /// `withImages` false leaves out the thumbnails: recipient suggestions draw photos from the
    /// address book (`ContactPhotos.images`), so reading every thumbnail again would only cost time.
    func all(withImages: Bool) async -> [MacContact]
}

/// The Mac's Contacts, or [] unless the user has allowed it.
public struct LiveMacContactsReader: MacContactsReading {
    private let access: any MacContactsAccess
    public init(access: any MacContactsAccess = LiveMacContactsAccess()) { self.access = access }

    static func keys(withImages: Bool) -> [String] {
        [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey]
            + (withImages ? [CNContactThumbnailImageDataKey] : [])
    }

    public func all(withImages: Bool) async -> [MacContact] {
        guard access.status() == .authorized else { return [] }
        let keys = Self.keys(withImages: withImages) as [CNKeyDescriptor]
        return await Task.detached {
            var out: [MacContact] = []
            let request = CNContactFetchRequest(keysToFetch: keys)
            try? CNContactStore().enumerateContacts(with: request) { c, _ in
                let name = "\(c.givenName) \(c.familyName)".trimmingCharacters(in: .whitespaces)
                out.append(MacContact(name: name.isEmpty ? nil : name,
                                      emails: c.emailAddresses.map { $0.value as String },
                                      imageData: withImages ? c.thumbnailImageData : nil))
            }
            return out
        }.value
    }
}
