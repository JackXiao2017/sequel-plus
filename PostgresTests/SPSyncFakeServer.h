//
//  SPSyncFakeServer.h
//  In-memory stand-in for the sync service's /v1 routes (see sequel-plus-sync 01-sync-server.md), plugged in as an
//  SPSyncTransport. Thread-safe; answers synchronously.
//

#import <Foundation/Foundation.h>
#import "../Source/Sync/SPSyncAPI.h"

NS_ASSUME_NONNULL_BEGIN

/// Like the real server: a 409 for If-Match != 0 on a missing item carries `item: null`, so the client's error then has
/// no SPSyncConflictItemKey. DELETE of a missing or already-deleted item answers 404 not-found; DELETE /v1/devices/{id}
/// invalidates that device's access and refresh tokens.
@interface SPSyncFakeServer : NSObject

/// The transport to hand to SPSyncAPI.
- (SPSyncTransport)transport;

/// Lets email create an account with code.
- (void)inviteEmail:(NSString *)email code:(NSString *)code;
/// Makes every access token issued so far answer 401 bad-token (refresh tokens keep working).
- (void)expireAccessTokens;
/// Revokes every device: access and refresh tokens fail (401 bad-token / bad-refresh).
- (void)revokeAllDevices;
/// Drops all items and bumps the vault generation: tokens of the old generation get 409 vault-reset.
- (void)resetVault;
/// The next request answers with this status and server error code (once), whatever the route.
- (void)failNextRequestWithStatus:(NSInteger)status error:(NSString *)error message:(NSString *)message;

/// Kinds a PUT is refused for with 400 invalid-request, as a server that doesn't know them yet does.
@property (atomic, copy) NSSet<NSString *> *refusedKinds;

/// "METHOD /path" of every request received (query string not included).
@property (nonatomic, readonly) NSArray<NSString *> *requestLog;
/// Every NSURLRequest received.
@property (nonatomic, readonly) NSArray<NSURLRequest *> *requests;
/// id → {kind, version, deleted, ciphertext (NSNull when deleted), updatedAt}.
@property (nonatomic, readonly) NSDictionary<NSString *, NSDictionary *> *itemsByID;
@property (nonatomic, readonly) long long accountVersion;
@property (nonatomic, readonly) NSInteger vaultGeneration;

@end

NS_ASSUME_NONNULL_END
