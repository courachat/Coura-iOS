import SwiftUI

// Mentions in groups (Android ChatMentions.kt): "@" typed at the start of a word lists everyone
// ("@everyone", in each phone's language) and the members; the one tapped goes in as "@Name".
// Who is mentioned travels with the message ("mentions": [{id, n}]); they get "📣 New mention" over
// the notification, and in a muted group no notification but an "@" by the group in the list until
// it is opened. Each phone shows the name it gives the member (their id otherwise); the mention of
// me has a light blue background.

let mentionEveryoneId = "*"

// The "@Name" of the group on screen (name → member id), shown in color in the bubbles.
enum MentionHighlight {
    nonisolated(unsafe) static var targets: [String: String] = [:]
    nonisolated(unsafe) static var selfId: String?
}

// Where each "@Name" of these names sits in the text, longest names first (so "@Ana Maria" wins
// over "@Ana"), not glued to a letter or digit on either side.
func mentionRanges(_ text: String, _ names: [String]) -> [Range<String.Index>] {
    guard text.contains("@"), !names.isEmpty else { return [] }
    var taken: [Range<String.Index>] = []
    for name in names.filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
        var from = text.startIndex
        while let r = text.range(of: "@" + name, options: .caseInsensitive, range: from..<text.endIndex) {
            let before: Character = r.lowerBound == text.startIndex ? " " : text[text.index(before: r.lowerBound)]
            let after: Character = r.upperBound == text.endIndex ? " " : text[r.upperBound]
            if !before.isLetter && !before.isNumber && !after.isLetter && !after.isNumber && !taken.contains(where: { $0.overlaps(r) }) {
                taken.append(r)
            }
            from = r.upperBound
        }
    }
    return taken
}

func containsMention(_ text: String, _ name: String) -> Bool { !mentionRanges(text, [name]).isEmpty }

// A received group text as this phone shows it: each "@Name" its author wrote becomes "@" and the
// name this phone gives that member (mine for me), or their COURA id when it gives none.
func localizeMentions(_ text: String, _ mentions: [[String: String]], myId: String, myName: String?, everyone: String,
                      localName: (String) -> String?) -> String {
    var out = text
    for m in mentions {
        guard let written = m["n"], !written.isEmpty, let id = m["id"] else { continue }
        let mine = id == mentionEveryoneId ? everyone : id == myId ? myName : localName(id)
        guard let local = (mine?.isEmpty == false ? mine : nil) ?? (id.isEmpty ? nil : id), local != written,
              let r = mentionRanges(out, [written]).first else { continue }
        out.replaceSubrange(r, with: "@" + local)
    }
    return out
}

// The "@word" being typed at the end of the text (where the "@" is, what follows it), or nil.
func mentionInProgress(_ text: String) -> (at: String.Index, typed: String)? {
    guard let at = text.lastIndex(of: "@") else { return nil }
    if at != text.startIndex, !text[text.index(before: at)].isWhitespace { return nil }
    let typed = String(text[text.index(after: at)...])
    if typed.count > 30 || typed.contains("\n") { return nil }
    return (at, typed)
}

// Groups where someone mentioned me since I last opened them (the "@" in the list).
@MainActor
final class MentionFlags: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: MentionFlags { AccountSpace.current.object(MentionFlags.self) { MentionFlags() } }
    let space = AccountSpace.current
    private static let key = "coura.mentions"
    @Published private(set) var groups: Set<String> = Set(AccountSpace.current.defaults.stringArray(forKey: key) ?? [])
    func set(_ gid: String) { guard !groups.contains(gid) else { return }; groups.insert(gid); save() }
    func clear(_ gid: String) { guard groups.contains(gid) else { return }; groups.remove(gid); save() }
    private func save() { space.defaults.set(Array(groups), forKey: Self.key) }
}

// The members matching what is typed after "@", above the writing field. Tapping one writes "@Name ".
struct MentionSuggestions: View {
    @Binding var text: String
    let members: [(id: String, name: String)]
    var body: some View {
        if let typing = mentionInProgress(text) {
            let everyone = String(localized: "everyone", bundle: AppLanguage.bundle)
            let typed = typing.typed
            let showEveryone = typed.isEmpty || everyone.lowercased().hasPrefix(typed.lowercased())
            let shown = Array(members.filter { !$0.name.isEmpty && (typed.isEmpty || $0.name.localizedCaseInsensitiveContains(typed)) }
                .enumerated().sorted { (x, y) in
                    // Names starting with what is typed first, the rest in their order (Android sortedBy).
                    let px = x.element.name.lowercased().hasPrefix(typed.lowercased()), py = y.element.name.lowercased().hasPrefix(typed.lowercased())
                    return px != py ? px : x.offset < y.offset
                }.map(\.element).prefix(5))
            if showEveryone || !shown.isEmpty {
                VStack(spacing: 0) {
                    Rectangle().fill(Palette.border).frame(height: 1)
                    if showEveryone {
                        row { Image(systemName: "person.3").font(.system(size: 18)).foregroundStyle(Palette.textWhite).frame(width: 32, height: 32) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(everyone).font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(1)
                                Text("Mention all the group's members").font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            }
                        } action: { write(everyone, at: typing.at) }
                    }
                    ForEach(shown, id: \.id) { m in
                        row { ProfileAvatar(id: m.id, name: m.name, size: 32, fontSize: 12) } label: {
                            Text(m.name).font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(1)
                        } action: { write(m.name, at: typing.at) }
                    }
                }
                .background(Palette.bgDark2)
            }
        }
    }

    private func row<I: View, L: View>(@ViewBuilder icon: () -> I, @ViewBuilder label: () -> L, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) { icon(); label(); Spacer() }
                .padding(.horizontal, 16).padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func write(_ word: String, at: String.Index) {
        guard at < text.endIndex else { return }
        text.replaceSubrange(at..., with: "@" + word + " ")
    }
}
