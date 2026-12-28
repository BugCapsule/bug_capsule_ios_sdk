#if canImport(UIKit)
    import CoreText
    import SwiftUI
    import UIKit
    import WebKit
    import XCTest

    @testable import BugCapsule

    /// UIKit / SwiftUI glue of Experience Analytics; runs on the iOS
    /// simulator (`xcodebuild test -scheme BugCapsule-Package -destination ...`).
    /// Synthetic data only.
    @MainActor
    final class ExperienceUIKitTests: XCTestCase {
        override func setUp() async throws {
            await BugCapsule.resetForTesting()
            EaMarks.reset()
        }

        override func tearDown() async throws {
            for s in servers { s.stop() }
            servers = []
            BugCapsuleExperience.testOverrides = nil
            await BugCapsule.resetForTesting()
        }

        private func window(_ build: (UIView) -> Void) -> UIWindow {
            let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let root = UIViewController()
            root.view.backgroundColor = .white
            w.rootViewController = root
            w.isHidden = false
            build(root.view)
            w.layoutIfNeeded()
            return w
        }

        private func center(_ v: UIView, in w: UIWindow) -> CGPoint {
            v.convert(CGPoint(x: v.bounds.midX, y: v.bounds.midY), to: w)
        }

        // MARK: elements

        func testElementKeyComesFromIdentifierNeverFromText() throws {
            let pay = UIButton(type: .system)
            pay.frame = CGRect(x: 20, y: 700, width: 350, height: 50)
            pay.setTitle("Pay \(Canaries.card)", for: .normal)
            pay.accessibilityIdentifier = "checkout.pay"
            let w = window { $0.addSubview(pay) }
            let t = try XCTUnwrap(inspect(w, center(pay, in: w), label: false))
            XCTAssertEqual(t.element["key"]?.stringValue, "id/checkout.pay")
            XCTAssertEqual(t.element["tag"]?.stringValue, "UIButton")
            XCTAssertEqual(t.element["role"]?.stringValue, "button")
            XCTAssertNil(t.element["label"])
            XCTAssertEqual(t.x, 0.5, accuracy: 0.01)
            XCTAssertEqual(t.relX ?? -1, 0.5, accuracy: 0.02)
            Canaries.assertAbsent(JSON.encode(.object(t.element)), "element")
        }

        func testLabelOnlyWhenAllowedAndNeverForInputs() throws {
            let buy = UIButton(type: .system)
            buy.frame = CGRect(x: 20, y: 100, width: 200, height: 44)
            buy.setTitle("Buy now", for: .normal)
            let pin = UITextField(frame: CGRect(x: 20, y: 200, width: 200, height: 44))
            pin.isSecureTextEntry = true
            pin.accessibilityLabel = Canaries.password
            pin.text = Canaries.otp
            let w = window {
                $0.addSubview(buy)
                $0.addSubview(pin)
            }
            let b = try XCTUnwrap(inspect(w, center(buy, in: w), label: true))
            XCTAssertEqual(b.element["label"]?.stringValue, "Buy now")
            let p = try XCTUnwrap(inspect(w, center(pin, in: w), label: true))
            XCTAssertEqual(p.element["role"]?.stringValue, "textbox")
            XCTAssertNil(p.element["label"])
            Canaries.assertAbsent(JSON.encode(.object(p.element)), "secure field element")
        }

        /// The inspector's capture, normalized as the Experience queue does (D68 c).
        private func inspect(_ w: UIWindow, _ p: CGPoint, label: Bool) -> EaTarget? {
            guard var t = EaViewInspector.element(in: w, at: p, label: label) else { return nil }
            guard let el = EaNormalize.capturedElement(t.element, scrub: { $0 }, budget: nil) else { return nil }
            t.element = el
            return t
        }

        /// D68 c: the main thread only captures. The tap keeps the raw key, class and label (cut to 1,025 units); no
        /// rule runs there. Normalized on the queue, a key or label past the budget is dropped and counted.
        func testTapInspectorOnlyCapturesOnTheMainThread() throws {
            let buy = UIButton(type: .system)
            buy.frame = CGRect(x: 20, y: 100, width: 200, height: 44)
            buy.setTitle("  Pay password=qaRawLabel1 " + String(repeating: "x", count: 2000), for: .normal)
            buy.accessibilityIdentifier = "pay/" + String(repeating: "\u{200B}", count: 3000) + "x"
            let w = window { $0.addSubview(buy) }
            final class Count: @unchecked Sendable { var n = 0 }
            let normalized = Count()
            EaNormalize.normalizeObserver = { _ in normalized.n += 1 }
            defer { EaNormalize.normalizeObserver = nil }
            var best = Double.infinity
            var captured: EaTarget?
            for _ in 0..<3 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                captured = EaViewInspector.element(in: w, at: center(buy, in: w), label: true)
                best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
            EaNormalize.normalizeObserver = nil
            XCTAssertEqual(normalized.n, 0)
            print(String(format: "D68 c main-thread tap capture: %.3f ms (2,000-unit label, 3,000 ZWSP identifier)", best))
            let raw = try XCTUnwrap(captured)
            XCTAssertTrue(raw.captured)
            XCTAssertEqual(raw.element["key"]?.stringValue?.utf16.count, EaNormalize.captureUnits)
            XCTAssertEqual(raw.element["rawLabel"]?.stringValue?.utf16.count, EaNormalize.captureUnits)
            XCTAssertTrue(raw.element["rawLabel"]?.stringValue?.hasPrefix("Pay password=qaRawLabel1") == true)
            XCTAssertEqual(raw.element["rawTag"]?.stringValue, "UIButton")
            XCTAssertNil(raw.element["label"])
            let el = try XCTUnwrap(EaNormalize.capturedElement(raw.element, scrub: { $0 }, budget: nil))
            XCTAssertNil(el["rawLabel"])
            XCTAssertNil(el["rawTag"])
            XCTAssertEqual(el["tag"]?.stringValue, "UIButton")
            XCTAssertEqual(el["label"]?.stringValue, "[REDACTED]")
            XCTAssertFalse(JSON.encode(.object(el)).contains("qaRawLabel1"))
            func clock(_ stepMs: Double) -> () -> UInt64 {
                final class Box: @unchecked Sendable { var t: UInt64 = 1_000_000_000; var reads = 0 }
                let b = Box()
                return {
                    b.reads += 1
                    if b.reads > 1 { b.t += UInt64(stepMs * 1e6) }
                    return b.t
                }
            }
            let spent = EaScrubBudget(ms: EaScrubBudget.queueMs, now: clock(300))
            XCTAssertNil(EaNormalize.capturedElement(raw.element, scrub: { $0 }, budget: spent))
            XCTAssertEqual(spent.dropped, 1)
            let late = EaScrubBudget(ms: EaScrubBudget.queueMs, now: clock(150))
            let t = try XCTUnwrap(EaNormalize.capturedElement(raw.element, scrub: { $0 }, budget: late))
            XCTAssertNil(t["label"])
            XCTAssertNotNil(t["key"])
            XCTAssertEqual(late.dropped, 1)
        }

        final class PrimaryButton: UIControl {}

        func testStructuralKeyUsesFrameworkClassesNotAppNames() throws {
            let list = UIView(frame: CGRect(x: 0, y: 100, width: 390, height: 400))
            list.accessibilityIdentifier = "cart.list"
            let a = PrimaryButton(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
            let b = PrimaryButton(frame: CGRect(x: 0, y: 100, width: 390, height: 100))
            list.addSubview(a)
            list.addSubview(b)
            let w = window { $0.addSubview(list) }
            let t = try XCTUnwrap(inspect(w, center(b, in: w), label: false))
            XCTAssertEqual(t.element["key"]?.stringValue, "id/cart.list>UIControl[1]")
            XCTAssertFalse(JSON.encode(.object(t.element)).contains("PrimaryButton"))
        }

        func testTapOnLabelResolvesTheTappableAncestor() throws {
            let row = UIView(frame: CGRect(x: 0, y: 300, width: 390, height: 60))
            row.accessibilityIdentifier = "settings.row"
            row.addGestureRecognizer(UITapGestureRecognizer())
            let label = UILabel(frame: CGRect(x: 16, y: 10, width: 200, height: 40))
            label.text = Canaries.secret
            row.addSubview(label)
            let w = window { $0.addSubview(row) }
            let t = try XCTUnwrap(inspect(w, center(label, in: w), label: true))
            XCTAssertEqual(t.element["key"]?.stringValue, "id/settings.row")
            Canaries.assertAbsent(JSON.encode(.object(t.element)), "row element")
        }

        func testSwiftUIElementMarkers() throws {
            let host = UIHostingController(
                rootView: VStack {
                    Button("Pay") {}.frame(width: 200, height: 60).bugCapsuleElement("checkout.pay")
                    Stepper("Qty", value: .constant(1)).frame(width: 200, height: 60).bugCapsuleRepeatable("cart.qty")
                })
            let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            w.rootViewController = host
            w.isHidden = false
            w.layoutIfNeeded()
            host.view.layoutIfNeeded()
            let markers = EaMarks.markers.allObjects.filter { $0.window === w }
            XCTAssertEqual(markers.count, 2)
            let pay = try XCTUnwrap(markers.first { $0.kind == .element("checkout.pay") })
            let t = try XCTUnwrap(inspect(w, center(pay, in: w), label: true))
            XCTAssertEqual(t.element["key"]?.stringValue, "id/checkout.pay")
            XCTAssertNil(t.element["label"])
            let qty = try XCTUnwrap(markers.first { $0.kind == .repeatable("cart.qty") })
            let q = try XCTUnwrap(inspect(w, center(qty, in: w), label: false))
            XCTAssertEqual(q.element["repeatable"]?.boolValue, true)
        }

        // MARK: masking

        private func pixel(_ img: CGImage, at p: CGPoint, scale: CGFloat) -> (Int, Int, Int) {
            let (w, _, px) = TestImages.pixels(img)
            let x = Int(p.x * scale)
            let y = Int(p.y * scale)
            let i = (y * w + x) * 4  // bitmap rows are top-down, like UIKit points
            return (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
        }

        private func isMaskGray(_ c: (Int, Int, Int)) -> Bool {
            abs(c.0 - 0x9e) <= 3 && abs(c.1 - 0x9e) <= 3 && abs(c.2 - 0x9e) <= 3
        }

        func testNativeAlertRefusesFrameEvenWhenContentBehindItIsVisible() {
            let dialog = UIAlertController(title: "Test", message: Canaries.secret, preferredStyle: .alert)
            let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            w.rootViewController = dialog
            XCTAssertNil(EaViewInspector.renderMasked(w, maskAllText: false))
        }

        func testBlurAndOverflowingMaskedContentHaveNoColoredFringe() throws {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
            blur.frame = CGRect(x: 10.6, y: 60.4, width: 320.2, height: 65.8)
            blur.contentView.backgroundColor = .red
            let parent = UIView(frame: CGRect(x: 60.4, y: 300.3, width: 17.1, height: 20.4))
            let secret = UIView(frame: CGRect(x: -35.5, y: 20.4, width: 200.3, height: 40.2))
            secret.backgroundColor = .red
            parent.addSubview(secret)
            BugCapsuleExperience.mask(parent)
            let w = window { v in
                v.addSubview(blur)
                v.addSubview(parent)
            }
            let image = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: false))
            let scale = CGFloat(image.width) / w.bounds.width
            for v in [blur, secret] {
                XCTAssertTrue(isMaskGray(pixel(image, at: center(v, in: w), scale: scale)))
            }
            let (_, _, px) = TestImages.pixels(image)
            let red = stride(from: 0, to: px.count, by: 4).contains { Int(px[$0]) > Int(px[$0 + 1]) + 4 }
            XCTAssertFalse(red)
        }

        func testMovingScreenDropsFrameUntilTransitionEnds() throws {
            let screen = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let image = UIImageView(frame: CGRect(x: 21.2, y: 78.8, width: 200.5, height: 80.1))
            image.backgroundColor = .red
            screen.addSubview(image)
            let w = window { $0.addSubview(screen) }
            let slide = CABasicAnimation(keyPath: "position.x")
            slide.fromValue = 0
            slide.toValue = 200
            slide.duration = 30
            screen.layer.add(slide, forKey: "screenSlide")
            XCTAssertNil(EaViewInspector.renderMasked(w, maskAllText: true))
            screen.layer.removeAnimation(forKey: "screenSlide")
            let final = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: true))
            XCTAssertTrue(isMaskGray(pixel(final, at: center(image, in: w), scale: CGFloat(final.width) / w.bounds.width)))
        }

        func testRecordedFrameMasksTextInputsImagesWebAndMarkedViews() throws {
            func red(_ v: UIView) -> UIView {
                v.backgroundColor = .red
                return v
            }
            let label = red(UILabel(frame: CGRect(x: 10, y: 60, width: 300, height: 40)))
            (label as! UILabel).text = Canaries.secret
            let field = red(UITextField(frame: CGRect(x: 10, y: 120, width: 300, height: 40)))
            (field as! UITextField).text = Canaries.card
            let secure = red(UITextField(frame: CGRect(x: 10, y: 180, width: 300, height: 40)))
            (secure as! UITextField).isSecureTextEntry = true
            (secure as! UITextField).text = Canaries.password
            let image = red(UIImageView(frame: CGRect(x: 10, y: 240, width: 100, height: 100)))
            let web = WKWebView(frame: CGRect(x: 10, y: 360, width: 300, height: 100))
            let marked = red(UIView(frame: CGRect(x: 10, y: 480, width: 300, height: 60)))
            BugCapsuleExperience.mask(marked)
            let plain = red(UIView(frame: CGRect(x: 10, y: 560, width: 300, height: 60)))
            let w = window { v in
                for x in [label, field, secure, image, web, marked, plain] { v.addSubview(x) }
            }
            let img = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: true))
            XCTAssertLessThanOrEqual(img.width, 480)
            let scale = CGFloat(img.width) / w.bounds.width
            for v in [label, field, secure, image, web, marked] {
                XCTAssertTrue(isMaskGray(pixel(img, at: center(v, in: w), scale: scale)), "\(type(of: v)) is masked")
            }
            let p = pixel(img, at: center(plain, in: w), scale: scale)
            XCTAssertGreaterThan(p.0, 200)
            XCTAssertLessThan(p.1, 60, "unmasked app chrome stays visible")

            // A real chunk from this frame for the backend contract check.
            let host = SinkHost()
            let sink = EaFrameSink(host: host, live: true)
            XCTAssertTrue(sink.add(img, t: 0))
            sink.close()
            let text = String(decoding: try Gzip.decompress(host.stored[0], maxBytes: 4 << 20), as: UTF8.self)
            Canaries.assertAbsent(text, "UIKit chunk")
            ContractFixtures.write("chunk-ios-uikit-0.json", text)
        }

        /// Share of pixels in [r] (points) that are dark (drawn text), i.e. neither mask gray nor light chrome.
        private func darkShare(_ img: CGImage, _ r: CGRect, scale: CGFloat) -> Double {
            let (w, h, px) = TestImages.pixels(img)
            var n = 0
            var dark = 0
            let x0 = max(0, Int(r.minX * scale)), x1 = min(w - 1, Int(r.maxX * scale))
            let y0 = max(0, Int(r.minY * scale)), y1 = min(h - 1, Int(r.maxY * scale))
            guard x1 > x0, y1 > y0 else { return 0 }
            for y in y0...y1 {
                for x in x0...x1 {
                    let i = (y * w + x) * 4
                    n += 1
                    if Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) < 3 * 90 { dark += 1 }
                }
            }
            return Double(dark) / Double(max(n, 1))
        }

        /// EA-15 I-2: text a custom view draws itself (no UILabel, no CATextLayer) is masked.
        func testCustomDrawnContentIsMasked() throws {
            final class DrawnTextView: UIView {
                override func draw(_ rect: CGRect) {
                    UIColor.white.setFill()
                    UIRectFill(bounds)
                    (Canaries.secret as NSString).draw(
                        at: CGPoint(x: 4, y: 4), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 24), .foregroundColor: UIColor.black])
                }
            }
            final class TextLayer: CALayer {
                override func draw(in ctx: CGContext) {
                    UIGraphicsPushContext(ctx)
                    (Canaries.card as NSString).draw(at: .zero, withAttributes: [.font: UIFont.systemFont(ofSize: 24), .foregroundColor: UIColor.black])
                    UIGraphicsPopContext()
                }
            }
            final class PlainCard: UIView {}
            let drawn = DrawnTextView(frame: CGRect(x: 10, y: 80, width: 370, height: 44))
            let layerHost = UIView(frame: CGRect(x: 10, y: 140, width: 370, height: 44))
            let tl = TextLayer()
            tl.frame = layerHost.bounds
            tl.setNeedsDisplay()
            layerHost.layer.addSublayer(tl)
            let bitmapHost = UIView(frame: CGRect(x: 10, y: 200, width: 370, height: 44))
            let bl = CALayer()
            bl.frame = bitmapHost.bounds
            bl.contents = TestImages.flat(width: 8, height: 8, gray: 0.0)
            bitmapHost.layer.addSublayer(bl)
            let contentsView = UIView(frame: CGRect(x: 10, y: 260, width: 370, height: 44))
            contentsView.layer.contents = TestImages.flat(width: 8, height: 8, gray: 0.0)
            let card = PlainCard(frame: CGRect(x: 10, y: 320, width: 370, height: 60))
            card.backgroundColor = .red
            let w = window { v in for x in [drawn, layerHost, bitmapHost, contentsView, card] { v.addSubview(x) } }
            tl.displayIfNeeded()
            let img = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: true))
            let scale = CGFloat(img.width) / w.bounds.width
            for v in [drawn, layerHost, bitmapHost, contentsView] {
                XCTAssertTrue(isMaskGray(pixel(img, at: center(v, in: w), scale: scale)), "content of \(type(of: v)) is masked")
                XCTAssertEqual(darkShare(img, v.frame, scale: scale), 0, "no drawn text in \(type(of: v))")
            }
            let p = pixel(img, at: center(card, in: w), scale: scale)
            XCTAssertTrue(p.0 > 200 && p.1 < 60, "a plain app container with a background stays visible")
        }

        /// EA-17 N-2: text drawn as vector glyph paths (a `CAShapeLayer` sublayer or a view whose own layer is one),
        /// replicated and emitted layers are content and masked whole; a decorative gradient stays visible.
        func testVectorPathTextIsMasked() throws {
            final class ShapeView: UIView {
                override class var layerClass: AnyClass { CAShapeLayer.self }
            }
            func glyphPath(_ s: String, size: CGFloat) -> CGPath {
                let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
                let p = CGMutablePath()
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font]))
                for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
                    let n = CTRunGetGlyphCount(run)
                    var glyphs = [CGGlyph](repeating: 0, count: n)
                    var pos = [CGPoint](repeating: .zero, count: n)
                    CTRunGetGlyphs(run, CFRange(location: 0, length: n), &glyphs)
                    CTRunGetPositions(run, CFRange(location: 0, length: n), &pos)
                    for i in 0..<n {
                        if let g = CTFontCreatePathForGlyph(font, glyphs[i], nil) {
                            p.addPath(g, transform: CGAffineTransform(translationX: pos[i].x + 4, y: size).scaledBy(x: 1, y: -1))
                        }
                    }
                }
                return p
            }
            let sublayerHost = UIView(frame: CGRect(x: 10, y: 80, width: 370, height: 40))
            let sl = CAShapeLayer()
            sl.path = glyphPath(Canaries.card, size: 26)
            sl.fillColor = UIColor.black.cgColor
            sublayerHost.layer.addSublayer(sl)
            let own = ShapeView(frame: CGRect(x: 10, y: 140, width: 370, height: 40))
            (own.layer as? CAShapeLayer)?.path = glyphPath(Canaries.secret, size: 26)
            (own.layer as? CAShapeLayer)?.fillColor = UIColor.black.cgColor
            let replicatorHost = UIView(frame: CGRect(x: 10, y: 200, width: 370, height: 40))
            let rl = CAReplicatorLayer()
            rl.frame = replicatorHost.bounds
            let dot = CALayer()
            dot.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
            dot.backgroundColor = UIColor.black.cgColor
            rl.addSublayer(dot)
            rl.instanceCount = 5
            rl.instanceTransform = CATransform3DMakeTranslation(30, 0, 0)
            replicatorHost.layer.addSublayer(rl)
            let emptyShape = UIView(frame: CGRect(x: 10, y: 260, width: 370, height: 40))
            emptyShape.backgroundColor = .red
            emptyShape.layer.addSublayer(CAShapeLayer())  // no path: draws nothing
            let gradient = UIView(frame: CGRect(x: 10, y: 320, width: 370, height: 40))
            let g = CAGradientLayer()
            g.frame = gradient.bounds
            g.colors = [UIColor.red.cgColor, UIColor.red.cgColor]
            gradient.layer.addSublayer(g)
            let w = window { v in for x in [sublayerHost, own, replicatorHost, emptyShape, gradient] { v.addSubview(x) } }
            let img = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: false))
            let scale = CGFloat(img.width) / w.bounds.width
            for (name, v) in [("shape sublayer", sublayerHost), ("shape own layer", own), ("replicator", replicatorHost)] {
                XCTAssertTrue(isMaskGray(pixel(img, at: center(v, in: w), scale: scale)), "\(name) is masked")
                XCTAssertEqual(darkShare(img, v.frame, scale: scale), 0, "no glyph pixels in \(name)")
            }
            for (name, v) in [("empty shape layer", emptyShape), ("gradient", gradient)] {
                let p = pixel(img, at: center(v, in: w), scale: scale)
                XCTAssertTrue(p.0 > 200 && p.1 < 60, "\(name) stays visible (got \(p))")
            }
            if let data = EaFrameImage.jpeg(img, quality: 80) { ContractFixtures.writeData("frame-vector-text.jpg", data) }
        }

        /// EA-15 I-1: navigation, tab and modal containers keep app content visible (iOS 26+ bars are not one big mask),
        /// and bar titles stay masked.
        func testContainersKeepContentVisibleAndMaskBarText() throws {
            func content() -> (UIViewController, UIView) {
                let vc = UIViewController()
                vc.view.backgroundColor = .white
                vc.title = Canaries.secret
                vc.tabBarItem.title = Canaries.secret
                let red = UIView(frame: CGRect(x: 40, y: 300, width: 300, height: 200))
                red.backgroundColor = .red
                vc.view.addSubview(red)
                return (vc, red)
            }
            var cases: [(String, UIViewController, UIView)] = []
            let (a, ra) = content()
            cases.append(("navigation", UINavigationController(rootViewController: a), ra))
            let (b, rb) = content()
            let tabs = UITabBarController()
            tabs.viewControllers = [UINavigationController(rootViewController: b), UIViewController()]
            cases.append(("tab", tabs, rb))
            for (name, root, red) in cases {
                let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                w.rootViewController = root
                w.isHidden = false
                w.layoutIfNeeded()
                root.view.layoutIfNeeded()
                let img = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: true), name)
                let scale = CGFloat(img.width) / w.bounds.width
                let p = pixel(img, at: center(red, in: w), scale: scale)
                XCTAssertTrue(p.0 > 200 && p.1 < 60, "\(name): app content visible (got \(p))")
                // The nav bar title and the tab bar labels: no dark text pixels in the top and bottom bars.
                XCTAssertLessThan(darkShare(img, CGRect(x: 0, y: 44, width: 390, height: 60), scale: scale), 0.002, "\(name): nav title masked")
                // Every visible label (bar titles, tab item titles) is masked.
                var labels: [UILabel] = []
                func collect(_ v: UIView) {
                    if v.isHidden || v.alpha < 0.01 { return }
                    if let l = v as? UILabel, l.bounds.width > 4, l.bounds.height > 4, !(l.text ?? "").isEmpty { labels.append(l) }
                    v.subviews.forEach(collect)
                }
                collect(w)
                for l in labels {
                    let c = center(l, in: w)
                    guard w.bounds.contains(c) else { continue }
                    XCTAssertTrue(isMaskGray(pixel(img, at: c, scale: scale)), "\(name): label \(type(of: l)) at \(c) masked")
                }
                // EA-17 N-7: no solid black block in the tab bar (the iOS 26+ selected-tab lens renders as a masked box).
                if name == "tab", let bar = (root as? UITabBarController)?.tabBar {
                    let r = bar.convert(bar.bounds, to: w).intersection(w.bounds)
                    XCTAssertLessThan(blackShare(img, r, scale: scale), 0.01, "tab bar has no black block")
                }
                if let data = EaFrameImage.jpeg(img, quality: 80) { ContractFixtures.writeData("frame-container-\(name).jpg", data) }
                w.isHidden = true
            }
        }

        /// Share of near-black pixels (all channels < 24) in [rect] (window points).
        private func blackShare(_ img: CGImage, _ rect: CGRect, scale: CGFloat) -> Double {
            let (w, h, px) = TestImages.pixels(img)
            var n = 0
            var black = 0
            for y in max(0, Int(rect.minY * scale))..<min(h, Int(rect.maxY * scale)) {
                for x in max(0, Int(rect.minX * scale))..<min(w, Int(rect.maxX * scale)) {
                    let i = (y * w + x) * 4
                    n += 1
                    if px[i] < 24 && px[i + 1] < 24 && px[i + 2] < 24 { black += 1 }
                }
            }
            return n == 0 ? 0 : Double(black) / Double(n)
        }

        func testSwiftUIHostingDetectionIsPrecise() {
            let host = UIHostingController(rootView: Text("x"))
            XCTAssertTrue(EaViewInspector.isSwiftUIHosting(host.view))
            XCTAssertFalse(EaViewInspector.isSwiftUIHosting(UIView()))
            XCTAssertFalse(EaViewInspector.isSystemBarContainer("UIView"))
            XCTAssertTrue(EaViewInspector.isSystemBarContainer("_TtGC5UIKitP10$1c5774cd822FloatingBarHostingViewVS_20FloatingBarContainer_"))
        }

        func testSwiftUIContentIsMaskedWhole() throws {
            let host = UIHostingController(rootView: Text(Canaries.secret).foregroundColor(.red).background(Color.red))
            let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            w.rootViewController = host
            w.isHidden = false
            w.layoutIfNeeded()
            let img = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: true))
            let scale = CGFloat(img.width) / w.bounds.width
            XCTAssertTrue(isMaskGray(pixel(img, at: CGPoint(x: 195, y: 422), scale: scale)))
        }

        func testTooManyViewsDropsTheFrame() {
            let w = window { v in
                for _ in 0..<20_100 { v.addSubview(UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))) }
            }
            XCTAssertNil(EaViewInspector.renderMasked(w, maskAllText: true), "fail closed")
        }

        /// Main-thread cost of one recorded frame (render + mask) and EA-queue cost (JPEG), on a 60-view screen.
        func testFrameOverhead() throws {
            let w = window { v in
                for i in 0..<30 {
                    let l = UILabel(frame: CGRect(x: 10, y: 20 + i * 26, width: 180, height: 22))
                    l.text = "Row \(i)"
                    v.addSubview(l)
                    let b = UIButton(type: .system)
                    b.frame = CGRect(x: 200, y: 20 + i * 26, width: 160, height: 22)
                    b.setTitle("Action", for: .normal)
                    b.backgroundColor = .systemBlue
                    v.addSubview(b)
                }
            }
            _ = EaViewInspector.renderMasked(w, maskAllText: true)
            let n = 20
            var renderNs: UInt64 = 0
            var encodeNs: UInt64 = 0
            var bytes = 0
            for _ in 0..<n {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let img = try XCTUnwrap(EaViewInspector.renderMasked(w, maskAllText: true))
                let t1 = DispatchTime.now().uptimeNanoseconds
                let jpeg = try XCTUnwrap(EaFrameImage.encodeWithinLimit(img, quality: 60))
                let t2 = DispatchTime.now().uptimeNanoseconds
                renderNs += t1 - t0
                encodeNs += t2 - t1
                bytes += jpeg.0.count
            }
            print(String(format: "EA21-PERF frame: %.2f ms main-thread render+mask, %.2f ms JPEG encode (EA queue), %d B/frame, at most 2 fps",
                Double(renderNs) / Double(n) / 1e6, Double(encodeNs) / Double(n) / 1e6, bytes / n))
        }

        // MARK: touches and screens

        func testTouchObserverIsPassive() {
            let tracker = EaTouchTracker(controller: nil)
            let o = EaTouchObserver(tracker: tracker)
            XCTAssertFalse(o.cancelsTouchesInView)
            XCTAssertFalse(o.delaysTouchesBegan)
            XCTAssertFalse(o.delaysTouchesEnded)
            XCTAssertFalse(o.canPrevent(UITapGestureRecognizer()))
            XCTAssertFalse(o.canBePrevented(by: UIPanGestureRecognizer()))
            XCTAssertTrue(o.gestureRecognizer(o, shouldRecognizeSimultaneouslyWith: UITapGestureRecognizer()))
        }

        func testTopViewControllerAndScreenNames() {
            final class CartViewController: UIViewController {}
            final class PaymentViewController: UIViewController, BugCapsuleRouteNaming {
                var bugCapsuleRoute: String { "checkout/payment" }
            }
            let nav = UINavigationController(rootViewController: CartViewController())
            XCTAssertEqual(ExperienceUIKit.screenName(ExperienceUIKit.topViewController(from: nav)!), "CartViewController")
            nav.pushViewController(PaymentViewController(), animated: false)
            XCTAssertEqual(ExperienceUIKit.screenName(ExperienceUIKit.topViewController(from: nav)!), "checkout/payment")
            let tabs = UITabBarController()
            tabs.viewControllers = [nav, UIViewController()]
            XCTAssertTrue(ExperienceUIKit.topViewController(from: tabs) is PaymentViewController)
            XCTAssertNil(ExperienceUIKit.screenName(UIHostingController(rootView: Text("x"))), "SwiftUI names screens with .bugCapsuleRoute")
        }

        /// Through the facade and a local test backend: taps resolved on a
        /// real window become `ui.tap` with the element; stop uninstalls.
        func testFacadeTapsAndUninstall() async throws {
            let server = try TestHTTPServer { req in
                if req.path == "/v1/sdk/config" {
                    let o: JSONObject = ["enabled": true, "sampleRate": 1, "configTtlSeconds": 300, "experience": .object(BackendConfig.experience)]
                    return .init(status: 200, body: JSON.encodeData(.object(o)))
                }
                return .init(status: 202, body: Data("{}".utf8))
            }
            defer { server.stop() }
            BugCapsule.start(
                BugCapsuleConfig(
                    appVersion: "1", appBuild: "1", mode: .qa,
                    backend: BugCapsuleBackendConfig(url: server.baseURL, ingestKey: "bci_test_synthetic")),
                integrations: [BugCapsuleNavigation.shared], overrides: BugCapsuleTestOverrides(storageDirectory: tempDirectory()))
            let transport = FakeEaTransport()
            var o = ExperienceTestOverrides()
            o.transport = transport
            BugCapsuleExperience.testOverrides = o
            BugCapsuleExperience.setConsent(analytics: true)
            _ = BugCapsuleExperience.start()
            let c = try XCTUnwrap(BugCapsuleExperience.controller)
            XCTAssertNotNil(c.ui)
            let end = Date().addingTimeInterval(8)
            while BugCapsuleExperience.status.state != .active && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertEqual(BugCapsuleExperience.status.state, .active)
            BugCapsuleExperience.setScreenName("checkout/payment")
            let pay = UIButton(frame: CGRect(x: 20, y: 700, width: 350, height: 50))
            pay.accessibilityIdentifier = "checkout.pay"
            pay.setTitle(Canaries.card, for: .normal)
            let w = window { $0.addSubview(pay) }
            let p = center(pay, in: w)
            c.ui?.touches.handle(.tap(x: Double(p.x), y: Double(p.y), downT: 0, upT: 50), window: w)
            c.ui?.touches.handle(.drag(x: 300, y: 400, downT: 0, dx: -200, dy: 5, durationMs: 200), window: w)
            await BugCapsuleExperience.flush()
            let tap = transport.events().first { $0["type"]?.stringValue == "ui.tap" }
            XCTAssertEqual(tap?["element"]?["key"]?.stringValue, "id/checkout.pay")
            XCTAssertEqual(tap?["screenKey"]?.stringValue, "checkout/payment")
            XCTAssertEqual(transport.events().first { $0["type"]?.stringValue == "ui.swipe" }?["props"]?["direction"]?.stringValue, "left")
            Canaries.assertAbsent(transport.batchList.joined(), "UIKit batches")
            for (i, b) in transport.batchList.enumerated() { ContractFixtures.write("batch-ios-uikit-\(i).json", b) }
            let ui = try XCTUnwrap(c.ui)
            BugCapsuleExperience.stop()
            XCTAssertNil(BugCapsuleExperience.controller)
            XCTAssertNil(c.ui)
            XCTAssertEqual(ui.observerCount, 0)
            for win in ExperienceUIKit.appWindows() {
                XCTAssertFalse((win.gestureRecognizers ?? []).contains { $0 is EaTouchObserver })
            }
        }

        // MARK: document geometry (r2-contract v0.13, D133, EA-57)

        /// A 100 pt header, a 700 pt list below it and a 44 pt footer in an 844 pt window; rows of 60 pt.
        private final class Rows: NSObject, UITableViewDataSource {
            func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { 50 }
            func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
                let c = t.dequeueReusableCell(withIdentifier: "row", for: i)
                c.textLabel?.text = "Row \(Canaries.secret)"  // text never reaches a key or the geometry
                return c
            }
        }

        private func listScreen(_ rows: UITableViewDataSource) -> (UIWindow, UITableView, UIButton) {
            let header = UIButton(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
            header.accessibilityIdentifier = "cart.back"
            let table = UITableView(frame: CGRect(x: 0, y: 100, width: 390, height: 700), style: .plain)
            table.contentInsetAdjustmentBehavior = .never
            table.register(UITableViewCell.self, forCellReuseIdentifier: "row")
            table.rowHeight = 60
            table.estimatedRowHeight = 60
            table.dataSource = rows
            let w = window {
                $0.addSubview(header)
                $0.addSubview(table)
            }
            table.reloadData()
            table.layoutIfNeeded()
            return (w, table, header)
        }

        func testTapInAScrolledTableCarriesTheDocumentFrame() throws {
            let rows = Rows()
            let (w, table, _) = listScreen(rows)
            table.contentOffset = CGPoint(x: 0, y: 1200)
            table.layoutIfNeeded()
            let p = CGPoint(x: 200, y: 400)
            let t = try XCTUnwrap(inspect(w, p, label: false))
            XCTAssertEqual(t.view?["scrollY"]?.intValue, 1200)
            XCTAssertEqual(t.view?["docH"]?.intValue, 3000 + 144)  // 50 × 60 content + (844 − 700) chrome
            XCTAssertEqual(t.view?["h"]?.intValue, 844)
            XCTAssertEqual(t.view?["w"]?.intValue, 390)
            XCTAssertEqual(t.docY ?? -1, (1200 + 400) / 3144.0, accuracy: 1e-3)
            // The tap landed in a row: the touched view sits inside a table cell (the tag is the cell's content view on the
            // simulator, `UITableViewCellContentView`; the contract role list has no "cell").
            var inCell: UIView? = w.hitTest(p, with: nil)
            while let v = inCell, !(v is UITableViewCell) { inCell = v.superview }
            XCTAssertNotNil(inCell, "the tap is inside a table cell")
            XCTAssertTrue(t.element["tag"]?.stringValue?.hasPrefix("UITableViewCell") == true, "\(t.element["tag"] ?? .null)")
            let key = try XCTUnwrap(t.element["key"]?.stringValue)
            XCTAssertFalse(key.contains("Row"))
            Canaries.assertAbsent(JSON.encode(.object(t.element)) + JSON.encode(.object(t.view ?? [:])), "table tap")
        }

        // MARK: repeated rows (r2-contract v0.16, D152, EA-57c)

        /// Rows with a shared cell identifier and a per-row button identifier (both must stay out of the key).
        private final class IdRows: NSObject, UITableViewDataSource {
            func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { 50 }
            func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
                let c = t.dequeueReusableCell(withIdentifier: "row", for: i)
                c.accessibilityIdentifier = "productCell"
                c.textLabel?.text = "Row \(i.row) \(Canaries.secret)"
                let b = (c.contentView.viewWithTag(77) as? UIButton) ?? {
                    let b = UIButton(frame: CGRect(x: 300, y: 10, width: 80, height: 40))
                    b.tag = 77
                    c.contentView.addSubview(b)
                    return b
                }()
                b.accessibilityIdentifier = "row.buy.\(i.row)"
                return c
            }
        }

        private func rowTap(_ w: UIWindow, _ p: CGPoint) throws -> (key: String, repeated: Bool?) {
            let t = try XCTUnwrap(inspect(w, p, label: false))
            Canaries.assertAbsent(JSON.encode(.object(t.element)), "row element")
            return (try XCTUnwrap(t.element["key"]?.stringValue), t.element["repeated"]?.boolValue)
        }

        func testTableRowKeysAreOneTemplateAcrossReuseAndScroll() throws {
            let rows = IdRows()
            let (w, table, header) = listScreen(rows)
            var rowKeys = Set<String>()
            var buttonKeys = Set<String>()
            for offset in [0, 1200, 2300, 600, 0] {  // down and back up: cells are reused in another order
                table.contentOffset = CGPoint(x: 0, y: offset)
                table.layoutIfNeeded()
                for k in [0, 3, 9] {  // the middle of rows 0, 3 and 9 of the viewport (60 pt rows)
                    let y = Double(100 + 60 * k + 30 - offset % 60)
                    let r = try rowTap(w, CGPoint(x: 100, y: y))
                    XCTAssertEqual(r.repeated, true)
                    rowKeys.insert(r.key)
                    let b = try rowTap(w, CGPoint(x: 340, y: y))
                    XCTAssertEqual(b.repeated, true)
                    buttonKeys.insert(b.key)
                }
            }
            XCTAssertEqual(rowKeys.count, 1, "\(rowKeys)")
            XCTAssertEqual(buttonKeys.count, 1, "\(buttonKeys)")
            let row = try XCTUnwrap(rowKeys.first)
            XCTAssertTrue(row.hasSuffix(">UITableViewCell[*]"), row)
            XCTAssertEqual(buttonKeys.first, row + ">UITableViewCellContentView[0]>UIButton[0]")
            for k in rowKeys.union(buttonKeys) {
                XCTAssertFalse(k.contains("productCell") || k.contains("row.buy") || k.contains("Row"), k)
            }
            // Fixed chrome next to the list keeps its own key and no flag.
            let back = try rowTap(w, center(header, in: w))
            XCTAssertEqual(back.key, "id/cart.back")
            XCTAssertNil(back.repeated)
            // The EA-57 document frame is unchanged on a row tap.
            table.contentOffset = CGPoint(x: 0, y: 1200)
            let t = try XCTUnwrap(inspect(w, CGPoint(x: 100, y: 400), label: false))
            XCTAssertEqual(t.view?["scrollY"]?.intValue, 1200)
            XCTAssertEqual(t.view?["docH"]?.intValue, 3144)
        }

        func testCollectionCellsAndNonListElements() throws {
            let layout = UICollectionViewFlowLayout()
            layout.itemSize = CGSize(width: 180, height: 120)
            let grid = UICollectionView(frame: CGRect(x: 0, y: 100, width: 390, height: 700), collectionViewLayout: layout)
            grid.accessibilityIdentifier = "catalog.grid"
            for i in 0..<4 {
                let cell = UICollectionViewCell(frame: CGRect(x: i % 2 == 0 ? 10 : 200, y: Double(i / 2) * 130, width: 180, height: 120))
                cell.accessibilityIdentifier = "sku-\(1000 + i)"
                grid.addSubview(cell)
            }
            let pay = UIButton(frame: CGRect(x: 20, y: 810, width: 350, height: 30))
            pay.accessibilityIdentifier = "checkout.pay"
            let w = window {
                $0.addSubview(grid)
                $0.addSubview(pay)
            }
            let a = try rowTap(w, CGPoint(x: 60, y: 160))
            let b = try rowTap(w, CGPoint(x: 260, y: 290))
            XCTAssertEqual(a.key, "id/catalog.grid>UICollectionViewCell[*]")
            XCTAssertEqual(b.key, a.key)
            XCTAssertEqual(a.repeated, true)
            XCTAssertFalse(a.key.contains("sku"))
            let p = try rowTap(w, center(pay, in: w))
            XCTAssertEqual(p.key, "id/checkout.pay")
            XCTAssertNil(p.repeated)
        }

        func testSwiftUIListRowsAreRepeatedWhenHostedInCells() throws {
            // D158 b (QA EA-60g J-1): per-row, product-id, UUID and shared declared names all give the row template.
            let ids = (0..<30).map { _ in UUID().uuidString }
            let schemes: [(String, (Int) -> String)] = [
                ("per-row", { "row-\($0)" }), ("sku", { "product.sku\(4000 + $0)" }), ("uuid", { ids[$0] }), ("shared", { _ in "feed.row" }),
            ]
            var templates = Set<String>()
            for (scheme, name) in schemes {
                EaMarks.reset()
                let host = UIHostingController(
                    rootView: List(0..<30, id: \.self) { i in
                        HStack {
                            Text("Item \(i)").frame(maxWidth: .infinity, minHeight: 44).bugCapsuleElement(name(i))
                            Button("Buy") {}.frame(width: 60, height: 44).bugCapsuleElement("buy-\(name(i))")
                        }
                    })
                let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                w.rootViewController = host
                w.isHidden = false
                w.layoutIfNeeded()
                host.view.layoutIfNeeded()
                let markers = EaMarks.markers.allObjects.filter { $0.window === w && !$0.isHidden }
                XCTAssertGreaterThan(markers.count, 4, scheme)
                guard let first = markers.first else { continue }
                var cur: UIView? = first
                while let v = cur, !(v is UITableViewCell || v is UICollectionViewCell) { cur = v.superview }
                guard cur != nil else { throw XCTSkip("SwiftUI List rows are not hosted in UIKit cells on this OS: not covered") }
                var rowKeys = Set<String>()
                var buyKeys = Set<String>()
                for m in markers {
                    guard case .element(let declared) = m.kind else { continue }
                    let c = center(m, in: w)
                    guard w.bounds.insetBy(dx: 0, dy: 60).contains(c) else { continue }
                    let t = try XCTUnwrap(inspect(w, c, label: false))
                    XCTAssertEqual(t.element["repeated"]?.boolValue, true, scheme)
                    let key = try XCTUnwrap(t.element["key"]?.stringValue)
                    XCTAssertTrue(key.contains("[*]"), key)
                    XCTAssertLessThanOrEqual(key.utf16.count, EaKeyFit.cap, key)  // D165 b: never cut by the cap
                    XCTAssertFalse(key.contains("_Tt"), key)
                    // No declared name or part of one. (`:id` segments do appear: SwiftUI's own mangled class names in the
                    // structural path are normalized to `:id`; they are the same for every scheme, asserted below.)
                    for id in [declared, "row-", "sku", "feed.row", "buy-", "4000", "-4"] { XCTAssertFalse(key.contains(id), "\(scheme): \(key)") }
                    for u in ids { XCTAssertFalse(key.contains(u) || key.contains(String(u.prefix(8))), key) }
                    if declared.hasPrefix("buy-") { buyKeys.insert(key) } else { rowKeys.insert(key) }
                }
                XCTAssertEqual(rowKeys.count, 1, "\(scheme) \(rowKeys)")
                XCTAssertEqual(buyKeys.count, 1, "\(scheme) \(buyKeys)")
                XCTAssertNotEqual(rowKeys, buyKeys, "the button keeps its own place under the row")
                templates.formUnion(rowKeys)
            }
            XCTAssertEqual(templates.count, 1, "the template does not depend on the declared names: \(templates)")
        }

        /// D165 b (QA EA-60i K-1): a `List` in a `NavigationStack`, title / Fav / Buy in each row: three distinct keys
        /// within the cap, the same for every row and after scrolling.
        func testNavigationStackListControlsKeepDistinctKeysUnderTheCap() throws {
            let host = UIHostingController(
                rootView: NavigationStack {
                    List(0..<40, id: \.self) { i in
                        HStack {
                            Text("Item \(i)").frame(maxWidth: .infinity, minHeight: 44).bugCapsuleElement("row.title")
                            VStack {
                                Button("Fav") {}.frame(width: 60, height: 22).bugCapsuleElement("row.fav")
                                Button("Buy") {}.frame(width: 60, height: 22).bugCapsuleElement("row.buy-\(i)")
                            }
                        }
                    }
                    .navigationTitle("Shop")
                })
            let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            w.rootViewController = host
            w.isHidden = false
            w.layoutIfNeeded()
            host.view.layoutIfNeeded()
            func scrollViews(_ v: UIView) -> [UIScrollView] { (v as? UIScrollView).map { [$0] } ?? [] + v.subviews.flatMap(scrollViews) }
            var keys: [String: Set<String>] = [:]
            for offset in [0.0, 900.0] {
                if offset > 0, let sv = scrollViews(host.view).first {
                    sv.contentOffset = CGPoint(x: 0, y: offset)
                    w.layoutIfNeeded()
                }
                let markers = EaMarks.markers.allObjects.filter { $0.window === w && !$0.isHidden }
                for m in markers {
                    guard case .element(let declared) = m.kind else { continue }
                    let c = center(m, in: w)
                    guard w.bounds.insetBy(dx: 0, dy: 140).contains(c) else { continue }
                    let t = try XCTUnwrap(inspect(w, c, label: false))
                    XCTAssertEqual(t.element["repeated"]?.boolValue, true, declared)
                    let key = try XCTUnwrap(t.element["key"]?.stringValue)
                    XCTAssertLessThanOrEqual(key.utf16.count, EaKeyFit.cap, key)
                    XCTAssertFalse(key.contains("row.") || key.contains("_Tt"), key)
                    let kind = declared.hasPrefix("row.buy") ? "buy" : declared
                    keys[kind, default: []].insert(key)
                }
            }
            XCTAssertEqual(Set(keys.keys), ["row.title", "row.fav", "buy"])
            for (k, v) in keys { XCTAssertEqual(v.count, 1, "\(k): \(v)") }
            let distinct = Set(keys.values.compactMap(\.first))
            XCTAssertEqual(distinct.count, 3, "\(distinct)")
        }

        func testTapOnFixedChromeHasNoDocumentPosition() throws {
            let rows = Rows()
            let (w, table, header) = listScreen(rows)
            table.contentOffset = CGPoint(x: 0, y: 600)
            let t = try XCTUnwrap(inspect(w, center(header, in: w), label: false))
            XCTAssertEqual(t.element["key"]?.stringValue, "id/cart.back")
            XCTAssertNil(t.view)
            XCTAssertNil(t.docY)
        }

        func testTableInsideAScrollViewAndNestedScrollsUseTheInnermostVerticalOne() throws {
            // An outer page scroll view with a non-scrolling table (scroll off) and an inner scrolling one.
            let outer = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            outer.contentInsetAdjustmentBehavior = .never
            outer.contentSize = CGSize(width: 390, height: 2000)
            let flat = UIButton(frame: CGRect(x: 0, y: 300, width: 390, height: 60))
            flat.accessibilityIdentifier = "page.cta"
            let inner = UIScrollView(frame: CGRect(x: 0, y: 400, width: 390, height: 300))
            inner.contentInsetAdjustmentBehavior = .never
            inner.contentSize = CGSize(width: 390, height: 900)
            let innerButton = UIButton(frame: CGRect(x: 0, y: 500, width: 390, height: 60))
            innerButton.accessibilityIdentifier = "inner.row"
            inner.addSubview(innerButton)
            let off = UITableView(frame: CGRect(x: 0, y: 800, width: 390, height: 200))
            off.isScrollEnabled = false
            let offButton = UIButton(frame: CGRect(x: 0, y: 20, width: 390, height: 60))
            offButton.accessibilityIdentifier = "off.row"
            off.addSubview(offButton)
            outer.addSubview(flat)
            outer.addSubview(inner)
            outer.addSubview(off)
            let w = window { $0.addSubview(outer) }
            outer.contentOffset = CGPoint(x: 0, y: 200)
            inner.contentOffset = CGPoint(x: 0, y: 450)
            w.layoutIfNeeded()

            let a = try XCTUnwrap(inspect(w, center(flat, in: w), label: false))
            XCTAssertEqual(a.view?["scrollY"]?.intValue, 200)  // the page scroll view
            XCTAssertEqual(a.view?["docH"]?.intValue, 2000)
            let b = try XCTUnwrap(inspect(w, center(innerButton, in: w), label: false))
            XCTAssertEqual(b.element["key"]?.stringValue, "id/inner.row")
            XCTAssertEqual(b.view?["scrollY"]?.intValue, 450)  // the innermost vertical container
            XCTAssertEqual(b.view?["docH"]?.intValue, 900 + 844 - 300)
            let c = try XCTUnwrap(inspect(w, center(offButton, in: w), label: false))
            XCTAssertEqual(c.view?["scrollY"]?.intValue, 200)  // scrolling off: the page is the document
        }

        func testSwiftUIScrollViewIsTheDocument() throws {
            let host = UIHostingController(
                rootView: ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<40, id: \.self) { i in
                            Color.gray.frame(height: 60).bugCapsuleElement("feed.row.\(i % 3)")
                        }
                    }
                })
            let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            w.rootViewController = host
            w.isHidden = false
            w.layoutIfNeeded()
            host.view.layoutIfNeeded()
            func scrollViews(_ v: UIView) -> [UIScrollView] { (v as? UIScrollView).map { [$0] } ?? [] + v.subviews.flatMap(scrollViews) }
            let sv = try XCTUnwrap(scrollViews(host.view).first, "SwiftUI ScrollView is backed by a UIScrollView")
            XCTAssertTrue(EaViewInspector.isVerticalDocument(sv))
            sv.contentOffset = CGPoint(x: 0, y: 600 - sv.adjustedContentInset.top)
            w.layoutIfNeeded()
            let p = CGPoint(x: 195, y: 500)
            let t = try XCTUnwrap(inspect(w, p, label: false))
            XCTAssertEqual(t.view?["scrollY"]?.intValue, 600)
            XCTAssertNotNil(t.docY)
            XCTAssertTrue(t.element["key"]?.stringValue?.hasPrefix("id/feed.row.") == true)
        }

        func testHorizontalCarouselIsNeverTheDocument() throws {
            let layout = UICollectionViewFlowLayout()
            layout.scrollDirection = .horizontal
            let carousel = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 160), collectionViewLayout: layout)
            carousel.contentInsetAdjustmentBehavior = .never
            carousel.contentSize = CGSize(width: 2000, height: 160)
            let card = UIButton(frame: CGRect(x: 10, y: 10, width: 140, height: 140))
            card.accessibilityIdentifier = "promo.card"
            carousel.addSubview(card)
            let page = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            page.contentInsetAdjustmentBehavior = .never
            page.contentSize = CGSize(width: 390, height: 1800)
            carousel.frame.origin.y = 300
            page.addSubview(carousel)
            let w = window { $0.addSubview(page) }
            page.contentOffset = CGPoint(x: 0, y: 100)
            carousel.contentOffset = .zero
            let inCarousel = CGPoint(x: 80, y: 280)  // the card, 300 − 100 + 80 in the window
            let t = try XCTUnwrap(inspect(w, inCarousel, label: false))
            XCTAssertEqual(t.view?["scrollY"]?.intValue, 100)  // the vertical page, not the carousel
            XCTAssertEqual(t.view?["docH"]?.intValue, 1800)
            XCTAssertFalse(EaViewInspector.isVerticalDocument(carousel))

            // Alone (no vertical parent), a carousel tap is a viewport tap.
            let alone = window { $0.addSubview(UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 160), collectionViewLayout: layout)) }
            XCTAssertNil(try XCTUnwrap(inspect(alone, CGPoint(x: 100, y: 80), label: false)).view)
        }

        func testRotationAndRTLAreInTheNextTapsLayout() async throws {
            let (c, transport) = try await startFacade()
            BugCapsuleExperience.setScreenName("checkout/payment")
            let pay = UIButton(frame: CGRect(x: 20, y: 300, width: 300, height: 50))
            pay.accessibilityIdentifier = "checkout.pay"
            let w = window { $0.addSubview(pay) }
            c.ui?.touches.handle(.tap(x: 100, y: 320, downT: 0, upT: 50), window: w)
            // Rotate (no timer tick in between) and switch the screen to RTL.
            w.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
            w.rootViewController?.view.semanticContentAttribute = .forceRightToLeft
            w.layoutIfNeeded()
            c.ui?.touches.handle(.tap(x: 100, y: 320, downT: 1000, upT: 1050), window: w)
            await BugCapsuleExperience.flush()
            let taps = transport.events().filter { $0["type"]?.stringValue == "ui.tap" }
            XCTAssertEqual(taps.count, 2)
            let revs = taps.map { ($0["layoutRev"]?.stringValue ?? "").split(separator: ":", omittingEmptySubsequences: false).dropFirst().joined(separator: ":") }
            XCTAssertEqual(revs.first, "ltr:portrait:<480")
            XCTAssertEqual(revs.last, "rtl:landscape:<1024")
            XCTAssertEqual(c.host.direction(), "rtl")  // later events (screen views) follow too
            XCTAssertEqual(c.host.view()["orientation"]?.stringValue, "landscape")
            BugCapsuleExperience.stop()
        }

        func testScrollUsesTheContainerHeightAndOnlyVerticalDocH() async throws {
            let (c, transport) = try await startFacade()
            BugCapsuleExperience.setScreenName("catalog")
            let rows = Rows()
            let (w, table, _) = listScreen(rows)
            let layout = UICollectionViewFlowLayout()
            layout.scrollDirection = .horizontal
            let strip = UIScrollView(frame: CGRect(x: 0, y: 800, width: 390, height: 44))
            strip.contentSize = CGSize(width: 1600, height: 44)
            w.addSubview(strip)
            table.contentOffset = CGPoint(x: 0, y: 2300)  // the end
            c.ui?.touches.handle(.drag(x: 200, y: 500, downT: 0, dx: 0, dy: -300, durationMs: 400), window: w)
            try await Task.sleep(nanoseconds: 900_000_000)
            strip.contentOffset = CGPoint(x: 400, y: 0)
            c.ui?.touches.handle(.drag(x: 300, y: 820, downT: 2000, dx: -200, dy: 2, durationMs: 400), window: w)
            try await Task.sleep(nanoseconds: 900_000_000)
            await BugCapsuleExperience.flush()
            let scrolls = transport.events().filter { $0["type"]?.stringValue == "ui.scroll" }
            XCTAssertEqual(scrolls.count, 2)
            let v = try XCTUnwrap(scrolls.first?["view"])
            XCTAssertEqual(v["h"]?.intValue, 700)
            XCTAssertEqual(v["w"]?.intValue, 390)
            XCTAssertEqual(v["orientation"]?.stringValue, "portrait")  // the window's, not the container's shape
            XCTAssertEqual(v["scrollY"]?.intValue, 2300)
            XCTAssertEqual(v["docH"]?.intValue, 3000)
            XCTAssertEqual(scrolls.first?["props"]?["maxDepth"]?.doubleValue, 1)
            let hv = try XCTUnwrap(scrolls.last?["view"])
            XCTAssertNil(hv["docH"])
            XCTAssertNil(hv["scrollY"])
            XCTAssertEqual(hv["scrollX"]?.intValue, 400)
            Canaries.assertAbsent(transport.batchList.joined(), "scroll batches")
            BugCapsuleExperience.stop()
        }

        private func startFacade() async throws -> (ExperienceController, FakeEaTransport) {
            let server = try TestHTTPServer { req in
                if req.path == "/v1/sdk/config" {
                    let o: JSONObject = ["enabled": true, "sampleRate": 1, "configTtlSeconds": 300, "experience": .object(BackendConfig.experience)]
                    return .init(status: 200, body: JSON.encodeData(.object(o)))
                }
                return .init(status: 202, body: Data("{}".utf8))
            }
            servers.append(server)
            BugCapsule.start(
                BugCapsuleConfig(
                    appVersion: "1", appBuild: "1", mode: .qa,
                    backend: BugCapsuleBackendConfig(url: server.baseURL, ingestKey: "bci_test_synthetic")),
                integrations: [BugCapsuleNavigation.shared], overrides: BugCapsuleTestOverrides(storageDirectory: tempDirectory()))
            let transport = FakeEaTransport()
            var o = ExperienceTestOverrides()
            o.transport = transport
            BugCapsuleExperience.testOverrides = o
            BugCapsuleExperience.setConsent(analytics: true)
            _ = BugCapsuleExperience.start()
            let c = try XCTUnwrap(BugCapsuleExperience.controller)
            let end = Date().addingTimeInterval(8)
            while BugCapsuleExperience.status.state != .active && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertEqual(BugCapsuleExperience.status.state, .active)
            return (c, transport)
        }

        private var servers: [TestHTTPServer] = []

        func testNotStartedInstallsNothing() {
            BugCapsule.start(
                BugCapsuleConfig(appVersion: "1", appBuild: "1", mode: .qa),
                overrides: BugCapsuleTestOverrides(storageDirectory: tempDirectory()))
            XCTAssertNil(BugCapsuleExperience.controller)
            for w in ExperienceUIKit.appWindows() {
                XCTAssertFalse((w.gestureRecognizers ?? []).contains { $0 is EaTouchObserver })
            }
        }
    }

#endif
