import SwiftUI

// Long texts cut after 20 lines with "… See more" (Android COLLAPSED_LINES / ForgetExpandedTextsOnLeave):
// one unfolded stays open while its conversation is open, and folds again once it is left. Keyed by
// the text itself, as on Android (bubbles pass no message id there).
@MainActor
final class ExpandedTexts: ObservableObject {
    static let shared = ExpandedTexts()
    @Published private(set) var open: Set<String> = []
    func unfold(_ key: String) { open.insert(key) }
    func forget() { if !open.isEmpty { open = [] } }
}

struct FoldedText: View {
    let text: AttributedString
    let key: String
    let font: Font
    let color: Color
    var moreColor: Color = Palette.accentBlue
    // Extra space between lines (a conversation's text: Android lineHeight 1.6× its size).
    var lineSpacing: CGFloat = 0
    // The bubble's own color: "… See more" sits at the end of the last line shown, over the words
    // it covers (Android puts it inline, right after the last visible word).
    var maskColor: Color = Palette.bubbleReceived
    static let lines = 20
    @ObservedObject private var expanded = ExpandedTexts.shared
    @State private var fullHeight: CGFloat = 0
    @State private var shownHeight: CGFloat = 0

    // Below this, a text can't fill 20 lines of a bubble: no measuring.
    private var mayBeLong: Bool { key.count > 400 || key.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } >= Self.lines - 1 }

    var body: some View {
        if !mayBeLong {
            Text(text).font(font).foregroundStyle(color).tint(linkGreen).lineSpacing(lineSpacing).fixedSize(horizontal: false, vertical: true)
        } else {
            let open = expanded.open.contains(key)
            ZStack(alignment: .bottomTrailing) {
                Text(text).font(font).foregroundStyle(color).tint(linkGreen).lineSpacing(lineSpacing)
                    .lineLimit(open ? nil : Self.lines)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.onAppear { shownHeight = g.size.height }.onChange(of: g.size.height) { _, h in shownHeight = h }
                    })
                    .background(
                        Text(text).font(font).lineSpacing(lineSpacing).fixedSize(horizontal: false, vertical: true).hidden()
                            .background(GeometryReader { g in
                                Color.clear.onAppear { fullHeight = g.size.height }.onChange(of: g.size.height) { _, h in fullHeight = h }
                            }),
                        alignment: .topLeading)
                if !open && fullHeight > shownHeight + 1 {
                    Button { withAnimation(.easeOut(duration: 0.2)) { expanded.unfold(key) } } label: {
                        HStack(spacing: 0) {
                            Text("… ").font(font).foregroundStyle(color)
                            Text("See more").font(font.weight(.semibold)).foregroundStyle(moreColor)
                        }
                        .padding(.leading, 14)
                        .background(LinearGradient(stops: [.init(color: maskColor.opacity(0), location: 0), .init(color: maskColor, location: 0.35)],
                                                   startPoint: .leading, endPoint: .trailing))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("seeMore")
                }
            }
        }
    }
}
