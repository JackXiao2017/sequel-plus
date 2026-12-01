//
//  SPSyncAppStore.m
//  Sequel Plus
//

#import "SPSyncAppStore.h"
#import "SPSyncPasswordRouter.h"
#import "SPSyncPayloads.h"
#import "SPKeychain.h"
#import "SPFavoritesController.h"
#import "SPQueryScriptStore.h"
#import "SPSSHDefaultKeys.h"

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

#pragma mark -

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

@end
