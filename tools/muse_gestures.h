#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Two-finger shortcut gestures on the Reynard browser window:
//   - two-finger tap          : reload page
//   - two-finger swipe right  : go forward
//   - two-finger swipe left   : go back
// Works even though the browser toolbars are hidden; shows a brief HUD toast.
void MDInstallNavigationGestures(void);

// Brief HUD message used by other MuseDock features (e.g. save-to-album).
void MDShowToast(NSString *text);

NS_ASSUME_NONNULL_END
