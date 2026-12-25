import AppKit
import QuartzCore

/// Text that arrives a word at a time: each word rises a couple of points out of a soft blur as it
/// fades in, staggered left to right, line by line. Changing the text lifts the old words away first.
/// The blur is dropped (fade and rise stay) for long text and under Reduce Motion: a blur filter
/// per word costs frames on a busy Mac.
/// Used in the agent pointer's card so status lines and replies read as written, not pasted.
final class RevealText: NSView {
    override var isFlipped: Bool { true }
    var font: NSFont = .systemFont(ofSize: 13)
    var textColor: NSColor = .labelColor
    private(set) var text = ""
    private var words: [CALayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The size `text` takes at `width`, up to `maxLines` lines.
    func measure(_ text: String, width: CGFloat, maxLines: Int) -> CGSize {
        let (rects, _) = layout(text, width: width, maxLines: maxLines)
        let r = rects.reduce(CGRect.null) { $0.union($1.rect) }
        return r.isNull ? .zero : CGSize(width: ceil(r.maxX), height: ceil(r.maxY))
    }

    /// Lays the text out at `width` and reveals it over about `duration` seconds (nil: by word count).
    /// With `animated` false the words simply appear.
    func set(_ newText: String, width: CGFloat, maxLines: Int, duration: Double? = nil, animated: Bool = true, fresh: Bool = false) {
        guard newText != text || words.isEmpty else { return }
        let old = words
        text = newText
        let fade = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
        for l in old {
            guard animated, !fresh else { l.removeFromSuperlayer(); continue }
            l.opacity = 0   // stays gone once the fade ends, instead of flashing back until it is removed
            l.add(anim("opacity", from: 1, to: 0, dur: 0.09, delay: 0, timing: fade), forKey: "out")
            l.add(anim("transform.translation.y", from: 0, to: -3, dur: 0.16, delay: 0, timing: fade), forKey: "up")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { l.removeFromSuperlayer() }
        }
        let (rects, truncated) = layout(newText, width: width, maxLines: maxLines)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        // The new words wait until the old ones are gone, so the two never show on top of each other.
        let start = animated && !fresh && !old.isEmpty ? 0.1 : 0
        let count = max(rects.count, 1)
        let total = duration ?? min(0.9, 0.18 + Double(count) * 0.035)
        let stagger = count > 1 ? max(0.012, (total - 0.3) / Double(count - 1)) : 0
        let rise = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.15, 1)
        // One blur filter per word is the expensive part: only for short text, and never under Reduce Motion.
        let soft = rects.count <= 14 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var made: [CALayer] = []
        for (i, w) in rects.enumerated() {
            var s = w.word
            if truncated, i == rects.count - 1 { s += "…" }
            let t = CATextLayer()
            var color = textColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance { color = self.textColor.cgColor }
            t.string = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color) ?? textColor])
            t.contentsScale = scale
            t.frame = CGRect(x: w.rect.minX, y: w.rect.minY, width: w.rect.width + 12, height: w.rect.height + 2)
            t.actions = ["position": NSNull(), "bounds": NSNull(), "opacity": NSNull()]
            layer?.addSublayer(t)
            made.append(t)
            guard animated else { continue }
            let d = start + Double(i) * stagger
            t.opacity = 1
            t.add(anim("opacity", from: 0, to: 1, dur: 0.32, delay: d, timing: rise), forKey: "in")
            t.add(anim("transform.translation.y", from: 4, to: 0, dur: 0.42, delay: d, timing: rise), forKey: "rise")
            if soft, let blur = CIFilter(name: "CIGaussianBlur") {
                blur.name = "blur"
                blur.setValue(0, forKey: kCIInputRadiusKey)
                t.filters = [blur]
                t.add(anim("filters.blur.inputRadius", from: 5, to: 0, dur: 0.36, delay: d, timing: rise), forKey: "blur")
            }
        }
        words = made
    }

    private func anim(_ key: String, from: Any?, to: Any?, dur: Double, delay: Double, timing: CAMediaTimingFunction) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.duration = dur
        a.beginTime = CACurrentMediaTime() + delay
        a.fillMode = .backwards
        a.timingFunction = timing
        return a
    }

    /// Word boxes from TextKit, top-left origin. Whitespace-separated tokens keep their punctuation.
    private func layout(_ text: String, width: CGFloat, maxLines: Int) -> ([(word: String, rect: CGRect)], Bool) {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = maxLines
        container.lineBreakMode = .byWordWrapping
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let shown = manager.characterRange(forGlyphRange: manager.glyphRange(for: container), actualGlyphRange: nil)
        let ns = text as NSString
        var out: [(String, CGRect)] = []
        var i = 0
        let end = shown.location + shown.length
        while i < end {
            while i < end, CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(ns.character(at: i)) ?? " ") { i += 1 }
            var j = i
            while j < end, !CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(ns.character(at: j)) ?? " ") { j += 1 }
            if j > i {
                let range = NSRange(location: i, length: j - i)
                let g = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let r = manager.boundingRect(forGlyphRange: g, in: container)
                out.append((ns.substring(with: range), r))
            }
            i = j
        }
        return (out, end < ns.length)
    }
}
