import Foundation
import IOKit

/// The model name the relay shows in a subscription's Macs list ("MacBook Air (13-inch, M4, 2025)"), never the
/// computer's name, which is often a person's name. At most 64 characters (the relay's cap).
public enum MacModelName {
    public static func current() -> String {
        cut(productName() ?? hardwareModel() ?? "Mac")
    }

    /// Trimmed, then at most 64 Characters, so a cut never splits one.
    static func cut(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    }

    /// A registry `product-name` is NUL-terminated bytes; nil when nothing precedes the NUL.
    static func string(fromNulTerminated data: Data) -> String? {
        let text = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// `product-name` on `IOPlatformExpertDevice`, else on the device tree's `/product` node, which is where
    /// Apple silicon Macs keep it (the platform device there has only `model`).
    private static func productName() -> String? {
        let platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if let name = productName(of: platform) { return name }
        return productName(of: IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product"))
    }

    private static func productName(of entry: io_registry_entry_t) -> String? {
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        let value = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        guard let data = value as? Data else { return nil }
        return string(fromNulTerminated: data)
    }

    /// `hw.model`, such as "Mac16,12".
    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return nil }
        return string(fromNulTerminated: Data(bytes))
    }
}
