#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface SPTorrent : NSObject
@property (class, readonly) BOOL available;
/// source: magnet link or path to a .torrent file. Returns the info hash.
+ (nullable NSString *)add:(NSString *)source directory:(NSString *)dir error:(NSError **)error;
+ (nullable NSDictionary<NSString *, id> *)status:(NSString *)key;
/// Stops the torrent, waits for it to close, and returns the paths of its files.
+ (NSArray<NSString *> *)remove:(NSString *)key;
@end
NS_ASSUME_NONNULL_END
