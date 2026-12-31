import SwiftUI

// Message bubble shape (Appearance > Bubble shape), as Android's BubbleShapeState: classic (the
// historical shape), pointed (a small tail at the top corner on the sender's side, on the first
// bubble of a run), rounded, minimal. And the display mode (normal / compact).
enum BubbleShape {
    static let key = "coura.pref.bubbleShape"
    static let ids = ["classic", "tail", "rounded", "sober"]
    static var current: String { AccountSpace.current.defaults.string(forKey: key).flatMap { ids.contains($0) ? $0 : nil } ?? "classic" }

    static func label(_ id: String) -> String {
        switch id { case "tail": return "Pointed"; case "rounded": return "Rounded"; case "sober": return "Minimal"; default: return "Classic" }
    }

    // topLeading, topTrailing, bottomTrailing, bottomLeading.
    static func corners(_ id: String, sent: Bool, runStart: Bool = true) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        switch id {
        case "tail": return (!sent && runStart ? 0 : 12, sent && runStart ? 0 : 12, 12, 12)
        case "rounded": return (18, 18, 18, 18)
        case "sober": return (4, 4, 4, 4)
        default: return (8, 8, sent ? 2 : 8, sent ? 8 : 2)
        }
    }

    static func shape(_ id: String, sent: Bool, runStart: Bool = true) -> UnevenRoundedRectangle {
        let c = corners(id, sent: sent, runStart: runStart)
        return UnevenRoundedRectangle(topLeadingRadius: c.0, bottomLeadingRadius: c.3, bottomTrailingRadius: c.2, topTrailingRadius: c.1)
    }
}

// Photo/video grids: same family, no side-specific corner and never a tail (Android gridShape).
func gridCorner(_ id: String) -> CGFloat {
    switch id { case "rounded": return 18; case "sober": return 4; case "tail": return 12; default: return 10 }
}

// The tail: from the bubble's square top corner, a point out to the side with a softened tip, its
// lower edge curving back into the bubble (Android bubbleTail). Drawn just outside the bubble.
struct BubbleTail: Shape {
    let sent: Bool
    func path(in rect: CGRect) -> Path {
        let tw: CGFloat = 7, th: CGFloat = 11, r: CGFloat = 2
        let w = rect.width
        func x(_ v: CGFloat) -> CGFloat { sent ? w + v : -v }
        var p = Path()
        p.move(to: CGPoint(x: x(-1), y: 0))
        p.addLine(to: CGPoint(x: x(tw - r), y: 0))
        p.addQuadCurve(to: CGPoint(x: x(tw - r * 0.8), y: r * 0.9), control: CGPoint(x: x(tw), y: 0))
        p.addQuadCurve(to: CGPoint(x: x(-1), y: th), control: CGPoint(x: x(tw * 0.35), y: th * 0.55))
        p.closeSubpath()
        return p
    }
}

enum DisplayMode {
    static let key = "coura.pref.navCompact"
}

// The bubble shape picker (Android BubbleShapePickerDialog): a short chat in the chosen shape on
// top, then the four styles with a small sample; applied on OK.
struct BubbleShapePicker: View {
    let onDone: () -> Void
    @State private var selected = BubbleShape.current

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onDone)
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    Spacer(minLength: 0)
                    previewBubble("Hey! How do you like the new colors? 🎨", sent: false)
                    previewBubble("Love them 😍", sent: true)
                }
                .padding(12)
                .frame(height: 150)
                .background(ChatBackground())
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 14).padding(.top, 14)
                .animation(.spring(response: 0.35, dampingFraction: 0.75), value: selected)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Bubble shape").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.bottom, 10)
                    ForEach(BubbleShape.ids, id: \.self) { id in
                        HStack(spacing: 16) {
                            ZStack {
                                if selected == id {
                                    Circle().fill(Palette.accentBlue)
                                    Circle().fill(.white).frame(width: 10, height: 10)
                                } else { Circle().stroke(Palette.border, lineWidth: 2) }
                            }
                            .frame(width: 22, height: 22)
                            Text(LocalizedStringKey(BubbleShape.label(id))).font(roboto(16)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            BubbleShape.shape(id, sent: true).fill(Palette.bubbleSent).frame(width: 34, height: 20)
                                .overlay(alignment: .topLeading) {
                                    if id == "tail" { BubbleTail(sent: true).fill(Palette.bubbleSent).frame(width: 34, height: 20) }
                                }
                        }
                        .padding(.vertical, 12).contentShape(Rectangle())
                        .onTapGesture { selected = id }
                        .accessibilityIdentifier("shape-" + id)
                    }
                    HStack(spacing: 16) {
                        Spacer()
                        Button(action: onDone) { Text("Cancel").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8) }
                        Button {
                            AccountSpace.current.defaults.set(selected, forKey: BubbleShape.key)
                            onDone()
                        } label: { Text("OK").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8) }
                        .accessibilityIdentifier("dialogOk")
                    }
                    .padding(.top, 10)
                }
                .padding(.horizontal, 24).padding(.vertical, 20)
            }
            .frame(width: 320)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
        }
    }

    private func previewBubble(_ text: String, sent: Bool) -> some View {
        HStack {
            if sent { Spacer() }
            HStack(alignment: .bottom, spacing: 8) {
                Text(LocalizedStringKey(text)).font(roboto(15)).foregroundStyle(sent ? .white : Palette.textWhite)
                Text("12:04").font(roboto(11)).foregroundStyle((sent ? Color.white : Palette.textWhite).opacity(0.6))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(BubbleShape.shape(selected, sent: sent).fill(sent ? Palette.bubbleSent : Palette.bubbleReceived))
            .background(alignment: .topLeading) {
                if selected == "tail" {
                    GeometryReader { g in BubbleTail(sent: sent).fill(sent ? Palette.bubbleSent : Palette.bubbleReceived).frame(width: g.size.width, height: g.size.height) }
                }
            }
            .frame(maxWidth: 250, alignment: sent ? .trailing : .leading)
            if !sent { Spacer() }
        }
    }
}

// Display mode (Android NavBarSizePickerDialog): a small sketch of the screen shows the choice —
// in compact, the bar labels go and your photo replaces "COURA" — then the two options.
struct DisplayModePicker: View {
    let onDone: () -> Void
    @AppStorage(DisplayMode.key) private var stored = false
    @State private var compact = AccountSpace.current.defaults.bool(forKey: DisplayMode.key)
    @EnvironmentObject var account: Account
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onDone)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            if compact {
                                mini(filled: true)
                                Spacer()
                            } else {
                                Text("COURA").font(roboto(15, .heavy)).foregroundStyle(scheme == .dark ? Palette.textWhite : Palette.appAccent)
                                Spacer()
                            }
                            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Palette.textWhite)
                            if !compact { mini(filled: false) }
                            Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 13)).foregroundStyle(Palette.textWhite)
                        }
                        .frame(height: 24).padding(.leading, 2)
                        .animation(.easeInOut(duration: 0.22), value: compact)
                        ForEach(0..<2, id: \.self) { _ in
                            HStack(spacing: 10) {
                                Circle().fill(Palette.border.opacity(0.5)).frame(width: 30, height: 30)
                                VStack(alignment: .leading, spacing: 5) {
                                    Capsule().fill(Palette.border.opacity(0.5)).frame(width: 70, height: 7)
                                    Capsule().fill(Palette.border.opacity(0.35)).frame(width: 150, height: 7)
                                }
                            }
                            .padding(.top, 10)
                        }
                        HStack {
                            ForEach(Array(["chats", "calls", "contacts", "coura"].enumerated()), id: \.offset) { i, tab in
                                VStack(spacing: 3) {
                                    TabIcon(tab: tab, tint: i == 0 && scheme != .dark ? Palette.appAccent : Palette.textWhite)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 14).fill(i == 0 ? (scheme == .dark ? Palette.fabDarkNavy : Palette.appAccent.opacity(0.3)) : .clear))
                                    if !compact {
                                        Text(LocalizedStringKey(["Chats", "Calls", "Contacts", "Files"][i])).font(roboto(10, .medium)).foregroundStyle(Palette.textWhite)
                                            .transition(.opacity.combined(with: .move(edge: .top)))
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.vertical, 8).padding(.top, 2)
                        .animation(.easeInOut(duration: 0.25), value: compact)
                    }
                    .padding(.horizontal, 12).padding(.top, 12)
                    .background(UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18).fill(Palette.bgDark2))
                }
                .padding(.horizontal, 22).padding(.top, 22)
                .background(scheme == .dark ? Palette.bgDark : Color(hex: 0xF4F5F6))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Display mode").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite)
                    Text("Compact shows only the icons at the bottom, and hides COURA at the top (your photo stays).")
                        .font(roboto(13.5)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.top, 6).padding(.bottom, 14)
                    ForEach([(false, "ctx.display.normal"), (true, "Compact")], id: \.0) { value, label in
                        HStack(spacing: 16) {
                            ZStack {
                                if compact == value {
                                    Circle().fill(Palette.accentBlue)
                                    Circle().fill(.white).frame(width: 10, height: 10)
                                } else { Circle().stroke(Palette.border, lineWidth: 2) }
                            }
                            .frame(width: 22, height: 22)
                            Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 12).contentShape(Rectangle())
                        .onTapGesture { compact = value }
                        .accessibilityIdentifier(value ? "mode-compact" : "mode-normal")
                    }
                    HStack(spacing: 16) {
                        Spacer()
                        Button(action: onDone) { Text("Cancel").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8) }
                        Button { stored = compact; onDone() } label: {
                            Text("OK").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8)
                        }
                        .accessibilityIdentifier("dialogOk")
                    }
                    .padding(.top, 10)
                }
                .padding(.horizontal, 24).padding(.vertical, 22)
            }
            .frame(width: 310)
            .background(Palette.bgDark2)
            .clipShape(RoundedRectangle(cornerRadius: 20))
        }
    }

    private func mini(filled: Bool) -> some View {
        let id = account.couraId ?? ""
        return ZStack {
            if filled { Circle().fill(AvatarColors.background(id, dark: scheme == .dark)) } else { Circle().stroke(Palette.textWhite.opacity(0.55), lineWidth: 1) }
            Text(profileInitials(name: account.displayName, id: id)).font(roboto(filled ? 9 : 7, .bold))
                .foregroundStyle(filled ? AvatarColors.text(id, dark: scheme == .dark) : Palette.textWhite.opacity(0.85))
        }
        .frame(width: filled ? 22 : 19, height: filled ? 22 : 19)
    }
}
