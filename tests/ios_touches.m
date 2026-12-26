// Plays the touches of SX_TOUCHES on the simulator's screen, for
// tests/ios_touches.sh, which says how they are written.
#import <XCTest/XCTest.h>

// XCUIAutomation gives a finger that turns round and a pointer that rests no public
// call, and types only into an element that it knows as a text field.
@interface XCPointerEventPath : NSObject
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(NSTimeInterval)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
- (instancetype)initForTextInput;
- (void)typeKey:(NSString *)key modifiers:(NSUInteger)modifiers atOffset:(NSTimeInterval)offset;
- (instancetype)initForMouseEventsAtLocation:(CGPoint)point;
- (void)moveMouseToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset duration:(NSTimeInterval)duration;
- (void)pressButton:(NSUInteger)button atOffset:(NSTimeInterval)offset clickCount:(NSUInteger)count;
- (void)dragWithButton:(NSUInteger)button toPoint:(CGPoint)point atOffset:(NSTimeInterval)offset duration:(NSTimeInterval)duration;
- (void)releaseButton:(NSUInteger)button atOffset:(NSTimeInterval)offset clickCount:(NSUInteger)count;
- (void)scrollWithDeltaVector:(CGVector)delta atOffset:(NSTimeInterval)offset duration:(NSTimeInterval)duration;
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

// A finger goes down at the first point, `start` seconds from now, and through
// each further one in its time. `path` is x y, then x y ms for each point.
static XCPointerEventPath *finger(NSArray<NSNumber *> *path, NSTimeInterval start, CGSize screen) {
    CGPoint at = place(path[0], path[1], screen);
    XCPointerEventPath *finger = [[XCPointerEventPath alloc] initForTouchAtPoint:at offset:start];
    NSTimeInterval now = start;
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
    [finger liftUpAtOffset:now + 0.001];
    return finger;
}

// Fingers whose paths are played together.
- (void)touch:(NSArray<XCPointerEventPath *> *)fingers {
    XCSynthesizedEventRecord *record = [[XCSynthesizedEventRecord alloc] initWithName:@"touches" interfaceOrientation:1];
    for (XCPointerEventPath *finger in fingers) [record addPointerEventPath:finger];
    NSError *error = nil;
    XCTAssertTrue([record synthesizeWithError:&error], @"%@", error);
}

// A key of a hardware keyboard: its name, or its character, and its modifiers.
static XCPointerEventPath *press(NSArray<NSString *> *words) {
    NSDictionary<NSString *, NSString *> *named = @{
        @"return": @"\n", @"tab": XCUIKeyboardKeyTab, @"space": XCUIKeyboardKeySpace, @"escape": XCUIKeyboardKeyEscape,
        @"left": XCUIKeyboardKeyLeftArrow, @"right": XCUIKeyboardKeyRightArrow, @"up": XCUIKeyboardKeyUpArrow, @"down": XCUIKeyboardKeyDownArrow,
    };
    NSDictionary<NSString *, NSNumber *> *held = @{
        @"shift": @(XCUIKeyModifierShift), @"control": @(XCUIKeyModifierControl), @"option": @(XCUIKeyModifierOption), @"command": @(XCUIKeyModifierCommand),
    };
    NSUInteger modifiers = 0;
    for (NSUInteger i = 1; i < words.count; i++) modifiers |= held[words[i]].unsignedIntegerValue;
    XCPointerEventPath *keys = [[XCPointerEventPath alloc] initForTextInput];
    [keys typeKey:named[words[0]] ?: words[0] modifiers:modifiers atOffset:0.0];
    return keys;
}

// The pointer of a mouse or a trackpad comes to the first point of `path`, and does
// `what` there: `hover`, `click` or `menu`, each through the further points, or
// `scroll`, whose path goes on with the way of the content and its time.
static XCPointerEventPath *pointer(NSString *what, NSArray<NSNumber *> *path, CGSize screen) {
    CGPoint at = place(path[0], path[1], screen);
    XCPointerEventPath *pointer = [[XCPointerEventPath alloc] initForMouseEventsAtLocation:at];
    [pointer moveMouseToPoint:at atOffset:0.0 duration:0.1];
    NSTimeInterval now = 0.2;
    if ([what isEqualToString:@"scroll"]) {
        [pointer scrollWithDeltaVector:CGVectorMake(-path[2].doubleValue, -path[3].doubleValue) atOffset:now duration:path[4].doubleValue / 1000.0];
        return pointer;
    }
    NSUInteger button = [what isEqualToString:@"click"] ? 1 : [what isEqualToString:@"menu"] ? 2 : 0;
    if (button != 0) [pointer pressButton:button atOffset:now clickCount:1];
    for (NSUInteger i = 2; i + 2 < path.count; i += 3) {
        CGPoint to = place(path[i], path[i + 1], screen);
        NSTimeInterval time = path[i + 2].doubleValue / 1000.0;
        if (button != 0) [pointer dragWithButton:button toPoint:to atOffset:now duration:time];
        else [pointer moveMouseToPoint:to atOffset:now duration:time];
        now += time;
    }
    if (button != 0) [pointer releaseButton:button atOffset:now + 0.1 clickCount:1];
    return pointer;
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
        } else if ([what isEqualToString:@"until"]) {
            // For 30 seconds.
            NSInteger found = 0;
            for (int i = 0; i < 300 && found < words[0].integerValue; i++) {
                [NSThread sleepForTimeInterval:0.1];
                found = 0;
                NSString *log = [NSString stringWithContentsOfFile:env[@"SX_TOUCHES_LOG"] encoding:NSUTF8StringEncoding error:nil];
                for (NSString *said in [log componentsSeparatedByString:@"\n"]) found += [said hasPrefix:words[1]];
            }
            XCTAssertTrue(found >= words[0].integerValue, @"the app does not say: %@", line);
        } else if ([what isEqualToString:@"key"]) {
            // A letter is a key, and Return a button.
            XCUIElement *button = app.keyboards.buttons[words[0]], *letter = app.keyboards.keys[words[0]];
            for (int i = 0; i < 30 && !button.exists && !letter.exists; i++) [NSThread sleepForTimeInterval:0.1];
            CGRect key = (button.exists ? button : letter).frame;
            NSArray<NSNumber *> *path = @[@(CGRectGetMidX(key)), @(CGRectGetMidY(key)), @(CGRectGetMidX(key)), @(CGRectGetMidY(key)), @60];
            [self touch:@[finger(path, 0.0, screen)]];
        } else if ([what isEqualToString:@"press"]) {
            [self touch:@[press(words)]];
        } else if ([what isEqualToString:@"type"]) {
            NSString *text = [words componentsJoinedByString:@" "];
            for (NSUInteger i = 0; i < text.length; i++) {
                unichar c = [text characterAtIndex:i];
                [self touch:@[press(@[c == ' ' ? @"space" : [NSString stringWithCharacters:&c length:1]])]];
            }
        } else if ([@[@"hover", @"click", @"menu", @"scroll"] containsObject:what]) {
            NSMutableArray<NSNumber *> *path = [NSMutableArray array];
            for (NSString *word in words) [path addObject:@(word.doubleValue)];
            [self touch:@[pointer(what, path, screen)]];
        } else if ([what isEqualToString:@"touch"]) {
            NSMutableArray<XCPointerEventPath *> *fingers = [NSMutableArray array];
            for (NSString *one in [[words componentsJoinedByString:@" "] componentsSeparatedByString:@"+"]) {
                NSMutableArray<NSNumber *> *path = [NSMutableArray array];
                for (NSString *word in [one componentsSeparatedByString:@" "]) if (word.length > 0) [path addObject:@(word.doubleValue)];
                NSTimeInterval start = 0.0;
                if (fingers.count > 0) {
                    start = path[0].doubleValue / 1000.0;
                    [path removeObjectAtIndex:0];
                }
                [fingers addObject:finger(path, start, screen)];
            }
            [self touch:fingers];
        } else {
            XCTFail(@"no such line: %@", line);
        }
    }
}

@end
