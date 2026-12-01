import AppKit

struct ResponseTimingSetting {
    let title: String
    let maximum: Double
    let keyPath: WritableKeyPath<Config, Double>

    static let hold = Self(title: "播放多久后开始淡出", maximum: 20, keyPath: \.responseHoldSeconds)
    static let fade = Self(title: "自动淡出时长", maximum: 10, keyPath: \.responseFadeSeconds)
    static let inputFade = Self(title: "点击输入框淡出时长", maximum: 5, keyPath: \.responseInputFadeSeconds)
    static let all = [hold, fade, inputFade]

    func normalized(_ seconds: Double) -> Double {
        (min(maximum, max(0, seconds)) * 10).rounded() / 10
    }

    static func label(_ seconds: Double) -> String {
        String(format: "%.1f 秒", seconds)
    }
}

/// AppKit tracks the knob continuously. Only the final mouse value is committed.
final class SecondsSlider: NSSlider {
    let setting: ResponseTimingSetting
    private(set) var isDragging = false
    var seconds: Double { setting.normalized(doubleValue) }

    init(setting: ResponseTimingSetting, value: Double) {
        self.setting = setting
        super.init(frame: .zero)
        minValue = 0
        maxValue = setting.maximum
        doubleValue = value
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        super.mouseDown(with: event)
        isDragging = false
        sendAction(action, to: target)
    }

    private func step(by delta: Double) -> Bool {
        let next = setting.normalized(seconds + delta)
        guard next != seconds else { return false }
        doubleValue = next
        return sendAction(action, to: target)
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.control, .command, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.specialKey {
        case .leftArrow, .downArrow: _ = step(by: -0.1)
        case .rightArrow, .upArrow: _ = step(by: 0.1)
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformIncrement() -> Bool { step(by: 0.1) }
    override func accessibilityPerformDecrement() -> Bool { step(by: -0.1) }
}
