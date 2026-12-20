//
//  SPSyncEngine.h
//  Sequel Plus
//
//  One sync pass: pull → decrypt → three-way merge with the stored bases → safety guards (first sync question,
//  deletion guard, backup) → apply to the local favorites → push (409 → merge again, ≤ 3 retries) → store bases.
//  Synchronous; never call it on the main thread. The delegate is called on the main thread (dispatch_sync).
//

#import <Foundation/Foundation.h>

@class SPSyncAPI, SPSyncState, SPSyncBackups, SPSyncEngine, SPSyncKeyFiles;

NS_ASSUME_NONNULL_BEGIN

/// Fixed item ids and kinds of the payload contract.
extern __attribute__((visibility("default"))) NSString * const SPSyncSettingsItemID;
extern __attribute__((visibility("default"))) NSString * const SPSyncLayoutItemID;
extern __attribute__((visibility("default"))) NSString * const SPSyncKindConnection;
extern __attribute__((visibility("default"))) NSString * const SPSyncKindKeyFile;
extern __attribute__((visibility("default"))) NSString * const SPSyncKindQueryScript;
extern __attribute__((visibility("default"))) NSString * const SPSyncKindQueryFavorite;
extern __attribute__((visibility("default"))) NSString * const SPSyncKindSettings;
extern __attribute__((visibility("default"))) NSString * const SPSyncKindLayout;

/// SPSyncErrorDomain codes raised by the engine, 1200+ so they never collide with HTTP statuses (API errors) or crypto codes.
typedef NS_ENUM(NSInteger, SPSyncEngineErrorCode) {
	SPSyncErrorCancelled = 1200,          // the first-sync question was cancelled; nothing changed
	SPSyncErrorDeletionDeclined = 1201,   // (no longer raised: a declined deletion keeps the favorites and completes the pass)
	SPSyncErrorLocalKeptChanging = 1202,  // the favorites changed under every apply attempt
	SPSyncErrorBackupFailed = 1203,       // a destructive write was needed but Favorites.plist couldn't be backed up
	SPSyncErrorConflictsPersist = 1204,   // items still conflicted after 3 retries
	SPSyncErrorBadPayload = 1205,         // a payload couldn't be encoded or encrypted
	SPSyncErrorDeletionDeferred = 1206,   // the deletion question was put off (a device that couldn't show it): nothing
	                                      // applied or pushed for those favorites; the next pass asks again
};

/// The answers to the deletion guard's question (-syncEngine:answerForDeletingFavoriteNames:ofTotal:).
typedef NS_ENUM(NSInteger, SPSyncDeletionAnswer) {
	SPSyncDeletionAnswerKeep = 0, // "Keep Them": kept here and put back in the account
	SPSyncDeletionAnswerRemove,   // removed here
	SPSyncDeletionAnswerDefer,    // not answered now: the pass stops before applying or pushing anything for them
};

typedef NS_ENUM(NSInteger, SPSyncFirstSyncChoice) {
	SPSyncFirstSyncChoiceMerge = 0,   // default: keep both sets, lookalikes matched
	SPSyncFirstSyncChoiceUseThisMac,  // this Mac's set; account-only favorites are deleted from the account
	SPSyncFirstSyncChoiceUseAccount,  // the account's set; Mac-only favorites are removed (after a backup)
	SPSyncFirstSyncChoiceCancel,
};

/// The app side of the sync (SPFavoritesController in the app; an in-memory store in tests).
__attribute__((visibility("default")))
@protocol SPSyncLocalStore <NSObject>

/// The favorites section ({Name, IsExpanded, Children}) as a deep copy; nil when there are no favorites yet.
- (nullable NSDictionary *)favoritesSection;
/// Writes section unless the favorites changed since readSection was read (under the lock the app writes with).
/// NO = the person changed favorites meanwhile; the engine reads again and merges again (at most 3 more times).
- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(nullable NSDictionary *)readSection;
/// Favorites.plist, backed up before every write that removes or overwrites something. nil = no file yet.
- (nullable NSURL *)favoritesFileURL;

@optional

/// Task 7: the favorite's current synced secrets {dbPassword?, sshPassword?, keyFile (item id or NSNull)}; asked only
/// while settings.syncPasswords is on. Not implemented / nil = "unchanged since the last sync".
- (nullable NSDictionary *)syncSecretsForFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey;
/// Preferred over the above when implemented: refFavorite is the favorite as last synced (nil: never synced) and
/// refSecrets the secrets synced with it. A store keyed by names made of the favorite's fields (the Keychain's) moves a
/// secret found only under refFavorite's names to the current ones, or keeps refSecrets' value, so that a rename made
/// outside the app's editors isn't taken for a removed password.
- (nullable NSDictionary *)syncSecretsForFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey
                                      refFavorite:(nullable NSDictionary *)refFavorite refSecrets:(nullable NSDictionary *)refSecrets;
/// Task 7: the merged secrets to store for a favorite after an apply (only while syncPasswords is on).
- (void)applySyncSecrets:(NSDictionary *)secrets toFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey;

/// The Default Keys list (Settings ▸ SSH Keys: SSH key file paths, in order). A store implementing both shares it
/// with the account while settings.syncPasswords is on (see -[SPSyncEngine planDefaultKeysInto:…]).
- (nullable NSArray<NSString *> *)defaultSSHKeyPaths;
/// Writes the list unless it changed since readPaths was read (NO: it did; nothing written).
- (BOOL)applyDefaultSSHKeyPaths:(NSArray<NSString *> *)paths ifUnchangedSince:(NSArray<NSString *> *)readPaths;

/// Task 9: query scripts. A store implementing the first three takes part in query script sync (while the account's
/// settings.syncQueryScripts is on); otherwise queryscript items are left alone in state.items.
/// The saved script of a script key (SPQueryScriptStore key); nil = none.
- (nullable NSString *)scriptForKey:(NSString *)key;
/// Saves (nil or empty: removes) the script of a script key. The engine posts SPQueryScriptDidChangeExternallyNotification after it.
- (void)setScript:(nullable NSString *)script forKey:(NSString *)key;
/// The script key of a favorite ("mysql:<id>" / "postgresql:<uuid>"); nil = its scripts aren't synced.
- (nullable NSString *)scriptKeyForLocalKey:(NSString *)localKey;
/// When the script was last edited (ms since 1970; its file's modification time). Not implemented / 0 = "now".
- (long long)scriptEditedAtForKey:(NSString *)key;

/// NO: this device keeps no query scripts / no query favorites at all (Sequel Plus for iPad). Then the engine never
/// changes the account's choice for them (a key the account's settings lack stays absent) and leaves their items
/// alone, whatever this device's state says. Not implemented: YES (the Mac).
- (BOOL)keepsQueryScripts;
- (BOOL)keepsQueryFavorites;

/// Query favorites (the Query tab's Favorites menu), per engine ("mysql", "postgresql"): a store implementing both takes
/// part while the account's settings.syncQueryFavorites is on (one queryfavorite item per favorite). Called on the
/// engine's thread.
/// The engine's favorites in order, each {name, query, …}; nil = can't be read now (its items are left alone).
- (nullable NSArray<NSDictionary *> *)queryFavoritesForEngine:(NSString *)engine;
/// Writes the engine's list unless it changed since readFavorites was read (NO: it did; nothing written).
- (BOOL)applyQueryFavorites:(NSArray<NSDictionary *> *)favorites forEngine:(NSString *)engine ifUnchangedSince:(NSArray<NSDictionary *> *)readFavorites;

@end

/// Called on the main thread, synchronously from the engine's thread.
__attribute__((visibility("default")))
@protocol SPSyncEngineDelegate <NSObject>
/// A pull would remove more than 10 favorites or more than 25 % of them. NO = "Keep Them": they stay here and are put
/// back in the account (as if edited here: edit wins over delete), so the pass completes and other devices get them back.
- (BOOL)syncEngine:(SPSyncEngine *)engine shouldDeleteFavoriteNames:(NSArray<NSString *> *)names ofTotal:(NSUInteger)total;
/// This Mac's pass would remove more than 10 or more than 25 % of the account's favorites from the account (or this Mac
/// has no favorites while the account has some). YES removes them from all devices; NO = "Restore Them": they are
/// re-created here from the account and no deletion is sent.
- (BOOL)syncEngine:(SPSyncEngine *)engine shouldRemoveFavoriteNames:(NSArray<NSString *> *)names fromAccountOfTotal:(NSUInteger)total;
/// First sync of a Mac with favorites into an account with favorites.
- (SPSyncFirstSyncChoice)syncEngineFirstSyncChoice:(SPSyncEngine *)engine localCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount;
@optional
/// The deletion guard's question with a third answer, Defer (a device that can't show the question now, such as an iPad
/// in the background): the pass ends with SPSyncErrorDeletionDeferred, nothing applied or pushed for those favorites,
/// and the next pass asks again. Implemented: asked instead of -syncEngine:shouldDeleteFavoriteNames:ofTotal:.
- (SPSyncDeletionAnswer)syncEngine:(SPSyncEngine *)engine answerForDeletingFavoriteNames:(NSArray<NSString *> *)names ofTotal:(NSUInteger)total;
@end

__attribute__((visibility("default")))
@interface SPSyncEngine : NSObject

- (instancetype)initWithAPI:(SPSyncAPI *)api state:(SPSyncState *)state vaultKey:(NSData *)vaultKey
                 localStore:(id<SPSyncLocalStore>)localStore backups:(SPSyncBackups *)backups
                   delegate:(nullable id<SPSyncEngineDelegate>)delegate;

/// One full pass; blocks. NO with an SPSyncErrorDomain error (state.lastError set too). vault-reset / bad-refresh come
/// back as the API's error and change nothing local. Undecryptable items are skipped (YES, with state.lastError set).
- (BOOL)syncOnce:(NSError **)error;

/// ms since 1970; tests inject a deterministic clock.
@property (atomic, copy, null_resettable) long long (^clock)(void);

@property (nonatomic, weak, nullable) id<SPSyncEngineDelegate> delegate;

/// Task 8: reads and writes SSH key files. nil = key files aren't synced (keyfile items are left alone). Set before the first pass.
@property (nonatomic, strong, nullable) SPSyncKeyFiles *keyFiles;

@end

NS_ASSUME_NONNULL_END
