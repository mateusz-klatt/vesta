#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Keeps iOS from ending Vesta over a navigation bar layout it can skip (#114, seen on iOS 27).
///
/// UIKit asserts when a visible navigation bar is laid out while its top item belongs to another visible bar. Vesta puts
/// no item into two bars itself, and which screen change does it is not known yet. UIKit reports the assertion through
/// the thread's NSAssertionHandler. When the handler returns, it skips that layout pass, which is also all it does, with
/// a log message, for apps built with an SDK older than iOS 17.
///
/// This handler returns for that assertion only, recognized by its text, so a changed one ends the app again instead of
/// being hidden. Every other assertion goes to Foundation. It is Objective-C because the method is variadic.
@interface NavigationBarAssertionHandler : NSAssertionHandler

/// How many layout passes were skipped.
@property (nonatomic, readonly) NSInteger skippedLayouts;

/// For the calling thread. UIKit lays out on the main one.
+ (void)install;

@end

NS_ASSUME_NONNULL_END
