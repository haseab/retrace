import AppKit
import XCTest
@testable import Retrace

@MainActor
final class NativeSettingsRoutingTests: XCTestCase {
    func testNativeSettingsWindowClosesAndRoutesOnceWhenContentIsReattached() async {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        let routed = expectation(description: "Open dashboard settings")
        var routes = 0
        var closes = 0
        let observation = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in closes += 1 }
        defer { NotificationCenter.default.removeObserver(observation) }
        let host = NativeSettingsRouteHost {
            routes += 1
            routed.fulfill()
        }
        window.contentView = host
        window.contentView = NSView()
        window.contentView = host
        await fulfillment(of: [routed], timeout: 2)
        XCTAssertEqual(routes, 1)
        XCTAssertEqual(closes, 1, "The empty native window must close, not remain behind the real settings")
        XCTAssertFalse(window.isRestorable)
    }
}
