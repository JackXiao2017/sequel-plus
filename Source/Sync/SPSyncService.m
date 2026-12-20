//
//  SPSyncService.m
//  Sequel Plus
//
//  Threading: the public API is main-thread. Everything that touches the session (API, state, engine, router) runs on
//  _queue (serial), so passes, sign-in, settings changes and sign-out never overlap. The UI-facing properties are set
//  on the main thread from snapshots the queue publishes (the UI never reads SPSyncState: the engine holds
//  @synchronized(state) during a pass and dispatch_syncs to the main thread for its questions).
//

#import "SPSyncService.h"
#import "SPSyncCrypto.h"
#import "SPSyncState.h"
#import "SPSyncPasswordRouter.h"
#import "SPSyncKeyFiles.h"
#import "SPSSHDefaultKeys.h"
#import "SPSyncPayloads.h"
#import "SPSyncAppStore.h"
#import "SPKeychain.h"
#import "SPQueryScriptStore.h"
#import "SPSequelPlusMigration.h"
#import "SPConstants.h"
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#else
#import <AppKit/AppKit.h>
#endif
#import <CommonCrypto/CommonDigest.h>

NSString * const SPSyncDefaultServerURL = @"https://sync.hklobster.com";

/// A sync server on this Mac (http or https, host exactly 127.0.0.1 or localhost): only tests run one.
static BOOL SPSyncIsLocalTestServer(NSString *address)
{
	if (![address isKindOfClass:[NSString class]]) return NO;
	NSURLComponents *c = [NSURLComponents componentsWithString:address];
	NSString *host = c.host.lowercaseString;
	return ([c.scheme isEqualToString:@"http"] || [c.scheme isEqualToString:@"https"]) && ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]);
}
NSString * const SPSyncCredentialsService = @"Sequel Plus Sync";
NSString * const SPSyncAutoSyncIntervalKey = @"SPSyncAutoSyncInterval";

static const NSInteger SPSyncServiceErrorCode = 1300;

static NSError *SPSyncServiceError(NSString *message)
{
	return [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncServiceErrorCode userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *SPSyncStringOrNil(id value) { return [value isKindOfClass:[NSString class]] ? value : nil; }

/// The server's error code of an API error.
static NSString *SPSyncServerCode(NSError *error) { return SPSyncStringOrNil(error.userInfo[SPSyncServerErrorKey]); }

static NSString *SPSyncSHA256Hex(NSString *string)
{
	NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
	NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
	for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
	return hex;
}

@interface SPSyncService ()
@property (nonatomic, readwrite) SPSyncStatus status;
@property (nonatomic, readwrite, nullable) NSDate *lastSyncDate;
@property (nonatomic, readwrite, nullable) NSString *lastErrorMessage;
@property (nonatomic, readwrite, nullable) NSString *email;
@property (nonatomic, readwrite) BOOL syncPasswords;
@property (nonatomic, readwrite) BOOL syncQueryScripts;
@property (nonatomic, readwrite) BOOL syncQueryFavorites;
@property (nonatomic, readwrite) NSArray<NSString *> *unreadableFavoriteNames;
@property (nonatomic, readwrite) BOOL paused;
@property (nonatomic, readwrite, getter=isSignedIn) BOOL signedIn;
@property (nonatomic, readwrite) NSUInteger completedPassCount;
@property (nonatomic, readwrite) BOOL awaitingChoice;
@property (nonatomic, readwrite) BOOL localChangesPending;
@end

@implementation SPSyncService {
	NSURL *_directory;
	id<SPSyncCredentialStore> _credentialStore;
	SPSyncTransport _transport;
	id<SPSyncLocalStore> _favorites;
	SPSyncBackups *_backups;
	dispatch_queue_t _queue;

	// Owned by _queue
	SPSyncAPI *_api;
	SPSyncState *_state;
	SPSyncEngine *_engine;
	SPSyncAppStore *_appStore;
	SPSyncPasswordRouter *_router;
	NSData *_vaultKey;
	NSString *_credentialEmail;
	BOOL _routerInstalled;
	BOOL _migrationPending;   // restored in passwords mode without stored passwords: migrate before the next pass
	BOOL _syncing;
	BOOL _lastPassFailed;
	NSString *_modeMessage;   // passwords couldn't all be written back to the Keychain
	NSUInteger _passesRun;
	BOOL _saveScheduled;      // a state save for router changes is queued or running (guarded by @synchronized(self))
	BOOL _saveRequested;      // a router change since that save took its snapshot (guarded by @synchronized(self))

	// Owned by the main thread
	BOOL _started;
	BOOL _passRunning, _passPending, _pendingManual;
	NSUInteger _debounceGeneration, _scriptDebounceGeneration;
	NSTimer *_timer;
	NSDate *_lastPassStartedAt; // the latest automatic check's reference (with lastSyncDate)
	NSDictionary<NSString *, NSString *> *_scriptItemIDs;
	BOOL _installedBackupHandler;
#if TARGET_OS_IPHONE
	NSString *_systemDeviceName; // UIDevice's name, read on the main thread at init (UIDevice is main-thread API)
#endif
}

#pragma mark - Setup

#if TARGET_OS_IPHONE
// Sequel Plus for iPad: no shared service (its favorites store is the iPad's own): the app makes one with
// -initWithDirectory:credentialStore:transport:favorites:
#else
+ (instancetype)sharedService
{
	static SPSyncService *shared = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSURL *directory = [SPSyncState defaultDirectory:NULL];
		if (!directory) {
			NSURL *support = [[SPSequelPlusApplicationSupportURL() URLByAppendingPathComponent:SPSequelPlusSupportFolderName isDirectory:YES] URLByAppendingPathComponent:@"Data" isDirectory:YES];
			directory = [support URLByAppendingPathComponent:@"Sync" isDirectory:YES];
		}
		shared = [[self alloc] initWithDirectory:directory credentialStore:[[SPSyncKeychainCredentialStore alloc] init]
		                               transport:nil favorites:[[SPSyncFavoritesControllerStore alloc] init]];
		shared.queryScriptStore = [SPQueryScriptStore sharedStore];
		shared.queryFavorites = [SPSyncAppQueryFavorites appQueryFavorites];
		shared.settingsDefaults = [NSUserDefaults standardUserDefaults];
		shared.defaultKeys = [SPSSHDefaultKeys sharedKeys];
	});
	return shared;
}
#endif

- (instancetype)initWithDirectory:(NSURL *)directory credentialStore:(id<SPSyncCredentialStore>)credentialStore
                        transport:(SPSyncTransport)transport favorites:(id<SPSyncLocalStore>)favorites
{
	if ((self = [super init])) {
		_directory = directory;
		_credentialStore = credentialStore;
		_transport = [transport copy];
		_favorites = favorites;
		_backups = [[SPSyncBackups alloc] initWithDirectory:[directory URLByAppendingPathComponent:@"Backups" isDirectory:YES]];
		_queue = dispatch_queue_create("com.sequelplus.sync", DISPATCH_QUEUE_SERIAL);
		_debounceInterval = 3;
		_scriptDebounceInterval = 10;
		_periodicInterval = 300;
		_serverURL = SPSyncDefaultServerURL;
		_unreadableFavoriteNames = @[];
		_keychain = [[SPKeychain alloc] init];
		_keychain.bypassesRouter = YES;
#if TARGET_OS_IPHONE
		// An iPad app is usually suspended (and may be killed) in the background, without a terminate notification
		[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationWillTerminate:) name:UIApplicationWillTerminateNotification object:nil];
		[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationWillTerminate:) name:UIApplicationDidEnterBackgroundNotification object:nil];
		_systemDeviceName = [NSThread isMainThread] ? [UIDevice currentDevice].name : nil;
#else
		[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationWillTerminate:) name:NSApplicationWillTerminateNotification object:nil];
#endif
	}
	return self;
}

- (void)dealloc
{
	[_timer invalidate];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)setKeychain:(SPKeychain *)keychain
{
	_keychain = keychain;
	_keychain.bypassesRouter = YES;
}

- (SPSyncAPI *)newAPIForServer:(NSString *)server error:(NSError **)error
{
	NSURL *url = server.length ? [NSURL URLWithString:[server stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]] : nil;
	SPSyncAPI *api = url ? [[SPSyncAPI alloc] initWithBaseURL:url transport:_transport] : nil;
	if (!api && error) *error = SPSyncServiceError(NSLocalizedString(@"The sync service couldn't be reached.", @"sync: bad server address"));
	return api;
}

- (NSString *)currentDeviceName
{
	if (self.deviceName.length) return self.deviceName;
#if TARGET_OS_IPHONE
	NSString *name = _systemDeviceName;
	return name.length ? name : @"iPad";
#else
	NSString *name = [[NSHost currentHost] localizedName];
	return name.length ? name : @"Mac";
#endif
}

#pragma mark - Account (main thread → queue)

/// Main thread after an account call. defer: no pass until the choice is confirmed (awaitingChoice).
- (void)finishSignIn:(BOOL)ok defer:(BOOL)defer error:(NSError *)error completion:(void (^)(NSError *))completion
{
	dispatch_async(dispatch_get_main_queue(), ^{
		if (defer) self.awaitingChoice = ok;
		if (completion) completion(ok ? nil : error);
		if (ok && !defer) [self requestPassManual:YES];
	});
}

- (void)signInWithServer:(NSString *)server email:(NSString *)email password:(NSString *)password completion:(void (^)(NSError *))completion
{
	[self signInWithServer:server email:email password:password deferringFirstPass:NO completion:completion];
}

- (void)signInWithServer:(NSString *)server email:(NSString *)email password:(NSString *)password deferringFirstPass:(BOOL)defer completion:(void (^)(NSError *))completion
{
	if (defer) self.awaitingChoice = YES; // from now: no automatic pass slips in before the choice
	NSString *deviceName = [self.deviceName copy];
	dispatch_async(_queue, ^{
		NSError *error = nil;
		BOOL ok = [self queue_signInWithServer:server email:email password:password deviceName:deviceName error:&error];
		if (ok && defer) [self queue_loadAccountSettings];
		if (ok && defer) [self queue_beginPendingChoice];
		[self queue_publish];
		[self finishSignIn:ok defer:defer error:error completion:completion];
	});
}

- (void)createAccountWithServer:(NSString *)server email:(NSString *)email invitationCode:(NSString *)code password:(NSString *)password completion:(void (^)(NSError *))completion
{
	[self createAccountWithServer:server email:email invitationCode:code password:password deferringFirstPass:NO completion:completion];
}

- (void)createAccountWithServer:(NSString *)server email:(NSString *)email invitationCode:(NSString *)code password:(NSString *)password deferringFirstPass:(BOOL)defer completion:(void (^)(NSError *))completion
{
	if (defer) self.awaitingChoice = YES; // from now: no automatic pass slips in before the choice
	NSString *deviceName = [self.deviceName copy];
	dispatch_async(_queue, ^{
		NSError *error = nil;
		BOOL ok = [self queue_createAccountWithServer:server email:email code:code password:password deviceName:deviceName error:&error];
		if (ok && defer) [self queue_beginPendingChoice];
		[self queue_publish];
		[self finishSignIn:ok defer:defer error:error completion:completion];
	});
}

- (void)requestPasswordResetForEmail:(NSString *)email completion:(void (^)(NSError *))completion
{
	NSString *server = [self.serverURL copy];
	dispatch_async(_queue, ^{
		NSError *error = nil;
		SPSyncAPI *api = [self newAPIForServer:server error:&error];
		BOOL ok = api && [api requestPasswordResetForEmail:[SPSyncCrypto normalizedEmail:email] error:&error];
		dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok ? nil : error); });
	});
}

- (void)completePasswordResetWithEmail:(NSString *)email code:(NSString *)code newPassword:(NSString *)password completion:(void (^)(NSError *))completion
{
	[self completePasswordResetWithEmail:email code:code newPassword:password deferringFirstPass:NO completion:completion];
}

- (void)completePasswordResetWithEmail:(NSString *)email code:(NSString *)code newPassword:(NSString *)password deferringFirstPass:(BOOL)defer completion:(void (^)(NSError *))completion
{
	if (defer) self.awaitingChoice = YES; // from now: no automatic pass slips in before the choice
	NSString *server = [self.serverURL copy];
	NSString *deviceName = [self.deviceName copy];
	dispatch_async(_queue, ^{
		NSError *error = nil;
		BOOL ok = [self queue_completeResetWithServer:server email:email code:code password:password deviceName:deviceName error:&error];
		if (ok && defer) [self queue_beginPendingChoice];
		[self queue_publish];
		[self finishSignIn:ok defer:defer error:error completion:completion];
	});
}

- (void)setAwaitingChoice:(BOOL)awaitingChoice
{
	if (_awaitingChoice == awaitingChoice) return;
	_awaitingChoice = awaitingChoice;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPSyncStatusDidChangeNotification object:self];
}

- (void)confirmAccountChoiceWithCompletion:(void (^)(NSError *))completion
{
	[self confirmChoiceWithSyncPasswords:self.syncPasswords syncQueryScripts:self.syncQueryScripts syncQueryFavorites:self.syncQueryFavorites completion:completion];
}

- (void)confirmChoiceWithSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts completion:(void (^)(NSError *))completion
{
	[self confirmChoiceWithSyncPasswords:syncPasswords syncQueryScripts:syncQueryScripts syncQueryFavorites:self.syncQueryFavorites completion:completion];
}

- (void)confirmChoiceWithSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts syncQueryFavorites:(BOOL)syncQueryFavorites completion:(void (^)(NSError *))completion
{
	self.awaitingChoice = NO;
	[self setSyncPasswords:syncPasswords syncQueryScripts:syncQueryScripts syncQueryFavorites:syncQueryFavorites completion:completion];
}

- (void)setSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts completion:(void (^)(NSError *))completion
{
	[self setSyncPasswords:syncPasswords syncQueryScripts:syncQueryScripts syncQueryFavorites:self.syncQueryFavorites completion:completion];
}

- (void)setSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts syncQueryFavorites:(BOOL)syncQueryFavorites completion:(void (^)(NSError *))completion
{
	self.awaitingChoice = NO; // a choice was made: its pass runs below, automatic sync resumes
	dispatch_async(_queue, ^{
		NSError *error = nil;
		[self queue_setSyncPasswords:syncPasswords syncQueryScripts:syncQueryScripts syncQueryFavorites:syncQueryFavorites error:&error];
		[self queue_publish];
		dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
	});
}


- (void)syncNow
{
	[self requestPassManual:YES];
}

- (void)signOut
{
	[self signOutWithCompletion:nil];
}

- (void)signOutWithCompletion:(void (^)(NSError *))completion
{
	dispatch_async(_queue, ^{
		NSError *error = nil;
		[self queue_signOut:&error];
		[self queue_publish];
		dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
	});
}

- (void)devicesWithCompletion:(void (^)(NSArray<NSDictionary *> *, NSError *))completion
{
	dispatch_async(_queue, ^{
		NSError *error = nil;
		NSDictionary *answer = self->_api ? [self->_api devices:&error] : nil;
		if (!self->_api) error = SPSyncServiceError(NSLocalizedString(@"Not signed in to sync.", @"sync: not signed in"));
		NSArray *devices = [answer[@"devices"] isKindOfClass:[NSArray class]] ? answer[@"devices"] : (answer ? @[] : nil);
		dispatch_async(dispatch_get_main_queue(), ^{ completion(devices, devices ? nil : error); });
	});
}

- (void)removeDevice:(NSString *)deviceID completion:(void (^)(NSError *))completion
{
	dispatch_async(_queue, ^{
		NSError *error = nil;
		BOOL ok = self->_api && [self->_api removeDeviceWithID:deviceID error:&error];
		if (!self->_api) error = SPSyncServiceError(NSLocalizedString(@"Not signed in to sync.", @"sync: not signed in"));
		dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok ? nil : error); });
	});
}

- (void)readUnreadablePasswordsFromKeychainWithCompletion:(void (^)(NSArray<NSString *> *, NSArray<NSString *> *, NSArray<NSString *> *))completion
{
	dispatch_async(_queue, ^{
		// The favorites still listed: all their Keychain items, and those the store doesn't have yet
		SPSyncPasswordRouter *router = self->_router;
		SPSyncState *state = self->_state;
		NSMutableArray<NSDictionary *> *work = [NSMutableArray array];
		if (router && state && state.syncPasswords && self->_routerInstalled) {
			NSArray *unreadable;
			@synchronized (state.secretsLock) { unreadable = [state.unreadableKeychainFavorites copy]; }
			NSDictionary *section = unreadable.count ? [self->_appStore favoritesSection] : nil;
			NSDictionary *byKey = section ? [SPSyncPayloads favoritesByLocalKeyInSection:section] : @{};
			for (NSString *key in unreadable) {
				NSDictionary *favorite = byKey[key];
				if (!favorite) continue;
				NSArray *all = [SPSyncPasswordRouter keychainItemsForFavorite:favorite];
				NSMutableArray *missing = [NSMutableArray array];
				for (NSArray<NSString *> *item in all) {
					if (![router routerHasPasswordForName:item[0] account:item[1]]) [missing addObject:item];
				}
				[work addObject:@{@"key": key, @"name": SPSyncStringOrNil(favorite[@"name"]) ?: @"", @"all": all, @"items": missing}];
			}
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			// The Keychain's own UI may ask the person (main thread); bypassesRouter: these are Keychain reads
			NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
			for (NSDictionary *entry in work) {
				NSMutableArray *read = [NSMutableArray array];
				BOOL unread = NO;
				for (NSArray<NSString *> *item in entry[@"items"]) {
					NSString *password = [self.keychain getPasswordForName:item[0] account:item[1]];
					if (password) [read addObject:@[item[0], item[1], password]];
					else if ([self.keychain passwordExistsForName:item[0] account:item[1]]) unread = YES;
				}
				[results addObject:@{@"key": entry[@"key"], @"name": entry[@"name"], @"all": entry[@"all"], @"read": read, @"unread": @(unread)}];
			}
			dispatch_async(self->_queue, ^{
				NSMutableArray *readNames = [NSMutableArray array], *unreadNames = [NSMutableArray array], *notFoundNames = [NSMutableArray array];
				// Stored only into the same session, still in "Favorites and passwords" with the router installed (the mode
				// may have gone off while the Keychain asked: then the passwords simply stay in the Keychain)
				if (router && self->_router == router && self->_state == state && state.syncPasswords && self->_routerInstalled) {
					NSMutableSet *done = [NSMutableSet set];
					for (NSDictionary *r in results) {
						for (NSArray<NSString *> *item in r[@"read"]) [router routerSetPassword:item[2] forName:item[0] account:item[1]];
						if ([r[@"read"] count]) [readNames addObject:r[@"name"]];
						BOOL stored = NO;
						for (NSArray<NSString *> *item in r[@"all"]) if ([router routerHasPasswordForName:item[0] account:item[1]]) { stored = YES; break; }
						if ([r[@"unread"] boolValue]) [unreadNames addObject:r[@"name"]];
						else if (stored) [done addObject:r[@"key"]];
						else [notFoundNames addObject:r[@"name"]]; // none of its passwords is anywhere: re-enter it
					}
					@synchronized (state.secretsLock) {
						NSMutableArray *kept = [NSMutableArray array];
						for (NSString *key in state.unreadableKeychainFavorites) if (![done containsObject:key]) [kept addObject:key];
						state.unreadableKeychainFavorites = kept;
					}
					[state save:NULL];
				}
				[self queue_publish];
				dispatch_async(dispatch_get_main_queue(), ^{
					if (readNames.count) [self requestPassManual:NO]; // upload them
					if (completion) completion(readNames, unreadNames, notFoundNames);
				});
			});
		});
	});
}

#pragma mark - Account (queue)

/// Deferred sign-in, after the account's settings were read: the choice waits for the person, persisted (a relaunch
/// before it is confirmed still waits, and moves no password).
- (void)queue_beginPendingChoice
{
	if (!_state) return;
	if (!_state.pendingChoice) _state.pendingChoice = @{@"syncPasswords": @(_state.syncPasswords), @"syncQueryScripts": @(_state.syncQueryScripts), @"syncQueryFavorites": @(_state.syncQueryFavorites)};
	[_state save:NULL];
}

/// Deferred sign-in: the account's settings item, read before any pass so the choice shown is the account's (kept as
/// state.pendingChoice: this Mac's mode changes only once it is confirmed). It becomes the settings' merge base (a choice
/// confirmed afterwards counts as this Mac's change and wins the first pass), unless this Mac's state has an unsynced
/// settings change of its own.
- (void)queue_loadAccountSettings
{
	if (!_api || !_state || !_vaultKey) return;
	NSDictionary *found = nil;
	long long version = 0, cursor = 0;
	for (NSUInteger pages = 0; pages < 10000; pages++) {
		NSDictionary *page = [_api itemsSince:cursor error:NULL];
		if (!page) return;
		NSArray *items = [page[@"items"] isKindOfClass:[NSArray class]] ? page[@"items"] : @[];
		for (NSDictionary *item in items) {
			if (![item isKindOfClass:[NSDictionary class]]) continue;
			cursor = MAX(cursor, [item[@"version"] longLongValue]);
			if (![item[@"id"] isEqual:SPSyncSettingsItemID]) continue;
			found = nil;
			NSString *ciphertext = SPSyncStringOrNil(item[@"ciphertext"]);
			if ([item[@"deleted"] boolValue] || !ciphertext) continue;
			NSData *json = [SPSyncCrypto decryptPayload:ciphertext vaultKey:_vaultKey itemID:SPSyncSettingsItemID kind:SPSyncKindSettings error:NULL];
			id payload = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] : nil;
			if (![payload isKindOfClass:[NSDictionary class]]) continue;
			id schema = payload[@"schema"];
			if (schema && (![schema isKindOfClass:[NSNumber class]] || [schema integerValue] > 1)) continue;
			found = payload;
			version = [item[@"version"] longLongValue];
		}
		if (![page[@"more"] boolValue] || !items.count) break;
	}
	if (!found) return;
	NSDictionary *base = _state.items[SPSyncSettingsItemID][@"base"];
	BOOL favoritesChangedHere = [base isKindOfClass:[NSDictionary class]] && base[@"syncQueryFavorites"] && [base[@"syncQueryFavorites"] boolValue] != _state.syncQueryFavorites;
	if ([base isKindOfClass:[NSDictionary class]] && ([base[@"syncPasswords"] boolValue] != _state.syncPasswords || [base[@"syncQueryScripts"] boolValue] != _state.syncQueryScripts || favoritesChangedHere)) return;
	// An account whose settings don't have syncQueryFavorites yet (written by an app without it) shows this Mac's choice
	BOOL favorites = found[@"syncQueryFavorites"] ? [found[@"syncQueryFavorites"] boolValue] : _state.syncQueryFavorites;
	_state.pendingChoice = @{@"syncPasswords": @([found[@"syncPasswords"] boolValue]), @"syncQueryScripts": @([found[@"syncQueryScripts"] boolValue]), @"syncQueryFavorites": @(favorites)};
	_state.items[SPSyncSettingsItemID] = @{@"kind": SPSyncKindSettings, @"version": @(version), @"base": found};
	[_state save:NULL];
}

/// The message shown for a failed account call.
- (NSError *)accountError:(NSError *)error
{
	NSString *code = SPSyncServerCode(error);
	if ([code isEqualToString:@"not-invited"]) {
		return SPSyncServiceError(NSLocalizedString(@"This email hasn't been invited. Ask the administrator for an invitation.", @"sync: email not invited"));
	}
	if ([code isEqualToString:@"bad-credentials"]) {
		return SPSyncServiceError(NSLocalizedString(@"The email or password is wrong.", @"sync: bad credentials"));
	}
	return error ?: SPSyncServiceError(NSLocalizedString(@"The sync service couldn't be reached or answered unexpectedly.", @"sync: generic API error"));
}

- (NSDictionary *)newKDF
{
	return @{@"alg": @"pbkdf2-sha256", @"iterations": @([SPSyncCrypto defaultIterations])};
}

- (NSData *)masterKeyForPassword:(NSString *)password email:(NSString *)email kdf:(NSDictionary *)kdf error:(NSError **)error
{
	NSUInteger iterations = [kdf isKindOfClass:[NSDictionary class]] ? [kdf[@"iterations"] unsignedIntegerValue] : 0;
	NSData *master = [SPSyncCrypto masterKeyForPassword:password email:email iterations:iterations];
	if (!master && error) *error = SPSyncServiceError(NSLocalizedString(@"The account's key settings aren't supported by this version.", @"sync: bad kdf"));
	return master;
}

- (BOOL)queue_signInWithServer:(NSString *)server email:(NSString *)rawEmail password:(NSString *)password deviceName:(NSString *)deviceName error:(NSError **)error
{
	NSString *email = [SPSyncCrypto normalizedEmail:rawEmail];
	SPSyncAPI *api = [self newAPIForServer:server error:error];
	if (!api) return NO;
	NSError *e = nil;
	NSDictionary *params = [api kdfForEmail:email error:&e];
	if (!params) { if (error) *error = [self accountError:e]; return NO; }
	NSData *master = [self masterKeyForPassword:password email:email kdf:params[@"kdf"] error:error];
	if (!master) return NO;
	return [self queue_openSessionWithAPI:api server:server email:email masterKey:master deviceName:deviceName error:error];
}

- (BOOL)queue_createAccountWithServer:(NSString *)server email:(NSString *)rawEmail code:(NSString *)code password:(NSString *)password deviceName:(NSString *)deviceName error:(NSError **)error
{
	NSString *email = [SPSyncCrypto normalizedEmail:rawEmail];
	SPSyncAPI *api = [self newAPIForServer:server error:error];
	if (!api) return NO;
	NSDictionary *kdf = [self newKDF];
	NSData *master = [self masterKeyForPassword:password email:email kdf:kdf error:error];
	NSData *vaultKey = [SPSyncCrypto newVaultKey];
	NSString *wrapped = (master && vaultKey) ? [SPSyncCrypto wrapVaultKey:vaultKey wrapKey:[SPSyncCrypto wrapKeyFromMasterKey:master]] : nil;
	if (!wrapped) {
		if (error && master) *error = SPSyncServiceError(NSLocalizedString(@"The account's key couldn't be made.", @"sync: vault key failed"));
		return NO;
	}
	NSError *e = nil;
	NSString *authKey = [SPSyncCrypto base64URLStringFromData:[SPSyncCrypto authKeyFromMasterKey:master]];
	if (![api createAccountWithEmail:email invitationCode:[code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] authKey:authKey kdf:kdf wrappedVaultKey:wrapped error:&e]) {
		if (error) *error = [self accountError:e];
		return NO;
	}
	return [self queue_openSessionWithAPI:api server:server email:email masterKey:master deviceName:deviceName error:error];
}

- (BOOL)queue_completeResetWithServer:(NSString *)server email:(NSString *)rawEmail code:(NSString *)code password:(NSString *)password deviceName:(NSString *)deviceName error:(NSError **)error
{
	NSString *email = [SPSyncCrypto normalizedEmail:rawEmail];
	SPSyncAPI *api = [self newAPIForServer:server error:error];
	if (!api) return NO;
	NSDictionary *kdf = [self newKDF];
	NSData *master = [self masterKeyForPassword:password email:email kdf:kdf error:error];
	NSData *vaultKey = [SPSyncCrypto newVaultKey];
	NSString *wrapped = (master && vaultKey) ? [SPSyncCrypto wrapVaultKey:vaultKey wrapKey:[SPSyncCrypto wrapKeyFromMasterKey:master]] : nil;
	if (!wrapped) {
		if (error && master) *error = SPSyncServiceError(NSLocalizedString(@"The account's key couldn't be made.", @"sync: vault key failed"));
		return NO;
	}
	NSError *e = nil;
	NSString *authKey = [SPSyncCrypto base64URLStringFromData:[SPSyncCrypto authKeyFromMasterKey:master]];
	if (![api completePasswordResetWithEmail:email code:[code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] authKey:authKey kdf:kdf wrappedVaultKey:wrapped error:&e]) {
		if (error) *error = [self accountError:e];
		return NO;
	}
	return [self queue_openSessionWithAPI:api server:server email:email masterKey:master deviceName:deviceName error:error];
}

/// Opens a session and unwraps the vault key; then installs the account.
- (BOOL)queue_openSessionWithAPI:(SPSyncAPI *)api server:(NSString *)server email:(NSString *)email masterKey:(NSData *)master deviceName:(NSString *)deviceName error:(NSError **)error
{
	NSError *e = nil;
	NSString *authKey = [SPSyncCrypto base64URLStringFromData:[SPSyncCrypto authKeyFromMasterKey:master]];
	NSDictionary *answer = [api signInWithEmail:email authKey:authKey deviceName:deviceName.length ? deviceName : [self currentDeviceName] error:&e];
	if (!answer) { if (error) *error = [self accountError:e]; return NO; }
	NSString *wrapped = SPSyncStringOrNil(answer[@"wrappedVaultKey"]);
	NSData *vaultKey = wrapped ? [SPSyncCrypto unwrapVaultKey:wrapped wrapKey:[SPSyncCrypto wrapKeyFromMasterKey:master] error:NULL] : nil;
	if (vaultKey.length != 32) {
		if (error) *error = SPSyncServiceError(NSLocalizedString(@"The account's data key couldn't be opened with this password.", @"sync: unwrap failed"));
		[api signOutDevice:NULL];
		return NO;
	}
	return [self queue_installAccountWithAPI:api vaultKey:vaultKey server:server email:email answer:answer error:error];
}

/// The state for a new session: the current one when the vault key is the same (a device signed in again), else a
/// fresh one that keeps this Mac's synced passwords and settings (a reset vault or another account), so the next pass
/// merges the local favorites into the account as a first sync.
- (BOOL)queue_installAccountWithAPI:(SPSyncAPI *)api vaultKey:(NSData *)vaultKey server:(NSString *)server email:(NSString *)email answer:(NSDictionary *)answer error:(NSError **)error
{
	SPSyncState *state = (_state && [_vaultKey isEqualToData:vaultKey]) ? _state : nil;
	if (!state) {
		SPSyncState *previous = _state;
		state = [SPSyncState stateInDirectory:_directory vaultKey:vaultKey error:NULL];
		if (!state || previous) { // a state file of another vault key can't be opened: it is replaced
			[[NSFileManager defaultManager] removeItemAtURL:[_directory URLByAppendingPathComponent:@"state.sps"] error:NULL];
			state = [SPSyncState stateInDirectory:_directory vaultKey:vaultKey error:error];
			if (!state) return NO;
		}
		if (previous) {
			@synchronized (previous.secretsLock) {
				[state.secrets setDictionary:previous.secrets];
				state.unreadableKeychainFavorites = previous.unreadableKeychainFavorites;
			}
			state.syncPasswords = previous.syncPasswords;
			state.syncQueryScripts = previous.syncQueryScripts;
			state.syncQueryFavorites = previous.syncQueryFavorites;
			state.keychainCleanupPending = previous.keychainCleanupPending;
		}
	}
	state.serverURL = server;
	state.email = email;
	state.accountID = SPSyncStringOrNil(answer[@"accountId"]);
	state.deviceID = SPSyncStringOrNil(answer[@"deviceId"]);
	state.vaultGeneration = [answer[@"vaultGeneration"] longLongValue];
	state.needsSignIn = NO;
	state.paused = NO;
	state.lastError = nil;
	state.pendingChoice = nil; // a deferred sign-in sets it again
	if (![state save:error]) return NO;

	NSDictionary *credentials = @{@"vaultKey": vaultKey, @"refreshToken": api.refreshToken ?: @"", @"email": email};
	if (![_credentialStore save:credentials forService:SPSyncCredentialsService error:error]) return NO;

	[self queue_useAPI:api state:state vaultKey:vaultKey email:email restoring:NO];
	_lastPassFailed = NO;
	return YES;
}

/// Makes api/state the session: the engine (always this service as its delegate), the key files, the router.
- (void)queue_useAPI:(SPSyncAPI *)api state:(SPSyncState *)state vaultKey:(NSData *)vaultKey email:(NSString *)email restoring:(BOOL)restoring
{
	BOOL sameState = (state == _state);
	_api = api;
	_vaultKey = [vaultKey copy];
	_credentialEmail = [email copy];
	__weak SPSyncService *weakSelf = self;
	api.tokensChanged = ^(NSString *refreshToken) { [weakSelf saveRefreshToken:refreshToken]; };
	_state = state;

	_appStore = [[SPSyncAppStore alloc] initWithFavorites:_favorites scriptStore:self.queryScriptStore];
	_appStore.keychain = self.keychain;
	_appStore.defaultKeys = self.defaultKeys;
	_appStore.queryFavorites = self.queryFavorites;
	SPSyncPasswordRouter *router = (sameState && _router) ? _router : [[SPSyncPasswordRouter alloc] initWithState:state];
	router.secretsDidChange = ^{ [weakSelf scheduleStateSave]; };
	if (_routerInstalled && router != _router) [SPKeychain setRouter:router];
	_router = router;
	_appStore.router = router;
	_appStore.readsSecrets = _routerInstalled;

	_engine = [[SPSyncEngine alloc] initWithAPI:api state:state vaultKey:vaultKey localStore:_appStore backups:_backups delegate:self];
	// Keys from other devices go to Settings ▸ SSH Keys' folder (Data/SSH Keys) when there is one
	NSString *keysDirectory = self.defaultKeys.keysDirectory;
	_engine.keyFiles = [[SPSyncKeyFiles alloc] initWithKeysDirectory:(keysDirectory ? [NSURL fileURLWithPath:keysDirectory isDirectory:YES] : [_directory URLByAppendingPathComponent:@"Keys" isDirectory:YES])];
	if (self.clock) _engine.clock = self.clock;

	// "Favorites and passwords" (or passwords not yet written back): the app's lookups go to the store right away
	NSUInteger stored;
	@synchronized (state.secretsLock) { stored = state.secrets.count; }
	// A choice not confirmed yet (deferred sign-in) moves nothing: only passwords already in the store are routed
	BOOL passwordsMode = state.syncPasswords && !state.pendingChoice;
	if (!_routerInstalled && (passwordsMode || stored)) {
		if (passwordsMode && !stored) _migrationPending = YES; // nothing in the store yet: move the Keychain's in before the next pass
		[self queue_installRouter];
	}
}

/// Called by the API with each new refresh token (on the queue: the API is only used there).
- (void)saveRefreshToken:(NSString *)refreshToken
{
	NSData *vaultKey = _vaultKey;
	if (!vaultKey) return;
	NSError *error = nil;
	if (![_credentialStore save:@{@"vaultKey": vaultKey, @"refreshToken": refreshToken, @"email": _credentialEmail ?: @""} forService:SPSyncCredentialsService error:&error]) {
		NSLog(@"Sync couldn't store its new session token: %@", error.localizedDescription);
	}
}

- (void)queue_restore
{
	if (_state) return;
	NSError *error = nil;
	NSDictionary *credentials = [_credentialStore loadForService:SPSyncCredentialsService error:&error];
	NSData *vaultKey = credentials[@"vaultKey"];
	if (!vaultKey) {
		if (error) NSLog(@"Sync credentials couldn't be read: %@", error.localizedDescription);
		return;
	}
	SPSyncState *state = [SPSyncState stateInDirectory:_directory vaultKey:vaultKey error:&error];
	if (!state) {
		NSLog(@"Sync state couldn't be opened: %@", error.localizedDescription);
		return;
	}
	// The service address is hardcoded; an address saved by an older build is ignored, except a local test server's
	// (so a test's relaunch never reaches the real service)
	NSString *server = SPSyncIsLocalTestServer(state.serverURL) ? state.serverURL : SPSyncDefaultServerURL;
	SPSyncAPI *api = [self newAPIForServer:server error:NULL];
	if (!api) return;
	api.refreshToken = SPSyncStringOrNil(credentials[@"refreshToken"]);
	[self queue_useAPI:api state:state vaultKey:vaultKey email:SPSyncStringOrNil(credentials[@"email"]) ?: state.email restoring:YES];
}

- (void)queue_setSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts syncQueryFavorites:(BOOL)syncQueryFavorites error:(NSError **)error
{
	if (!_engine) {
		if (error) *error = SPSyncServiceError(NSLocalizedString(@"Not signed in to sync.", @"sync: not signed in"));
		return;
	}
	_state.pendingChoice = nil; // the choice is made
	if (syncPasswords && (!_state.syncPasswords || !_routerInstalled)) {
		// On: Keychain → store (one silent batch), then the app's lookups use the store; the moved Keychain items are
		// deleted after the first successful upload.
		if (!_routerInstalled || _migrationPending) [self queue_migrate];
		if (!_routerInstalled) [self queue_installRouter];
		_state.syncPasswords = YES;
	} else if (!syncPasswords && _state.syncPasswords) {
		// Off: store → Keychain first; anything that can't be written back keeps the mode on (nothing is lost)
		if (![self queue_writeBack]) {
			if (error) *error = SPSyncServiceError(_modeMessage);
			return;
		}
		_state.syncPasswords = NO;
	}
	_state.syncQueryScripts = syncQueryScripts;
	_state.syncQueryFavorites = syncQueryFavorites;
	[_state save:NULL];
	[self queue_runPassManual:YES error:error];
}

- (void)queue_signOut:(NSError **)error
{
	if (_router) {
		NSUInteger stored;
		@synchronized (_state.secretsLock) { stored = _state.secrets.count; }
		if ((_routerInstalled || stored) && ![self queue_writeBack]) {
			if (error) *error = SPSyncServiceError(_modeMessage);
			return;
		}
	}
	if (_api && !_state.needsSignIn) [_api signOutDevice:NULL];
	[_credentialStore removeForService:SPSyncCredentialsService error:NULL];

	// The sync folder goes, except the backups and the key files favorites may point at
	NSFileManager *fm = [NSFileManager defaultManager];
	for (NSURL *url in [fm contentsOfDirectoryAtURL:_directory includingPropertiesForKeys:nil options:0 error:NULL]) {
		NSString *name = url.lastPathComponent;
		if ([name isEqualToString:@"Backups"] || [name isEqualToString:@"Keys"]) continue;
		[fm removeItemAtURL:url error:NULL];
	}

	if (_routerInstalled) [self queue_uninstallRouter];
	_api.tokensChanged = nil;
	_api = nil; _state = nil; _engine = nil; _appStore = nil; _router = nil; _vaultKey = nil; _credentialEmail = nil;
	_migrationPending = NO; _lastPassFailed = NO; _modeMessage = nil;
}

#pragma mark - Saving router changes

/// Any thread. A password the app saved through the router (a favorite's, an SSH passphrase) is written to state.sps
/// soon, whether or not a pass runs (none may: paused, NeedsSignIn, no trigger); its Keychain copy may be gone already.
/// Coalesced: one save on the queue covers every change made before it runs.
- (void)scheduleStateSave
{
	@synchronized (self) {
		_saveRequested = YES;
		if (_saveScheduled) return;
		_saveScheduled = YES;
	}
	dispatch_async(_queue, ^{ [self queue_saveScheduledState]; });
}

/// Cleared only once a save covers every change requested so far (quitting waits while it's set). The router also
/// journals each change synchronously (SPSyncState -journalSecretsLocked), so a quit before this runs loses nothing.
- (void)queue_saveScheduledState
{
	for (;;) {
		@synchronized (self) { _saveRequested = NO; }
		NSError *error = nil;
		if (_state && ![_state save:&error]) NSLog(@"Sync couldn't save its store: %@", error.localizedDescription);
		@synchronized (self) {
			if (!_saveRequested) { _saveScheduled = NO; return; }
		}
	}
}

/// Quitting: the pending router changes are saved before the app goes (waiting for a running pass at most a few seconds;
/// a pass waiting for the main thread can't finish while it waits here, the pass's own state save covers that case
/// only if it completes).
- (void)applicationWillTerminate:(NSNotification *)notification
{
	BOOL pending;
	@synchronized (self) { pending = _saveScheduled; }
	if (!pending) return;
	dispatch_semaphore_t saved = dispatch_semaphore_create(0);
	dispatch_async(_queue, ^{
		[self queue_saveScheduledState];
		dispatch_semaphore_signal(saved);
	});
	dispatch_semaphore_wait(saved, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
}

#pragma mark - Passwords mode (queue)

- (void)queue_installRouter
{
	[SPKeychain setRouter:_router];
	_routerInstalled = YES;
	_appStore.readsSecrets = YES;
}

- (void)queue_uninstallRouter
{
	if ([SPKeychain router] == _router) [SPKeychain setRouter:nil];
	_routerInstalled = NO;
	_appStore.readsSecrets = NO;
}

- (void)queue_migrate
{
	[_router migrateFromKeychain:self.keychain favorites:[_appStore favoritesSection]];
	_state.keychainCleanupPending = YES;
	_migrationPending = NO;
	[_state save:NULL];
}

/// Writes every stored secret back to the Keychain; on success stops routing and empties the store. NO (with
/// _modeMessage set): some couldn't be written; the store and the router stay.
- (BOOL)queue_writeBack
{
	if (![_router writeBackToKeychain:self.keychain]) {
		_modeMessage = NSLocalizedString(@"Some passwords couldn't be written back to the Keychain, so they stay in the sync store. Allow Sequel Plus to use those Keychain items and try again.", @"sync: write-back failed");
		[_state save:NULL];
		return NO;
	}
	if (_routerInstalled) [self queue_uninstallRouter];
	@synchronized (_state.secretsLock) {
		[_state.secrets removeAllObjects];
		_state.unreadableKeychainFavorites = @[];
	}
	_state.keychainCleanupPending = NO;
	_modeMessage = nil;
	[_state save:NULL];
	return YES;
}

/// After a pass: the account's choice (maybe changed on another device) decides the routing. YES = the Keychain's
/// passwords were just moved into the store and must be uploaded by another pass.
- (BOOL)queue_applyPasswordMode
{
	if (_state.syncPasswords && (!_routerInstalled || _migrationPending)) {
		[self queue_migrate];
		if (!_routerInstalled) [self queue_installRouter];
		return YES;
	}
	if (!_state.syncPasswords && _routerInstalled) [self queue_writeBack];
	return NO;
}

#pragma mark - Passes

/// Main thread. One pass at a time; a request during a pass schedules one more.
- (void)requestPassManual:(BOOL)manual
{
	if (!self.signedIn) return;
	if (!manual && (self.paused || self.awaitingChoice || self.status == SPSyncStatusNeedsSignIn)) return;
	if (manual && self.awaitingChoice) { [self confirmAccountChoiceWithCompletion:nil]; return; } // Sync Now: the choice shown
	if (_passRunning) {
		_passPending = YES;
		_pendingManual = _pendingManual || manual;
		return;
	}
	_passRunning = YES;
	_lastPassStartedAt = [NSDate date];
	dispatch_async(_queue, ^{
		[self queue_runPassManual:manual error:NULL];
		[self queue_publish];
		dispatch_async(dispatch_get_main_queue(), ^{
			self->_passRunning = NO;
			if (self->_passPending) {
				BOOL again = self->_pendingManual;
				self->_passPending = NO;
				self->_pendingManual = NO;
				[self requestPassManual:again];
			}
		});
	});
}

- (BOOL)queue_runPassManual:(BOOL)manual error:(NSError **)error
{
	if (!_engine) return NO;
	if (_state.pendingChoice) return NO; // waiting for the person's choice (confirming it runs the pass)
	if (_state.needsSignIn) {
		if (error) *error = SPSyncServiceError(_state.lastError ?: NSLocalizedString(@"Sign in to sync again.", @"sync: needs sign-in"));
		return NO;
	}
	if (_state.paused) {
		if (!manual) return NO;
		_state.paused = NO;
		[_state save:NULL];
	}
	if (_migrationPending) [self queue_migrate];
	[_appStore prepareForSync];

	_syncing = YES;
	[self queue_publish];
	NSError *passError = nil;
	BOOL ok = [self queue_syncOnce:&passError];
	if (ok && [self queue_applyPasswordMode]) ok = [self queue_syncOnce:&passError]; // upload what was just moved in
	if (ok && _routerInstalled && _state.syncPasswords && _state.keychainCleanupPending) {
		[_router deleteMigratedKeychainItems:self.keychain];
		_state.keychainCleanupPending = NO;
		[_state save:NULL];
	}
	_syncing = NO;
	// What was saved here before this pass is sent (a save during the pass marks it again after the pass: same queue)
	if (ok && _state.localChangesPending) {
		_state.localChangesPending = NO;
		[_state save:NULL];
	}
	if (!ok && error) *error = passError;
	return ok;
}

- (BOOL)queue_syncOnce:(NSError **)error
{
	NSError *e = nil;
	BOOL ok = [_engine syncOnce:&e];
	_passesRun++;
	_lastPassFailed = !ok;
	if (ok) return YES;

	NSString *code = SPSyncServerCode(e);
	if ([code isEqualToString:@"vault-reset"] || [code isEqualToString:@"bad-refresh"] || ([e.domain isEqualToString:SPSyncErrorDomain] && e.code == 401)) {
		// Signed out elsewhere or the vault was reset: stop, keep everything local (and the synced passwords routed)
		_state.needsSignIn = YES;
		_state.lastError = [code isEqualToString:@"vault-reset"]
			? NSLocalizedString(@"The sync password was reset on another device. Sign in again with the new password; your favorites on this Mac are kept.", @"sync: vault reset")
			: NSLocalizedString(@"This Mac was signed out of sync. Sign in again; your favorites on this Mac are kept.", @"sync: signed out elsewhere");
		[_state save:NULL];
	} else if ([e.domain isEqualToString:SPSyncErrorDomain] && e.code == SPSyncErrorCancelled) {
		// The engine doesn't remember a cancelled first sync: automatic sync pauses until Sync Now (persisted for relaunches)
		_state.paused = YES;
		[_state save:NULL];
	}
	if (error) *error = e;
	return NO;
}

#pragma mark - Status (queue → main)

- (void)queue_publish
{
	NSMutableDictionary *s = [NSMutableDictionary dictionary];
	SPSyncState *state = _state;
	s[@"signedIn"] = @(state != nil);
	s[@"syncing"] = @(_syncing);
	s[@"failed"] = @(_lastPassFailed);
	s[@"passes"] = @(_passesRun);
	if (state) {
		if (state.email) s[@"email"] = state.email;
		NSDictionary *pending = state.pendingChoice;
		s[@"awaitingChoice"] = @(pending != nil);
		s[@"syncPasswords"] = @(pending ? [pending[@"syncPasswords"] boolValue] : state.syncPasswords);
		s[@"syncQueryScripts"] = @(pending ? [pending[@"syncQueryScripts"] boolValue] : state.syncQueryScripts);
		s[@"syncQueryFavorites"] = @(pending && pending[@"syncQueryFavorites"] ? [pending[@"syncQueryFavorites"] boolValue] : state.syncQueryFavorites);
		s[@"paused"] = @(state.paused);
		s[@"localPending"] = @(state.localChangesPending);
		s[@"needsSignIn"] = @(state.needsSignIn);
		if (state.lastSyncAt) s[@"lastSyncAt"] = @(state.lastSyncAt);
		NSString *message = _modeMessage ?: state.lastError;
		if (message) s[@"message"] = message;
		s[@"scriptItemIDs"] = [state.itemIDByScriptKey copy] ?: @{};
		NSArray *unreadable;
		@synchronized (state.secretsLock) { unreadable = [state.unreadableKeychainFavorites copy]; }
		if (!_syncing) { // (during a pass the favorites are read by the engine; the list is updated after it)
			NSMutableArray *names = [NSMutableArray array];
			if (unreadable.count) {
				NSDictionary *section = [_appStore favoritesSection];
				NSDictionary *byKey = section ? [SPSyncPayloads favoritesByLocalKeyInSection:section] : @{};
				for (NSString *key in unreadable) {
					NSString *name = SPSyncStringOrNil(byKey[key][@"name"]);
					if (name) [names addObject:name];
				}
			}
			s[@"unreadable"] = names;
		}
	}
	dispatch_async(dispatch_get_main_queue(), ^{ [self applySnapshot:s]; });
}

- (void)applySnapshot:(NSDictionary *)s
{
	BOOL signedIn = [s[@"signedIn"] boolValue];
	self.signedIn = signedIn;
	if (!signedIn) self.awaitingChoice = NO;
	else self.awaitingChoice = [s[@"awaitingChoice"] boolValue]; // state.pendingChoice (persisted: a relaunch still waits)
	self.email = s[@"email"];
	self.syncPasswords = [s[@"syncPasswords"] boolValue];
	self.syncQueryScripts = [s[@"syncQueryScripts"] boolValue];
	self.syncQueryFavorites = [s[@"syncQueryFavorites"] boolValue];
	self.paused = [s[@"paused"] boolValue];
	self.localChangesPending = [s[@"localPending"] boolValue];
	self.lastSyncDate = s[@"lastSyncAt"] ? [NSDate dateWithTimeIntervalSince1970:[s[@"lastSyncAt"] longLongValue] / 1000.0] : nil;
	self.lastErrorMessage = s[@"message"];
	if (s[@"unreadable"]) self.unreadableFavoriteNames = s[@"unreadable"]; else if (!signedIn) self.unreadableFavoriteNames = @[];
	self.completedPassCount = [s[@"passes"] unsignedIntegerValue];
	_scriptItemIDs = s[@"scriptItemIDs"];

	SPSyncStatus status = SPSyncStatusOff;
	if (signedIn) {
		if ([s[@"needsSignIn"] boolValue]) status = SPSyncStatusNeedsSignIn;
		else if ([s[@"syncing"] boolValue]) status = SPSyncStatusSyncing;
		else if ([s[@"failed"] boolValue] || (self.lastErrorMessage && self.paused)) status = SPSyncStatusError;
		else status = SPSyncStatusIdle;
	}
	self.status = status;

	[self updateBackupHandler];
	[[NSNotificationCenter defaultCenter] postNotificationName:SPSyncStatusDidChangeNotification object:self];
}

#pragma mark - Query editor backups (main)

/// While scripts sync, a script the Query editor overwrites (one that arrived while it had its own text) is kept in
/// Backups under the script's item id (or a hash of its key), as the engine names its own script backups.
- (void)updateBackupHandler
{
	BOOL want = self.signedIn && self.syncQueryScripts && self.queryScriptStore;
	if (want && !_installedBackupHandler) {
#if TARGET_OS_IPHONE
		// Sequel Plus for iPad has no Query editor autosaver (SPQueryScriptAutosaver is AppKit)
#else
		__weak SPSyncService *weakSelf = self;
		SPSyncBackups *backups = _backups;
		[SPQueryScriptAutosaver setDefaultBackupText:^(NSString *text, NSString *key) {
			SPSyncService *service = weakSelf;
			if (!service || !text.length || !key.length) return;
			[backups backupText:text name:[service backupNameForScriptKey:key]];
		}];
#endif
		_installedBackupHandler = YES;
	} else if (!want && _installedBackupHandler) {
#if !TARGET_OS_IPHONE
		[SPQueryScriptAutosaver setDefaultBackupText:nil];
#endif
		_installedBackupHandler = NO;
	}
}

- (NSString *)backupNameForScriptKey:(NSString *)key
{
	NSString *itemID = SPSyncStringOrNil(_scriptItemIDs[key]);
	NSCharacterSet *unsafe = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF-"] invertedSet];
	if (itemID.length && [itemID rangeOfCharacterFromSet:unsafe].location == NSNotFound) return itemID;
	return SPSyncSHA256Hex(key ?: @"");
}

#pragma mark - Triggers (main)

- (void)restore
{
	// Synchronously, so the password router is in place before any connection reads a password. Nothing else has used
	// the queue yet at launch; the restore reads no favorites (no dispatch to the main thread while it waits).
	if (!self.signedIn) dispatch_sync(_queue, ^{ [self queue_restore]; });
}

+ (NSArray<NSNumber *> *)autoSyncIntervals
{
	return @[@60, @300, @600, @900, @1800, @3600, @14400, @86400, @0];
}

- (void)setDefaultKeys:(SPSSHDefaultKeys *)defaultKeys
{
	_defaultKeys = defaultKeys;
	dispatch_async(_queue, ^{ self->_appStore.defaultKeys = defaultKeys; });
}

- (void)setSettingsDefaults:(NSUserDefaults *)settingsDefaults
{
	_settingsDefaults = settingsDefaults;
	id saved = [settingsDefaults objectForKey:SPSyncAutoSyncIntervalKey];
	if ([saved isKindOfClass:[NSNumber class]] && [saved doubleValue] >= 0) {
		_periodicInterval = [saved doubleValue];
		if (_started) [self scheduleAutoCheck];
	}
}

- (void)setPeriodicInterval:(NSTimeInterval)periodicInterval
{
	_periodicInterval = MAX(0, periodicInterval);
	[self.settingsDefaults setObject:@(_periodicInterval) forKey:SPSyncAutoSyncIntervalKey];
	if (_started) [self scheduleAutoCheck];
}

/// A check for changes from other devices is due: automatic sync is on and periodicInterval passed since the last pass
/// (started here, or finished as lastSyncDate says — also before a relaunch).
- (BOOL)autoCheckDue
{
	NSTimeInterval interval = self.periodicInterval;
	if (interval <= 0) return NO;
	NSDate *reference = _lastPassStartedAt;
	NSDate *synced = self.lastSyncDate;
	if (synced && (!reference || [synced compare:reference] == NSOrderedDescending)) reference = synced;
	return !reference || -[reference timeIntervalSinceNow] >= interval * 0.98;
}

/// The timer only looks at the clock (at most every minute), so a long interval survives sleep and relaunches.
- (void)scheduleAutoCheck
{
	[_timer invalidate];
	_timer = nil;
	NSTimeInterval interval = self.periodicInterval;
	if (interval <= 0) return;
	NSTimeInterval tick = MAX(0.05, MIN(60, interval / 4));
	__weak SPSyncService *weakSelf = self;
	_timer = [NSTimer scheduledTimerWithTimeInterval:tick repeats:YES block:^(NSTimer *timer) {
		SPSyncService *service = weakSelf;
		if ([service autoCheckDue]) [service requestPassManual:NO];
	}];
	_timer.tolerance = MIN(10, tick / 4);
}

- (void)start
{
	if (_started) return;
	_started = YES;
	[self restore];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(favoritesDidSave:) name:SPFavoritesDidSaveNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(queryScriptDidSave:) name:SPQueryScriptDidSaveNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(defaultKeysDidChange:) name:SPSSHDefaultKeysDidChangeNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(queryFavoritesDidChange:) name:SPSyncQueryFavoritesDidChangeNotification object:nil];
	[self scheduleAutoCheck];
	// The launch pass, after the restored status reached the main thread: when a check is due or changes made here
	// weren't sent
	__weak SPSyncService *weakSelf = self;
	dispatch_async(_queue, ^{
		[self queue_publish];
		dispatch_async(dispatch_get_main_queue(), ^{
			SPSyncService *service = weakSelf;
			if (service && service->_started && (service.localChangesPending || [service autoCheckDue])) [service requestPassManual:NO];
		});
	});
}

- (void)stop
{
	[_timer invalidate];
	_timer = nil;
	_started = NO;
	_debounceGeneration++;
	_scriptDebounceGeneration++;
	[[NSNotificationCenter defaultCenter] removeObserver:self name:SPFavoritesDidSaveNotification object:nil];
	[[NSNotificationCenter defaultCenter] removeObserver:self name:SPQueryScriptDidSaveNotification object:nil];
	[[NSNotificationCenter defaultCenter] removeObserver:self name:SPSSHDefaultKeysDidChangeNotification object:nil];
	[[NSNotificationCenter defaultCenter] removeObserver:self name:SPSyncQueryFavoritesDidChangeNotification object:nil];
}

/// Persists that something was saved here (sent at the next launch if the app quits first). On the queue, so a save
/// during a pass is marked after that pass cleared the mark.
- (void)markLocalChanges
{
	if (!self.signedIn) return;
	dispatch_async(_queue, ^{
		if (!self->_state || self->_state.localChangesPending) return;
		self->_state.localChangesPending = YES;
		[self->_state save:NULL];
		[self queue_publish]; // localChangesPending shows once it is saved
	});
}

- (void)favoritesDidSave:(NSNotification *)notification
{
	[self markLocalChanges];
	NSUInteger generation = ++_debounceGeneration;
	__weak SPSyncService *weakSelf = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.debounceInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		SPSyncService *service = weakSelf;
		if (service && service->_debounceGeneration == generation) [service requestPassManual:NO];
	});
}

/// The Default Keys list changed (here, or by a pass): sent like a favorites save while passwords sync.
- (void)defaultKeysDidChange:(NSNotification *)notification
{
	if (!self.defaultKeys || notification.object != self.defaultKeys || !self.syncPasswords) return;
	[self favoritesDidSave:notification];
}

/// A query favorite was added, edited, removed or moved here: sent like a favorites save while query favorites sync.
- (void)queryFavoritesDidChange:(NSNotification *)notification
{
	if (!self.queryFavorites || notification.object != self.queryFavorites || !self.syncQueryFavorites) return;
	[self favoritesDidSave:notification];
}

- (void)queryScriptDidSave:(NSNotification *)notification
{
	if (!self.syncQueryScripts) return;
	[self markLocalChanges];
	NSUInteger generation = ++_scriptDebounceGeneration;
	__weak SPSyncService *weakSelf = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.scriptDebounceInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		SPSyncService *service = weakSelf;
		if (service && service->_scriptDebounceGeneration == generation) [service requestPassManual:NO];
	});
}

#pragma mark - SPSyncEngineDelegate (main thread)

- (BOOL)syncEngine:(SPSyncEngine *)engine shouldDeleteFavoriteNames:(NSArray<NSString *> *)names ofTotal:(NSUInteger)total
{
	if (self.deletionPresenter) return self.deletionPresenter(names, total);
#if TARGET_OS_IPHONE
	return NO; // Sequel Plus for iPad always sets deletionPresenter; without one: Keep Them
#else
	if (SPSequelPlusIsRunningTests()) return NO;

	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Remove %lu of your %lu favorites?", @"sync: deletion guard title"), (unsigned long)names.count, (unsigned long)total];
	NSArray *shown = names.count > 15 ? [[names subarrayWithRange:NSMakeRange(0, 15)] arrayByAddingObject:@"…"] : names;
	alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"These favorites were deleted on another device:\n%@\n\nKeep Them puts them back on all your devices. A backup of your favorites is made before anything is removed.", @"sync: deletion guard text (keep restores)"), [shown componentsJoinedByString:@", "]];
	[alert addButtonWithTitle:NSLocalizedString(@"Keep Them", @"sync: deletion guard keep")];
	[alert addButtonWithTitle:NSLocalizedString(@"Remove", @"sync: deletion guard remove")];
	return [alert runModal] == NSAlertSecondButtonReturn;
#endif
}

- (SPSyncDeletionAnswer)syncEngine:(SPSyncEngine *)engine answerForDeletingFavoriteNames:(NSArray<NSString *> *)names ofTotal:(NSUInteger)total
{
	if (self.deletionAnswerPresenter) return self.deletionAnswerPresenter(names, total);
	return [self syncEngine:engine shouldDeleteFavoriteNames:names ofTotal:total] ? SPSyncDeletionAnswerRemove : SPSyncDeletionAnswerKeep;
}

- (BOOL)syncEngine:(SPSyncEngine *)engine shouldRemoveFavoriteNames:(NSArray<NSString *> *)names fromAccountOfTotal:(NSUInteger)total
{
	if (self.removalPresenter) return self.removalPresenter(names, total);
#if TARGET_OS_IPHONE
	return NO; // Sequel Plus for iPad always sets removalPresenter; without one: Restore Them
#else
	if (SPSequelPlusIsRunningTests()) return NO;

	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Remove %lu favorites from all your devices?", @"sync: outgoing deletion guard title"), (unsigned long)names.count];
	NSArray *shown = names.count > 15 ? [[names subarrayWithRange:NSMakeRange(0, 15)] arrayByAddingObject:@"…"] : names;
	alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"These favorites are no longer on this Mac:\n%@\n\nRestore Them brings them back from your account.", @"sync: outgoing deletion guard text"), [shown componentsJoinedByString:@", "]];
	[alert addButtonWithTitle:NSLocalizedString(@"Restore Them", @"sync: outgoing deletion guard restore")];
	[alert addButtonWithTitle:NSLocalizedString(@"Remove", @"sync: outgoing deletion guard remove")];
	return [alert runModal] == NSAlertSecondButtonReturn;
#endif
}

- (SPSyncFirstSyncChoice)syncEngineFirstSyncChoice:(SPSyncEngine *)engine localCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount
{
	if (self.firstSyncPresenter) return self.firstSyncPresenter(localCount, accountCount);
#if TARGET_OS_IPHONE
	return SPSyncFirstSyncChoiceCancel; // Sequel Plus for iPad always sets firstSyncPresenter; without one: Cancel
#else
	if (SPSequelPlusIsRunningTests()) return SPSyncFirstSyncChoiceMerge;

	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = NSLocalizedString(@"This Mac and your sync account both have favorites", @"sync: first sync title");
	alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"This Mac has %lu favorites and the account has %lu. Merge keeps both (matching favorites are joined).", @"sync: first sync text"), (unsigned long)localCount, (unsigned long)accountCount];
	[alert addButtonWithTitle:NSLocalizedString(@"Merge", @"sync: first sync merge")];
	[alert addButtonWithTitle:NSLocalizedString(@"Use This Mac's", @"sync: first sync use mac")];
	[alert addButtonWithTitle:NSLocalizedString(@"Use the Account's", @"sync: first sync use account")];
	[alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"sync: first sync cancel")];
	switch ([alert runModal]) {
		case NSAlertFirstButtonReturn: return SPSyncFirstSyncChoiceMerge;
		case NSAlertSecondButtonReturn: return SPSyncFirstSyncChoiceUseThisMac;
		case NSAlertThirdButtonReturn: return SPSyncFirstSyncChoiceUseAccount;
		default: return SPSyncFirstSyncChoiceCancel;
	}
#endif
}

@end
