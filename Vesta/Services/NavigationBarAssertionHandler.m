#import "NavigationBarAssertionHandler.h"
#import <UIKit/UIKit.h>
#import <os/log.h>

static NSString *const SharedItemText = @"the top item belongs to a different navigation bar";

@implementation NavigationBarAssertionHandler

+ (void)install {
    NSThread.currentThread.threadDictionary[NSAssertionHandlerKey] = [[self alloc] init];
}

- (void)handleFailureInMethod:(SEL)selector
                       object:(id)object
                         file:(NSString *)fileName
                   lineNumber:(NSInteger)line
                  description:(nullable NSString *)format, ... {
    if (selector == @selector(layoutSubviews) && [object isKindOfClass:UINavigationBar.class]
        && [format containsString:SharedItemText]) {
        _skippedLayouts += 1;
        os_log_fault(OS_LOG_DEFAULT, "Skipped a navigation bar layout: %{public}@:%ld", fileName, (long)line);
        return;
    }
    if (format == nil) {
        [super handleFailureInMethod:selector object:object file:fileName lineNumber:line description:nil];
        return;
    }
    va_list arguments;
    va_start(arguments, format);
    NSString *reason = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    [super handleFailureInMethod:selector object:object file:fileName lineNumber:line description:@"%@", reason];
}

@end
