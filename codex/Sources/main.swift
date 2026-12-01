// GPT 开机动画 —— 外置浮层小程序（Claude 开机动画的姊妹版）
// 检测 ChatGPT 桌面端（含 Codex，bundle id com.openai.codex）启动 → 盖在它的主窗口上播放开屏动画 → 进入循环帧后半透明、点击穿透，作为循环背景一直播放，点「跳过」关掉。
// 不修改 ChatGPT.app 的任何文件。
//
// Copyright (C) 2026 wynneceles
// 本程序以 GNU GPL v3 发布，见仓库根目录 LICENSE。
// This program is free software under the GNU General Public License v3.

import AppKit
import ApplicationServices
import AVFoundation
import CoreImage

let targetBundleID = "com.openai.codex"   // ChatGPT 桌面端（和 Codex 是同一个应用）
let showSettingsNote = Notification.Name("io.github.celestewynne0506-pixel.gpt-boot-animation.show-settings")

// MARK: - 配置

struct ManualOpacityOverride: Codable, Equatable {
    let began: Date
    let expires: Date?
    let timeZoneID: String

    func isActive(at date: Date, calendar: Calendar) -> Bool {
        timeZoneID == calendar.timeZone.identifier && began <= date && (expires.map { date < $0 } ?? true)
    }
}

struct Config: Codable {
    /// ChatGPT 启动时播放开屏动画
    var playIntro = true
    /// 开屏后（或不放开屏时直接）保留半透明的循环背景
    var loopBackground = true
    /// 成片里进入循环帧的时间点（秒）：甩牌落定（第 335 帧 11.17s）后，第 342 帧 ≈ 11.4s 开始透出
    var fadeStartSeconds = 11.4
    /// 从不透明淡到半透明用多久
    var fadeDurationSeconds = 1.2
    /// 最近一次拖动滑块选定的值，在定时边界之后也保留供手动模式使用。
    var residualAlpha = 0.25
    var usesResponseOpacity = true
    var responseIdleAlpha = 0.10
    var responseActiveAlpha = 0.80
    var playsResponseAnimation = false
    var responseAnimationAlpha: Double?
    var responseHoldSeconds = 5.0
    var responseFadeSeconds = 2.0
    var responseInputFadeSeconds = 0.8
    var usesNightOpacity = true
    var opacityPeriods = BackgroundOpacitySchedule.defaultPeriods
    var manualOpacityOverride: ManualOpacityOverride?
    /// 开屏动画音量 0~1
    var introVolume = 1.0
    /// 开屏字幕（时间是成片里的秒数）
    var showSubtitles = true
    /// 字幕入场、出场各渐变多久
    var subtitleFadeSeconds = 0.5
    /// 字幕大小：第一句大约占窗口宽度的比例（0.6 = 60%）
    var subtitleWidthRatio = 0.6
    var subtitles: [Subtitle] = [
        Subtitle(text: "Every answer... is already in my hand.", start: 3.2, end: 7.2),
        Subtitle(text: "All I lack... is your question.", start: 8.65, end: 11.6),
    ]

    init() {}
    // 老版本的设置文件缺字段时，用默认值补上，不会整个作废
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = Config()
        func get<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? fallback
        }
        let legacyEnabled = ((try? d.container(keyedBy: Legacy.self).decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil)
        playIntro = get(.playIntro, legacyEnabled ?? def.playIntro)
        loopBackground = get(.loopBackground, def.loopBackground)
        fadeStartSeconds = get(.fadeStartSeconds, def.fadeStartSeconds)
        fadeDurationSeconds = get(.fadeDurationSeconds, def.fadeDurationSeconds)
        residualAlpha = min(1, max(0, get(.residualAlpha, def.residualAlpha)))
        usesResponseOpacity = get(.usesResponseOpacity, def.usesResponseOpacity)
        responseIdleAlpha = min(1, max(0, get(.responseIdleAlpha, def.responseIdleAlpha)))
        responseActiveAlpha = min(1, max(0, get(.responseActiveAlpha, def.responseActiveAlpha)))
        playsResponseAnimation = get(.playsResponseAnimation, def.playsResponseAnimation)
        if let value = try? c.decode(Double.self, forKey: .responseAnimationAlpha) {
            responseAnimationAlpha = min(1, max(0, value))
        }
        responseHoldSeconds = ResponseTimingSetting.hold.normalized(get(.responseHoldSeconds, def.responseHoldSeconds))
        responseFadeSeconds = ResponseTimingSetting.fade.normalized(get(.responseFadeSeconds, def.responseFadeSeconds))
        responseInputFadeSeconds = ResponseTimingSetting.inputFade.normalized(get(.responseInputFadeSeconds, def.responseInputFadeSeconds))
        usesNightOpacity = get(.usesNightOpacity, def.usesNightOpacity)
        let periods = get(.opacityPeriods, def.opacityPeriods)
        if BackgroundOpacitySchedule.validationError(for: periods) == nil {
            opacityPeriods = periods
            manualOpacityOverride = try? c.decode(ManualOpacityOverride.self, forKey: .manualOpacityOverride)
        }
        introVolume = get(.introVolume, def.introVolume)
        showSubtitles = get(.showSubtitles, def.showSubtitles)
        subtitleFadeSeconds = get(.subtitleFadeSeconds, def.subtitleFadeSeconds)
        subtitleWidthRatio = get(.subtitleWidthRatio, def.subtitleWidthRatio)
        subtitles = get(.subtitles, def.subtitles)
        // 1.0.0 的第二句是 "Now tell me yours."（8.9–11.3s），1.1.0 换了台词和配音；没被用户改过的就跟着换
        if let i = subtitles.firstIndex(where: { $0.text == "Now tell me yours." && $0.start == 8.9 && $0.end == 11.3 }) {
            subtitles[i] = def.subtitles[1]
        }
    }
    private enum Legacy: String, CodingKey { case enabled }

    // 播放开场片段时沿用常驻背景的淡度。完全透明的空闲背景仍可在有输出时看见动画。
    var outputOpacity: Double {
        get {
            if playsResponseAnimation { return responseAnimationAlpha ?? (responseIdleAlpha > 0 ? responseIdleAlpha : 0.10) }
            return responseActiveAlpha
        }
        set {
            if playsResponseAnimation { responseAnimationAlpha = newValue }
            else { responseActiveAlpha = newValue }
        }
    }

    func backgroundOpacity(responseIsActive: Bool, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Double {
        if usesResponseOpacity { return responseIsActive ? outputOpacity : responseIdleAlpha }
        return backgroundOpacity(at: date, calendar: calendar)
    }

    func backgroundOpacity(at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Double {
        if !usesNightOpacity || manualOpacityOverride?.isActive(at: date, calendar: calendar) == true {
            return residualAlpha
        }
        return BackgroundOpacitySchedule.opacity(at: date, periods: opacityPeriods, calendar: calendar)
    }

    mutating func setManualOpacity(_ value: Double, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) {
        residualAlpha = min(1, max(0, value))
        if !usesNightOpacity {
            manualOpacityOverride = nil
        } else if manualOpacityOverride?.isActive(at: date, calendar: calendar) != true {
            let next = BackgroundOpacitySchedule.nextChange(after: date, periods: opacityPeriods, calendar: calendar)
            manualOpacityOverride = ManualOpacityOverride(began: date, expires: next, timeZoneID: calendar.timeZone.identifier)
        }
    }

    static var dir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/GPTBootAnimation")
    }
    static var file: URL { dir.appendingPathComponent("config.json") }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: file),
              let c = try? JSONDecoder().decode(Config.self, from: data) else {
            let c = Config(); c.save(); return c
        }
        c.save()   // 补齐新字段
        return c
    }
    func save() {
        try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: Config.file, options: .atomic)
    }
}

struct Subtitle: Codable { var text: String; var start: Double; var end: Double }

// MARK: - 日志

#if BACKGROUND_FADE_TESTS
let logURL = URL(fileURLWithPath: "/dev/null")
#else
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/GPTBootAnimation.log")
#endif

func log(_ msg: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let line = "\(f.string(from: Date())) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: logURL)
    }
}

// MARK: - 找 ChatGPT 的主窗口（只读位置、PID、层级，不读标题，不需要任何授权）

struct TargetWindow {
    let number: Int
    let screenBounds: CGRect   // Accessibility 与 Core Graphics 都以主屏左上角为原点。
    let cocoaFrame: NSRect
    let coveredByOtherApp: Bool
    let fullyCovered: Bool
    let overlayNeedsOrdering: Bool
}

func findTargetWindow(pid: pid_t, overlayNumber: Int? = nil, preferFrontWindow: Bool = false) -> TargetWindow? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: (Int, CGRect)?
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
              (w[kCGWindowLayer as String] as? Int) == 0,
              let num = w[kCGWindowNumber as String] as? Int,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
        if let a = w[kCGWindowAlpha as String] as? Double, a <= 0 { continue }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        if r.width < 300 || r.height < 200 { continue }
        if preferFrontWindow { best = (num, r); break }
        if best == nil || r.width * r.height > best!.1.width * best!.1.height { best = (num, r) }
    }
    guard let (num, r) = best, let primary = NSScreen.screens.first else { return nil }
    // 列表由前到后排；排在 ChatGPT 窗口前面、又和它重叠的别家窗口，代表 ChatGPT 窗口被盖住了
    let me = getpid()
    var covered = false
    var fullyCovered = false
    var overlayAboveTarget = false
    var coveringWindowBelowOverlay = false
    for w in list {
        let number = w[kCGWindowNumber as String] as? Int
        if number == num { break }
        if let overlayNumber, number == overlayNumber { overlayAboveTarget = true }
        guard let owner = w[kCGWindowOwnerPID as String] as? Int32, owner != pid, owner != me,
              (w[kCGWindowLayer as String] as? Int) == 0,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
        if let a = w[kCGWindowAlpha as String] as? Double, a <= 0 { continue }
        let bounds = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        if bounds.intersects(r) {
            covered = true
            if overlayAboveTarget { coveringWindowBelowOverlay = true }
            if bounds.contains(r), (w[kCGWindowAlpha as String] as? Double ?? 1) >= 1 { fullyCovered = true }
        }
    }
    // CG 坐标原点在主屏左上角，Cocoa 在主屏左下角
    let y = primary.frame.height - r.origin.y - r.height
    return TargetWindow(number: num, screenBounds: r, cocoaFrame: NSRect(x: r.origin.x, y: y, width: r.width, height: r.height),
                        coveredByOtherApp: covered, fullyCovered: fullyCovered,
                        overlayNeedsOrdering: !overlayAboveTarget || coveringWindowBelowOverlay)
}

// MARK: - 把开屏和循环拼成一条时间线，放到末尾后跳回循环开始处

struct Timeline { let asset: AVAsset; let loopStart: CMTime }

func buildTimeline(intro: URL?, loop: URL, repeats: Int) -> Timeline {
    let comp = AVMutableComposition()
    let video = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
    let audio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
    var cursor = CMTime.zero

    func append(_ url: URL, count: Int) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let sourceVideo = asset.tracks(withMediaType: .video).first else { return }
        let videoRange = sourceVideo.timeRange
        let sourceAudio = asset.tracks(withMediaType: .audio).first
        let audioRange = sourceAudio.map {
            let range = $0.timeRange
            return CMTimeRange(start: range.start, duration: CMTimeMinimum(range.duration, videoRange.duration))
        }
        video.preferredTransform = sourceVideo.preferredTransform
        for _ in 0..<count {
            try? video.insertTimeRange(videoRange, of: sourceVideo, at: cursor)
            if let sourceAudio, let audioRange {
                try? audio.insertTimeRange(audioRange, of: sourceAudio, at: cursor)
            }
            cursor = cursor + videoRange.duration
        }
    }

    if let intro { append(intro, count: 1) }
    let loopStart = cursor
    append(loop, count: repeats)
    return Timeline(asset: comp.copy() as! AVComposition, loopStart: loopStart)
}

// MARK: - 视图

final class PlayerView: NSView {
    let playerLayer = AVPlayerLayer()
    let surface = CALayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = surface
        surface.backgroundColor = NSColor.black.cgColor
        surface.cornerRadius = 17          // 跟 ChatGPT 窗口圆角对齐（macOS 26 上实测约 17pt）
        surface.masksToBounds = true
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.frame = bounds
        playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        surface.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class SkipButtonView: NSView {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "跳过 ›")
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer!.cornerRadius = frame.height / 2
        layer!.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor
        layer!.borderColor = NSColor(white: 1, alpha: 0.35).cgColor
        layer!.borderWidth = 1
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.frame = NSRect(x: 0, y: (frame.height - 17) / 2, width: frame.width, height: 17)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// 英文花体字幕：Bodoni 72 Book Italic（macOS 自带），白字 + 细黑描边 + 柔和阴影，背景再亮也看得清
final class SubtitleView: NSView {
    /// 两层叠起来：底层只画黑色描边 + 柔和阴影，上层是纯白字。黑边只露在字外圈一点点，白字不会被吃成灰色
    let outline = NSTextField(labelWithString: "")
    let fill = NSTextField(labelWithString: "")
    /// 外部统一用它控制渐显渐隐
    let label = NSView()
    var widthRatio = 0.6
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.wantsLayer = true
        label.alphaValue = 0
        for f in [outline, fill] { f.alignment = .center; label.addSubview(f) }
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setText(_ text: String) {
        // 字号按窗口宽度算，比例在设置文件 subtitleWidthRatio 里改；窗口特别扁时再按高度限一下
        // 实测 Bodoni 72 斜体下，第一句宽度 ≈ 字号 × 15.5，所以 字号 = 窗口宽 × 比例 ÷ 15.5
        let size = max(18, min(bounds.width * widthRatio / 15.5, bounds.height * 0.09))
        let font = NSFont(name: "BodoniSvtyTwoITCTT-BookIta", size: size)
            ?? NSFontManager.shared.convert(NSFont(name: "Georgia", size: size) ?? .systemFont(ofSize: size), toHaveTrait: .italicFontMask)
        let para = NSMutableParagraphStyle(); para.alignment = .center
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.75)
        shadow.shadowBlurRadius = size * 0.25
        shadow.shadowOffset = .zero
        outline.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: font, .paragraphStyle: para, .foregroundColor: NSColor.clear,
            .strokeColor: NSColor(white: 0, alpha: 0.9), .strokeWidth: 5.0,   // 正数 = 只描边
            .shadow: shadow,
        ])
        fill.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: font, .paragraphStyle: para, .foregroundColor: NSColor.white,
        ])
        layoutLabel()
    }
    func layoutLabel() {
        fill.sizeToFit()
        let w = min(fill.frame.width + 24, bounds.width - 40), h = fill.frame.height + 12
        label.frame = NSRect(x: (bounds.width - w) / 2, y: bounds.height * 0.15 - h / 2, width: w, height: h)   // 字的中线在离底边 15% 处
        outline.frame = label.bounds; fill.frame = label.bounds
    }
    override func layout() { super.layout(); layoutLabel() }
}

func makeBorderlessWindow(_ frame: NSRect) -> NSWindow {
    let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    w.isOpaque = false
    w.backgroundColor = .clear
    w.hasShadow = false
    w.isReleasedWhenClosed = false
    w.level = .normal
    // 让 AppKit 在调度中心暂时隐藏浮层，避免它和目标窗口被分开排列。
    // 只待在目标窗口所在的桌面：切桌面时不会被带到别的桌面闪一下；每次重新显示时搬到当前桌面
    w.collectionBehavior = [.moveToActiveSpace, .transient, .fullScreenAuxiliary, .ignoresCycle]
    return w
}

// MARK: - 一次播放

final class Show {
    enum Phase { case intro, revealed, ending, done }

    let pid: pid_t
    var config: Config
    let withIntro: Bool
    let onDone: (Show) -> Void
    var phase = Phase.intro

    let overlay: NSWindow
    let skipWin: NSWindow
    let subWin: NSWindow
    let subView: SubtitleView
    let playerView: PlayerView
    let player = AVPlayer()
    let timeline: Timeline
    let item: AVPlayerItem
    var subObserver: Any?
    var currentSub = -1
    var tick: Timer?
    var rampTimer: Timer?
    var timeObserver: Any?
    var volObserver: Any?
    private var responseFadeObserver: Any?
    private var responseFadeRevision = 0
    var readyObs: NSKeyValueObservation?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var mouseMonitor: Any?
    private var responseMonitor: VisibleResponseMonitor?
    var responseConnection: ResponseConnection { responseMonitor?.connection ?? .window }
    private(set) var responseIsActive = false
    var onResponseStateChange: (() -> Void)?
    private enum ResponsePlayback { case loop, opening, fadingBackToLoop }
    private var responsePlayback = ResponsePlayback.loop
    var playingResponseIntro: Bool { responsePlayback == .opening }
    private var seekRevision = 0
    private var seekingBackground = false
    private var loggedAutomaticPlayback = false
    private static let interactionFade = 0.8
    private var responseDimmed = false
    private var responseGeneration = 0
    private var opacityRevision = 0
    private var fadingToZero = false
    var usesOutputLevel: Bool { !responseDimmed && (responseIsActive || playingResponseIntro) }
    var canPreviewResponse: Bool {
        phase == .revealed && !paused && !playingResponseIntro && config.usesResponseOpacity && config.playsResponseAnimation
    }
    private var dragTrackingUntil: TimeInterval = 0
    private static let dragReleaseGrace: TimeInterval = 0.06
    private var sleeping = false
    private var targetIsHidden = false
    var inLoopAudio = false
    var endObserver: NSObjectProtocol?
    var lastTarget = -1
    var lastFrame = NSRect.zero
    var sysAnim = false          // 窗口在做系统动画（最小化、还原、缩放、分屏）时浮层先藏起来
    var stableSince = Date()
    private(set) var paused = false   // 菜单「暂停循环背景」：画面停在当前这一帧，背景照样盖着

    init(pid: pid_t, target: TargetWindow, config: Config, withIntro: Bool,
         timeline: Timeline, onDone: @escaping (Show) -> Void) {
        self.pid = pid; self.config = config; self.withIntro = withIntro; self.onDone = onDone
        self.timeline = timeline
        item = AVPlayerItem(asset: timeline.asset)
        player.automaticallyWaitsToMinimizeStalling = false

        overlay = makeBorderlessWindow(target.cocoaFrame)
        playerView = PlayerView(frame: NSRect(origin: .zero, size: target.cocoaFrame.size))
        playerView.autoresizingMask = [.width, .height]
        overlay.contentView = playerView

        let frame = target.cocoaFrame
        skipWin = makeBorderlessWindow(NSRect(x: frame.maxX - 90, y: frame.maxY - 72, width: 72, height: 28))
        let btn = SkipButtonView(frame: NSRect(x: 0, y: 0, width: 72, height: 28))
        skipWin.contentView = btn

        subWin = makeBorderlessWindow(target.cocoaFrame)
        subWin.ignoresMouseEvents = true
        subView = SubtitleView(frame: NSRect(origin: .zero, size: target.cocoaFrame.size))
        subView.autoresizingMask = [.width, .height]
        subWin.contentView = subView
        btn.onClick = { [weak self] in self?.skipIntro() }

        playerView.playerLayer.player = player
        let shownAt = Date()
        readyObs = playerView.playerLayer.observe(\.isReadyForDisplay) { l, _ in
            if l.isReadyForDisplay { DispatchQueue.main.async { log("第一帧出画面，用时 \(Int(Date().timeIntervalSince(shownAt) * 1000))ms") } }
        }
        player.replaceCurrentItem(with: item)
        player.actionAtItemEnd = .none

        // 放完后跳回循环开头，避免重播开屏。
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self, self.phase != .done, !self.paused else { return }
            log("时间线放到头，跳回循环开头继续")
            self.seekBackground(to: self.timeline.loopStart)
        }

        volObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: timeline.loopStart)], queue: .main) { [weak self] in
            // A callback queued before a backward seek belongs to the previous pass.
            guard let self, self.phase == .revealed, !self.seekingBackground,
                  self.player.currentTime() >= self.timeline.loopStart - CMTime(value: 1, timescale: 30) else { return }
            if self.playingResponseIntro {
                // 开场和循环同属一条时间线，播到接缝只更新状态，让视频继续往前走。
                self.cancelResponseFade()
                self.responsePlayback = .loop
                self.responseDimmed = true
                self.updateBackgroundOpacity(over: self.config.responseFadeSeconds)
                self.onResponseStateChange?()
            } else if !self.inLoopAudio {
                self.hideSubtitles()
                self.inLoopAudio = true
                self.rampVolume(to: 0, over: 1.5)
                self.updatePlayback(for: self.config.backgroundOpacity(responseIsActive: self.usesOutputLevel))
            }
        }

        if withIntro {
            overlay.ignoresMouseEvents = false   // 开屏阶段拦住点击
            player.volume = Float(config.introVolume)
            let fadeAt = CMTimeMinimum(CMTime(seconds: config.fadeStartSeconds, preferredTimescale: 600), timeline.loopStart)
            timeObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: fadeAt)], queue: .main) { [weak self] in
                self?.reveal()
            }
            if config.showSubtitles && !config.subtitles.isEmpty {
                subObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                    self?.updateSubtitle(at: t.seconds)
                }
            }
        } else {
            phase = .revealed
            inLoopAudio = true
            overlay.ignoresMouseEvents = true
            playerView.layer?.backgroundColor = NSColor.clear.cgColor
            playerView.surface.opacity = 0
            player.volume = 0
        }

        place(target)
        if withIntro {
            overlay.addChildWindow(subWin, ordered: .above)    // 字幕单独一层，不跟着背景变半透明
            overlay.addChildWindow(skipWin, ordered: .above)   // 「跳过」只用来跳过开屏；循环背景在菜单栏关
        }
        overlay.orderFront(nil)
        overlay.order(.above, relativeTo: target.number)
        log(withIntro ? "开始播放开屏动画，ChatGPT 窗口 \(target.number) \(target.cocoaFrame)"
                      : "直接开启循环背景，ChatGPT 窗口 \(target.number)")
        if withIntro {
            player.play()
        } else {
            seekBackground(to: timeline.loopStart, fade: config.fadeDurationSeconds)
        }

    }

    func startTrackingWindow() {
        guard tick == nil, phase != .done else { return }
        scheduleFollow(every: 0.1)
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self, !self.sleeping, self.phase != .done else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if event.type == .leftMouseDown {
                guard self.overlay.isVisible,
                      self.lastFrame.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation) else { return }
                if self.usesOutputLevel, let cgEvent = event.cgEvent {
                    let receiver = cgEvent.getIntegerValueField(.eventTargetUnixProcessID)
                    let deliveredToWindow = event.windowNumber > 0 && event.windowNumber == self.lastTarget
                    if receiver == Int64(self.pid) || deliveredToWindow ||
                        (receiver <= 0 && event.windowNumber <= 0 && NSWorkspace.shared.frontmostApplication?.processIdentifier == self.pid) {
                        let generation = self.responseGeneration
                        self.responseMonitor?.onComposerClick(at: cgEvent.location) { [weak self] in
                            guard let self, self.responseGeneration == generation else { return }
                            self.composerClicked()
                        }
                    }
                }
            } else {
                guard now <= self.dragTrackingUntil else { return }
            }
            // 先捕获按下，避免等到低频定时器才发现拖动；松手后再跟几帧。
            self.dragTrackingUntil = now + Self.dragReleaseGrace
            self.refreshTracking()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.refreshTracking()
            })
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.phase != .done else { return }
                self.sleeping = true
                self.setTargetHidden(true)
                self.stopTrackingResponses()
                self.dragTrackingUntil = 0
                self.tick?.invalidate()
            })
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.sleeping = false
                self?.refreshTracking()
            })
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            // 别的 App 到前台：它的窗口可能马上盖到 ChatGPT 上，窗口列表要晚几十毫秒才反映出来，先立刻降回普通层级，免得浮层压在它上面
            if let self, let app, app.processIdentifier != self.pid {
                self.lastOtherActivation = Date()
                if self.overlay.level != .normal {
                    for w in [self.overlay, self.subWin, self.skipWin] { w.level = .normal }
                    if self.lastTarget >= 0 { self.overlay.order(.above, relativeTo: self.lastTarget) }
                }
            }
            self?.refreshTracking()
        })
    }
    var lastOtherActivation = Date.distantPast

    private func scheduleFollow(every interval: TimeInterval) {
        if let tick, tick.isValid, tick.timeInterval == interval { return }
        tick?.invalidate()
        // 固定节拍，避免把每次查询耗时额外加到下一帧的等待时间。
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshTracking()
        }
        timer.tolerance = interval >= 0.1 ? interval / 10 : 0
        tick = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshTracking() {
        guard !sleeping, phase != .done else { return }
        let interval = follow()
        if phase != .done { scheduleFollow(every: interval) }
    }

    private func trackResponses(in target: TargetWindow) {
        guard phase == .revealed, config.usesResponseOpacity, !target.fullyCovered else {
            stopTrackingResponses()
            return
        }
        if responseMonitor == nil {
            responseMonitor = VisibleResponseMonitor { [weak self] active, firstText in
                self?.responseChanged(active: active, firstText: firstText)
            }
            responseMonitor?.onSourceDetached = { [weak self] in
                guard let self else { return }
                self.responseGeneration &+= 1
                self.responseDimmed = true
                self.stopResponseAnimation()
                self.updateBackgroundOpacity()
            }
            responseMonitor?.onConnectionChange = { [weak self] connection in
                log("输出检测 · \(connection.rawValue)")
                self?.onResponseStateChange?()
            }
        }
        responseMonitor?.track(pid: pid, windowNumber: target.number, frame: target.screenBounds)
    }

    func responseChanged(active: Bool, firstText: Bool) {
        guard phase == .revealed, config.usesResponseOpacity else { return }
        responseIsActive = active
        if firstText && !playingResponseIntro {
            if config.playsResponseAnimation && !paused {
                playResponseAnimation(automatic: true)
            } else {
                responseGeneration &+= 1
                responseDimmed = false
            }
        }
        updateBackgroundOpacity()
        onResponseStateChange?()
    }

    private func cancelResponseFade() {
        if let observer = responseFadeObserver {
            responseFadeRevision &+= 1
            player.removeTimeObserver(observer)
            responseFadeObserver = nil
        }
    }

    private func scheduleResponseFade(startingPlayback: Bool = false) {
        cancelResponseFade()
        guard phase == .revealed, playingResponseIntro, !seekingBackground, !responseDimmed else { return }
        let boundary = CMTime(seconds: config.responseHoldSeconds, preferredTimescale: 600)
        if player.currentTime() >= boundary {
            // With no hold, the first frame starts at output opacity and fades immediately.
            let firstFrameOpacity = startingPlayback && boundary == .zero ? Float(config.outputOpacity) : nil
            dimResponse(over: config.responseFadeSeconds, from: firstFrameOpacity)
            return
        }
        // Short custom clips use the existing loop boundary to start the fade.
        guard boundary < timeline.loopStart else { return }
        let revision = responseFadeRevision
        responseFadeObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: boundary)], queue: .main) { [weak self] in
            guard let self, self.responseFadeRevision == revision, self.playingResponseIntro else { return }
            self.dimResponse(over: self.config.responseFadeSeconds)
        }
    }

    private func dimResponse(over duration: TimeInterval, from firstFrameOpacity: Float? = nil) {
        guard phase == .revealed, config.usesResponseOpacity, usesOutputLevel else { return }
        cancelResponseFade()
        responseDimmed = true
        updateBackgroundOpacity(over: duration, from: firstFrameOpacity)
        onResponseStateChange?()
    }

    func composerClicked() { dimResponse(over: config.responseInputFadeSeconds) }

    private func stopTrackingResponses() {
        guard let monitor = responseMonitor else { return }
        responseGeneration &+= 1
        responseMonitor = nil
        monitor.stop()
        stopResponseAnimation()
        if responseIsActive {
            responseIsActive = false
            updateBackgroundOpacity()
            onResponseStateChange?()
        }
    }

    func playResponseAnimation(automatic: Bool) {
        guard canPreviewResponse, timeline.loopStart > .zero,
              config.outputOpacity > 0 || config.responseIdleAlpha > 0 else { return }
        responseGeneration &+= 1
        responseDimmed = false
        responsePlayback = .opening
        rampTimer?.invalidate()
        if !inLoopAudio { hideSubtitles() }
        inLoopAudio = true
        player.volume = 0
        // 常驻背景的窗口、视频图层和播放器全部沿用，只把播放头移回开场。
        seekBackground(to: .zero)
        if automatic && !loggedAutomaticPlayback {
            loggedAutomaticPlayback = true
            log("收到当前对话的新文字，触发常驻背景动画")
        }
        onResponseStateChange?()
    }

    private func stopResponseAnimation() {
        cancelResponseFade()
        guard responsePlayback != .loop else { return }
        guard phase == .revealed else { responsePlayback = .loop; return }
        if paused || seekingBackground || targetIsHidden {
            responsePlayback = .loop
            seekBackground(to: timeline.loopStart)
        } else if playingResponseIntro {
            // Leave the old chat's footage while the layer is invisible, then ease into the new background.
            responsePlayback = .fadingBackToLoop
            updateBackgroundOpacity(over: Self.interactionFade / 2)
        }
        onResponseStateChange?()
    }

    private func seekBackground(to time: CMTime, fade: TimeInterval = Show.interactionFade) {
        guard phase == .revealed else { return }
        seekRevision &+= 1
        let revision = seekRevision
        seekingBackground = true
        player.pause()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.phase == .revealed, self.seekRevision == revision else { return }
                self.seekingBackground = false
                if !finished && self.playingResponseIntro {
                    self.stopResponseAnimation()
                    return
                }
                if self.playingResponseIntro {
                    let duration = self.responseDimmed ? self.config.responseInputFadeSeconds : min(fade, self.config.responseHoldSeconds)
                    self.scheduleResponseFade(startingPlayback: true)
                    self.updateBackgroundOpacity(over: duration)
                } else {
                    self.updateBackgroundOpacity(over: fade)
                }
            }
        }
    }

    func place(_ t: TargetWindow) {
        let frame = t.cocoaFrame
        guard frame != lastFrame else { return }
        if overlay.frame.size != frame.size {
            overlay.setFrame(frame, display: true)
            if subWin.parent === overlay { subWin.setFrame(frame, display: true) }
            if skipWin.parent === overlay {
                skipWin.setFrameOrigin(NSPoint(x: frame.maxX - 90, y: frame.maxY - 72))
            }
        } else if overlay.frame.origin != frame.origin {
            // 子窗口会随父窗口一起移动。
            overlay.setFrameOrigin(frame.origin)
        }
        lastFrame = frame
    }

    /// 跟着 ChatGPT 窗口移动/缩放，并保持正好压在它上面（不会盖到别的 App 的窗口）
    private func follow() -> TimeInterval {
        guard let t = findTargetWindow(pid: pid, overlayNumber: overlay.windowNumber, preferFrontWindow: config.usesResponseOpacity) else {
            setTargetHidden(true)
            stopTrackingResponses()
            if overlay.isVisible { overlay.orderOut(nil) }
            sysAnim = true; stableSince = Date()   // 再出现时多半是从 Dock 还原的动画，等停稳再露面
            if NSRunningApplication(processIdentifier: pid) == nil { finish(fast: true) }
            return 0.1   // 最小化期间查窗口列表很便宜，0.1 秒一查，还原时背景能马上回来
        }
        setTargetHidden(t.fullyCovered)
        if lastTarget != t.number && lastTarget >= 0 { stopTrackingResponses() }
        trackResponses(in: t)
        let now = ProcessInfo.processInfo.systemUptime
        let frameChanged = t.cocoaFrame != lastFrame
        let mouseDown = NSEvent.pressedMouseButtons & 1 != 0
        if mouseDown && (frameChanged || now <= dragTrackingUntil) {
            dragTrackingUntil = now + Self.dragReleaseGrace
        }
        let trackingDrag = now <= dragTrackingUntil
        if frameChanged {
            // 最小化、分屏等系统动画期间先隐藏浮层，拖动结束的最后几帧继续跟随。
            if !trackingDrag && !sysAnim && overlay.isVisible { log("窗口在做系统动画，浮层先藏起来"); sysAnim = true }
            if sysAnim { stableSince = Date(); lastFrame = t.cocoaFrame }
        }
        if sysAnim {
            if overlay.isVisible { overlay.orderOut(nil) }
            if Date().timeIntervalSince(stableSince) < 0.18 { return 0.1 }   // 停稳 0.18 秒再回来
            sysAnim = false
            lastFrame = .zero   // 让 place 一定按最新位置重设一次
            log("窗口停稳，浮层回来")
        }
        place(t)
        if overlay.isVisible && !overlay.isOnActiveSpace { overlay.orderOut(nil) }   // 目标窗口被挪到别的桌面：重新显示一次，浮层才会跟过去
        // ChatGPT 窗口没被别的 App 压着（不管 ChatGPT 在不在前台）：浮层放到浮动层级，点 ChatGPT 时它把自己窗口提上来也盖不过浮层
        //   （以前只在 ChatGPT 在前台时才升，别的 App 最小化后再点 ChatGPT，ChatGPT 会先盖过浮层一两帧，看着就是闪黑）
        // 被别的 App 压着：降回普通层级，紧贴在 ChatGPT 窗口上方，不会盖住别的 App（这种情况点 ChatGPT 仍可能轻微闪一下：ChatGPT 提窗口比外部程序快，抢不过）
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        // 别的 App 刚到前台的 0.3 秒内先不升（它的窗口可能正要盖上来，窗口列表还没反映）；ChatGPT 自己在前台不受限
        let otherJustActivated = frontPID != pid && Date().timeIntervalSince(lastOtherActivation) < 0.3
        // 编辑时段和拖动设置滑块时，即使背景为 100%，也要让设置窗口显示在动画前面。
        let level: NSWindow.Level = !t.coveredByOtherApp && !otherJustActivated && frontPID != getpid() ? .floating : .normal
        // 先把层级定好再显示，直接排到最终位置，不经过「先到最前面、再退回 ChatGPT 上方」的中间状态
        let levelChanged = overlay.level != level
        if levelChanged {
            for w in [overlay, subWin, skipWin] { w.level = level }
        }
        let wasVisible = overlay.isVisible
        if level == .normal {
            if !wasVisible || levelChanged || t.overlayNeedsOrdering {
                overlay.order(.above, relativeTo: t.number)
            }
        } else if !wasVisible { overlay.orderFront(nil) }
        if t.number != lastTarget { lastTarget = t.number; log("跟随窗口 \(t.number)") }
        if t.fullyCovered { return 0.5 }
        guard trackingDrag else { return 0.1 }
        let refreshRate = overlay.screen?.maximumFramesPerSecond ?? 60
        return 1.0 / Double(min(120, max(60, refreshRate)))
    }

    /// 点「跳过」：跳过开屏。开着循环背景就直接跳到循环段并透出界面，否则整个关掉
    func skipIntro() {
        guard phase == .intro else { return }
        log("点了跳过开屏")
        guard config.loopBackground else { finish(fast: true); return }
        hideSubtitles()
        // 先把当前这一帧截下来盖在上面，跳到循环段后再让它慢慢淡出，不会硬切
        let snap = CALayer()
        if let img = currentFrameImage() {
            snap.contents = img
            snap.contentsGravity = .resizeAspectFill
            snap.frame = playerView.bounds
            snap.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            playerView.layer!.addSublayer(snap)
        }
        player.seek(to: timeline.loopStart, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.9)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
                CATransaction.setCompletionBlock { snap.removeFromSuperlayer() }
                snap.opacity = 0
                CATransaction.commit()
            }
        }
        inLoopAudio = true
        rampVolume(to: 0, over: 0.9)   // 开屏音效随画面一起淡出，循环背景静音
        reveal(quick: true)
    }

    func currentFrameImage() -> CGImage? {
        let t = item.currentTime()
        func grab(_ asset: AVAsset, tolerance: Double) -> CGImage? {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = CMTime(seconds: tolerance, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: tolerance, preferredTimescale: 600)
            return try? gen.copyCGImage(at: t, actualTime: nil)
        }
        // 开屏在时间线最前面，时间与 intro.mp4 一致；优先直接从开屏文件抓帧，
        // 避免解析 1000 段 AVComposition 的额外开销以及个别关键帧前的 -11832 失败重试
        if t < timeline.loopStart,
           let intro = Bundle.main.url(forResource: "intro", withExtension: "mp4") {
            let asset = AVURLAsset(url: intro)
            if let img = grab(asset, tolerance: 0.05) ?? grab(asset, tolerance: 0.2) { return img }
        }
        if let img = grab(timeline.asset, tolerance: 0.05) { return img }
        log("跳过时没抓到当前帧，直接切换")
        return nil
    }

    // 字幕：按播放时间算透明度，入场、出场按 subtitleFadeSeconds 渐显渐隐（默认 0.5 秒）
    func updateSubtitle(at t: Double) {
        guard phase == .intro || phase == .revealed, config.showSubtitles else { return }
        let fade = config.subtitleFadeSeconds
        guard let i = config.subtitles.firstIndex(where: { t >= $0.start && t <= $0.end }) else {
            if currentSub >= 0 && subView.label.alphaValue > 0 { log(String(format: "字幕 %d 消失，视频时间 %.3fs", currentSub + 1, t)) }
            subView.label.alphaValue = 0; return
        }
        let sub = config.subtitles[i]
        if i != currentSub { currentSub = i; subView.widthRatio = config.subtitleWidthRatio; subView.setText(sub.text); log(String(format: "字幕 %d 出现，视频时间 %.3fs", i + 1, t)) }
        let a = min(1, (t - sub.start) / fade, (sub.end - t) / fade)
        subView.label.alphaValue = CGFloat(max(0, a))
    }

    func hideSubtitles() {
        if let o = subObserver { player.removeTimeObserver(o); subObserver = nil }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.4
            subView.label.animator().alphaValue = 0
        }
    }

    func reveal(quick: Bool = false) {
        guard phase == .intro else { return }
        phase = .revealed
        overlay.ignoresMouseEvents = true   // 透出后点击直接落到 ChatGPT 上
        playerView.layer?.backgroundColor = NSColor.clear.cgColor   // 万一视频层某帧没画出来，露出的是 ChatGPT 而不是黑块
        overlay.removeChildWindow(skipWin); skipWin.orderOut(nil)   // 进入循环背景后不再显示「跳过」
        if !config.loopBackground {
            log("进入循环帧，循环背景已关，淡出")
            finish(fast: false); return
        }
        log("进入循环背景")
        updateBackgroundOpacity(over: quick ? 0.9 : config.fadeDurationSeconds)
        // 开屏音效（冲击声、闪光）照常放完，等进入循环文件再换音量
    }

    /// 暂停 / 继续循环背景。只在循环背景阶段有用；开屏还在放时不让暂停
    func setPaused(_ p: Bool) {
        guard phase == .revealed, p != paused else { return }
        paused = p
        if p { stopResponseAnimation() }
        updatePlayback(for: config.backgroundOpacity(responseIsActive: usesOutputLevel))
        log(p ? "暂停循环背景" : "继续播放循环背景")
    }

    private func setTargetHidden(_ hidden: Bool) {
        guard targetIsHidden != hidden else { return }
        targetIsHidden = hidden
        if phase == .revealed { updatePlayback(for: Double(playerView.surface.opacity)) }
    }

    private func updatePlayback(for opacity: Double) {
        let invisible = inLoopAudio && opacity == 0 && !fadingToZero
        let hiddenOpening = playingResponseIntro && (responseDimmed || (config.outputOpacity == 0 && config.responseIdleAlpha == 0))
        if invisible && !seekingBackground && (responsePlayback == .fadingBackToLoop || hiddenOpening) {
            cancelResponseFade()
            responsePlayback = .loop
            seekBackground(to: timeline.loopStart)
            onResponseStateChange?()
            return
        }
        if paused || seekingBackground || targetIsHidden || sleeping || (invisible && !playingResponseIntro) {
            if player.timeControlStatus != .paused { player.pause() }
        } else if player.timeControlStatus == .paused { player.play() }
    }

    func updateBackgroundOpacity(over duration: TimeInterval = Show.interactionFade, at date: Date = Date(), from firstFrameOpacity: Float? = nil) {
        guard phase == .revealed, !seekingBackground else { return }
        let opacity = responsePlayback == .fadingBackToLoop ? 0 : config.backgroundOpacity(responseIsActive: usesOutputLevel, at: date)
        let surface = playerView.surface
        let target = Float(opacity)
        if surface.opacity != target || (firstFrameOpacity ?? target) != target {
            let current = firstFrameOpacity ?? surface.presentation()?.opacity ?? surface.opacity
            let animate = duration > 0 && abs(current - target) > 0.0001
            opacityRevision &+= 1
            let revision = opacityRevision
            fadingToZero = animate && target == 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surface.opacity = target
            if animate {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = current
                fade.toValue = target
                fade.duration = duration
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if fadingToZero {
                    CATransaction.setCompletionBlock { [weak self] in
                        guard let self, self.phase == .revealed, self.opacityRevision == revision else { return }
                        self.fadingToZero = false
                        self.updatePlayback(for: 0)
                    }
                }
                surface.add(fade, forKey: "backgroundOpacity")
            } else {
                surface.removeAnimation(forKey: "backgroundOpacity")
            }
            CATransaction.commit()
        }
        updatePlayback(for: opacity)
    }

    func apply(_ c: Config) {
        let levelsChanged = c.residualAlpha != config.residualAlpha || c.responseIdleAlpha != config.responseIdleAlpha
            || c.outputOpacity != config.outputOpacity
        let modeChanged = c.usesResponseOpacity != config.usesResponseOpacity || c.playsResponseAnimation != config.playsResponseAnimation
        let opacityChanged = levelsChanged || modeChanged || c.usesNightOpacity != config.usesNightOpacity
            || c.opacityPeriods != config.opacityPeriods || c.manualOpacityOverride != config.manualOpacityOverride
        let volumeChanged = c.introVolume != config.introVolume
        let holdChanged = c.responseHoldSeconds != config.responseHoldSeconds
        config = c
        guard phase != .ending && phase != .done else { return }
        if modeChanged { responseDimmed = false }
        if !c.usesResponseOpacity { stopTrackingResponses() }
        if !c.usesResponseOpacity || !c.playsResponseAnimation { stopResponseAnimation() }
        if opacityChanged { updateBackgroundOpacity(over: levelsChanged && !modeChanged ? 0 : Self.interactionFade) }
        if holdChanged { scheduleResponseFade() }
        if volumeChanged {
            rampTimer?.invalidate()
            player.volume = inLoopAudio ? 0 : Float(c.introVolume)
        }
    }

    func rampVolume(to target: Float, over seconds: Double, then: (() -> Void)? = nil) {
        rampTimer?.invalidate()
        let start = player.volume, t0 = Date()
        rampTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let k = min(1, Date().timeIntervalSince(t0) / max(seconds, 0.01))
            self.player.volume = start + (target - start) * Float(k)
            if k >= 1 { timer.invalidate(); then?() }
        }
    }

    func finish(fast: Bool) {
        guard phase != .ending && phase != .done else { return }
        phase = .ending
        stopTrackingResponses()
        overlay.ignoresMouseEvents = true
        let d = fast ? 0.4 : 1.2
        log(fast ? "关闭（跳过）" : "淡出")
        skipWin.orderOut(nil)
        hideSubtitles()
        rampVolume(to: 0, over: d)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = d
            overlay.animator().alphaValue = 0
        }, completionHandler: { [weak self] in self?.teardown() })
    }

    func teardown() {
        guard phase != .done else { return }
        phase = .done
        stopTrackingResponses()
        tick?.invalidate(); rampTimer?.invalidate()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let o = timeObserver { player.removeTimeObserver(o) }
        if let o = volObserver { player.removeTimeObserver(o) }
        cancelResponseFade()
        if let o = subObserver { player.removeTimeObserver(o) }
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspace.removeObserver($0) }
        player.pause(); player.replaceCurrentItem(with: nil)
        overlay.removeChildWindow(skipWin); overlay.removeChildWindow(subWin)
        skipWin.orderOut(nil); subWin.orderOut(nil); overlay.orderOut(nil)
        log("播放结束")
        onDone(self)
    }
}

// MARK: - 菜单里的滑块

final class SliderRow: NSView {
    let slider: NSSlider
    let titleLabel: NSTextField
    let valueLabel = NSTextField(labelWithString: "")
    var onChange: ((Double) -> Void)?

    convenience init(title: String, value: Double, max: Double) {
        self.init(title: title, slider: NSSlider(value: value, minValue: 0, maxValue: max, target: nil, action: nil))
    }
    convenience init(setting: ResponseTimingSetting, config: Config) {
        self.init(title: setting.title, slider: SecondsSlider(setting: setting, value: config[keyPath: setting.keyPath]))
    }
    private init(title: String, slider: NSSlider) {
        self.slider = slider
        titleLabel = NSTextField(labelWithString: title)
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 46))
        titleLabel.font = .menuFont(ofSize: 13)
        titleLabel.frame = NSRect(x: 20, y: 24, width: 170, height: 17)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: 190, y: 24, width: 50, height: 17)
        slider.frame = NSRect(x: 18, y: 4, width: 224, height: 20)
        slider.isContinuous = true
        slider.setAccessibilityLabel(title)
        slider.target = self; slider.action = #selector(changed)
        addSubview(titleLabel); addSubview(valueLabel); addSubview(slider)
        refreshLabel()
    }
    required init?(coder: NSCoder) { fatalError() }
    func refreshLabel() {
        if let secondsSlider = slider as? SecondsSlider {
            let label = ResponseTimingSetting.label(secondsSlider.seconds)
            valueLabel.stringValue = label
            secondsSlider.setAccessibilityValueDescription(label)
        } else {
            valueLabel.stringValue = "\(Int((slider.doubleValue * 100).rounded()))%"
        }
    }
    func refreshSeconds(_ config: Config) {
        guard let secondsSlider = slider as? SecondsSlider, !secondsSlider.isDragging else { return }
        secondsSlider.doubleValue = config[keyPath: secondsSlider.setting.keyPath]
        refreshLabel()
    }
    func refreshBackgroundOpacity(_ config: Config) {
        slider.doubleValue = config.backgroundOpacity()
        slider.toolTip = config.usesNightOpacity ? "立即调整，到下一个时段开始或结束时恢复定时设置。" : "立即调整背景不透明度。"
        refreshLabel()
    }
    @objc func changed() {
        refreshLabel()
        if let secondsSlider = slider as? SecondsSlider {
            guard !secondsSlider.isDragging else { return }
            secondsSlider.doubleValue = secondsSlider.seconds
        }
        onChange?(slider.doubleValue)
    }
}

/// Each row always edits the same level, even if a response ends during a drag.
final class OpacityRows {
    let manual: SliderRow
    let output: SliderRow
    let idle: SliderRow
    var all: [SliderRow] { [manual, output, idle] }

    init(app: AppDelegate) {
        manual = SliderRow(title: "背景不透明度", value: app.config.backgroundOpacity(), max: 1)
        output = SliderRow(title: "输出时不透明度", value: app.config.outputOpacity, max: 1)
        idle = SliderRow(title: "其余时间不透明度", value: app.config.responseIdleAlpha, max: 1)
        manual.onChange = { [weak app] value in app?.setManualOpacity(value) }
        output.onChange = { [weak app] value in app?.update { $0.outputOpacity = value } }
        idle.onChange = { [weak app] value in app?.update { $0.responseIdleAlpha = value } }
    }

    func refresh(_ config: Config, active: Bool) {
        manual.refreshBackgroundOpacity(config)
        output.slider.doubleValue = config.outputOpacity
        idle.slider.doubleValue = config.responseIdleAlpha
        let title = config.playsResponseAnimation ? "输出背景不透明度" : "输出时不透明度"
        output.titleLabel.stringValue = active ? title + "（当前）" : title
        output.slider.setAccessibilityLabel(title)
        output.slider.toolTip = config.playsResponseAnimation ? "开场播放 \(ResponseTimingSetting.label(config.responseHoldSeconds)) 后，用 \(ResponseTimingSetting.label(config.responseFadeSeconds)) 过渡到“其余时间不透明度”。点击输入框可提前淡出。" : nil
        idle.titleLabel.stringValue = active ? "其余时间不透明度" : "其余时间不透明度（当前）"
        output.refreshLabel()
        idle.refreshLabel()
    }
}

// MARK: - 设置窗口（菜单栏图标被系统藏起来时也能调）

final class SettingsWindow: NSWindowController {
    let intro = NSButton(checkboxWithTitle: "打开 ChatGPT 时播放开屏动画", target: nil, action: nil)
    let loop = NSButton(checkboxWithTitle: "保留循环背景", target: nil, action: nil)
    let nightOpacity = NSButton(checkboxWithTitle: BackgroundOpacitySchedule.title, target: nil, action: nil)
    let responseOpacity = NSButton(checkboxWithTitle: "按当前对话输出调整", target: nil, action: nil)
    let responseAnimation = NSButton(checkboxWithTitle: "输出时在背景播放一次开场片段", target: nil, action: nil)
    let previewResponse = NSButton(title: "预览输出背景动画", target: nil, action: nil)
    let permission = NSButton(title: "授权检测对话输出…", target: nil, action: nil)
    let detectionStatus = NSTextField(wrappingLabelWithString: "")
    let opacityRows: OpacityRows
    let volume: SliderRow
    let section = NSSegmentedControl(labels: ["通用", "输出动画时间"], trackingMode: .selectOne, target: nil, action: nil)
    let generalPane = NSStackView()
    let timingPane = NSStackView()
    let timingRows: [SliderRow]
    let controls = NSStackView()
    weak var app: AppDelegate?

    init(app: AppDelegate) {
        self.app = app
        opacityRows = OpacityRows(app: app)
        volume = SliderRow(title: "开屏音量", value: app.config.introVolume, max: 1)
        timingRows = ResponseTimingSetting.all.map { setting in
            let row = SliderRow(setting: setting, config: app.config)
            row.onChange = { [weak app] seconds in
                guard let app, app.config[keyPath: setting.keyPath] != seconds else { return }
                app.update { $0[keyPath: setting.keyPath] = seconds }
            }
            return row
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 555),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "GPT 开机动画"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        section.selectedSegment = 0
        section.setAccessibilityLabel("设置分类")
        section.target = self; section.action = #selector(selectSection)
        intro.target = self; intro.action = #selector(toggled)
        loop.target = self; loop.action = #selector(toggled)
        nightOpacity.target = app; nightOpacity.action = #selector(AppDelegate.toggleNightOpacity)
        responseOpacity.target = app; responseOpacity.action = #selector(AppDelegate.toggleResponseOpacity)
        responseAnimation.target = app; responseAnimation.action = #selector(AppDelegate.toggleResponseAnimation)
        previewResponse.target = app; previewResponse.action = #selector(AppDelegate.previewResponseBackground)
        permission.target = app; permission.action = #selector(AppDelegate.requestOutputPermission)
        detectionStatus.font = .systemFont(ofSize: 12)
        detectionStatus.textColor = .secondaryLabelColor
        detectionStatus.preferredMaxLayoutWidth = 260
        permission.toolTip = "在辅助功能列表中允许 \(Bundle.main.bundlePath)"
        let editPeriods = NSButton(title: "编辑时段…", target: app, action: #selector(AppDelegate.editOpacityPeriods))
        volume.onChange = { [weak app] v in app?.update { $0.introVolume = v } }
        let b1 = NSButton(title: "播放一次开屏动画", target: app, action: #selector(AppDelegate.previewIntro))
        let b2 = NSButton(title: "开启循环背景", target: app, action: #selector(AppDelegate.previewLoop))
        let b3 = NSButton(title: "关掉动画 / 背景", target: app, action: #selector(AppDelegate.stopShow))
        let quit = NSButton(title: "退出 GPT 开机动画", target: app, action: #selector(AppDelegate.quitApp))
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = .command
        let tip = NSTextField(wrappingLabelWithString: "以后想打开这个窗口：在聚焦搜索（⌘空格）里搜 GPTBootAnimation 打开。")
        tip.font = .systemFont(ofSize: 11); tip.textColor = .secondaryLabelColor
        let timingTip = NSTextField(wrappingLabelWithString: "松手自动保存。选中滑块后，用左右方向键可微调 0.1 秒。")
        timingTip.font = .systemFont(ofSize: 12); timingTip.textColor = .secondaryLabelColor
        timingTip.preferredMaxLayoutWidth = 260
        let rows = opacityRows.all + [volume]
        for r in rows + timingRows { r.widthAnchor.constraint(equalToConstant: 260).isActive = true
                        r.heightAnchor.constraint(equalToConstant: 46).isActive = true }
        let backgroundActions = NSStackView(views: [b1, b2])
        backgroundActions.spacing = 6
        let generalViews: [NSView] = [intro, loop, nightOpacity, editPeriods, responseOpacity, detectionStatus, permission, responseAnimation] + rows + [backgroundActions, b3]
        generalViews.forEach { generalPane.addArrangedSubview($0) }
        timingRows.forEach { timingPane.addArrangedSubview($0) }
        timingPane.addArrangedSubview(timingTip)
        for pane in [generalPane, timingPane] {
            pane.orientation = .vertical; pane.alignment = .leading; pane.spacing = 10
        }
        generalPane.setCustomSpacing(16, after: loop)
        generalPane.setCustomSpacing(16, after: volume)
        timingPane.isHidden = true
        let stack = controls
        let views: [NSView] = [section, generalPane, timingPane, previewResponse, quit, tip]
        views.forEach { stack.addArrangedSubview($0) }
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        tip.preferredMaxLayoutWidth = 260
        let content = w.contentView!
        content.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: content.topAnchor),
                                     stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                                     stack.trailingAnchor.constraint(equalTo: content.trailingAnchor)])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc func selectSection() {
        let showsTiming = section.selectedSegment == 1
        generalPane.isHidden = showsTiming
        timingPane.isHidden = !showsTiming
        refresh()
    }

    func refresh() {
        guard let c = app?.config else { return }
        intro.state = c.playIntro ? .on : .off
        loop.state = c.loopBackground ? .on : .off
        nightOpacity.state = !c.usesResponseOpacity && c.usesNightOpacity ? .on : .off
        responseOpacity.state = c.usesResponseOpacity ? .on : .off
        responseAnimation.state = c.playsResponseAnimation ? .on : .off
        responseAnimation.isEnabled = c.usesResponseOpacity
        previewResponse.isEnabled = app?.show?.canPreviewResponse == true
        let trusted = AXIsProcessTrusted()
        detectionStatus.stringValue = app?.detectionStatusTitle ?? ""
        detectionStatus.isHidden = !c.usesResponseOpacity
        permission.title = "打开辅助功能设置…"
        permission.isHidden = !c.usesResponseOpacity || trusted
        opacityRows.manual.isHidden = c.usesResponseOpacity
        opacityRows.output.isHidden = !c.usesResponseOpacity
        opacityRows.idle.isHidden = !c.usesResponseOpacity
        opacityRows.refresh(c, active: app?.show?.usesOutputLevel == true)
        volume.slider.doubleValue = c.introVolume
        volume.refreshLabel()
        if !timingPane.isHidden { timingRows.forEach { $0.refreshSeconds(c) } }
        if let w = window, let content = w.contentView {
            content.layoutSubtreeIfNeeded()
            let height = ceil(controls.fittingSize.height)
            if abs(content.frame.height - height) > 1 { w.setContentSize(NSSize(width: 300, height: height)) }
        }
    }
    @objc func toggled() {
        app?.update { $0.playIntro = intro.state == .on; $0.loopBackground = loop.state == .on }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var config = Config.load()
    var statusItem: NSStatusItem!
    var introItem: NSMenuItem!
    var loopItem: NSMenuItem!
    var nightOpacityItem: NSMenuItem!
    var responseOpacityItem: NSMenuItem!
    var responseAnimationItem: NSMenuItem!
    var previewResponseItem: NSMenuItem!
    var outputPermissionItem: NSMenuItem!
    var detectionStatusItem: NSMenuItem!
    var loopNowItem: NSMenuItem!   // 开着背景时是「关掉循环背景」，没开时是「开启循环背景」
    var pauseItem: NSMenuItem!
    var opacityRows: OpacityRows!
    var opacityRowItems: [NSMenuItem] = []
    var introVolRow: SliderRow!
    var show: Show?
    var waiting: Timer?
    private var deferredBackgroundPID: pid_t?
    private var opacityTimer: Timer?
    private var periodEditor: OpacityScheduleEditor?
    var settings: SettingsWindow?
    var detectionStatusTitle: String {
        let status: String
        if !AXIsProcessTrusted() { status = ResponseConnection.permission.rawValue }
        else if let show, show.phase == .revealed {
            if show.paused { status = "循环背景已暂停" }
            else if show.responseIsActive { status = "已检测到当前对话输出" }
            else { status = show.responseConnection.rawValue }
        } else { status = show?.phase == .intro ? "等待开屏结束" : "等待循环背景开启" }
        return "输出检测 · \(status)"
    }
    var targetRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).isEmpty }
    /// 菜单栏图标只在目标应用开着时出现
    func syncIcon() {
        let v = targetRunning || show != nil
        guard let si = statusItem, si.isVisible != v else { return }
        log("菜单栏图标 → \(v ? "显示" : "隐藏")")
        // macOS 在图标隐藏时会把记住的位置删掉，再显示就被排到最左边（刘海后面）。
        // 所以隐藏前先把位置抄一份，显示前再写回去。
        let d = UserDefaults.standard
        if !v, let pos = d.object(forKey: Self.posKey) { d.set(pos, forKey: Self.savedPosKey) }
        if v { d.set(d.object(forKey: Self.savedPosKey) ?? Self.defaultPos, forKey: Self.posKey) }
        si.isVisible = v
        if v { logIconFrame() }
    }
    static let posKey = "NSStatusItem Preferred Position main"
    static let savedPosKey = "iconPosition"   // 我们自己存的副本，系统不会删
    static let defaultPos = 262   // 比 Claude 版（230）往左错开一格，两个都装时不抢位置
    let previewOnly = CommandLine.arguments.contains("--preview")
    let loopOnlyPreview = CommandLine.arguments.contains("--loop-only")

    var introURL: URL { Bundle.main.url(forResource: "intro", withExtension: "mp4")! }
    var loopURL: URL { Bundle.main.url(forResource: "loop", withExtension: "mp4")! }

    func applicationDidFinishLaunching(_ n: Notification) {
        if let i = CommandLine.arguments.firstIndex(of: "--render-subtitle"), i + 3 < CommandLine.arguments.count {
            // 测试用：离屏把字幕画到一张背景图上（不需要亮屏）：--render-subtitle 背景.png 输出.png 第几句
            let args = CommandLine.arguments
            let bg = NSImage(contentsOfFile: args[i + 1])!
            let size = NSSize(width: 1512, height: 876)
            let root = NSView(frame: NSRect(origin: .zero, size: size))
            let iv = NSImageView(frame: root.bounds); iv.image = bg; iv.imageScaling = .scaleAxesIndependently
            root.addSubview(iv)
            let sv = SubtitleView(frame: root.bounds); sv.widthRatio = config.subtitleWidthRatio; root.addSubview(sv)
            sv.setText(config.subtitles[Int(args[i + 3])! - 1].text); sv.label.alphaValue = 1
            root.layoutSubtreeIfNeeded()
            let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
            root.cacheDisplay(in: root.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 2]))
            exit(0)
        }
        if previewOnly || loopOnlyPreview || CommandLine.arguments.contains("--wait-cache") {
            log(loopOnlyPreview ? "预览模式（只循环背景）" : "预览模式")
            guard startOnCurrentWindow(withIntro: !loopOnlyPreview, exitWhenDone: true) else {
                log("没找到正在运行的 ChatGPT 窗口"); exit(1)
            }
            observeOpacitySchedule()
            return
        }
        // 只留一个常驻：用文件锁判断，抢不到锁说明已经有一个在跑，通知它弹设置窗口后退出（避免菜单栏出现两个图标）
        try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
        let lockFD = open(Config.dir.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o644)
        if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            log("已经有一个在运行，通知它弹出设置窗口后退出")
            DistributedNotificationCenter.default().postNotificationName(showSettingsNote, object: nil, userInfo: nil, deliverImmediately: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
            return
        }
        DistributedNotificationCenter.default().addObserver(forName: showSettingsNote, object: nil, queue: .main) { [weak self] _ in
            self?.openSettings()
        }
        setupMenu()
        if config.usesResponseOpacity {
            log(AXIsProcessTrusted() ? "对话输出检测：辅助功能已授权" : "对话输出检测：等待辅助功能授权")
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(targetActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        observeOpacitySchedule()
        syncIcon()
        log("常驻启动，开屏=\(config.playIntro) 循环背景=\(config.loopBackground)")
        if config.loopBackground,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first {
            startWhenWindowAppears(for: running, withIntro: false)
        }
        if CommandLine.arguments.contains("--settings") { openSettings() }
        if CommandLine.arguments.contains("--show-menu") {   // 测试/截图用：自动弹出菜单
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.statusItem.button?.performClick(nil) }
        }
    }

    private func observeOpacitySchedule() {
        let selector = #selector(clockDidChange(_:))
        NotificationCenter.default.addObserver(self, selector: selector, name: .NSSystemClockDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: selector, name: .NSSystemTimeZoneDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: selector, name: NSWorkspace.didWakeNotification, object: nil)
        refreshOpacitySchedule()
    }

    @objc private func clockDidChange(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in self?.refreshOpacitySchedule() }
    }

    private func refreshOpacitySchedule() {
        opacityTimer?.invalidate()
        opacityTimer = nil
        let now = Date()
        if let override = config.manualOpacityOverride, !override.isActive(at: now, calendar: .autoupdatingCurrent) {
            config.manualOpacityOverride = nil
            config.save()
            show?.apply(config)
        }
        if statusItem != nil { refreshMenu() }
        guard config.usesNightOpacity && !config.usesResponseOpacity else { return }
        show?.updateBackgroundOpacity(at: now)
        log("定时背景不透明度 \(Int(config.backgroundOpacity(at: now) * 100))%")
        guard let next = BackgroundOpacitySchedule.nextChange(after: now, periods: config.opacityPeriods) else { return }
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            self?.refreshOpacitySchedule()
        }
        opacityTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func setupMenu() {
        // 带刘海的 MacBook 上，新图标默认会被排到刘海后面看不见。
        // 第一次启动时把它的位置固定到电池图标左边（数值 = 离屏幕右边的距离）；以后按住 ⌘ 拖动会自己记住新位置。
        let d = UserDefaults.standard
        if CommandLine.arguments.contains("--reset-icon") { d.removeObject(forKey: Self.savedPosKey) }
        if d.object(forKey: Self.savedPosKey) == nil { d.set(d.object(forKey: Self.posKey) ?? Self.defaultPos, forKey: Self.savedPosKey) }
        d.set(d.object(forKey: Self.savedPosKey)!, forKey: Self.posKey)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "main"
        statusItem.behavior = []   // 不允许被拖出菜单栏删掉
        statusItem.isVisible = targetRunning
        statusItem.button?.image = NSImage(systemSymbolName: "moon.stars", accessibilityDescription: "GPT 开机动画")   // 不用 ✨，和 Claude 版区分开
        let m = NSMenu(); m.delegate = self
        m.autoenablesItems = false   // 「暂停」在没开背景时要变灰，由 refreshMenu 自己定

        let h1 = NSMenuItem(title: "打开 ChatGPT 时", action: nil, keyEquivalent: ""); h1.isEnabled = false
        m.addItem(h1)
        introItem = item("播放开屏动画", #selector(toggleIntro), m)
        loopItem = item("保留循环背景", #selector(toggleLoop), m)
        m.addItem(.separator())

        nightOpacityItem = item(BackgroundOpacitySchedule.title, #selector(toggleNightOpacity), m)
        item("编辑时段…", #selector(editOpacityPeriods), m)
        responseOpacityItem = item("按当前对话输出调整", #selector(toggleResponseOpacity), m)
        detectionStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        detectionStatusItem.isEnabled = false
        m.addItem(detectionStatusItem)
        outputPermissionItem = item("打开辅助功能设置…", #selector(requestOutputPermission), m)
        responseAnimationItem = item("输出时在背景播放一次开场片段", #selector(toggleResponseAnimation), m)
        opacityRows = OpacityRows(app: self)
        opacityRowItems = opacityRows.all.map { addView($0, m) }
        introVolRow = SliderRow(title: "开屏音量", value: config.introVolume, max: 1)
        introVolRow.onChange = { [weak self] v in self?.update { $0.introVolume = v } }
        addView(introVolRow, m)
        m.addItem(.separator())

        let h2 = NSMenuItem(title: "现在，在 ChatGPT 窗口上", action: nil, keyEquivalent: ""); h2.isEnabled = false
        m.addItem(h2)
        item("播放一次开屏动画", #selector(previewIntro), m)
        previewResponseItem = item("预览输出背景动画", #selector(previewResponseBackground), m)
        loopNowItem = item("开启循环背景", #selector(toggleLoopNow), m)
        pauseItem = item("暂停循环背景", #selector(togglePause), m)
        m.addItem(.separator())
        item("设置窗口…", #selector(openSettings), m)
        item("打开设置文件…", #selector(openConfig), m)
        item("卸载 GPT 开机动画…", #selector(uninstall), m)
        m.addItem(.separator())
        let quit = item("退出 GPT 开机动画", #selector(quitApp), m)
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = .command
        statusItem.menu = m
        refreshMenu()
        logIconFrame()
    }
    func logIconFrame() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let si = self?.statusItem, si.isVisible else { return }
            let w = si.button?.window
            log("菜单栏图标诊断：isVisible=\(si.isVisible) 窗口=\(w.map { "\($0.frame)" } ?? "无") 可见=\(w?.occlusionState.contains(.visible) ?? false) 屏幕=\(w?.screen?.localizedName ?? "无")")
        }
    }

    @discardableResult
    func item(_ title: String, _ sel: Selector, _ m: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; m.addItem(i); return i
    }
    @discardableResult
    func addView(_ v: NSView, _ m: NSMenu) -> NSMenuItem { let i = NSMenuItem(); i.view = v; m.addItem(i); return i }

    private func reloadConfig() {
        let previous = config
        config = Config.load()
        applyConfig(previous: previous)
    }

    func menuWillOpen(_ menu: NSMenu) { reloadConfig() }

    func refreshMenu() {
        settings?.refresh()
        introItem.state = config.playIntro ? .on : .off
        loopItem.state = config.loopBackground ? .on : .off
        nightOpacityItem.state = !config.usesResponseOpacity && config.usesNightOpacity ? .on : .off
        responseOpacityItem.state = config.usesResponseOpacity ? .on : .off
        responseAnimationItem.state = config.playsResponseAnimation ? .on : .off
        responseAnimationItem.isEnabled = config.usesResponseOpacity
        previewResponseItem.isEnabled = show?.canPreviewResponse == true
        detectionStatusItem.title = detectionStatusTitle
        detectionStatusItem.isHidden = !config.usesResponseOpacity
        outputPermissionItem.isHidden = !config.usesResponseOpacity || AXIsProcessTrusted()
        // 正在放（开屏或循环背景）就显示「关掉…」，没在放就显示「开启循环背景」
        let s = show.flatMap { $0.phase == .intro || $0.phase == .revealed ? $0 : nil }
        loopNowItem.title = s == nil ? "开启循环背景" : (s!.phase == .intro ? "关掉开屏动画" : "关掉循环背景")
        pauseItem.title = s?.paused == true ? "继续播放循环背景" : "暂停循环背景"
        pauseItem.isEnabled = s?.phase == .revealed
        for (row, item) in zip(opacityRows.all, opacityRowItems) {
            item.isHidden = row === opacityRows.manual ? config.usesResponseOpacity : !config.usesResponseOpacity
        }
        opacityRows.refresh(config, active: s?.usesOutputLevel == true)
        introVolRow.slider.doubleValue = config.introVolume; introVolRow.refreshLabel()
    }

    func update(_ change: (inout Config) -> Void) {
        let previous = config
        change(&config)
        applyConfig(previous: previous, persist: true)
    }

    private func applyConfig(previous: Config, persist: Bool = false) {
        let scheduleChanged = config.opacityPeriods != previous.opacityPeriods || config.usesNightOpacity != previous.usesNightOpacity
        let discardOverride = scheduleChanged && config.manualOpacityOverride != nil
        if discardOverride { config.manualOpacityOverride = nil }
        show?.apply(config)
        if persist || discardOverride { config.save() }
        if scheduleChanged || config.usesResponseOpacity != previous.usesResponseOpacity { refreshOpacitySchedule() }
        else if statusItem != nil { refreshMenu() }
    }

    func setManualOpacity(_ value: Double) {
        update { $0.setManualOpacity(value) }
    }

    @objc func editOpacityPeriods() {
        if periodEditor?.window?.isVisible != true {
            reloadConfig()
            periodEditor = OpacityScheduleEditor(periods: config.opacityPeriods) { [weak self] periods in
                self?.update {
                    $0.opacityPeriods = periods
                    $0.manualOpacityOverride = nil
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        periodEditor?.showWindow(nil)
        periodEditor?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func toggleIntro() { update { $0.playIntro.toggle() }; log("开屏动画 → \(config.playIntro)") }
    @objc func toggleLoop() { update { $0.loopBackground.toggle() }; log("循环背景 → \(config.loopBackground)") }
    @objc func toggleNightOpacity() {
        update {
            if $0.usesResponseOpacity {
                $0.usesResponseOpacity = false
                $0.usesNightOpacity = true
            } else {
                $0.usesNightOpacity.toggle()
            }
        }
    }
    @objc func toggleResponseOpacity() {
        update { $0.usesResponseOpacity.toggle() }
        if config.usesResponseOpacity && !AXIsProcessTrusted() { requestOutputPermission() }
    }
    @objc func toggleResponseAnimation() {
        update { $0.playsResponseAnimation.toggle() }
        if config.playsResponseAnimation && config.usesResponseOpacity && !AXIsProcessTrusted() { requestOutputPermission() }
    }
    @objc func requestOutputPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options),
           let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(pane)
        }
        refreshMenu()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        if statusItem != nil { refreshMenu() }
    }
    @objc func previewIntro() { show?.teardown(); _ = startOnCurrentWindow(withIntro: true, exitWhenDone: false) }
    @objc func previewResponseBackground() { show?.playResponseAnimation(automatic: false) }
    @objc func previewLoop() { show?.teardown(); _ = startOnCurrentWindow(withIntro: false, exitWhenDone: false) }
    @objc func stopShow() {
        deferredBackgroundPID = nil
        waiting?.invalidate(); waiting = nil
        show?.finish(fast: true)
    }
    @objc func toggleLoopNow() {
        if let s = show, s.phase == .intro || s.phase == .revealed { s.finish(fast: true) } else { previewLoop() }
    }
    @objc func togglePause() { guard let s = show else { return }; s.setPaused(!s.paused) }
    @objc func openConfig() { NSWorkspace.shared.open(Config.file) }
    @objc func quitApp() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        waiting?.invalidate()
        opacityTimer?.invalidate()
        show?.teardown()
        log("已正常退出")
    }

    /// 彻底卸载：删登录项、小程序、设置、日志，然后退出。ChatGPT.app 从来没被改过，不用还原。
    @objc func uninstall() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "卸载 GPT 开机动画？"
        a.informativeText = "会删除这个小程序、开机自启、设置和日志。ChatGPT 本身没有被改过，卸载后就是原装的样子。"
        a.addButton(withTitle: "卸载"); a.addButton(withTitle: "取消")
        a.buttons[0].hasDestructiveAction = true
        guard a.runModal() == .alertFirstButtonReturn else { return }
        show?.teardown()
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        let label = "io.github.celestewynne0506-pixel.gpt-boot-animation"
        try? fm.removeItem(at: home.appendingPathComponent("Library/LaunchAgents/\(label).plist"))
        try? fm.removeItem(at: Config.dir)
        try? fm.removeItem(at: logURL)
        try? fm.removeItem(at: home.appendingPathComponent("Library/Preferences/\(label).plist"))
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" { try? fm.removeItem(at: bundle) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())/\(label)"]
        try? p.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
    }
    @objc func openSettings() {
        reloadConfig()
        if settings == nil { settings = SettingsWindow(app: self) }
        settings!.refresh()
        settings!.window?.center()
        NSApp.activate(ignoringOtherApps: true)
        settings!.showWindow(nil)
        settings!.window?.makeKeyAndOrderFront(nil)
    }
    /// 已经在后台运行时再次打开 App（启动台 / 聚焦搜索 / 双击）→ 弹出设置窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings(); return false
    }

    @discardableResult
    func startOnCurrentWindow(withIntro: Bool, exitWhenDone: Bool) -> Bool {
        guard show == nil,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first,
              let t = findTargetWindow(pid: app.processIdentifier, preferFrontWindow: config.usesResponseOpacity) else { return false }
        start(pid: app.processIdentifier, target: t, withIntro: withIntro, exitWhenDone: exitWhenDone)
        return true
    }

    @objc func appLaunched(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == targetBundleID else { return }
        syncIcon()
        reloadConfig()
        log("检测到 ChatGPT 启动 pid=\(app.processIdentifier)，开屏=\(config.playIntro) 循环背景=\(config.loopBackground)")
        guard config.playIntro || config.loopBackground else { return }
        show?.teardown()
        startWhenWindowAppears(for: app, withIntro: config.playIntro)
    }

    private func startWhenWindowAppears(for app: NSRunningApplication, withIntro: Bool) {
        // 等主窗口出现，最多 30 秒
        let pid = app.processIdentifier, deadline = Date().addingTimeInterval(30)
        deferredBackgroundPID = nil
        waiting?.invalidate()
        waiting = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if let t = findTargetWindow(pid: pid, preferFrontWindow: self.config.usesResponseOpacity) {
                timer.invalidate()
                self.waiting = nil
                self.start(pid: pid, target: t, withIntro: withIntro, exitWhenDone: false)
            } else if Date() > deadline || app.isTerminated {
                timer.invalidate()
                self.waiting = nil
                if self.config.loopBackground && !app.isTerminated {
                    self.deferredBackgroundPID = pid
                    log("窗口尚未显示，等待下次激活 Codex 再开启常驻背景")
                }
            }
        }
    }

    @objc private func targetActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier == deferredBackgroundPID, config.loopBackground, show == nil else { return }
        startWhenWindowAppears(for: app, withIntro: false)
    }

    @objc func appTerminated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == targetBundleID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.targetRunning else { return }
            self.waiting?.invalidate()
            self.waiting = nil
            self.deferredBackgroundPID = nil
            self.show?.teardown()
            self.syncIcon()
        }
    }

    func start(pid: pid_t, target: TargetWindow, withIntro: Bool, exitWhenDone: Bool) {
        deferredBackgroundPID = nil
        waiting?.invalidate(); waiting = nil
        let t0 = Date()
        let args = CommandLine.arguments
        let testRepeats = args.firstIndex(of: "--repeats").flatMap { i in i + 1 < args.count ? Int(args[i + 1]) : nil }
        let repeats = min(1000, max(1, testRepeats ?? 1000))
        let timeline = buildTimeline(intro: introURL, loop: loopURL, repeats: repeats)
        let s = Show(pid: pid, target: target, config: config, withIntro: withIntro, timeline: timeline) { [weak self] finished in
            if self?.show === finished { self?.show = nil }
            if self?.statusItem != nil { self?.refreshMenu(); self?.syncIcon() }
            if exitWhenDone { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) } }
        }
        show = s
        s.startTrackingWindow()
        s.onResponseStateChange = { [weak self] in
            guard let self, self.statusItem != nil else { return }
            self.refreshMenu()
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-skip"), i + 1 < CommandLine.arguments.count,
           let sec = Double(CommandLine.arguments[i + 1]) {   // 测试用：N 秒后模拟点「跳过」
            DispatchQueue.main.asyncAfter(deadline: .now() + sec) { [weak s] in s?.skipIntro() }
        }
        log("从点击到浮层出现 \(Int(Date().timeIntervalSince(t0) * 1000))ms")
    }
}

#if BACKGROUND_FADE_TESTS
BackgroundFadeTests.run()
#else
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
