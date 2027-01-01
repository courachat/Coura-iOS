import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

// Polls in two-person chats and groups, as Android's PollSpec / PollCard / NewPollScreen. A poll
// travels with its message ("poll" beside the text in a chat, inside the group message in a group);
// votes are instructions ("poll_vote" / "group_poll_vote"), its author closes it ("poll_close").
struct PollSpec: Equatable {
    static let maxQuestion = 255, maxDescription = 500, maxOption = 100, maxOptions = 12, maxExplanation = 200, maxOther = 100

    var question: String
    var description = ""
    var options: [String]
    var multi = false
    var revote = true
    var shuffle = false
    var quiz: Int? = nil
    var explanation = ""
    var other = false
    var hideNames = true
    var endsAt: Int64? = nil
    var closedAt: Int64? = nil
    // Kept as received (other languages, photos): sent back unchanged when the poll is closed.
    var extra: [String: Any] = [:]

    static func == (a: PollSpec, b: PollSpec) -> Bool { a.json == b.json }

    // Other languages (multilingual channel, Android PollSpec.langs): same answers in the same
    // order, a blank text keeps the main one.
    struct LangText { var question = ""; var description = ""; var options: [String] = []; var explanation = "" }
    var langs: [String: LangText] {
        get {
            guard let l = extra["langs"] as? [String: Any] else { return [:] }
            var out: [String: LangText] = [:]
            for (code, v) in l where code.count >= 2 && code.count <= 3 && code.allSatisfy(\.isLowercase) {
                guard let t = v as? [String: Any] else { continue }
                let o = (t["o"] as? [Any]) ?? []
                out[code] = LangText(question: String((t["q"] as? String ?? "").prefix(PollSpec.maxQuestion)),
                                     description: String((t["d"] as? String ?? "").prefix(PollSpec.maxDescription)),
                                     options: options.indices.map { i in i < o.count ? String(((o[i] as? String) ?? "").prefix(PollSpec.maxOption)) : "" },
                                     explanation: String((t["expl"] as? String ?? "").prefix(PollSpec.maxExplanation)))
            }
            return out
        }
        set {
            guard !newValue.isEmpty else { extra["langs"] = nil; return }
            extra["langs"] = newValue.mapValues { t -> [String: Any] in
                var d: [String: Any] = ["q": t.question, "o": t.options]
                if !t.description.isEmpty { d["d"] = t.description }
                if !t.explanation.isEmpty { d["expl"] = t.explanation }
                return d
            }
        }
    }

    // The poll as a reader in this language sees it (votes still point to the same answers).
    func localized(_ lang: String?) -> PollSpec {
        guard let lang, let t = langs[lang] else { return self }
        var p = self
        if !t.question.isEmpty { p.question = t.question }
        if !t.description.isEmpty { p.description = t.description }
        p.options = options.indices.map { i in i < t.options.count && !t.options[i].isEmpty ? t.options[i] : options[i] }
        if !t.explanation.isEmpty { p.explanation = t.explanation }
        return p
    }

    var endTime: Int64? { [endsAt, closedAt].compactMap { $0 }.min() }

    var dict: [String: Any] {
        var o = extra
        o["q"] = question; o["o"] = options
        if !description.isEmpty { o["d"] = description }
        if multi { o["multi"] = true }
        if !revote { o["revote"] = false }
        if shuffle { o["shuffle"] = true }
        if let quiz { o["quiz"] = quiz; if !explanation.isEmpty { o["expl"] = explanation } }
        if other { o["other"] = true }
        if !hideNames { o["names"] = true }
        if let endsAt { o["ends"] = endsAt }
        if let closedAt { o["closed"] = closedAt }
        return o
    }
    var json: String { jsonString(dict) }

    // A received poll, checked: bounded texts, 2 to 12 answers, a quiz answer that exists.
    static func parse(_ o: [String: Any]?) -> PollSpec? {
        guard let o else { return nil }
        let clip: (String?, Int) -> String = { s, n in String((s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(n)) }
        let q = clip(o["q"] as? String, maxQuestion)
        // Each answer with its photo or video, so dropping an empty answer keeps them paired (Android).
        let rawMedia = o["om"] as? [Any]
        let pairs = ((o["o"] as? [Any]) ?? []).enumerated().map { (i, v) in (clip(v as? String, maxOption), rawMedia.flatMap { i < $0.count ? $0[i] : nil }) }
            .filter { !$0.0.isEmpty }.prefix(maxOptions)
        let options = pairs.map { $0.0 }
        guard !q.isEmpty, options.count >= 2 else { return nil }
        let multi = o["multi"] as? Bool ?? false
        let quizIdx = (o["quiz"] as? NSNumber)?.intValue
        let quiz = quizIdx.flatMap { $0 >= 0 && $0 < options.count && !multi ? $0 : nil }
        var extra: [String: Any] = [:]
        if let m = o["m"] { extra["m"] = m }
        if pairs.contains(where: { $0.1 != nil && !($0.1 is NSNull) }) { extra["om"] = pairs.map { $0.1 ?? NSNull() } }
        // Other languages, checked as Android: 2- or 3-letter codes, 30 at most, bounded texts, one
        // answer per main answer.
        if let l = o["langs"] as? [String: Any] {
            var langs: [String: Any] = [:]
            for code in l.keys.sorted() where code.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil && langs.count < 30 {
                guard let t = l[code] as? [String: Any] else { continue }
                let to = t["o"] as? [Any]
                langs[code] = ["q": clip(t["q"] as? String, maxQuestion), "d": clip(t["d"] as? String, maxDescription),
                               "o": options.indices.map { i in clip(to.flatMap { i < $0.count ? $0[i] as? String : nil }, maxOption) },
                               "expl": clip(t["expl"] as? String, maxExplanation)]
            }
            if !langs.isEmpty { extra["langs"] = langs }
        }
        return PollSpec(question: q, description: clip(o["d"] as? String, maxDescription), options: Array(options), multi: multi,
                        revote: o["revote"] as? Bool ?? true, shuffle: o["shuffle"] as? Bool ?? false, quiz: quiz,
                        explanation: quiz != nil ? clip(o["expl"] as? String, maxExplanation) : "",
                        other: o["other"] as? Bool ?? false, hideNames: !(o["names"] as? Bool ?? false),
                        endsAt: (o["ends"] as? NSNumber).map { $0.int64Value }.flatMap { $0 > 0 ? $0 : nil },
                        closedAt: (o["closed"] as? NSNumber).map { $0.int64Value }.flatMap { $0 > 0 ? $0 : nil }, extra: extra)
    }

    static func parse(json: String?) -> PollSpec? {
        guard let json, let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        return parse(o)
    }

    // The text apps from before polls show.
    var fallbackText: String {
        String(format: String(localized: "📊 Poll: %@ — update COURA to vote.", bundle: AppLanguage.bundle), question)
    }
}

struct PollVote: Codable, Equatable {
    var voter: String
    var choices: [Int]
    var other: Bool
    var otherText: String?
    var at: Int64
}

// Votes by scope ("c:<peer>" / "g:<group>") and message (Android PollVoteEntity).
@MainActor
final class PollStore: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: PollStore { AccountSpace.current.object(PollStore.self) { PollStore() } }
    let space = AccountSpace.current
    @Published private(set) var votes: [String: [PollVote]] = [:]   // "<scope>|<msg>"
    private let key = "coura.pollVotes"

    init() {
        if let d = AccountSpace.current.defaults.data(forKey: key), let v = try? JSONDecoder().decode([String: [PollVote]].self, from: d) { votes = v }
    }
    private func save() { if let d = try? JSONEncoder().encode(votes) { space.defaults.set(d, forKey: key) } }
    func reset() { votes = [:]; save() }

    func votes(_ scope: String, _ msg: String) -> [PollVote] { votes[scope + "|" + msg] ?? [] }

    // Android applyPollVote: not after its end, never older than the vote kept, a second vote only
    // when changing is allowed, answers that exist.
    @discardableResult
    func apply(_ scope: String, msg: String, poll: PollSpec, voter: String, choices: [Int], other: Bool, otherText: String?, at: Int64) -> Bool {
        if let end = poll.endTime, at / 1000 > end { return false }
        var list = votes(scope, msg)
        let current = list.first { $0.voter == voter }
        if let current, current.at >= at { return false }
        if let current, (!current.choices.isEmpty || current.other), !poll.revote { return false }
        var clean = [Int]()
        for c in choices where c >= 0 && c < poll.options.count && !clean.contains(c) { clean.append(c) }
        if !poll.multi { clean = Array(clean.prefix(1)) }
        let withOther = other && poll.other
        let text = otherText.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PollSpec.maxOther)) }
        list.removeAll { $0.voter == voter }
        list.append(PollVote(voter: voter, choices: clean, other: withOther, otherText: withOther && !(text ?? "").isEmpty ? text : nil, at: at))
        votes[scope + "|" + msg] = list
        save()
        return true
    }
}

// "New poll" (Android NewPollScreen): the question, its description, the answers (a new field once
// the last is filled), then the settings.
struct NewPollView: View {
    let showHideNames: Bool
    // The poll being edited (Android NewPollScreen initial): the screen filled with it, "Save".
    var initial: PollSpec? = nil
    // A multilingual channel: the "Other languages" line. lockMain: votes already counted, only the
    // languages can change (Android NewPollScreen multiLang / lockMain).
    var multiLang = false
    var lockMain = false
    let onDismiss: () -> Void
    let onSend: (PollSpec) -> Void
    // Each other language, with the main answers it was written against (to flag one to review).
    @State private var langDrafts: [String: PollLangDraft] = [:]
    @State private var showLangs = false
    @State private var question = ""
    @State private var description = ""
    @State private var answers: [String] = ["", ""]
    @State private var multi = false
    @State private var revote = true
    @State private var shuffle = false
    @State private var quiz = false
    @State private var quizAnswer: Int?
    @State private var explanation = ""
    @State private var other = false
    @State private var hideNames = true
    @State private var endsAt: Date?
    @State private var pickingEnd = false
    @State private var loaded = false
    // Photos or videos (Android PollMedia): the question's, and each answer's by its field.
    @State private var qMedia: PollPick?
    @State private var optMedia: [Int: PollPick] = [:]
    @State private var uploading = false
    // Reordering (Android): the answer held by its handle, the row height, the drag already applied.
    @State private var dragging: Int?
    @State private var rowHeight: CGFloat = 52
    @State private var dragUsed: CGFloat = 0

    private var filled: [String] { answers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
    private var ready: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && filled.count >= 2
            && (!quiz || (quizAnswer.map { $0 < answers.count && !answers[$0].trimmingCharacters(in: .whitespaces).isEmpty } ?? false))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onDismiss) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                Text(LocalizedStringKey(initial != nil ? "Edit the poll" : "New poll")).font(roboto(19, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
                Button { if ready && !uploading { send() } } label: {
                    if uploading { ProgressView().tint(Palette.appAccent).padding(.horizontal, 12) }
                    else { Text(LocalizedStringKey(initial != nil ? "Save" : "Send")).font(roboto(16, .semibold)).foregroundStyle(ready ? Palette.appAccent : Palette.textMuted).padding(.horizontal, 12) }
                }
                .disabled(!ready || uploading)
                .accessibilityIdentifier("pollSend")
            }
            .padding(.horizontal, 4).padding(.vertical, 6)
            .background(Palette.bgDark2)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    topNotes
                    Group {
                    section("Question")
                    HStack(alignment: .center, spacing: 4) {
                        field($question, "Ask a question", PollSpec.maxQuestion, multiline: true).accessibilityIdentifier("pollQuestion")
                        PollAttachSlot(pick: $qMedia, enabled: !lockMain)
                    }
                    field($description, "Add a description (optional)", PollSpec.maxDescription, multiline: true).padding(.top, 8)
                    section("Answers").padding(.top, 20)
                    if quiz { Text("Tap the circle of the right answer.").font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.bottom, 6) }
                    ForEach(answers.indices, id: \.self) { i in
                        HStack(spacing: 8) {
                            if quiz {
                                Button { if !answers[i].trimmingCharacters(in: .whitespaces).isEmpty { quizAnswer = i } } label: {
                                    ZStack {
                                        Circle().stroke(quizAnswer == i ? Color(hex: 0x16A34A) : Palette.textMuted, lineWidth: 2).frame(width: 20, height: 20)
                                        if quizAnswer == i { Circle().fill(Color(hex: 0x16A34A)).frame(width: 10, height: 10) }
                                    }
                                    .frame(width: 40, height: 40)
                                }
                                .buttonStyle(.plain)
                            }
                            field(Binding(get: { answers[i] }, set: { v in
                                answers[i] = String(v.prefix(PollSpec.maxOption))
                                // A new empty field once the last one is filled, up to 12.
                                if i == answers.count - 1, !answers[i].trimmingCharacters(in: .whitespaces).isEmpty, answers.count < PollSpec.maxOptions {
                                    answers.append("")
                                }
                            }), String(format: String(localized: "Answer %lld", bundle: AppLanguage.bundle), i + 1), PollSpec.maxOption, multiline: false)
                            .accessibilityIdentifier("pollAnswer\(i)")
                            if !answers[i].trimmingCharacters(in: .whitespaces).isEmpty || optMedia[i] != nil {
                                PollAttachSlot(pick: Binding(get: { optMedia[i] }, set: { optMedia[i] = $0 }), enabled: !lockMain)
                            }
                            // Reordering: hold the handle, then drag up or down.
                            if !answers[i].trimmingCharacters(in: .whitespaces).isEmpty && !lockMain {
                                Image(systemName: "line.3.horizontal").font(.system(size: 20)).foregroundStyle(Palette.textMuted)
                                    .frame(width: 32, height: 40).contentShape(Rectangle())
                                    .gesture(LongPressGesture(minimumDuration: 0.3).sequenced(before: DragGesture(minimumDistance: 0))
                                        .onChanged { v in
                                            guard case .second(true, let drag) = v else { return }
                                            if dragging == nil {
                                                dragging = i; dragUsed = 0
                                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                            }
                                            guard let from = dragging, let drag else { return }
                                            let steps = Int((drag.translation.height - dragUsed) / max(rowHeight, 1))
                                            let to = min(max(from + steps, 0), answers.count - 1)
                                            if to != from && !answers[to].trimmingCharacters(in: .whitespaces).isEmpty {
                                                moveAnswer(from, to)
                                                dragging = to
                                                dragUsed += CGFloat(to - from) * rowHeight
                                            }
                                        }
                                        .onEnded { _ in dragging = nil; dragUsed = 0 })
                            }
                        }
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 12).fill(dragging == i ? Palette.surfaceBg2 : .clear))
                        .background(GeometryReader { g in Color.clear.onAppear { if g.size.height > 0 { rowHeight = g.size.height } } })
                    }
                    let left = PollSpec.maxOptions - filled.count
                    if left > 0 {
                        Text(String(localized: "You can add \(left) more answers.", bundle: AppLanguage.bundle))
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                    }
                    }
                    .disabled(lockMain).opacity(lockMain ? 0.5 : 1)
                    Group {
                    section("Settings").padding(.top, 20)
                    VStack(spacing: 0) {
                        pollSwitch("Several answers", "Voters can choose several answers.", multi && !quiz, enabled: !quiz) { multi = $0 }
                        pollSwitch("Change one's vote", "Voters can change or take back their vote.", revote && !quiz, enabled: !quiz) { revote = $0 }
                        pollSwitch("Random order", "Answers show in a different order for each voter.", shuffle) { shuffle = $0 }
                        pollSwitch("Quiz mode", "One right answer, revealed after voting.", quiz) { quiz = $0; if !$0 { quizAnswer = nil } }
                        if quiz { field($explanation, "Explanation (optional)", PollSpec.maxExplanation, multiline: true).padding(.horizontal, 16).padding(.vertical, 4) }
                        pollSwitch("Add \"Other\"", "Voters can choose \"Other\" and say more if they wish.", other && !quiz, enabled: !quiz) { other = $0 }
                        if showHideNames { pollSwitch("Hide voters' names", "Only the totals are shown.", hideNames) { hideNames = $0 } }
                        pollSwitch("End date and time", endsAt.map { String(format: String(localized: "Ends %@", bundle: AppLanguage.bundle), pollTime(Int64($0.timeIntervalSince1970))) }
                                   ?? String(localized: "The poll closes on its own.", bundle: AppLanguage.bundle), endsAt != nil) { on in
                            if on { pickingEnd = true } else { endsAt = nil }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 16).fill(Palette.surfaceBg))
                    }
                    .disabled(lockMain).opacity(lockMain ? 0.5 : 1)
                }
                .padding(16)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .onAppear(perform: load)
        .sheet(isPresented: $showLangs) {
            PollLanguagesSheet(drafts: $langDrafts, question: question, description: description, answers: filled,
                               explanation: quiz ? explanation : "")
        }
        .sheet(isPresented: $pickingEnd) {
            PollEndPicker(initial: endsAt ?? Date().addingTimeInterval(86400)) { d in pickingEnd = false; if let d { endsAt = d } }
                .presentationDetents([.medium])
        }
    }

    // The lock note and the "Other languages" line, above the question.
    @ViewBuilder private var topNotes: some View {
        if lockMain {
            Text("Votes are already counted: only the languages can be changed.").font(roboto(13)).foregroundStyle(Palette.textMuted)
                .lineSpacing(3).padding(.bottom, 12)
        }
        // The poll in other languages: one line, the rest behind it.
        if multiLang {
            Button { showLangs = true } label: {
                HStack {
                    Text("Other languages").font(roboto(15)).foregroundStyle(Palette.appAccent)
                    Spacer()
                    Text(langDrafts.isEmpty ? String(localized: "None", bundle: AppLanguage.bundle) : String(langDrafts.count))
                        .font(roboto(14)).foregroundStyle(Palette.textMuted)
                }
                .padding(14).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
            }
            .buttonStyle(.plain).padding(.bottom, 16)
        }
    }

    // An answer moved: its picture and the quiz's right answer go with it.
    private func moveAnswer(_ from: Int, _ to: Int) {
        var rows = answers.indices.map { (text: answers[$0], media: optMedia[$0], right: quizAnswer == $0) }
        let r = rows.remove(at: from)
        rows.insert(r, at: to)
        answers = rows.map { $0.text }
        optMedia = [:]
        for (k, row) in rows.enumerated() { if let m = row.media { optMedia[k] = m } }
        if quizAnswer != nil { quizAnswer = rows.firstIndex { $0.right } }
    }

    private func load() {
        guard !loaded, let p = initial else { return }
        loaded = true
        question = p.question; description = p.description
        answers = p.options.count < PollSpec.maxOptions ? p.options + [""] : p.options
        multi = p.multi; revote = p.revote; shuffle = p.shuffle
        quiz = p.quiz != nil; quizAnswer = p.quiz; explanation = p.explanation
        other = p.other; hideNames = p.hideNames
        endsAt = p.endsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        langDrafts = p.langs.mapValues { PollLangDraft(text: $0, writtenFor: p.options) }
        qMedia = p.media.map { .remote($0) }
        for i in p.options.indices { if let m = p.optionMedia(i) { optMedia[i] = .remote(m) } }
    }

    // Photos and videos picked here go up first, then the poll leaves with their links.
    private func send() {
        let picks = [qMedia].compactMap { $0 } + optMedia.values
        guard picks.contains(where: { if case .local = $0 { return true }; return false }) else { onSend(build()); return }
        guard let sk = AccountSpace.current.privateKey() else { return }
        uploading = true
        Task {
            var q: PollMediaRef? = nil
            if let p = qMedia {
                guard let r = await PollMediaStore.shared.upload(p, accountSk: sk) else { failed(); return }
                q = r
            }
            var opts: [Int: PollMediaRef] = [:]
            for (i, p) in optMedia {
                guard let r = await PollMediaStore.shared.upload(p, accountSk: sk) else { failed(); return }
                opts[i] = r
            }
            uploading = false
            onSend(build(question: q, options: opts))
        }
    }

    private func failed() {
        uploading = false
        Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle))
    }

    private func build(question qm: PollMediaRef? = nil, options om: [Int: PollMediaRef]? = nil) -> PollSpec {
        let idx = quizAnswer.flatMap { qa -> Int? in
            let t = answers[qa].trimmingCharacters(in: .whitespacesAndNewlines)
            return filled.firstIndex(of: t)
        }
        return PollSpec(question: question.trimmingCharacters(in: .whitespacesAndNewlines),
                        description: description.trimmingCharacters(in: .whitespacesAndNewlines), options: filled,
                        multi: multi && !quiz, revote: revote && !quiz, shuffle: shuffle, quiz: quiz ? idx : nil,
                        explanation: quiz ? explanation.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                        other: other && !quiz, hideNames: !showHideNames || hideNames,
                        endsAt: endsAt.map { Int64($0.timeIntervalSince1970) }, closedAt: initial?.closedAt, extra: withMedia(extraOut, qm, om))
    }

    // The question's and the answers' media, by the answers kept (empty fields dropped).
    private func withMedia(_ base: [String: Any], _ qm: PollMediaRef?, _ om: [Int: PollMediaRef]?) -> [String: Any] {
        var e = base
        e["m"] = nil; e["om"] = nil
        let question: PollMediaRef? = qm ?? { if case .remote(let r) = qMedia { return r }; return nil }()
        if let question { e["m"] = question.dict }
        let kept = answers.indices.filter { !answers[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let list: [Any] = kept.map { i -> Any in
            if let r = om?[i] { return r.dict }
            if case .remote(let r) = optMedia[i] { return r.dict }
            return NSNull()
        }
        if list.contains(where: { !($0 is NSNull) }) { e["om"] = list }
        return e
    }

    // The languages written here when the conversation is multilingual; otherwise what is kept.
    private var extraOut: [String: Any] {
        var p = PollSpec(question: "", options: filled, extra: keptExtra)
        if multiLang { p.langs = langDrafts.mapValues { $0.text(count: filled.count) } }
        return p.extra
    }

    // What an edit keeps of the poll as received: its photo; the answers' photos and the other
    // languages only while the texts they go with are unchanged.
    private var keptExtra: [String: Any] {
        guard let p = initial else { return [:] }
        var e = [String: Any]()
        if let m = p.extra["m"] { e["m"] = m }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if filled == p.options, let om = p.extra["om"] { e["om"] = om }
        if filled == p.options, q == p.question, let l = p.extra["langs"] { e["langs"] = l }
        return e
    }

    private func section(_ t: LocalizedStringKey) -> some View {
        Text(t).font(roboto(14, .semibold)).foregroundStyle(Palette.appAccent).padding(.bottom, 8)
    }

    private func field(_ text: Binding<String>, _ hint: String, _ max: Int, multiline: Bool) -> some View {
        TextField("", text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(max)) }),
                  prompt: Text(LocalizedStringKey(hint)).foregroundColor(Palette.textMuted), axis: multiline ? .vertical : .horizontal)
            .font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(multiline ? 1...5 : 1...1)
            .textInputAutocapitalization(.sentences)
            .padding(.horizontal, 14).padding(.vertical, 13)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
    }

    private func pollSwitch(_ title: LocalizedStringKey, _ note: String, _ on: Bool, enabled: Bool = true, _ set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(roboto(16)).foregroundStyle(enabled ? Palette.textWhite : Palette.textMuted)
                Text(LocalizedStringKey(note)).font(roboto(13)).foregroundStyle(Palette.textMuted)
            }
            Spacer()
            CouraSwitch(isOn: Binding(get: { on }, set: { if enabled { set($0) } })).opacity(enabled ? 1 : 0.5)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

// A language being written: one field per answer, and the main answers it was written against.
struct PollLangDraft {
    var text: PollSpec.LangText
    var writtenFor: [String]
    func text(count: Int) -> PollSpec.LangText {
        var t = text
        t.options = (0..<count).map { $0 < text.options.count ? text.options[$0].trimmingCharacters(in: .whitespacesAndNewlines) : "" }
        t.question = t.question.trimmingCharacters(in: .whitespacesAndNewlines)
        t.description = t.description.trimmingCharacters(in: .whitespacesAndNewlines)
        t.explanation = t.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        return t
    }
}

// "Other languages" of a poll (Android's dialogs): the languages written, "To review" when the
// answers changed since, "Add a language", and each language's fields under the main texts.
struct PollLanguagesSheet: View {
    @Binding var drafts: [String: PollLangDraft]
    let question: String
    let description: String
    let answers: [String]
    let explanation: String
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var editing: String?
    // Same list and order as Android's POLL_LANGUAGES.
    static let codes = ["fr", "en", "es", "de", "pt", "ar", "ru", "zh", "hi", "it", "nl", "tr", "ja", "ko", "sw", "pl", "uk", "fa", "id", "vi"]
    static func name(_ code: String) -> String { AppLanguage.locale.localizedString(forLanguageCode: code)?.capitalized ?? code }

    var body: some View {
        NavigationStack {
            List {
                ForEach(drafts.keys.sorted(), id: \.self) { code in
                    Button { editing = code } label: {
                        HStack {
                            Text(Self.name(code)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            if drafts[code]?.writtenFor != answers { Text("To review").font(roboto(13)).foregroundStyle(Palette.danger) }
                            Image("coura_edit").renderingMode(.template).resizable().frame(width: 18, height: 18).foregroundStyle(Palette.textMuted)
                        }
                    }
                }
                Button { adding = true } label: { Text("+ Add a language").foregroundStyle(Palette.appAccent) }
            }
            .navigationTitle(Text("Other languages"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } } }
            .confirmationDialog(Text("+ Add a language"), isPresented: $adding) {
                ForEach(Self.codes.filter { drafts[$0] == nil }, id: \.self) { code in
                    Button(Self.name(code)) { editing = code }
                }
            }
            .sheet(item: Binding(get: { editing.map { LangCode(code: $0) } }, set: { editing = $0?.code })) { l in
                PollLanguageEditor(code: l.code, draft: drafts[l.code] ?? PollLangDraft(text: .init(options: Array(repeating: "", count: answers.count)), writtenFor: []),
                                   question: question, description: description, answers: answers, explanation: explanation,
                                   onSave: { d in drafts[l.code] = d; editing = nil },
                                   onDelete: drafts[l.code] == nil ? nil : { drafts[l.code] = nil; editing = nil })
            }
        }
    }
    private struct LangCode: Identifiable { let code: String; var id: String { code } }
}

private struct PollLanguageEditor: View {
    let code: String
    @State var draft: PollLangDraft
    let question: String
    let description: String
    let answers: [String]
    let explanation: String
    let onSave: (PollLangDraft) -> Void
    let onDelete: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                TextField(question, text: $draft.text.question, axis: .vertical)
                if !description.isEmpty { TextField(description, text: $draft.text.description, axis: .vertical) }
                ForEach(answers.indices, id: \.self) { i in
                    TextField(answers[i], text: Binding(get: { i < draft.text.options.count ? draft.text.options[i] : "" },
                                                        set: { v in
                                                            while draft.text.options.count <= i { draft.text.options.append("") }
                                                            draft.text.options[i] = String(v.prefix(PollSpec.maxOption))
                                                        }))
                }
                if !explanation.isEmpty { TextField(explanation, text: $draft.text.explanation, axis: .vertical) }
                if let onDelete {
                    Button(role: .destructive) { onDelete() } label: { Text("Delete") }
                }
            }
            .navigationTitle(Text(PollLanguagesSheet.name(code)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Cancel", bundle: AppLanguage.bundle)) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Save", bundle: AppLanguage.bundle)) { var d = draft; d.writtenFor = answers; onSave(d) }
                }
            }
        }
    }
}

// Date then time, in the future only.
private struct PollEndPicker: View {
    let initial: Date
    let onDone: (Date?) -> Void
    @State private var date = Date()
    var body: some View {
        VStack(spacing: 12) {
            DatePicker("", selection: $date, in: Date().addingTimeInterval(120)..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.wheel).labelsHidden()
            HStack {
                Button { onDone(nil) } label: { Text("Cancel").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue) }
                Spacer()
                Button { onDone(date) } label: { Text("OK").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue) }
            }
            .padding(.horizontal, 24)
        }
        .padding(.vertical, 16)
        .onAppear { date = initial }
    }
}

func pollTime(_ secs: Int64) -> String {
    let f = DateFormatter()
    f.locale = AppLanguage.locale
    f.dateStyle = .medium; f.timeStyle = .short
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(secs)))
}

// The poll in the conversation (Android PollCard). Results show once I voted, to its author, and to
// everyone once it is over. One answer: a tap votes; several: tick, then "Vote".
struct PollCard: View {
    let spec: PollSpec
    let votes: [PollVote]
    let myId: String
    let isAuthor: Bool
    let shuffleSeed: String
    var onBubble = false
    // Who a voter is, for the results page (names show unless the poll hides them).
    var voterName: (String) -> String = { roomPseudonym($0) }
    // A channel member admitted after this poll (§7.4): the results and one line, no vote.
    var laterMember = false
    // Who opens the full results (Android canSeeVoters): everyone in a chat or a group, a channel's
    // creator and administrators only.
    var canSeeVoters = true
    let onVote: ([Int], Bool, String) -> Void
    @State private var seeVotes = false
    @State private var picked: Set<Int> = []
    @State private var otherPicked = false
    @State private var otherDraft = ""
    @State private var askOther = false
    @State private var viewing: PollMediaRef?

    var body: some View {
        let ink: Color = onBubble ? .white : Palette.textWhite
        let inkMuted: Color = onBubble ? Color.white.opacity(0.75) : Palette.textMuted
        let accent: Color = onBubble ? .white : Palette.accentBlue
        let now = Int64(TrustedClock.now)
        let over = spec.endTime.map { $0 <= now } ?? false
        let mine = votes.first { $0.voter == myId && (!$0.choices.isEmpty || $0.other) }
        let showResults = mine != nil || isAuthor || over || laterMember
        let counted = votes.filter { !$0.choices.isEmpty || $0.other }
        let total = counted.count
        let canVote = !over && !laterMember && (mine == nil || spec.revote)
        VStack(alignment: .leading, spacing: 0) {
            // The question's photo or video, above it (Android PollMediaPicture, banner).
            if let m = spec.media {
                let ratio = m.w > 0 && m.h > 0 ? min(max(CGFloat(m.w) / CGFloat(m.h), 0.75), 2) : 1.6
                PollMediaPicture(pick: .remote(m)).frame(maxWidth: .infinity).aspectRatio(ratio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10)).padding(.bottom, 8)
                    .contentShape(Rectangle()).onTapGesture { viewing = m }
            }
            Text(spec.question).font(roboto(17, .bold)).foregroundStyle(ink)
            if !spec.description.isEmpty { Text(spec.description).font(roboto(14)).foregroundStyle(ink.opacity(0.85)).padding(.top, 4) }
            Text(kindText).font(roboto(12)).foregroundStyle(inkMuted).padding(.top, 4)
            if laterMember {
                Text("Open to members who joined before this poll.").font(roboto(12)).foregroundStyle(inkMuted).padding(.top, 4)
            }
            VStack(spacing: 0) {
                ForEach(order, id: \.self) { i in
                    let selected = picked.contains(i) || (mine?.choices.contains(i) ?? false) && picked.isEmpty && !spec.multi
                    let right: Bool? = spec.quiz != nil && showResults ? (i == spec.quiz ? true : (selected ? false : nil)) : nil
                    row(spec.options[i], media: spec.optionMedia(i), count: counted.filter { $0.choices.contains(i) }.count, total: total, selected: selected || (spec.multi && picked.contains(i)),
                        right: right, showResults: showResults, ink: ink, inkMuted: inkMuted, accent: accent, over: over) {
                        guard canVote else { return }
                        if spec.multi { if picked.contains(i) { picked.remove(i) } else { picked.insert(i) } }
                        else { onVote([i], false, "") }
                    }
                }
                if spec.other {
                    row(String(localized: "Other", bundle: AppLanguage.bundle), count: counted.filter(\.other).count, total: total,
                        selected: otherPicked || (mine?.other ?? false), right: nil, showResults: showResults, ink: ink, inkMuted: inkMuted,
                        accent: accent, over: over) {
                        guard canVote else { return }
                        if spec.multi && otherPicked { otherPicked = false } else { askOther = true }
                    }
                }
            }
            .padding(.top, 8)
            if spec.multi && canVote && (!picked.isEmpty || otherPicked) && (picked != Set(mine?.choices ?? []) || otherPicked != (mine?.other ?? false)) {
                Button { onVote(picked.sorted(), otherPicked, otherPicked ? otherDraft : "") } label: {
                    Text("Vote").font(roboto(14, .semibold)).foregroundStyle(onBubble ? .white : Palette.appAccent).padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }
            if spec.quiz != nil && showResults && !spec.explanation.isEmpty {
                Text(spec.explanation).font(roboto(13)).foregroundStyle(ink.opacity(0.85)).padding(.top, 6)
            }
            HStack {
                Text(total == 0 ? String(localized: "No votes yet", bundle: AppLanguage.bundle)
                     : total == 1 ? String(localized: "1 vote", bundle: AppLanguage.bundle) : String(format: String(localized: "%lld votes", bundle: AppLanguage.bundle), total))
                    .font(roboto(12)).foregroundStyle(inkMuted)
                Spacer()
                Text(over ? String(localized: "Poll closed", bundle: AppLanguage.bundle)
                     : spec.endsAt.map { String(format: String(localized: "Ends %@", bundle: AppLanguage.bundle), pollTime($0)) } ?? "")
                    .font(roboto(12)).foregroundStyle(inkMuted)
            }
            .padding(.top, 6)
            // "See results" alone, centered (Android).
            if canSeeVoters && total > 0 {
                Text("See results").font(roboto(13)).foregroundStyle(accent)
                    .padding(.vertical, 8).frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { seeVotes = true }
                    .accessibilityIdentifier("pollSeeVotes")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .onAppear { if let mine, spec.multi { picked = Set(mine.choices); otherPicked = mine.other; otherDraft = mine.otherText ?? "" } }
        .fullScreenCover(item: Binding(get: { viewing.map { PollViewing(ref: $0) } }, set: { viewing = $0?.ref })) { v in
            PollMediaFullScreen(ref: v.ref) { viewing = nil }
        }
        .sheet(isPresented: $seeVotes) {
            PollResultsView(spec: spec, counted: votes.filter { !$0.choices.isEmpty || $0.other }, showVoters: canSeeVoters && !spec.hideNames, isAuthor: isAuthor, voterName: voterName)
        }
        .overlay {
            if askOther {
                OtherAnswerDialog(initial: mine?.otherText ?? "", multi: spec.multi, onCancel: { askOther = false }) { t in
                    askOther = false
                    if spec.multi { otherPicked = true; otherDraft = t } else { onVote([], true, t) }
                }
            }
        }
    }

    private var order: [Int] {
        let idx = Array(spec.options.indices)
        guard spec.shuffle else { return idx }
        var g = SeededRandom(seed: SHA256.hash(data: Data(shuffleSeed.utf8)).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        return idx.shuffled(using: &g)
    }

    private var kindText: String {
        var parts = [String(localized: spec.quiz != nil ? "Quiz" : spec.multi ? "Several answers" : "One answer", bundle: AppLanguage.bundle)]
        if spec.hideNames { parts.append(String(localized: "Names hidden", bundle: AppLanguage.bundle)) }
        return parts.joined(separator: " · ")
    }

    private func row(_ label: String, media: PollMediaRef? = nil, count: Int, total: Int, selected: Bool, right: Bool?, showResults: Bool,
                     ink: Color, inkMuted: Color, accent: Color, over: Bool, tap: @escaping () -> Void) -> some View {
        let pct = total > 0 ? Double(count) / Double(total) : 0
        let tint: Color = right == true ? Color(hex: 0x16A34A) : right == false ? Palette.danger : accent
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                ZStack {
                    let shape = spec.multi ? AnyShape(RoundedRectangle(cornerRadius: 5)) : AnyShape(Circle())
                    if selected { shape.fill(tint) } else { shape.stroke(inkMuted, lineWidth: 2) }
                    if selected { Image("mi_check").renderingMode(.template).resizable().frame(width: 15, height: 15).foregroundStyle(onBubble && right == nil ? Palette.bubbleSent : .white) }
                }
                .frame(width: 22, height: 22)
                // An answer's photo or video, a small square before its text; a tap shows it.
                if let media {
                    PollMediaPicture(pick: .remote(media), playSize: 12).frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .onTapGesture { viewing = media }
                }
                Text(label).font(roboto(15)).foregroundStyle(ink).frame(maxWidth: .infinity, alignment: .leading)
                if showResults { Text("\(Int(pct * 100)) % · \(count)").font(roboto(13)).foregroundStyle(inkMuted) }
            }
            if showResults {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3).fill(inkMuted.opacity(onBubble ? 0.35 : 0.25))
                        RoundedRectangle(cornerRadius: 3).fill(right == true || (spec.quiz != nil && over && right != false) ? Color(hex: 0x16A34A) : accent)
                            .frame(width: g.size.width * pct)
                    }
                }
                .frame(height: 5).padding(.leading, 32)
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
    }
}

private struct OtherAnswerDialog: View {
    let initial: String
    let multi: Bool
    let onCancel: () -> Void
    let onOk: (String) -> Void
    @State private var text = ""
    var body: some View {
        MaterialAlert(title: "Other", confirm: multi ? "OK" : "Vote", titleSize: 20, onDismiss: onCancel,
                      onConfirm: { onOk(text.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
            TextField("", text: Binding(get: { text }, set: { text = String($0.prefix(PollSpec.maxOther)) }),
                      prompt: Text("Say more (optional)").foregroundColor(Palette.textMuted), axis: .vertical)
                .font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(1...5)
                .padding(.horizontal, 14).padding(.vertical, 13)
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
        }
        .onAppear { text = initial }
    }
}

// A stable order per poll and voter.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}


// A poll's results (Android PollResultsScreen): each answer with its votes and share, the voters
// when names are shown, "Other" answers (their texts for the author), sorted by order or by votes.
struct PollResultsView: View {
    let spec: PollSpec
    let counted: [PollVote]
    let showVoters: Bool
    let isAuthor: Bool
    let voterName: (String) -> String
    // The conversation, group or channel, named in an exported report.
    var source = ""
    @State private var byVotes = false
    @State private var export: ExportDoc?
    @State private var exportName = ""
    @State private var exportType: UTType = .pdf
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let total = counted.count
        var rows: [(String, [PollVote])] = spec.options.indices.map { i in (spec.options[i], counted.filter { $0.choices.contains(i) }) }
        if spec.other { rows.append((String(localized: "Other", bundle: AppLanguage.bundle), counted.filter(\.other))) }
        if byVotes { rows.sort { $0.1.count > $1.1.count } }
        let now = Int64(TrustedClock.now)
        let over = spec.endTime.map { $0 <= now } ?? false
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(spec.question).font(roboto(18, .bold)).foregroundStyle(Palette.textWhite)
                    HStack {
                        Text(String(localized: "\(total) voters", bundle: AppLanguage.bundle))
                        Text("·")
                        (over ? Text("Poll closed") : Text("Open"))
                    }
                    .font(roboto(13)).foregroundStyle(Palette.textMuted)
                    Picker("", selection: $byVotes) {
                        Text("Poll order").tag(false)
                        Text("Most votes").tag(true)
                    }
                    .pickerStyle(.segmented)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        let pct = total == 0 ? 0 : Double(row.1.count) / Double(total)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(row.0).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
                                Spacer()
                                Text("\(Int(pct * 100)) % · \(row.1.count)").font(roboto(13)).foregroundStyle(Palette.textMuted)
                            }
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Palette.surfaceBg2)
                                    Capsule().fill(Palette.accentBlue).frame(width: g.size.width * pct)
                                }
                            }
                            .frame(height: 6)
                            if showVoters {
                                ForEach(row.1, id: \.voter) { v in
                                    HStack(spacing: 8) {
                                        ProfileAvatar(id: v.voter, name: voterName(v.voter), size: 26, fontSize: 10)
                                        Text(voterName(v.voter)).font(roboto(13)).foregroundStyle(Palette.textWhite)
                                        if isAuthor, let t = v.otherText, !t.isEmpty, v.other {
                                            Text("— " + t).font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(2)
                                        }
                                    }
                                }
                            } else if isAuthor {
                                ForEach(row.1.compactMap { $0.other ? $0.otherText : nil }, id: \.self) { t in
                                    Text("“" + t + "”").font(roboto(13)).foregroundStyle(Palette.textMuted)
                                }
                            }
                        }
                        .padding(14).background(RoundedRectangle(cornerRadius: 14).fill(Palette.bgDark2))
                    }
                }
                .padding(20)
            }
            .background(Palette.bgDark.ignoresSafeArea())
            .navigationTitle(String(localized: "Results", bundle: AppLanguage.bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") } }
                // Export, never a name: the whole report as a PDF, or the figures as a CSV.
                if total > 0 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("PDF — full report") { makeExport(pdf: true, rows: rows, total: total, over: over) }
                            Button("CSV — figures for a spreadsheet") { makeExport(pdf: false, rows: rows, total: total, over: over) }
                        } label: { Text("Export") }
                        .accessibilityIdentifier("pollExport")
                    }
                }
            }
            .fileExporter(isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }), document: export,
                          contentType: exportType, defaultFilename: exportName) { r in
                if case .success = r { Toast.shared.show("File saved.") }
            }
        }
    }

    private func makeExport(pdf: Bool, rows: [(String, [PollVote])], total: Int, over: Bool) {
        let colored = rows.enumerated().map { i, r in PollExport.Row(label: r.0, votes: r.1.count, color: PollExport.palette[i % PollExport.palette.count]) }
        if pdf {
            let votes = rows.reduce(0) { $0 + $1.1.count }
            let status = over ? String(localized: "Poll closed", bundle: AppLanguage.bundle) : String(localized: "Open", bundle: AppLanguage.bundle)
            let figures = String(localized: "\(total) voters", bundle: AppLanguage.bundle) + " · " + String(votes)
            let others = isAuthor ? counted.compactMap { $0.other ? $0.otherText : nil }.filter { !$0.isEmpty } : []
            export = ExportDoc(data: PollExport.pdf(spec: spec, source: source, status: status, figures: figures, voters: total,
                                                    total: total, rows: colored, otherTexts: others))
            exportType = .pdf
            exportName = PollExport.fileName(spec, ext: "pdf")
        } else {
            export = ExportDoc(data: PollExport.csv(colored, total: total))
            exportType = .commaSeparatedText
            exportName = PollExport.fileName(spec, ext: "csv")
        }
    }
}

private struct PollViewing: Identifiable { let ref: PollMediaRef; var id: String { ref.url } }
