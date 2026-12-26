// The data that UIKit exports for accessibility, for a test that runs on macOS.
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
