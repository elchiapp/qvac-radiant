import AppKit
import DropsiftShared
import SwiftUI
import Testing
@testable import dropsift

@Test @MainActor func desktopAppearanceUpdatesNativeControlsAndRestoresSystemFollowing() {
    let app = NSApplication.shared
    let original = app.appearance
    defer { app.appearance = original }
    DesktopAppearance.apply(.dark)
    #expect(app.appearance?.name == .darkAqua)
    DesktopAppearance.apply(.light)
    #expect(app.appearance?.name == .aqua)
    DesktopAppearance.apply(.system)
    #expect(app.appearance == nil)
}

@Test @MainActor func markdownTextRemainsReadableInLightAndDarkAppearances() throws {
    let attributed = MarkdownRichTextCodec.attributedString(from: "# Meeting\nReview **offline** notes and `code`.")
    let label = try #require(attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
    for name in [NSAppearance.Name.aqua, .darkAqua] {
        let appearance = try #require(NSAppearance(named: name))
        appearance.performAsCurrentDrawingAppearance {
            let foreground = label.usingColorSpace(.deviceRGB)!
            let background = NSColor.textBackgroundColor.usingColorSpace(.deviceRGB)!
            #expect(abs(foreground.redComponent - background.redComponent) > 0.6)
        }
    }
}

@Test("Render the real appearance controls in both themes", .enabled(if: ProcessInfo.processInfo.environment["DROPSIFT_THEME_PREVIEW"] != nil))
@MainActor func renderAppearanceControlsInBothThemes() throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DROPSIFT_THEME_PREVIEW"]))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for appearance in [AppAppearance.light, .dark] {
        let view = VStack(alignment: .leading, spacing: 22) {
            Text(AppBrand.name).font(.title.weight(.semibold))
            DesktopAppearanceSettings()
            Divider()
            MarkdownNoteEditor(text: .constant("# Meeting notes\nCapture a conversation. Find what matters.\n\n- Review the transcript\n- [ ] Follow up on Friday"))
        }
        .padding(24)
        .frame(width: 650, height: 430)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, appearance.colorScheme!)
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 650, height: 430)
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("appearance-\(appearance.rawValue).png"))
    }
}

@Test @MainActor func qvacNativeAccentResolvesToTheSharedPaletteInBothThemes() throws {
    for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
        let appearance = try #require(NSAppearance(named: name))
        var components: [Double]?
        appearance.performAsCurrentDrawingAppearance {
            if let color = NSColor(AppPalette.accent).usingColorSpace(.sRGB) {
                components = [color.redComponent, color.greenComponent, color.blueComponent]
            }
        }
        let actual = try #require(components)
        let expected = AppPalette.Token.accent.rgb(dark: dark)
        #expect(abs(actual[0] - expected.red) < 0.01)
        #expect(abs(actual[1] - expected.green) < 0.01)
        #expect(abs(actual[2] - expected.blue) < 0.01)
    }
}

@Test("Render real QVAC Capture colors without reading a library", .enabled(if: ProcessInfo.processInfo.environment["DROPSIFT_THEME_PREVIEW"] != nil))
@MainActor func renderQvacCaptureInBothThemes() throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DROPSIFT_THEME_PREVIEW"]))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // AppModel.init is intentionally content-I/O-free. Do not call startServices,
    // loadInitialLibrary, model preparation, or any recording action for this render.
    let model = AppModel(root: folder.appendingPathComponent("synthetic/Recordings"))
    #expect(!model.hasLoadedInitialLibrary)
    for appearance in [AppAppearance.light, .dark] {
        let view = VStack(spacing: 0) {
            HStack {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(AppPalette.accent)
                Text(AppBrand.name).font(.headline)
                Spacer()
                Text("Private second brain").foregroundStyle(.secondary)
            }
            .padding(18)
            .background(AppPalette.sidebar)
            Divider()
            CaptureView(model: model)
        }
        .tint(AppPalette.accent)
        .accentColor(AppPalette.accent)
        .frame(width: 1100, height: 820)
        .environment(\.colorScheme, appearance.colorScheme!)
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 1100, height: 820)
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("qvac-capture-\(appearance.rawValue).png"))
    }
}
