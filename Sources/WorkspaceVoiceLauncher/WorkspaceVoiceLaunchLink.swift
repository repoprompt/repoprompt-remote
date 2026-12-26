import Foundation

enum WorkspaceVoiceLaunchLink {
    static let url = URL(string: "rpremote://voice")!

    static func matches(_ url: URL) -> Bool {
        guard let scheme = url.scheme,
              let expectedScheme = Self.url.scheme,
              let host = url.host,
              let expectedHost = Self.url.host
        else { return false }
        return scheme.caseInsensitiveCompare(expectedScheme) == .orderedSame
            && host.caseInsensitiveCompare(expectedHost) == .orderedSame
            && url.path.isEmpty
            && url.query == nil && url.fragment == nil && url.user == nil && url.password == nil && url.port == nil
    }
}
