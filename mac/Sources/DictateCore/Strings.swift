import Foundation

/// Where UI strings come from. The installed app carries SwiftPM's resource bundle in Contents/Resources, where
/// the generated `Bundle.module` does not look (it checks the .app root, then the absolute .build path).
nonisolated(unsafe) var stringsBundle: Bundle =
    Bundle.main.url(forResource: "Dictate_DictateCore", withExtension: "bundle").flatMap(Bundle.init(url:)) ?? .module

/// A UI string from Resources/*.lproj/Localizable.strings: English fallback, language follows macOS.
public func tr(_ key: String, _ args: CVarArg...) -> String {
    let format = stringsBundle.localizedString(forKey: key, value: nil, table: nil)
    return args.isEmpty ? format : String(format: format, arguments: args)
}
