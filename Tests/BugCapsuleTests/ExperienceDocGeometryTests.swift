import XCTest

@testable import BugCapsule

/// r2-contract v0.13 / D133 (EA-57): mobile document geometry. Pure numbers, runs on macOS and the simulator.
/// Synthetic sizes only.
final class ExperienceDocGeometryTests: XCTestCase {
    // An 844 pt window; a list 700 pt high below a 100 pt header, 44 pt tab bar under it; content 3000 pt.
    private let H = 844.0, top = 100.0, cH = 700.0, content = 3000.0

    func testTapInsideAScrolledListIsInTheDocumentFrame() throws {
        let t = try XCTUnwrap(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: 1200, touchY: 400))
        XCTAssertEqual(t.scrollY, 1200)
        XCTAssertEqual(t.docH, 3144)  // content + (window − container): the chrome counts once
        XCTAssertEqual(t.docY, EaNormalize.unit((1200 + 400) / 3144))
        // The backend's own fallback, (scrollY + y·h)/docH, gives the same point.
        XCTAssertEqual((Double(t.scrollY) + 400 / H * H) / Double(t.docH), t.docY, accuracy: 1e-4)
    }

    func testAtTheTopTheDocumentIsTheWindow() throws {
        let t = try XCTUnwrap(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: 0, touchY: 150))
        XCTAssertEqual(t.scrollY, 0)
        XCTAssertEqual(t.docY, EaNormalize.unit(150 / 3144))
    }

    func testReachIsOneAtTheEndOfTheContent() throws {
        let end = content - cH
        let t = try XCTUnwrap(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: end, touchY: 790))
        XCTAssertEqual((Double(t.scrollY) + H) / Double(t.docH), 1, accuracy: 1 / H)
        let s = try XCTUnwrap(EaDocGeometry.scroll(containerH: cH, content: content, offset: end))
        XCTAssertEqual((Double(s.scrollY) + Double(s.h)) / Double(s.docH), 1, accuracy: 1 / cH)
    }

    func testFixedChromeHasNoDocumentPosition() {
        // Above the container (header) and below it (tab bar).
        XCTAssertNil(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: 300, touchY: 50))
        XCTAssertNil(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: 300, touchY: 820))
    }

    func testOverscrollAndBounceAreClamped() throws {
        let pull = try XCTUnwrap(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: -80, touchY: 400))
        XCTAssertEqual(pull.scrollY, 0)
        XCTAssertEqual(pull.docY, EaNormalize.unit(400 / 3144))  // a pull-to-refresh is the top, not above it
        let past = try XCTUnwrap(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: content, offset: 9000, touchY: 400))
        XCTAssertEqual(past.scrollY, 2300)
        XCTAssertLessThanOrEqual(past.docY, 1)
    }

    func testShortContentIsOneWindowAndDocYIsTheViewportY() throws {
        let t = try XCTUnwrap(EaDocGeometry.tap(windowH: H, containerTop: top, containerH: cH, content: 300, offset: 0, touchY: 422))
        XCTAssertEqual(t.docH, 844)  // never shorter than the window (the backend ignores a shorter one)
        XCTAssertEqual(t.docY, EaNormalize.unit(422 / H))
    }

    func testUnusableSizesSendNothing() {
        XCTAssertNil(EaDocGeometry.tap(windowH: 0, containerTop: 0, containerH: cH, content: content, offset: 0, touchY: 1))
        XCTAssertNil(EaDocGeometry.tap(windowH: H, containerTop: 0, containerH: 0, content: content, offset: 0, touchY: 1))
        XCTAssertNil(EaDocGeometry.tap(windowH: H, containerTop: 0, containerH: cH, content: .nan, offset: 0, touchY: 1))
        XCTAssertNil(EaDocGeometry.scroll(containerH: 0, content: content, offset: 0))
        XCTAssertNil(EaDocGeometry.scroll(containerH: cH, content: .infinity, offset: 0))
    }

    func testScrollUsesTheContainerFrame() throws {
        let s = try XCTUnwrap(EaDocGeometry.scroll(containerH: cH, content: content, offset: 650.4))
        XCTAssertEqual(s, EaDocGeometry.Scroll(scrollY: 650, h: 700, docH: 3000))
        XCTAssertEqual(try XCTUnwrap(EaDocGeometry.scroll(containerH: cH, content: 100, offset: 40)), .init(scrollY: 0, h: 700, docH: 700))
    }

    func testValuesStayInsideTheValidatorRanges() throws {
        let t = try XCTUnwrap(EaDocGeometry.tap(windowH: 30000, containerTop: 0, containerH: 30000, content: 5e9, offset: 4e9, touchY: 10))
        XCTAssertLessThanOrEqual(t.docH, 100_000_000)
        XCTAssertLessThanOrEqual(t.scrollY, 100_000_000)
        XCTAssertTrue((0...1).contains(t.docY))
        let s = try XCTUnwrap(EaDocGeometry.scroll(containerH: 30000, content: 5e9, offset: 4e9))
        XCTAssertLessThanOrEqual(s.h, 20000)
    }

    // MARK: which container is a document

    private func vertical(_ declared: EaDocGeometry.Axis, enabled: Bool = true, text: Bool = false, bounce: Bool = false,
                          cw: Double = 390, ch: Double = 700, bw: Double = 390, bh: Double = 700) -> Bool {
        EaDocGeometry.isVertical(scrollEnabled: enabled, textView: text, declared: declared, bounceVertical: bounce,
                                 contentW: cw, contentH: ch, boundsW: bw, boundsH: bh)
    }

    func testVerticalDocumentRules() {
        XCTAssertTrue(vertical(.vertical))  // a table, even with short content
        XCTAssertTrue(vertical(.unknown, ch: 3000))  // a plain scroll view with taller content
        XCTAssertTrue(vertical(.unknown, bounce: true))  // SwiftUI-style vertical bounce, content fits
        XCTAssertFalse(vertical(.unknown, ch: 700.5))  // within a point: not scrollable
        XCTAssertFalse(vertical(.horizontal, ch: 3000))  // a horizontal carousel is never the document
        XCTAssertFalse(vertical(.unknown, bounce: true, cw: 2000))  // wider content with a bounce: a carousel
        XCTAssertFalse(vertical(.unknown, cw: 2000, ch: 120, bh: 120))  // a paging strip
        XCTAssertFalse(vertical(.vertical, enabled: false))  // scrolling off: the parent is the document
        XCTAssertFalse(vertical(.unknown, text: true, ch: 3000))  // a text view is an input, not a document
        XCTAssertFalse(vertical(.vertical, bh: 0))
    }

    // MARK: engine

    func testTapCarriesTheDocumentFrameOnlyWhenTheInspectorFoundOne() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("checkout/cart")
        let view: JSONObject = ["w": 393, "h": 852, "dpr": 3.0, "orientation": "portrait", "scrollY": 1200, "docH": 3144]
        rig.engine.interaction(
            "ui.tap", target: EaTarget(element: ["key": "id/cart.row", "tag": "UITableViewCell"], x: 0.5, y: 0.47, view: view, docY: 0.508889),
            props: nil, mono: rig.m, wall: rig.w)
        rig.engine.interaction(
            "ui.long_press", target: EaTarget(element: ["key": "id/cart.header", "tag": "UIView"], x: 0.5, y: 0.05), props: nil, mono: rig.m,
            wall: rig.w)
        rig.flush()
        let ev = rig.transport.events()
        let tap = try XCTUnwrap(ev.first { $0["type"]?.stringValue == "ui.tap" })
        XCTAssertEqual(tap["pos"]?["docY"]?.doubleValue, 0.5089)
        XCTAssertEqual(tap["view"]?["scrollY"]?.intValue, 1200)
        XCTAssertEqual(tap["view"]?["docH"]?.intValue, 3144)
        XCTAssertEqual(tap["view"]?["h"]?.intValue, 852)
        let chrome = try XCTUnwrap(ev.first { $0["type"]?.stringValue == "ui.long_press" })
        XCTAssertNil(chrome["pos"]?["docY"])
        XCTAssertNil(chrome["view"])
        // Half a frame (a view without docY) is never sent.
        rig.engine.interaction(
            "ui.double_tap", target: EaTarget(element: ["key": "id/cart.row", "tag": "UITableViewCell"], x: 0.5, y: 0.47, view: view),
            props: nil, mono: rig.m, wall: rig.w)
        rig.flush()
        let half = try XCTUnwrap(rig.transport.events().first { $0["type"]?.stringValue == "ui.double_tap" })
        XCTAssertNil(half["view"])
        XCTAssertNil(half["pos"]?["docY"])
        // No key or text comes from the geometry: the key is the element's own.
        XCTAssertEqual(tap["element"]?["key"]?.stringValue, "id/cart.row")
    }

    func testGestureTimeLayoutWinsOverTheCachedHostView() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("checkout/cart")
        var t = EaTarget(element: ["key": "id/checkout.pay", "tag": "UIButton"], x: 0.5, y: 0.5)
        t.layout = EaLayout(w: 852, h: 393, direction: "rtl")  // rotated and RTL; the host still says 393x852 ltr
        rig.engine.interaction("ui.tap", target: t, props: nil, mono: rig.m, wall: rig.w)
        rig.tap()
        rig.flush()
        let taps = rig.transport.events().filter { $0["type"]?.stringValue == "ui.tap" }
        XCTAssertEqual(taps.count, 2)
        XCTAssertEqual(taps[0]["layoutRev"]?.stringValue?.split(separator: ":", omittingEmptySubsequences: false).dropFirst().joined(separator: ":"), "rtl:landscape:<1024")
        XCTAssertEqual(taps[1]["layoutRev"]?.stringValue?.split(separator: ":", omittingEmptySubsequences: false).dropFirst().joined(separator: ":"), "ltr:portrait:<480")
    }
}
