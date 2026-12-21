#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// In-process OpenFlux SOCKS in the **host app** (liboflux).
/// Not used in Packet Tunnel — that process already hosts Libbox's Go runtime.
@interface OpenFluxNative : NSObject

+ (nullable NSString *)startClientWithTransport:(NSString *)transport
                                            url:(NSString *)url
                                         secret:(NSString *)secret
                                      socksHost:(NSString *)socksHost
                                      socksPort:(int)socksPort
                                    cookieStore:(NSString *)cookieStorePath;

+ (void)stop;
+ (BOOL)isRunning;
+ (BOOL)isConnected;
+ (nullable NSString *)readLog;

@end

NS_ASSUME_NONNULL_END
