//
//  SPSyncState.h
//  Sequel Plus
//
//  The sync client's local state (Data/Sync/state.sps): one JSON document sealed with the vault key (AES-256-GCM,
//  AAD "state"), so secrets in it (synced passwords, the account) never sit on disk in clear. Not thread-safe; owned
//  by the engine's queue — except secrets and unreadableKeychainFavorites, which are only read or changed under
//  @synchronized(secretsLock) (SPSyncPasswordRouter does so from any thread; -save snapshots them under it). Also the backups the sync keeps before destructive writes.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSyncState : NSObject

/// Loads <directory>/state.sps (a missing file gives a fresh state). nil with an SPSyncErrorDomain error when the file
/// doesn't open with the key (it is left untouched) or isn't valid.
+ (nullable instancetype)stateInDirectory:(NSURL *)directory vaultKey:(NSData *)vaultKey error:(NSError **)error;

/// The standard directory, Application Support/Sequel Plus/Data/Sync (created 0700).
+ (nullable NSURL *)defaultDirectory:(NSError **)error;

/// Atomic write, mode 0600.
- (BOOL)save:(NSError **)error;
/// Removes the state file.
- (void)deleteFromDisk;

@property (nonatomic, copy, nullable) NSString *serverURL;
@property (nonatomic, copy, nullable) NSString *email;
@property (nonatomic, copy, nullable) NSString *accountID;
@property (nonatomic, copy, nullable) NSString *deviceID;
@property (nonatomic) long long vaultGeneration;
@property (nonatomic) long long accountVersion;
@property (nonatomic) BOOL syncPasswords;
@property (nonatomic) BOOL syncQueryScripts;
/// The account's settings.syncQueryFavorites as last synced (or as chosen here): query favorites sync while on.
@property (nonatomic) BOOL syncQueryFavorites;
/// The account's settings.queryScriptsEpoch / queryFavoritesEpoch this Mac's queryscript / queryfavorite bases were agreed
/// under (nil: none, as in an account or a state from before them). Another value in the account: scripts or favorites
/// were turned off and on again since, and the bases are forgotten before planning (see SPSyncEngine).
@property (nonatomic, copy, nullable) NSString *scriptsEpoch;
@property (nonatomic, copy, nullable) NSString *favoritesEpoch;
@property (nonatomic) BOOL firstSyncDone;
@property (nonatomic) long long lastSyncAt; // ms since 1970
@property (nonatomic, copy, nullable) NSString *lastError;
/// Automatic sync is paused (the person declined a deletion or cancelled the first sync) until "Sync Now".
@property (nonatomic) BOOL paused;
/// The server said vault-reset or bad-refresh: no pass runs until the person signs in again.
@property (nonatomic) BOOL needsSignIn;
/// "Favorites and passwords" moved Keychain items into the store; they are deleted after the next successful upload.
@property (nonatomic) BOOL keychainCleanupPending;
/// Favorites or query scripts were saved on this Mac since the last successful pass: sent at the next launch even when
/// automatic sync is off.
@property (nonatomic) BOOL localChangesPending;

/// itemID → {kind, version, base}
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *items;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *itemIDByLocalKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *itemIDByScriptKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *itemIDByKeyPath;
/// itemID → {field: this Mac's value}: connection items whose key path fields were left out of the synced fields because
/// the favorite had a keyfile item (empty dictionary while keyed). After "Favorites and passwords" is switched off the
/// engine records this Mac's values here and treats them as unchanged until they are edited (see SPSyncEngine).
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *keyPathsStripped;
/// The Default Keys' keyfile item ids as of the last sync (in list order): what was added or removed since, here or elsewhere.
@property (nonatomic, copy) NSArray<NSString *> *defaultKeyItemIDs;
/// "<name>\n<account>" → password
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *secrets;
/// localKeys of favorites whose Keychain item this build can't read.
@property (nonatomic, copy) NSArray<NSString *> *unreadableKeychainFavorites;
/// A deferred sign-in's choice not confirmed yet ({syncPasswords, syncQueryScripts}: the account's choice as shown). While
/// set, no pass runs and passwords aren't moved; syncPasswords / syncQueryScripts keep this Mac's previous values.
@property (nonatomic, copy, nullable) NSDictionary *pendingChoice;

/// Called by SPSyncPasswordRouter under @synchronized(secretsLock) after each change of secrets: writes them, sealed with
/// the vault key (AAD "secrets-journal"), to secrets-journal.sps (0600) right away, so a change survives a quit before
/// the next state save. Loading applies the journal's secrets; a save that covers every journaled change removes it.
- (void)journalSecretsLocked;

/// The lock for secrets and unreadableKeychainFavorites (SPSyncPasswordRouter changes them from any thread; -save
/// snapshots them under it). The same object for the state's lifetime, whatever secrets is set to.
@property (nonatomic, strong, readonly) id secretsLock;

@end

/// Timestamped copies of Favorites.plist (and other files) and of query scripts, newest 10 kept per prefix/name.
/// Thread-safe (one backup at a time).
__attribute__((visibility("default")))
@interface SPSyncBackups : NSObject

- (instancetype)initWithDirectory:(NSURL *)directory;

/// Copies the file to <prefix>-<time>.<ext>; NO when the copy fails (a missing source counts as a failure).
- (BOOL)backupFile:(NSURL *)file prefix:(NSString *)prefix;
/// Writes text to <name>-<time>.txt.
- (BOOL)backupText:(NSString *)text name:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
