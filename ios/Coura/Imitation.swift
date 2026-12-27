import SwiftUI

// Names imitating COURA (a channel calling itself "COURA Officiel", an account "COURA Support"),
// as Android's Imitation.kt: only the official channel is COURA, recognized by its key, never by a
// name or a picture anyone can copy. Such names get a plain warning, so nobody is fooled.

let unofficialOrange = Color(hex: 0xF59E0B)

// Look-alike letters from other alphabets and digits, mapped to the Latin letters they imitate.
private let lookalikes: [Character: Character] = [
    "с": "c", "С": "c", "ϲ": "c", "Ϲ": "c",
    "о": "o", "О": "o", "ο": "o", "Ο": "o", "σ": "o", "0": "o", "º": "o", "°": "o",
    "υ": "u", "Υ": "u", "μ": "u", "ц": "u", "ս": "u",
    "г": "r", "ʀ": "r", "ꭇ": "r",
    "а": "a", "А": "a", "α": "a", "Α": "a", "4": "a", "@": "a",
]

// Ordinary words that start like "coura" (courage, courant, couramment…).
private let couraWords = ["courag", "courant", "couram"]

// True when one of the name's words, once accents and look-alike letters are set aside, is "coura"
// alone or at its start (COURA, COURAOfficiel, CΟURA with a Greek O, Ç0URA), or when single
// letters spell it out (C.O.U.R.A, C O U R A).
func imitatesCoura(_ name: String) -> Bool {
    let noAccents = name.decomposedStringWithCanonicalMapping.unicodeScalars
        .filter { !CharacterSet.nonBaseCharacters.contains($0) }
    let folded = String(String.UnicodeScalarView(noAccents)).map { c -> Character in
        lookalikes[c] ?? (c.lowercased().first ?? c)
    }
    var words: [String] = []
    var cur = ""
    for c in folded {
        if c.isLetter { cur.append(c) } else if !cur.isEmpty { words.append(cur); cur = "" }
    }
    if !cur.isEmpty { words.append(cur) }
    // Runs of single letters joined into one word.
    var merged: [String] = []
    var run = ""
    for w in words {
        if w.count == 1 { run += w } else {
            if !run.isEmpty { merged.append(run); run = "" }
            merged.append(w)
        }
    }
    if !run.isEmpty { merged.append(run) }
    return merged.contains { w in w.hasPrefix("coura") && !couraWords.contains { w.hasPrefix($0) } }
}

// A channel imitating COURA: any channel but the official one with such a name.
func isCouraImitation(channelId: String, name: String) -> Bool {
    channelId != OfficialChannel.channelId && imitatesCoura(name)
}

// Short, orange (under a channel's name, beside a name in the list).
struct UnofficialLabel: View {
    let text: LocalizedStringKey
    var size: CGFloat = 13
    var body: some View {
        Text(text).font(roboto(size, .semibold)).foregroundStyle(unofficialOrange).lineLimit(1)
    }
}

// A fuller notice (join screen, conversation): an orange-tinted box.
struct UnofficialNotice: View {
    let text: LocalizedStringKey
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").font(.system(size: 16)).foregroundStyle(unofficialOrange)
            Text(text).font(roboto(13)).foregroundStyle(unofficialOrange).lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(unofficialOrange.opacity(0.12)))
    }
}
