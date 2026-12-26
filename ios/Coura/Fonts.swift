import SwiftUI

// The Android app's fonts: Roboto everywhere (Android's system font), JetBrains Mono for IDs, codes
// and timers (ui/theme/Type.kt). Sizes in points match Android's sp.
func roboto(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    .custom("Roboto", size: size).weight(weight)
}

func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    .custom(weight == .regular ? "JetBrainsMono-Regular" : "JetBrainsMono-Medium", size: size)
}

// Roboto slanted the way Android synthesizes italic when the font has no italic face (Compose's
// FontSynthesis): the regular glyphs skewed by about 12 degrees.
func robotoItalic(_ size: CGFloat, _ weight: UIFont.Weight = .regular) -> Font {
    let base = UIFontDescriptor(fontAttributes: [
        .family: "Roboto",
        .traits: [UIFontDescriptor.TraitKey.weight: weight],
    ])
    let slanted = base.withMatrix(CGAffineTransform(a: 1, b: 0, c: 0.21, d: 1, tx: 0, ty: 0))
    return Font(UIFont(descriptor: slanted, size: size) as CTFont)
}
