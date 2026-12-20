public enum MailCategory: String, CaseIterable, Sendable {
    case primary, social, promotions, updates, forums

    /// The four tabs a Categorized Inbox can split out of the Inbox (GRE-384), in Gmail's tab order.
    /// Primary is not one of them: it is what the Inbox shows once the others are split out.
    public static let splittable: [MailCategory] = [.social, .promotions, .updates, .forums]

    public var labelID: String {
        switch self {
        case .primary:    return "CATEGORY_PERSONAL"
        case .social:     return "CATEGORY_SOCIAL"
        case .promotions: return "CATEGORY_PROMOTIONS"
        case .updates:    return "CATEGORY_UPDATES"
        case .forums:     return "CATEGORY_FORUMS"
        }
    }
    public var displayName: String {
        switch self {
        case .primary:    return "Primary"
        case .social:     return "Social"
        case .promotions: return "Promotions"
        case .updates:    return "Updates"
        case .forums:     return "Forums"
        }
    }
}
