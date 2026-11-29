//
//  SPSyncPasswordRouter.m
//  Sequel Plus
//

#import "SPSyncPasswordRouter.h"
#import "SPSyncState.h"
#import "SPSyncPayloads.h"
#import "SPSyncKeyFiles.h"
#import "SPKeychain.h"

// Keys of a favorite's Favorites.plist dictionary (as SPConstants / SPPostgresFavoriteNode; not imported so this file
// stays free of app headers)
static NSString * const SPRouterNameKey = @"name";
static NSString * const SPRouterIDKey = @"id";
static NSString * const SPRouterPostgresIDKey = @"postgresFavoriteID";
static NSString * const SPRouterEngineKey = @"engine";
static NSString * const SPRouterTypeKey = @"type";
static NSString * const SPRouterUserKey = @"user";
static NSString * const SPRouterHostKey = @"host";
static NSString * const SPRouterDatabaseKey = @"database";
static NSString * const SPRouterSSHUserKey = @"sshUser";
static NSString * const SPRouterSSHHostKey = @"sshHost";
static NSString * const SPRouterSSHService = @"SSH";
static const NSInteger SPRouterMySQLSocketType = 1; // SPSocketConnection

static BOOL SPRouterIsPostgres(NSDictionary *favorite)
{
	id engine = favorite[SPRouterEngineKey];
	return [engine isKindOfClass:[NSString class]] && [(NSString *)engine caseInsensitiveCompare:@"postgresql"] == NSOrderedSame;
}

static NSString *SPRouterString(id value)
{
	if ([value isKindOfClass:[NSString class]]) return value;
	if ([value isKindOfClass:[NSNumber class]]) return [value stringValue];
	return nil;
}

static NSString *SPRouterSecretKey(NSString *name, NSString *account)
{
	return [NSString stringWithFormat:@"%@\n%@", name ?: @"", account ?: @""];
}

/// The name and account of a secret key ("<name>\n<account>"; a name never contains a newline, so split at the first).
static BOOL SPRouterSplitSecretKey(NSString *key, NSString **name, NSString **account)
{
	NSRange nl = [key rangeOfString:@"\n"];
	if (nl.location == NSNotFound) return NO;
	*name = [key substringToIndex:nl.location];
	*account = [key substringFromIndex:NSMaxRange(nl)];
	return YES;
}

/// A Keychain read that came back with "can't read without asking" (as opposed to "no such item").
static BOOL SPRouterIsUnreadable(OSStatus status)
{
	return status != errSecSuccess && status != errSecItemNotFound;
}

@implementation SPSyncPasswordRouter

- (instancetype)initWithState:(SPSyncState *)state
{
	if ((self = [super init])) {
		_state = state;
	}
	return self;
}

/// The lock every access to state.secrets / state.unreadableKeychainFavorites takes (SPSyncState -save takes it too).
- (id)lock
{
	return _state.secretsLock;
}

#pragma mark - SPKeychainRouter

- (NSString *)routerPasswordForName:(NSString *)name account:(NSString *)account
{
	@synchronized ([self lock]) {
		return _state.secrets[SPRouterSecretKey(name, account)];
	}
}

- (void)routerSetPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account
{
	if (!password) return;
	@synchronized ([self lock]) {
		_state.secrets[SPRouterSecretKey(name, account)] = [password copy];
		[_state journalSecretsLocked]; // on disk before this returns: a quit before the next state save keeps it
	}
	void (^changed)(void) = self.secretsDidChange;
	if (changed) changed();
}

- (void)routerDeletePasswordForName:(NSString *)name account:(NSString *)account
{
	@synchronized ([self lock]) {
		[_state.secrets removeObjectForKey:SPRouterSecretKey(name, account)];
		[_state journalSecretsLocked];
	}
	void (^changed)(void) = self.secretsDidChange;
	if (changed) changed();
}

- (BOOL)routerHasPasswordForName:(NSString *)name account:(NSString *)account
{
	return [self routerPasswordForName:name account:account] != nil;
}

#pragma mark - Favorite names

/// The names helpers live on SPKeychain instances; one without the router serves them.
+ (SPKeychain *)namer
{
	static SPKeychain *namer;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ namer = [[SPKeychain alloc] init]; });
	return namer;
}

+ (NSString *)dbKeychainNameForFavorite:(NSDictionary *)favorite
{
	NSString *name = SPRouterString(favorite[SPRouterNameKey]);
	if (SPRouterIsPostgres(favorite)) {
		NSString *uuid = SPRouterString(favorite[SPRouterPostgresIDKey]);
		if (!uuid.length) return nil;
		// as -[SPPostgresFavorite keychainName]
		return [NSString stringWithFormat:@"Sequel Plus (PostgreSQL) : %@ (%@)", name ?: @"", uuid];
	}
	NSString *ident = SPRouterString(favorite[SPRouterIDKey]);
	if (!ident.length) return nil;
	SPKeychain *namer = [self namer];
	return namer ? [namer nameForFavoriteName:name id:ident] : [NSString stringWithFormat:@"Sequel Plus : %@ (%lld)", name ?: @"", [ident longLongValue]];
}

+ (NSString *)dbKeychainAccountForFavorite:(NSDictionary *)favorite
{
	NSString *user = SPRouterString(favorite[SPRouterUserKey]);
	NSString *host = SPRouterString(favorite[SPRouterHostKey]);
	NSString *database = SPRouterString(favorite[SPRouterDatabaseKey]);
	// MySQL socket favorites are stored under "localhost" (SPConnectionController / SPMySQLFavoriteConnector)
	if (!SPRouterIsPostgres(favorite) && [favorite[SPRouterTypeKey] respondsToSelector:@selector(integerValue)] &&
	    [favorite[SPRouterTypeKey] integerValue] == SPRouterMySQLSocketType) {
		host = @"localhost";
	}
	// as -[SPKeychain accountForUser:host:database:] and -[SPPostgresFavorite keychainAccount]
	return [NSString stringWithFormat:@"%@@%@/%@", user ?: @"", host ?: @"", database ?: @""];
}

+ (NSString *)sshKeychainNameForFavorite:(NSDictionary *)favorite
{
	NSString *name = SPRouterString(favorite[SPRouterNameKey]);
	if (SPRouterIsPostgres(favorite)) {
		NSString *uuid = SPRouterString(favorite[SPRouterPostgresIDKey]);
		if (!uuid.length) return nil;
		// as -[SPPostgresFavorite sshKeychainName]
		return [NSString stringWithFormat:@"Sequel Plus (PostgreSQL) SSHTunnel : %@ (%@)", name ?: @"", uuid];
	}
	NSString *ident = SPRouterString(favorite[SPRouterIDKey]);
	if (!ident.length) return nil;
	SPKeychain *namer = [self namer];
	return namer ? [namer nameForSSHForFavoriteName:name id:ident] : [NSString stringWithFormat:@"Sequel Plus SSHTunnel : %@ (%lld)", name ?: @"", [ident longLongValue]];
}

+ (NSString *)sshKeychainAccountForFavorite:(NSDictionary *)favorite
{
	// as -[SPKeychain accountForSSHUser:sshHost:] and -[SPPostgresFavorite sshKeychainAccount]
	return [NSString stringWithFormat:@"%@@%@", SPRouterString(favorite[SPRouterSSHUserKey]) ?: @"", SPRouterString(favorite[SPRouterSSHHostKey]) ?: @""];
}

+ (NSString *)sshKeyPathForFavorite:(NSDictionary *)favorite
{
	// one implementation for the passphrase's account and the key file item (SPSyncKeyFiles)
	return [SPSyncKeyFiles keyPathForFavorite:favorite];
}

#pragma mark - Per favorite

- (NSString *)dbPasswordForFavorite:(NSDictionary *)favorite
{
	NSString *name = [[self class] dbKeychainNameForFavorite:favorite];
	return name ? [self routerPasswordForName:name account:[[self class] dbKeychainAccountForFavorite:favorite]] : nil;
}

- (NSString *)sshPasswordForFavorite:(NSDictionary *)favorite
{
	NSString *name = [[self class] sshKeychainNameForFavorite:favorite];
	return name ? [self routerPasswordForName:name account:[[self class] sshKeychainAccountForFavorite:favorite]] : nil;
}

- (void)setDbPassword:(NSString *)dbPassword sshPassword:(NSString *)sshPassword forFavorite:(NSDictionary *)favorite
{
	NSString *dbName = [[self class] dbKeychainNameForFavorite:favorite];
	NSString *sshName = [[self class] sshKeychainNameForFavorite:favorite];
	if (dbName) {
		NSString *account = [[self class] dbKeychainAccountForFavorite:favorite];
		if (dbPassword) [self routerSetPassword:dbPassword forName:dbName account:account];
		else [self routerDeletePasswordForName:dbName account:account];
	}
	if (sshName) {
		NSString *account = [[self class] sshKeychainAccountForFavorite:favorite];
		if (sshPassword) [self routerSetPassword:sshPassword forName:sshName account:account];
		else [self routerDeletePasswordForName:sshName account:account];
	}
}

- (NSString *)keyPassphraseForKeyPath:(NSString *)keyPath
{
	if (!keyPath.length) return nil;
	return [self routerPasswordForName:SPRouterSSHService account:[keyPath stringByExpandingTildeInPath]];
}

- (void)setKeyPassphrase:(NSString *)passphrase forKeyPath:(NSString *)keyPath
{
	if (!keyPath.length) return;
	NSString *account = [keyPath stringByExpandingTildeInPath];
	if (passphrase) [self routerSetPassword:passphrase forName:SPRouterSSHService account:account];
	else [self routerDeletePasswordForName:SPRouterSSHService account:account];
}

#pragma mark - Moving between the Keychain and the store

/// name/account pairs of a favorite's Keychain items: db, SSH, and its key file's passphrase.
+ (NSArray<NSArray<NSString *> *> *)keychainItemsForFavorite:(NSDictionary *)favorite
{
	NSMutableArray *items = [NSMutableArray array];
	NSString *dbName = [self dbKeychainNameForFavorite:favorite];
	if (dbName) [items addObject:@[dbName, [self dbKeychainAccountForFavorite:favorite]]];
	NSString *sshName = [self sshKeychainNameForFavorite:favorite];
	if (sshName) [items addObject:@[sshName, [self sshKeychainAccountForFavorite:favorite]]];
	NSString *keyPath = [self sshKeyPathForFavorite:favorite];
	if (keyPath) [items addObject:@[SPRouterSSHService, keyPath]];
	return items;
}

- (void)migrateFromKeychain:(SPKeychain *)keychain favorites:(NSDictionary *)section
{
	if (!keychain) return;
	BOOL bypassed = keychain.bypassesRouter;
	keychain.bypassesRouter = YES;

	NSDictionary<NSString *, NSDictionary *> *favorites = section ? [SPSyncPayloads favoritesByLocalKeyInSection:section] : @{};
	NSMutableOrderedSet *unreadable;
	@synchronized ([self lock]) {
		unreadable = [NSMutableOrderedSet orderedSetWithArray:_state.unreadableKeychainFavorites ?: @[]];
	}

	// One batch with Keychain user interaction off: legacy (file keychain) items ignore kSecUseAuthenticationUIFail
	[keychain performWithoutUserInteraction:^{
	for (NSString *localKey in [favorites.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		BOOL anyUnreadable = NO;
		for (NSArray<NSString *> *item in [[self class] keychainItemsForFavorite:favorites[localKey]]) {
			if ([self routerHasPasswordForName:item[0] account:item[1]]) continue; // the store's copy is kept
			OSStatus status = errSecItemNotFound;
			NSString *password = [keychain passwordSilentlyForName:item[0] account:item[1] status:&status];
			if (status == errSecSuccess && password) {
				[self routerSetPassword:password forName:item[0] account:item[1]];
			} else if (SPRouterIsUnreadable(status)) {
				anyUnreadable = YES;
			}
		}
		if (anyUnreadable) [unreadable addObject:localKey];
		else [unreadable removeObject:localKey];
	}
	}];

	// Favorites no longer in the section leave the list
	NSMutableOrderedSet *kept = [NSMutableOrderedSet orderedSet];
	for (NSString *key in unreadable) if (favorites[key]) [kept addObject:key];
	@synchronized ([self lock]) {
		_state.unreadableKeychainFavorites = kept.array;
	}

	keychain.bypassesRouter = bypassed;
}

- (NSDictionary<NSString *, NSString *> *)secretsSnapshot
{
	@synchronized ([self lock]) {
		return [_state.secrets copy];
	}
}

- (NSUInteger)deleteMigratedKeychainItems:(SPKeychain *)keychain
{
	if (!keychain) return 0;
	BOOL bypassed = keychain.bypassesRouter;
	keychain.bypassesRouter = YES;

	__block NSUInteger deleted = 0;
	NSDictionary *secrets = [self secretsSnapshot];
	[keychain performWithoutUserInteraction:^{
		for (NSString *key in secrets) {
			NSString *name, *account;
			if (!SPRouterSplitSecretKey(key, &name, &account)) continue;
			OSStatus status = errSecItemNotFound;
			NSString *inKeychain = [keychain passwordSilentlyForName:name account:account status:&status];
			if (status != errSecSuccess || ![inKeychain isEqualToString:secrets[key]]) continue;
			[keychain deletePasswordForName:name account:account];
			if (![keychain passwordExistsForName:name account:account]) deleted++;
		}
	}];

	keychain.bypassesRouter = bypassed;
	return deleted;
}

- (BOOL)writeBackToKeychain:(SPKeychain *)keychain
{
	if (!keychain) return NO;
	BOOL bypassed = keychain.bypassesRouter;
	keychain.bypassesRouter = YES;

	BOOL allWritten = YES;
	NSDictionary *secrets = [self secretsSnapshot];
	for (NSString *key in secrets) {
		NSString *name, *account;
		if (!SPRouterSplitSecretKey(key, &name, &account)) continue;
		NSString *password = secrets[key];
		// Silent calls only (this runs on the sync queue): never SPKeychain's error alert, which needs the main thread;
		// a failure shows up in the check below and the password stays in the store
		OSStatus writeStatus = errSecSuccess;
		if ([keychain passwordExistsForName:name account:account]) {
			OSStatus status = errSecItemNotFound;
			NSString *current = [keychain passwordSilentlyForName:name account:account status:&status];
			if (status != errSecSuccess || ![current isEqualToString:password]) {
				writeStatus = [keychain moveItemSilentlyWithName:name account:account toName:name account:account password:password];
			}
		} else {
			// SSH passphrases labelled as SPSSHTunnel labels the ones it saves
			NSString *label = [name isEqualToString:SPRouterSSHService] ? [NSString stringWithFormat:@"SSH: %@", account] : name;
			writeStatus = [keychain addPasswordSilently:password forName:name account:account withLabel:label];
		}
		if (writeStatus != errSecSuccess) NSLog(@"Sync couldn't write a password back to the Keychain (%d); it stays in the sync store.", (int)writeStatus);

		// Removed from the store only once the Keychain demonstrably holds it (a refused update of an existing item, or
		// one this build can't read back silently, keeps the newer password here)
		OSStatus check = errSecItemNotFound;
		NSString *written = [keychain passwordSilentlyForName:name account:account status:&check];
		if (check == errSecSuccess && [written isEqualToString:password]) {
			@synchronized ([self lock]) {
				// unless it changed meanwhile
				if ([_state.secrets[key] isEqualToString:password]) [_state.secrets removeObjectForKey:key];
			}
		} else {
			allWritten = NO;
		}
	}
	if (allWritten) {
		@synchronized ([self lock]) {
			_state.unreadableKeychainFavorites = @[];
		}
	}

	keychain.bypassesRouter = bypassed;
	return allWritten;
}

@end
