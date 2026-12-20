import Foundation

/// A person from the Mac's Contacts, as the app maps a `CNContact` (MailStore cannot see Contacts).
public struct MacContact: Equatable, Sendable {
    public let name: String?
    public let emails: [String]
    /// The CNContact thumbnail.
    public let imageData: Data?

    public init(name: String?, emails: [String], imageData: Data?) {
        self.name = name; self.emails = emails; self.imageData = imageData
    }
}

public enum ContactPhoto: Equatable, Sendable { case url(String), macImage(Data) }

public struct ResolvedContact: Equatable, Sendable {
    /// Lowercased.
    public let address: String
    public let name: String?
    public let photo: ContactPhoto?

    public init(address: String, name: String?, photo: ContactPhoto?) {
        self.address = address; self.name = name; self.photo = photo
    }
}

/// One name and one photo per address (GRE-381). Pure: no store access. The mail-derived name is
/// applied later by the suggestions code, not here.
public enum ContactMerge {
    /// A Google source's place in the order (Mac contacts are 0): Google Contacts, directory, Other
    /// contacts, then anything unknown. The merge picks by it, and so does the photo cap.
    public static func rank(source: String) -> Int {
        ["contacts": 1, "directory": 2, "otherContacts": 3][source] ?? 4
    }

    /// Per field, separately, the first source that has one: Mac, Google Contacts, directory, Other
    /// contacts. Within one source the row with the smaller `resourceName` wins, so the answer does not
    /// depend on row order; among Mac contacts the first in input order wins. An empty or
    /// whitespace-only name counts as none.
    public static func merge(mac: [MacContact], google: [ContactRecord]) -> [String: ResolvedContact] {
        struct Candidate<Value> {
            let rank: Int
            let resourceName: String
            let order: Int
            let value: Value
            func beats(_ other: Candidate) -> Bool {
                (rank, resourceName, order) < (other.rank, other.resourceName, other.order)
            }
        }
        var names: [String: Candidate<String>] = [:]
        var photos: [String: Candidate<ContactPhoto>] = [:]
        var addresses = Set<String>()
        var order = 0

        func offer(_ address: String, rank: Int, resourceName: String, name: String?, photo: ContactPhoto?) {
            let key = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return }
            addresses.insert(key)
            order += 1
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                let c = Candidate(rank: rank, resourceName: resourceName, order: order, value: name)
                if names[key].map({ c.beats($0) }) ?? true { names[key] = c }
            }
            if let photo {
                let c = Candidate(rank: rank, resourceName: resourceName, order: order, value: photo)
                if photos[key].map({ c.beats($0) }) ?? true { photos[key] = c }
            }
        }

        for contact in mac {
            for email in contact.emails {
                offer(email, rank: 0, resourceName: "", name: contact.name,
                      photo: contact.imageData.flatMap { $0.isEmpty ? nil : ContactPhoto.macImage($0) })
            }
        }
        for row in google {
            let photo = row.photoURL.flatMap { $0.isEmpty ? nil : ContactPhoto.url($0) }
            offer(row.address, rank: rank(source: row.source), resourceName: row.resourceName,
                  name: row.name, photo: photo)
        }

        var result: [String: ResolvedContact] = [:]
        for address in addresses {
            result[address] = ResolvedContact(address: address, name: names[address]?.value,
                                              photo: photos[address]?.value)
        }
        return result
    }
}
