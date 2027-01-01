#if os(macOS)
import AppKit
import VaultCore

/// The text of an emergency sheet, drawn on as many pages as it needs. Nothing of it is written to disk here.
struct EmergencyPage {
    var computer: String
    var vault: String
    /// The app's own backups.
    var backups: String
    /// The folder that gets a copy every day, if the user chose one.
    var folder: String?
    var items: [Credential] = []
    var date = Date()

    private static let margin: CGFloat = 56
    private static let labelWidth: CGFloat = 140
    /// A line across the page to write on.
    private static let rule = NSAttributedString.Key("VaultKeepRule")
    private static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

    func pdf(paper: CGSize) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: paper)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
        let text = text(), setter = CTFramesetterCreateWithAttributedString(text)
        let area = box.insetBy(dx: Self.margin, dy: Self.margin)
        func frame(from start: Int) -> CTFrame {
            CTFramesetterCreateFrame(setter, CFRange(location: start, length: 0), CGPath(rect: area, transform: nil), nil)
        }
        var frames: [CTFrame] = [], start = 0
        while start < text.length {
            let next = frame(from: start), length = CTFrameGetVisibleStringRange(next).length
            guard length > 0 else { break }
            frames.append(next)
            start += length
        }
        for (index, frame) in frames.enumerated() {
            context.beginPDFPage(nil)
            CTFrameDraw(frame, context)
            drawRules(of: frame, in: area, context)
            if frames.count > 1 {
                let number = CTLineCreateWithAttributedString(NSAttributedString(
                    string: "Page \(index + 1) of \(frames.count)", attributes: Self.style(.systemFont(ofSize: 9), color: .darkGray)))
                context.textPosition = CGPoint(x: area.maxX - CTLineGetTypographicBounds(number, nil, nil, nil), y: Self.margin / 2)
                CTLineDraw(number, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func drawRules(of frame: CTFrame, in area: CGRect, _ context: CGContext) {
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        for (line, origin) in zip(lines, origins) {
            let runs = CTLineGetGlyphRuns(line) as! [CTRun]
            guard runs.contains(where: { (CTRunGetAttributes($0) as NSDictionary)[Self.rule] != nil }) else { continue }
            context.setStrokeColor(.black)
            context.setLineWidth(0.75)
            context.strokeLineSegments(between: [CGPoint(x: area.minX, y: area.minY + origin.y), CGPoint(x: area.maxX, y: area.minY + origin.y)])
        }
    }

    // MARK: Text

    private static func style(_ font: NSFont, color: NSColor = .black, before: CGFloat = 0, after: CGFloat = 0,
                              height: CGFloat = 0, indent: CGFloat = 0) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacingBefore = before
        paragraph.paragraphSpacing = after
        paragraph.minimumLineHeight = height
        paragraph.headIndent = indent
        paragraph.tabStops = indent > 0 ? [NSTextTab(textAlignment: .left, location: indent)] : []
        return [.font: font, colorKey: color.cgColor, .paragraphStyle: paragraph]
    }

    private func text() -> NSAttributedString {
        let text = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 11), mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        func add(_ line: String, _ style: [NSAttributedString.Key: Any]) {
            text.append(NSAttributedString(string: line + "\n", attributes: style))
        }
        func heading(_ line: String) { add(line, Self.style(.boldSystemFont(ofSize: 14), before: 18, after: 6)) }
        func plain(_ line: String) { add(line, Self.style(body, after: 4)) }
        func step(_ number: Int, _ line: String) { add("\(number).\t\(line)", Self.style(body, after: 4, indent: 20)) }
        func row(_ label: String, _ value: String, isSecret: Bool = false) {
            // A line of the value may not begin a paragraph of its own, which would start at the left edge.
            let value = value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\u{2028}")
            let style = Self.style(body, after: 4, indent: Self.labelWidth)
            let line = NSMutableAttributedString(string: label.replacingOccurrences(of: "\n", with: " ") + "\t",
                                                 attributes: style.merging([Self.colorKey: NSColor.darkGray.cgColor]) { $1 })
            line.append(NSAttributedString(string: value + "\n", attributes: isSecret ? style.merging([.font: mono]) { $1 } : style))
            text.append(line)
        }

        add("VaultKeep Emergency Sheet", Self.style(.boldSystemFont(ofSize: 22), after: 4))
        plain("Made on \(date.formatted(date: .long, time: .omitted)) on \(computer). With this page and the master password, you or someone you trust can open the vault. Keep it where nobody else finds it.")

        heading("Master password")
        add("\u{00A0}", Self.style(body, after: 6, height: 40).merging([Self.rule: true]) { $1 })
        plain("Write it by hand, and make 0 and O, and 1, l and I look different. VaultKeep does not know it. Without it nobody can open the vault, and nobody can reset it.")

        heading("Where the vault is")
        row("Vault", vault)
        row("Backups on this Mac", backups)
        row("Backup folder", folder ?? "None. The vault and its backups are only on this Mac.")

        heading("How to open it on another Mac")
        step(1, folder == nil ? "Take the newest file whose name ends in .vaultkeep from one of the places above."
             : "Take the newest file whose name ends in .vaultkeep from the backup folder, or from one of the other places above.")
        step(2, "Download VaultKeep from https://github.com/d41sys/vaultkeep/releases. The page with the download says how to open it the first time.")
        step(3, "Open VaultKeep, choose Start from a Backup File, choose the file and enter the master password.")

        for item in items {
            heading(item.displayTitle.replacingOccurrences(of: "\n", with: " "))
            for field in Self.fields(of: item) { row(field.name, field.value, isSecret: field.isSecret) }
        }
        return text
    }

    /// Everything a person needs of an item. In secrets a space is drawn, as it could be overlooked.
    static func fields(of item: Credential) -> [(name: String, value: String, isSecret: Bool)] {
        var fields: [(name: String, value: String, isSecret: Bool)] = []
        func add(_ name: String, _ value: String, isSecret: Bool = false) {
            if !value.isEmpty { fields.append((name, isSecret ? value.replacingOccurrences(of: " ", with: "␣") : value, isSecret)) }
        }
        if let card = item.card {
            add("Name on card", card.holder.value)
            // In groups, as on the card.
            if !card.number.value.isEmpty { fields.append(("Number", card.number.value, true)) }
            add("Expiry date", card.expiry.value)
            add("Security code", card.code.value, isSecret: true)
            add("PIN", card.pin.value, isSecret: true)
        }
        add("Username", item.username.value)
        add("Password", item.password.value, isSecret: true)
        for url in item.urls.value { add("Website", url) }
        add("One-time code key", item.totpSecret.value, isSecret: true)
        for field in item.customFields.value { add(field.name.isEmpty ? "Field" : field.name, field.value, isSecret: field.isSecret) }
        add(item.kind == .note ? "Text" : "Notes", item.notes.value)
        if fields.contains(where: { $0.isSecret && $0.value.contains("␣") }) { fields.append(("", "␣ stands for a space.", false)) }
        return fields
    }
}
#endif
