import SwiftUI

// The Android app's fonts: Roboto everywhere (Android's system font), JetBrains Mono for IDs, codes
// and timers (ui/theme/Type.kt). Sizes in points match Android's sp.
func roboto(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    .custom("Roboto", size: size).weight(weight)
}

func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    .custom(weight == .regular ? "JetBrainsMono-Regular" : "JetBrainsMono-Medium", size: size)
}
