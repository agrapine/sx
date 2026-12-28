// What UIKit exports to an app, for a test that runs on macOS.
#include <stdint.h>

uint32_t UIAccessibilityLayoutChangedNotification = 1001;
uint32_t UIAccessibilityAnnouncementNotification = 1008;
uint32_t UIAccessibilityPageScrolledNotification = 1009;
void *UIAccessibilityNotificationVoiceOverIdentifier = 0;

uint64_t UIAccessibilityTraitButton = 1 << 0;
uint64_t UIAccessibilityTraitLink = 1 << 1;
uint64_t UIAccessibilityTraitImage = 1 << 2;
uint64_t UIAccessibilityTraitSelected = 1 << 3;
uint64_t UIAccessibilityTraitStaticText = 1 << 6;
uint64_t UIAccessibilityTraitNotEnabled = 1 << 8;
uint64_t UIAccessibilityTraitAdjustable = 1 << 12;
uint64_t UIAccessibilityTraitHeader = 1 << 16;

#define NAME(name) void *name = 0
NAME(UIAccessibilityReduceMotionStatusDidChangeNotification);
NAME(UIAccessibilityVoiceOverStatusDidChangeNotification);
NAME(UIContentSizeCategoryDidChangeNotification);
NAME(UIKeyInputDownArrow);
NAME(UIKeyInputEnd);
NAME(UIKeyInputHome);
NAME(UIKeyInputLeftArrow);
NAME(UIKeyInputPageDown);
NAME(UIKeyInputPageUp);
NAME(UIKeyInputRightArrow);
NAME(UIKeyInputUpArrow);
NAME(UIKeyboardAnimationCurveUserInfoKey);
NAME(UIKeyboardAnimationDurationUserInfoKey);
NAME(UIKeyboardFrameEndUserInfoKey);
NAME(UIKeyboardWillChangeFrameNotification);
NAME(UITextContentTypeOneTimeCode);
NAME(UITextContentTypePassword);
NAME(UITextContentTypeUsername);
NAME(UIWindowDidBecomeHiddenNotification);
NAME(UIWindowDidBecomeVisibleNotification);

void UIAccessibilityPostNotification(uint32_t notification, void *argument) {}
void *UIAccessibilityFocusedElement(void *technology) { return 0; }
_Bool UIAccessibilityIsVoiceOverRunning(void) { return 0; }

@protocol UIDocumentPickerDelegate @end
@protocol UIDropInteractionDelegate @end
@protocol UISceneDelegate @end
@protocol UITextInput @end
@protocol UIWindowSceneDelegate @end

// The object file holds only the protocols that code names.
__attribute__((used)) static void adopted(void) {
    (void)@protocol(UIDocumentPickerDelegate);
    (void)@protocol(UIDropInteractionDelegate);
    (void)@protocol(UISceneDelegate);
    (void)@protocol(UITextInput);
    (void)@protocol(UIWindowSceneDelegate);
}
