//
//  SPSyncAPI.h
//  Sequel Plus
//
//  Synchronous client for the sync service's /v1 JSON API (sequel-plus-sync, docs/.../01-sync-server.md).
//  Every method blocks until the answer is in and must never run on the main thread.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The start of every request's User-Agent (the app's version follows): which client is talking to the service.
#if TARGET_OS_IPHONE
#define SPSyncUserAgentPrefix @"SequelPlus-iPad/"
#else
#define SPSyncUserAgentPrefix @"SequelPlus-Mac/"
#endif

/// userInfo key of an SPSyncErrorDomain error built from a server answer: the server's "error" code (e.g. "bad-refresh").
extern __attribute__((visibility("default"))) NSString * const SPSyncServerErrorKey;
/// userInfo key on a 409 "conflict": the server's current version of the item (the answer's "item" dictionary).
extern __attribute__((visibility("default"))) NSString * const SPSyncConflictItemKey;

/// Sends a request and calls completion exactly once (on any thread). The API uses an ephemeral NSURLSession when given nil.
typedef void (^SPSyncTransport)(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *_Nullable response, NSData *_Nullable data, NSError *_Nullable error));

__attribute__((visibility("default")))
@interface SPSyncAPI : NSObject

/// nil when baseURL isn't https (http is accepted only for localhost and 127.0.0.1). transport nil = an ephemeral NSURLSession.
- (nullable instancetype)initWithBaseURL:(NSURL *)baseURL transport:(nullable SPSyncTransport)transport;

@property (atomic, copy, nullable) NSString *accessToken;
@property (atomic, copy, nullable) NSString *refreshToken;
/// Safe to call from several threads; refreshes are serialized. Called after a sign-in or token refresh with the new refresh token (persist it).
@property (atomic, copy, nullable) void (^tokensChanged)(NSString *refreshToken);

// Each returns the decoded JSON object (empty dictionary for 204), or nil with an SPSyncErrorDomain error whose code is
// the HTTP status (0 for network failures), SPSyncServerErrorKey the server's error code and NSLocalizedDescriptionKey
// its message. An authenticated call that meets 401 bad-token refreshes the tokens once and retries once.

- (nullable NSDictionary *)kdfForEmail:(NSString *)email error:(NSError **)error;
- (nullable NSDictionary *)createAccountWithEmail:(NSString *)email invitationCode:(NSString *)code authKey:(NSString *)authKey kdf:(NSDictionary *)kdf wrappedVaultKey:(NSString *)wrappedVaultKey error:(NSError **)error;
/// Stores accessToken/refreshToken from the answer and calls tokensChanged.
- (nullable NSDictionary *)signInWithEmail:(NSString *)email authKey:(NSString *)authKey deviceName:(NSString *)deviceName error:(NSError **)error;
- (nullable NSDictionary *)signOutDevice:(NSError **)error;
- (nullable NSDictionary *)devices:(NSError **)error;
- (nullable NSDictionary *)removeDeviceWithID:(NSString *)deviceID error:(NSError **)error;
/// One page (limit 500) of items with version > since.
- (nullable NSDictionary *)itemsSince:(long long)since error:(NSError **)error;
/// ifMatch 0 creates; otherwise the version the client last saw.
- (nullable NSDictionary *)putItemWithID:(NSString *)itemID kind:(NSString *)kind ciphertext:(NSString *)ciphertext ifMatch:(long long)ifMatch error:(NSError **)error;
- (nullable NSDictionary *)deleteItemWithID:(NSString *)itemID ifMatch:(long long)ifMatch error:(NSError **)error;
- (nullable NSDictionary *)requestPasswordResetForEmail:(NSString *)email error:(NSError **)error;
- (nullable NSDictionary *)completePasswordResetWithEmail:(NSString *)email code:(NSString *)code authKey:(NSString *)authKey kdf:(NSDictionary *)kdf wrappedVaultKey:(NSString *)wrappedVaultKey error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
