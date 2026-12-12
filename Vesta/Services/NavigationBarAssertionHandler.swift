import Foundation
import OSLog
import UIKit

/// Keeps iOS 27 from ending Vesta over a navigation bar it could skip (#114).
///
/// UIKit asserts when a visible bar is laid out while its top item belongs to another visible bar. Vesta puts no item
/// into two bars itself, and which screen change does it is not known yet. UIKit reports the assertion through the
/// thread's `NSAssertionHandler`. When the handler returns, it skips that layout pass, which is also all it does, with
/// a log message, for apps built with an SDK older than iOS 17. This handler returns for a navigation bar's layout
/// only; every other assertion still raises.
final class NavigationBarAssertionHandler: NSAssertionHandler {
    private static let log = Logger(subsystem: "ie.klatt.vesta", category: "navigation")

    /// `NSAssertionHandler` reports failures through a variadic method, which Swift can't override. The override is
    /// added at runtime and reads only the fixed arguments.
    private typealias Report = @convention(block) (NSAssertionHandler, Selector, AnyObject, NSString, Int, NSString) -> Void
    static let report = NSSelectorFromString("handleFailureInMethod:object:file:lineNumber:description:")
    private static let isOverridden: Bool = {
        let body: Report = { _, method, object, file, line, description in
            handle(method: method, object: object, file: file as String, line: line, description: description as String)
        }
        guard let original = class_getInstanceMethod(NSAssertionHandler.self, report) else { return false }
        return class_addMethod(NavigationBarAssertionHandler.self, report, imp_implementationWithBlock(body),
                               method_getTypeEncoding(original))
    }()

    /// UIKit lays out on the main thread, and an assertion handler belongs to one thread.
    @MainActor
    static func install() {
        guard isOverridden else { return }
        Thread.current.threadDictionary[NSAssertionHandlerKey] = NavigationBarAssertionHandler()
    }

    static func isSkippable(method: Selector, object: AnyObject) -> Bool {
        object is UINavigationBar && method == #selector(UIView.layoutSubviews)
    }

    private static func handle(method: Selector, object: AnyObject, file: String, line: Int, description: String) {
        if isSkippable(method: method, object: object) {
            log.fault("Skipped a navigation bar layout: \(file, privacy: .public):\(line, privacy: .public)")
            return
        }
        // As the default handler, but without the description's arguments, which are out of reach here.
        NSException(name: .internalInconsistencyException,
                    reason: "\(description) (\(type(of: object)) \(method), \(file):\(line))").raise()
    }
}
