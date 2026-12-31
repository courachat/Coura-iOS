import SwiftUI
import UniformTypeIdentifiers

// Channel statistics for its creator (Android ChannelStats.kt), from what this phone already knows:
// each subscriber's arrival and departure dates, and each post's anonymous views, comments,
// reactions and poll votes. Nothing more is collected about readers (no reading time, no place,
// never who saw what).

private let statsDay: Int64 = 24 * 3600
private let statsGreen = Color(hex: 0x16A34A)
private let statsRed = Color(hex: 0xDC2626)

struct ChannelStatsData {
    struct Bucket { let start: Int64; let subscribers: Int; let joins: Int; let leaves: Int }
    struct Top { let post: ChannelPost; let label: String; let views: Int; let comments: Int; let reactions: Int; let votes: Int }
    let from: Int64, to: Int64, hasPrevious: Bool
    let subscribers: Int, subscribersBefore: Int
    let avgViews: Int, avgViewsBefore: Int
    let avgInteractions: Double, avgInteractionsBefore: Double
    let posts: Int, postsBefore: Int
    let buckets: [Bucket]
    let joins: Int, leaves: Int
    let top: [Top]

    // days: 7, 30, 90, or 0 for since the beginning.
    @MainActor
    static func compute(_ c: ChannelRec, days: Int) -> ChannelStatsData {
        let now = ChannelEngine.now()
        let o = ChannelCreator.own(c.id)
        let blocked = Set(c.blocked ?? [])
        var people: [(joined: Int64, left: Int64?)] = []
        var seen = Set<String>()
        for (pk, h) in o?.history ?? [:] where !blocked.contains(pk) && h.count == 2 {
            people.append((h[0], h[1] == 0 ? nil : h[1])); seen.insert(pk)
        }
        for m in o?.members ?? [] where !seen.contains(m.pk) && !blocked.contains(m.pk) { people.append((m.joinedAt, nil)) }
        let published = c.posts.filter { !$0.deleted }
        let social = ChannelSocialStore.shared
        func comments(_ p: ChannelPost) -> Int { social.comments(c.id, post: p.id).filter { !$0.deleted }.count }
        func reactions(_ p: ChannelPost) -> Int { social.reactions(c.id, post: p.id).values.filter { !$0.e.isEmpty }.count }
        func votes(_ p: ChannelPost) -> Int { p.poll == nil ? 0 : PollStore.shared.votes("ch:" + c.id, p.id).filter { !$0.choices.isEmpty || $0.other }.count }
        func interactions(_ p: ChannelPost) -> Int { comments(p) + reactions(p) + votes(p) }
        let beginning = (people.map(\.joined) + published.map(\.ts)).filter { $0 > 0 }.min() ?? now
        let from = days == 0 ? beginning : now - Int64(days) * statsDay
        let length = now - from
        let prevFrom = from - length
        func subscribersAt(_ t: Int64) -> Int { people.filter { $0.joined <= t && ($0.left == nil || $0.left! > t) }.count }
        func postsIn(_ a: Int64, _ b: Int64) -> [ChannelPost] { published.filter { $0.ts >= a && $0.ts < b } }
        let cur = postsIn(from, now + 1), prev = postsIn(prevFrom, from)
        // A day per bar up to 90 days, a week beyond.
        let step = length > 90 * statsDay ? 7 * statsDay : statsDay
        var buckets: [Bucket] = []
        var start = from - from % statsDay
        while start <= now {
            let end = start + step
            buckets.append(Bucket(start: start, subscribers: subscribersAt(min(end, now)),
                                  joins: people.filter { $0.joined >= start && $0.joined < end }.count,
                                  leaves: people.filter { $0.left.map { $0 >= start && $0 < end } ?? false }.count))
            start = end
        }
        func label(_ p: ChannelPost) -> String {
            if let s = PollSpec.parse(json: p.poll) { return "📊 " + s.question }
            return p.text.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { String($0).trimmingCharacters(in: .whitespaces) }
                ?? String(localized: "File", bundle: AppLanguage.bundle)
        }
        func avg(_ list: [ChannelPost], _ f: (ChannelPost) -> Int) -> Double { list.isEmpty ? 0 : Double(list.reduce(0) { $0 + f($1) }) / Double(list.count) }
        let top = cur.sorted { (($0.seenCount ?? 0), interactions($0)) > (($1.seenCount ?? 0), interactions($1)) }.prefix(5).map {
            Top(post: $0, label: label($0), views: $0.seenCount ?? 0, comments: comments($0), reactions: reactions($0), votes: votes($0))
        }
        return ChannelStatsData(from: from, to: now, hasPrevious: days != 0,
                                subscribers: subscribersAt(now), subscribersBefore: subscribersAt(from),
                                avgViews: Int(avg(cur) { $0.seenCount ?? 0 }), avgViewsBefore: Int(avg(prev) { $0.seenCount ?? 0 }),
                                avgInteractions: avg(cur, interactions), avgInteractionsBefore: avg(prev, interactions),
                                posts: cur.count, postsBefore: prev.count, buckets: buckets,
                                joins: people.filter { $0.joined >= from && $0.joined <= now }.count,
                                leaves: people.filter { $0.left.map { $0 >= from && $0 <= now } ?? false }.count,
                                top: Array(top))
    }
}

struct ChannelStatsView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @ObservedObject var social = ChannelSocialStore.shared
    @State private var days = 30
    @State private var export: ExportDoc?
    @State private var exportName = ""
    @State private var exportType: UTType = .pdf
    @Environment(\.colorScheme) private var scheme
    private let periods: [(Int, String)] = [(7, "7 days"), (30, "30 days"), (90, "90 days"), (0, "ctx.stats.all")]

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Statistics")
            if let c = store.channel(channelId) {
                let data = ChannelStatsData.compute(c, days: days)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(c.name).font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).frame(maxWidth: .infinity)
                        HStack(spacing: 0) {
                            ForEach(periods, id: \.0) { d, label in
                                Text(LocalizedStringKey(label)).font(roboto(13, d == days ? .semibold : .regular))
                                    .foregroundStyle(d == days ? .white : Palette.textWhite)
                                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(d == days ? Palette.accentBlue : .clear))
                                    .contentShape(Rectangle()).onTapGesture { days = d }
                            }
                        }
                        .padding(3).background(RoundedRectangle(cornerRadius: 12).fill(scheme == .dark ? Palette.bgDark2 : Color(hex: 0xE5E7EB)))
                        let prev = data.hasPrevious
                        HStack(spacing: 12) {
                            tile("Subscribers", Self.int(data.subscribers), prev ? Double(data.subscribers - data.subscribersBefore) : nil)
                            tile("Average views", Self.int(data.avgViews), prev ? Double(data.avgViews - data.avgViewsBefore) : nil)
                        }
                        HStack(spacing: 12) {
                            tile("Interactions per post", Self.decimal(data.avgInteractions), prev ? data.avgInteractions - data.avgInteractionsBefore : nil)
                            tile("Posts", Self.int(data.posts), prev ? Double(data.posts - data.postsBefore) : nil)
                        }
                        if prev { Text("vs the previous period").font(roboto(11)).foregroundStyle(Palette.textMuted).padding(.leading, 4) }
                        chart(data).padding(.top, 4)
                        topPosts(data)
                        HStack {
                            Spacer()
                            Menu {
                                Button("PDF — full report") { makeExport(c, data, pdf: true) }
                                Button("CSV — figures for a spreadsheet") { makeExport(c, data, pdf: false) }
                            } label: { Label("Export", systemImage: "square.and.arrow.down").font(roboto(14)).foregroundStyle(Palette.appAccent) }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background((scheme == .dark ? Palette.bgDark : Color(hex: 0xF4F5F6)).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .fileExporter(isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }), document: export,
                      contentType: exportType, defaultFilename: exportName) { r in
            switch r { case .success: Toast.shared.show("File saved."); case .failure: Toast.shared.show("Upload failed") }
        }
    }

    static func int(_ v: Int) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 0
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }

    static func decimal(_ v: Double) -> String {
        let f = NumberFormatter(); f.maximumFractionDigits = 1; f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }

    private func card<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            // White with a soft shadow in the light theme, a lighter surface in the dark (Android).
            .background(RoundedRectangle(cornerRadius: 16).fill(scheme == .dark ? Palette.bgDark2 : .white)
                .shadow(color: scheme == .dark ? .clear : Color.black.opacity(0.13), radius: 3, y: 1))
    }

    private func tile(_ label: LocalizedStringKey, _ value: String, _ change: Double?) -> some View {
        card {
            Text(value).font(roboto(26, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
            Text(label).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(2)
            if let change {
                let same = change == 0
                Text((same ? "= " : change > 0 ? "▲ " : "▼ ") + (same ? "" : Self.decimal(abs(change))))
                    .font(roboto(12, .semibold)).foregroundStyle(same ? Palette.textMuted : change > 0 ? statsGreen : statsRed).padding(.top, 4)
            }
        }
    }

    @ViewBuilder private func chart(_ data: ChannelStatsData) -> some View {
        card {
            Text("Subscribers over time").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
            HStack(spacing: 12) {
                Text("▲ " + Self.int(data.joins) + " " + String(localized: "arrivals", bundle: AppLanguage.bundle)).font(roboto(12)).foregroundStyle(statsGreen)
                Text("▼ " + Self.int(data.leaves) + " " + String(localized: "departures", bundle: AppLanguage.bundle)).font(roboto(12)).foregroundStyle(statsRed)
            }
            .padding(.top, 4)
            let values = data.buckets.map(\.subscribers)
            if data.buckets.count < 2 || (Set(values).count < 2 && data.joins + data.leaves == 0) {
                Text("Not enough data yet for this period.").font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 12)
            } else {
                let maxV = max(values.max() ?? 1, 1), minV = values.min() ?? 0
                HStack(alignment: .top, spacing: 6) {
                    VStack { Text(Self.int(maxV)); Spacer(); Text(Self.int(minV)) }.font(roboto(10)).foregroundStyle(Palette.textMuted).frame(height: 140)
                    Canvas { ctx, size in
                        let span = CGFloat(max(maxV - minV, 1))
                        for f in [0.0, 0.5, 1.0] {
                            var g = Path(); g.move(to: CGPoint(x: 0, y: size.height * f)); g.addLine(to: CGPoint(x: size.width, y: size.height * f))
                            ctx.stroke(g, with: .color(Palette.textMuted.opacity(0.25)), lineWidth: 1)
                        }
                        let dx = size.width / CGFloat(values.count - 1)
                        var line = Path()
                        for (i, v) in values.enumerated() {
                            let p = CGPoint(x: CGFloat(i) * dx, y: size.height - CGFloat(v - minV) / span * size.height)
                            if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
                        }
                        var fill = line
                        fill.addLine(to: CGPoint(x: size.width, y: size.height)); fill.addLine(to: CGPoint(x: 0, y: size.height)); fill.closeSubpath()
                        ctx.fill(fill, with: .color(Palette.accentBlue.opacity(0.12)))
                        ctx.stroke(line, with: .color(Palette.accentBlue), lineWidth: 2.5)
                    }
                    .frame(height: 140)
                }
                .padding(.top, 12)
                // Arrivals up (green), departures down (red), one bar per day or week.
                let maxMove = max(data.buckets.map { max($0.joins, $0.leaves) }.max() ?? 1, 1)
                Canvas { ctx, size in
                    let mid = size.height / 2
                    let w = size.width / CGFloat(data.buckets.count)
                    var axis = Path(); axis.move(to: CGPoint(x: 0, y: mid)); axis.addLine(to: CGPoint(x: size.width, y: mid))
                    ctx.stroke(axis, with: .color(Palette.textMuted.opacity(0.25)), lineWidth: 1)
                    for (i, b) in data.buckets.enumerated() {
                        let x = CGFloat(i) * w + w * 0.15, bw = max(w * 0.7, 1)
                        if b.joins > 0 { let h = mid * CGFloat(b.joins) / CGFloat(maxMove); ctx.fill(Path(CGRect(x: x, y: mid - h, width: bw, height: h)), with: .color(statsGreen)) }
                        if b.leaves > 0 { let h = mid * CGFloat(b.leaves) / CGFloat(maxMove); ctx.fill(Path(CGRect(x: x, y: mid, width: bw, height: h)), with: .color(statsRed)) }
                    }
                }
                .frame(height: 60).padding(.top, 10)
                HStack {
                    Text(Self.date(data.buckets.first?.start ?? data.from))
                    Spacer()
                    Text(Self.date(data.to))
                }
                .font(roboto(10)).foregroundStyle(Palette.textMuted)
            }
        }
    }

    private func topPosts(_ data: ChannelStatsData) -> some View {
        card {
            Text("Top posts").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 8)
            if data.top.isEmpty { Text("No posts in this period.").font(roboto(13)).foregroundStyle(Palette.textMuted) }
            ForEach(Array(data.top.enumerated()), id: \.offset) { i, t in
                HStack(spacing: 0) {
                    Text("\(i + 1)").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).frame(width: 22, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.label).font(roboto(14)).foregroundStyle(Palette.textWhite).lineLimit(1)
                        Text(Self.topLine(t)).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    }
                }
                .padding(.vertical, 7)
                if i < data.top.count - 1 { Rectangle().fill(Palette.border).frame(height: 1) }
            }
        }
    }

    static func date(_ secs: Int64) -> String {
        DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(secs)), dateStyle: .medium, timeStyle: .none)
    }
    static func topLine(_ t: ChannelStatsData.Top) -> String {
        date(t.post.ts) + "  ·  👁 " + int(t.views) + "  ·  💬 \(t.comments)" + (t.reactions > 0 ? "  ·  ❤ \(t.reactions)" : "") + (t.votes > 0 ? "  ·  📊 \(t.votes)" : "")
    }

    // Export: a PDF report or the daily figures as CSV.
    private func makeExport(_ c: ChannelRec, _ data: ChannelStatsData, pdf: Bool) {
        let base = String(localized: "Statistics", bundle: AppLanguage.bundle) + " - "
            + String(c.name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || " _-".unicodeScalars.contains($0) }).trimmingCharacters(in: .whitespaces).prefix(40)
        if pdf {
            export = ExportDoc(data: Self.pdf(c, data, period: periods.first { $0.0 == days }?.1 ?? ""))
            exportType = .pdf; exportName = base + ".pdf"
        } else {
            var s = "\u{FEFF}" + String(localized: "Date,Subscribers,Arrivals,Departures", bundle: AppLanguage.bundle) + "\n"
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
            for b in data.buckets { s += f.string(from: Date(timeIntervalSince1970: TimeInterval(b.start))) + ",\(b.subscribers),\(b.joins),\(b.leaves)\n" }
            export = ExportDoc(data: Data(s.utf8))
            exportType = .commaSeparatedText; exportName = base + ".csv"
        }
    }

    private static func pdf(_ c: ChannelRec, _ d: ChannelStatsData, period: String) -> Data {
        let pageW: CGFloat = 595, pageH: CGFloat = 842, m: CGFloat = 40, width = pageW - 2 * m
        let ink = UIColor(red: 0x11 / 255.0, green: 0x18 / 255.0, blue: 0x27 / 255.0, alpha: 1)
        let muted = UIColor(red: 0x6B / 255.0, green: 0x72 / 255.0, blue: 0x80 / 255.0, alpha: 1)
        let green = UIColor(red: 0x16 / 255.0, green: 0xA3 / 255.0, blue: 0x4A / 255.0, alpha: 1)
        let red = UIColor(red: 0xDC / 255.0, green: 0x26 / 255.0, blue: 0x26 / 255.0, alpha: 1)
        let blue = UIColor(red: 0x25 / 255.0, green: 0x63 / 255.0, blue: 0xEB / 255.0, alpha: 1)
        let grid = UIColor(red: 0xE5 / 255.0, green: 0xE7 / 255.0, blue: 0xEB / 255.0, alpha: 1)
        func loc(_ k: String) -> String { String(localized: String.LocalizationValue(k), bundle: AppLanguage.bundle) }
        func font(_ size: CGFloat, _ bold: Bool) -> UIFont { bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size) }
        // Text whose top sits at y; one line, cut with "…" when wider than w.
        func text(_ t: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: UIColor, bold: Bool = false,
                  w: CGFloat? = nil, lines: Int = 1, right: Bool = false) {
            let p = NSMutableParagraphStyle(); p.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
            if right { p.alignment = .right }
            let s = NSAttributedString(string: t, attributes: [.font: font(size, bold), .foregroundColor: color, .paragraphStyle: p])
            let bw = w ?? (right ? x - m : pageW - m - x)
            let r = CGRect(x: right ? x - bw : x, y: y, width: bw, height: (size * 1.3) * CGFloat(lines))
            s.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        return UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: pageW, height: pageH)).pdfData { ctx in
            ctx.beginPage()
            let g = ctx.cgContext
            var y = m
            text(loc("Channel statistics"), m, y, 20, ink, bold: true); y += 30
            text(c.name + " · " + loc(period) + " (" + date(d.from) + " – " + date(d.to) + ") · " + String(format: loc("Exported %@"), date(Int64(TrustedClock.now))),
                 m, y, 10, muted); y += 26
            // Key figures, four boxes.
            let box = (width - 30) / 4
            let figures: [(String, String, Double)] = [
                (loc("Subscribers"), int(d.subscribers), Double(d.subscribers - d.subscribersBefore)),
                (loc("Average views"), int(d.avgViews), Double(d.avgViews - d.avgViewsBefore)),
                (loc("Interactions per post"), decimal(d.avgInteractions), d.avgInteractions - d.avgInteractionsBefore),
                (loc("Posts"), int(d.posts), Double(d.posts - d.postsBefore))]
            for (i, f) in figures.enumerated() {
                let x = m + CGFloat(i) * (box + 10)
                g.setFillColor(UIColor(red: 0xF3 / 255.0, green: 0xF4 / 255.0, blue: 0xF6 / 255.0, alpha: 1).cgColor)
                g.addPath(UIBezierPath(roundedRect: CGRect(x: x, y: y, width: box, height: 74), cornerRadius: 8).cgPath); g.fillPath()
                text(f.1, x + 10, y + 8, 20, ink, bold: true, w: box - 20)
                text(f.0, x + 10, y + 34, 9, muted, w: box - 20, lines: 2)
                if d.hasPrevious {
                    text((f.2 > 0 ? "▲ " : f.2 < 0 ? "▼ " : "= ") + (f.2 != 0 ? decimal(abs(f.2)) : ""), x + 10, y + 56, 9,
                         f.2 > 0 ? green : f.2 < 0 ? red : muted, bold: true, w: box - 20)
                }
            }
            y += 84
            if d.hasPrevious { text(loc("vs the previous period"), m, y, 8, muted); y += 16 }
            y += 10
            // Subscribers curve, arrivals and departures.
            text(loc("Subscribers over time"), m, y, 13, ink, bold: true); y += 20
            text("▲ \(d.joins) " + loc("arrivals") + "    ▼ \(d.leaves) " + loc("departures"), m, y, 10, muted); y += 20
            let values = d.buckets.map(\.subscribers)
            if values.count >= 2 {
                let h: CGFloat = 150, maxV = max(values.max() ?? 1, 1), minV = values.min() ?? 0, span = CGFloat(max(maxV - minV, 1))
                g.setStrokeColor(grid.cgColor); g.setLineWidth(1)
                for f in [0.0, 0.5, 1.0] as [CGFloat] { g.move(to: CGPoint(x: m + 30, y: y + h * f)); g.addLine(to: CGPoint(x: m + width, y: y + h * f)) }
                g.strokePath()
                text(String(maxV), m, y - 2, 8, muted, w: 28); text(String(minV), m, y + h - 9, 8, muted, w: 28)
                let dx = (width - 30) / CGFloat(values.count - 1)
                g.setStrokeColor(blue.cgColor); g.setLineWidth(2)
                for (i, v) in values.enumerated() {
                    let p = CGPoint(x: m + 30 + CGFloat(i) * dx, y: y + h - CGFloat(v - minV) / span * h)
                    if i == 0 { g.move(to: p) } else { g.addLine(to: p) }
                }
                g.strokePath()
                y += h + 14
                let mh: CGFloat = 30, maxMove = CGFloat(max(d.buckets.map { max($0.joins, $0.leaves) }.max() ?? 1, 1))
                let w = (width - 30) / CGFloat(d.buckets.count)
                g.setStrokeColor(grid.cgColor); g.setLineWidth(1)
                g.move(to: CGPoint(x: m + 30, y: y + mh)); g.addLine(to: CGPoint(x: m + width, y: y + mh)); g.strokePath()
                for (i, b) in d.buckets.enumerated() {
                    let x = m + 30 + CGFloat(i) * w + w * 0.15, bw = max(w * 0.7, 0.8)
                    if b.joins > 0 { g.setFillColor(green.cgColor); let bh = mh * CGFloat(b.joins) / maxMove; g.fill(CGRect(x: x, y: y + mh - bh, width: bw, height: bh)) }
                    if b.leaves > 0 { g.setFillColor(red.cgColor); g.fill(CGRect(x: x, y: y + mh, width: bw, height: mh * CGFloat(b.leaves) / maxMove)) }
                }
                y += 2 * mh + 8
                text(date(d.buckets.first?.start ?? d.from), m + 30, y, 8, muted)
                text(date(d.to), m + width, y, 8, muted, w: 200, right: true)
                y += 24
            } else { y += 6 }
            // Best posts.
            text(loc("Top posts"), m, y, 13, ink, bold: true); y += 22
            for (i, t) in d.top.enumerated() where y <= pageH - m - 30 {
                text("\(i + 1).", m, y, 11, blue, bold: true, w: 20)
                text(t.label, m + 20, y, 11, ink, w: width - 20)
                text(topLine(t), m + 20, y + 18, 9, muted, w: width - 20)
                y += 38
            }
        }
    }
}
