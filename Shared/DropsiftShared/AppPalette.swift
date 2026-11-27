import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// One restrained palette across Mac, iPhone and Watch. Recording/error red
/// remains a safety signal, not a decoration for ordinary recording items.
public enum AppPalette {
    public struct RGB: Equatable, Sendable {
        public let hex: UInt32
        public init(_ hex: UInt32) { self.hex = hex }
        public var red: Double { Double((hex >> 16) & 255) / 255 }
        public var green: Double { Double((hex >> 8) & 255) / 255 }
        public var blue: Double { Double(hex & 255) / 255 }
        public var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

        public var luminance: Double {
            func linear(_ value: Double) -> Double {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
        public func contrast(with other: Self) -> Double {
            (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
        }
    }

    public enum Token: CaseIterable, Sendable {
        case accent, action, secondaryAccent, canvas, surface, sidebar, border
        case success, warning, speakerClay, speakerPlum

        public func rgb(dark: Bool) -> RGB {
            switch (self, dark) {
            case (.accent, false), (.success, false): RGB(0x16746B)
            case (.accent, true), (.success, true): RGB(0x77C4B6)
            // White native prominent-button labels need a darker fill, even
            // when the dark-theme accent used for links and symbols is light.
            case (.action, false): RGB(0x196B63)
            case (.action, true): RGB(0x226F66)
            case (.secondaryAccent, false): RGB(0x5A6D72)
            case (.secondaryAccent, true): RGB(0x9CAFB1)
            case (.canvas, false): RGB(0xFAFBFA)
            case (.canvas, true): RGB(0x151C1D)
            case (.surface, false): RGB(0xF0F4F2)
            case (.surface, true): RGB(0x202A2B)
            case (.sidebar, false): RGB(0xF1F4F2)
            case (.sidebar, true): RGB(0x192223)
            case (.border, false): RGB(0xDCE5E1)
            case (.border, true): RGB(0x364644)
            case (.warning, false): RGB(0x886331)
            case (.warning, true): RGB(0xCBAE7C)
            case (.speakerClay, false): RGB(0x8D5D4D)
            case (.speakerClay, true): RGB(0xD3AB98)
            case (.speakerPlum, false): RGB(0x78647D)
            case (.speakerPlum, true): RGB(0xBEACC4)
            }
        }
    }

    public static var accent: Color { color(.accent) }
    public static var action: Color { color(.action) }
    public static var secondaryAccent: Color { color(.secondaryAccent) }
    public static var canvas: Color { color(.canvas) }
    public static var surface: Color { color(.surface) }
    public static var sidebar: Color { color(.sidebar) }
    public static var border: Color { color(.border) }
    public static var success: Color { color(.success) }
    public static var warning: Color { color(.warning) }
    public static var speakers: [Color] {
        [accent, secondaryAccent, color(.speakerClay), color(.speakerPlum)]
    }

    private static func color(_ token: Token) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = token.rgb(dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
            return NSColor(srgbRed: value.red, green: value.green, blue: value.blue, alpha: 1)
        })
        #elseif os(iOS)
        Color(uiColor: UIColor { traits in
            let value = token.rgb(dark: traits.userInterfaceStyle == .dark)
            return UIColor(red: value.red, green: value.green, blue: value.blue, alpha: 1)
        })
        #else
        // watchOS intentionally uses the native dark appearance.
        token.rgb(dark: true).color
        #endif
    }
}
