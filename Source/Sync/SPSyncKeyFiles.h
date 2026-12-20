//
//  SPSyncKeyFiles.h
//  Sequel Plus
//
//  SSH key files for "Favorites and passwords": a key file on disk <-> a keyfile payload {schema, name, macPath,
//  content (base64), passphrase}. A key arriving from another device is written to Data/Sync/Keys/<name> (mode 0600,
//  folder 0700) unless a file with identical content already exists at the payload's macPath or under that name.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Largest key file that is synced.
extern __attribute__((visibility("default"))) const NSUInteger SPSyncKeyFileMaxBytes;

__attribute__((visibility("default")))
@interface SPSyncKeyFiles : NSObject

- (instancetype)initWithKeysDirectory:(NSURL *)directory;
- (instancetype)init NS_UNAVAILABLE;

/// The keyfile payload for the file at path (tilde-expanded), or nil when it is missing, unreadable, empty or larger
/// than SPSyncKeyFileMaxBytes (64 KB).
- (nullable NSDictionary *)payloadForKeyPath:(NSString *)path passphrase:(nullable NSString *)passphrase;

/// A path on this Mac that holds the payload's key: its macPath (tilde-expanded) when that file exists with identical
/// content, else an existing Keys/<name>[-N] with identical content, else a new Keys/<name> (or <name>-2, -3...
/// when a different key has that name), created 0600. nil when the payload is invalid or the write fails.
- (nullable NSString *)localPathForPayload:(NSDictionary *)payload;

/// YES when the file at path (tilde-expanded) holds exactly the payload's key.
- (BOOL)path:(NSString *)path holdsKeyOfPayload:(NSDictionary *)payload;

/// The favorite's SSH key path, tilde-expanded: MySQL sshKeyLocation when sshKeyLocationEnabled, PostgreSQL sshKeyPath.
+ (nullable NSString *)keyPathForFavorite:(NSDictionary *)favorite;
/// A copy of the favorite pointing at path (MySQL also gets sshKeyLocationEnabled = YES).
+ (NSDictionary *)favorite:(NSDictionary *)favorite withKeyPath:(NSString *)path;
/// The favorite-field names that hold a key path (sshKeyLocation, sshKeyPath).
+ (NSArray<NSString *> *)keyPathFieldNames;

@end

NS_ASSUME_NONNULL_END
