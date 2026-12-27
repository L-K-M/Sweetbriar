import CoreGraphics
import XCTest

/// Interact with a row without XCUITest's scroll-to-visible step. Xcode 27
/// scrolls even an already visible row, then fails to find a hit point on the
/// list's NSScrollView. Coordinates still send real mouse events and leave
/// selection, context actions, dragging and reader opening to the app.
@MainActor
func clickRow(_ row: XCUIElement) {
    rowCoordinate(row).click()
}

@MainActor
func rightClickRow(_ row: XCUIElement) {
    rowCoordinate(row).rightClick()
}

@MainActor
func dragRow(_ row: XCUIElement, for duration: TimeInterval, to target: XCUIElement) {
    rowCoordinate(row).click(
        forDuration: duration,
        thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    )
}

@MainActor
private func rowCoordinate(_ row: XCUIElement) -> XCUICoordinate {
    XCTAssertTrue(row.waitForExistence(timeout: 10))
    return row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
}
