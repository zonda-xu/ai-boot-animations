import Foundation

@main
enum BackgroundOpacityScheduleTests {
    static func main() {
        let iso = ISO8601DateFormatter()
        func check(_ zone: String, _ instant: String, _ expectedOpacity: Double, _ next: String?,
                   _ periods: [BackgroundOpacityPeriod] = BackgroundOpacitySchedule.defaultPeriods) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            let date = iso.date(from: instant)!
            precondition(BackgroundOpacitySchedule.opacity(at: date, periods: periods, calendar: calendar) == expectedOpacity,
                         "Unexpected opacity at \(instant) in \(zone)")
            let change = BackgroundOpacitySchedule.nextChange(after: date, periods: periods, calendar: calendar)
            precondition(change == next.flatMap { iso.date(from: $0) },
                         "Unexpected next change after \(instant) in \(zone)")
        }

        check("Asia/Shanghai", "2026-11-30T07:59:59+08:00", 1, "2026-11-30T08:00:00+08:00")
        check("Asia/Shanghai", "2026-11-30T08:00:00+08:00", 0, "2026-11-30T22:00:00+08:00")
        check("Asia/Shanghai", "2026-11-30T21:59:59+08:00", 0, "2026-11-30T22:00:00+08:00")
        check("Asia/Shanghai", "2026-11-30T14:00:00Z", 1, "2026-12-01T08:00:00+08:00")
        check("UTC", "2026-11-30T14:00:00Z", 0, "2026-11-30T22:00:00Z")
        check("Asia/Shanghai", "2026-12-01T00:00:00+08:00", 1, "2026-12-01T08:00:00+08:00")
        check("America/New_York", "2026-03-07T22:00:00-05:00", 1, "2026-03-08T08:00:00-04:00")
        check("America/New_York", "2026-10-31T22:00:00-04:00", 1, "2026-11-01T08:00:00-05:00")
        func period(_ start: Int, _ end: Int, _ opacity: Double) -> BackgroundOpacityPeriod {
            BackgroundOpacityPeriod(startMinute: start, endMinute: end, opacity: opacity)
        }
        let custom = [period(22*60+15, 7*60+50, 0.65), period(8*60+30, 11*60+45, 0.2),
                      period(11*60+45, 12*60, 0.2)]
        precondition(BackgroundOpacitySchedule.validationError(for: custom) == nil)
        precondition(BackgroundOpacitySchedule.validationError(for: []) == nil)
        for invalid in [[period(0, 0, 0.25)], [period(-1, 20, 0.5)], [period(1400, 1440, 0.5)],
                        [period(100, 120, .nan)], [period(100, 120, 1.01)],
                        [period(22*60+15, 8*60, 0.5), period(7*60, 9*60, 0.3)]] {
            precondition(BackgroundOpacitySchedule.validationError(for: invalid) != nil)
        }
        check("UTC", "2026-11-30T07:49:59Z", 0.65, "2026-11-30T07:50:00Z", custom)
        check("UTC", "2026-11-30T07:50:00Z", 0, "2026-11-30T08:30:00Z", custom)
        check("UTC", "2026-11-30T08:30:00Z", 0.2, "2026-11-30T11:45:00Z", custom)
        check("UTC", "2026-11-30T11:45:00Z", 0.2, "2026-11-30T12:00:00Z", custom)
        check("UTC", "2026-11-30T22:15:00Z", 0.65, "2026-12-01T07:50:00Z", custom)
        check("UTC", "2026-12-01T00:00:00Z", 0.65, "2026-12-01T07:50:00Z", custom)
        check("UTC", "2026-12-01T00:00:00Z", 0, nil, [])
        check("UTC", "2026-12-01T23:59:59Z", 0.3, "2026-12-02T00:00:00Z", [period(1200, 0, 0.3)])

        let spring = [period(135, 240, 0.5)]
        check("America/New_York", "2026-03-08T01:59:59-05:00", 0, "2026-03-08T03:00:00-04:00", spring)
        check("America/New_York", "2026-03-08T03:00:00-04:00", 0.5, "2026-03-08T04:00:00-04:00", spring)
        check("America/New_York", "2026-03-08T01:59:59-05:00", 0, "2026-03-09T02:15:00-04:00", [period(135, 165, 0.5)])
        let fall = [period(90, 130, 0.75)]
        check("America/New_York", "2026-11-01T01:45:00-04:00", 0.75, "2026-11-01T01:00:00-05:00", fall)
        check("America/New_York", "2026-11-01T01:00:00-05:00", 0, "2026-11-01T01:30:00-05:00", fall)
        check("America/New_York", "2026-11-01T01:30:00-05:00", 0.75, "2026-11-01T02:10:00-05:00", fall)
        print("Default, custom, empty, adjacent, overnight, DST and validation cases passed.")
    }
}
