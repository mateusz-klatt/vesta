#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>

/// Objective-C, to send the variadic message as UIKit does and to catch what it raises. No test installs the handler:
/// they all use the one the app installed at launch.
@interface NavigationBarAssertionHandlerTests : XCTestCase
@end

@implementation NavigationBarAssertionHandlerTests

- (NSAssertionHandler *)handler {
    NSAssertionHandler *handler = NSAssertionHandler.currentHandler;
    XCTAssertEqualObjects(NSStringFromClass(handler.class), @"NavigationBarAssertionHandler");
    return handler;
}

- (NSInteger)skipped {
    return [[self.handler valueForKey:@"skippedLayouts"] integerValue];
}

/// What ends the app (#114). iOS 26 and 27 both assert here; without the handler this test fails.
- (void)testABarWhoseItemMovedToAnotherBarIsSkippedAndRecovers {
    UIWindowScene *scene = (UIWindowScene *)UIApplication.sharedApplication.connectedScenes.anyObject;
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    UINavigationBar *first = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    UINavigationBar *second = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 100, 320, 44)];
    // Keeps the trailing button on the right, whatever the simulator's language.
    first.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    [window addSubview:first];
    [window addSubview:second];
    window.hidden = NO;
    UINavigationItem *item = [[UINavigationItem alloc] initWithTitle:@"Fixture"];
    first.items = @[item];
    [window layoutIfNeeded];

    NSInteger before = self.skipped;
    second.items = @[item];
    [first setNeedsLayout];
    [window layoutIfNeeded];
    XCTAssertEqual(self.skipped, before + 1, @"UIKit raised the assertion, once");

    // Its own item again: the bar lays it out, with nothing left over from the skipped pass.
    UIBarButtonItem *button = [[UIBarButtonItem alloc] initWithTitle:@"Fixture" style:UIBarButtonItemStylePlain
                                                              target:nil action:nil];
    UIView *content = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
    button.customView = content;
    UINavigationItem *own = [[UINavigationItem alloc] initWithTitle:@"Own"];
    own.rightBarButtonItem = button;
    first.items = @[own];
    [window layoutIfNeeded];
    XCTAssertEqual(self.skipped, before + 1);
    XCTAssertTrue([content isDescendantOfView:first]);
    XCTAssertGreaterThan([content convertRect:content.bounds toView:first].origin.x, 160);
    window.hidden = YES;
}

- (void)testEveryOtherAssertionStillRaisesWithItsDetails {
    NSAssertionHandler *handler = self.handler;
    UINavigationBar *bar = [[UINavigationBar alloc] init];
    NSString *shared = @"when the top item belongs to a different navigation bar. topItem = %@";
    void (^report)(SEL, id, NSString *) = ^(SEL selector, id object, NSString *format) {
        [handler handleFailureInMethod:selector object:object file:@"Fixture.m" lineNumber:7 description:format, @"item 1"];
    };
    XCTAssertNoThrow(report(@selector(layoutSubviews), bar, shared));

    XCTAssertThrowsSpecificNamed(report(@selector(layoutSubviews), [[UIToolbar alloc] init], shared),
                                 NSException, NSInternalInconsistencyException);
    XCTAssertThrowsSpecificNamed(report(@selector(sizeToFit), bar, shared), NSException, NSInternalInconsistencyException);
    XCTAssertThrowsSpecificNamed(report(@selector(layoutSubviews), bar, nil), NSException, NSInternalInconsistencyException);
    @try {
        report(@selector(layoutSubviews), bar, @"Unexpected %@");
        XCTFail(@"Another assertion in the same method was hidden");
    } @catch (NSException *exception) {
        XCTAssertEqualObjects(exception.name, NSInternalInconsistencyException);
        XCTAssertEqualObjects(exception.reason, @"Unexpected item 1");
    }
}

@end
