import Foundation

extension String {
    /// This UI text in the app's language, from Localizable.xcstrings. For labels passed around as `String` (menu rows,
    /// settings, paywall features), which SwiftUI shows verbatim. English text without a translation comes back unchanged.
    var localized: String { Bundle.main.localizedString(forKey: self, value: nil, table: nil) }
}
