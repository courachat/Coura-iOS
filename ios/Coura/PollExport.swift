import SwiftUI
import UIKit
import UniformTypeIdentifiers

// A poll's results exported (Android PollResultsScreen export), never a voter's name: a PDF (the
// whole report: title, question, state and totals, ring chart with its legend, each answer with
// its bar, the quiz explanation, the "Other" texts for the author) or a CSV (the figures for a
// spreadsheet). Made on the phone, saved where the user picks.
enum PollExport {
    struct Row { let label: String; let votes: Int; let color: UIColor }

    private static let hexes: [Int] = [0x3B82F6, 0x10B981, 0xF59E0B, 0xEF4444, 0x8B5CF6, 0x06B6D4, 0xEC4899, 0x84CC16, 0xF97316, 0x6366F1, 0x14B8A6, 0xA855F7, 0x64748B]
    private static func color(_ hex: Int) -> UIColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        return UIColor(red: r, green: g, blue: b, alpha: 1)
    }
    static let palette: [UIColor] = hexes.map(color)

    static func fileName(_ spec: PollSpec, ext: String) -> String {
        let q = String(spec.question.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || " _-".unicodeScalars.contains($0) })
            .trimmingCharacters(in: .whitespaces).prefix(40)
        return String(localized: "Poll", bundle: AppLanguage.bundle) + " - " + q + "." + ext
    }

    static func csv(_ rows: [Row], total: Int) -> Data {
        var s = "\u{FEFF}" + String(localized: "Answer,Votes,%", bundle: AppLanguage.bundle) + "\n"
        for r in rows {
            let pct = total == 0 ? 0 : Double(r.votes) * 100 / Double(total)
            s += "\"" + r.label.replacingOccurrences(of: "\"", with: "\"\"") + "\"," + String(r.votes) + "," + String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), pct) + "\n"
        }
        return Data(s.utf8)
    }

    static func pdf(spec: PollSpec, source: String, status: String, figures: String, voters: Int, total: Int,
                    rows: [Row], otherTexts: [String]) -> Data {
        let pageW: CGFloat = 595, pageH: CGFloat = 842, margin: CGFloat = 40, width = pageW - 2 * margin
        let muted = UIColor(red: 0.42, green: 0.45, blue: 0.5, alpha: 1)
        let dark = UIColor(red: 0.07, green: 0.09, blue: 0.15, alpha: 1)
        let body = UIColor(red: 0.22, green: 0.25, blue: 0.32, alpha: 1)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: pageW, height: pageH))
        let exported = String(format: String(localized: "Exported %@", bundle: AppLanguage.bundle),
                              DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .short))
        return renderer.pdfData { ctx in
            var y = margin
            ctx.beginPage()
            func attrs(_ size: CGFloat, _ color: UIColor, _ bold: Bool) -> [NSAttributedString.Key: Any] {
                [.font: bold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size), .foregroundColor: color]
            }
            // Defaults resolved inside: a nested function's default values cannot use the locals around it.
            func text(_ t: String, _ size: CGFloat, _ colorIn: UIColor? = nil, bold: Bool = false, x xIn: CGFloat? = nil, w wIn: CGFloat? = nil, after: CGFloat = 6) {
                let color = colorIn ?? dark, x = xIn ?? margin, w = wIn ?? width
                let s = NSAttributedString(string: t, attributes: attrs(size, color, bold))
                let h = ceil(s.boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin, context: nil).height)
                if y + h > pageH - margin { ctx.beginPage(); y = margin }
                s.draw(with: CGRect(x: x, y: y, width: w, height: h), options: .usesLineFragmentOrigin, context: nil)
                y += h + after
            }
            text(String(localized: "Poll results", bundle: AppLanguage.bundle), 20, bold: true, after: 2)
            text((source.isEmpty ? "" : source + " · ") + exported, 10, muted, after: 16)
            text(spec.question, 15, bold: true, after: 4)
            if !spec.description.isEmpty { text(spec.description, 11, body, after: 4) }
            text(status + " · " + figures, 10, muted, after: 14)

            // Ring chart, the number of voters in its middle, the legend beside it.
            let ring: CGFloat = 170, stroke = ring * 0.18
            if y + ring > pageH - margin { ctx.beginPage(); y = margin }
            let cg = ctx.cgContext
            let center = CGPoint(x: margin + ring / 2, y: y + ring / 2)
            var start = -CGFloat.pi / 2
            cg.setLineWidth(stroke)
            for r in rows where total > 0 && r.votes > 0 {
                let sweep = 2 * CGFloat.pi * CGFloat(r.votes) / CGFloat(total)
                cg.setStrokeColor(r.color.cgColor)
                cg.addArc(center: center, radius: (ring - stroke) / 2, startAngle: start, endAngle: start + sweep - (sweep < 2 * .pi ? 0.02 : 0), clockwise: false)
                cg.strokePath()
                start += sweep
            }
            let n = NSAttributedString(string: String(voters), attributes: attrs(26, dark, true))
            let ns = n.size()
            n.draw(at: CGPoint(x: center.x - ns.width / 2, y: center.y - ns.height / 2))
            var ly = y + 10
            for r in rows {
                cg.setFillColor(r.color.cgColor)
                cg.fillEllipse(in: CGRect(x: margin + ring + 25, y: ly + 1, width: 10, height: 10))
                let pct = total == 0 ? 0 : r.votes * 100 / total
                NSAttributedString(string: String((r.label + " (\(pct) %)").prefix(60)), attributes: attrs(11, dark, false))
                    .draw(at: CGPoint(x: margin + ring + 42, y: ly - 1))
                ly += 18
            }
            y += max(ring, ly - y) + 18

            // One block per answer: its label, its votes, its bar.
            for (i, r) in rows.enumerated() {
                let pct = total == 0 ? 0 : CGFloat(r.votes) * 100 / CGFloat(total)
                let right = spec.quiz == i
                if y + 48 > pageH - margin { ctx.beginPage(); y = margin }
                text((right ? "✓ " : "") + r.label, 12, right ? UIColor(red: 0.09, green: 0.64, blue: 0.29, alpha: 1) : dark, bold: true, w: width - 120, after: 0)
                let v = NSAttributedString(string: "\(r.votes) · \(Int(pct)) %", attributes: attrs(10, muted, false))
                v.draw(at: CGPoint(x: pageW - margin - v.size().width, y: y - 16))
                cg.setFillColor(UIColor(red: 0.9, green: 0.91, blue: 0.92, alpha: 1).cgColor)
                cg.addPath(UIBezierPath(roundedRect: CGRect(x: margin, y: y + 2, width: width, height: 6), cornerRadius: 3).cgPath); cg.fillPath()
                cg.setFillColor(r.color.cgColor)
                cg.addPath(UIBezierPath(roundedRect: CGRect(x: margin, y: y + 2, width: width * pct / 100, height: 6), cornerRadius: 3).cgPath); cg.fillPath()
                y += 22
            }
            if spec.quiz != nil && !spec.explanation.isEmpty { text(spec.explanation, 11, body, after: 12) }
            if !otherTexts.isEmpty {
                y += 6
                text(String(localized: "Other", bundle: AppLanguage.bundle), 12, bold: true, after: 4)
                for t in otherTexts { text("« " + t + " »", 11, body, after: 4) }
            }
        }
    }
}

// A file handed to the system "save to Files" sheet with its own type (PDF, CSV).
struct ExportDoc: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf, .commaSeparatedText, .data] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
