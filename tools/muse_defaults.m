#import <Foundation/Foundation.h>

// Injected into each Reynard clone. Runs before the Swift app reads its
// preferences: start on the last tab, and make brand-new tabs open muse.ai.
__attribute__((constructor))
static void musedock_defaults_init(void) {
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:@"lastTab" forKey:@"default.HomepageSettings.openingScreen"];
        [defaults setObject:@"customURL" forKey:@"default.NewTabSettings.newTabDisplayOption"];
        [defaults setObject:@"https://muse.ai/" forKey:@"default.NewTabSettings.customNewTabURL"];
        [defaults synchronize];
    }
}
