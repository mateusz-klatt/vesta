import UIKit
import XCTest
@testable import Vesta

@MainActor
final class NavigationBarAssertionHandlerTests: XCTestCase {
    /// What ends the app on iOS 27 (#114): a visible bar is laid out while its top item belongs to another visible
    /// bar. Without the handler this test crashes there.
    func testABarWhoseItemMovedToAnotherBarIsSkipped() throws {
        NavigationBarAssertionHandler.install()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let first = UINavigationBar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        let second = UINavigationBar(frame: CGRect(x: 0, y: 100, width: 320, height: 44))
        window.addSubview(first)
        window.addSubview(second)
        window.isHidden = false
        defer { window.isHidden = true }
        let item = UINavigationItem(title: "Fixture")
        first.setItems([item], animated: false)
        window.layoutIfNeeded()
        second.setItems([item], animated: false)
        first.setNeedsLayout()
        second.setNeedsLayout()
        window.layoutIfNeeded()
        XCTAssertTrue(second.topItem === item)
    }

    func testOnlyANavigationBarsLayoutIsSkipped() {
        let layout = #selector(UIView.layoutSubviews)
        XCTAssertTrue(NavigationBarAssertionHandler.isSkippable(method: layout, object: UINavigationBar()))
        XCTAssertFalse(NavigationBarAssertionHandler.isSkippable(method: layout, object: UIToolbar()))
        XCTAssertFalse(NavigationBarAssertionHandler.isSkippable(method: #selector(UINavigationBar.pushItem), object: UINavigationBar()))
    }

    func testTheMainThreadReportsToTheHandler() throws {
        NavigationBarAssertionHandler.install()
        let handler = NSAssertionHandler.current
        XCTAssertTrue(handler is NavigationBarAssertionHandler)
        let inherited = class_getMethodImplementation(NSAssertionHandler.self, NavigationBarAssertionHandler.report)
        XCTAssertNotEqual(class_getMethodImplementation(type(of: handler), NavigationBarAssertionHandler.report), inherited)

        // The call UIKit makes, which must return for a navigation bar's layout.
        typealias Call = @convention(c) (AnyObject, Selector, Selector, AnyObject, NSString, Int, NSString) -> Void
        let report = unsafeBitCast(try XCTUnwrap(class_getMethodImplementation(type(of: handler), NavigationBarAssertionHandler.report)),
                                   to: Call.self)
        report(handler, NavigationBarAssertionHandler.report, #selector(UIView.layoutSubviews), UINavigationBar(),
               "UINavigationBar.m", 1, "fixture %@")
    }
}
