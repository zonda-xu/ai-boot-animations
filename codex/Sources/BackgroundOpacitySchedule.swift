import Foundation

struct BackgroundOpacityPeriod: Codable, Equatable {
    var startMinute: Int
    var endMinute: Int
    var opacity: Double

    fileprivate func contains(_ minute: Int) -> Bool {
        if startMinute < endMinute { return minute >= startMinute && minute < endMinute }
        return startMinute > endMinute && (minute >= startMinute || minute < endMinute)
    }
}

enum BackgroundOpacitySchedule {
    static let title = "按时段调整背景不透明度"
    static let defaultPeriods = [BackgroundOpacityPeriod(startMinute: 22 * 60, endMinute: 8 * 60, opacity: 1)]
    private static let minutesPerDay = 24 * 60

    static func validationError(for periods: [BackgroundOpacityPeriod]) -> String? {
        var owners = [Int?](repeating: nil, count: minutesPerDay)
        for (index, period) in periods.enumerated() {
            let row = index + 1
            guard (0..<minutesPerDay).contains(period.startMinute), (0..<minutesPerDay).contains(period.endMinute) else {
                return "第 \(row) 个时段的时间必须在 00:00 到 23:59 之间。"
            }
            guard period.startMinute != period.endMinute else { return "第 \(row) 个时段的开始和结束时间相同。" }
            guard period.opacity.isFinite, (0...1).contains(period.opacity) else { return "第 \(row) 个时段的不透明度必须在 0% 到 100% 之间。" }
            let duration = (period.endMinute - period.startMinute + minutesPerDay) % minutesPerDay
            for offset in 0..<duration {
                let minute = (period.startMinute + offset) % minutesPerDay
                if let other = owners[minute] { return "第 \(row) 个时段与第 \(other) 个时段重叠。" }
                owners[minute] = row
            }
        }
        return nil
    }

    private static func minuteOfDay(_ date: Date, calendar: Calendar) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    static func opacity(at date: Date, periods: [BackgroundOpacityPeriod] = defaultPeriods,
                        calendar: Calendar = .autoupdatingCurrent) -> Double {
        let minute = minuteOfDay(date, calendar: calendar)
        return periods.first { $0.contains(minute) }?.opacity ?? 0
    }

    static func nextChange(after date: Date, periods: [BackgroundOpacityPeriod] = defaultPeriods,
                           calendar: Calendar = .autoupdatingCurrent) -> Date? {
        let boundaries = Set(periods.flatMap { [$0.startMinute, $0.endMinute] }).sorted()
        guard let first = boundaries.first else { return nil }
        var cursor = date
        while let minuteStart = calendar.dateInterval(of: .minute, for: cursor)?.start {
            let minute = minuteOfDay(cursor, calendar: calendar)
            let next = boundaries.first { $0 > minute } ?? (minutesPerDay + first)
            let candidate = minuteStart.addingTimeInterval(TimeInterval((next - minute) * 60))
            // Within a constant UTC offset, local minutes and elapsed minutes advance together.
            // At a clock jump, check whether a period was entered or left, then use the new offset.
            guard let jump = calendar.timeZone.nextDaylightSavingTimeTransition(after: cursor),
                  jump > cursor, jump <= candidate else { return candidate }
            let before = minuteOfDay(jump.addingTimeInterval(-1), calendar: calendar)
            let after = minuteOfDay(jump, calendar: calendar)
            let previousPeriod = periods.firstIndex { $0.contains(before) }
            let currentPeriod = periods.firstIndex { $0.contains(after) }
            if boundaries.contains(after) || previousPeriod != currentPeriod {
                return jump
            }
            cursor = jump
        }
        return nil
    }
}
