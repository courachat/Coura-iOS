import SwiftUI

// Disguise mode (Android DisguiseManager, NotepadScreen, TodoScreen): COURA shows up as a harmless
// app — its icon becomes a notepad's or a task list's, and it opens on a working notepad or task
// list. Three quick taps on the title, then the phone's authentication (or the COURA code), open
// COURA itself. Turning it on needs a protection, otherwise nobody could ever get back in.
@MainActor
final class Disguise: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: Disguise { AccountSpace.current.object(Disguise.self) { Disguise() } }
    let space = AccountSpace.current
    static let typeKey = "coura.disguise.type", prevIconKey = "coura.disguise.prevIcon"
    enum Kind: String { case notepad, todo }

    @Published private(set) var kind: Kind? = AccountSpace.current.defaults.string(forKey: typeKey).flatMap(Kind.init)
    // Shown until COURA is opened from it; again each time the app comes back.
    @Published var covering = AccountSpace.current.defaults.string(forKey: typeKey) != nil

    func enable(_ k: Kind) {
        if kind == nil { space.defaults.set(UIApplication.shared.alternateIconName ?? "", forKey: Self.prevIconKey) }
        kind = k
        space.defaults.set(k.rawValue, forKey: Self.typeKey)
        space.defaults.set(true, forKey: "coura.pref.disguiseMode")
        UIApplication.shared.setAlternateIconName(k == .notepad ? "AppIcon-Notepad" : "AppIcon-Todo")
        Toast.shared.show("✓ Disguise enabled — restart the app to see the new icon")
    }

    func disable() {
        kind = nil
        covering = false
        space.defaults.removeObject(forKey: Self.typeKey)
        space.defaults.set(false, forKey: "coura.pref.disguiseMode")
        let prev = space.defaults.string(forKey: Self.prevIconKey) ?? ""
        UIApplication.shared.setAlternateIconName(prev.isEmpty ? nil : prev)
        Toast.shared.show("✓ Disguise mode turned off")
    }

    func backToCover() { if kind != nil { covering = true } }
}

// The cover in front of COURA while disguised.
struct DisguiseCover: View {
    @ObservedObject var disguise = Disguise.shared
    @State private var askPin = false

    var body: some View {
        Group {
            if askPin {
                PinEntryView(onUnlocked: { askPin = false; disguise.covering = false; AppLock.shared.locked = false }, onCancel: { askPin = false })
            } else if disguise.kind == .todo {
                TodoCoverView(onSecret: open)
            } else {
                NotepadCoverView(onSecret: open)
            }
        }
    }

    // The phone's authentication, else the COURA code.
    private func open() {
        if AppLock.hasDeviceSecurity {
            Task {
                if await AppLock.authenticate(reason: String(localized: "Authenticate to continue", bundle: AppLanguage.bundle)) {
                    disguise.covering = false; AppLock.shared.locked = false
                }
            }
        } else if AppLock.shared.hasPin {
            askPin = true
        } else {
            // Should not happen (the disguise needs a protection first); defensive, as Android.
            Toast.shared.show("⚠ No security code set — action not possible")
        }
    }
}

// Three taps within 0.8 s each on the title.
private struct SecretTitle: View {
    let title: LocalizedStringKey
    let onSecret: () -> Void
    @State private var taps = 0
    @State private var last = Date.distantPast
    var body: some View {
        Text(title).font(roboto(24, .bold)).foregroundStyle(Palette.textWhite)
            .contentShape(Rectangle())
            .onTapGesture {
                let now = Date()
                taps = now.timeIntervalSince(last) < 0.8 ? taps + 1 : 1
                last = now
                if taps >= 3 { taps = 0; onSecret() }
            }
            .accessibilityIdentifier("disguiseTitle")
    }
}

// MARK: Notes

struct CoverNote: Codable, Identifiable, Equatable {
    var id: String; var title: String; var body: String; var pinned: Bool; var at: Int64
    var color: String? = nil
    var archived: Bool? = nil
}

// Android notePalette: the stored name and its card color.
let coverNoteColors: [(String, UInt32)] = [("default", 0x161b22), ("red", 0x3d1f1f), ("orange", 0x3d2e1f), ("yellow", 0x3d3a1f),
                                           ("green", 0x1f3d24), ("teal", 0x1f3d3a), ("blue", 0x1f2c3d), ("purple", 0x2e1f3d), ("pink", 0x3d1f33)]
func coverNoteColor(_ name: String?) -> Color { Color(hex: coverNoteColors.first { $0.0 == (name ?? "default") }?.1 ?? 0x161b22) }

struct NotepadCoverView: View {
    let onSecret: () -> Void
    @AppStorage("coura.cover.notes") private var raw: Data = Data()
    @State private var editing: CoverNote?
    @State private var query = ""
    @State private var showArchive = false
    @State private var deleteAll = false
    @State private var exportText: String?
    // Android's grid / list switch beside the menu.
    @State private var gridView = true

    private var notes: [CoverNote] { (try? JSONDecoder().decode([CoverNote].self, from: raw)) ?? [] }
    private func save(_ list: [CoverNote]) { raw = (try? JSONEncoder().encode(list)) ?? Data() }

    var body: some View {
        let shown = notes.filter { ($0.archived ?? false) == showArchive }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.body.localizedCaseInsensitiveContains(query) }
            .sorted { $0.at > $1.at }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SecretTitle(title: showArchive ? "Archive" : "Notes", onSecret: onSecret)
                Spacer()
                Button { gridView.toggle() } label: {
                    Image(systemName: gridView ? "rectangle.grid.1x2" : "square.grid.2x2").font(.system(size: 17)).foregroundStyle(Palette.textWhite).frame(width: 40, height: 40)
                }
                Menu {
                    Button(showArchive ? String(localized: "Show notes", bundle: AppLanguage.bundle) : String(localized: "Show archive", bundle: AppLanguage.bundle)) { showArchive.toggle() }
                    // Android's menu: everything shown, exported as text or deleted.
                    if !showArchive && !shown.isEmpty {
                        Button(String(localized: "Export all", bundle: AppLanguage.bundle)) {
                            exportText = shown.map { "=== " + ($0.title.isEmpty ? String(localized: "Untitled", bundle: AppLanguage.bundle) : $0.title) + " ===\n" + $0.body }
                                .joined(separator: "\n\n")
                        }
                        Button(String(localized: "Delete all", bundle: AppLanguage.bundle), role: .destructive) { deleteAll = true }
                    }
                } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 18)).foregroundStyle(Palette.textWhite).frame(width: 40, height: 40)
                }
            }
            .padding(.horizontal, 20).padding(.top, 12)
            TextField("", text: $query, prompt: Text("Search…").foregroundColor(Palette.textMuted))
                .font(roboto(15)).foregroundStyle(Palette.textWhite)
                .padding(10).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
                .padding(.horizontal, 16).padding(.vertical, 10)
            if shown.isEmpty {
                Spacer()
                Text(notes.isEmpty ? "No notes yet" : showArchive && query.isEmpty ? "Archive is empty" : "No results").font(roboto(15)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    let pinned = shown.filter(\.pinned), others = shown.filter { !$0.pinned }
                    VStack(alignment: .leading, spacing: 10) {
                        if !pinned.isEmpty {
                            Text("PINNED").font(roboto(11, .semibold)).foregroundStyle(Palette.textMuted)
                            if gridView { grid(pinned) } else { rows(pinned) }
                        }
                        if gridView { grid(others) } else { rows(others) }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .overlay(alignment: .bottomTrailing) {
            if !showArchive {
                Button { editing = CoverNote(id: UUID().uuidString, title: "", body: "", pinned: false, at: Int64(TrustedClock.now)) } label: {
                    Image(systemName: "plus").font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 58, height: 58).background(Circle().fill(Color(hex: 0xFEC802)))
                }
                .padding(24)
            }
        }
        .alert(String(localized: "Delete all notes?", bundle: AppLanguage.bundle), isPresented: $deleteAll) {
            Button(String(localized: "Cancel", bundle: AppLanguage.bundle), role: .cancel) {}
            Button(String(localized: "Delete", bundle: AppLanguage.bundle), role: .destructive) {
                let gone = Set(shown.map(\.id))
                save(notes.filter { !gone.contains($0.id) })
            }
        }
        .sheet(isPresented: Binding(get: { exportText != nil }, set: { if !$0 { exportText = nil } })) {
            ActivityView(items: [exportText ?? ""]).presentationDetents([.medium, .large])
        }
        .sheet(item: $editing) { n in
            NoteEditor(note: n) { updated in
                var list = notes.filter { $0.id != updated.id }
                if !updated.title.isEmpty || !updated.body.isEmpty { list.append(updated) }
                save(list)
            } onDelete: { id in save(notes.filter { $0.id != id }) }
        }
    }

    // The list: title, then "Just now / 5 min / 14:02 / 3 Jan · beginning", a pin when pinned (Android NoteRow).
    private func rows(_ list: [CoverNote]) -> some View {
        VStack(spacing: 6) {
            ForEach(list) { n in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(n.title.isEmpty ? String(localized: "Untitled", bundle: AppLanguage.bundle) : n.title)
                            .font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                        let preview = String(n.body.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces).prefix(60))
                        Text(noteDate(n.at) + (preview.isEmpty ? "" : "  ·  " + preview)).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    }
                    Spacer()
                    if n.pinned { Image("coura_pin_filled").renderingMode(.template).resizable().frame(width: 16, height: 16).foregroundStyle(Palette.textMuted) }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 10).fill(coverNoteColor(n.color)))
                .contentShape(Rectangle())
                .onTapGesture { editing = n }
            }
        }
    }

    private func noteDate(_ at: Int64) -> String {
        let diff = Int64(TrustedClock.now) - at
        if diff < 60 { return String(localized: "Just now", bundle: AppLanguage.bundle) }
        if diff < 3600 { return String(format: String(localized: "%lld min", bundle: AppLanguage.bundle), diff / 60) }
        let d = Date(timeIntervalSince1970: TimeInterval(at))
        if diff < 86_400 { return d.formatted(date: .omitted, time: .shortened) }
        let f = DateFormatter()
        f.locale = AppLanguage.locale
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f.string(from: d)
    }

    private func grid(_ list: [CoverNote]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(list) { n in
                VStack(alignment: .leading, spacing: 6) {
                    Text(n.title.isEmpty ? String(localized: "Untitled", bundle: AppLanguage.bundle) : n.title)
                        .font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(2)
                    Text(n.body).font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(6)
                }
                .frame(maxWidth: .infinity, minHeight: 90, alignment: .topLeading)
                .padding(12).background(RoundedRectangle(cornerRadius: 14).fill(coverNoteColor(n.color)))
                .onTapGesture { editing = n }
            }
        }
    }
}

private struct NoteEditor: View {
    @State var note: CoverNote
    let onSave: (CoverNote) -> Void
    let onDelete: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Button { save() } label: { Image(systemName: "chevron.down").font(.system(size: 18, weight: .semibold)).foregroundStyle(Palette.textWhite) }
                Spacer()
                Button { note.pinned.toggle() } label: { Image(systemName: note.pinned ? "pin.fill" : "pin").foregroundStyle(Palette.textWhite) }
                Button { note.archived = !(note.archived ?? false); save() } label: {
                    Image(systemName: note.archived == true ? "tray.and.arrow.up" : "archivebox").foregroundStyle(Palette.textWhite)
                }
                Button { onDelete(note.id); dismiss() } label: { Image(systemName: "trash").foregroundStyle(Palette.danger) }
            }
            TextField("", text: $note.title, prompt: Text("Title").foregroundColor(Palette.textMuted)).font(roboto(20, .bold)).foregroundStyle(Palette.textWhite)
            TextEditor(text: $note.body).font(roboto(16)).foregroundStyle(Palette.textWhite).scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) { if note.body.isEmpty { Text("Write here…").font(roboto(16)).foregroundStyle(Palette.textMuted).padding(.top, 8).padding(.leading, 5).allowsHitTesting(false) } }
            HStack(spacing: 10) {
                ForEach(coverNoteColors, id: \.0) { name, hex in
                    Circle().fill(Color(hex: hex)).frame(width: 28, height: 28)
                        .overlay(Circle().stroke(Palette.textWhite, lineWidth: (note.color ?? "default") == name ? 2 : 0.5))
                        .onTapGesture { note.color = name }
                }
            }
        }
        .padding(20)
        .background(coverNoteColor(note.color).ignoresSafeArea())
        .onDisappear { save() }
    }
    private func save() { note.at = Int64(TrustedClock.now); onSave(note); dismiss() }
}

// MARK: Tasks

struct CoverTask: Codable, Identifiable, Equatable {
    var id: String; var title: String; var done: Bool; var at: Int64
    var priority: String? = nil       // low | medium | high | urgent
    var due: Int64? = nil             // day start, seconds
    var notes: String? = nil
    var subtasks: [CoverSubtask]? = nil
    var category: String? = nil
}
struct CoverSubtask: Codable, Equatable, Identifiable { var id: String; var title: String; var done: Bool }

private let coverPriorities: [(String, LocalizedStringKey, UInt32)] = [("low", "Low", 0x4ade80), ("medium", "Medium", 0xfbbf24),
                                                                     ("high", "High", 0xfb923c), ("urgent", "Urgent", 0xef4444)]
private func priorityColor(_ p: String?) -> Color { Color(hex: coverPriorities.first { $0.0 == (p ?? "medium") }?.2 ?? 0xfbbf24) }

struct TodoCoverView: View {
    let onSecret: () -> Void
    @AppStorage("coura.cover.tasks") private var raw: Data = Data()
    @State private var draft = ""
    @State private var editing: CoverTask?
    @State private var category: String?
    @State private var showStats = false
    @State private var deleteAll = false
    @State private var exportText: String?

    private var tasks: [CoverTask] { (try? JSONDecoder().decode([CoverTask].self, from: raw)) ?? [] }
    private func save(_ list: [CoverTask]) { raw = (try? JSONEncoder().encode(list)) ?? Data() }
    private var today: Int64 { Int64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970) }

    var body: some View {
        // Android's category filter: the chosen category only.
        let tasks = self.tasks.filter { category == nil || $0.category == category }
        let categories = Array(Set(self.tasks.compactMap { $0.category }.filter { !$0.isEmpty })).sorted()
        let open = tasks.filter { !$0.done }
        let rank: (CoverTask) -> Int = { t in coverPriorities.firstIndex { $0.0 == (t.priority ?? "medium") } ?? 1 }
        let overdue = open.filter { ($0.due ?? .max) < today }.sorted { ($0.due ?? 0) < ($1.due ?? 0) }
        let dueToday = open.filter { $0.due == today }.sorted { rank($0) > rank($1) }
        let upcoming = open.filter { ($0.due ?? 0) > today }.sorted { ($0.due ?? 0) < ($1.due ?? 0) }
        let noDue = open.filter { $0.due == nil }.sorted { rank($0) > rank($1) }
        let done = tasks.filter(\.done)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SecretTitle(title: "Tasks", onSecret: onSecret)
                Spacer()
                Menu {
                    Button(showStats ? String(localized: "Hide statistics", bundle: AppLanguage.bundle) : String(localized: "Show statistics", bundle: AppLanguage.bundle)) { showStats.toggle() }
                    if !tasks.isEmpty {
                        Button(String(localized: "Export all", bundle: AppLanguage.bundle)) {
                            exportText = tasks.map { (t: CoverTask) -> String in (t.done ? "[x] " : "[ ] ") + t.title + ((t.notes ?? "").isEmpty ? "" : "\n    " + (t.notes ?? "")) }
                                .joined(separator: "\n")
                        }
                        Button(String(localized: "Delete all", bundle: AppLanguage.bundle), role: .destructive) { deleteAll = true }
                    }
                } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 18)).foregroundStyle(Palette.textWhite).frame(width: 40, height: 40)
                }
            }
            .padding(.horizontal, 20).padding(.top, 12)
            if showStats && !tasks.isEmpty { statsCard(done: done.count, total: tasks.count, overdue: overdue.count) }
            if !categories.isEmpty { categoryChips(categories) }
            HStack(spacing: 8) {
                TextField("", text: $draft, prompt: Text("Task title").foregroundColor(Palette.textMuted))
                    .font(roboto(15)).foregroundStyle(Palette.textWhite).onSubmit(add)
                Button(action: add) { Image(systemName: "plus.circle.fill").font(.system(size: 26)).foregroundStyle(Color(hex: 0x027BFE)) }
            }
            .padding(12).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
            .padding(.horizontal, 16).padding(.vertical, 10)
            if tasks.isEmpty {
                Spacer()
                Text("No tasks yet").font(roboto(15)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity)
                Spacer()
            } else {
                List {
                    section("OVERDUE", overdue)
                    section("TODAY", dueToday)
                    section("UPCOMING", upcoming)
                    section("NO DUE DATE", noDue)
                    if !done.isEmpty {
                        Section(String(format: String(localized: "COMPLETED (%lld)", bundle: AppLanguage.bundle), done.count)) {
                            ForEach(done) { t in row(t) }
                        }
                    }
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
            }
        }
        .alert(String(localized: "Delete all tasks?", bundle: AppLanguage.bundle), isPresented: $deleteAll) {
            Button(String(localized: "Cancel", bundle: AppLanguage.bundle), role: .cancel) {}
            Button(String(localized: "Delete", bundle: AppLanguage.bundle), role: .destructive) {
                save(self.tasks.filter { t in !(category == nil || t.category == category) })
            }
        }
        .sheet(isPresented: Binding(get: { exportText != nil }, set: { if !$0 { exportText = nil } })) {
            ActivityView(items: [exportText ?? ""]).presentationDetents([.medium, .large])
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .sheet(item: $editing) { t in
            TaskEditor(task: t) { updated in save(tasks.map { $0.id == updated.id ? updated : $0 }) } onDelete: { id in save(tasks.filter { $0.id != id }) }
        }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ list: [CoverTask]) -> some View {
        if !list.isEmpty { Section { ForEach(list) { t in row(t) } } header: { Text(title) } }
    }

    private func row(_ t: CoverTask) -> some View {
        HStack(spacing: 12) {
            Image(systemName: t.done ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                .foregroundStyle(t.done ? Color(hex: 0x027BFE) : priorityColor(t.priority))
                .onTapGesture { var x = t; x.done.toggle(); save(tasks.map { $0.id == t.id ? x : $0 }) }
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(roboto(15)).foregroundStyle(t.done ? Palette.textMuted : Palette.textWhite).strikethrough(t.done)
                if let subs = t.subtasks, !subs.isEmpty {
                    Text("\(subs.filter(\.done).count)/\(subs.count)").font(roboto(11)).foregroundStyle(Palette.textMuted)
                }
            }
            Spacer()
            if let d = t.due, !t.done { Text(dueLabel(d)).font(roboto(12)).foregroundStyle(d < today ? Palette.danger : Palette.textMuted) }
        }
        .listRowBackground(Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { editing = t }
        .swipeActions { Button(role: .destructive) { save(tasks.filter { $0.id != t.id }) } label: { Text("Delete") } }
    }

    private func dueLabel(_ d: Int64) -> String {
        if d < today { return String(localized: "Overdue", bundle: AppLanguage.bundle) }
        if d == today { return String(localized: "Today", bundle: AppLanguage.bundle) }
        if d == today + 86_400 { return String(localized: "Tomorrow", bundle: AppLanguage.bundle) }
        return DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(d)), dateStyle: .medium, timeStyle: .none)
    }

    // Statistics: how much is done, how much is late (Android's stats card).
    private func statsCard(done: Int, total: Int, overdue: Int) -> some View {
        let pct = total == 0 ? 0 : done * 100 / total
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(pct)%").font(roboto(20, .bold)).foregroundStyle(Color(hex: 0x027BFE))
                Text("completed").font(roboto(13)).foregroundStyle(Palette.textMuted)
                Spacer()
                Text("\(done)/\(total)").font(roboto(13)).foregroundStyle(Palette.textMuted)
            }
            ProgressView(value: Double(pct), total: 100).tint(Color(hex: 0x027BFE))
            if overdue > 0 {
                Text(String(format: String(localized: "%lld overdue tasks", bundle: AppLanguage.bundle), overdue))
                    .font(roboto(12, .medium)).foregroundStyle(Color(hex: 0xf85149))
            }
        }
        .padding(14).background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg2))
        .padding(.horizontal, 16).padding(.top, 6)
    }

    private func categoryChips(_ categories: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(String(localized: "All", bundle: AppLanguage.bundle), category == nil) { category = nil }
                ForEach(categories, id: \.self) { c in chip(c, category == c) { category = category == c ? nil : c } }
            }
            .padding(.horizontal, 16).padding(.vertical, 4)
        }
    }

    private func chip(_ label: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Text(label).font(roboto(13, on ? .semibold : .regular)).foregroundStyle(on ? .white : Palette.textWhite)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(on ? Color(hex: 0x027BFE) : Palette.surfaceBg2))
            .onTapGesture(perform: action)
    }

    private func add() {
        let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        draft = ""
        save(tasks + [CoverTask(id: UUID().uuidString, title: title, done: false, at: Int64(TrustedClock.now), priority: "medium")])
    }
}

private struct TaskEditor: View {
    @State var task: CoverTask
    let onSave: (CoverTask) -> Void
    let onDelete: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var subDraft = ""
    @State private var hasDue = false
    @State private var dueDate = Date()

    var body: some View {
        NavigationStack {
            Form {
                TextField("Task title", text: $task.title)
                Section("PRIORITY") {
                    Picker("", selection: Binding(get: { task.priority ?? "medium" }, set: { task.priority = $0 })) {
                        ForEach(coverPriorities, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .pickerStyle(.segmented)
                }
                Section("DUE DATE") {
                    Toggle(isOn: $hasDue) { (hasDue ? Text("Today") : Text("None")) }
                    if hasDue { DatePicker("", selection: $dueDate, displayedComponents: .date) }
                }
                Section("CATEGORY") {
                    TextField("e.g. Personal, Work…", text: Binding(get: { task.category ?? "" }, set: { task.category = $0.isEmpty ? nil : String($0.prefix(40)) }))
                }
                Section("SUBTASKS") {
                    ForEach(task.subtasks ?? []) { s in
                        HStack {
                            Image(systemName: s.done ? "checkmark.circle.fill" : "circle")
                                .onTapGesture { task.subtasks = (task.subtasks ?? []).map { $0.id == s.id ? CoverSubtask(id: s.id, title: s.title, done: !s.done) : $0 } }
                            Text(s.title)
                        }
                    }
                    .onDelete { idx in var l = task.subtasks ?? []; l.remove(atOffsets: idx); task.subtasks = l }
                    TextField("Add a subtask…", text: $subDraft).onSubmit {
                        let t = subDraft.trimmingCharacters(in: .whitespaces)
                        guard !t.isEmpty else { return }
                        task.subtasks = (task.subtasks ?? []) + [CoverSubtask(id: UUID().uuidString, title: t, done: false)]
                        subDraft = ""
                    }
                }
                Section("NOTES") {
                    TextField("More details…", text: Binding(get: { task.notes ?? "" }, set: { task.notes = $0 }), axis: .vertical).lineLimit(2...6)
                }
                Section { Button(role: .destructive) { onDelete(task.id); dismiss() } label: { Text("Delete") } }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { save() } label: { Text("Save") } } }
        }
        .onAppear {
            if let d = task.due { hasDue = true; dueDate = Date(timeIntervalSince1970: TimeInterval(d)) }
        }
    }

    private func save() {
        task.due = hasDue ? Int64(Calendar.current.startOfDay(for: dueDate).timeIntervalSince1970) : nil
        onSave(task)
        dismiss()
    }
}

// Privacy → Disguise mode: which cover, after a protection is in place.
struct DisguiseChoiceDialog: View {
    let onClose: () -> Void
    @State private var setPin: Disguise.Kind?
    var body: some View {
        if let k = setPin {
            PinSetupView(subtitle: "You'll need this code to leave disguise mode — set it now so you never get stuck in it.",
                         onDone: { setPin = nil; Disguise.shared.enable(k); onClose() }, onCancel: { setPin = nil })
        } else {
            MaterialAlert(title: "Choose an identity", dismiss: "Cancel", titleSize: 17, onDismiss: onClose) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("COURA will show up as this app instead, on your device.").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    choice("📝 Notes", .notepad)
                    choice("✓ Tasks", .todo)
                }
            }
        }
    }
    private func choice(_ label: LocalizedStringKey, _ k: Disguise.Kind) -> some View {
        Button {
            if AppLock.hasDeviceSecurity || AppLock.shared.hasPin { Disguise.shared.enable(k); onClose() } else { setPin = k }
        } label: {
            Text(label).font(roboto(16)).foregroundStyle(Palette.textWhite)
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }
}
