#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const MDProxySettingsDidChangeNotification;

typedef NS_ENUM(NSInteger, MDProxyType) {
    MDProxyTypeHTTP = 0,   // HTTP/HTTPS CONNECT proxy
    MDProxyTypeSOCKS5 = 1, // SOCKS5 (remote DNS)
};

@interface MDProxySettings : NSObject <NSCopying>
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) MDProxyType type;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSInteger port;
@property (nonatomic, copy) NSString *username;
@property (nonatomic, copy) NSString *password;
@property (nonatomic, assign) BOOL useTLS;

+ (instancetype)load;
- (BOOL)isValid;
- (void)save;
@end

// Prepares the active slot's Gecko profile (profiles.ini + user.js) and starts
// the local relay when a valid proxy is enabled. Call from the dylib
// constructor before GeckoRuntime.main().
void MDProxyPrepareForSlot(NSString *slotRoot);

// Local loopback CONNECT relay port for the active slot (0 if proxy off).
uint16_t MDProxyRelayPort(void);

// Tests the proxy in the background (CONNECT/SOCKS5 tunnel to muse.ai:443).
// completion is called on the main queue.
void MDProxyTest(MDProxySettings *settings, void (^completion)(BOOL ok, NSString *message, double latencyMs));

NS_ASSUME_NONNULL_END
