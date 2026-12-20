import Foundation
import NexusCore

/// Match the compact iOS payload. Untrusted links are previews, never an
/// instruction to replace a saved theme or change the current appearance.
enum NXAndroidThemeLink {
    private static let prefix = "nexus://theme/"
    private static let maxCharacters = ((NXThemePackage.maxPackageBytes + 2) / 3) * 4

    static func encode(_ theme: NXTheme) throws -> String {
        try theme.validate()
        let bytes = try JSONEncoder().encode(theme)
        guard bytes.count <= NXThemePackage.maxPackageBytes else { throw NXThemeError.tooLarge }
        return prefix + bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ url: URL) -> NXTheme? {
        let raw = url.absoluteString
        guard raw.utf8.count <= maxCharacters + prefix.count,
              raw.prefix(prefix.count).lowercased() == prefix else { return nil }
        let segment = raw.dropFirst(prefix.count)
        guard !segment.isEmpty, segment.utf8.count % 4 != 1,
              segment.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) ||
                  (48...57).contains(byte) || byte == 45 || byte == 95
              }) else { return nil }
        var encoded = String(segment).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.utf8.count % 4 != 0 { encoded += "=" }
        guard let data = Data(base64Encoded: encoded),
              var theme = try? NXThemePackage.decodePackage(data) else { return nil }
        theme.id = UUID().uuidString.lowercased()
        return theme
    }
}
