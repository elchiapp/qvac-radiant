import Testing
@testable import DropsiftShared

@Test func radiantRenamePreservesTheExistingApplicationIdentity() {
    #expect(AppBrand.name == "QVAC Radiant")
    #expect(AppBrand.shortName == "Radiant")
    #expect(AppBrand.macBundleID == "com.elchiapp.dropsift")
    #expect(AppBrand.mobileBundleID == "com.elchiapp.dropsift.mobile")
    #expect(AppBrand.watchBundleID == "com.elchiapp.dropsift.mobile.watchkitapp")
    #expect(AppAppearance.preferenceKey == "dropsift.appearance")
}

@Test func qvacPaletteTextAndPrimaryActionsKeepReadableContrastInBothThemes() {
    for dark in [false, true] {
        for background in [AppPalette.Token.canvas, .surface, .sidebar] {
            for foreground in [AppPalette.Token.accent, .secondaryAccent, .success, .warning, .speakerClay, .speakerPlum] {
                #expect(foreground.rgb(dark: dark).contrast(with: background.rgb(dark: dark)) >= 4.5)
            }
        }
        #expect(AppPalette.RGB(0xFFFFFF).contrast(with: AppPalette.Token.action.rgb(dark: dark)) >= 4.5)
    }
}

@Test func qvacSelectionTintsRemainSubtleAndDoNotReplaceTextColors() {
    let accent = AppPalette.Token.accent.rgb(dark: false)
    #expect(accent.green > accent.red)
    #expect(accent.blue > accent.red)
    #expect(AppPalette.Token.canvas.rgb(dark: false).luminance > 0.9)
    #expect(AppPalette.Token.canvas.rgb(dark: true).luminance < 0.025)
}
