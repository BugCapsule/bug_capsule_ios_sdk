import XCTest

@testable import BugCapsule

/// r2-contract v0.16 / D152 (EA-57c): repeated rows get a template key. Pure; runs on macOS and the simulator.
/// Synthetic view chains only.
final class ExperienceRowKeyTests: XCTestCase {
    typealias N = EaRowKey.Node

    // window > root view > table (id/cart.list) > cell (slot n, a shared or per-row id) > content view > button
    private func cellChain(slot: Int, cellId: String? = nil, button: Bool = true) -> [N] {
        var c: [N] = []
        // A tap on the row's text resolves to the cell itself (the cell is the element); a button stays the element.
        if button {
            c.append(N(.other, "UIButton", 1, id: "id/buy-8812"))
            c.append(N(.other, "UITableViewCellContentView", 0))
        }
        c.append(N(.cell, "UITableViewCell", slot, id: cellId))
        c.append(N(.list, "UITableView", 0, id: "id/cart.list"))
        c.append(N(.other, "UIView", 0))
        return c
    }

    func testRowsShareOneTemplateKeyWhateverTheSlot() {
        let keys = Set((0..<12).map { EaRowKey.key(cellChain(slot: $0, button: false)) })
        XCTAssertEqual(keys, ["id/cart.list>UITableViewCell[*]"])
    }

    func testPerRowAndSharedIdentifiersNeverReachTheKey() {
        let a = EaRowKey.key(cellChain(slot: 3, cellId: "id/row-4411"))
        let b = EaRowKey.key(cellChain(slot: 7, cellId: "id/productCell"))
        XCTAssertEqual(a, b)
        XCTAssertFalse(a!.contains("4411") || a!.contains("productCell") || a!.contains("buy"))
    }

    func testAControlInACellKeepsItsOwnPathBelowTheStar() {
        XCTAssertEqual(
            EaRowKey.key(cellChain(slot: 5)), "id/cart.list>UITableViewCell[*]>UITableViewCellContentView[0]>UIButton[1]")
    }

    func testOnlyTheNearestStepsBelowTheCellAreKept() {
        var chain = (0..<9).map { N(.other, "UIView", $0) }
        chain += [N(.cell, "UICollectionViewCell", 2), N(.list, "UICollectionView", 0)]
        let key = EaRowKey.key(chain)!
        XCTAssertEqual(key.split(separator: ">").count, 1 + 1 + EaRowKey.maxBelow)
        XCTAssertTrue(key.hasSuffix(">UIView[0]"))
        XCTAssertTrue(key.hasPrefix("UICollectionView[0]>UICollectionViewCell[*]>UIView[5]"))
    }

    func testAListInsideACellIsATemplateToo() {
        // A horizontal collection (no id) inside table row n: no outer slot index anywhere.
        func chain(_ outer: Int, _ inner: Int) -> [N] {
            [
                N(.cell, "UICollectionViewCell", inner), N(.list, "UICollectionView", 0, id: "id/carousel-\(outer)"),
                N(.other, "UITableViewCellContentView", 0), N(.cell, "UITableViewCell", outer), N(.list, "UITableView", 0, id: "id/home"),
            ]
        }
        let keys = Set([chain(0, 1), chain(4, 3), chain(9, 0)].map { EaRowKey.key($0) })
        XCTAssertEqual(keys, ["id/home>UITableViewCell[*]>UITableViewCellContentView[0]>UICollectionView[0]>UICollectionViewCell[*]"])
    }

    func testNonListElementsAreUnchanged() {
        let plain = [N(.other, "UIButton", 0, id: "id/checkout.pay"), N(.other, "UIView", 0)]
        XCTAssertNil(EaRowKey.key(plain))
        // A cell outside any list (a cell used as a plain view) is not a row either.
        XCTAssertNil(EaRowKey.key([N(.other, "UIButton", 0), N(.cell, "UITableViewCell", 0), N(.other, "UIView", 0)]))
        // A list without a cell (its background) is not a row.
        XCTAssertNil(EaRowKey.key([N(.list, "UITableView", 0, id: "id/cart.list"), N(.other, "UIView", 0)]))
        // The structural rule matches the UIKit key: ≤ 4 steps up to the nearest identified ancestor.
        XCTAssertEqual(EaRowKey.structural([N(.other, "UIButton", 2), N(.other, "UIStackView", 0), N(.other, "UIView", 1, id: "id/pane")]),
                       "id/pane>UIStackView[0]>UIButton[2]")
        XCTAssertEqual(EaRowKey.structural((0..<6).map { N(.other, "UIView", $0) }), "UIView[3]>UIView[2]>UIView[1]>UIView[0]")
        XCTAssertEqual(EaRowKey.structural([]), "view")
    }

    func testTemplateKeysSurviveTheSharedKeyNormalizer() {
        for k in ["id/cart.list>UITableViewCell[*]", "UITableView[0]>UITableViewCell[*]>UITableViewCellContentView[0]>UIButton[1]"] {
            XCTAssertEqual(EaNormalize.elementKey(k), k)
        }
    }

    // MARK: D158 b (EA-57d): declared names inside rows

    func testDeclaredNamesInsideARowNeverBecomeTheKey() {
        let row = EaRowKey.key(cellChain(slot: 4, button: false))
        XCTAssertNotNil(row)
        let names = (0..<20).map { "row-\($0)" } + (0..<20).map { "product.sku\(4000 + $0)" }
            + ["feed.row", "3F2504E0-4F89-11D3-9A0C-0305E82C3301", "", "id/x", "a b \(Canaries.secret)"]
        let keys = Set(names.map { EaRowKey.markerKey(declared: $0, row: row) })
        XCTAssertEqual(keys, [row!])
        for k in keys { XCTAssertFalse(k.contains("row-") || k.contains("sku") || k.contains("feed") || k.contains("3F25") || k.contains("CANARY"), k) }
    }

    func testDeclaredNamesOutsideListsAreUnchanged() {
        for n in ["checkout.pay", "feed.row.2", "row-7"] { XCTAssertEqual(EaRowKey.markerKey(declared: n, row: nil), "id/" + n) }
    }

    // MARK: D165 b (EA-57e): keys fit the cap

    func testKeysUnderTheCapAreUnchanged() {
        let steps = ["id/cart.list", "UITableViewCell[*]", "UITableViewCellContentView[0]", "UIButton[1]"]
        XCTAssertEqual(EaKeyFit.join(steps), steps.joined(separator: ">"))
        let exact = [String(repeating: "a", count: 100), String(repeating: "b", count: 99)]  // 200 units with the `>`
        XCTAssertEqual(EaKeyFit.join(exact), exact.joined(separator: ">"))
        XCTAssertEqual(EaRowKey.key(cellChain(slot: 5)), "id/cart.list>UITableViewCell[*]>UITableViewCellContentView[0]>UIButton[1]")
    }

    func testMangledSwiftUIClassesAreOneToken() {
        XCTAssertEqual(EaKeyFit.className("_TtGC7SwiftUI21UIKitPlatformViewHostGVS_P10$1ca6741c417ListRepresentable__"), "SwiftUI")
        XCTAssertEqual(EaKeyFit.className("_TtC7SwiftUIP33_A34643117F00277B93DEBAB70EC0697122_UIShapeHitTestingView"), "SwiftUI")
        for n in ["SwiftUI._UIInheritedView", "UIButton", "UICollectionViewListCellContentView", "_UITableViewCellSeparatorView"] {
            XCTAssertEqual(EaKeyFit.className(n), n)
        }
    }

    /// QA EA-60i K-1: a `List` in a `NavigationStack`, title / Fav / Buy in one row (their raw template was 471 units
    /// and the cut kept none of the steps that tell them apart).
    private func navRow(_ control: Int, slot: Int) -> [N] {
        [
            N(.other, "UIView", 0), N(.other, "SwiftUI", 0), N(.other, "SwiftUI._UIInheritedView", control),
            N(.other, "SwiftUI", 0), N(.other, "_UICollectionViewListCellContentView", 0), N(.cell, "SwiftUI.ListCollectionViewCell", slot),
            N(.list, "SwiftUI.UpdateCoalescingCollectionView", 0), N(.other, "SwiftUI", 0), N(.other, "SwiftUI", 0),
            N(.other, "UIViewControllerWrapperView", 0), N(.other, "UINavigationTransitionView", 0), N(.other, "UILayoutContainerView", 0),
        ]
    }

    func testNestedControlsInOneRowKeepDistinctKeysUnderTheCap() {
        var perControl: [Set<String>] = []
        for control in 0..<3 {
            let keys = Set((0..<10).map { EaRowKey.key(navRow(control, slot: $0))! })
            XCTAssertEqual(keys.count, 1, "the same across rows")
            perControl.append(keys)
        }
        let all = perControl.map { $0.first! }
        XCTAssertEqual(Set(all).count, 3, "\(all)")
        for k in all {
            XCTAssertLessThanOrEqual(k.utf16.count, EaKeyFit.cap, k)
            XCTAssertEqual(EaNormalize.elementKey(k), k, "normalization keeps it (and does not cut it)")
        }
    }

    func testADeepPathOverTheCapIsDistinctAndDeterministic() {
        let long = (0..<14).map { "UICollectionViewCompositionalLayoutSection\($0 % 2 == 0 ? "Header" : "Footer")View[\($0 % 3)]" }
        let a = EaKeyFit.join(long + ["UIButton[0]"])
        let b = EaKeyFit.join(long + ["UIButton[1]"])
        var other = long
        other[0] = "UIStackView[4]"
        let c = EaKeyFit.join(other + ["UIButton[0]"])
        XCTAssertEqual(a, EaKeyFit.join(long + ["UIButton[0]"]))
        XCTAssertEqual(Set([a, b, c]).count, 3)
        for k in [a, b, c] {
            XCTAssertLessThanOrEqual(k.utf16.count, EaKeyFit.cap)
            XCTAssertTrue(k.hasPrefix("~"))
            // Only whole steps follow the hash: nothing is cut mid-step.
            let parts = k.split(separator: ">").map(String.init)
            XCTAssertEqual(parts[0].utf16.count, EaKeyFit.hashUnits)
            for p in parts.dropFirst() { XCTAssertTrue((long + other + ["UIButton[0]", "UIButton[1]"]).contains(p), p) }
            XCTAssertEqual(EaNormalize.elementKey(k), k)
        }
        XCTAssertTrue(a.hasSuffix(">UIButton[0]") && b.hasSuffix(">UIButton[1]"))
        // The kept tail is as long as fits.
        XCTAssertGreaterThan(a.utf16.count, EaKeyFit.cap - long[0].utf16.count - 2)
        // A single step longer than the cap: the hash of the whole key.
        let huge = EaKeyFit.join([String(repeating: "UIView", count: 40) + "[0]"])
        XCTAssertEqual(huge.utf16.count, EaKeyFit.hashUnits)
        XCTAssertEqual(EaKeyFit.hash("x"), EaKeyFit.hash("x"))
        XCTAssertNotEqual(EaKeyFit.hash("x"), EaKeyFit.hash("y"))
        XCTAssertTrue(EaKeyFit.hash("x").allSatisfy { ("a"..."z").contains($0) })
    }

    func testTheKeptTailFillsTheCapExactlyAndPlainKeysFitToo() {
        let a = String(repeating: "A", count: 50), b = String(repeating: "B", count: 95), c = String(repeating: "C", count: 94)
        let k = EaKeyFit.join([a, b, c])
        XCTAssertEqual(k, "~" + EaKeyFit.hash(a) + ">" + b + ">" + c)
        XCTAssertEqual(k.utf16.count, EaKeyFit.cap)
        // The usual structural key (no list) over the cap fits the same way.
        let chain = (0..<4).map { N(.other, "UICollectionViewCompositionalLayoutSupplementary\($0)View", $0) }
        let s = EaRowKey.structural(chain)
        XCTAssertLessThanOrEqual(s.utf16.count, EaKeyFit.cap)
        XCTAssertTrue(s.hasPrefix("~") && s.hasSuffix(">UICollectionViewCompositionalLayoutSupplementary0View[0]"), s)
    }
}
