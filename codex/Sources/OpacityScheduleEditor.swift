import AppKit

final class OpacityScheduleEditor: NSWindowController {
    private final class DocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private struct Row {
        let start = NSTextField()
        let end = NSTextField()
        let percent = NSTextField()
        let remove = NSButton(title: "删除", target: nil, action: nil)
    }

    private let onSave: ([BackgroundOpacityPeriod]) -> Void
    private var rows: [Row] = []
    private let rowsView = DocumentView()
    private let scroll = NSScrollView()
    private let grid = NSGridView(views: [])
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let percentFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 12
        return formatter
    }()

    init(periods: [BackgroundOpacityPeriod], onSave: @escaping ([BackgroundOpacityPeriod]) -> Void) {
        self.onSave = onSave
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 335),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "背景不透明度时段"
        window.contentMinSize = NSSize(width: 460, height: 280)
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let help = NSTextField(wrappingLabelWithString: "按本地时间填写，可跨午夜。未设置的时段为 0%。")
        help.textColor = .secondaryLabelColor
        let add = NSButton(title: "添加时段", target: self, action: #selector(addPeriod))
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelEdit))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(saveChanges))
        save.keyEquivalent = "\r"
        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let titles = ["开始时间", "结束时间", "不透明度（%）", ""].map { title -> NSTextField in
            let label = NSTextField(labelWithString: title)
            label.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
            return label
        }
        grid.addRow(with: titles)
        grid.columnSpacing = 14
        grid.rowSpacing = 8
        grid.xPlacement = .fill
        for (index, width) in [CGFloat(90), 90, 92, 60].enumerated() {
            grid.column(at: index).width = width
        }
        rowsView.addSubview(grid)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = rowsView
        rowsView.autoresizingMask = [.width]

        let content = NSView()
        window.contentView = content
        for view in [help, scroll, errorLabel, add, cancel, save] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            help.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            help.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            help.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: help.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: help.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: help.bottomAnchor, constant: 14),
            scroll.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -6),
            errorLabel.leadingAnchor.constraint(equalTo: help.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: help.trailingAnchor),
            errorLabel.bottomAnchor.constraint(equalTo: save.topAnchor, constant: -7),
            errorLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 16),
            add.leadingAnchor.constraint(equalTo: help.leadingAnchor),
            add.centerYAnchor.constraint(equalTo: save.centerYAnchor),
            cancel.trailingAnchor.constraint(equalTo: save.leadingAnchor, constant: -8),
            cancel.centerYAnchor.constraint(equalTo: save.centerYAnchor),
            save.trailingAnchor.constraint(equalTo: help.trailingAnchor),
            save.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])
        for period in periods { append(period) }
        sizeDocument()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func timeString(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    private static func minute(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    private func append(_ period: BackgroundOpacityPeriod) {
        let row = Row()
        row.start.stringValue = Self.timeString(period.startMinute)
        row.end.stringValue = Self.timeString(period.endMinute)
        row.percent.stringValue = percentFormatter.string(from: NSNumber(value: period.opacity * 100)) ?? ""
        row.start.setAccessibilityLabel("开始时间")
        row.end.setAccessibilityLabel("结束时间")
        row.percent.setAccessibilityLabel("不透明度百分比")
        row.start.placeholderString = "HH:mm"
        row.end.placeholderString = "HH:mm"
        row.remove.target = self
        row.remove.action = #selector(removePeriod(_:))
        rows.append(row)
        grid.addRow(with: [row.start, row.end, row.percent, row.remove])
    }

    private func sizeDocument() {
        let size = grid.fittingSize
        grid.frame = NSRect(origin: NSPoint(x: 2, y: 2), size: size)
        rowsView.frame.size = NSSize(width: max(size.width + 4, scroll.contentSize.width),
                                     height: size.height + 4)
    }

    @objc private func addPeriod() {
        let start = rows.last.flatMap { Self.minute($0.end.stringValue) } ?? 9 * 60
        append(BackgroundOpacityPeriod(startMinute: start, endMinute: (start + 60) % 1440, opacity: 1))
        errorLabel.stringValue = ""
        sizeDocument()
        guard let field = rows.last?.start else { return }
        grid.layoutSubtreeIfNeeded()
        field.scrollToVisible(field.bounds)
        window?.makeFirstResponder(field)
    }

    @objc private func removePeriod(_ sender: NSButton) {
        guard let index = rows.firstIndex(where: { $0.remove === sender }) else { return }
        rows.remove(at: index)
        grid.removeRow(at: index + 1)
        errorLabel.stringValue = ""
        sizeDocument()
    }

    @objc private func cancelEdit() { close() }

    @objc private func saveChanges() {
        window?.makeFirstResponder(nil)
        var periods: [BackgroundOpacityPeriod] = []
        for (index, row) in rows.enumerated() {
            guard let start = Self.minute(row.start.stringValue),
                  let end = Self.minute(row.end.stringValue) else {
                errorLabel.stringValue = "第 \(index + 1) 段的时间请用 24 小时制填写，例如 08:30。"
                let field = Self.minute(row.start.stringValue) == nil ? row.start : row.end
                field.scrollToVisible(field.bounds)
                window?.makeFirstResponder(field)
                return
            }
            let text = row.percent.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: percentFormatter.decimalSeparator ?? ".", with: ".")
            guard let percent = Double(text), percent.isFinite, (0...100).contains(percent) else {
                errorLabel.stringValue = "第 \(index + 1) 段的不透明度必须在 0 到 100 之间。"
                row.percent.scrollToVisible(row.percent.bounds)
                window?.makeFirstResponder(row.percent)
                return
            }
            periods.append(BackgroundOpacityPeriod(startMinute: start, endMinute: end, opacity: percent / 100))
        }
        if let message = BackgroundOpacitySchedule.validationError(for: periods) {
            errorLabel.stringValue = message
            return
        }
        onSave(periods)
        close()
    }
}
