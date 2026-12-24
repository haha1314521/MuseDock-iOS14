#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Starts a lightweight main-queue timer that removes Reynard's browser chrome
// (address bar / toolbars / tab bar) and expands the web content to fill the
// screen, so the app feels like a standalone multi-account app.
void MDInstallFullscreenChromeHider(void);

NS_ASSUME_NONNULL_END
