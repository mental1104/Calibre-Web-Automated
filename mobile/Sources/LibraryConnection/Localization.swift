import Foundation

/// App and package share these resources. Language selection belongs to the OS.
public enum L10n {
    public static let bundle = Bundle.module
    public static func text(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }
    public static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
    public static func books(_ count: Int) -> String { format(count == 1 ? "%lld book" : "%lld books", Int64(count)) }
    public static func matches(_ count: Int) -> String { format(count == 1 ? "%lld match" : "%lld matches", Int64(count)) }
}
