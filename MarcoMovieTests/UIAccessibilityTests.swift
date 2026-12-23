import XCTest
@testable import MarcoMovie

/// UI 基础层无障碍纯逻辑：只测布局决策，不依赖模拟器截图或系统设置。
final class UIAccessibilityTests: XCTestCase {

    func testTouchTargetNeverBelow44() {
        XCTAssertEqual(MMDesign.Layout.touchTargetSize(visual: 34), 44)
        XCTAssertEqual(MMDesign.Layout.touchTargetSize(visual: 42), 44)
        XCTAssertEqual(MMDesign.Layout.touchTargetSize(visual: 44), 44)
        XCTAssertEqual(MMDesign.Layout.touchTargetSize(visual: 54), 54)
    }

    func testDefaultLayoutTokensPreserveD4Sizes() {
        XCTAssertEqual(MMDesign.Layout.primaryButtonHeight, 54)
        XCTAssertEqual(MMDesign.Layout.rootHeaderMinHeight, 52)
        XCTAssertEqual(MMDesign.Layout.pageBottomInset, 120)
        XCTAssertEqual(MMDesign.Layout.sheetBottomInset, 32)
        XCTAssertEqual(MMDesign.Layout.emptyStateIconDiameter, 72)
    }

    func testContentWidthOnlyLimitedInRegularWidth() {
        XCTAssertEqual(
            MMDesign.Layout.contentMaxWidth(isRegularWidth: false),
            .infinity)
        XCTAssertEqual(
            MMDesign.Layout.contentMaxWidth(isRegularWidth: true),
            MMDesign.Layout.readableContentMaxWidth)
        XCTAssertEqual(
            MMDesign.Layout.contentMaxWidth(
                isRegularWidth: true,
                regularMaxWidth: MMDesign.Layout.formContentMaxWidth),
            760)
    }

    func testMediaGridColumnsAdaptToWidthAndDynamicType() {
        XCTAssertEqual(
            MMDesign.Layout.mediaGridColumnCount(
                isRegularWidth: false, isAccessibilitySize: false),
            3)
        XCTAssertEqual(
            MMDesign.Layout.mediaGridColumnCount(
                isRegularWidth: false, isAccessibilitySize: true),
            2)
        XCTAssertEqual(
            MMDesign.Layout.mediaGridColumnCount(
                isRegularWidth: true, isAccessibilitySize: false),
            5)
        XCTAssertEqual(
            MMDesign.Layout.mediaGridColumnCount(
                isRegularWidth: true, isAccessibilitySize: true),
            4)
    }

    func testSegmentedStacksForAccessibilitySizeOrManyOptions() {
        XCTAssertFalse(MMDesign.Layout.shouldStackSegmented(
            isAccessibilitySize: false, optionCount: 2))
        XCTAssertFalse(MMDesign.Layout.shouldStackSegmented(
            isAccessibilitySize: false, optionCount: 3))
        XCTAssertTrue(MMDesign.Layout.shouldStackSegmented(
            isAccessibilitySize: true, optionCount: 2))
        XCTAssertTrue(MMDesign.Layout.shouldStackSegmented(
            isAccessibilitySize: false, optionCount: 4))
    }
}
