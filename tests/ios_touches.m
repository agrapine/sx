// Plays the touches of SX_TOUCHES on the simulator's screen, for
// tests/ios_touches.sh, which says how they are written.
#import <XCTest/XCTest.h>

// XCUIAutomation gives a finger that turns round no public call.
@interface XCPointerEventPath : NSObject
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(NSTimeInterval)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
@end

@interface XCSynthesizedEventRecord : NSObject
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(NSInteger)orientation;
- (void)addPointerEventPath:(XCPointerEventPath *)path;
- (BOOL)synthesizeWithError:(NSError **)error;
@end

// The time between two points of a finger that moves. XCUIAutomation adds the
// ones between for each frame, and hurries a finger with many points.
static const NSTimeInterval STEP = 1.0 / 30.0;

@interface Touches : XCTestCase
@end

@implementation Touches

// A point of the `screen`, from its far edge where negative.
static CGPoint place(NSNumber *x, NSNumber *y, CGSize screen) {
    return CGPointMake(x.doubleValue + (x.doubleValue < 0.0 ? screen.width : 0.0),
                       y.doubleValue + (y.doubleValue < 0.0 ? screen.height : 0.0));
}

// A finger goes down at the first point and through each further one in its
// time. `path` is x y, then x y ms for each point.
- (void)touch:(NSArray<NSNumber *> *)path on:(CGSize)screen {
    CGPoint at = place(path[0], path[1], screen);
    XCPointerEventPath *finger = [[XCPointerEventPath alloc] initForTouchAtPoint:at offset:0.0];
    NSTimeInterval now = 0.0;
    for (NSUInteger i = 2; i + 2 < path.count; i += 3) {
        CGPoint to = place(path[i], path[i + 1], screen);
        NSTimeInterval time = path[i + 2].doubleValue / 1000.0;
        for (NSTimeInterval t = STEP; t < time; t += STEP) {
            double part = t / time;
            [finger moveToPoint:CGPointMake(at.x + (to.x - at.x) * part, at.y + (to.y - at.y) * part) atOffset:now + t];
        }
        now += time;
        at = to;
        [finger moveToPoint:at atOffset:now];
    }
    [finger liftUpAtOffset:now + STEP];
    XCSynthesizedEventRecord *record = [[XCSynthesizedEventRecord alloc] initWithName:@"touches" interfaceOrientation:1];
    [record addPointerEventPath:finger];
    NSError *error = nil;
    XCTAssertTrue([record synthesizeWithError:&error], @"%@", error);
}

- (void)testTouches {
    NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
    XCUIApplication *app = [[XCUIApplication alloc] initWithBundleIdentifier:env[@"SX_TOUCHES_APP"]];
    // The runner came in front of the app.
    [app activate];
    CGSize screen = app.frame.size;
    for (NSString *line in [env[@"SX_TOUCHES"] componentsSeparatedByString:@";"]) {
        NSMutableArray<NSString *> *words = [[line componentsSeparatedByString:@" "] mutableCopy];
        [words removeObject:@""];
        if (words.count == 0) continue;
        NSString *what = words[0];
        [words removeObjectAtIndex:0];
        if ([what isEqualToString:@"wait"]) {
            [NSThread sleepForTimeInterval:words[0].doubleValue / 1000.0];
        } else if ([what isEqualToString:@"key"]) {
            CGRect key = app.keyboards.buttons[words[0]].frame;
            [self touch:@[@(CGRectGetMidX(key)), @(CGRectGetMidY(key)), @(CGRectGetMidX(key)), @(CGRectGetMidY(key)), @60] on:screen];
        } else if ([what isEqualToString:@"touch"]) {
            NSMutableArray<NSNumber *> *path = [NSMutableArray array];
            for (NSString *word in words) [path addObject:@(word.doubleValue)];
            [self touch:path on:screen];
        } else {
            XCTFail(@"no such line: %@", line);
        }
    }
}

@end
