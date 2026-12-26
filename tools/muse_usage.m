#import "muse_usage.h"
#import "muse_proxy.h"

#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <poll.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>

NSNotificationName const MDUsageDidChangeNotification = @"MuseDockUsageDidChange";

static const int kMDPortFirst = 45789;
static const int kMDPortLast = 45798;

static NSInteger gMDActiveSlot = 1;

static NSLock *MDCommandLock(void) {
    static NSLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSLock alloc] init];
    });
    return lock;
}

static NSString *gMDPendingCommand = nil;
static volatile double gMDLastPageHeartbeat = 0.0;

double MDLastPageHeartbeatTime(void) {
    return gMDLastPageHeartbeat;
}

void MDQueueNavigationCommand(NSString *action) {
    if (action.length == 0) {
        return;
    }
    NSLock *lock = MDCommandLock();
    [lock lock];
    gMDPendingCommand = [action copy];
    [lock unlock];
}

static NSString *MDTakePendingCommand(void) {
    NSLock *lock = MDCommandLock();
    [lock lock];
    NSString *command = gMDPendingCommand;
    gMDPendingCommand = nil;
    [lock unlock];
    return command;
}

static NSString *MDUsageKey(NSString *name, NSInteger slot) {
    return [NSString stringWithFormat:@"musedock.%@.%ld", name, (long)slot];
}

static void MDPostUsageChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:MDUsageDidChangeNotification object:nil];
    });
}

static NSString *MDAutoAvatarPath(NSInteger slot) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.firstObject;
    if (base.length == 0) {
        base = [NSTemporaryDirectory() stringByAppendingPathComponent:@"MuseDock"];
    }
    return [[[base stringByAppendingPathComponent:@"MuseDock"]
             stringByAppendingPathComponent:[NSString stringWithFormat:@"slot%ld", (long)slot]]
            stringByAppendingPathComponent:@"autoavatar.jpg"];
}

static void MDDownloadAutoAvatarAttempt(NSString *urlString, NSInteger slot, BOOL useProxy);

static void MDDownloadAutoAvatar(NSString *urlString, NSInteger slot) {
    MDDownloadAutoAvatarAttempt(urlString, slot, YES);
}

static void MDDownloadAutoAvatarAttempt(NSString *urlString, NSInteger slot, BOOL useProxy) {
    NSURL *url = [NSURL URLWithString:urlString ?: @""];
    if (!url) return;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    uint16_t relay = MDProxyRelayPort();
    if (useProxy && relay > 0) {
        cfg.connectionProxyDictionary = @{
            @"HTTPEnable": @YES, @"HTTPProxy": @"127.0.0.1", @"HTTPPort": @(relay),
            @"HTTPSEnable": @YES, @"HTTPSProxy": @"127.0.0.1", @"HTTPSPort": @(relay)
        };
    }
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if ((!data || data.length == 0) && useProxy && relay > 0) {
            MDDownloadAutoAvatarAttempt(urlString, slot, NO);
            return;
        }
        if (!data || data.length == 0) return;
        UIImage *image = [UIImage imageWithData:data];
        if (!image) return;
        NSData *jpg = UIImageJPEGRepresentation(image, 0.86);
        if (!jpg) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *path = MDAutoAvatarPath(slot);
            [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                                      withIntermediateDirectories:YES attributes:nil error:nil];
            if ([jpg writeToFile:path atomically:YES]) {
                MDPostUsageChanged();
            }
        });
    }] resume];
}

static void MDHandleControlClient(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    char buffer[16384];
    size_t used = 0;
    double deadline = CFAbsoluteTimeGetCurrent() + 2.0;
    while (used < sizeof(buffer) - 1) {
        ssize_t n = recv(fd, buffer + used, sizeof(buffer) - 1 - used, 0);
        if (n > 0) {
            used += (size_t)n;
            buffer[used] = '\0';
            if (strstr(buffer, "\r\n\r\n")) {
                break;
            }
            continue;
        }
        if (n == 0) {
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            int remain = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                break;
            }
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, remain);
            if (pr <= 0) {
                break;
            }
            continue;
        }
        break;
    }
    if (used == 0) {
        close(fd);
        return;
    }
    buffer[used] = '\0';
    NSString *head = [[NSString alloc] initWithBytes:buffer length:used encoding:NSISOLatin1StringEncoding] ?: @"";
    NSString *firstLine = [head componentsSeparatedByString:@"\r\n"].firstObject ?: @"";
    NSArray<NSString *> *parts = [firstLine componentsSeparatedByString:@" "];
    NSString *method = parts.count > 0 ? parts[0] : @"";
    NSString *target = parts.count > 1 ? parts[1] : @"/";
    BOOL changed = NO;
    int statusCode = 404;
    NSString *statusReason = @"Not Found";
    NSString *body = @"not found";

    if ([method isEqualToString:@"OPTIONS"]) {
        statusCode = 204;
        statusReason = @"No Content";
        body = @"";
    } else if ([target isEqualToString:@"/ping"]) {
        statusCode = 200;
        statusReason = @"OK";
        body = @"ok";
    } else {
        NSURLComponents *components = [NSURLComponents componentsWithString:[@"http://127.0.0.1" stringByAppendingString:target]];
        NSString *path = components.path ?: @"";
        NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionary];
        for (NSURLQueryItem *item in components.queryItems ?: @[]) {
            if (item.name && item.value) {
                params[item.name] = item.value;
            }
        }
        if ([path isEqualToString:@"/usage"]) {
            NSString *value = params[@"percent"];
            double percent = value ? value.doubleValue : -1.0;
            if (percent >= 0.0 && percent <= 100.0) {
                NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
                [defaults setDouble:percent forKey:MDUsageKey(@"usage.value", gMDActiveSlot)];
                [defaults setBool:YES forKey:MDUsageKey(@"usage.has", gMDActiveSlot)];
                [defaults synchronize];
                changed = YES;
                statusCode = 204;
                statusReason = @"No Content";
                body = @"";
            } else {
                statusCode = 400;
                statusReason = @"Bad Request";
                body = @"bad percent";
            }
        } else if ([path isEqualToString:@"/online"]) {
            NSString *value = params[@"value"];
            BOOL online = [value isEqualToString:@"1"] || [value.lowercaseString isEqualToString:@"true"];
            if (value.length > 0) {
                NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
                [defaults setBool:online forKey:MDUsageKey(@"online.value", gMDActiveSlot)];
                [defaults setBool:YES forKey:MDUsageKey(@"online.has", gMDActiveSlot)];
                [defaults synchronize];
                changed = YES;
                statusCode = 204;
                statusReason = @"No Content";
                body = @"";
            } else {
                statusCode = 400;
                statusReason = @"Bad Request";
                body = @"bad online value";
            }
        } else if ([path isEqualToString:@"/profile"]) {
            NSString *name = params[@"name"];
            NSString *avatar = params[@"avatar"];
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            BOOL didChange = NO;
            if (name.length > 0) {
                NSString *key = [NSString stringWithFormat:@"musedock.autoName.%ld", (long)gMDActiveSlot];
                if (![[defaults stringForKey:key] isEqualToString:name]) {
                    [defaults setObject:name forKey:key];
                    didChange = YES;
                }
            }
            if (avatar.length > 0) {
                NSString *key = [NSString stringWithFormat:@"musedock.autoAvatarURL.%ld", (long)gMDActiveSlot];
                BOOL urlChanged = ![[defaults stringForKey:key] isEqualToString:avatar];
                BOOL fileMissing = ![[NSFileManager defaultManager] fileExistsAtPath:MDAutoAvatarPath(gMDActiveSlot)];
                if (urlChanged) {
                    [defaults setObject:avatar forKey:key];
                    didChange = YES;
                }
                if (urlChanged || fileMissing) {
                    MDDownloadAutoAvatar(avatar, gMDActiveSlot);
                }
            }
            if (didChange) {
                [defaults synchronize];
                changed = YES;
            }
            statusCode = 204;
            statusReason = @"No Content";
            body = @"";
        } else if ([path isEqualToString:@"/usageaction"]) {
            NSString *action = params[@"action"];
            NSString *actBody = params[@"body"];
            if (action.length > 0 && actBody != nil) {
                NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
                [defaults setObject:action forKey:@"musedock.usageAction"];
                [defaults setObject:actBody forKey:@"musedock.usageBody"];
                [defaults synchronize];
                statusCode = 204;
                statusReason = @"No Content";
                body = @"";
            } else {
                statusCode = 400;
                statusReason = @"Bad Request";
                body = @"bad usage action";
            }
        } else if ([path isEqualToString:@"/diag"]) {
            NSString *msg = params[@"msg"];
            if (msg.length > 0) {
                MDLogRelaunch([NSString stringWithFormat:@"diag: %@", [msg substringToIndex:MIN(msg.length, (NSUInteger)260)]]);
                statusCode = 204;
                statusReason = @"No Content";
                body = @"";
            } else {
                statusCode = 400;
                statusReason = @"Bad Request";
                body = @"bad diag";
            }
        } else if ([path isEqualToString:@"/getusageaction"]) {
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            NSString *action = [defaults stringForKey:@"musedock.usageAction"] ?: @"";
            NSString *actBody = [defaults stringForKey:@"musedock.usageBody"] ?: @"";
            NSDictionary *obj = @{@"action": action, @"body": actBody};
            NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
            body = json ? ([[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ?: @"{}") : @"{}";
            statusCode = 200;
            statusReason = @"OK";
        } else if ([path isEqualToString:@"/command"]) {
            NSString *command = MDTakePendingCommand();
            if (command.length > 0) {
                statusCode = 200;
                statusReason = @"OK";
                body = command;
            } else {
                statusCode = 204;
                statusReason = @"No Content";
                body = @"";
            }
        } else if ([path isEqualToString:@"/state"]) {
            gMDLastPageHeartbeat = CFAbsoluteTimeGetCurrent();
            NSString *appearance = [[NSUserDefaults standardUserDefaults] stringForKey:@"musedock.appearance"];
            if (![appearance isEqualToString:@"light"] && ![appearance isEqualToString:@"dark"]) {
                appearance = @"system";
            }
            NSString *command = MDTakePendingCommand();
            statusCode = 200;
            statusReason = @"OK";
            body = [NSString stringWithFormat:@"%@|%@", appearance, command ?: @""];
        }
    }

    NSData *bodyData = [body dataUsingEncoding:NSUTF8StringEncoding];
    NSString *response = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\nContent-Length: %lu\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, OPTIONS\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        statusCode, statusReason, (unsigned long)bodyData.length];
    NSMutableData *out = [[response dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (bodyData.length > 0) {
        [out appendData:bodyData];
    }
    const char *bytes = (const char *)out.bytes;
    size_t remaining = out.length;
    double writeDeadline = CFAbsoluteTimeGetCurrent() + 2.0;
    while (remaining > 0) {
        ssize_t n = send(fd, bytes, remaining, 0);
        if (n > 0) {
            bytes += n;
            remaining -= (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int remain = (int)((writeDeadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remain <= 0) {
                break;
            }
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            if (poll(&pfd, 1, remain) <= 0) {
                break;
            }
            continue;
        }
        break;
    }
    close(fd);
    if (changed) {
        MDPostUsageChanged();
    }
}

void MDUsageStart(NSInteger activeSlot) {
    @autoreleasepool {
        gMDActiveSlot = activeSlot;
        static int listenFd = -1;
        if (listenFd >= 0) {
            return;
        }
        int boundPort = 0;
        for (int port = kMDPortFirst; port <= kMDPortLast; port++) {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            if (fd < 0) {
                continue;
            }
            int yes = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            addr.sin_port = htons((uint16_t)port);
            if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0 && listen(fd, 32) == 0) {
                listenFd = fd;
                boundPort = port;
                break;
            }
            close(fd);
        }
        if (listenFd < 0) {
            return;
        }
        int fd = listenFd;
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
                    MDHandleControlClient(clientFd);
                });
            }
        });
        (void)boundPort;
    }
}

double MDUsagePercentForSlot(NSInteger slot, BOOL *hasValue) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL has = [defaults boolForKey:MDUsageKey(@"usage.has", slot)];
    if (hasValue) *hasValue = has;
    if (!has) {
        return 0.0;
    }
    return [defaults doubleForKey:MDUsageKey(@"usage.value", slot)];
}

BOOL MDUsageOnlineForSlot(NSInteger slot, BOOL *hasValue) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL has = [defaults boolForKey:MDUsageKey(@"online.has", slot)];
    if (hasValue) *hasValue = has;
    if (!has) {
        return NO;
    }
    return [defaults boolForKey:MDUsageKey(@"online.value", slot)];
}
