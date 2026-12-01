import AppKit
import AVFoundation

// From the project directory, compile Sources/*.swift and this file with
// swiftc -D BACKGROUND_FADE_TESTS, then run the executable with assets as its argument.
enum BackgroundFadeTests {
    static func checkTimingSettings() throws {
        let decoder = JSONDecoder()
        let legacy = Data(#"{"responseIdleAlpha":0.13,"fadeStartSeconds":9.1}"#.utf8)
        var config = try decoder.decode(Config.self, from: legacy)
        precondition(config.responseHoldSeconds == 5 && config.responseFadeSeconds == 2 && config.responseInputFadeSeconds == 0.8)
        for setting in ResponseTimingSetting.all {
            let row = SliderRow(setting: setting, config: config)
            let slider = row.slider as! SecondsSlider
            row.onChange = { config[keyPath: setting.keyPath] = $0 }
            slider.doubleValue = 1.74
            row.changed()
            precondition(config[keyPath: setting.keyPath] == 1.7 && row.valueLabel.stringValue == "1.7 秒")
            precondition(slider.accessibilityPerformIncrement() && config[keyPath: setting.keyPath] == 1.8)
            precondition(slider.accessibilityPerformDecrement() && config[keyPath: setting.keyPath] == 1.7)
            config[keyPath: setting.keyPath] = setting.maximum
            row.refreshSeconds(config)
            precondition(slider.doubleValue == setting.maximum && !slider.accessibilityPerformIncrement())
        }
        let saved = try decoder.decode(Config.self, from: JSONEncoder().encode(config))
        precondition(saved.responseHoldSeconds == 20 && saved.responseFadeSeconds == 10 && saved.responseInputFadeSeconds == 5)
        precondition(saved.responseIdleAlpha == 0.13 && saved.fadeStartSeconds == 9.1)
        let invalid = Data(#"{"responseHoldSeconds":-2,"responseFadeSeconds":"old","responseInputFadeSeconds":80}"#.utf8)
        let clamped = try decoder.decode(Config.self, from: invalid)
        precondition(clamped.responseHoldSeconds == 0 && clamped.responseFadeSeconds == 2 && clamped.responseInputFadeSeconds == 5)
    }

    static func run() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try! checkTimingSettings()
        let assets = URL(fileURLWithPath: CommandLine.arguments[1])
        let timeline = buildTimeline(intro: assets.appendingPathComponent("intro.mp4"),
                                     loop: assets.appendingPathComponent("loop.mp4"), repeats: 4)
        precondition(timeline.loopStart.seconds > 7)
        let frame = CGRect(x: -14000, y: 6000, width: 620, height: 340)
        let fixture = makeBorderlessWindow(frame)
        fixture.ignoresMouseEvents = true
        fixture.orderBack(nil)
        let target = TargetWindow(number: fixture.windowNumber, screenBounds: frame, cocoaFrame: frame,
                                  coveredByOtherApp: false, fullyCovered: false, overlayNeedsOrdering: false)
        var config = Config()
        config.playsResponseAnimation = true
        config.outputOpacity = 0.65
        config.responseIdleAlpha = 0.10
        let show = Show(pid: getpid(), target: target, config: config, withIntro: false, timeline: timeline) { _ in }
        defer { show.teardown(); fixture.orderOut(nil) }
        let surface = show.playerView.surface
        func alpha() -> Double { Double(surface.presentation()?.opacity ?? surface.opacity) }
        func time() -> Double { show.player.currentTime().seconds }
        func wait(_ message: String, timeout: Double = 6, until condition: () -> Bool) {
            let end = Date(timeIntervalSinceNow: timeout)
            while Date() < end {
                if condition() { return }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
            precondition(condition(), "\(message), video=\(time()), alpha=\(alpha())")
        }
        func output() { show.responseChanged(active: true, firstText: true) }
        func opening() -> Bool { show.playingResponseIntro && time() < timeline.loopStart.seconds }

        wait("Initial loop failed", timeout: 15) { time() >= timeline.loopStart.seconds && abs(alpha() - 0.10) < 0.015 }
        output()
        wait("Opening failed") { opening() && time() > 0.1 }
        wait("Early fade") { time() >= 4.8 }
        precondition(abs(alpha() - 0.65) < 0.015)
        wait("Five-second boundary missed") { time() >= 5.7 }
        let midpoint = alpha()
        precondition(midpoint > 0.15 && midpoint < 0.63)
        show.responseChanged(active: false, firstText: false)
        show.responseChanged(active: true, firstText: false)
        wait("Fade did not finish") { time() >= 7.3 && abs(alpha() - 0.10) < 0.015 }
        wait("Media seam failed", timeout: timeline.loopStart.seconds) {
            !show.playingResponseIntro && time() > timeline.loopStart.seconds + 0.1
        }
        precondition(show.responseIsActive && abs(alpha() - 0.10) < 0.015)

        output()
        wait("Second opening failed") { opening() && alpha() > 0.22 && time() < 2 }
        let beforeClick = alpha()
        let clickedAt = time()
        show.composerClicked()
        let fade = surface.animation(forKey: "backgroundOpacity") as? CABasicAnimation
        guard let from = (fade?.fromValue as? NSNumber)?.doubleValue else { preconditionFailure("Missing click transition") }
        precondition(abs(from - beforeClick) < 0.04 && fade?.duration == 0.8)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
        precondition(alpha() > 0.10 && alpha() < beforeClick && time() > clickedAt)
        wait("Click did not dim") { abs(alpha() - 0.10) < 0.01 }
        show.responseChanged(active: true, firstText: false)
        precondition(abs(Double(surface.opacity) - 0.10) < 0.001)
        config.responseIdleAlpha = 0.17
        show.apply(config)
        wait("Live slider failed") { abs(alpha() - 0.17) < 0.01 }

        config.responseIdleAlpha = 0
        show.apply(config)
        wait("Invisible video did not stop") { !show.playingResponseIntro && show.player.rate == 0 && time() >= timeline.loopStart.seconds - 0.04 }
        output()
        wait("Zero-idle replay failed") { opening() && time() > 0.1 }
        wait("Zero fade failed") { time() >= 5.7 }
        precondition(alpha() > 0.05 && show.player.rate > 0)
        wait("Invisible decoder still running") { !show.playingResponseIntro && show.player.rate == 0 && alpha() < 0.001 && time() >= timeline.loopStart.seconds - 0.04 }
        let parked = time()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
        precondition(abs(time() - parked) < 0.01)

        output()
        wait("New reply did not rearm") { opening() && alpha() > 0.30 }
        config.playsResponseAnimation = false
        show.apply(config)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        config.playsResponseAnimation = true
        show.apply(config)
        output()
        wait("Obsolete fade stopped a new reply") { opening() && time() > 1 && abs(alpha() - 0.65) < 0.015 && show.player.rate > 0 }
        config.playsResponseAnimation = false
        show.apply(config)
        wait("Output-only mode did not resume") { time() >= timeline.loopStart.seconds && abs(alpha() - config.responseActiveAlpha) < 0.015 }
        show.composerClicked()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
        precondition(alpha() > 0.02 && alpha() < config.responseActiveAlpha - 0.02)
        precondition(show.player.currentItem === show.item && show.overlay.ignoresMouseEvents && show.player.volume == 0)

        func isParked() -> Bool { !show.playingResponseIntro && show.player.rate == 0 && time() >= timeline.loopStart.seconds - 0.04 }
        func transition() -> CABasicAnimation? { surface.animation(forKey: "backgroundOpacity") as? CABasicAnimation }
        config.playsResponseAnimation = true
        config.responseHoldSeconds = 1.2
        config.responseFadeSeconds = 0.6
        config.responseInputFadeSeconds = 1.4
        show.apply(config)
        output()
        wait("Adjusted replay failed") { opening() && time() > 0.3 }
        config.responseHoldSeconds = 3.8
        show.apply(config)
        wait("Extended hold failed") { time() >= 1.6 }
        precondition(show.usesOutputLevel && abs(alpha() - 0.65) < 0.015)
        config.responseHoldSeconds = 0.5
        show.apply(config)
        precondition(!show.usesOutputLevel && transition()?.duration == 0.6)
        wait("Shortened hold did not fade to idle", until: isParked)

        output()
        wait("Configured boundary missed") { opening() && !show.usesOutputLevel }
        precondition(time() >= 0.45 && time() < 1.2 && transition()?.duration == 0.6)
        config.responseHoldSeconds = 9
        show.apply(config)
        precondition(!show.usesOutputLevel)
        wait("Edited hold restarted an already dimming replay", until: isParked)

        output()
        wait("Input fade fixture failed") { opening() && alpha() > 0.5 }
        show.composerClicked()
        precondition(transition()?.duration == 1.4)
        wait("Custom input fade did not finish", until: isParked)

        config.responseInputFadeSeconds = 0
        show.apply(config)
        output()
        wait("Instant input fixture failed") { opening() && alpha() > 0.3 }
        show.composerClicked()
        precondition(transition() == nil && surface.opacity == 0)
        wait("Instant input fade failed", until: isParked)

        config.responseHoldSeconds = 0
        show.apply(config)
        output()
        wait("Zero hold skipped the whole fade") { opening() && !show.usesOutputLevel && alpha() > 0.1 && transition()?.duration == 0.6 }
        wait("Zero hold did not reach idle", until: isParked)
        config.responseFadeSeconds = 0
        show.apply(config)
        output()
        wait("Zero hold and zero fade did not park the decoder", until: isParked)
        precondition(surface.opacity == 0 && transition() == nil)
        print("Timing sliders, preference migration, default and custom playback, live hold edits, input fades and zero-duration transitions passed.")
    }
}
