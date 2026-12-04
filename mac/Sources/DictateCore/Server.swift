import Foundation

/// The worker's address: typed in Settings, or the one built in.
public enum Server {
    /// The base URL from what was typed, or nil when it is not an https address with a host.
    public static func base(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              let host = url.host(), !host.isEmpty else { return nil }
        return url
    }

    /// An API route under the base: "https://host" and "dictate" give https://host/v1/dictate.
    public static func endpoint(_ base: URL, _ route: String) -> URL {
        base.appending(path: "v1/\(route)")
    }
}
