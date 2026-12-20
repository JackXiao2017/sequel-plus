//
//  SPSyncAppStore.m
//  Sequel Plus
//

#import "SPSyncAppStore.h"
#import "SPSyncPasswordRouter.h"
#import "SPSyncPayloads.h"
#import "SPKeychain.h"
#if !TARGET_OS_IPHONE
#import "SPFavoritesController.h"
#endif
#import "SPQueryScriptStore.h"
#import "SPSSHDefaultKeys.h"
#import "SPSyncQueryFavorites.h"
#import "SPPostgresQueryStore.h"
#import "SPConstants.h"

#if TARGET_OS_IPHONE
// Sequel Plus for iPad: SPFavoritesController is the Mac's; the iPad hands SPSyncService its own favorites store
#else
@implementation SPSyncFavoritesControllerStore

- (SPFavoritesController *)controller { return [SPFavoritesController sharedFavoritesController]; }

- (NSDictionary *)favoritesSection { return [[self controller] favoritesSectionCopy]; }

- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	return [[self controller] replaceFavoritesSection:section ifUnchangedSince:readSection];
}

/// A copy of Favorites.plist taken under the controller's write lock (for the engine's backup): a save running at the
/// same time moves the file aside while it writes, so the file itself may be missing for a moment.
- (NSURL *)favoritesFileURL
{
	NSData *data = [[self controller] favoritesFileData];
	if (!data) return nil;
	NSURL *copy = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[NSString stringWithFormat:@"SequelPlusSync-%d-Favorites.plist", getpid()]];
	@synchronized ([SPSyncFavoritesControllerStore class]) {
		if (![data writeToURL:copy options:NSDataWritingAtomic error:NULL]) return nil;
		[[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:copy.path error:NULL];
	}
	return copy;
}

- (void)prepareForSync { [[self controller] flushFavoritesToDisk]; }

@end
#endif

#pragma mark -

static void SPSyncOnMain(void (^block)(void))
{
	if ([NSThread isMainThread]) block(); else dispatch_sync(dispatch_get_main_queue(), block);
}

NSString * const SPSyncQueryFavoritesDidChangeNotification = @"SPSyncQueryFavoritesDidChangeNotification";

static void *SPSyncQueryFavoritesKVOContext = &SPSyncQueryFavoritesKVOContext;

@implementation SPSyncAppQueryFavorites
{
	BOOL _writing; // main thread: sync is writing a list (its change isn't a local edit)
}

+ (instancetype)appQueryFavorites
{
	return [[self alloc] initWithDefaults:[NSUserDefaults standardUserDefaults] postgresStore:[SPPostgresQueryStore sharedFavoritesStore]];
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults postgresStore:(SPPostgresQueryStore *)postgresStore
{
	if ((self = [super init])) {
		_defaults = defaults;
		_postgresStore = postgresStore;
		// Every writer of the MySQL list (the favorites manager, Save Query to Favorites…, a .spf import) sets the preference
		[_defaults addObserver:self forKeyPath:SPQueryFavorites options:0 context:SPSyncQueryFavoritesKVOContext];
		if (_postgresStore) [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(postgresStoreDidChange:) name:SPPostgresQueryStoreDidChangeNotification object:_postgresStore];
	}
	return self;
}

- (void)dealloc
{
	[_defaults removeObserver:self forKeyPath:SPQueryFavorites context:SPSyncQueryFavoritesKVOContext];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
	if (context != SPSyncQueryFavoritesKVOContext) { [super observeValueForKeyPath:keyPath ofObject:object change:change context:context]; return; }
	[self listDidChange];
}

- (void)postgresStoreDidChange:(NSNotification *)notification { [self listDidChange]; }

- (void)listDidChange
{
	void (^post)(void) = ^{
		if (self->_writing) return;
		[[NSNotificationCenter defaultCenter] postNotificationName:SPSyncQueryFavoritesDidChangeNotification object:self];
	};
	if ([NSThread isMainThread]) post(); else dispatch_async(dispatch_get_main_queue(), post);
}

- (NSArray<NSDictionary *> *)queryFavoritesForEngine:(NSString *)engine
{
	__block NSArray *list = nil;
	if ([engine isEqualToString:SPSyncQueryFavoriteEngineMySQL] && _defaults) {
		SPSyncOnMain(^{ list = [self->_defaults arrayForKey:SPQueryFavorites] ?: @[]; });
	} else if ([engine isEqualToString:SPSyncQueryFavoriteEnginePostgreSQL] && _postgresStore) {
		SPSyncOnMain(^{
			NSArray *items = self->_postgresStore.items;
			list = self->_postgresStore.lastLoadError ? nil : (items ?: @[]); // a file it can't read is left alone
		});
	}
	return list;
}

- (BOOL)applyQueryFavorites:(NSArray<NSDictionary *> *)favorites forEngine:(NSString *)engine ifUnchangedSince:(NSArray<NSDictionary *> *)readFavorites
{
	__block BOOL written = NO;
	SPSyncOnMain(^{
		NSArray *current = [self queryFavoritesForEngine:engine];
		if (!current || ![current isEqualToArray:readFavorites ?: @[]]) return;
		self->_writing = YES;
		if ([engine isEqualToString:SPSyncQueryFavoriteEngineMySQL]) {
			[self->_defaults setObject:favorites forKey:SPQueryFavorites];
			[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryFavoritesHaveBeenUpdatedNotification object:self];
			written = YES;
		} else {
			NSError *error = nil;
			written = [self->_postgresStore setItems:favorites error:&error]; // posts the store's change notification
			if (!written) NSLog(@"Sync couldn't save the PostgreSQL query favorites: %@", error.localizedDescription);
		}
		self->_writing = NO;
	});
	return written;
}

@end

static NSString *const SPSyncAppMySQLPrefix = @"mysql:";
static NSString *const SPSyncAppPostgresPrefix = @"postgresql:";

@implementation SPSyncAppStore

- (instancetype)initWithFavorites:(id<SPSyncLocalStore>)favorites scriptStore:(SPQueryScriptStore *)scriptStore
{
	if ((self = [super init])) {
		_favorites = favorites;
		_scriptStore = scriptStore;
	}
	return self;
}

/// The base store's answer (Sequel Plus for iPad's says NO to both); the Mac's base store doesn't answer: YES.
- (BOOL)keepsQueryScripts
{
	return ![_favorites respondsToSelector:@selector(keepsQueryScripts)] || [_favorites keepsQueryScripts];
}

- (BOOL)keepsQueryFavorites
{
	return ![_favorites respondsToSelector:@selector(keepsQueryFavorites)] || [_favorites keepsQueryFavorites];
}

- (void)prepareForSync
{
	if ([_favorites respondsToSelector:@selector(prepareForSync)]) [(id)_favorites prepareForSync];
}

#pragma mark Favorites

- (NSDictionary *)favoritesSection { return [_favorites favoritesSection]; }

- (NSURL *)favoritesFileURL { return [_favorites favoritesFileURL]; }

- (NSArray<NSString *> *)defaultSSHKeyPaths
{
	return self.defaultKeys.paths;
}

- (BOOL)applyDefaultSSHKeyPaths:(NSArray<NSString *> *)paths ifUnchangedSince:(NSArray<NSString *> *)readPaths
{
	SPSSHDefaultKeys *keys = self.defaultKeys;
	return keys ? [keys setPaths:paths ifUnchangedSince:readPaths] : NO;
}

- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	if (![_favorites applyFavoritesSection:section ifUnchangedSince:readSection]) return NO;
	// readSection is what was replaced: favorites whose Keychain name or account changed take their passwords along
	NSDictionary *before = readSection ? [SPSyncPayloads favoritesByLocalKeyInSection:readSection] : @{};
	NSDictionary *after = [SPSyncPayloads favoritesByLocalKeyInSection:section];
	for (NSString *key in after) {
		NSDictionary *old = before[key], *new = after[key];
		if (old && ![old isEqual:new]) [self movePasswordsOfFavorite:old to:new];
	}
	return YES;
}

/// Sync changed a favorite's name (or user/host/database, SSH user/host), which the Keychain names/accounts of its
/// passwords are made of: the passwords move to the new name, as the connection editor does on a local edit. A target
/// that already has a password, or a Keychain item that can't be read silently, is left alone.
- (void)movePasswordsOfFavorite:(NSDictionary *)old to:(NSDictionary *)new
{
	NSArray *pairs = @[
		@[[SPSyncPasswordRouter dbKeychainNameForFavorite:old] ?: @"", [SPSyncPasswordRouter dbKeychainAccountForFavorite:old] ?: @"",
		  [SPSyncPasswordRouter dbKeychainNameForFavorite:new] ?: @"", [SPSyncPasswordRouter dbKeychainAccountForFavorite:new] ?: @""],
		@[[SPSyncPasswordRouter sshKeychainNameForFavorite:old] ?: @"", [SPSyncPasswordRouter sshKeychainAccountForFavorite:old] ?: @"",
		  [SPSyncPasswordRouter sshKeychainNameForFavorite:new] ?: @"", [SPSyncPasswordRouter sshKeychainAccountForFavorite:new] ?: @""],
	];
	SPSyncPasswordRouter *router = self.readsSecrets ? self.router : nil;
	SPKeychain *keychain = router ? nil : self.keychain;
	for (NSArray *p in pairs) {
		NSString *oldName = p[0], *oldAccount = p[1], *newName = p[2], *newAccount = p[3];
		if (!oldName.length || !newName.length) continue;
		if ([oldName isEqualToString:newName] && [oldAccount isEqualToString:newAccount]) continue;
		if (router) {
			NSString *password = [router routerPasswordForName:oldName account:oldAccount];
			if (!password || [router routerHasPasswordForName:newName account:newAccount]) continue;
			[router routerSetPassword:password forName:newName account:newAccount];
			[router routerDeletePasswordForName:oldName account:oldAccount];
		} else if (keychain) {
			// Silent throughout (runs on the sync queue): no Keychain prompt, no error alert; a failure leaves the item
			[keychain performWithoutUserInteraction:^{
				NSString *password = [keychain passwordSilentlyForName:oldName account:oldAccount status:NULL];
				if (!password || [keychain passwordExistsForName:newName account:newAccount]) return;
				OSStatus status = [keychain moveItemSilentlyWithName:oldName account:oldAccount toName:newName account:newAccount password:password];
				if (status != errSecSuccess) NSLog(@"Sync couldn't move a Keychain item to a renamed favorite's name (%d); it was left as it is.", (int)status);
			}];
		}
	}
}

#pragma mark Secrets ("Favorites and passwords")

- (NSDictionary *)syncSecretsForFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey
{
	return [self syncSecretsForFavorite:favorite localKey:localKey refFavorite:nil refSecrets:nil];
}

- (NSDictionary *)syncSecretsForFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey refFavorite:(NSDictionary *)refFavorite refSecrets:(NSDictionary *)refSecrets
{
	SPSyncPasswordRouter *router = self.router;
	if (!self.readsSecrets || !router) return nil; // not migrated yet: what was last synced stands
	NSMutableDictionary *secrets = [NSMutableDictionary dictionary];
	NSArray *kinds = @[
		@[@"dbPassword", [SPSyncPasswordRouter dbKeychainNameForFavorite:favorite] ?: @"", [SPSyncPasswordRouter dbKeychainAccountForFavorite:favorite] ?: @"",
		  (refFavorite ? [SPSyncPasswordRouter dbKeychainNameForFavorite:refFavorite] : nil) ?: @"", (refFavorite ? [SPSyncPasswordRouter dbKeychainAccountForFavorite:refFavorite] : nil) ?: @""],
		@[@"sshPassword", [SPSyncPasswordRouter sshKeychainNameForFavorite:favorite] ?: @"", [SPSyncPasswordRouter sshKeychainAccountForFavorite:favorite] ?: @"",
		  (refFavorite ? [SPSyncPasswordRouter sshKeychainNameForFavorite:refFavorite] : nil) ?: @"", (refFavorite ? [SPSyncPasswordRouter sshKeychainAccountForFavorite:refFavorite] : nil) ?: @""],
	];
	for (NSArray *k in kinds) {
		NSString *field = k[0], *name = k[1], *account = k[2], *refName = k[3], *refAccount = k[4];
		if (!name.length) continue;
		NSString *password = [router routerPasswordForName:name account:account];
		BOOL renamed = refName.length && !([refName isEqualToString:name] && [refAccount isEqualToString:account]);
		if (!password.length && renamed) {
			// Renamed (or re-hosted) without its password following (a hand-edited or restored Favorites.plist): the
			// password still under the old name moves to the new one. Under neither name means it was cleared (the
			// connection editor moves it on a rename and removes it on a clear), so the last synced one isn't restored
			NSString *old = [router routerPasswordForName:refName account:refAccount];
			if (old.length) {
				[router routerSetPassword:old forName:name account:account];
				[router routerDeletePasswordForName:refName account:refAccount];
				password = old;
			}
		}
		if (password.length) secrets[field] = password;
	}
	return secrets;
}

- (void)applySyncSecrets:(NSDictionary *)secrets toFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey
{
	SPSyncPasswordRouter *router = self.router;
	if (!router) return;
	id db = secrets[@"dbPassword"], ssh = secrets[@"sshPassword"];
	[router setDbPassword:[db isKindOfClass:[NSString class]] ? db : nil
	          sshPassword:[ssh isKindOfClass:[NSString class]] ? ssh : nil
	          forFavorite:favorite];
}

#pragma mark Query scripts

+ (NSString *)scriptKeyForLocalKey:(NSString *)localKey
{
	if ([localKey hasPrefix:SPSyncAppMySQLPrefix]) {
		return [SPQueryScriptStore keyForEngine:SPQueryScriptEngineMySQL favoriteID:[localKey substringFromIndex:SPSyncAppMySQLPrefix.length]];
	}
	if ([localKey hasPrefix:SPSyncAppPostgresPrefix]) {
		return [SPQueryScriptStore keyForEngine:SPQueryScriptEnginePostgreSQL favoriteID:[localKey substringFromIndex:SPSyncAppPostgresPrefix.length]];
	}
	return nil;
}

- (NSString *)scriptKeyForLocalKey:(NSString *)localKey { return _scriptStore ? [[self class] scriptKeyForLocalKey:localKey] : nil; }

- (NSString *)scriptForKey:(NSString *)key { return [_scriptStore scriptForKey:key]; }

- (void)setScript:(NSString *)script forKey:(NSString *)key
{
	NSError *error = nil;
	if (![_scriptStore saveScript:script ?: @"" forKey:key error:&error]) NSLog(@"Sync couldn't save a query script: %@", error.localizedDescription);
}

- (long long)scriptEditedAtForKey:(NSString *)key { return [_scriptStore editedAtForKey:key]; }

#pragma mark Query favorites

- (NSArray<NSDictionary *> *)queryFavoritesForEngine:(NSString *)engine { return [self.queryFavorites queryFavoritesForEngine:engine]; }

- (BOOL)applyQueryFavorites:(NSArray<NSDictionary *> *)favorites forEngine:(NSString *)engine ifUnchangedSince:(NSArray<NSDictionary *> *)readFavorites
{
	SPSyncAppQueryFavorites *queryFavorites = self.queryFavorites;
	return queryFavorites ? [queryFavorites applyQueryFavorites:favorites forEngine:engine ifUnchangedSince:readFavorites] : NO;
}

@end
