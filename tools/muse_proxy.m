#import "muse_proxy.h"

#import <Security/Security.h>
#import <Security/SecureTransport.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <sys/socket.h>
#import <sys/types.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <poll.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <stdio.h>

static NSString * const kMDProxyEnabledKey = @"musedock.proxy.enabled";
static NSString * const kMDProxyTypeKey = @"musedock.proxy.type";
static NSString * const kMDProxyHostKey = @"musedock.proxy.host";
static NSString * const kMDProxyPortKey = @"musedock.proxy.port";
static NSString * const kMDProxyUserKey = @"musedock.proxy.user";
static NSString * const kMDProxyTLSKey = @"musedock.proxy.tls";
static NSString * const kMDProxyPasswordFallbackKey = @"musedock.proxy.passwordFallback";

NSNotificationName const MDProxySettingsDidChangeNotification = @"MuseDockProxySettingsDidChange";

static NSString * const kMDKeychainService = @"com.haha1314521.musedock.proxy";
static NSString * const kMDKeychainAccount = @"password";

static NSString *MDTrim(NSString *value) {
    if (!value) {
        return @"";
    }
    return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - Keychain / settings

static NSString *MDPasswordFromKeychain(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMDKeychainService,
        (__bridge id)kSecAttrAccount: kMDKeychainAccount,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result) {
        NSData *data = (__bridge_transfer NSData *)result;
        NSString *value = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        return value ?: @"";
    }
    return @"";
}

// Returns YES if the password round-tripped through Keychain.
static BOOL MDSavePasswordToKeychain(NSString *password) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMDKeychainService,
        (__bridge id)kSecAttrAccount: kMDKeychainAccount,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    if (password.length == 0) {
        return YES;
    }
    NSDictionary *add = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kMDKeychainService,
        (__bridge id)kSecAttrAccount: kMDKeychainAccount,
        (__bridge id)kSecValueData: [password dataUsingEncoding:NSUTF8StringEncoding],
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    };
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    if (status != errSecSuccess) {
        return NO;
    }
    return [MDPasswordFromKeychain() isEqualToString:password];
}

@implementation MDProxySettings

+ (instancetype)load {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    MDProxySettings *settings = [[MDProxySettings alloc] init];
    settings.enabled = [defaults boolForKey:kMDProxyEnabledKey];
    settings.type = (MDProxyType)[defaults integerForKey:kMDProxyTypeKey];
    settings.host = [defaults stringForKey:kMDProxyHostKey] ?: @"";
    settings.port = [defaults integerForKey:kMDProxyPortKey];
    settings.username = [defaults stringForKey:kMDProxyUserKey] ?: @"";
    settings.useTLS = [defaults boolForKey:kMDProxyTLSKey];
    NSString *password = MDPasswordFromKeychain();
    if (password.length == 0) {
        password = [defaults stringForKey:kMDProxyPasswordFallbackKey] ?: @"";
    }
    settings.password = password;
    return settings;
}

- (id)copyWithZone:(NSZone *)zone {
    MDProxySettings *copy = [[MDProxySettings alloc] init];
    copy.enabled = self.enabled;
    copy.type = self.type;
    copy.host = self.host;
    copy.port = self.port;
    copy.username = self.username;
    copy.password = self.password;
    copy.useTLS = self.useTLS;
    return copy;
}

- (BOOL)isValid {
    NSString *trimmed = MDTrim(self.host);
    if (trimmed.length == 0 || self.port < 1 || self.port > 65535) {
        return NO;
    }
    if (self.type != MDProxyTypeHTTP && self.type != MDProxyTypeSOCKS5) {
        return NO;
    }
    return YES;
}

- (void)save {
    self.host = MDTrim(self.host ?: @"");
    self.username = MDTrim(self.username ?: @"");
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:self.enabled forKey:kMDProxyEnabledKey];
    [defaults setInteger:self.type forKey:kMDProxyTypeKey];
    [defaults setObject:self.host forKey:kMDProxyHostKey];
    [defaults setInteger:self.port forKey:kMDProxyPortKey];
    [defaults setObject:self.username forKey:kMDProxyUserKey];
    [defaults setBool:self.useTLS forKey:kMDProxyTLSKey];
    NSString *password = self.password ?: @"";
    if (!MDSavePasswordToKeychain(password)) {
        if (password.length > 0) {
            [defaults setObject:password forKey:kMDProxyPasswordFallbackKey];
        } else {
            [defaults removeObjectForKey:kMDProxyPasswordFallbackKey];
        }
    } else {
        [defaults removeObjectForKey:kMDProxyPasswordFallbackKey];
    }
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:MDProxySettingsDidChangeNotification object:nil];
}

@end

#pragma mark - Low-level socket helpers

typedef struct {
    int fd;
    SSLContextRef ssl;
} MDStream;

static int MDPollWait(int fd, short events, int timeoutMs) {
    if (timeoutMs < 0) {
        timeoutMs = 0;
    }
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = events;
    pfd.revents = 0;
    for (;;) {
        int r = poll(&pfd, 1, timeoutMs);
        if (r < 0 && errno == EINTR) {
            continue;
        }
        if (r < 0) {
            return -1;
        }
        if (r == 0) {
            return 0;
        }
        if (pfd.revents & (events | POLLHUP | POLLERR | POLLNVAL)) {
            return 1;
        }
        return 0;
    }
}

static ssize_t MDReadFd(int fd, void *buf, size_t len, int timeoutMs) {
    double deadline = CFAbsoluteTimeGetCurrent() + timeoutMs / 1000.0;
    for (;;) {
        ssize_t n = recv(fd, buf, len, 0);
        if (n >= 0) {
            return n;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                return -2;
            }
            int ready = MDPollWait(fd, POLLIN, remain);
            if (ready == 0) {
                return -2;
            }
            if (ready < 0) {
                return -1;
            }
            continue;
        }
        return -1;
    }
}

static BOOL MDWriteAllFd(int fd, const void *buf, size_t len, int timeoutMs) {
    double deadline = CFAbsoluteTimeGetCurrent() + timeoutMs / 1000.0;
    size_t offset = 0;
    while (offset < len) {
        ssize_t n = send(fd, (const char *)buf + offset, len - offset, 0);
        if (n > 0) {
            offset += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                return NO;
            }
            int ready = MDPollWait(fd, POLLOUT, remain);
            if (ready <= 0) {
                return NO;
            }
            continue;
        }
        return NO;
    }
    return YES;
}

static OSStatus MDSSLReadCallback(SSLConnectionRef connection, void *data, size_t *dataLength) {
    int fd = (int)(intptr_t)connection;
    ssize_t n = recv(fd, data, *dataLength, 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            *dataLength = 0;
            return errSSLWouldBlock;
        }
        *dataLength = 0;
        return errSecIO;
    }
    *dataLength = (size_t)n;
    return n == 0 ? errSSLClosedGraceful : noErr;
}

static OSStatus MDSSLWriteCallback(SSLConnectionRef connection, const void *data, size_t *dataLength) {
    int fd = (int)(intptr_t)connection;
    ssize_t n = send(fd, data, *dataLength, 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            *dataLength = 0;
            return errSSLWouldBlock;
        }
        *dataLength = 0;
        return errSecIO;
    }
    *dataLength = (size_t)n;
    return noErr;
}

static BOOL MDStreamEnableTLS(MDStream *stream, NSString *peerHost, int timeoutMs) {
    SSLContextRef ctx = SSLCreateContext(kCFAllocatorDefault, kSSLClientSide, kSSLStreamType);
    if (!ctx) {
        return NO;
    }
    SSLSetIOFuncs(ctx, MDSSLReadCallback, MDSSLWriteCallback);
    SSLSetConnection(ctx, (SSLConnectionRef)(intptr_t)stream->fd);
    SSLSetProtocolVersionMin(ctx, kTLSProtocol12);
    if (peerHost.length > 0) {
        const char *host = peerHost.UTF8String;
        SSLSetPeerDomainName(ctx, host, strlen(host));
    }
    double deadline = CFAbsoluteTimeGetCurrent() + timeoutMs / 1000.0;
    for (;;) {
        OSStatus status = SSLHandshake(ctx);
        if (status == noErr) {
            break;
        }
        if (status == errSSLWouldBlock) {
            int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                CFRelease(ctx);
                return NO;
            }
            int ready = MDPollWait(stream->fd, POLLIN | POLLOUT, remain);
            if (ready <= 0) {
                CFRelease(ctx);
                return NO;
            }
            continue;
        }
        CFRelease(ctx);
        return NO;
    }
    stream->ssl = ctx;
    return YES;
}

static void MDStreamClose(MDStream *stream) {
    if (!stream) {
        return;
    }
    if (stream->ssl) {
        SSLClose(stream->ssl);
        CFRelease(stream->ssl);
        stream->ssl = NULL;
    }
    if (stream->fd >= 0) {
        close(stream->fd);
        stream->fd = -1;
    }
    free(stream);
}

static ssize_t MDStreamRead(MDStream *stream, void *buf, size_t len, int timeoutMs) {
    double deadline = CFAbsoluteTimeGetCurrent() + timeoutMs / 1000.0;
    for (;;) {
        if (!stream->ssl) {
            ssize_t n = recv(stream->fd, buf, len, 0);
            if (n >= 0) {
                return n;
            }
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
                if (remain <= 0) {
                    return -2;
                }
                int ready = MDPollWait(stream->fd, POLLIN, remain);
                if (ready == 0) {
                    return -2;
                }
                if (ready < 0) {
                    return -1;
                }
                continue;
            }
            return -1;
        }

        size_t processed = 0;
        OSStatus status = SSLRead(stream->ssl, buf, len, &processed);
        if (processed > 0) {
            return (ssize_t)processed;
        }
        if (status == noErr) {
            return 0;
        }
        if (status == errSSLWouldBlock) {
            int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                return -2;
            }
            int ready = MDPollWait(stream->fd, POLLIN, remain);
            if (ready == 0) {
                return -2;
            }
            if (ready < 0) {
                return -1;
            }
            continue;
        }
        if (status == errSSLClosedGraceful || status == errSSLClosedNoNotify) {
            return 0;
        }
        return -1;
    }
}

static BOOL MDStreamWriteAll(MDStream *stream, const void *buf, size_t len, int timeoutMs) {
    double deadline = CFAbsoluteTimeGetCurrent() + timeoutMs / 1000.0;
    size_t offset = 0;
    while (offset < len) {
        if (!stream->ssl) {
            ssize_t n = send(stream->fd, (const char *)buf + offset, len - offset, 0);
            if (n > 0) {
                offset += (size_t)n;
                continue;
            }
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
                if (remain <= 0) {
                    return NO;
                }
                int ready = MDPollWait(stream->fd, POLLOUT, remain);
                if (ready <= 0) {
                    return NO;
                }
                continue;
            }
            return NO;
        }

        size_t processed = 0;
        OSStatus status = SSLWrite(stream->ssl, (const char *)buf + offset, len - offset, &processed);
        offset += processed;
        if (offset >= len) {
            return YES;
        }
        if (status == errSSLWouldBlock) {
            int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                return NO;
            }
            int ready = MDPollWait(stream->fd, POLLOUT, remain);
            if (ready <= 0) {
                return NO;
            }
            continue;
        }
        if (status != noErr) {
            return NO;
        }
    }
    return YES;
}

static BOOL MDStreamReadExact(MDStream *stream, void *buf, size_t len, int timeoutMs) {
    unsigned char *out = (unsigned char *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = MDStreamRead(stream, out + got, len - got, timeoutMs);
        if (n > 0) {
            got += (size_t)n;
            continue;
        }
        return NO;
    }
    return YES;
}

static NSData *MDStreamReadHeader(MDStream *stream, int timeoutMs) {
    NSMutableData *data = [NSMutableData data];
    for (;;) {
        if (data.length > 32768) {
            return nil;
        }
        unsigned char byte = 0;
        ssize_t n = MDStreamRead(stream, &byte, 1, timeoutMs);
        if (n != 1) {
            return nil;
        }
        [data appendBytes:&byte length:1];
        if (data.length >= 4) {
            const unsigned char *bytes = (const unsigned char *)data.bytes;
            size_t len = data.length;
            if (bytes[len - 4] == '\r' && bytes[len - 3] == '\n' &&
                bytes[len - 2] == '\r' && bytes[len - 1] == '\n') {
                return data;
            }
        }
    }
}

static NSData *MDReadFdHeader(int fd, int timeoutMs) {
    NSMutableData *data = [NSMutableData data];
    for (;;) {
        if (data.length > 65536) {
            return nil;
        }
        unsigned char byte = 0;
        ssize_t n = MDReadFd(fd, &byte, 1, timeoutMs);
        if (n != 1) {
            return nil;
        }
        [data appendBytes:&byte length:1];
        if (data.length >= 4) {
            const unsigned char *bytes = (const unsigned char *)data.bytes;
            size_t len = data.length;
            if (bytes[len - 4] == '\r' && bytes[len - 3] == '\n' &&
                bytes[len - 2] == '\r' && bytes[len - 1] == '\n') {
                return data;
            }
        }
    }
}

static int MDConnectTCP(NSString *host, int port, int timeoutMs, NSString **errOut) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portString[16];
    snprintf(portString, sizeof(portString), "%d", port);
    struct addrinfo *result = NULL;
    int status = getaddrinfo(host.UTF8String, portString, &hints, &result);
    if (status != 0 || !result) {
        if (errOut) *errOut = @"主机域名解析不了。";
        return -1;
    }

    int lastError = 0;
    int connectedFd = -1;
    for (struct addrinfo *ai = result; ai; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) {
            continue;
        }
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int r = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (r == 0) {
            connectedFd = fd;
            break;
        }
        if (errno == EINPROGRESS) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, timeoutMs);
            if (pr > 0) {
                int soError = 0;
                socklen_t soLength = sizeof(soError);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLength);
                if (soError == 0) {
                    connectedFd = fd;
                    break;
                }
                lastError = soError;
            } else if (pr == 0) {
                lastError = ETIMEDOUT;
            } else {
                lastError = errno;
            }
        } else {
            lastError = errno;
        }
        close(fd);
    }
    freeaddrinfo(result);

    if (connectedFd < 0) {
        if (errOut) {
            if (lastError == ETIMEDOUT) {
                *errOut = @"连接超时（主机/端口不对或被网络拦）。";
            } else if (lastError == ECONNREFUSED) {
                *errOut = @"连不上代理服务器（检查主机和端口）。";
            } else if (lastError == EHOSTUNREACH || lastError == ENETUNREACH) {
                *errOut = @"连接不上代理服务器（网络不可达，检查主机或端口）。";
            } else {
                *errOut = @"连不上代理服务器（检查主机和端口）。";
            }
        }
        return -1;
    }

    int one = 1;
    setsockopt(connectedFd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    return connectedFd;
}

static MDStream *MDStreamOpenProxyTransport(MDProxySettings *cfg, int timeoutMs, NSString **errOut) {
    NSString *host = MDTrim(cfg.host ?: @"");
    if (host.length == 0 || cfg.port < 1 || cfg.port > 65535) {
        if (errOut) *errOut = @"主机或端口没填对。";
        return NULL;
    }
    int fd = MDConnectTCP(host, (int)cfg.port, timeoutMs, errOut);
    if (fd < 0) {
        return NULL;
    }
    MDStream *stream = (MDStream *)calloc(1, sizeof(MDStream));
    if (!stream) {
        close(fd);
        return NULL;
    }
    stream->fd = fd;
    if (cfg.useTLS) {
        if (!MDStreamEnableTLS(stream, host, timeoutMs)) {
            if (errOut) *errOut = @"TLS 握手失败（代理不支持 TLS 或证书不受信任）。";
            close(fd);
            free(stream);
            return NULL;
        }
    }
    return stream;
}

#pragma mark - Upstream protocols

static BOOL MDHTTPConnect(MDStream *stream, MDProxySettings *cfg, NSString *targetHost, int targetPort, NSString **errOut) {
    NSMutableString *request = [NSMutableString stringWithFormat:
        @"CONNECT %@:%d HTTP/1.1\r\nHost: %@:%d\r\nProxy-Connection: keep-alive\r\n",
        targetHost, targetPort, targetHost, targetPort];
    if (cfg.username.length > 0 || cfg.password.length > 0) {
        NSString *creds = [NSString stringWithFormat:@"%@:%@", cfg.username ?: @"", cfg.password ?: @""];
        NSString *b64 = [[creds dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
        [request appendFormat:@"Proxy-Authorization: Basic %@\r\n", b64];
    }
    [request appendString:@"\r\n"];
    NSData *requestData = [request dataUsingEncoding:NSUTF8StringEncoding];
    if (!MDStreamWriteAll(stream, requestData.bytes, requestData.length, 15000)) {
        if (errOut) *errOut = @"代理不通：请求发不出去。";
        return NO;
    }
    NSData *responseData = MDStreamReadHeader(stream, 15000);
    if (!responseData) {
        if (errOut) *errOut = @"代理不通：服务器没回应（超时）或连接被断开。";
        return NO;
    }
    NSString *head = [[NSString alloc] initWithData:responseData encoding:NSISOLatin1StringEncoding] ?: @"";
    NSString *firstLine = [head componentsSeparatedByString:@"\r\n"].firstObject ?: @"";
    NSArray<NSString *> *parts = [firstLine componentsSeparatedByString:@" "];
    int code = (parts.count >= 2) ? [parts[1] intValue] : 0;
    if (code == 200) {
        return YES;
    }
    if (code == 407) {
        if (cfg.username.length == 0 && cfg.password.length == 0) {
            if (errOut) *errOut = @"代理要求认证（407），请填写用户名和密码。";
        } else {
            if (errOut) *errOut = @"代理账号或密码不对（407）。";
        }
        return NO;
    }
    if (code > 0) {
        if (errOut) *errOut = [NSString stringWithFormat:@"代理返回 HTTP 状态码 %d。", code];
    } else {
        if (errOut) *errOut = @"代理不通：服务器回应不是 HTTP 状态行。";
    }
    return NO;
}

static NSString *MDSOCKS5ReplyMessage(unsigned char rep) {
    switch (rep) {
        case 1: return @"通用失败";
        case 2: return @"规则不允许";
        case 3: return @"网络不可达";
        case 4: return @"主机不可达";
        case 5: return @"连接被拒绝";
        case 6: return @"TTL 超时";
        case 7: return @"不支持的命令";
        case 8: return @"不支持的地址类型";
        default: return @"未知错误";
    }
}

static BOOL MDSOCKS5Connect(MDStream *stream, MDProxySettings *cfg, NSString *targetHost, int targetPort, NSString **errOut) {
    BOOL hasAuth = (cfg.username.length > 0 || cfg.password.length > 0);
    unsigned char greeting[4];
    size_t greetingLen = 0;
    greeting[greetingLen++] = 0x05;
    if (hasAuth) {
        greeting[greetingLen++] = 0x02;
        greeting[greetingLen++] = 0x00;
        greeting[greetingLen++] = 0x02;
    } else {
        greeting[greetingLen++] = 0x01;
        greeting[greetingLen++] = 0x00;
    }
    if (!MDStreamWriteAll(stream, greeting, greetingLen, 15000)) {
        if (errOut) *errOut = @"SOCKS5 代理请求发不出去。";
        return NO;
    }
    unsigned char selected[2];
    if (!MDStreamReadExact(stream, selected, 2, 15000)) {
        if (errOut) *errOut = @"SOCKS5 代理没回应（超时）。";
        return NO;
    }
    if (selected[0] != 0x05) {
        if (errOut) *errOut = @"代理不是有效的 SOCKS5 服务。";
        return NO;
    }
    if (selected[1] == 0xFF) {
        if (errOut) *errOut = hasAuth ? @"SOCKS5 代理不接受所选的认证方式。" : @"SOCKS5 代理要求用户名密码，请填写后重试。";
        return NO;
    }
    if (selected[1] == 0x02) {
        if (!hasAuth) {
            if (errOut) *errOut = @"SOCKS5 代理要求用户名密码。";
            return NO;
        }
        NSData *userData = [(cfg.username ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
        NSData *passData = [(cfg.password ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
        if (userData.length > 255 || passData.length > 255) {
            if (errOut) *errOut = @"SOCKS5 用户名或密码过长。";
            return NO;
        }
        NSMutableData *auth = [NSMutableData data];
        unsigned char header[2] = {0x01, (unsigned char)userData.length};
        [auth appendBytes:header length:2];
        [auth appendData:userData];
        unsigned char plen = (unsigned char)passData.length;
        [auth appendBytes:&plen length:1];
        [auth appendData:passData];
        if (!MDStreamWriteAll(stream, auth.bytes, auth.length, 15000)) {
            if (errOut) *errOut = @"SOCKS5 认证请求发不出去。";
            return NO;
        }
        unsigned char authReply[2];
        if (!MDStreamReadExact(stream, authReply, 2, 15000)) {
            if (errOut) *errOut = @"SOCKS5 代理认证无响应。";
            return NO;
        }
        if (authReply[1] != 0x00) {
            if (errOut) *errOut = @"SOCKS5 账号或密码不对。";
            return NO;
        }
    } else if (selected[1] != 0x00) {
        if (errOut) *errOut = [NSString stringWithFormat:@"SOCKS5 代理选择了不支持的认证方式（%d）。", selected[1]];
        return NO;
    }

    NSData *hostData = [targetHost dataUsingEncoding:NSUTF8StringEncoding];
    if (hostData.length == 0 || hostData.length > 255) {
        if (errOut) *errOut = @"目标主机名无效。";
        return NO;
    }
    NSMutableData *request = [NSMutableData data];
    unsigned char head[4] = {0x05, 0x01, 0x00, 0x03};
    [request appendBytes:head length:4];
    unsigned char hostLen = (unsigned char)hostData.length;
    [request appendBytes:&hostLen length:1];
    [request appendData:hostData];
    unsigned char portBytes[2] = {(unsigned char)((targetPort >> 8) & 0xFF), (unsigned char)(targetPort & 0xFF)};
    [request appendBytes:portBytes length:2];
    if (!MDStreamWriteAll(stream, request.bytes, request.length, 15000)) {
        if (errOut) *errOut = @"SOCKS5 连接请求发不出去。";
        return NO;
    }
    unsigned char reply[4];
    if (!MDStreamReadExact(stream, reply, 4, 15000)) {
        if (errOut) *errOut = @"SOCKS5 代理没回应（超时）。";
        return NO;
    }
    if (reply[0] != 0x05) {
        if (errOut) *errOut = @"SOCKS5 代理响应格式错误。";
        return NO;
    }
    size_t skip = 0;
    if (reply[3] == 0x01) {
        skip = 4 + 2;
    } else if (reply[3] == 0x04) {
        skip = 16 + 2;
    } else if (reply[3] == 0x03) {
        unsigned char domainLength = 0;
        if (!MDStreamReadExact(stream, &domainLength, 1, 15000)) {
            if (errOut) *errOut = @"SOCKS5 代理响应不完整。";
            return NO;
        }
        skip = (size_t)domainLength + 2;
    } else {
        if (errOut) *errOut = @"SOCKS5 代理响应地址类型无效。";
        return NO;
    }
    if (skip > 0) {
        unsigned char discard[300];
        if (skip > sizeof(discard) || !MDStreamReadExact(stream, discard, skip, 15000)) {
            if (errOut) *errOut = @"SOCKS5 代理响应不完整。";
            return NO;
        }
    }
    if (reply[1] != 0x00) {
        if (errOut) *errOut = [NSString stringWithFormat:@"SOCKS5 代理连接目标失败（%@）。", MDSOCKS5ReplyMessage(reply[1])];
        return NO;
    }
    return YES;
}

static MDStream *MDStreamOpenUpstream(MDProxySettings *cfg, NSString *targetHost, int targetPort, int timeoutMs, NSString **errOut) {
    MDStream *stream = MDStreamOpenProxyTransport(cfg, timeoutMs, errOut);
    if (!stream) {
        return NULL;
    }
    BOOL ok;
    if (cfg.type == MDProxyTypeSOCKS5) {
        ok = MDSOCKS5Connect(stream, cfg, targetHost, targetPort, errOut);
    } else {
        ok = MDHTTPConnect(stream, cfg, targetHost, targetPort, errOut);
    }
    if (!ok) {
        MDStreamClose(stream);
        return NULL;
    }
    return stream;
}

#pragma mark - Local relay

static int gMDListenFd = -1;
static uint16_t gMDListenPort = 0;

static BOOL MDSendHTTPError(int fd, int code, NSString *reason, NSString *message) {
    NSData *body = [(message ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    NSString *head = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
        code, reason, (unsigned long)body.length];
    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    if (!MDWriteAllFd(fd, headData.bytes, headData.length, 5000)) {
        return NO;
    }
    if (body.length > 0) {
        MDWriteAllFd(fd, body.bytes, body.length, 5000);
    }
    return YES;
}

static BOOL MDParseHostPort(NSString *target, NSString **hostOut, int *portOut) {
    if (target.length == 0) {
        return NO;
    }
    NSString *host = nil;
    int port = 443;
    if ([target hasPrefix:@"["]) {
        NSRange closeRange = [target rangeOfString:@"]"];
        if (closeRange.location == NSNotFound) {
            return NO;
        }
        host = [target substringWithRange:NSMakeRange(1, closeRange.location - 1)];
        NSString *rest = [target substringFromIndex:closeRange.location + 1];
        if ([rest hasPrefix:@":"]) {
            port = [[rest substringFromIndex:1] intValue];
        }
    } else {
        NSRange colon = [target rangeOfString:@":" options:NSBackwardsSearch];
        if (colon.location != NSNotFound) {
            host = [target substringToIndex:colon.location];
            port = [[target substringFromIndex:colon.location + 1] intValue];
        } else {
            host = target;
        }
    }
    if (host.length == 0 || port < 1 || port > 65535) {
        return NO;
    }
    if (hostOut) *hostOut = host;
    if (portOut) *portOut = port;
    return YES;
}

static void MDTunnel(int clientFd, MDStream *upstream) {
    double lastActivity = CFAbsoluteTimeGetCurrent();
    for (;;) {
        BOOL upBuffered = NO;
        if (upstream->ssl) {
            size_t buffered = 0;
            if (SSLGetBufferedReadSize(upstream->ssl, &buffered) == noErr && buffered > 0) {
                upBuffered = YES;
            }
        }
        struct pollfd pfds[2];
        pfds[0].fd = clientFd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        pfds[1].fd = upstream->fd;
        pfds[1].events = POLLIN;
        pfds[1].revents = 0;
        int pr = poll(pfds, 2, upBuffered ? 0 : 300000);
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (pr == 0 && !upBuffered) {
            break;
        }
        BOOL moved = NO;
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            char buf[16384];
            ssize_t n = recv(clientFd, buf, sizeof(buf), 0);
            if (n > 0) {
                if (!MDStreamWriteAll(upstream, buf, (size_t)n, 30000)) {
                    break;
                }
                moved = YES;
            } else if (n == 0) {
                break;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                break;
            }
        }
        if (upBuffered || (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            char buf[16384];
            ssize_t n = MDStreamRead(upstream, buf, sizeof(buf), upBuffered ? 100 : 1000);
            if (n > 0) {
                if (!MDWriteAllFd(clientFd, buf, (size_t)n, 30000)) {
                    break;
                }
                moved = YES;
            } else if (n == 0) {
                break;
            } else if (n == -1) {
                break;
            }
        }
        if (moved) {
            lastActivity = CFAbsoluteTimeGetCurrent();
        } else if (CFAbsoluteTimeGetCurrent() - lastActivity > 600.0) {
            break;
        }
    }
}

static void MDHandleProxyConnection(int clientFd, MDProxySettings *cfg) {
    int flags = fcntl(clientFd, F_GETFL, 0);
    fcntl(clientFd, F_SETFL, flags | O_NONBLOCK);
    int one = 1;
    setsockopt(clientFd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    NSData *headerData = MDReadFdHeader(clientFd, 15000);
    if (!headerData) {
        close(clientFd);
        return;
    }
    NSString *header = [[NSString alloc] initWithData:headerData encoding:NSISOLatin1StringEncoding] ?: @"";
    NSRange firstLineRange = [header rangeOfString:@"\r\n"];
    NSString *firstLine = (firstLineRange.location == NSNotFound) ? header : [header substringToIndex:firstLineRange.location];
    NSArray<NSString *> *tokens = [firstLine componentsSeparatedByString:@" "];
    if (tokens.count < 3) {
        MDSendHTTPError(clientFd, 400, @"Bad Request", @"Bad proxy request");
        close(clientFd);
        return;
    }
    NSString *method = tokens[0];
    NSString *target = tokens[1];
    NSString *version = tokens[2];
    NSString *error = nil;

    if ([method.uppercaseString isEqualToString:@"CONNECT"]) {
        NSString *targetHost = nil;
        int targetPort = 0;
        if (!MDParseHostPort(target, &targetHost, &targetPort)) {
            MDSendHTTPError(clientFd, 400, @"Bad Request", @"Bad CONNECT target");
            close(clientFd);
            return;
        }
        MDStream *upstream = MDStreamOpenUpstream(cfg, targetHost, targetPort, 15000, &error);
        if (!upstream) {
            MDSendHTTPError(clientFd, 502, @"Bad Gateway", error ?: @"Proxy connect failed");
            close(clientFd);
            return;
        }
        const char *ok = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: MuseDock\r\n\r\n";
        if (!MDWriteAllFd(clientFd, ok, strlen(ok), 5000)) {
            MDStreamClose(upstream);
            close(clientFd);
            return;
        }
        MDTunnel(clientFd, upstream);
        MDStreamClose(upstream);
        close(clientFd);
        return;
    }

    // Plain HTTP forwarding (rare; muse.ai itself is HTTPS).
    NSURLComponents *components = [NSURLComponents componentsWithString:target];
    if (!components || components.host.length == 0) {
        MDSendHTTPError(clientFd, 400, @"Bad Request", @"Only absolute http:// URLs are supported");
        close(clientFd);
        return;
    }
    NSString *targetHost = components.host;
    int targetPort = components.port ? components.port.intValue : 80;
    NSString *path = components.percentEncodedPath ?: @"/";
    if (path.length == 0) {
        path = @"/";
    }
    if (components.percentEncodedQuery.length > 0) {
        path = [path stringByAppendingFormat:@"?%@", components.percentEncodedQuery];
    }
    NSData *restData = [NSData data];
    if (firstLineRange.location != NSNotFound) {
        restData = [headerData subdataWithRange:NSMakeRange(firstLineRange.location + 2, headerData.length - firstLineRange.location - 2)];
    }
    NSString *rest = [[NSString alloc] initWithData:restData encoding:NSISOLatin1StringEncoding] ?: @"";

    MDStream *upstream = NULL;
    BOOL sendAbsolute = NO;
    if (cfg.type == MDProxyTypeSOCKS5) {
        upstream = MDStreamOpenUpstream(cfg, targetHost, targetPort, 15000, &error);
    } else {
        upstream = MDStreamOpenProxyTransport(cfg, 15000, &error);
        sendAbsolute = YES;
    }
    if (!upstream) {
        MDSendHTTPError(clientFd, 502, @"Bad Gateway", error ?: @"Proxy connect failed");
        close(clientFd);
        return;
    }

    NSString *firstOut = sendAbsolute
        ? [NSString stringWithFormat:@"%@ %@ %@\r\n", method, target, version]
        : [NSString stringWithFormat:@"%@ %@ %@\r\n", method, path, version];
    NSMutableString *out = [NSMutableString stringWithString:firstOut];
    // Strip hop-by-hop lines and terminate the upstream connection after one response.
    NSArray<NSString *> *lines = [rest componentsSeparatedByString:@"\r\n"];
    for (NSString *line in lines) {
        if (line.length == 0) {
            continue;
        }
        NSString *lower = line.lowercaseString;
        if ([lower hasPrefix:@"proxy-connection:"] || [lower hasPrefix:@"connection:"]) {
            continue;
        }
        [out appendFormat:@"%@\r\n", line];
    }
    if (sendAbsolute && (cfg.username.length > 0 || cfg.password.length > 0)) {
        NSString *creds = [NSString stringWithFormat:@"%@:%@", cfg.username ?: @"", cfg.password ?: @""];
        NSString *b64 = [[creds dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
        [out appendFormat:@"Proxy-Authorization: Basic %@\r\n", b64];
    }
    [out appendString:sendAbsolute ? @"Proxy-Connection: close\r\n\r\n" : @"Connection: close\r\n\r\n"];
    NSData *outData = [out dataUsingEncoding:NSISOLatin1StringEncoding];
    if (!MDStreamWriteAll(upstream, outData.bytes, outData.length, 15000)) {
        MDSendHTTPError(clientFd, 502, @"Bad Gateway", @"Failed to send request to proxy");
        MDStreamClose(upstream);
        close(clientFd);
        return;
    }
    for (;;) {
        char buf[8192];
        ssize_t n = MDStreamRead(upstream, buf, sizeof(buf), 30000);
        if (n > 0) {
            if (!MDWriteAllFd(clientFd, buf, (size_t)n, 30000)) {
                break;
            }
        } else if (n == 0) {
            break;
        } else if (n == -2) {
            break;
        } else {
            break;
        }
    }
    MDStreamClose(upstream);
    close(clientFd);
}

static int MDStartRelay(MDProxySettings *cfg, uint16_t *outPort) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    socklen_t addrLen = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &addrLen) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 64) != 0) {
        close(fd);
        return -1;
    }
    gMDListenFd = fd;
    gMDListenPort = ntohs(addr.sin_port);
    if (outPort) {
        *outPort = gMDListenPort;
    }
    MDProxySettings *snapshot = [cfg copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (;;) {
            int clientFd = accept(fd, NULL, NULL);
            if (clientFd < 0) {
                if (errno == EINTR) {
                    continue;
                }
                break;
            }
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                MDHandleProxyConnection(clientFd, snapshot);
            });
        }
    });
    return fd;
}

#pragma mark - Profile / user.js

NSString *MDResolveProfileDirectory(NSString *dataRoot, BOOL createIfMissing) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dataRoot withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *iniPath = [dataRoot stringByAppendingPathComponent:@"profiles.ini"];
    NSString *ini = [NSString stringWithContentsOfFile:iniPath encoding:NSUTF8StringEncoding error:nil];
    NSString *chosenPath = nil;
    if (ini.length > 0) {
        NSMutableArray<NSMutableDictionary<NSString *, NSString *> *> *sections = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSString *> *current = nil;
        for (NSString *rawLine in [ini componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *line = MDTrim(rawLine);
            if (line.length == 0) {
                continue;
            }
            if ([line hasPrefix:@"["] && [line hasSuffix:@"]"] && line.length > 2) {
                current = [NSMutableDictionary dictionary];
                [sections addObject:current];
                continue;
            }
            NSRange eq = [line rangeOfString:@"="];
            if (eq.location != NSNotFound && current) {
                NSString *key = MDTrim([line substringToIndex:eq.location]);
                NSString *value = MDTrim([line substringFromIndex:eq.location + 1]);
                current[key] = value;
            }
        }
        NSMutableDictionary<NSString *, NSString *> *chosen = nil;
        for (NSDictionary<NSString *, NSString *> *section in sections) {
            if (section[@"Path"].length > 0 && [section[@"Default"] isEqualToString:@"1"]) {
                chosen = section;
                break;
            }
        }
        if (!chosen) {
            for (NSDictionary<NSString *, NSString *> *section in sections) {
                if (section[@"Path"].length > 0 && section[@"Name"].length > 0) {
                    chosen = section;
                    break;
                }
            }
        }
        if (chosen[@"Path"].length > 0) {
            NSString *relative = chosen[@"IsRelative"];
            if (relative.length == 0 || [relative isEqualToString:@"1"]) {
                chosenPath = [dataRoot stringByAppendingPathComponent:chosen[@"Path"]];
            } else {
                chosenPath = chosen[@"Path"];
            }
        }
    }
    if (chosenPath.length == 0) {
        NSString *profilesDir = [dataRoot stringByAppendingPathComponent:@"Profiles"];
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:profilesDir error:nil];
        for (NSString *item in items) {
            BOOL isDir = NO;
            NSString *full = [profilesDir stringByAppendingPathComponent:item];
            if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
                chosenPath = full;
                break;
            }
        }
    }
    if (chosenPath.length == 0) {
        if (!createIfMissing) {
            return nil;
        }
        chosenPath = [dataRoot stringByAppendingPathComponent:@"Profiles/musedock.default"];
        [fm createDirectoryAtPath:chosenPath withIntermediateDirectories:YES attributes:nil error:nil];
        if (![fm fileExistsAtPath:iniPath]) {
            NSString *content = @"[Profile0]\nName=default\nIsRelative=1\nPath=Profiles/musedock.default\nDefault=1\n\n[General]\nStartWithLastProfile=1\nVersion=2\n";
            [content writeToFile:iniPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    } else {
        [fm createDirectoryAtPath:chosenPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return chosenPath;
}

static void MDWriteUserJS(NSString *profileDir, uint16_t relayPort) {
    if (profileDir.length == 0) {
        return;
    }
    NSString *userJS = [profileDir stringByAppendingPathComponent:@"user.js"];
    NSString *content = nil;
    if (relayPort == 0) {
        // Restore the Gecko default (follow system proxy) and clear any manual
        // prefs that a previous user.js or prefs.js may still contain.
        content = @"// Managed by MuseDock proxy settings. Do not edit.\n"
                   "user_pref(\"network.proxy.type\", 5);\n"
                   "user_pref(\"network.proxy.http\", \"\");\n"
                   "user_pref(\"network.proxy.http_port\", 0);\n"
                   "user_pref(\"network.proxy.ssl\", \"\");\n"
                   "user_pref(\"network.proxy.ssl_port\", 0);\n"
                   "user_pref(\"network.proxy.socks\", \"\");\n"
                   "user_pref(\"network.proxy.socks_port\", 0);\n"
                   "user_pref(\"network.proxy.proxy_over_tls\", false);\n";
    } else {
        content = [NSString stringWithFormat:
            @"// Managed by MuseDock proxy settings. Do not edit.\n"
             "user_pref(\"network.proxy.type\", 1);\n"
             "user_pref(\"network.proxy.http\", \"127.0.0.1\");\n"
             "user_pref(\"network.proxy.http_port\", %d);\n"
             "user_pref(\"network.proxy.ssl\", \"127.0.0.1\");\n"
             "user_pref(\"network.proxy.ssl_port\", %d);\n"
             "user_pref(\"network.proxy.share_proxy_settings\", true);\n"
             "user_pref(\"network.proxy.socks\", \"\");\n"
             "user_pref(\"network.proxy.socks_port\", 0);\n"
             "user_pref(\"network.proxy.proxy_over_tls\", false);\n",
            (int)relayPort, (int)relayPort];
    }
    // First-start / background work that competes with the very first Muse
    // login page load on a brand-new profile. These are plain Gecko prefs
    // in our own user.js (no extension state copied from other accounts).
    content = [content stringByAppendingString:
        @"// MuseDock: reduce first-start and background network work\n"
         "user_pref(\"browser.safebrowsing.malware.enabled\", false);\n"
         "user_pref(\"browser.safebrowsing.phishing.enabled\", false);\n"
         "user_pref(\"browser.safebrowsing.downloads.enabled\", false);\n"
         "user_pref(\"browser.safebrowsing.downloads.remote.enabled\", false);\n"
         "user_pref(\"browser.safebrowsing.blockedURIs.enabled\", false);\n"
         "user_pref(\"browser.safebrowsing.provider.google.gethashURL\", \"\");\n"
         "user_pref(\"browser.safebrowsing.provider.google4.gethashURL\", \"\");\n"
         "user_pref(\"browser.safebrowsing.provider.google.updateURL\", \"\");\n"
         "user_pref(\"browser.safebrowsing.provider.google4.updateURL\", \"\");\n"
         "user_pref(\"browser.safebrowsing.provider.mozilla.gethashURL\", \"\");\n"
         "user_pref(\"browser.safebrowsing.provider.mozilla.updateURL\", \"\");\n"
         "user_pref(\"toolkit.telemetry.enabled\", false);\n"
         "user_pref(\"toolkit.telemetry.unified\", false);\n"
         "user_pref(\"datareporting.healthreport.uploadEnabled\", false);\n"
         "user_pref(\"datareporting.policy.dataSubmissionEnabled\", false);\n"
         "user_pref(\"browser.ping-centre.telemetry\", false);\n"
         "user_pref(\"browser.newtabpage.activity-stream.telemetry\", false);\n"
         "user_pref(\"browser.discovery.enabled\", false);\n"
         "user_pref(\"extensions.getAddons.cache.enabled\", false);\n"
         "user_pref(\"extensions.update.enabled\", false);\n"
         "user_pref(\"app.update.enabled\", false);\n"
         "user_pref(\"network.captive-portal-service.enabled\", false);\n"
         "user_pref(\"network.connectivity-service.enabled\", false);\n"
         "user_pref(\"network.prefetch-next\", false);\n"];
    NSString *existing = [NSString stringWithContentsOfFile:userJS encoding:NSUTF8StringEncoding error:nil];
    if ([existing isEqualToString:content]) {
        return;
    }
    [content writeToFile:userJS atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

void MDProxyResetProfileProxyPrefs(NSString *profileDir) {
    MDWriteUserJS(profileDir, 0);
}

static uint16_t gMDLastRelayPort = 0;

uint16_t MDProxyRelayPort(void) {
    return gMDLastRelayPort;
}

void MDProxyPrepareForSlot(NSString *slotRoot) {
    @autoreleasepool {
        // Our pre-created legacy profile must be honored even if the Gecko build
        // enables dedicated profiles.
        setenv("MOZ_LEGACY_PROFILES", "1", 1);
        MDProxySettings *cfg = [MDProxySettings load];
        NSString *dataRoot = [slotRoot stringByAppendingPathComponent:@"data/.mozilla/firefox"];
        BOOL wantProxy = cfg.enabled && [cfg isValid];
        if (!wantProxy) {
            // Create only the empty legacy profile + our own user.js prefs
            // (never add-on metadata from another account). This lets a new
            // slot pick up the lightweight startup prefs before Gecko's first
            // run and still install its own readerview extension normally.
            NSString *profileDir = MDResolveProfileDirectory(dataRoot, YES);
            MDWriteUserJS(profileDir, 0);
            return;
        }
        NSString *profileDir = MDResolveProfileDirectory(dataRoot, YES);
        uint16_t relayPort = 0;
        if (MDStartRelay(cfg, &relayPort) < 0) {
            relayPort = 0;
        }
        gMDLastRelayPort = relayPort;
        MDWriteUserJS(profileDir, relayPort);
    }
}

void MDProxyTest(MDProxySettings *settings, void (^completion)(BOOL ok, NSString *message, double latencyMs)) {
    MDProxySettings *snapshot = [settings copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        double start = CFAbsoluteTimeGetCurrent();
        if (![snapshot isValid]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, @"主机或端口没填对，代理未启用。", 0.0);
            });
            return;
        }
        NSString *error = nil;
        MDStream *stream = MDStreamOpenUpstream(snapshot, @"muse.ai", 443, 15000, &error);
        if (!stream) {
            NSString *message = error ?: @"代理不通。";
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, message, 0.0);
            });
            return;
        }
        MDStreamClose(stream);
        double latency = (CFAbsoluteTimeGetCurrent() - start) * 1000.0;
        NSString *message = [NSString stringWithFormat:@"代理通，延迟约 %.0f ms。", latency];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(YES, message, latency);
        });
    });
}
