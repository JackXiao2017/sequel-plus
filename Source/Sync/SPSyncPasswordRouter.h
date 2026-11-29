//
//  SPSyncPasswordRouter.h
//  Sequel Plus
//
//  "Favorites and passwords" mode: favorite passwords (and SSH key passphrases) live in the encrypted sync store
//  (SPSyncState.secrets, "<Keychain name>\n<Keychain account>" → password) instead of one Keychain item each.
//  Installed with +[SPKeychain setRouter:], it answers every SPKeychain call for a favorite's name. It also moves the
//  Keychain's passwords in (silently: unreadable items are listed, never prompted for), deletes the moved Keychain items
//  after the first successful upload, and writes everything back when the mode is switched off.
//
//  Thread-safe: every access to state.secrets / state.unreadableKeychainFavorites is made under
//  @synchronized(state.secretsLock) (SPSyncState -save snapshots them under the same lock), never under the state's own
//  lock, so the main thread can ask for a password while a sync pass holds the state.
//

#import <Foundation/Foundation.h>
#import "SPKeychain.h"

@class SPSyncState;

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSyncPasswordRouter : NSObject <SPKeychainRouter>

- (instancetype)initWithState:(SPSyncState *)state;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) SPSyncState *state;
/// Called (on the changing thread, outside the lock) after each router set/delete of a secret, so the owner can write
/// state.sps: these changes otherwise live only in memory until the next pass saves the state.
@property (atomic, copy, nullable) void (^secretsDidChange)(void);

/// Runs as one batch with Keychain user interaction off (-[SPKeychain performWithoutUserInteraction:]), as does
/// -deleteMigratedKeychainItems:. Copies every readable password of the section's favorites (db, SSH, and the passphrase of an SSH key file they use)
/// from the Keychain into the store, reading with Keychain UI suppressed. Favorites with an item this build can't read
/// silently are listed in state.unreadableKeychainFavorites (by local key; their items stay in the Keychain); a favorite
/// whose items are all read now leaves the list. A password the store already has is kept. Nothing is deleted.
- (void)migrateFromKeychain:(SPKeychain *)keychain favorites:(nullable NSDictionary *)section;

/// Called by the service after the first successful upload: deletes each Keychain item whose password (read silently)
/// equals the store's copy. Items that differ, can't be read silently, or aren't in the store are kept. Returns the
/// number deleted.
- (NSUInteger)deleteMigratedKeychainItems:(SPKeychain *)keychain;

/// Writes every stored secret to the Keychain (an existing item is updated), then removes from the store each one a
/// silent read of the Keychain returns unchanged and clears state.unreadableKeychainFavorites. NO when some couldn't be written (those stay in
/// the store).
- (BOOL)writeBackToKeychain:(SPKeychain *)keychain;

/// A favorite's passwords from its Favorites.plist dictionary (MySQL or PostgreSQL), under the Keychain names the app
/// uses for it. nil = none stored.
- (nullable NSString *)dbPasswordForFavorite:(NSDictionary *)favorite;
- (nullable NSString *)sshPasswordForFavorite:(NSDictionary *)favorite;
/// Stores both (nil removes that one) — the engine's applySyncSecrets: hook.
- (void)setDbPassword:(nullable NSString *)dbPassword sshPassword:(nullable NSString *)sshPassword forFavorite:(NSDictionary *)favorite;

/// SSH key passphrases, stored as ssh-askpass asks for them: service "SSH", account = the tilde-expanded key path.
- (nullable NSString *)keyPassphraseForKeyPath:(NSString *)keyPath;
- (void)setKeyPassphrase:(nullable NSString *)passphrase forKeyPath:(NSString *)keyPath;

/// The Keychain name/account pairs the app uses for a favorite; nil when the dictionary has no identity.
+ (nullable NSString *)dbKeychainNameForFavorite:(NSDictionary *)favorite;
+ (NSString *)dbKeychainAccountForFavorite:(NSDictionary *)favorite;
+ (nullable NSString *)sshKeychainNameForFavorite:(NSDictionary *)favorite;
+ (NSString *)sshKeychainAccountForFavorite:(NSDictionary *)favorite;
/// The Keychain name/account pairs of a favorite's items: db, SSH, and its key file's passphrase.
+ (NSArray<NSArray<NSString *> *> *)keychainItemsForFavorite:(NSDictionary *)favorite;
/// The tilde-expanded SSH key path a favorite uses (MySQL: when sshKeyLocationEnabled), or nil.
+ (nullable NSString *)sshKeyPathForFavorite:(NSDictionary *)favorite;

@end

NS_ASSUME_NONNULL_END
