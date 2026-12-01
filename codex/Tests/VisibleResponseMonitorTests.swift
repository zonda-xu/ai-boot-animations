import Foundation

@main
enum VisibleResponseMonitorTests {
    static func main() {
        let announcementCases: [(String, ResponseAnnouncement?)] = [
            ("Response started", .began), ("Response: hello", .progress),
            ("Response complete", .finished), ("Response complete: hello", .finishedWithText),
            ("回复已开始", .began), ("回复：甲", .progress),
            ("回复已完成", .finished), ("回复已完成：乙", .finishedWithText),
            ("回覆已開始", .began), ("回覆：甲", .progress),
            ("回覆已完成", .finished), ("回覆完成：乙", .finishedWithText),
            ("已開始回覆", .began), ("回覆完畢", .finished),
            ("", nil), ("Working", nil), ("The Response started yesterday", nil),
            ("Response completed elsewhere", nil)
        ]
        for (label, expected) in announcementCases {
            precondition(ResponseAnnouncement.classify(label) == expected,
                         "Unexpected response announcement classification for \(label)")
        }

        let textAttributes = ["AXValue": "", "AXTitle": "回复：甲"]
        let statusAttributes = ["AXValue": "", "AXTitle": "", "AXDescription": "Response complete: hello"]
        precondition(ResponseAnnouncement.read { textAttributes[$0] }?.status == .progress)
        precondition(ResponseAnnouncement.read { statusAttributes[$0] }?.status == .finishedWithText)
        precondition(ResponseAnnouncement.read { _ in "Working" } == nil)

        func expect(_ pulse: (active: Bool, started: Bool), active: Bool, started: Bool = false,
                    line: UInt = #line) {
            precondition(pulse.active == active && pulse.started == started,
                         "Expected (active: \(active), started: \(started)), got \(pulse)", line: line)
        }

        // A running turn stays dim until it actually emits response text.
        var stream = ResponsePulse()
        expect(stream.update(.began, region: 1, revision: 1, now: 0), active: false)
        expect(stream.update(.began, region: 1, revision: 1, now: 20), active: false)
        expect(stream.update(.progress, region: 1, revision: 2, now: 21), active: true, started: true)
        expect(stream.update(.progress, region: 1, revision: 3, now: 25), active: true)
        expect(stream.update(.progress, region: 1, revision: 3, now: 28), active: true)
        expect(stream.update(.progress, region: 1, revision: 3, now: 33), active: false)
        expect(stream.update(.progress, region: 1, revision: 4, now: 34), active: true)
        expect(stream.update(.finishedWithText, region: 1, revision: 5, now: 35), active: false)
        expect(stream.update(.finishedWithText, region: 1, revision: 5, now: 36), active: false)

        // Short replies may finish between polls. Replay once if we saw the start.
        var short = ResponsePulse()
        expect(short.update(.began, region: 2, revision: 1, now: 0), active: false)
        expect(short.update(.finishedWithText, region: 2, revision: 2, now: 1), active: false, started: true)
        expect(short.update(.finishedWithText, region: 2, revision: 2, now: 2), active: false)
        expect(short.update(.began, region: 2, revision: 3, now: 3), active: false)
        expect(short.update(.finished, region: 2, revision: 4, now: 4), active: false)

        // AX can coalesce the start and the end of a short answer. Only a live
        // notification from this exact region can turn that first sample into a replay.
        var immediate = ResponsePulse()
        expect(immediate.update(.finishedWithText, region: 3, revision: 1, now: 0, liveChange: true),
               active: false, started: true)
        expect(immediate.update(.finishedWithText, region: 3, revision: 1, now: 1, liveChange: true), active: false)
        expect(immediate.update(.progress, region: 4, revision: 1, now: 5, liveChange: true),
               active: true, started: true)
        expect(immediate.update(.progress, region: 4, revision: 2, now: 10), active: true)

        // A poll can observe the same text just before the native change notification arrives.
        var delayed = ResponsePulse()
        expect(delayed.update(.finishedWithText, region: 5, revision: 1, now: 0), active: false)
        expect(delayed.update(.finishedWithText, region: 5, revision: 1, now: 0.2, liveChange: true),
               active: false, started: true)
        expect(delayed.update(.finishedWithText, region: 5, revision: 1, now: 1, liveChange: true), active: false)
        expect(delayed.update(.progress, region: 6, revision: 2, now: 2), active: false)
        expect(delayed.update(.progress, region: 6, revision: 2, now: 2.1, liveChange: true),
               active: true, started: true)
        expect(delayed.update(.progress, region: 6, revision: 2, now: 8.5, liveChange: true), active: true)
        expect(delayed.update(.progress, region: 6, revision: 2, now: 10, liveChange: true), active: false)

        // Switching windows or conversations takes a new baseline. History never starts a replay.
        var navigation = ResponsePulse()
        expect(navigation.update(.finishedWithText, region: 10, revision: 1, now: 0), active: false)
        expect(navigation.update(.began, region: 10, revision: 2, now: 1), active: false)
        expect(navigation.update(.progress, region: 10, revision: 3, now: 2), active: true, started: true)
        expect(navigation.update(.progress, region: 20, revision: 1, now: 3), active: false)
        expect(navigation.update(.progress, region: 20, revision: 1, now: 4), active: false)
        // This new revision proves text was written after we opened this chat,
        // even though its "Response started" announcement happened off screen.
        expect(navigation.update(.progress, region: 20, revision: 2, now: 5), active: true, started: true)
        expect(navigation.update(.progress, region: 20, revision: 3, now: 5.5), active: true)
        expect(navigation.update(nil, region: nil, revision: nil, now: 6), active: false)
        expect(navigation.update(.finishedWithText, region: 10, revision: 4, now: 7), active: false)
        expect(navigation.update(.began, region: 10, revision: 5, now: 8), active: false)
        expect(navigation.update(.finishedWithText, region: 30, revision: 1, now: 9), active: false)

        print("Response streaming, pauses, short replies, history and navigation cases passed.")
    }
}
