#if os(iOS)
import CoreImage
import CoreText
import UIKit

// MARK: - Public model

public struct AMLyricsWord: Equatable {
    public var text: String
    public var start: TimeInterval
    public var duration: TimeInterval

    public init(text: String, start: TimeInterval, duration: TimeInterval) {
        self.text = text
        self.start = start
        self.duration = duration
    }
}

public struct AMLyricsRuby: Equatable {
    public var text: String
    public var reading: String

    public init(text: String, reading: String) {
        self.text = text
        self.reading = reading
    }
}

public struct AMLyricsLine: Equatable {
    public var text: String
    public var start: TimeInterval
    public var end: TimeInterval
    public var words: [AMLyricsWord]
    public var translation: String?
    public var romaji: String?
    public var ruby: [AMLyricsRuby]?

    public init(text: String, start: TimeInterval, end: TimeInterval,
                words: [AMLyricsWord] = [], translation: String? = nil,
                romaji: String? = nil, ruby: [AMLyricsRuby]? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.words = words
        self.translation = translation
        self.romaji = romaji
        self.ruby = ruby
    }
}

public struct AMLyricsStyle {
    public var fontSize: CGFloat = 30
    public var horizontalPadding: CGFloat = 24
    public var focusAnchor: CGFloat = 0.35
    public var rowSpacing: CGFloat = 0
    public var interludeThreshold: TimeInterval = 4
    public var springDuration: TimeInterval = 0.62
    public var springDamping: CGFloat = 0.79
    public var unsungOpacity: CGFloat = 0.28
    public var inactiveOpacity: CGFloat = 0.36
    public var inactiveScale: CGFloat = 0.98
    public var blurStep: CGFloat = 1.25
    public var maxBlur: CGFloat = 4.5

    public init() {}
}

// MARK: - Spring

private struct AMSpring {
    var value: Double = 0
    var velocity: Double = 0
    var target: Double = 0

    mutating func snap(_ v: Double) {
        value = v
        velocity = 0
        target = v
    }

    mutating func step(dt: Double, response: Double, damping: Double) {
        let omega = 2 * Double.pi / max(response, 0.05)
        let stiffness = omega * omega
        let drag = 2 * damping * omega
        let accel = -stiffness * (value - target) - drag * velocity
        velocity += accel * dt
        value += velocity * dt
    }
}

// MARK: - Timing curves

private enum AMCurve {
    static func bezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, at t: Double) -> Double {
        let p = min(max(t, 0), 1)
        var lo = 0.0, hi = 1.0
        func bx(_ u: Double) -> Double {
            3 * (1 - u) * (1 - u) * u * x1 + 3 * (1 - u) * u * u * x2 + u * u * u
        }
        var mid = 0.0
        for _ in 0..<14 {
            mid = (lo + hi) / 2
            if bx(mid) < p { lo = mid } else { hi = mid }
        }
        let u = mid
        return 3 * (1 - u) * (1 - u) * u * y1 + 3 * (1 - u) * u * u * y2 + u * u * u
    }

    static func ease(_ t: Double) -> Double { bezier(0.25, 0.1, 0.25, 1, at: t) }
    static func emphasisIn(_ t: Double) -> Double { bezier(0.2, 0.4, 0.58, 1, at: t) }
    static func emphasisOut(_ t: Double) -> Double { bezier(0.3, 0, 0.58, 1, at: t) }
    static func emphasis(_ t: Double) -> Double {
        let p = min(max(t, 0), 1)
        return p < 0.5 ? emphasisIn(p * 2) : 1 - emphasisOut((p - 0.5) * 2)
    }
}

// MARK: - Internal layout model

private struct AMCharBox {
    var x: CGFloat
    var baseline: CGFloat
    var width: CGFloat
    var line: Int
}

private struct AMVisualLine {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
}

private struct AMLineLayout {
    var attr: NSAttributedString
    var textWidth: CGFloat
    var mainHeight: CGFloat
    var mainTop: CGFloat
    var aboveHeight: CGFloat
    var belowHeight: CGFloat
    var translationTop: CGFloat
    var height: CGFloat
    var boxes: [AMCharBox?]
    var utf16: [Int]
    var visuals: [AMVisualLine]
}

private struct AMCharTiming {
    var start: TimeInterval = 0
    var duration: TimeInterval = 0
    var wordStart: TimeInterval = 0
    var wordDuration: TimeInterval = 0
    var slot: Int = 0
    var slots: Int = 0
}

private struct AMRowSpec {
    var lineIndex: Int?
    var gap: (start: TimeInterval, end: TimeInterval)?
    var height: CGFloat
    var layout: AMLineLayout?
}

// MARK: - View

public final class AMLyricsView: UIView {
    public var style: AMLyricsStyle { didSet { rebuild() } }
    public var lines: [AMLyricsLine] = [] { didSet { rebuild() } }
    public var timeProvider: (() -> TimeInterval)?
    public var onSeek: ((TimeInterval) -> Void)?

    private let content = UIView()
    private let edgeFade = CAGradientLayer()
    private var rows: [AMRowView] = []
    private var specs: [AMRowSpec] = []
    private var layoutYs: [CGFloat] = []
    private var rowHeights: [CGFloat] = []
    private var contentHeight: CGFloat = 0
    private var builtWidth: CGFloat = 0
    private var focusRow: Int?
    private var currentTime: TimeInterval = 0
    private var link: CADisplayLink?
    private var drag = AMSpring()
    private var interacting = false
    private var needsFocusRestore = false

    public init(style: AMLyricsStyle = AMLyricsStyle()) {
        self.style = style
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = true
        addSubview(content)
        edgeFade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor,
                           UIColor.black.cgColor, UIColor.clear.cgColor]
        edgeFade.locations = [0, 0.08, 0.86, 1]
        layer.mask = edgeFade
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        addGestureRecognizer(pan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { link?.invalidate() }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        } else if window == nil {
            link?.invalidate()
            link = nil
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeFade.frame = bounds
        content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentHeight)
        CATransaction.commit()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if abs(builtWidth - bounds.width) > 0.5 { rebuild() }
    }

    private var renderScale: CGFloat { max(window?.screen.scale ?? traitCollection.displayScale, 1) }

    private func rebuild() {
        guard bounds.width > 20, bounds.height > 20 else { return }
        builtWidth = bounds.width
        for row in rows { row.removeFromSuperview() }
        rows.removeAll(); specs.removeAll(); layoutYs.removeAll(); rowHeights.removeAll()
        focusRow = nil

        let width = bounds.width
        let pad = style.horizontalPadding
        let textWidth = max(width - pad * 2, 10)
        var layoutY = bounds.height * style.focusAnchor
        var runningEnd: TimeInterval = 0

        for (index, line) in lines.enumerated() {
            let layout = makeLayout(line, width: textWidth)
            specs.append(AMRowSpec(lineIndex: index, gap: nil, height: layout.height, layout: layout))
            layoutYs.append(layoutY)
            rowHeights.append(layout.height)
            layoutY += layout.height

            let lineEnd = max(line.end, line.words.last.map { $0.start + $0.duration } ?? 0)
            runningEnd = max(runningEnd, lineEnd)
            if index + 1 < lines.count {
                // Same rule as the reference timeline: a gap shorter than
                // 0.25 s before the next cue does not count, and only a gap
                // of at least 4 s earns the three-dot slot.
                let gapEnd = max(runningEnd, lines[index + 1].start - 0.25)
                if gapEnd - runningEnd >= style.interludeThreshold {
                    let slot = max(10, style.fontSize) * 1.8
                    specs.append(AMRowSpec(lineIndex: nil, gap: (runningEnd, gapEnd),
                                           height: slot, layout: nil))
                    layoutYs.append(layoutY)
                    rowHeights.append(slot)
                    layoutY += slot
                }
            }
            layoutY += style.rowSpacing
        }
        layoutY += max(bounds.height * (1 - style.focusAnchor) - style.rowSpacing, 0)
        contentHeight = layoutY
        content.frame = CGRect(x: 0, y: 0, width: width, height: contentHeight)

        for (i, spec) in specs.enumerated() {
            let h = rowHeights[i]
            let row = AMRowView(spec: spec, index: i, style: style, scale: renderScale, lines: lines)
            row.bounds = CGRect(x: 0, y: 0, width: width, height: h)
            row.center = CGPoint(x: width / 2, y: layoutYs[i] + h / 2)
            content.addSubview(row)
            row.prepare()
            rows.append(row)
        }
        let t = timeProvider?() ?? currentTime
        let next = focusIndex(at: t)
        beginEntry(focus: next)
        applyFocus(next, animated: false)
        tick()
    }

    // MARK: Layout

    private func makeLayout(_ line: AMLyricsLine, width: CGFloat) -> AMLineLayout {
        let size = style.fontSize
        let latin = UIFont.systemFont(ofSize: size, weight: .heavy)   // 800
        let cjk = UIFont.systemFont(ofSize: size, weight: .semibold)  // 600
        let attr = NSMutableAttributedString()
        for ch in line.text {
            let isLatin = ch.unicodeScalars.allSatisfy { $0.value < 0x0250 }
            attr.append(NSAttributedString(string: String(ch), attributes: [
                .font: isLatin ? latin : cjk,
                .foregroundColor: UIColor.white,
            ]))
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        var fit = CFRange()
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil,
            CGSize(width: width, height: 10000), &fit)
        let mainHeight = max(ceil(suggested.height), size)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: mainHeight + 4), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let ctLines = CTFrameGetLines(frame) as? [CTLine] ?? []
        var origins = [CGPoint](repeating: .zero, count: ctLines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)

        var utf16: [Int] = []
        var cursor = 0
        for ch in line.text { utf16.append(cursor); cursor += ch.utf16.count }
        utf16.append(cursor)

        var boxes = [AMCharBox?](repeating: nil, count: line.text.count)
        var visuals: [AMVisualLine] = []
        for (li, ctLine) in ctLines.enumerated() {
            let range = CTLineGetStringRange(ctLine)
            let end = range.location + range.length
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, nil))
            visuals.append(AMVisualLine(x: origins[li].x,
                                        y: mainHeight - origins[li].y - ascent,
                                        width: lineWidth, height: ascent + descent))
            for i in 0..<line.text.count {
                let loc = utf16[i]
                guard loc >= range.location, loc < end else { continue }
                let x0 = CTLineGetOffsetForStringIndex(ctLine, loc, nil)
                let x1: CGFloat = (i + 1 < line.text.count && utf16[i + 1] < end)
                    ? CTLineGetOffsetForStringIndex(ctLine, utf16[i + 1], nil) : lineWidth
                let x = origins[li].x + min(x0, x1)
                boxes[i] = AMCharBox(x: x, baseline: mainHeight - origins[li].y,
                                     width: max(max(x0, x1) - min(x0, x1), 1), line: li)
            }
        }

        var above: CGFloat = 0
        var below: CGFloat = 0
        if let romaji = line.romaji, !romaji.isEmpty {
            above = ceil(textSize(romaji, font: secondaryFont(), width: width).height)
        }
        if let translation = line.translation, !translation.isEmpty {
            below = ceil(textSize(translation, font: secondaryFont(), width: width).height)
        }
        let hasRuby = line.ruby?.contains { !$0.reading.isEmpty } ?? false
        let rubyRoom: CGFloat = hasRuby ? size * 0.5 : 0
        // Same rhythm as the reference: 0.4em padding above and below each
        // group, 0.3em between the main line and its translation.
        let pad = size * 0.4
        let gap = size * 0.3
        let aboveGap: CGFloat = above > 0 ? 6 : 0
        let mainTop = pad + (above > 0 ? above + aboveGap : 0) + rubyRoom
        let translationTop = mainTop + mainHeight + gap
        let height = mainTop + mainHeight + (below > 0 ? gap + below : 0) + pad
        return AMLineLayout(attr: attr, textWidth: width, mainHeight: mainHeight,
                            mainTop: mainTop, aboveHeight: above, belowHeight: below,
                            translationTop: translationTop,
                            height: height, boxes: boxes, utf16: utf16, visuals: visuals)
    }

    private func secondaryFont() -> UIFont { .systemFont(ofSize: style.fontSize * 0.55, weight: .regular) }

    private func textSize(_ text: String, font: UIFont, width: CGFloat) -> CGSize {
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let rect = attr.boundingRect(with: CGSize(width: max(width, 10), height: 400),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }

    // MARK: Focus, entry and per-frame updates

    private func focusIndex(at time: TimeInterval) -> Int? {
        var lineRow: Int?
        for (i, spec) in specs.enumerated() {
            if let gap = spec.gap, time >= gap.start, time < gap.end { return i }
            if let li = spec.lineIndex, lines[li].start <= time { lineRow = i }
        }
        if let lineRow { return lineRow }
        return specs.firstIndex { $0.lineIndex != nil }
    }

    private func beginEntry(focus: Int?) {
        let f = focus ?? 0
        for (i, row) in rows.enumerated() {
            row.beginEntry(offset: bounds.height * 2,
                           delay: min(0.28, Double(max(0, i - f)) * 0.04),
                           focused: i == f)
        }
    }

    private func applyFocus(_ next: Int?, animated: Bool) {
        focusRow = next
        guard let focus = next, focus < rows.count else {
            for row in rows { row.setActive(false) }
            return
        }
        let focusMid = layoutYs[focus] + rowHeights[focus] / 2
        let maxScroll = max(contentHeight - bounds.height, 0)
        let scroll = max(0, min(focusMid - bounds.height * style.focusAnchor, maxScroll))
        let interval = min(0.05, 0.6 * style.springDuration)
        var stagger = 0.0
        var baseDelay = interval
        for (i, row) in rows.enumerated() {
            let dist = abs(i - focus)
            let active = i == focus && specs[i].lineIndex != nil
            row.setActive(active)
            row.posTarget = -scroll
            row.scaleTarget = i == focus ? 1.0 : Double(style.inactiveScale)
            row.blurTarget = blurTarget(for: i, focus: focus, dist: dist)
            row.alphaTarget = i == focus ? 1.0 : Double(style.inactiveOpacity)
            let delay = min(0.4, stagger)
            row.delay = animated ? delay : 0
            if !animated { row.engageNow() }
            if i < focus - 1 {
                stagger = min(stagger + interval * 0.2, interval * 0.4)
            } else {
                stagger += baseDelay
                baseDelay /= 1.05
            }
        }
    }

    @objc private func tick() {
        let t = timeProvider?() ?? currentTime
        let dt = min(max(Double(link?.duration ?? 1.0 / 60.0), 1.0 / 240.0), 1.0 / 20.0)
        currentTime = t
        if !interacting {
            if needsFocusRestore, abs(drag.value) < 2 {
                needsFocusRestore = false
                let next = focusIndex(at: t)
                if !rows.isEmpty { applyFocus(next, animated: true) }
            } else {
                let next = focusIndex(at: t)
                if next != focusRow {
                    if rows.isEmpty { return }
                    applyFocus(next, animated: true)
                }
            }
        } else {
            browseFocus()
        }
        stepFrame(dt: dt, t: t)
    }

    private func stepFrame(dt: Double, t: TimeInterval) {
        guard !rows.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let response = style.springDuration
        let damping = Double(style.springDamping)
        if !interacting {
            drag.step(dt: dt, response: 0.9, damping: 0.9)
            let limit = max(bounds.height * 0.9, 200)
            if drag.value > Double(limit) { drag.snap(Double(limit)) }
            if drag.value < -Double(limit) { drag.snap(-Double(limit)) }
        }
        let dragY = CGFloat(drag.value)
        for (i, row) in rows.enumerated() {
            row.step(dt: dt, response: response, damping: damping)
            let h = rowHeights[i]
            let dy: CGFloat = (interacting || abs(drag.value) > 0.05) ? dragY : 0
            row.center = CGPoint(x: bounds.width / 2,
                                 y: layoutYs[i] + h / 2 + CGFloat(row.offsetY) + dy)
            let s = CGFloat(row.scaleV)
            row.transform = CGAffineTransform(scaleX: s, y: s)
            row.alpha = CGFloat(row.alphaV)
            row.applyBlur(CGFloat(row.blurV))
            if specs[i].gap != nil {
                row.updateDots(time: t)
            } else if i == focusRow {
                row.updateChars(time: t)
            }
        }
        let lastEnd = lines.last?.end ?? 0
        let start = lastEnd + 2.5
        if t > start {
            let p = min(max((t - start) / 1.2, 0), 1)
            content.alpha = CGFloat(1 - p)
            content.transform = CGAffineTransform(translationX: 0, y: CGFloat(-30 * p))
        } else {
            content.alpha = 1
            content.transform = .identity
        }
        CATransaction.commit()
    }

    /// Rows above the focus sit at the maximum blur; rows below grow from
    /// base + distance * step up to the cap (same schedule as the reference).
    private func blurTarget(for index: Int, focus: Int, dist: Int) -> Double {
        if index == focus { return 0 }
        if index < focus { return Double(style.maxBlur) }
        return Double(min(style.maxBlur, style.blurStep * CGFloat(1 + dist)))
    }

    /// While the finger holds the list, the row nearest the anchor becomes the
    /// browsed focus: it sharpens and activates, and rows around it blur by
    /// distance.
    private func browseFocus() {
        guard !rows.isEmpty, let li = focusRow, li < rows.count else { return }
        let anchor = bounds.height * style.focusAnchor
        let dy = CGFloat(drag.value)
        var best = focusRow ?? 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (i, row) in rows.enumerated() {
            let y = layoutYs[i] + rowHeights[i] / 2 + CGFloat(row.offsetY) + dy
            let d = abs(y - anchor)
            if d < bestDist { bestDist = d; best = i }
        }
        guard best != focusRow, best < rows.count else { return }
        focusRow = best
        for (i, row) in rows.enumerated() {
            let dist = abs(i - best)
            let active = i == best && specs[i].lineIndex != nil
            row.setActive(active)
            row.scaleTarget = i == best ? 1.0 : Double(style.inactiveScale)
            row.blurTarget = blurTarget(for: i, focus: best, dist: dist)
            row.alphaTarget = i == best ? 1.0 : Double(style.inactiveOpacity)
            row.delay = 0
            if i == best { row.snapBlur() }
            row.engageNow()
        }
    }

    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: self)
            return abs(v.y) > abs(v.x)
        }
        return true
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            interacting = true
            drag.velocity = 0
            drag.value = Double(dragOffsetValue())
        case .changed:
            let dy = gesture.translation(in: self).y
            gesture.setTranslation(.zero, in: self)
            var v = drag.value + Double(dy)
            let limit = Double(max(bounds.height * 0.9, 200))
            if v > limit { v = limit + (v - limit) * 0.2 }
            if v < -limit { v = -limit + (v + limit) * 0.2 }
            drag.snap(v)
        case .ended, .cancelled, .failed:
            interacting = false
            needsFocusRestore = true
            drag.velocity = Double(gesture.velocity(in: self).y)
            drag.target = 0
        default:
            break
        }
    }

    private func dragOffsetValue() -> CGFloat { CGFloat(drag.value) }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        for (i, row) in rows.enumerated() {
            let center = row.center
            let half = CGSize(width: row.bounds.width / 2 * CGFloat(row.scaleV),
                              height: row.bounds.height / 2 * CGFloat(row.scaleV))
            let rect = CGRect(x: center.x - half.width, y: center.y - half.height,
                              width: half.width * 2, height: half.height * 2)
            if rect.contains(point), let li = specs[i].lineIndex, li < lines.count {
                onSeek?(lines[li].start)
                return
            }
        }
    }
}

// MARK: - Row

private final class AMRowView: UIView {
    let spec: AMRowSpec
    let index: Int
    let style: AMLyricsStyle
    let scale: CGFloat
    let allLines: [AMLyricsLine]

    private var springPos = AMSpring()
    private var springScale = AMSpring()
    private var springEntryY = AMSpring()
    private var springEntryS = AMSpring()
    var delay: Double = 0
    private var entryDelay: Double = 0
    private var pending = false

    var posTarget: Double = 0 { didSet { pending = true } }
    var scaleTarget: Double = 1 { didSet { pending = true } }
    var blurTarget: Double = 0 { didSet { pending = true } }
    var alphaTarget: Double = 1 { didSet { pending = true } }

    var offsetY: Double { springPos.value + springEntryY.value }
    var scaleV: Double { springScale.value * springEntryS.value }
    var blurV: Double { blurValue }
    var alphaV: Double { alphaValue }

    private var blurValue: Double = 0
    private var blurFrom: Double = 0
    private var blurElapsed: Double = 1
    private var blurCurrent: Double = 0
    private var alphaValue: Double = 0

    private let bitmapLayer = CALayer()
    private var bitmap: CGImage?
    private var blurCache: [Int: CGImage] = [:]
    private var blurKey = -1
    private let blurContext = CIContext(options: nil)

    // Active rows render one quad per glyph, like the reference glyph path:
    // a shared sweep boundary per visual line and a per-glyph smoothstep
    // weight evaluated inside each glyph's own quad.
    private var nodes: [(index: Int, node: AMCharNode)] = []
    private var nodeLine: [Int] = []
    private var charsBuilt = false
    private var active = false
    private var glowing: Set<Int> = []
    private var wordRanges: [(range: ClosedRange<Int>, word: AMLyricsWord)] = []
    private var chars: [Character] = []
    private var annotationLayers: [CALayer] = []
    private var dots: [CALayer] = []

    init(spec: AMRowSpec, index: Int, style: AMLyricsStyle, scale: CGFloat, lines: [AMLyricsLine]) {
        self.spec = spec
        self.index = index
        self.style = style
        self.scale = scale
        self.allLines = lines
        super.init(frame: .zero)
        backgroundColor = .clear
        layer.masksToBounds = false
        bitmapLayer.contentsGravity = .resize
        bitmapLayer.actions = Self.noActions
        layer.addSublayer(bitmapLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let noActions: [String: CAAction] = [
        "contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
        "opacity": NSNull(), "transform": NSNull(), "sublayers": NSNull(),
        "shadowRadius": NSNull(), "shadowOpacity": NSNull(),
        "shadowColor": NSNull(), "shadowOffset": NSNull(), "frame": NSNull(),
    ]

    func prepare() {
        if spec.gap != nil {
            setupDots()
            return
        }
        guard let layout = spec.layout, let li = spec.lineIndex else { return }
        let line = allLines[li]
        bitmap = composeRow(layout: layout, line: line)
        bitmapLayer.frame = bounds
        bitmapLayer.contents = bitmap
        bitmapLayer.contentsScale = scale
        addAnnotationLayers(layout: layout, line: line)
        chars = Array(line.text)
        wordRanges = matchWords(line)
    }

    // MARK: Entry / focus state

    func beginEntry(offset: CGFloat, delay: Double, focused: Bool) {
        springPos.snap(0)
        springScale.snap(Double(style.inactiveScale))
        blurValue = focused ? 0 : Double(min(style.maxBlur, style.blurStep))
        blurFrom = blurValue
        blurCurrent = blurValue
        blurElapsed = 1
        alphaValue = 0
        springEntryY.snap(Double(offset))
        springEntryY.target = 0
        springEntryS.snap(0.94)
        springEntryS.target = 1
        entryDelay = delay
        self.delay = delay
        pending = true
    }

    func engageNow() {
        pending = false
        springPos.target = posTarget
        springScale.target = scaleTarget
        if blurCurrent != blurTarget {
            blurFrom = blurValue
            blurCurrent = blurTarget
            blurElapsed = 0
        }
        springEntryY.target = 0
        springEntryS.target = 1
    }

    /// Used while the finger browses: the row under the anchor clears its
    /// blur immediately instead of tweening.
    func snapBlur() {
        blurValue = blurTarget
        blurFrom = blurTarget
        blurCurrent = blurTarget
        blurElapsed = 1
    }

    func step(dt: Double, response: Double, damping: Double) {
        if entryDelay > 0 {
            entryDelay -= dt
            if entryDelay <= 0 { pending = true }
        }
        if delay > 0 { delay -= dt }
        if delay <= 0, pending { engageNow() }
        springPos.step(dt: dt, response: response, damping: damping)
        // Reference scale spring: mass 2 / stiffness 100 / damping 25.
        springScale.step(dt: dt, response: 0.889, damping: 0.88)
        blurElapsed += dt
        blurValue = blurFrom + (blurCurrent - blurFrom) * AMCurve.ease(min(blurElapsed / 0.42, 1))
        alphaValue += (alphaTarget - alphaValue) * (1 - exp(-Double(alphaTarget > alphaValue ? 50 : 14) * dt))
        springEntryY.step(dt: dt, response: response, damping: damping)
        springEntryS.step(dt: dt, response: response, damping: damping)
    }

    // MARK: Blur

    func applyBlur(_ radius: CGFloat) {
        guard spec.gap == nil, let sharp = bitmap, !active else { return }
        let key = radius < 0.2 ? 0 : Int((radius / max(style.blurStep, 0.5)).rounded())
        guard key != blurKey else { return }
        blurKey = key
        if key == 0 {
            bitmapLayer.contents = sharp
            return
        }
        if let cached = blurCache[key] {
            bitmapLayer.contents = cached
            return
        }
        // The reference pipeline uses sigma = radius * scale * 0.8 / sqrt(2).
        let sigma = CGFloat(key) * style.blurStep * scale * 0.8 / 1.4142135
        let made = blurred(sharp, radius: sigma) ?? sharp
        blurCache[key] = made
        bitmapLayer.contents = made
    }

    private func blurred(_ image: CGImage, radius: CGFloat) -> CGImage? {
        let input = CIImage(cgImage: image)
        let output = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: input.extent)
        return blurContext.createCGImage(output, from: input.extent)
    }

    // MARK: Bitmap composition

    private func composeRow(layout: AMLineLayout, line: AMLyricsLine) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.saveGState()
            cg.translateBy(x: style.horizontalPadding, y: layout.mainTop + layout.mainHeight)
            cg.scaleBy(x: 1, y: -1)
            let framesetter = CTFramesetterCreateWithAttributedString(layout.attr)
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: layout.textWidth, height: layout.mainHeight + 4),
                              transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            CTFrameDraw(frame, cg)
            cg.restoreGState()
        }
        return image.cgImage
    }

    private func secondaryFont() -> UIFont { .systemFont(ofSize: style.fontSize * 0.55, weight: .regular) }

    private func addAnnotationLayers(layout: AMLineLayout, line: AMLyricsLine) {
        if let romaji = line.romaji, !romaji.isEmpty, layout.aboveHeight > 0,
           let image = textImage(romaji, font: secondaryFont(),
                                 color: UIColor.white.withAlphaComponent(0.62),
                                 size: CGSize(width: layout.textWidth, height: layout.aboveHeight)) {
            let l = CALayer()
            l.frame = CGRect(x: style.horizontalPadding, y: layout.mainTop - layout.aboveHeight - 6,
                             width: layout.textWidth, height: layout.aboveHeight)
            l.contents = image
            l.contentsScale = scale
            l.contentsGravity = .resize
            l.actions = Self.noActions
            l.isHidden = true
            layer.addSublayer(l)
            annotationLayers.append(l)
        }
        if let translation = line.translation, !translation.isEmpty, layout.belowHeight > 0 {
            if let image = textImage(translation, font: secondaryFont(),
                                     color: UIColor.white.withAlphaComponent(0.55),
                                     size: CGSize(width: layout.textWidth, height: layout.belowHeight)) {
                let l = CALayer()
                l.frame = CGRect(x: style.horizontalPadding, y: layout.translationTop,
                                 width: layout.textWidth, height: layout.belowHeight)
                l.contents = image
                l.contentsScale = scale
                l.contentsGravity = .resize
                l.actions = Self.noActions
                l.isHidden = true
                layer.addSublayer(l)
                annotationLayers.append(l)
            }
        }
    }

    private func textImage(_ text: String, font: UIFont, color: UIColor, size: CGSize) -> CGImage? {
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            attr.draw(with: CGRect(origin: .zero, size: size),
                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        return image.cgImage
    }

    // MARK: Active rendering

    func setActive(_ next: Bool) {
        guard next != active else { return }
        active = next
        if next {
            buildCharsIfNeeded()
            for (_, node) in nodes { node.layer.isHidden = false }
            bitmapLayer.isHidden = true
            for l in annotationLayers { l.isHidden = false }
        } else {
            for (_, node) in nodes { node.layer.isHidden = true; node.clearEmphasis() }
            glowing.removeAll()
            bitmapLayer.isHidden = false
            for l in annotationLayers { l.isHidden = true }
        }
    }

    private func matchWords(_ line: AMLyricsLine) -> [(range: ClosedRange<Int>, word: AMLyricsWord)] {
        let chars = Array(line.text)
        var out: [(range: ClosedRange<Int>, word: AMLyricsWord)] = []
        var cursor = 0
        for word in line.words {
            let wc = Array(word.text)
            guard !wc.isEmpty, cursor <= chars.count else { continue }
            var found: Int?
            var i = cursor
            while i + wc.count <= chars.count {
                if Array(chars[i..<(i + wc.count)]) == wc { found = i; break }
                i += 1
            }
            guard let start = found else { continue }
            out.append((start...(start + wc.count - 1), word))
            cursor = start + wc.count
        }
        return out
    }

    private func buildCharsIfNeeded() {
        guard !charsBuilt, let layout = spec.layout, let li = spec.lineIndex else { return }
        charsBuilt = true
        let line = allLines[li]
        var readings = [String?](repeating: nil, count: chars.count)
        if let ruby = line.ruby, ruby.map(\.text).joined() == line.text {
            var cursor = 0
            for seg in ruby {
                if !seg.reading.isEmpty, cursor < chars.count { readings[cursor] = seg.reading }
                cursor += seg.text.count
            }
        }
        for entry in wordRanges {
            let wc = Array(chars[entry.range])
            let letterCount = max(wc.filter { $0.isLetter || $0.isNumber }.count, 1)
            let wd = max(entry.word.duration, 0.05)
            var slot = 0
            for (offset, ch) in wc.enumerated() {
                let i = entry.range.lowerBound + offset
                if ch.isLetter || ch.isNumber { slot += 1 }
                var tm = AMCharTiming()
                tm.wordStart = entry.word.start
                tm.wordDuration = wd
                tm.slot = max(slot, 1)
                tm.slots = letterCount
                if i < chars.count { charTiming[i] = tm }
            }
        }
        for i in chars.indices {
            let ch = chars[i]
            guard !ch.isWhitespace, i < layout.boxes.count, let box = layout.boxes[i] else { continue }
            let start = layout.utf16[i]
            let end = layout.utf16[i + 1]
            guard end > start, start <= layout.attr.length else { continue }
            let sub = layout.attr.attributedSubstring(from: NSRange(location: start, length: end - start))
            let reading = i < readings.count ? readings[i] : nil
            guard let made = charImage(sub, fontSize: style.fontSize, reading: reading) else { continue }
            let cx = style.horizontalPadding + box.x + made.size.width / 2
            let cy = layout.mainTop + box.baseline - made.baselineFromTop + made.size.height / 2
            let tm = charTiming[i] ?? AMCharTiming()
            let node = AMCharNode(image: made.image, size: made.size, scale: scale,
                                  center: CGPoint(x: cx, y: cy),
                                  x0: style.horizontalPadding + box.x,
                                  x1: style.horizontalPadding + box.x + box.width,
                                  timing: tm, style: style)
            node.charIndexInWord = nil
            node.dim.opacity = Float(style.unsungOpacity)
            node.setSweep(boundary: -1e6, feather: 1)
            node.layer.isHidden = true
            layer.addSublayer(node.layer)
            nodes.append((i, node))
            nodeLine.append(box.line)
        }
    }

    private var charTiming: [Int: AMCharTiming] = [:]

    private func charImage(_ attr: NSAttributedString, fontSize: CGFloat, reading: String?)
        -> (image: CGImage, size: CGSize, baselineFromTop: CGFloat)? {
        let ctLine = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, nil))
        let pad: CGFloat = 3
        let readingText = (reading?.isEmpty ?? true) ? nil : reading
        let rubyRoom: CGFloat = readingText == nil ? fontSize * 0.5 : fontSize * 0.55
        let size = CGSize(width: ceil(max(width, 1)) + pad * 2,
                          height: ceil(rubyRoom + ascent + descent) + pad * 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            if let readingText {
                (readingText as NSString).draw(at: CGPoint(x: pad, y: 1), withAttributes: [
                    .font: UIFont.systemFont(ofSize: fontSize * 0.46, weight: .semibold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.72),
                ])
            }
            let cg = ctx.cgContext
            cg.saveGState()
            cg.textMatrix = .identity
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1, y: -1)
            cg.textPosition = CGPoint(x: pad, y: pad + descent)
            CTLineDraw(ctLine, cg)
            cg.restoreGState()
        }
        guard let cgImage = image.cgImage else { return nil }
        return (cgImage, size, rubyRoom + ascent + pad)
    }

    // MARK: Per-frame active row update

    func updateChars(time t: TimeInterval) {
        guard active, let layout = spec.layout else { return }
        let media = t - 0.1
        let boundaries = lineBoundaries(at: media, layout: layout)
        let feather = max(style.fontSize * 1.2, 8)
        let currentWord: Int? = wordRanges.firstIndex { entry in
            let end = entry.word.start + max(entry.word.duration, 0.01)
            return t >= entry.word.start && t < end
        }
        var emphasisByChar: [Int: Int] = [:]
        var info: (chars: Int, anchors: Int, isLast: Bool, start: TimeInterval,
                   duration: TimeInterval, lineEnd: TimeInterval)?
        if let wi = currentWord {
            let entry = wordRanges[wi]
            let wc = Array(chars[entry.range])
            let anchors = max(wc.filter { $0.isLetter || $0.isNumber }.count, 1)
            for (offset, ch) in wc.enumerated() {
                let i = entry.range.lowerBound + offset
                if ch.isLetter || ch.isNumber { emphasisByChar[i] = offset }
            }
            let lastEnd = allLines[spec.lineIndex ?? 0].words.last.map { $0.start + $0.duration } ?? 0
            info = (wc.count, anchors, wi == wordRanges.count - 1,
                    entry.word.start, max(entry.word.duration, 0.01),
                    max(allLines[spec.lineIndex ?? 0].end, lastEnd))
        }
        for (ni, item) in nodes.enumerated() {
            let node = item.node
            let li = ni < nodeLine.count ? nodeLine[ni] : 0
            let lineX = li < layout.visuals.count ? layout.visuals[li].x : 0
            let b = li < boundaries.count ? boundaries[li] : 0
            node.setSweep(boundary: style.horizontalPadding + lineX + b, feather: feather)

            if let charIdx = emphasisByChar[item.index], let inf = info {
                let sample = Self.emphasisSample(time: t, info: inf, char: charIdx, fontSize: style.fontSize)
                if sample.scale > 1.001 || sample.glowOpacity > 0.001 || sample.lift != 0 || sample.x != 0 {
                    node.applyEmphasis(scale: sample.scale, x: sample.x, lift: sample.lift,
                                       glowOpacity: sample.glowOpacity, glowRadius: sample.glowRadius)
                } else {
                    node.clearEmphasis()
                }
                glowing.insert(item.index)
            } else if glowing.contains(item.index) {
                node.clearEmphasis()
                glowing.remove(item.index)
            }
        }
    }

    private struct AMEmphasisSample {
        var scale: CGFloat
        var x: CGFloat
        var lift: CGFloat
        var glowOpacity: CGFloat
        var glowRadius: CGFloat
    }

    /// Mirrors the reference emphasis envelope: cubic-shaped amount, per
    /// character staggered rise, shared line-level fall after the line end.
    private static func emphasisSample(time t: TimeInterval,
                                       info: (chars: Int, anchors: Int, isLast: Bool,
                                              start: TimeInterval, duration: TimeInterval,
                                              lineEnd: TimeInterval),
                                       char: Int, fontSize: CGFloat) -> AMEmphasisSample {
        func shape(_ x: Double) -> Double { x > 1 ? sqrt(x) : x * x * x }
        var amount = shape(info.duration / 2) * 0.6
        var blur = shape(info.duration / 3) * 0.5
        if info.isLast { amount *= 1.6; blur *= 1.5 }
        amount = min(1.2, amount)
        blur = min(0.8, blur)
        let release = max(1.6, info.duration * 1.1)
        let rise = info.duration
        let delay = info.start + rise / 2.5 / Double(info.anchors) * Double(char)
        func pulse(_ clock: TimeInterval) -> Double {
            let elapsed = clock - delay
            let afterPeak = elapsed - rise * 0.5
            return AMCurve.emphasis(afterPeak <= 0 ? elapsed / rise : 0.5 + afterPeak / info.duration)
        }
        let expansion = pulse(t)
        let glow = expansion
        func liftValue(_ clock: TimeInterval) -> Double {
            let progress = (clock - delay) / rise
            guard progress > 0 else { return 0 }
            if progress <= 0.5 { return AMCurve.emphasis(progress) }
            let apex = delay + rise * 0.5
            let u = min(max((clock - apex) / release, 0), 1)
            return 1 - AMCurve.ease(u)
        }
        func floatValue(_ clock: TimeInterval) -> Double {
            let progress = (clock - delay + 0.4) / (info.duration * 1.4)
            guard progress > 0 else { return 0 }
            if progress <= 0.5 { return sin(progress * Double.pi) }
            let apex = delay - 0.4 + info.duration * 0.7
            let u = min(max((clock - apex) / release, 0), 1)
            return 1 - AMCurve.ease(u)
        }
        var fall = 1.0
        if t > info.lineEnd {
            fall = 1 - AMCurve.ease(min(max((t - info.lineEnd) / 2.4, 0), 1))
        }
        let capped = min(t, info.lineEnd)
        let yEmphasis = liftValue(capped) * fall
        let float = floatValue(capped) * fall
        return AMEmphasisSample(
            scale: CGFloat(1 + expansion * 0.1 * amount),
            x: CGFloat(-expansion * 0.03 * amount * (Double(info.chars) / 2 - Double(char)) * Double(fontSize)),
            lift: CGFloat(-(yEmphasis * 0.025 * amount * Double(fontSize)) - float * 0.05 * Double(fontSize)),
            glowOpacity: CGFloat(glow * blur),
            glowRadius: CGFloat(min(0.3, blur * 0.3) * Double(fontSize))
        )
    }

    /// One shared boundary per visual line. Word progress interpolates inside
    /// each word's glyph span and continues smoothly through inter-word gaps,
    /// matching the reference MaskPath behaviour.
    private func lineBoundaries(at t: TimeInterval, layout: AMLineLayout) -> [CGFloat] {
        let count = layout.visuals.count
        var out = [CGFloat](repeating: 0, count: count)
        guard count > 0 else { return out }
        var entriesByLine: [[Int]] = Array(repeating: [], count: count)
        for (wi, entry) in wordRanges.enumerated() {
            guard entry.range.lowerBound < layout.boxes.count,
                  let box = layout.boxes[entry.range.lowerBound],
                  box.line >= 0, box.line < count else { continue }
            entriesByLine[box.line].append(wi)
        }
        for vl in 0..<count {
            let v = layout.visuals[vl]
            let idxs = entriesByLine[vl]
            if idxs.isEmpty {
                if let li = spec.lineIndex {
                    let line = allLines[li]
                    let span = max(line.end - line.start, 0.1)
                    let p = CGFloat(min(max((t - line.start) / span, 0), 1))
                    out[vl] = v.width * p
                }
                continue
            }
            var rects: [(x0: CGFloat, x1: CGFloat, start: TimeInterval, end: TimeInterval)] = []
            for wi in idxs {
                let entry = wordRanges[wi]
                var wx0 = CGFloat.greatestFiniteMagnitude
                var wx1: CGFloat = 0
                for k in entry.range where k < layout.boxes.count {
                    if let box = layout.boxes[k] {
                        wx0 = min(wx0, box.x)
                        wx1 = max(wx1, box.x + box.width)
                    }
                }
                if wx0 == .greatestFiniteMagnitude { continue }
                rects.append((wx0 - v.x, wx1 - v.x,
                              entry.word.start,
                              entry.word.start + max(entry.word.duration, 0.01)))
            }
            guard !rects.isEmpty else { continue }
            var boundary = rects[0].x0
            var settled = true
            for (i, r) in rects.enumerated() {
                if t < r.start {
                    let prevX1 = i > 0 ? rects[i - 1].x1 : r.x0
                    let prevEnd = i > 0 ? rects[i - 1].end : r.start
                    let span = max(r.start - prevEnd, 0.01)
                    let p = CGFloat(min(max((t - prevEnd) / span, 0), 1))
                    boundary = prevX1 + (r.x0 - prevX1) * p
                    settled = false
                    break
                }
                if t <= r.end {
                    let p = CGFloat(min(max((t - r.start) / (r.end - r.start), 0), 1))
                    boundary = r.x0 + (r.x1 - r.x0) * p
                    settled = false
                    break
                }
            }
            if settled { boundary = rects[rects.count - 1].x1 }
            out[vl] = boundary
        }
        return out
    }

    // MARK: Interlude dots

    private func setupDots() {
        let diameter = max(8, style.fontSize * 0.42)
        let spacing = diameter * 0.62
        let cy = bounds.height / 2
        let startX = style.horizontalPadding + diameter / 2
        for i in 0..<3 {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            dot.cornerRadius = diameter / 2
            dot.backgroundColor = UIColor.white.cgColor
            dot.position = CGPoint(x: startX + CGFloat(i) * (diameter + spacing), y: cy)
            dot.opacity = 0
            dot.actions = Self.noActions
            layer.addSublayer(dot)
            dots.append(dot)
        }
    }

    func updateDots(time t: TimeInterval) {
        guard let gap = spec.gap, !dots.isEmpty else { return }
        let duration = max(gap.end - gap.start, 0.01)
        let elapsed = t - gap.start
        let walk = max(duration - 0.75, 0.01)
        let window = walk / 3
        let breathe = duration / max(ceil(duration / 1.5), 1)
        let breatheScale = sin(1.5 * Double.pi - elapsed / breathe * 2) / 20 + 1
        var entry: Double = 1
        if elapsed < 0.5 { entry = max(0, elapsed / 0.5) }
        var exitScale: Double = 1
        var exitAlpha: Double = 1
        let tail = duration - elapsed
        if tail < 0.75 {
            let p = min(max(1 - tail / 0.75, 0), 1)
            exitScale = 1 - 0.35 * p * p
        }
        if tail < 0.375 {
            exitAlpha = max(0, tail / 0.375)
        }
        let sink: Double = elapsed < 2 ? -8 * exp(-elapsed * 4) * cos(elapsed * 6) : 0
        let diameter = max(8, style.fontSize * 0.42)
        for (i, dot) in dots.enumerated() {
            let local = elapsed - Double(i) * window
            var level: Double = 0.25
            if local <= 0 {
                level = 0.25
            } else if local >= window {
                level = 1
            } else {
                level = 0.25 + 0.75 * (local / window)
            }
            let s = breatheScale * exitScale * (0.94 + 0.06 * min(1, max(0, elapsed / 0.4)))
            dot.opacity = Float(level * entry * exitAlpha * 0.7)
            dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            dot.cornerRadius = diameter / 2
            dot.transform = CATransform3DMakeScale(CGFloat(s), CGFloat(s), 1)
            dot.position = CGPoint(x: style.horizontalPadding + diameter / 2
                                     + CGFloat(i) * (diameter + diameter * 0.62),
                                   y: bounds.height / 2 + CGFloat(sink))
        }
    }
}

// MARK: - Character node

private final class AMCharNode {
    let layer = CALayer()
    let dim = CALayer()
    let lit = CALayer()
    let glowNear = CALayer()
    let glowFar = CALayer()
    let litMask = CAGradientLayer()
    var charIndexInWord: Int?
    let x0: CGFloat
    let x1: CGFloat
    let imageWidth: CGFloat
    let timing: AMCharTiming
    let style: AMLyricsStyle

    init(image: CGImage, size: CGSize, scale: CGFloat, center: CGPoint,
         x0: CGFloat, x1: CGFloat, timing: AMCharTiming, style: AMLyricsStyle) {
        self.x0 = x0
        self.x1 = x1
        self.imageWidth = max(size.width, 1)
        self.timing = timing
        self.style = style
        let frame = CGRect(origin: .zero, size: size)
        layer.bounds = frame
        layer.position = center
        layer.contentsGravity = .resize
        layer.actions = Self.noActions

        for sub in [glowFar, glowNear, dim, lit] {
            sub.frame = frame
            sub.contentsGravity = .resize
            sub.contentsScale = scale
            sub.actions = Self.noActions
            layer.addSublayer(sub)
        }
        glowFar.contents = image
        glowNear.contents = image
        dim.contents = image
        lit.contents = image
        dim.opacity = Float(style.unsungOpacity)
        lit.opacity = 0
        litMask.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
        litMask.startPoint = CGPoint(x: 0, y: 0.5)
        litMask.endPoint = CGPoint(x: 1, y: 0.5)
        litMask.frame = frame
        litMask.actions = Self.noActions
        for glow in [glowFar, glowNear] {
            glow.shadowColor = UIColor.white.cgColor
            glow.shadowOffset = .zero
            glow.shadowOpacity = 0
            glow.shadowRadius = 0
            glow.opacity = 0
        }
    }

    private static let noActions: [String: CAAction] = [
        "contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
        "opacity": NSNull(), "transform": NSNull(), "sublayers": NSNull(),
        "shadowRadius": NSNull(), "shadowOpacity": NSNull(),
        "shadowColor": NSNull(), "shadowOffset": NSNull(),
    ]

    func setLit(_ amount: CGFloat) {
        lit.mask = nil
        lit.opacity = Float(amount)
    }

    /// Paints the bright ink with a smoothstep edge that crosses the glyph
    /// itself, using the same weight as the reference fragment shader:
    /// `1 - smoothstep(boundary - feather/2, boundary + feather/2, x)`.
    func setSweep(boundary: CGFloat, feather: CGFloat) {
        if boundary >= x1 + feather / 2 {
            lit.mask = nil
            lit.opacity = 1
            return
        }
        if boundary <= x0 - feather / 2 {
            lit.mask = nil
            lit.opacity = 0
            return
        }
        lit.mask = litMask
        lit.opacity = 1
        let w = imageWidth
        var locs: [NSNumber] = []
        var cols: [CGColor] = []
        func add(_ x: CGFloat) {
            let loc = min(max((x - x0) / w, 0), 1)
            if let last = locs.last?.doubleValue, loc <= last + 0.00001 { return }
            locs.append(NSNumber(value: Double(loc)))
            let t = min(max((x - (boundary - feather / 2)) / feather, 0), 1)
            let sm = t * t * (3 - 2 * t)
            cols.append(UIColor.black.withAlphaComponent(CGFloat(1 - sm)).cgColor)
        }
        add(x0 - 2)
        let edgeStart = max(x0, boundary - feather / 2)
        let edgeEnd = min(x0 + w, boundary + feather / 2)
        if edgeEnd > edgeStart {
            for k in 0...8 { add(edgeStart + (edgeEnd - edgeStart) * CGFloat(k) / 8) }
        }
        add(x0 + w + 2)
        if locs.count < 2 {
            litMask.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
            litMask.locations = [0, 1]
        } else {
            litMask.colors = cols
            litMask.locations = locs
        }
    }

    func applyEmphasis(scale: CGFloat, x: CGFloat, lift: CGFloat, glowOpacity: CGFloat, glowRadius: CGFloat) {
        layer.transform = CATransform3DConcat(CATransform3DMakeTranslation(x, lift, 0),
                                              CATransform3DMakeScale(scale, scale, 1))
        glowNear.shadowRadius = glowRadius
        glowNear.shadowOpacity = Float(min(0.9, glowOpacity * 1.6))
        glowNear.opacity = Float(min(0.5, glowOpacity))
        glowFar.shadowRadius = glowRadius * 3
        glowFar.shadowOpacity = Float(min(0.55, glowOpacity))
        glowFar.opacity = Float(min(0.32, glowOpacity * 0.45))
    }

    func clearEmphasis() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        for glow in [glowNear, glowFar] {
            glow.shadowRadius = 0
            glow.shadowOpacity = 0
            glow.opacity = 0
        }
        CATransaction.commit()
    }
}

extension AMLyricsView: UIGestureRecognizerDelegate {
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                  shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Vertical browsing owns the gesture; taps still work, other pans do not.
        !(other is UIPanGestureRecognizer)
    }
}
#endif
