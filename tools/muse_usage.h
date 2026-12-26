#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const MDUsageDidChangeNotification;

// Append a line to the Caches/MuseDock/relaunch.log diagnostic log.
void MDLogRelaunch(NSString *line);

// Starts the loopback control server used by the injected page script.
// activeSlot is the slot of the current process.
void MDUsageStart(NSInteger activeSlot);

// Queue a one-shot navigation command ("reload" / "forward" / "back") for
// the page script to pick up through the loopback control server.
void MDQueueNavigationCommand(NSString *action);

// Timestamp (CFAbsoluteTime) of the latest /state poll from a loaded page.
double MDLastPageHeartbeatTime(void);

// Cached values persisted in NSUserDefaults for each slot.
double MDUsagePercentForSlot(NSInteger slot, BOOL * _Nullable hasValue);
BOOL MDUsageOnlineForSlot(NSInteger slot, BOOL * _Nullable hasValue);

NS_ASSUME_NONNULL_END
