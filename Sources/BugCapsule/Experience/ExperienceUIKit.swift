#if canImport(UIKit)
    import SwiftUI
    import UIKit
    import UIKit.UIGestureRecognizerSubclass

    // MARK: - App marks (mask, repeatable, SwiftUI markers)

    /// Views the app marked for masking or as repeatable controls, and the
    /// SwiftUI marker views (weak: no leaks). Main thread.
    @MainActor
    enum EaMarks {
        static let masked = NSHashTable<UIView>.weakObjects()
        static let repeatable = NSHashTable<UIView>.weakObjects()
        static let markers = NSHashTable<EaMarkerView>.weakObjects()

        static func reset() {
            masked.removeAllObjects()
            repeatable.removeAllObjects()
            markers.removeAllObjects()
        }

        /// [v] or an ancestor is masked.
        static func isMasked(_ v: UIView) -> Bool {
            var cur: UIView? = v
            while let c = cur {
                if masked.contains(c) { return true }
                if let m = c as? EaMarkerView, m.kind == .mask { return true }
                cur = c.superview
            }
            return false
        }
    }

    extension BugCapsuleExperience {
        /// Masks [view] (and everything inside it) in recordings and never
        /// reports its text. There is no unmask: text, inputs and images are
        /// masked by default.
        @MainActor
        public static func mask(_ view: UIView) { EaMarks.masked.add(view) }

        /// Marks a control whose repeated taps are expected (steppers,
        /// carousels): never a rage tap.
        @MainActor
        public static func markRepeatable(_ view: UIView) { EaMarks.repeatable.add(view) }
    }

    /// An invisible, non-interactive view SwiftUI places over content to
    /// mask it or to name the element under it.
    final class EaMarkerView: UIView {
        enum Kind: Equatable {
            case mask
            case element(String)
            case repeatable(String)
        }

        var kind: Kind

        init(kind: Kind) {
            self.kind = kind
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            isOpaque = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { EaMarks.markers.add(self) } else { EaMarks.markers.remove(self) }
        }
    }

    struct EaMarker: UIViewRepresentable {
        let kind: EaMarkerView.Kind

        func makeUIView(context: Context) -> EaMarkerView { EaMarkerView(kind: kind) }
        func updateUIView(_ view: EaMarkerView, context: Context) { view.kind = kind }
    }

    extension View {
        /// Masks this view in Experience Analytics recordings and never
        /// reports its text. (In this release all SwiftUI content is masked
        /// in recordings; the modifier keeps it masked whatever later
        /// releases allow.)
        public func bugCapsuleMask() -> some View {
            overlay(EaMarker(kind: .mask).allowsHitTesting(false).accessibilityHidden(true))
        }

        /// Names the element for Experience Analytics taps and heatmaps
        /// (`element.key`, e.g. `checkout.pay`): a stable pattern, never an
        /// id or user data.
        public func bugCapsuleElement(_ key: String) -> some View {
            overlay(EaMarker(kind: .element(key)).allowsHitTesting(false).accessibilityHidden(true))
        }

        /// `bugCapsuleElement` for a control whose repeated taps are expected
        /// (steppers, carousels): never a rage tap.
        public func bugCapsuleRepeatable(_ key: String) -> some View {
            overlay(EaMarker(kind: .repeatable(key)).allowsHitTesting(false).accessibilityHidden(true))
        }
    }

    // MARK: - View inspection

    /// Main-thread inspection of the view hierarchy: the element under a
    /// touch (stable key from the accessibility identifier or a structural
    /// path; never text unless allowed), the scroll view under a drag, and
    /// the regions recordings mask.
    @MainActor
    enum EaViewInspector {
        private static var systemClass: [ObjectIdentifier: Bool] = [:]

        private static func isSystem(_ c: AnyClass) -> Bool {
            let id = ObjectIdentifier(c)
            if let known = systemClass[id] { return known }
            let path = Bundle(for: c).bundlePath
            let sys = path.contains("/System/Library/") || path.hasPrefix("/usr/lib") || path.contains("/Developer/Library/")
            systemClass[id] = sys
            return sys
        }

        /// UIKit base class name (`UIButton` for an app's `PrimaryButton`):
        /// stable across app refactors. SwiftUI hosting views are `SwiftUI`.
        static func frameworkName(_ v: UIView) -> String {
            let own = NSStringFromClass(type(of: v))
            if isSwiftUIHosting(v) { return "SwiftUI" }
            var c: AnyClass? = type(of: v)
            while let cls = c {
                if isSystem(cls) { return EaKeyFit.className(NSStringFromClass(cls)) }
                c = class_getSuperclass(cls)
            }
            return EaKeyFit.className(own)
        }

        static func isTextInput(_ v: UIView) -> Bool { v is UITextField || v is UITextView || v is UISearchBar }

        static func isSensitive(_ v: UIView) -> Bool {
            if EaMarks.isMasked(v) || isTextInput(v) { return true }
            if let t = v as? UITextInputTraits, t.isSecureTextEntry == true { return true }
            return false
        }

        static func role(_ v: UIView) -> String? {
            switch v {
            case is UITextField, is UITextView, is UISearchBar: return "textbox"
            case is UISwitch: return "switch"
            case is UISlider: return "slider"
            case is UIStepper: return "spinbutton"
            case is UISegmentedControl: return "tablist"
            case is UIButton: return "button"
            case is UITableViewCell, is UICollectionViewCell: return "cell"
            default:
                if v.accessibilityTraits.contains(.link) { return "link" }
                if v.accessibilityTraits.contains(.button) || v is UIControl { return "button" }
                return nil
            }
        }

        private static func hasOwnGestures(_ v: UIView) -> Bool {
            (v.gestureRecognizers ?? []).contains { !($0 is EaTouchObserver) && $0.isEnabled }
        }

        static func isElement(_ v: UIView) -> Bool {
            if v is UIControl || v is UITableViewCell || v is UICollectionViewCell { return true }
            if let id = v.accessibilityIdentifier, !id.isEmpty { return true }
            if v.isAccessibilityElement && !v.accessibilityTraits.intersection([.button, .link]).isEmpty { return true }
            return hasOwnGestures(v) && !(v is UIScrollView) && !(v is UIWindow)
        }

        private static func identifier(_ v: UIView) -> String? {
            guard let id = v.accessibilityIdentifier?.trimmingCharacters(in: .whitespaces), !id.isEmpty else { return nil }
            return "id/\(id)"
        }

        /// `id/<accessibilityIdentifier>`, else a structural path of ≤ 4
        /// levels up to the nearest ancestor with an identifier.
        /// The chain from [v] up to (not including) its window, as `EaRowKey` nodes (class names and positions only).
        static func rowChain(_ v: UIView) -> [EaRowKey.Node] {
            var out: [EaRowKey.Node] = []
            var cur: UIView? = v
            while let c = cur, !(c is UIWindow), out.count < 64 {
                var idx = 0
                if let p = c.superview {
                    for s in p.subviews {
                        if s === c { break }
                        if type(of: s) == type(of: c) { idx += 1 }
                    }
                }
                let kind: EaRowKey.Kind =
                    (c is UITableViewCell || c is UICollectionViewCell) ? .cell : (c is UITableView || c is UICollectionView) ? .list : .other
                out.append(EaRowKey.Node(kind, frameworkName(c), idx, id: identifier(c)))
                cur = c.superview
            }
            return out
        }

        /// r2-contract v0.16: the template key of an element inside a table or collection view cell, else nil.
        static func rowKey(_ v: UIView) -> String? { EaRowKey.key(rowChain(v)) }

        static func key(_ v: UIView) -> String {
            if let id = identifier(v) { return id }
            var parts: [String] = []
            var cur = v
            for _ in 0..<4 {
                let parent = cur.superview
                var idx = 0
                if let p = parent {
                    for s in p.subviews {
                        if s === cur { break }
                        if type(of: s) == type(of: cur) { idx += 1 }
                    }
                }
                parts.append("\(frameworkName(cur))[\(idx)]")
                if let p = parent, let pid = identifier(p) {
                    parts.append(pid)
                    break
                }
                guard let p = parent, !(p is UIWindow) else { break }
                cur = p
            }
            return EaKeyFit.join(parts.reversed())
        }

        static func label(_ v: UIView) -> String? {
            if let l = v.accessibilityLabel, !l.isEmpty { return l }
            if let b = v as? UIButton { return b.currentTitle ?? b.titleLabel?.text }
            if let l = v as? UILabel { return l.text }
            return nil
        }

        private static func unitBox(_ r: CGRect, _ bounds: CGRect) -> JSONObject {
            let w = max(Double(bounds.width), 1)
            let h = max(Double(bounds.height), 1)
            return [
                "x": .double(EaNormalize.unit(Double(r.minX) / w)), "y": .double(EaNormalize.unit(Double(r.minY) / h)),
                "w": .double(EaNormalize.unit(Double(r.width) / w)), "h": .double(EaNormalize.unit(Double(r.height) / h)),
            ]
        }

        /// The element under [p] (window points), or nil when the touch is off the window. D68 c: capture only. The
        /// key, tag, role and label are copied raw (text cut to `EaNormalize.captureUnits`); no rule or scrub runs on
        /// the main thread. The Experience queue normalizes them (`EaNormalize.capturedElement`).
        static func element(in window: UIWindow, at p: CGPoint, label withLabel: Bool) -> EaTarget? {
            let bounds = window.bounds
            guard bounds.width > 0, bounds.height > 0, bounds.contains(p) else { return nil }
            let x = Double(p.x / bounds.width)
            let y = Double(p.y / bounds.height)
            func rel(_ r: CGRect) -> (Double?, Double?) {
                guard r.width > 0, r.height > 0 else { return (nil, nil) }
                return (Double((p.x - r.minX) / r.width), Double((p.y - r.minY) / r.height))
            }
            // SwiftUI markers (`.bugCapsuleElement`): the smallest one under the touch.
            var best: (EaMarkerView, CGRect)?
            var underMask = false
            for m in EaMarks.markers.allObjects where m.window === window && !m.isHidden {
                let r = m.convert(m.bounds, to: window)
                guard r.contains(p) else { continue }
                if m.kind == .mask { underMask = true; continue }
                if best == nil || r.width * r.height < best!.1.width * best!.1.height { best = (m, r) }
            }
            if let (m, r) = best {
                var el: JSONObject = ["tag": "SwiftUI"]
                // D158 b (QA EA-60g J-1): a marker inside a list cell (SwiftUI `List`) is a repeated row, and its key is the
                // row template (the marker's place under the `*` cell step), never the declared name: a per-row name
                // (`row-\(i)`, `product.sku4002`, a UUID) would put item ids in the key. Outside lists the name is the key.
                let row = rowKey(m)
                if row != nil { el["repeated"] = true }
                switch m.kind {
                case .element(let k):
                    el["key"] = .string(EaNormalize.capture(EaRowKey.markerKey(declared: k, row: row)))
                case .repeatable(let k):
                    el["key"] = .string(EaNormalize.capture(EaRowKey.markerKey(declared: k, row: row)))
                    el["repeatable"] = true
                case .mask: break
                }
                el["box"] = .object(unitBox(r, bounds))
                el["interactive"] = true
                let (rx, ry) = rel(r)
                _ = underMask
                let doc = document(from: window.hitTest(p, with: nil) ?? m, in: window, at: p)
                return EaTarget(element: el, x: x, y: y, relX: rx, relY: ry, captured: true, view: doc?.view, docY: doc?.docY)
            }
            let hit = window.hitTest(p, with: nil) ?? window
            var target: UIView = hit
            var cur: UIView? = hit
            while let c = cur, !(c is UIWindow) {
                if isElement(c) {
                    target = c
                    break
                }
                cur = c.superview
            }
            // r2-contract v0.16: a tap on a cell's content view names the row (the cell), not its content view.
            if let cell = target.superview as? UITableViewCell, cell.contentView === target {
                target = cell
            } else if let cell = target.superview as? UICollectionViewCell, cell.contentView === target {
                target = cell
            }
            let row = rowKey(target)
            var el: JSONObject = ["key": .string(EaNormalize.capture(row ?? key(target))), "rawTag": .string(EaNormalize.capture(frameworkName(target)))]
            if row != nil { el["repeated"] = true }
            if let role = role(target) { el["rawRole"] = .string(role) }
            let sensitive = isSensitive(target) || underMask
            if withLabel, !sensitive, let text = label(target)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                el["rawLabel"] = .string(EaNormalize.capture(text))
            }
            let r = target.convert(target.bounds, to: window)
            el["box"] = .object(unitBox(r, bounds))
            if EaMarks.repeatable.contains(target) || target is UIStepper { el["repeatable"] = true }
            el["interactive"] = .bool(isElement(target))
            let (rx, ry) = rel(r)
            let doc = document(from: hit, in: window, at: p)
            return EaTarget(element: el, x: x, y: y, relX: rx, relY: ry, captured: true, view: doc?.view, docY: doc?.docY)
        }

        /// The scroll axis a container declares: a table is vertical; a flow or compositional layout tells its own.
        static func declaredAxis(_ s: UIScrollView) -> EaDocGeometry.Axis {
            if s is UITableView { return .vertical }
            if let cv = s as? UICollectionView {
                if let flow = cv.collectionViewLayout as? UICollectionViewFlowLayout { return flow.scrollDirection == .vertical ? .vertical : .horizontal }
                if let comp = cv.collectionViewLayout as? UICollectionViewCompositionalLayout {
                    return comp.configuration.scrollDirection == .vertical ? .vertical : .horizontal
                }
            }
            return .unknown
        }

        /// True when [s] is a vertical document (r2-contract v0.13); a horizontal carousel or a text view is not.
        static func isVerticalDocument(_ s: UIScrollView) -> Bool {
            let inset = s.adjustedContentInset
            return EaDocGeometry.isVertical(
                scrollEnabled: s.isScrollEnabled, textView: s is UITextView, declared: declaredAxis(s),
                bounceVertical: s.alwaysBounceVertical,
                contentW: Double(s.contentSize.width + inset.left + inset.right),
                contentH: Double(s.contentSize.height + inset.top + inset.bottom),
                boundsW: Double(s.bounds.width), boundsH: Double(s.bounds.height))
        }

        /// The document frame of a touch at [p] (window points): the nearest vertical scroll container among [v] and
        /// its ancestors, as the window `view` with `scrollY`/`docH` and the touch's `docY`. Nil on fixed chrome
        /// (no such container). Geometry only: no text, no key.
        static func document(from v: UIView, in window: UIWindow, at p: CGPoint) -> (view: JSONObject, docY: Double)? {
            var cur: UIView? = v
            while let c = cur, !(c is UIWindow) {
                if let s = c as? UIScrollView, isVerticalDocument(s) {
                    let inset = s.adjustedContentInset
                    let frame = s.convert(s.bounds, to: window)
                    guard let t = EaDocGeometry.tap(
                        windowH: Double(window.bounds.height), containerTop: Double(frame.minY), containerH: Double(s.bounds.height),
                        content: Double(s.contentSize.height + inset.top + inset.bottom), offset: Double(s.contentOffset.y + inset.top),
                        touchY: Double(p.y))
                    else { return nil }
                    var view = SessionExperienceHost.viewJSON(
                        width: Double(window.bounds.width), height: Double(window.bounds.height), scale: Double(window.screen.scale))
                    view["scrollY"] = .int(t.scrollY)
                    view["docH"] = .int(t.docH)
                    return (view, t.docY)
                }
                cur = c.superview
            }
            return nil
        }

        /// The scroll view under [p] that can scroll along the drag axis.
        static func scrollable(in window: UIWindow, at p: CGPoint, vertical: Bool) -> UIScrollView? {
            var cur: UIView? = window.hitTest(p, with: nil)
            while let c = cur {
                if let s = c as? UIScrollView, !(s is UITextView), s.isScrollEnabled {
                    let inset = s.adjustedContentInset
                    if vertical, s.contentSize.height + inset.top + inset.bottom > s.bounds.height + 1 { return s }
                    if !vertical, s.contentSize.width + inset.left + inset.right > s.bounds.width + 1 { return s }
                }
                cur = c.superview
            }
            return nil
        }

        /// How far down (or across) the content the bottom (right) edge of the viewport is, 0...1.
        static func depth(_ s: UIScrollView, vertical: Bool) -> Double {
            let inset = s.adjustedContentInset
            if vertical {
                let total = Double(s.contentSize.height + inset.top + inset.bottom)
                guard total > 0 else { return 1 }
                return min(max(Double(s.contentOffset.y + inset.top + s.bounds.height) / total, 0), 1)
            }
            let total = Double(s.contentSize.width + inset.left + inset.right)
            guard total > 0 else { return 1 }
            return min(max(Double(s.contentOffset.x + inset.left + s.bounds.width) / total, 0), 1)
        }

        // MARK: masking

        private static let maskedClassFragments = [
            "WKWebView", "MTKView", "AVPlayer", "SKView", "SCNView", "ARView", "PDFView", "GLKView",
            "UIRemoteKeyboard", "UIInputSetHost", "UIKeyboard", "UIDatePicker", "UIPickerView",
            "BackdropView", "GlassEffect", "BlurEffect",
        ]
        private static let maskedLayerFragments = ["AVPlayerLayer", "CAMetalLayer", "CAEAGLLayer", "AVSampleBufferDisplayLayer", "BackdropLayer", "GlassLayer"]

        /// SwiftUI content: the hosting view of a `UIHostingController` (or a
        /// SwiftUI `_UIHostingView`). UIKit's own `…FloatingBarHostingView`
        /// (iOS 26+ bars, full-window) is not SwiftUI content.
        static func isSwiftUIHosting(_ v: UIView) -> Bool {
            let name = NSStringFromClass(type(of: v))
            if isSystemBarContainer(name) { return false }
            if name.contains("_UIHostingView") || (name.contains("SwiftUI") && name.contains("HostingView")) { return true }
            if let vc = v.next as? UIViewController, vc.view === v {
                return NSStringFromClass(type(of: vc)).contains("UIHostingController")
            }
            return false
        }

        /// UIKit chrome that spans the window or a bar (never masked as a whole; its text and drawn parts are).
        static func isSystemBarContainer(_ name: String) -> Bool {
            name.contains("FloatingBar") || name.contains("FloatingTabBar")
        }

        private static func isChromeContainer(_ v: UIView) -> Bool {
            v is UIWindow || v is UINavigationBar || v is UITabBar || v is UIToolbar
                || isSystemBarContainer(NSStringFromClass(type(of: v)))
        }

        private static var drawOverride: [ObjectIdentifier: Bool] = [:]
        private static var layerDrawOverride: [ObjectIdentifier: Bool] = [:]
        private static let baseViewDraw = class_getMethodImplementation(UIView.self, #selector(UIView.draw(_:)))
        private static let baseLayerDraw = class_getMethodImplementation(CALayer.self, #selector(CALayer.draw(in:)))

        /// The view's class (app or framework) draws its own content in `draw(_:)`: text, charts, card art.
        static func overridesDraw(_ v: UIView) -> Bool {
            let id = ObjectIdentifier(type(of: v))
            if let known = drawOverride[id] { return known }
            let own = class_getMethodImplementation(type(of: v), #selector(UIView.draw(_:))) != baseViewDraw
            drawOverride[id] = own
            return own
        }

        private static func layerDraws(_ l: CALayer) -> Bool {
            let id = ObjectIdentifier(type(of: l))
            if let known = layerDrawOverride[id] { return known }
            let own = class_getMethodImplementation(type(of: l), #selector(CALayer.draw(in:))) != baseLayerDraw
            layerDrawOverride[id] = own
            return own
        }

        /// A layer that paints content of its own a mask can't reason about:
        /// bitmap contents, text, a vector path (glyph outlines, SVG/Lottie-style
        /// art), replicated or emitted copies, custom drawing, or a compositing
        /// filter a recorded frame can't reproduce.
        static func layerIsContent(_ l: CALayer) -> Bool {
            if l.contents != nil || l is CATextLayer || l is CAReplicatorLayer || l is CAEmitterLayer || layerDraws(l) { return true }
            if let shape = l as? CAShapeLayer, let path = shape.path, !path.isEmpty { return true }
            // A compositing filter (e.g. the destination-out cut-out of the iOS 26+ selected-tab lens) can't be
            // reproduced by an off-screen render, which would paint it as a solid block: mask it as a box (EA-17 N-7).
            if l.compositingFilter != nil { return true }
            return false
        }

        /// A free-standing layer (not a subview's) that carries content a
        /// mask can't reason about: bitmap contents, text, media or custom drawing.
        private static func layerCarriesContent(_ l: CALayer, depth: Int) -> Bool {
            if l.delegate is UIView { return false }  // a subview's layer: inspected as a view
            if layerIsContent(l) { return true }
            if maskedLayerFragments.contains(where: { NSStringFromClass(type(of: l)).contains($0) }) { return true }
            if depth >= 4 { return (l.sublayers?.isEmpty == false) }
            return (l.sublayers ?? []).contains { layerCarriesContent($0, depth: depth + 1) }
        }

        /// Whether [v] is painted over as a whole (and its subtree skipped).
        /// Fail closed (D3): besides known text, input, image, web and media
        /// views, any view that draws its own content (a `draw(_:)`
        /// override, bitmap layer contents, text or custom layers) is masked,
        /// whatever its class, so custom-drawn text is never recorded. Plain
        /// containers and backgrounds stay visible; UIKit bar chrome is
        /// never masked as a whole (its labels and drawn parts are).
        static func masksWhole(_ v: UIView, maskAllText: Bool) -> Bool {
            if EaMarks.masked.contains(v) || v is EaMarkerView && (v as! EaMarkerView).kind == .mask { return true }
            if isTextInput(v) || v is UIImageView || v is UIVisualEffectView { return true }
            if let t = v as? UITextInputTraits, t.isSecureTextEntry == true { return true }
            if maskAllText && v is UILabel { return true }
            if isSwiftUIHosting(v) { return true }
            let name = NSStringFromClass(type(of: v))
            if maskedClassFragments.contains(where: { name.contains($0) }) { return true }
            let layerName = NSStringFromClass(type(of: v.layer))
            if maskedLayerFragments.contains(where: { layerName.contains($0) }) { return true }
            if isChromeContainer(v) { return false }
            if overridesDraw(v) || layerIsContent(v.layer) { return true }
            return (v.layer.sublayers ?? []).contains { layerCarriesContent($0, depth: 0) }
        }

        /// A presented dialog can sample content anywhere behind it. Reject
        /// the whole frame, including the presenting and dismissing phases.
        private static func stableControllers(_ root: UIViewController?) -> Bool {
            guard let root else { return true }
            var pending = [root]
            var seen = Set<ObjectIdentifier>()
            while let vc = pending.popLast() {
                guard seen.insert(ObjectIdentifier(vc)).inserted else { continue }
                guard seen.count <= 512, !(vc is UIAlertController), !vc.isBeingPresented,
                      !vc.isBeingDismissed, vc.transitionCoordinator == nil else { return false }
                if let dialog = vc.presentedViewController { pending.append(dialog) }
                pending.append(contentsOf: vc.children)
            }
            return true
        }

        private static func moving(_ layer: CALayer) -> Bool {
            for key in layer.animationKeys() ?? [] {
                guard let animation = layer.animation(forKey: key) as? CAPropertyAnimation,
                      let path = animation.keyPath else { return true }
                if ["position", "bounds", "transform", "sublayerTransform", "anchorPoint", "frame"].contains(
                    where: { path == $0 || path.hasPrefix($0 + ".") }
                ) { return true }
            }
            return false
        }

        /// Collect model-space masks, including children extending beyond an
        /// unclipped masked container. Reject any uncertain geometry.
        static func maskRects(
            _ v: UIView, window: UIWindow, maskAllText: Bool, out: inout [CGRect],
            budget: inout Int, inherited: Bool = false, depth: Int = 0
        ) -> Bool {
            budget -= 1
            guard budget >= 0, depth < 256 else { return false }
            if v.isHidden || v.alpha <= 0 { return true }
            // The selected-tab lens on iOS 26 continuously animates a
            // destination-out layer, even on a static screen. Cover the
            // entire tab bar and all its descendants in model coordinates.
            // An animation of the bar itself or a screen still drops the frame.
            if moving(v.layer) {
                guard inherited, v.layer.compositingFilter != nil else { return false }
            }
            if let scroll = v as? UIScrollView, scroll.isDragging || scroll.isDecelerating { return false }
            if let controller = v.next as? UIViewController, controller is UIAlertController { return false }
            let masked = inherited || v is UITabBar || masksWhole(v, maskAllText: maskAllText)
            if masked {
                let r = v.convert(v.bounds, to: window)
                guard r.minX.isFinite, r.minY.isFinite, r.maxX.isFinite, r.maxY.isFinite else { return false }
                out.append(r)
                if v.clipsToBounds { return true }
            }
            for sub in v.subviews {
                guard maskRects(sub, window: window, maskAllText: maskAllText, out: &out, budget: &budget,
                                inherited: masked, depth: depth + 1) else { return false }
            }
            return true
        }

        /// Pixel width of recorded frames.
        static let maxFrameWidth: CGFloat = 480

        /// Renders [window] downscaled with the masks painted in the same
        /// context before anything is encoded; nil when the masks can't be
        /// determined or nothing was drawn (fail closed).
        static func renderMasked(_ window: UIWindow, maskAllText: Bool) -> CGImage? {
            let bounds = window.bounds
            guard bounds.width >= 1, bounds.height >= 1, bounds.width.isFinite, bounds.height.isFinite,
                  stableControllers(window.rootViewController) else { return nil }
            var rects: [CGRect] = []
            var budget = 20_000
            guard maskRects(window, window: window, maskAllText: maskAllText, out: &rects, budget: &budget) else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = min(window.screen.scale, maxFrameWidth / bounds.width)
            format.opaque = true
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { ctx in
                UIColor.white.setFill()
                ctx.fill(bounds)
                // drawHierarchy snapshots the last composited screen. A glass
                // surface can contain a copy of content behind it, and a moving
                // screen may be one frame behind the masks. Render only the
                // same model layer tree used for the geometry above.
                window.layer.render(in: ctx.cgContext)
                EaFrameImage.paintMasks(rects, in: ctx.cgContext)
            }
            return image.cgImage
        }
    }

    // MARK: - Touches

    /// A passive observer on each app window: it sees every touch, never
    /// recognizes, never delays or cancels touches and never blocks another
    /// recognizer. No `BugCapsuleWindow` subclass or swizzling needed.
    final class EaTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
        weak var tracker: EaTouchTracker?

        init(tracker: EaTouchTracker) {
            self.tracker = tracker
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            requiresExclusiveTouchType = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            tracker?.began(touches, in: view as? UIWindow)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            tracker?.moved(touches, in: view as? UIWindow)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            tracker?.ended(touches, in: view as? UIWindow)
            finishIfDone(event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            tracker?.cancelled()
            state = .failed
        }

        private func finishIfDone(_ event: UIEvent) {
            let open = (event.allTouches ?? []).contains { $0.phase != .ended && $0.phase != .cancelled }
            if !open { state = .failed }
        }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }

    /// Touches → logical gestures → events. Elements and scroll views are
    /// resolved here (views are main-thread only); engine work goes to the
    /// EA queue. A scroll is reported once it settles.
    @MainActor
    final class EaTouchTracker {
        weak var controller: ExperienceController?
        private let classifier = EaGestureClassifier()
        private var ids: [ObjectIdentifier: Int] = [:]
        private var nextId = 1
        private var settle: DispatchWorkItem?
        private var maxDepth = 0.0
        private var depthVisit: String?

        init(controller: ExperienceController?) { self.controller = controller }

        private func id(_ t: UITouch) -> Int {
            let k = ObjectIdentifier(t)
            if let id = ids[k] { return id }
            let id = nextId
            nextId += 1
            ids[k] = id
            return id
        }

        private var active: Bool { controller?.capturing == true }

        func began(_ touches: Set<UITouch>, in window: UIWindow?) {
            guard let window, active else { return }
            for t in touches {
                let p = t.location(in: window)
                classifier.down(id(t), x: Double(p.x), y: Double(p.y), t: Int(t.timestamp * 1000))
            }
        }

        func moved(_ touches: Set<UITouch>, in window: UIWindow?) {
            guard let window else { return }
            for t in touches {
                let p = t.location(in: window)
                classifier.move(id(t), x: Double(p.x), y: Double(p.y))
            }
        }

        func ended(_ touches: Set<UITouch>, in window: UIWindow?) {
            guard let window else { return }
            for t in touches {
                let p = t.location(in: window)
                let gestures = classifier.up(id(t), x: Double(p.x), y: Double(p.y), t: Int(t.timestamp * 1000))
                ids[ObjectIdentifier(t)] = nil
                if active { for g in gestures { handle(g, window: window) } }
            }
        }

        func cancelled() {
            classifier.cancel()
            ids.removeAll()
        }

        /// Handles one classified gesture (also used by tests).
        func handle(_ g: EaGesture, window: UIWindow) {
            guard let c = controller, let e = c.engine else { return }
            // r2-contract v0.13: a rotation or direction change is in this event's layout, not after the next tick.
            ExperienceUIKit.refreshLayout(c.host, window: window)
            let (m, w) = c.now()
            let withLabel = e.effective?.elementText == true
            let host = c.host
            switch g {
            case .tap, .doubleTap, .longPress:
                let (x, y) = g.point
                guard var target = EaViewInspector.element(in: window, at: CGPoint(x: x, y: y), label: withLabel) else { return }
                target.layout = ExperienceUIKit.layout(of: window)
                let type: String
                var props: JSONObject?
                switch g {
                case .tap: type = "ui.tap"
                case .doubleTap: type = "ui.double_tap"
                case .longPress(_, _, _, let d):
                    type = "ui.long_press"
                    props = ["durationMs": .int(d)]
                default: return
                }
                let p = props
                c.post(droppable: true) { $0.interaction(type, target: target, props: p, mono: m, wall: w) }
            case .drag(let x, let y, _, let dx, let dy, let duration):
                let vertical = abs(dy) >= abs(dx)
                if let s = EaViewInspector.scrollable(in: window, at: CGPoint(x: x, y: y), vertical: vertical) {
                    scheduleScroll(s, vertical: vertical, window: window, tries: 0)
                } else if duration <= EaGestureClassifier.swipeMaxMs {
                    let b = window.bounds
                    guard b.width > 0, b.height > 0 else { return }
                    let dist = vertical ? abs(dy) / Double(b.height) : abs(dx) / Double(b.width)
                    let dir = EaGesture.direction(dx: dx, dy: dy)
                    let nx = x / Double(b.width)
                    let ny = y / Double(b.height)
                    c.post(droppable: true) { $0.swipe(x: nx, y: ny, direction: dir, distance: dist, mono: m, wall: w) }
                }
            }
        }

        private func scheduleScroll(_ s: UIScrollView, vertical: Bool, window: UIWindow, tries: Int) {
            settle?.cancel()
            let item = DispatchWorkItem { [weak self, weak s, weak window] in
                MainActor.assumeIsolated {
                    guard let self, let s, let window else { return }
                    if (s.isDecelerating || s.isDragging) && tries < 12 {
                        self.scheduleScroll(s, vertical: vertical, window: window, tries: tries + 1)
                    } else {
                        self.reportScroll(s, vertical: vertical, window: window)
                    }
                }
            }
            settle = item
            DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 0 ? 0.5 : 0.25), execute: item)
        }

        private func reportScroll(_ s: UIScrollView, vertical: Bool, window: UIWindow) {
            settle = nil
            guard let c = controller else { return }
            let depth = EaViewInspector.depth(s, vertical: vertical)
            let visit = c.engine?.screen?.visitId
            if visit != depthVisit {
                depthVisit = visit
                maxDepth = 0
            }
            maxDepth = max(maxDepth, depth)
            ExperienceUIKit.refreshLayout(c.host, window: window)
            var view = SessionExperienceHost.viewJSON(
                width: Double(window.bounds.width), height: Double(window.bounds.height), scale: Double(window.screen.scale))
            if vertical {
                // r2-contract v0.13: the container's own frame (view.h = its height); docH only for vertical scrolls.
                let inset = s.adjustedContentInset
                if let f = EaDocGeometry.scroll(
                    containerH: Double(s.bounds.height), content: Double(s.contentSize.height + inset.top + inset.bottom),
                    offset: Double(s.contentOffset.y + inset.top))
                {
                    view["h"] = .int(f.h)
                    view["scrollY"] = .int(f.scrollY)
                    view["docH"] = .int(f.docH)
                }
            } else {
                view["scrollX"] = .int(max(Int(s.contentOffset.x + s.adjustedContentInset.left), 0))
            }
            let (m, w) = c.now()
            let d = maxDepth
            let v = view
            c.post(droppable: true) { $0.scroll(maxDepth: d, view: v, mono: m, wall: w) }
        }
    }

    // MARK: - Screens and installation

    /// The UIKit glue of one controller: a passive touch observer on each
    /// app window (keyboard windows excluded), the top view controller
    /// watcher (screens without any adoption), and the cached window size.
    @MainActor
    final class ExperienceUIKit {
        weak var controller: ExperienceController?
        let touches: EaTouchTracker
        private var observers: [UIWindow: EaTouchObserver] = [:]
        private var timer: Timer?
        private weak var lastTop: UIViewController?
        private var candidate: (vc: Weak<UIViewController>, since: Int, declared: Int)?
        private var tokens: [NSObjectProtocol] = []

        final class Weak<T: AnyObject> {
            weak var value: T?
            init(_ v: T) { value = v }
        }

        init(controller: ExperienceController) {
            self.controller = controller
            touches = EaTouchTracker(controller: controller)
        }

        static func appWindows() -> [UIWindow] {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).filter { w in
                let n = NSStringFromClass(type(of: w))
                return !n.contains("Keyboard") && !n.contains("TextEffects") && !n.contains("UIRemote")
            }
        }

        static func keyWindow() -> UIWindow? {
            let windows = appWindows()
            return windows.first { $0.isKeyWindow } ?? windows.first { !$0.isHidden }
        }

        func install() {
            attachObservers()
            let nc = NotificationCenter.default
            for name in [UIWindow.didBecomeKeyNotification, UIWindow.didBecomeVisibleNotification] {
                tokens.append(
                    nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.attachObservers() }
                    })
            }
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            t.tolerance = 0.1
            RunLoop.main.add(t, forMode: .common)
            timer = t
            tick()
        }

        func uninstall() {
            timer?.invalidate()
            timer = nil
            for t in tokens { NotificationCenter.default.removeObserver(t) }
            tokens = []
            for (w, o) in observers { w.removeGestureRecognizer(o) }
            observers = [:]
        }

        /// Adds the observer to windows that lack it (idempotent).
        func attachObservers() {
            guard let c = controller, c.options.autocaptureTaps || c.options.autocaptureGestures || c.options.autocaptureScroll
            else { return }
            for w in Self.appWindows() where observers[w] == nil {
                let o = EaTouchObserver(tracker: touches)
                w.addGestureRecognizer(o)
                observers[w] = o
            }
            for w in observers.keys where w.windowScene == nil {
                observers[w] = nil
            }
        }

        var observerCount: Int { observers.count }

        /// Window size, and the top view controller as a screen when nothing more specific named it.
        func tick() {
            guard let c = controller else { return }
            if let w = Self.keyWindow() { Self.refreshLayout(c.host, window: w) }
            guard c.options.autocaptureScreens, let top = Self.topViewController() else { return }
            let (m, _) = c.now()
            let declared = c.declaredCount
            if top === lastTop { return }
            if let cand = candidate, cand.vc.value === top {
                // Shown for half a second and no route was declared for it: its class names the screen.
                if m - cand.since >= 450 {
                    lastTop = top
                    candidate = nil
                    if cand.declared == declared, let name = Self.screenName(top) {
                        c.emitScreen(name, source: "navigation", action: nil)
                    }
                }
                return
            }
            candidate = (Weak(top), m, declared)
        }

        /// A route name, else the class name; nil for SwiftUI hosting controllers (they name screens with `.bugCapsuleRoute`).
        static func screenName(_ vc: UIViewController) -> String? {
            if let named = vc as? BugCapsuleRouteNaming { return named.bugCapsuleRoute }
            let n = NSStringFromClass(type(of: vc))
            if n.contains("HostingController") || vc is UIAlertController { return nil }
            return String(describing: type(of: vc))
        }

        /// The layout direction of what [window] shows: the effective direction of its top view controller's view
        /// (a `semanticContentAttribute` or trait override there counts), else of the window. One value per screen,
        /// so a forced-LTR field inside an RTL screen never splits the screen's layout.
        static func layoutDirection(of window: UIWindow) -> String {
            let v = topViewController(from: window.rootViewController)?.viewIfLoaded ?? window
            return v.effectiveUserInterfaceLayoutDirection == .rightToLeft ? "rtl" : "ltr"
        }

        /// The window in points (as the host view rounds it) and its direction.
        static func layout(of window: UIWindow) -> EaLayout {
            EaLayout(
                w: min(max(Int(window.bounds.width.rounded()), 1), 20000), h: min(max(Int(window.bounds.height.rounded()), 1), 20000),
                direction: layoutDirection(of: window))
        }

        /// Window size, orientation and direction into the host, read now.
        static func refreshLayout(_ host: SessionExperienceHost, window: UIWindow) {
            host.setLayout(
                width: Double(window.bounds.width), height: Double(window.bounds.height), scale: Double(window.screen.scale),
                direction: layoutDirection(of: window))
        }

        static func topViewController() -> UIViewController? { topViewController(from: keyWindow()?.rootViewController) }

        static func topViewController(from root: UIViewController?) -> UIViewController? {
            var vc = root
            var guardCount = 0
            while let cur = vc, guardCount < 32 {
                guardCount += 1
                if let p = cur.presentedViewController, !p.isBeingDismissed, !(p is UIAlertController) {
                    vc = p
                } else if let nav = cur as? UINavigationController, let top = nav.topViewController {
                    vc = top
                } else if let tab = cur as? UITabBarController, let sel = tab.selectedViewController {
                    vc = sel
                } else if let split = cur as? UISplitViewController, let last = split.viewControllers.last, last !== cur {
                    vc = last
                } else if let page = cur as? UIPageViewController, let first = page.viewControllers?.first {
                    vc = first
                } else {
                    return cur
                }
            }
            return vc
        }
    }

    // MARK: - Frames

    /// Visual session recording on iOS: masked JPEG frames of the key window
    /// at most `fps` per second, only when the masked frame changed (a
    /// 24×24 fingerprint; a key frame at every new screen visit and at least
    /// every 60 s). Each frame is drawn downscaled on the main thread and
    /// the mask regions are painted into the same context right away; only
    /// then is it handed to the JPEG encoder on the EA queue: unmasked
    /// pixels are never encoded or stored. Any doubt about the masks drops
    /// the frame (fail closed). The keyboard and other windows are never
    /// captured.
    final class EaFrameRecorder: EaRecorder, @unchecked Sendable {
        private let host: EaRecorderHost
        private let scheduler: EaScheduler
        private let clock: EaClock
        private let lock = NSLock()
        private var running = false
        private var sink: EaFrameSink?
        // Main thread only.
        nonisolated(unsafe) private var timer: Timer?
        nonisolated(unsafe) private var forceKey = true
        nonisolated(unsafe) private var lastHash: Int?
        nonisolated(unsafe) private var lastKeyMono = 0
        nonisolated(unsafe) private(set) var captured = 0
        nonisolated(unsafe) private(set) var skippedUnchanged = 0
        nonisolated(unsafe) private(set) var droppedUnsafe = 0

        init(host: EaRecorderHost, scheduler: EaScheduler, clock: EaClock) {
            self.host = host
            self.scheduler = scheduler
            self.clock = clock
        }

        private var intervalMs: Int { Int(1000 / min(max(host.fps, 0.2), 2)) }

        func start(live: Bool) {
            let s = EaFrameSink(host: host, live: live)
            lock.locked {
                running = true
                sink = s
            }
            DispatchQueue.main.async { [self] in installTimer() }
        }

        @MainActor
        private func installTimer() {
            guard lock.locked({ running }) else { return }
            forceKey = true
            let interval: TimeInterval = Double(intervalMs) / 1000.0
            let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.tick() }
            }
            t.tolerance = 0.05
            RunLoop.main.add(t, forMode: .common)
            timer = t
            tick()
        }

        func promote() {
            guard let s = lock.locked({ sink }) else { return }
            scheduler.post { s.promote() }
        }

        func newVisit() {
            DispatchQueue.main.async { [self] in forceKey = true }
            guard let s = lock.locked({ sink }) else { return }
            scheduler.post { s.close() }
        }

        func checkpoint() {
            guard let s = lock.locked({ sink }) else { return }
            scheduler.post { s.close() }
        }

        func stop() {
            let s: EaFrameSink? = lock.locked {
                running = false
                return sink
            }
            DispatchQueue.main.async { [self] in
                timer?.invalidate()
                timer = nil
            }
            if let s {
                scheduler.post {
                    s.close()
                    s.discard()
                }
            }
        }

        var isRunning: Bool { lock.locked { running } }

        /// Main thread: renders, masks and hands one frame to the encoder.
        @MainActor
        @discardableResult
        func tick() -> Bool {
            guard isRunning, let sink = lock.locked({ sink }) else { return false }
            guard UIApplication.shared.applicationState == .active, let window = ExperienceUIKit.keyWindow() else { return false }
            let mono = clock.mono()
            let key = forceKey || mono - lastKeyMono >= 60_000
            guard let image = EaViewInspector.renderMasked(window, maskAllText: host.maskAllText) else {
                droppedUnsafe += 1
                return false
            }
            let hash = EaFrameImage.fingerprint(image)
            if !key && hash == lastHash {
                skippedUnchanged += 1
                return false
            }
            lastHash = hash
            if key {
                forceKey = false
                lastKeyMono = mono
            }
            captured += 1
            let t = host.t(mono)
            scheduler.post { [self] in
                if !sink.add(image, t: t) { lock.locked { running = false } }
            }
            return true
        }
    }
#endif
