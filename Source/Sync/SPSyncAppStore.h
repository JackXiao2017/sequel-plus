//
//  SPSyncAppStore.h
//  Sequel Plus
//
//  The app side of a sync pass (SPSyncLocalStore) as SPSyncService hands it to SPSyncEngine: the favorites come from a
//  base store (SPSyncFavoritesControllerStore over SPFavoritesController in the app, an in-memory store in tests); this
//  adds the synced secrets (SPSyncPasswordRouter), the query scripts (SPQueryScriptStore) and keeps a favorite's
//  passwords under its Keychain name when sync renames it or changes its user/host.
//

#import <Foundation/Foundation.h>
#import "SPSyncEngine.h"

@class SPSyncPasswordRouter, SPKeychain, SPQueryScriptStore, SPSSHDefaultKeys, SPPostgresQueryStore;

NS_ASSUME_NONNULL_BEGIN

#if TARGET_OS_IPHONE
// SPSyncFavoritesControllerStore (over the Mac's SPFavoritesController) is Mac-only
#else
/// SPFavoritesController's favorites (-favoritesSectionCopy, -replaceFavoritesSection:ifUnchangedSince:, the file).
__attribute__((visibility("default")))
@interface SPSyncFavoritesControllerStore : NSObject <SPSyncLocalStore>
/// Writes the in-memory favorites before a pass (the engine backs up the file before destructive writes).
- (void)prepareForSync;
@end
#endif

/// The Query tabs' favorites lists sync reads and writes: MySQL's global favorites (the queryFavorites preference;
/// favorites saved in a .spf file aren't synced) and PostgreSQL's (SPPostgresQueryStore). A write posts what the open
/// Query tabs reload on (SPQueryFavoritesHaveBeenUpdatedNotification, the store's change notification). Callable on
/// any thread: the PostgreSQL store is used on the main thread.
/// Posted (main thread, object: the SPSyncAppQueryFavorites) when a list it syncs was changed here, not by sync.
extern __attribute__((visibility("default"))) NSString * const SPSyncQueryFavoritesDidChangeNotification;

__attribute__((visibility("default")))
@interface SPSyncAppQueryFavorites : NSObject
/// The app's: standard user defaults and +[SPPostgresQueryStore sharedFavoritesStore].
+ (instancetype)appQueryFavorites;
/// Either may be nil: that engine's favorites aren't synced.
- (instancetype)initWithDefaults:(nullable NSUserDefaults *)defaults postgresStore:(nullable SPPostgresQueryStore *)postgresStore;
@property (nonatomic, strong, readonly, nullable) NSUserDefaults *defaults;
@property (nonatomic, strong, readonly, nullable) SPPostgresQueryStore *postgresStore;
/// "mysql" / "postgresql": the list, each {name, query}; nil when it isn't synced or its file can't be read.
- (nullable NSArray<NSDictionary *> *)queryFavoritesForEngine:(NSString *)engine;
- (BOOL)applyQueryFavorites:(NSArray<NSDictionary *> *)favorites forEngine:(NSString *)engine ifUnchangedSince:(NSArray<NSDictionary *> *)readFavorites;
@end

__attribute__((visibility("default")))
@interface SPSyncAppStore : NSObject <SPSyncLocalStore>

- (instancetype)initWithFavorites:(id<SPSyncLocalStore>)favorites scriptStore:(nullable SPQueryScriptStore *)scriptStore;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) id<SPSyncLocalStore> favorites;
@property (nonatomic, strong, readonly, nullable) SPQueryScriptStore *scriptStore;

/// The sync store of the signed-in account: arriving secrets are stored there.
@property (atomic, strong, nullable) SPSyncPasswordRouter *router;
/// YES while the router answers the app's password lookups ("Favorites and passwords", migrated): only then are this
/// Mac's secrets read for upload (NO: "unchanged since the last sync").
@property (atomic) BOOL readsSecrets;
/// The Keychain (bypassing the router) for moving a favorite's items when sync renames it in "Favorites only".
@property (atomic, strong, nullable) SPKeychain *keychain;
/// The Default Keys list shared with the account (nil: not shared).
@property (atomic, strong, nullable) SPSSHDefaultKeys *defaultKeys;
/// The query favorites synced while the account's settings say so (nil: none).
@property (atomic, strong, nullable) SPSyncAppQueryFavorites *queryFavorites;

/// Calls the base store's -prepareForSync when it has one.
- (void)prepareForSync;

/// "mysql:<id>" / "postgresql:<uuid>" → the SPQueryScriptStore key the Query editors use for that favorite.
+ (nullable NSString *)scriptKeyForLocalKey:(NSString *)localKey;

@end

NS_ASSUME_NONNULL_END
