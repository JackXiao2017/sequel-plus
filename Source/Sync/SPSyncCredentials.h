//
//  SPSyncCredentials.h
//  Sequel Plus
//
//  Where the sync account's credentials live: ONE Keychain item (service "Sequel Plus Sync", account "credentials")
//  holding JSON {vaultKey (base64url), refreshToken, email}. Tests use the in-memory store.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Credentials dictionary keys: vaultKey (NSData), refreshToken (NSString), email (NSString).
__attribute__((visibility("default")))
@protocol SPSyncCredentialStore <NSObject>
/// nil with no error when nothing is stored.
- (nullable NSDictionary *)loadForService:(NSString *)service error:(NSError **)error;
- (BOOL)save:(NSDictionary *)credentials forService:(NSString *)service error:(NSError **)error;
/// YES also when nothing was stored.
- (BOOL)removeForService:(NSString *)service error:(NSError **)error;
@end

/// The real store (Keychain generic password). Not exercised by the tests.
__attribute__((visibility("default")))
@interface SPSyncKeychainCredentialStore : NSObject <SPSyncCredentialStore>
@end

/// Dictionary-backed store for tests.
__attribute__((visibility("default")))
@interface SPSyncInMemoryCredentialStore : NSObject <SPSyncCredentialStore>
/// Stores raw bytes as the item (to test corrupt items).
- (void)setRawData:(NSData *)data forService:(NSString *)service;
@end

NS_ASSUME_NONNULL_END
