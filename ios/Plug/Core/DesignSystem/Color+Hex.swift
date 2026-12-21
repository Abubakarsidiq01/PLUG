import SwiftUI
import UIKit

extension Color {
    init(hex: String, dark: String) {
        let day = UIColor(plugHex: hex)
        let night = UIColor(plugHex: dark)
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? night : day })
    }
}

private extension UIColor {
    convenience init(plugHex: String) {
        let value = UInt32(plugHex, radix: 16) ?? 0
        self.init(red: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                  blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}
