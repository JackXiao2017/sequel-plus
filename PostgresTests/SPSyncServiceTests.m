#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncService.h"
#import "../Source/Sync/SPSyncAppStore.h"
#import "../Source/Sync/SPSyncCrypto.h"
#import "../Source/Sync/SPSyncState.h"
#import "../Source/Sync/SPSyncPayloads.h"
#import "../Source/Sync/SPSyncPasswordRouter.h"
#import "SPKeychain.h"
#import "SPQueryScriptStore.h"
#import "SPConstants.h"
#import "SPSyncFakeServer.h"
#import "../Source/Sync/SPSyncPreferencePane.h"
#import "../Source/Sync/SPSyncSheets.h"
#import "../Source/Postgres/SPPostgresQueryStore.h"

// SPSyncService wiring: sign-in/up/out, password reset, settings, triggers and the app store. Every service runs
// against SPSyncFakeServer with an in-memory credential store and a fake Keychain backend (never the real Keychain);
// the one test using SPFavoritesController works on the test-support Favorites.plist (a temp folder under XCTest).

static NSString *const SPServer = @"http://127.0.0.1:8080";

/// SPFavoritesController / SPFavoriteNode methods used here (the classes are looked up at run time).
@protocol SPServiceFavoritesControllerAPI <NSObject>
+ (id)sharedFavoritesController;
- (NSDictionary *)favoritesSectionCopy;
- (BOOL)replaceFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection;
- (void)saveFavorites;
- (NSMutableDictionary *)nodeFavorite;
+ (void)setWriteHook:(void (^)(void))hook;
- (IBAction)displayPreferencePane:(id)sender;
- (NSData *)favoritesFileData;
@end

/// API added in the final fix wave (declared here so these tests also build against the earlier sources, where they fail
/// instead of not compiling).
@protocol SPServiceFixWaveAPI <NSObject>
@property (nonatomic, copy) BOOL (^removalPresenter)(NSArray<NSString *> *names, NSUInteger total);
- (void)restore;
@end

static void SPSetRemovalPresenter(SPSyncService *service, BOOL (^presenter)(NSArray<NSString *> *, NSUInteger))
{
	if ([service respondsToSelector:@selector(setRemovalPresenter:)]) [(id<SPServiceFixWaveAPI>)service setRemovalPresenter:presenter];
}

#pragma mark - Fakes

/// Favorites in memory, mirrored to a Favorites.plist for backups. onApply runs once before the next apply.
@interface SPServiceTestStore : NSObject <SPSyncLocalStore>
@property (atomic, copy) NSDictionary *section;
@property (nonatomic, strong) NSURL *fileURL;
@end

@implementation SPServiceTestStore
@synthesize section = _section;

- (instancetype)initWithDirectory:(NSURL *)dir section:(NSDictionary *)section
{
	if ((self = [super init])) {
		_fileURL = [dir URLByAppendingPathComponent:@"Favorites.plist"];
		[self setSection:section];
	}
	return self;
}

- (void)setSection:(NSDictionary *)section
{
	@synchronized (self) {
		_section = [section copy];
		[@{@"Favorites Root": _section ?: @{}} writeToURL:_fileURL atomically:YES];
	}
}

- (NSDictionary *)section { @synchronized (self) { return _section; } }
- (NSDictionary *)favoritesSection { return self.section; }
- (NSURL *)favoritesFileURL { return _fileURL; }

- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	@synchronized (self) {
		if (_section != readSection && ![_section isEqual:readSection]) return NO;
		self.section = section;
		return YES;
	}
}

@end

/// SPFavoritesController's store with a hook that runs (once) between the engine's read and its apply: the person
/// editing a favorite in the app while the pass runs.
@interface SPServiceControllerProxy : NSObject <SPSyncLocalStore>
@property (nonatomic, strong) SPSyncFavoritesControllerStore *base;
@property (atomic, copy) void (^beforeNextApply)(void);
@property (atomic) NSInteger applyAttempts, applyRefusals;
@end

@implementation SPServiceControllerProxy
- (NSDictionary *)favoritesSection { return [self.base favoritesSection]; }
- (NSURL *)favoritesFileURL { return [self.base favoritesFileURL]; }
- (void)prepareForSync { [self.base prepareForSync]; }
- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	void (^hook)(void) = self.beforeNextApply;
	self.beforeNextApply = nil;
	if (hook) hook();
	self.applyAttempts++;
	BOOL ok = [self.base applyFavoritesSection:section ifUnchangedSince:readSection];
	if (!ok) self.applyRefusals++;
	return ok;
}
@end

/// In-memory Keychain (installed with +[SPKeychain setBackend:]).
@interface SPServiceFakeKeychain : NSObject <SPKeychainBackend>
@property (atomic, strong) NSMutableDictionary<NSString *, NSString *> *items;
@property (atomic) BOOL failAdds;
@property (atomic) BOOL failUpdates;
/// Items a silent read can't get (an older, differently signed build's): read only with Keychain UI allowed.
@property (atomic, strong) NSMutableSet<NSString *> *unreadableKeys;
/// Runs (once, outside the lock) on the next read made with Keychain UI allowed.
@property (atomic, copy) void (^beforeNextUIRead)(void);
/// Items no read gets, not even with UI (the person denied access).
@property (atomic, strong) NSMutableSet<NSString *> *deniedKeys;
@end

@implementation SPServiceFakeKeychain
- (instancetype)init { if ((self = [super init])) { _items = [NSMutableDictionary dictionary]; _unreadableKeys = [NSMutableSet set]; _deniedKeys = [NSMutableSet set]; } return self; }
static NSString *SPFakeKey(NSString *name, NSString *account) { return [NSString stringWithFormat:@"%@\n%@", name ?: @"", account ?: @""]; }
- (OSStatus)keychainCopyPassword:(NSString **)password forName:(NSString *)name account:(NSString *)account allowUI:(BOOL)allowUI
{
	void (^hook)(void) = allowUI ? self.beforeNextUIRead : nil;
	if (hook) { self.beforeNextUIRead = nil; hook(); }
	@synchronized (self) {
		NSString *p = self.items[SPFakeKey(name, account)];
		if (!p) return errSecItemNotFound;
		if (!allowUI && [self.unreadableKeys containsObject:SPFakeKey(name, account)]) return errSecInteractionNotAllowed;
		if ([self.deniedKeys containsObject:SPFakeKey(name, account)]) return allowUI ? errSecAuthFailed : errSecInteractionNotAllowed;
		if (password) *password = p;
		return errSecSuccess;
	}
}
- (BOOL)keychainItemExistsForName:(NSString *)name account:(NSString *)account { @synchronized (self) { return self.items[SPFakeKey(name, account)] != nil; } }
- (OSStatus)keychainAddPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account label:(NSString *)label
{
	@synchronized (self) {
		if (self.failAdds) return errSecAuthFailed;
		NSString *key = SPFakeKey(name, account);
		if (self.items[key]) return errSecDuplicateItem;
		self.items[key] = password;
		return errSecSuccess;
	}
}
- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account
{
	@synchronized (self) {
		NSString *key = SPFakeKey(name, account);
		if (!self.items[key]) return errSecItemNotFound;
		[self.items removeObjectForKey:key];
		return errSecSuccess;
	}
}
- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	@synchronized (self) {
		if (self.failUpdates) return errSecAuthFailed;
		NSString *key = SPFakeKey(name, account);
		if (!self.items[key]) return errSecItemNotFound;
		[self.items removeObjectForKey:key];
		self.items[SPFakeKey(newName, newAccount)] = password;
		return errSecSuccess;
	}
}
@end

#pragma mark - Helpers

static NSDictionary *Fav(long long ident, NSString *name, NSString *host)
{
	return @{@"id": @(ident), @"name": name, @"host": host, @"user": @"root", @"port": @"3306", @"type": @0, @"colorIndex": @(-1)};
}

static NSDictionary *Section(NSArray *children)
{
	return @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": children};
}

/// A Mac: its service, favorites and credentials.
@interface SPServiceMac : NSObject
@property (nonatomic, strong) SPSyncService *service;
@property (nonatomic, strong) SPServiceTestStore *store;
@property (nonatomic, strong) SPSyncInMemoryCredentialStore *credentials;
@property (nonatomic, strong) NSURL *dir;
@end
@implementation SPServiceMac
@end

@interface SPSyncServiceTests : XCTestCase
@end

@implementation SPSyncServiceTests
{
	SPSyncFakeServer *_server;
	SPServiceFakeKeychain *_keychain;
	NSURL *_root;
	NSInteger _macs;
	NSMutableArray<SPSyncService *> *_services;
}

- (void)setUp
{
	_server = [[SPSyncFakeServer alloc] init];
	[_server inviteEmail:@"a@b.c" code:@"CODE"];
	_keychain = [[SPServiceFakeKeychain alloc] init];
	[SPKeychain setBackend:_keychain];
	_root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"SPSyncServiceTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:_root withIntermediateDirectories:YES attributes:nil error:NULL];
	_services = [NSMutableArray array];
}

- (void)tearDown
{
	for (SPSyncService *s in _services) [s stop];
	[self spin:0.2];
	[SPKeychain setRouter:nil];
	[SPKeychain setBackend:nil];
	[SPKeychain setErrorReporter:nil];
	[SPQueryScriptAutosaver setDefaultBackupText:nil];
	[[NSFileManager defaultManager] removeItemAtURL:_root error:NULL];
}

- (void)spin:(NSTimeInterval)seconds
{
	NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
	while ([end timeIntervalSinceNow] > 0) [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}

- (BOOL)waitUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout
{
	NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
	while (!condition()) {
		if ([end timeIntervalSinceNow] <= 0) return NO;
		[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
	}
	return YES;
}

- (NSError *)await:(void (^)(void (^done)(NSError *error)))call
{
	XCTestExpectation *finished = [self expectationWithDescription:@"completion"];
	__block NSError *result = nil;
	call(^(NSError *error) { result = error; [finished fulfill]; });
	[self waitForExpectations:@[finished] timeout:120];
	return result;
}

/// Waits until the service ran at least `passes` passes and is no longer syncing.
- (void)waitForPasses:(NSUInteger)passes of:(SPSyncService *)service
{
	BOOL ok = [self waitUntil:^BOOL{ return service.completedPassCount >= passes && service.status != SPSyncStatusSyncing; } timeout:60];
	XCTAssertTrue(ok, @"%lu passes (wanted %lu), status %ld, %@", (unsigned long)service.completedPassCount, (unsigned long)passes, (long)service.status, service.lastErrorMessage);
	[self spin:0.1]; // a scheduled follow-up pass, if any, starts now
	[self waitUntil:^BOOL{ return service.status != SPSyncStatusSyncing; } timeout:60];
}

- (void)syncNow:(SPSyncService *)service
{
	NSUInteger before = service.completedPassCount;
	[service syncNow];
	[self waitForPasses:before + 1 of:service];
}

- (SPSyncService *)serviceInDirectory:(NSURL *)dir credentials:(id<SPSyncCredentialStore>)credentials favorites:(id<SPSyncLocalStore>)favorites
{
	SPSyncService *service = [[SPSyncService alloc] initWithDirectory:dir credentialStore:credentials transport:[_server transport] favorites:favorites];
	service.deviceName = [NSString stringWithFormat:@"Mac %ld", (long)_macs];
	service.periodicInterval = 3600;
	[_services addObject:service];
	return service;
}

- (SPServiceMac *)macWithSection:(NSDictionary *)section
{
	SPServiceMac *mac = [[SPServiceMac alloc] init];
	mac.dir = [_root URLByAppendingPathComponent:[NSString stringWithFormat:@"mac%ld", (long)++_macs]];
	[[NSFileManager defaultManager] createDirectoryAtURL:mac.dir withIntermediateDirectories:YES attributes:nil error:NULL];
	mac.store = [[SPServiceTestStore alloc] initWithDirectory:mac.dir section:section];
	mac.credentials = [[SPSyncInMemoryCredentialStore alloc] init];
	mac.service = [self serviceInDirectory:[mac.dir URLByAppendingPathComponent:@"Sync"] credentials:mac.credentials favorites:mac.store];
	return mac;
}

- (void)createAccount:(SPServiceMac *)mac
{
	NSError *error = [self await:^(void (^done)(NSError *)) {
		[mac.service createAccountWithServer:SPServer email:@"a@b.c" invitationCode:@"CODE" password:@"pw" completion:done];
	}];
	XCTAssertNil(error);
	[self waitForPasses:1 of:mac.service];
}

- (NSError *)signIn:(SPServiceMac *)mac password:(NSString *)password
{
	return [self await:^(void (^done)(NSError *)) {
		[mac.service signInWithServer:SPServer email:@" A@B.c " password:password completion:done];
	}];
}

- (NSDictionary *)favoritesByName:(NSDictionary *)section
{
	NSMutableDictionary *out = [NSMutableDictionary dictionary];
	for (NSDictionary *f in [SPSyncPayloads favoritesByLocalKeyInSection:section].allValues) out[f[@"name"]] = f;
	return out;
}

- (NSUInteger)liveItemsOfKind:(NSString *)kind
{
	NSUInteger n = 0;
	for (NSDictionary *i in _server.itemsByID.allValues) if ([i[@"kind"] isEqual:kind] && ![i[@"deleted"] boolValue]) n++;
	return n;
}

#pragma mark - Sign-in and account creation

- (void)testSignInUnwrapsVaultAndSyncs
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1"), Fav(2, @"Two", @"h2")])];
	[self createAccount:a];
	XCTAssertEqual(a.service.status, SPSyncStatusIdle, @"%@", a.service.lastErrorMessage);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u);

	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertEqual(b.service.status, SPSyncStatusOff);
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	XCTAssertEqual(b.service.status, SPSyncStatusIdle, @"%@", b.service.lastErrorMessage);
	XCTAssertTrue(b.service.signedIn);
	XCTAssertEqualObjects(b.service.email, @"a@b.c");
	XCTAssertNotNil(b.service.lastSyncDate);
	XCTAssertEqualObjects([[self favoritesByName:b.store.section].allKeys sortedArrayUsingSelector:@selector(compare:)], (@[@"One", @"Two"]));
	XCTAssertEqualObjects([self favoritesByName:b.store.section][@"Two"][@"host"], @"h2");

	// The vault key the account was made with was unwrapped on B and stored with its credentials
	NSDictionary *credsA = [a.credentials loadForService:SPSyncCredentialsService error:NULL];
	NSDictionary *credsB = [b.credentials loadForService:SPSyncCredentialsService error:NULL];
	XCTAssertEqual([credsA[@"vaultKey"] length], 32u);
	XCTAssertEqualObjects(credsA[@"vaultKey"], credsB[@"vaultKey"]);
	XCTAssertEqualObjects(credsB[@"email"], @"a@b.c");
	XCTAssertGreaterThan([credsB[@"refreshToken"] length], 0u);
	XCTAssertTrue([_server.requestLog containsObject:@"POST /v1/sessions/params"]);

	// A wrong password: an error, nothing stored, still off
	SPServiceMac *c = [self macWithSection:Section(@[])];
	NSError *wrong = [self signIn:c password:@"nope"];
	XCTAssertEqualObjects(wrong.localizedDescription, @"The email or password is wrong.");
	XCTAssertEqual(c.service.status, SPSyncStatusOff);
	XCTAssertNil([c.credentials loadForService:SPSyncCredentialsService error:NULL]);
}

- (void)testCreateAccountNotInvitedShowsMessage
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	NSError *error = [self await:^(void (^done)(NSError *)) {
		[a.service createAccountWithServer:SPServer email:@"stranger@b.c" invitationCode:@"CODE" password:@"pw" completion:done];
	}];
	XCTAssertEqualObjects(error.localizedDescription, @"This email hasn't been invited. Ask the administrator for an invitation.");
	XCTAssertEqual(a.service.status, SPSyncStatusOff);
	XCTAssertFalse(a.service.signedIn);
	XCTAssertNil([a.credentials loadForService:SPSyncCredentialsService error:NULL]);
	XCTAssertEqual(_server.itemsByID.count, 0u);

	// An address that isn't https (or local) is refused before anything is sent
	NSUInteger requests = _server.requestLog.count;
	error = [self await:^(void (^done)(NSError *)) {
		[a.service createAccountWithServer:@"http://example.com" email:@"a@b.c" invitationCode:@"CODE" password:@"pw" completion:done];
	}];
	XCTAssertNotNil(error);
	XCTAssertEqual(_server.requestLog.count, requests);
}

#pragma mark - Triggers

- (void)testSaveTriggersDebouncedSync
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	[a.service start]; // synced just now: no launch pass (not due)
	[self spin:0.5];
	NSUInteger passes = a.service.completedPassCount;

	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self spin:0.6];
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self spin:2.0]; // 2.6 s after the first save, 2.0 s after the second
	XCTAssertEqual(a.service.completedPassCount, passes, @"no pass before 3 s after the last save");
	[self waitForPasses:passes + 1 of:a.service];
	[self spin:3.5];
	XCTAssertEqual(a.service.completedPassCount, passes + 1, @"two saves within 1 s make one pass");

	// A trigger during a pass schedules exactly one more
	[a.service syncNow];
	[a.service syncNow];
	[a.service syncNow];
	[self waitForPasses:passes + 3 of:a.service];
	[self spin:0.5];
	XCTAssertEqual(a.service.completedPassCount, passes + 3);
}

#pragma mark - Automatic sync interval

- (void)testAutoSyncIntervalsAreTheChoices
{
	XCTAssertEqualObjects([SPSyncService autoSyncIntervals], (@[@60, @300, @600, @900, @1800, @3600, @14400, @86400, @0]));
}

- (void)testAutoSyncChecksAtTheChosenIntervalAndOffStopsThem
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	a.service.periodicInterval = 1.0;
	[a.service start];
	NSUInteger passes = a.service.completedPassCount;
	[self waitForPasses:passes + 2 of:a.service];
	XCTAssertGreaterThanOrEqual(a.service.completedPassCount, passes + 2, @"checks every second");

	a.service.periodicInterval = 0; // Off, while running
	[self spin:0.3];
	[self waitUntil:^BOOL{ return a.service.status != SPSyncStatusSyncing; } timeout:10];
	passes = a.service.completedPassCount;
	[self spin:2.5];
	XCTAssertEqual(a.service.completedPassCount, passes, @"Off: no automatic checks");
}

- (void)testIntervalNotDueSkipsLaunchCheck
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	NSUInteger passes = a.service.completedPassCount;
	a.service.periodicInterval = 3600; // synced just now: the next check is in an hour
	[a.service start];
	[self spin:1.5];
	XCTAssertEqual(a.service.completedPassCount, passes, @"not due at launch");
}

- (void)testOffStillSendsLocalChanges
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	a.service.periodicInterval = 0;
	a.service.debounceInterval = 0.2;
	[a.service start];
	[self spin:0.5];
	NSUInteger passes = a.service.completedPassCount;

	NSMutableDictionary *section = [a.store.section mutableCopy];
	section[@"Children"] = @[Fav(1, @"One", @"h1"), Fav(2, @"Two", @"h2")];
	a.store.section = section;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self waitForPasses:passes + 1 of:a.service];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u, @"the new favorite was sent");
	XCTAssertFalse(a.service.localChangesPending);
}

- (void)testUnsentLocalChangesAreSentAtNextLaunchEvenWhenOff
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	a.service.periodicInterval = 0;
	a.service.debounceInterval = 100; // quits before the debounced pass
	[a.service start];
	NSMutableDictionary *section = [a.store.section mutableCopy];
	section[@"Children"] = @[Fav(1, @"One", @"h1"), Fav(2, @"Two", @"h2")];
	a.store.section = section;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	XCTAssertTrue([self waitUntil:^BOOL{ return a.service.localChangesPending; } timeout:10]);
	[a.service stop];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u);

	SPSyncService *relaunched = [self serviceInDirectory:[a.dir URLByAppendingPathComponent:@"Sync"] credentials:a.credentials favorites:a.store];
	relaunched.periodicInterval = 0;
	[relaunched start];
	[self waitForPasses:1 of:relaunched];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u, @"sent at launch");
	XCTAssertFalse(relaunched.localChangesPending);
	[relaunched stop];

	SPSyncService *again = [self serviceInDirectory:[a.dir URLByAppendingPathComponent:@"Sync"] credentials:a.credentials favorites:a.store];
	again.periodicInterval = 0;
	[again start];
	XCTAssertTrue([self waitUntil:^BOOL{ return again.signedIn; } timeout:10]);
	[self spin:1.0];
	XCTAssertEqual(again.completedPassCount, 0u, @"Off and nothing to send: no launch pass");
}

- (void)testQueryScriptSaveTriggersSyncWhileScriptsSync
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	a.service.periodicInterval = 0;
	a.service.scriptDebounceInterval = 0.2;
	[a.service start];
	[self spin:0.5];
	NSUInteger passes = a.service.completedPassCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidSaveNotification object:nil];
	[self spin:1.0];
	XCTAssertEqual(a.service.completedPassCount, passes, @"scripts don't sync: no pass");

	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:NO syncQueryScripts:YES completion:done]; }]);
	[self waitUntil:^BOOL{ return a.service.status != SPSyncStatusSyncing; } timeout:10];
	passes = a.service.completedPassCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidSaveNotification object:nil];
	[self waitForPasses:passes + 1 of:a.service];
}

- (void)testIntervalIsKeptInDefaults
{
	NSString *suite = [NSString stringWithFormat:@"SPSyncServiceTests.%@", [NSUUID UUID].UUIDString];
	NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
	@try {
		SPServiceMac *a = [self macWithSection:Section(@[])];
		a.service.settingsDefaults = defaults;
		XCTAssertEqual(a.service.periodicInterval, 3600, @"nothing saved: unchanged");
		a.service.periodicInterval = 900;
		XCTAssertEqual([defaults integerForKey:SPSyncAutoSyncIntervalKey], 900);

		SPServiceMac *b = [self macWithSection:Section(@[])];
		b.service.settingsDefaults = defaults;
		XCTAssertEqual(b.service.periodicInterval, 900);
		b.service.periodicInterval = 0;
		SPServiceMac *c = [self macWithSection:Section(@[])];
		c.service.settingsDefaults = defaults;
		XCTAssertEqual(c.service.periodicInterval, 0, @"Off is kept");
	} @finally {
		[defaults removePersistentDomainForName:suite];
	}
}

- (void)testPaneAutoSyncPopUpSetsTheInterval
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	a.service.periodicInterval = 300;
	SPSyncPreferencePane *pane = [[SPSyncPreferencePane alloc] initWithService:a.service];
	(void)[pane preferencePaneView];
	[pane preferencePaneWillBeShown];
	XCTAssertTrue(pane.autoSyncPopUp.hidden, @"signed out: hidden");

	[self createAccount:a];
	XCTAssertTrue([self waitUntil:^BOOL{ return !pane.autoSyncPopUp.hidden; } timeout:10]);
	XCTAssertEqualObjects(pane.autoSyncPopUp.itemTitles, (@[@"Every minute", @"Every 5 minutes", @"Every 10 minutes", @"Every 15 minutes", @"Every 30 minutes", @"Every hour", @"Every 4 hours", @"Every day", @"Off"]));
	XCTAssertEqualObjects(pane.autoSyncPopUp.titleOfSelectedItem, @"Every 5 minutes");
	XCTAssertTrue([pane.autoSyncNoteLabel.stringValue containsString:@"always sent"], @"%@", pane.autoSyncNoteLabel.stringValue);

	[pane.autoSyncPopUp selectItemWithTitle:@"Every 4 hours"];
	[pane changeAutoSyncInterval:pane.autoSyncPopUp];
	XCTAssertEqual(a.service.periodicInterval, 14400);
	[pane.autoSyncPopUp selectItemWithTitle:@"Off"];
	[pane changeAutoSyncInterval:pane.autoSyncPopUp];
	XCTAssertEqual(a.service.periodicInterval, 0);
}

- (void)testKeepThemPutsFavoritesBackWithoutPausing
{
	NSMutableArray *favorites = [NSMutableArray array];
	for (long long i = 1; i <= 12; i++) [favorites addObject:Fav(i, [NSString stringWithFormat:@"F%lld", i], @"h")];
	SPServiceMac *a = [self macWithSection:Section(favorites)];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	XCTAssertEqual([self favoritesByName:b.store.section].count, 12u);

	SPSetRemovalPresenter(a.service, ^BOOL(NSArray *names, NSUInteger total) { return YES; }); // A removes 11 of 12
	a.store.section = Section(@[favorites[0]]);
	[self syncNow:a.service];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u);

	__block NSInteger asked = 0;
	b.service.deletionPresenter = ^BOOL(NSArray *names, NSUInteger total) { asked++; return NO; }; // Keep Them
	[self syncNow:b.service];
	XCTAssertEqual(asked, 1);
	XCTAssertEqual([self favoritesByName:b.store.section].count, 12u, @"kept: nothing removed");
	XCTAssertFalse(b.service.paused, @"Keep Them doesn't stop syncing");
	XCTAssertEqual(b.service.status, SPSyncStatusIdle, @"%@", b.service.lastErrorMessage);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 12u, @"the kept favorites are in the account again");

	// Automatic sync goes on, and nothing is asked again
	b.service.debounceInterval = 0.2;
	[b.service start]; // synced just now: no launch pass (not due)
	[self spin:0.5];
	NSUInteger passes = b.service.completedPassCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self waitForPasses:passes + 1 of:b.service];
	XCTAssertEqual(asked, 1);
	[b.service stop];

	// The other Mac gets them back
	[self syncNow:a.service];
	XCTAssertEqual([self favoritesByName:a.store.section].count, 12u);
}

/// deletionAnswerPresenter (Sequel Plus for iPad) answering Defer: the pass writes nothing, the status says it waits for
/// the answer, automatic sync isn't paused, and the next pass asks again. Without it (the Mac) deletionPresenter asks.
- (void)testDeferredDeletionWaitsForTheAnswer
{
	NSMutableArray *favorites = [NSMutableArray array];
	for (long long i = 1; i <= 12; i++) [favorites addObject:Fav(i, [NSString stringWithFormat:@"F%lld", i], @"h")];
	SPServiceMac *a = [self macWithSection:Section(favorites)];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	SPSetRemovalPresenter(a.service, ^BOOL(NSArray *names, NSUInteger total) { return YES; });
	a.store.section = Section(@[favorites[0]]);
	[self syncNow:a.service];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u);

	__block NSInteger boolAsked = 0, asked = 0;
	__block SPSyncDeletionAnswer next = SPSyncDeletionAnswerDefer;
	b.service.deletionPresenter = ^BOOL(NSArray *names, NSUInteger total) { boolAsked++; return NO; };
	b.service.deletionAnswerPresenter = ^SPSyncDeletionAnswer(NSArray *names, NSUInteger total) { asked++; return next; };
	[self syncNow:b.service];
	XCTAssertEqual(asked, 1);
	XCTAssertEqual(boolAsked, 0, @"the three-way question is asked instead");
	XCTAssertEqual([self favoritesByName:b.store.section].count, 12u, @"nothing removed here");
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u, @"nothing put back in the account");
	XCTAssertEqual(b.service.status, SPSyncStatusError);
	XCTAssertEqualObjects(b.service.lastErrorMessage, @"Waiting for your answer");
	XCTAssertFalse(b.service.paused, @"the next pass asks again");

	next = SPSyncDeletionAnswerRemove;
	[self syncNow:b.service];
	XCTAssertEqual(asked, 2);
	XCTAssertEqual([self favoritesByName:b.store.section].count, 1u);
	XCTAssertEqual(b.service.status, SPSyncStatusIdle, @"%@", b.service.lastErrorMessage);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u);
}

#pragma mark - Edit during a pass (SPFavoritesController)

- (id<SPServiceFavoritesControllerAPI>)favoritesController { return [(id)NSClassFromString(@"SPFavoritesController") sharedFavoritesController]; }

/// The controller's node of the favorite named `name` (the tree the connection screens show).
- (NSTreeNode *)controllerNodeNamed:(NSString *)name
{
	NSTreeNode *section = [[(id)[self favoritesController] valueForKey:@"favoritesTree"] childNodes].firstObject;
	for (NSTreeNode *node in section.childNodes) {
		id object = node.representedObject;
		if ([object respondsToSelector:@selector(nodeFavorite)] && [[[(id<SPServiceFavoritesControllerAPI>)object nodeFavorite] objectForKey:@"name"] isEqual:name]) return node;
	}
	return nil;
}

- (void)testEditDuringPassIsNotLost
{
	id<SPServiceFavoritesControllerAPI> controller = [self favoritesController];
	NSDictionary *original = [controller favoritesSectionCopy];
	XCTAssertNotNil(original);
	@try {
		XCTAssertTrue([controller replaceFavoritesSection:Section(@[]) ifUnchangedSince:original]);

		SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"X", @"x1"), Fav(2, @"Y", @"y1")])];
		[self createAccount:a];

		// B: the app's favorites (SPFavoritesController) behind a hook
		SPServiceControllerProxy *proxy = [[SPServiceControllerProxy alloc] init];
		proxy.base = [[SPSyncFavoritesControllerStore alloc] init];
		NSURL *bDir = [_root URLByAppendingPathComponent:@"macB"];
		SPSyncInMemoryCredentialStore *bCredentials = [[SPSyncInMemoryCredentialStore alloc] init];
		SPSyncService *b = [self serviceInDirectory:[bDir URLByAppendingPathComponent:@"Sync"] credentials:bCredentials favorites:proxy];
		XCTAssertNil([self await:^(void (^done)(NSError *)) { [b signInWithServer:SPServer email:@"a@b.c" password:@"pw" completion:done]; }]);
		[self waitForPasses:1 of:b];
		NSTreeNode *xNode = [self controllerNodeNamed:@"X"], *yNode = [self controllerNodeNamed:@"Y"];
		XCTAssertNotNil(xNode);
		XCTAssertNotNil(yNode);

		// Another Mac changes X's host
		NSDictionary *aByNameBefore = [self favoritesByName:a.store.section];
		NSMutableDictionary *x = [aByNameBefore[@"X"] mutableCopy];
		x[@"host"] = @"x2";
		a.store.section = Section(@[x, aByNameBefore[@"Y"]]);
		[self syncNow:a.service];

		// B's pass reads the favorites; before it writes, the person renames Y inline (the tree edit + save on main)
		proxy.beforeNextApply = ^{
			dispatch_sync(dispatch_get_main_queue(), ^{
				NSTreeNode *node = [self controllerNodeNamed:@"Y"];
				[[(id<SPServiceFavoritesControllerAPI>)[node representedObject] nodeFavorite] setObject:@"Y edited" forKey:@"name"];
				[controller saveFavorites];
			});
		};
		[self syncNow:b];
		XCTAssertEqual(b.status, SPSyncStatusIdle, @"%@", b.lastErrorMessage);
		XCTAssertGreaterThanOrEqual(proxy.applyRefusals, 1, @"the first apply saw the edit and wrote nothing");

		NSDictionary *byName = [self favoritesByName:[controller favoritesSectionCopy]];
		XCTAssertEqualObjects(byName[@"X"][@"host"], @"x2", @"the other Mac's change arrived");
		XCTAssertNotNil(byName[@"Y edited"], @"the edit made during the pass is kept");
		XCTAssertNil(byName[@"Y"]);
		// Updated in place: the connection screens' nodes (and selection) stay valid
		XCTAssertEqual([self controllerNodeNamed:@"X"], xNode);
		XCTAssertEqual([self controllerNodeNamed:@"Y edited"], yNode);
		// and written to Favorites.plist
		[self spin:0.5];
		NSDictionary *file = [NSDictionary dictionaryWithContentsOfURL:[proxy favoritesFileURL]];
		NSDictionary *fileByName = [self favoritesByName:file[@"Favorites Root"]];
		XCTAssertEqualObjects(fileByName[@"X"][@"host"], @"x2");
		XCTAssertNotNil(fileByName[@"Y edited"]);

		// The edit reached the account
		[self syncNow:a.service];
		NSDictionary *aByName = [self favoritesByName:a.store.section];
		XCTAssertNotNil(aByName[@"Y edited"]);
		XCTAssertEqualObjects(aByName[@"X"][@"host"], @"x2");
	} @finally {
		[controller replaceFavoritesSection:original ifUnchangedSince:[controller favoritesSectionCopy]];
	}
}

#pragma mark - Passwords

- (void)testSignOutWritesPasswordsBackAndRemovesState
{
	NSString *keyPath = [[_root URLByAppendingPathComponent:@"id_test"] path];
	XCTAssertTrue([@"-----BEGIN KEY-----\nabc\n-----END KEY-----\n" writeToFile:keyPath atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
	NSDictionary *f = @{@"id": @7, @"name": @"F", @"host": @"h", @"user": @"u", @"database": @"d", @"port": @"3306", @"type": @2,
	                    @"sshHost": @"jump", @"sshUser": @"me", @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": keyPath, @"colorIndex": @(-1)};
	NSString *name = [SPSyncPasswordRouter dbKeychainNameForFavorite:f], *account = [SPSyncPasswordRouter dbKeychainAccountForFavorite:f];
	_keychain.items[SPFakeKey(name, account)] = @"secret";

	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([SPKeychain router]);
	XCTAssertEqual([self liveItemsOfKind:@"keyfile"], 0u);

	// On: migrated into the store, routed, uploaded (with the key file), then the Keychain item is deleted
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	[self spin:0.2];
	XCTAssertTrue(a.service.syncPasswords);
	XCTAssertNotNil([SPKeychain router]);
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:name account:account], @"secret");
	XCTAssertNil(_keychain.items[SPFakeKey(name, account)], @"deleted after the first successful upload");
	XCTAssertEqual([self liveItemsOfKind:@"keyfile"], 1u, @"the engine has the key files");
	XCTAssertEqualObjects([[[SPKeychain alloc] init] getPasswordForName:name account:account], @"secret", @"the app's lookup reads the store");

	NSURL *syncDir = [a.dir URLByAppendingPathComponent:@"Sync"];
	NSURL *backups = [syncDir URLByAppendingPathComponent:@"Backups"];
	[[NSFileManager defaultManager] createDirectoryAtURL:backups withIntermediateDirectories:YES attributes:nil error:NULL];
	XCTAssertTrue([@"keep" writeToURL:[backups URLByAppendingPathComponent:@"marker.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[syncDir URLByAppendingPathComponent:@"state.sps"].path]);

	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service signOutWithCompletion:done]; }]);
	XCTAssertEqualObjects(_keychain.items[SPFakeKey(name, account)], @"secret", @"written back to the Keychain");
	XCTAssertNil([SPKeychain router]);
	XCTAssertTrue([_server.requestLog containsObject:@"DELETE /v1/sessions/current"]);
	XCTAssertNil([a.credentials loadForService:SPSyncCredentialsService error:NULL]);
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[syncDir URLByAppendingPathComponent:@"state.sps"].path]);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[backups URLByAppendingPathComponent:@"marker.txt"].path], @"Backups are kept");
	XCTAssertEqual(a.service.status, SPSyncStatusOff);
	XCTAssertFalse(a.service.signedIn);
	XCTAssertEqualObjects([self favoritesByName:a.store.section].allKeys, @[@"F"], @"favorites are kept");
}

- (void)testSwitchingOffKeepsPasswordsWhenWriteBackFails
{
	NSDictionary *f = Fav(7, @"F", @"h");
	NSString *name = [SPSyncPasswordRouter dbKeychainNameForFavorite:f], *account = [SPSyncPasswordRouter dbKeychainAccountForFavorite:f];
	_keychain.items[SPFakeKey(name, account)] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	XCTAssertNil(_keychain.items[SPFakeKey(name, account)]);

	_keychain.failAdds = YES;
	NSError *error = [self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:NO syncQueryScripts:NO completion:done]; }];
	XCTAssertNotNil(error);
	[self spin:0.2];
	XCTAssertTrue(a.service.syncPasswords, @"the mode stays on");
	XCTAssertNotNil([SPKeychain router], @"the store keeps answering");
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:name account:account], @"secret");
	XCTAssertNotNil(a.service.lastErrorMessage);

	error = [self await:^(void (^done)(NSError *)) { [a.service signOutWithCompletion:done]; }];
	XCTAssertNotNil(error, @"sign-out doesn't drop passwords it couldn't write back");
	XCTAssertNotNil([a.credentials loadForService:SPSyncCredentialsService error:NULL]);
	XCTAssertTrue(a.service.signedIn);

	_keychain.failAdds = NO;
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:NO syncQueryScripts:NO completion:done]; }]);
	[self spin:0.2];
	XCTAssertFalse(a.service.syncPasswords);
	XCTAssertNil([SPKeychain router]);
	XCTAssertEqualObjects(_keychain.items[SPFakeKey(name, account)], @"secret");
}

- (void)testPasswordsSwitchedOnElsewhereMigrateAndRoute
{
	NSDictionary *f = Fav(7, @"F", @"h");
	NSString *aName = [SPSyncPasswordRouter dbKeychainNameForFavorite:f], *account = [SPSyncPasswordRouter dbKeychainAccountForFavorite:f];
	_keychain.items[SPFakeKey(aName, account)] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);

	// B joins (Favorites only so far): the account's choice arrives with the first pass; B moves its Keychain's
	// passwords in, routes, and uploads; the synced password of F is in B's store under B's name for F
	SPServiceMac *b = [self macWithSection:Section(@[Fav(3, @"G", @"g")])];
	NSDictionary *g = b.store.section[@"Children"][0];
	NSString *gName = [SPSyncPasswordRouter dbKeychainNameForFavorite:g], *gAccount = [SPSyncPasswordRouter dbKeychainAccountForFavorite:g];
	_keychain.items[SPFakeKey(gName, gAccount)] = @"g-secret";
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:2 of:b.service];
	[self spin:0.2];
	XCTAssertTrue(b.service.syncPasswords);
	NSDictionary *bF = [self favoritesByName:b.store.section][@"F"];
	XCTAssertNotNil(bF);
	id<SPKeychainRouter> router = [SPKeychain router];
	XCTAssertNotNil(router);
	XCTAssertEqualObjects([router routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:bF] account:account], @"secret");
	XCTAssertEqualObjects([router routerPasswordForName:gName account:gAccount], @"g-secret");
	XCTAssertNil(_keychain.items[SPFakeKey(gName, gAccount)], @"B's moved item is deleted after its upload");
	XCTAssertEqualObjects(b.service.unreadableFavoriteNames, @[]);

	// and A receives G's password
	[self syncNow:a.service];
	NSDictionary *aG = [self favoritesByName:a.store.section][@"G"];
	XCTAssertNotNil(aG);
}

- (void)testRemoteRenameMovesKeychainItemInFavoritesOnlyMode
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"Old", @"h")])];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	NSDictionary *bFavorite = [self favoritesByName:b.store.section][@"Old"];
	XCTAssertNotNil(bFavorite);
	NSString *oldName = [SPSyncPasswordRouter dbKeychainNameForFavorite:bFavorite], *oldAccount = [SPSyncPasswordRouter dbKeychainAccountForFavorite:bFavorite];
	_keychain.items[SPFakeKey(oldName, oldAccount)] = @"b-secret";

	NSMutableDictionary *renamed = [a.store.section[@"Children"][0] mutableCopy];
	renamed[@"name"] = @"New";
	a.store.section = Section(@[renamed]);
	[self syncNow:a.service];
	[self syncNow:b.service];

	NSDictionary *bRenamed = [self favoritesByName:b.store.section][@"New"];
	XCTAssertNotNil(bRenamed);
	NSString *newName = [SPSyncPasswordRouter dbKeychainNameForFavorite:bRenamed];
	XCTAssertEqualObjects(_keychain.items[SPFakeKey(newName, oldAccount)], @"b-secret");
	XCTAssertNil(_keychain.items[SPFakeKey(oldName, oldAccount)]);
}

#pragma mark - Password reset and vault reset

- (void)testPasswordResetThenOtherMacNeedsSignIn
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[Fav(5, @"Five", @"h5")])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	[self syncNow:a.service];
	NSDictionary *bBefore = b.store.section;
	XCTAssertEqual([self favoritesByName:bBefore].count, 2u);

	// A forgot the password: code by mail (the fake server accepts the invitation code), new password, new vault key
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service requestPasswordResetForEmail:@"a@b.c" completion:done]; }]);
	XCTAssertTrue([_server.requestLog containsObject:@"POST /v1/password-resets"]);
	NSData *oldKey = [a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service completePasswordResetWithEmail:@"a@b.c" code:@"CODE" newPassword:@"pw2" completion:done]; }]);
	[self waitForPasses:3 of:a.service];
	XCTAssertEqual(a.service.status, SPSyncStatusIdle, @"%@", a.service.lastErrorMessage);
	XCTAssertNotEqualObjects([a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"], oldKey);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u, @"A's favorites went into the emptied account");

	// B: signed out by the reset — stops, asks to sign in, keeps everything local
	[self syncNow:b.service];
	XCTAssertEqual(b.service.status, SPSyncStatusNeedsSignIn, @"%@", b.service.lastErrorMessage);
	XCTAssertEqualObjects(b.store.section, bBefore);
	XCTAssertNotNil(b.service.lastErrorMessage);
	NSUInteger passes = b.service.completedPassCount;
	[b.service syncNow];
	[self spin:0.5];
	XCTAssertEqual(b.service.completedPassCount, passes, @"no pass until signed in again");

	XCTAssertNotNil([self signIn:b password:@"pw"], @"the old password no longer works");
	XCTAssertNil([self signIn:b password:@"pw2"]);
	[self waitForPasses:passes + 1 of:b.service];
	XCTAssertEqual(b.service.status, SPSyncStatusIdle, @"%@", b.service.lastErrorMessage);
	XCTAssertEqualObjects([[self favoritesByName:b.store.section].allKeys sortedArrayUsingSelector:@selector(compare:)], (@[@"Five", @"One"]));
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u, @"merged, no duplicates");
}

- (void)testVaultResetNeedsSignInAndKeepsLocal
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	[_server resetVault];
	[self syncNow:a.service];
	XCTAssertEqual(a.service.status, SPSyncStatusNeedsSignIn);
	XCTAssertEqualObjects([self favoritesByName:a.store.section].allKeys, @[@"One"]);
	XCTAssertNotNil([a.credentials loadForService:SPSyncCredentialsService error:NULL], @"credentials kept until the person signs in or out");
}

#pragma mark - Query scripts

- (void)testScriptKeysAndEditorBackupNames
{
	XCTAssertEqualObjects([SPSyncAppStore scriptKeyForLocalKey:@"mysql:12"], [SPQueryScriptStore keyForEngine:SPQueryScriptEngineMySQL favoriteID:@"12"]);
	XCTAssertEqualObjects([SPSyncAppStore scriptKeyForLocalKey:@"postgresql:AB-CD"], [SPQueryScriptStore keyForEngine:SPQueryScriptEnginePostgreSQL favoriteID:@"AB-CD"]);
	XCTAssertNil([SPSyncAppStore scriptKeyForLocalKey:@"other:1"]);

	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	SPQueryScriptStore *scripts = [[SPQueryScriptStore alloc] initWithDirectoryURL:[a.dir URLByAppendingPathComponent:@"Scripts" isDirectory:YES]];
	a.service.queryScriptStore = scripts;
	NSString *key = [SPQueryScriptStore keyForEngine:SPQueryScriptEngineMySQL favoriteID:@"1"];
	XCTAssertTrue([scripts saveScript:@"SELECT 1;" forKey:key error:NULL]);
	[self createAccount:a];
	XCTAssertNil([SPQueryScriptAutosaver defaultBackupText], @"scripts are off by default");

	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:NO syncQueryScripts:YES completion:done]; }]);
	[self spin:0.2];
	XCTAssertTrue(a.service.syncQueryScripts);
	XCTAssertEqual([self liveItemsOfKind:@"queryscript"], 1u);
	NSString *itemID = nil;
	for (NSString *i in _server.itemsByID) if ([_server.itemsByID[i][@"kind"] isEqual:@"queryscript"]) itemID = i;
	XCTAssertEqualObjects([a.service backupNameForScriptKey:key], itemID);

	// A key without an item (Quick Connect keys contain "/" and "|"): a hash, never the key
	NSString *quick = @"mysql|0|host/x|3306|root||";
	NSString *hashed = [a.service backupNameForScriptKey:quick];
	XCTAssertEqual(hashed.length, 64u);
	XCTAssertEqual([hashed rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/|"]].location, NSNotFound);

	// The editors' backup handler is installed while scripts sync, and writes to Backups under the item id
	void (^handler)(NSString *, NSString *) = [SPQueryScriptAutosaver defaultBackupText];
	XCTAssertNotNil(handler);
	handler(@"lost text", key);
	NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[[a.dir URLByAppendingPathComponent:@"Sync/Backups"] path] error:NULL];
	NSPredicate *named = [NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@", itemID];
	XCTAssertEqual([files filteredArrayUsingPredicate:named].count, 1u, @"%@", files);

	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:NO syncQueryScripts:NO completion:done]; }]);
	[self spin:0.2];
	XCTAssertNil([SPQueryScriptAutosaver defaultBackupText]);
}

#pragma mark - Backups

- (void)testBackupsAreThreadSafe
{
	SPSyncBackups *backups = [[SPSyncBackups alloc] initWithDirectory:[_root URLByAppendingPathComponent:@"Backups"]];
	__block NSInteger failures = 0;
	dispatch_group_t group = dispatch_group_create();
	for (int t = 0; t < 4; t++) {
		dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			for (int i = 0; i < 25; i++) {
				if (![backups backupText:[NSString stringWithFormat:@"%d-%d", t, i] name:@"Script"]) {
					@synchronized (self) { failures++; }
				}
			}
		});
	}
	dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
	XCTAssertEqual(failures, 0);
	NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[[_root URLByAppendingPathComponent:@"Backups"] path] error:NULL];
	XCTAssertEqual(files.count, 10u, @"newest 10 kept");
}

#pragma mark - Fix round 1

/// Passwords the app saves through the router (e.g. an SSH key passphrase, no favorites save) reach state.sps without
/// waiting for a pass: none may run (no trigger, paused, NeedsSignIn) and the Keychain copy is already gone.
- (void)testRouterPasswordsPersistWithoutAPass
{
	NSDictionary *f = Fav(7, @"F", @"h");
	_keychain.items[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f])] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	XCTAssertNotNil([SPKeychain router]);
	NSURL *syncDir = [a.dir URLByAppendingPathComponent:@"Sync"];
	NSData *vaultKey = [a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];

	// No pass runs (the service isn't started, nothing triggers one)
	[[[SPKeychain alloc] init] addPassword:@"pass-1" forName:@"SSH" account:@"/keys/one"];
	[self spin:0.5];
	SPSyncState *onDisk = [SPSyncState stateInDirectory:syncDir vaultKey:vaultKey error:NULL];
	XCTAssertEqualObjects(onDisk.secrets[@"SSH\n/keys/one"], @"pass-1");

	// NeedsSignIn: no pass will run until the person signs in
	[_server resetVault];
	[self syncNow:a.service];
	XCTAssertEqual(a.service.status, SPSyncStatusNeedsSignIn);
	[[[SPKeychain alloc] init] addPassword:@"pass-2" forName:@"SSH" account:@"/keys/two"];
	[[[SPKeychain alloc] init] deletePasswordForName:@"SSH" account:@"/keys/one"];
	[self spin:0.5];

	// A relaunch (a new service over the same folder and credentials) has them
	SPSyncService *relaunched = [self serviceInDirectory:syncDir credentials:a.credentials favorites:a.store];
	[relaunched start];
	XCTAssertTrue([self waitUntil:^BOOL{ return relaunched.signedIn; } timeout:10]);
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:@"SSH" account:@"/keys/two"], @"pass-2");
	XCTAssertNil([[SPKeychain router] routerPasswordForName:@"SSH" account:@"/keys/one"]);
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:f] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:f]], @"secret");
}

- (void)testMigratedKeychainItemsKeptUntilFirstSuccessfulUpload
{
	NSDictionary *f = Fav(7, @"F", @"h");
	NSString *key = SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f]);
	_keychain.items[key] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];

	[_server failNextRequestWithStatus:503 error:@"unavailable" message:@"Down for maintenance."];
	NSError *error = [self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }];
	XCTAssertNotNil(error, @"the pass after the migration failed");
	XCTAssertNotNil([SPKeychain router], @"routed already");
	XCTAssertEqualObjects(_keychain.items[key], @"secret", @"not deleted: nothing was uploaded yet");

	[self syncNow:a.service];
	XCTAssertEqual(a.service.status, SPSyncStatusIdle, @"%@", a.service.lastErrorMessage);
	XCTAssertNil(_keychain.items[key], @"deleted after the first successful upload");
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:f] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:f]], @"secret");
}

- (void)testCancelledFirstSyncPausesAutomaticSync
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[Fav(5, @"Five", @"h5")])];
	__block NSInteger asked = 0;
	__block SPSyncFirstSyncChoice answer = SPSyncFirstSyncChoiceCancel;
	b.service.firstSyncPresenter = ^SPSyncFirstSyncChoice(NSUInteger localCount, NSUInteger accountCount) { asked++; return answer; };
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	XCTAssertEqual(asked, 1);
	XCTAssertTrue(b.service.paused);
	XCTAssertEqual(b.service.status, SPSyncStatusError);
	XCTAssertEqualObjects([self favoritesByName:b.store.section].allKeys, @[@"Five"]);

	b.service.debounceInterval = 0.2;
	[b.service start];
	NSUInteger passes = b.service.completedPassCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self spin:1.0];
	XCTAssertEqual(b.service.completedPassCount, passes, @"no automatic pass while paused");
	XCTAssertEqual(asked, 1);
	[b.service stop];

	SPSyncService *relaunched = [self serviceInDirectory:[b.dir URLByAppendingPathComponent:@"Sync"] credentials:b.credentials favorites:b.store];
	relaunched.firstSyncPresenter = b.service.firstSyncPresenter;
	[relaunched start];
	XCTAssertTrue([self waitUntil:^BOOL{ return relaunched.signedIn; } timeout:10]);
	[self spin:1.0];
	XCTAssertTrue(relaunched.paused, @"persisted");
	XCTAssertEqual(relaunched.completedPassCount, 0u);
	XCTAssertEqual(asked, 1);

	answer = SPSyncFirstSyncChoiceMerge;
	[self syncNow:relaunched];
	XCTAssertEqual(asked, 2);
	XCTAssertFalse(relaunched.paused);
	XCTAssertEqualObjects([[self favoritesByName:b.store.section].allKeys sortedArrayUsingSelector:@selector(compare:)], (@[@"Five", @"One"]));
}

- (void)testRevokedDeviceNeedsSignInAndKeepsLocal
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	NSDictionary *bBefore = b.store.section;

	__block NSArray *devices = nil;
	XCTestExpectation *listed = [self expectationWithDescription:@"devices"];
	[a.service devicesWithCompletion:^(NSArray *list, NSError *error) { devices = list; [listed fulfill]; }];
	[self waitForExpectations:@[listed] timeout:30];
	NSString *bID = nil;
	for (NSDictionary *d in devices) if ([d[@"name"] isEqual:b.service.deviceName]) bID = d[@"id"];
	XCTAssertNotNil(bID);
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service removeDevice:bID completion:done]; }]);

	[self syncNow:b.service];
	XCTAssertEqual(b.service.status, SPSyncStatusNeedsSignIn, @"%@", b.service.lastErrorMessage);
	XCTAssertEqualObjects(b.store.section, bBefore);
	NSUInteger passes = b.service.completedPassCount;
	NSUInteger requests = _server.requestLog.count;
	[b.service syncNow];
	[self spin:0.5];
	XCTAssertEqual(b.service.completedPassCount, passes, @"no pass until signed in again");
	XCTAssertEqual(_server.requestLog.count, requests);
	XCTAssertEqual(a.service.status, SPSyncStatusIdle);
}

- (void)testStaleBackgroundSaveDoesNotOverwriteSyncWrite
{
	id<SPServiceFavoritesControllerAPI> controller = [self favoritesController];
	Class controllerClass = NSClassFromString(@"SPFavoritesController");
	NSDictionary *original = [controller favoritesSectionCopy];
	@try {
		XCTAssertTrue([controller replaceFavoritesSection:Section(@[Fav(901, @"Before", @"h")]) ifUnchangedSince:original]);

		// Hold the next background save (its snapshot still says "Before")
		dispatch_semaphore_t entered = dispatch_semaphore_create(0), gate = dispatch_semaphore_create(0);
		__block BOOL held = NO;
		[(id)controllerClass setWriteHook:^{
			BOOL hold = NO;
			@synchronized (controllerClass) { if (![NSThread isMainThread] && !held) { held = YES; hold = YES; } }
			if (!hold) return;
			dispatch_semaphore_signal(entered);
			dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
		}];
		[controller saveFavorites];
		XCTAssertEqual(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);

		// Sync writes a newer section meanwhile; then the old snapshot's write goes ahead
		XCTAssertTrue([controller replaceFavoritesSection:Section(@[Fav(902, @"After", @"h")]) ifUnchangedSince:[controller favoritesSectionCopy]]);
		dispatch_semaphore_signal(gate);
		[self spin:1.0];
		[(id)controllerClass setWriteHook:nil];

		NSDictionary *file = [NSPropertyListSerialization propertyListWithData:[controller favoritesFileData] options:0 format:NULL error:NULL];
		XCTAssertEqualObjects([self favoritesByName:file[@"Favorites Root"]].allKeys, @[@"After"], @"the older snapshot's write was dropped");
	} @finally {
		[(id)controllerClass setWriteHook:nil];
		[controller replaceFavoritesSection:original ifUnchangedSince:[controller favoritesSectionCopy]];
	}
}

- (void)testSyncRenameKeychainFailureIsSilent
{
	NSMutableArray *reports = [NSMutableArray array];
	[SPKeychain setErrorReporter:^(NSString *title, NSString *message) { @synchronized (reports) { [reports addObject:@[title, @([NSThread isMainThread])]]; } }];
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"Old", @"h")])];
	[self createAccount:a];
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	NSDictionary *bFavorite = [self favoritesByName:b.store.section][@"Old"];
	NSString *oldName = [SPSyncPasswordRouter dbKeychainNameForFavorite:bFavorite], *account = [SPSyncPasswordRouter dbKeychainAccountForFavorite:bFavorite];
	_keychain.items[SPFakeKey(oldName, account)] = @"b-secret";
	_keychain.failUpdates = YES;

	NSMutableDictionary *renamed = [a.store.section[@"Children"][0] mutableCopy];
	renamed[@"name"] = @"New";
	a.store.section = Section(@[renamed]);
	[self syncNow:a.service];
	[self syncNow:b.service];

	XCTAssertEqual(b.service.status, SPSyncStatusIdle, @"%@", b.service.lastErrorMessage);
	XCTAssertNotNil([self favoritesByName:b.store.section][@"New"]);
	@synchronized (reports) { XCTAssertEqualObjects(reports, @[], @"background sync never reaches the Keychain error alert"); }
	XCTAssertEqualObjects(_keychain.items[SPFakeKey(oldName, account)], @"b-secret", @"skipped quietly");
}

#pragma mark - Settings ▸ Sync (pane state)

/// Whether any text in the view (labels, fields, placeholders, tooltips) shows a service address or a "Service:" label.
- (BOOL)viewShowsServiceAddress:(NSView *)view
{
	if ([view isKindOfClass:[NSTextField class]]) {
		NSTextField *field = (NSTextField *)view;
		for (NSString *text in @[field.stringValue ?: @"", field.placeholderString ?: @"", field.toolTip ?: @""]) {
			if ([text containsString:@"://"] || [text hasPrefix:@"Service"] || [text containsString:@"service's address"]) return YES;
		}
	}
	for (NSView *subview in view.subviews) if ([self viewShowsServiceAddress:subview]) return YES;
	return NO;
}

- (BOOL)button:(NSButton *)button shows:(BOOL)shown
{
	return shown ? (!button.hidden && button.enabled) : button.hidden;
}

- (void)testSignInAndCreateAccountSheetsShowNoServiceAddress
{
	SPServiceMac *a = [self macWithSection:Section(@[])];
	NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(-5000, -5000, 600, 400) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
	window.releasedWhenClosed = NO;
	[window orderBack:nil];
	for (NSString *which in @[@"sign in", @"create account"]) {
		if ([which isEqualToString:@"sign in"]) [SPSyncSheets beginSignInSheetForWindow:window service:a.service completion:nil];
		else [SPSyncSheets beginCreateAccountSheetForWindow:window service:a.service completion:nil];
		XCTAssertTrue([self waitUntil:^BOOL{ return window.attachedSheet != nil; } timeout:5], @"%@", which);
		NSWindow *sheet = window.attachedSheet;
		XCTAssertNotNil(sheet.contentView);
		XCTAssertFalse([self viewShowsServiceAddress:sheet.contentView], @"%@ sheet shows no service address", which);
		[window endSheet:sheet];
		XCTAssertTrue([self waitUntil:^BOOL{ return window.attachedSheet == nil; } timeout:5]);
	}
	[window orderOut:nil];
}

- (void)testPaneShowsSignedOutThenSignedIn
{
	// F's database password is in the Keychain, readable only with the Keychain's UI
	NSDictionary *f = Fav(7, @"Prod DB", @"h");
	NSString *fName = [SPSyncPasswordRouter dbKeychainNameForFavorite:f], *fAccount = [SPSyncPasswordRouter dbKeychainAccountForFavorite:f];
	_keychain.items[SPFakeKey(fName, fAccount)] = @"prod-secret";
	[_keychain.unreadableKeys addObject:SPFakeKey(fName, fAccount)];

	SPServiceMac *a = [self macWithSection:Section(@[f, Fav(8, @"Other", @"o")])];
	SPSyncPreferencePane *pane = [[SPSyncPreferencePane alloc] initWithService:a.service];
	NSView *view = [pane preferencePaneView];
	XCTAssertNotNil(view);
	XCTAssertGreaterThan(view.frame.size.width, 400);
	XCTAssertEqualObjects([pane preferencePaneIdentifier], SPPreferenceToolbarSync);
	XCTAssertNotNil([pane preferencePaneIcon]);
	[pane preferencePaneWillBeShown];

	// Signed out: Sign In… and Create Account…; nothing else. The service address is for tests only: never shown
	XCTAssertEqualObjects(pane.statusLabel.stringValue, @"Signed out.");
	XCTAssertFalse([self viewShowsServiceAddress:view], @"no service address in the pane");
	XCTAssertTrue([self button:pane.signInButton shows:YES]);
	XCTAssertTrue([self button:pane.createAccountButton shows:YES]);
	XCTAssertTrue([self button:pane.syncNowButton shows:NO]);
	XCTAssertTrue([self button:pane.signOutButton shows:NO]);
	XCTAssertTrue(pane.favoritesOnlyRadio.hidden && pane.favoritesAndPasswordsRadio.hidden && pane.syncQueryScriptsCheckbox.hidden);
	XCTAssertTrue(pane.readFromKeychainButton.hidden && pane.unreadableLabel.hidden);
	XCTAssertTrue(pane.devicesPopUp.hidden && pane.signOutDeviceButton.hidden);

	// Signed in (the pane follows the service's notifications)
	[self createAccount:a];
	XCTAssertTrue([self waitUntil:^BOOL{ return [pane.statusLabel.stringValue hasPrefix:@"a@b.c"]; } timeout:10], @"%@", pane.statusLabel.stringValue);
	XCTAssertTrue([pane.statusLabel.stringValue containsString:@"Last synced"], @"%@", pane.statusLabel.stringValue);
	XCTAssertFalse([self viewShowsServiceAddress:view], @"no service address in the pane");
	XCTAssertTrue([self button:pane.signInButton shows:NO]);
	XCTAssertTrue([self button:pane.createAccountButton shows:NO]);
	XCTAssertTrue([self button:pane.syncNowButton shows:YES]);
	XCTAssertTrue([self button:pane.signOutButton shows:YES]);
	XCTAssertTrue([self button:pane.favoritesOnlyRadio shows:YES]);
	XCTAssertTrue([self button:pane.favoritesAndPasswordsRadio shows:YES]);
	XCTAssertEqual(pane.favoritesOnlyRadio.state, NSControlStateValueOn);
	XCTAssertEqual(pane.favoritesAndPasswordsRadio.state, NSControlStateValueOff);
	XCTAssertEqualObjects(pane.modeDescriptionLabel.stringValue, [SPSyncSheets favoritesOnlyWarning]);
	XCTAssertTrue([self button:pane.syncQueryScriptsCheckbox shows:YES]);
	XCTAssertEqual(pane.syncQueryScriptsCheckbox.state, a.service.syncQueryScripts ? NSControlStateValueOn : NSControlStateValueOff);
	XCTAssertTrue(pane.readFromKeychainButton.hidden);
	XCTAssertEqualObjects(pane.messageLabel.stringValue, @"");

	// Devices: this Mac
	[pane reloadDevices];
	XCTAssertTrue([self waitUntil:^BOOL{ return !pane.devicesPopUp.hidden && pane.devicesPopUp.numberOfItems == 1; } timeout:10]);
	XCTAssertEqualObjects(pane.devicesPopUp.itemTitles, @[@"Mac 1 (this Mac)"]);
	XCTAssertFalse(pane.signOutDeviceButton.hidden);
	XCTAssertFalse(pane.signOutDeviceButton.enabled, @"this Mac signs out with Sign Out");

	// Favorites and passwords: Prod DB's password couldn't be read silently → listed, with Read from Keychain
	pane.favoritesAndPasswordsRadio.state = NSControlStateValueOn;
	pane.favoritesOnlyRadio.state = NSControlStateValueOff;
	[pane changeWhatSyncs:pane.favoritesAndPasswordsRadio];
	XCTAssertTrue([self waitUntil:^BOOL{ return a.service.syncPasswords && a.service.status == SPSyncStatusIdle && !pane.readFromKeychainButton.hidden; } timeout:30]);
	XCTAssertEqual(pane.favoritesAndPasswordsRadio.state, NSControlStateValueOn);
	XCTAssertEqualObjects(pane.modeDescriptionLabel.stringValue, [SPSyncSheets favoritesAndPasswordsWarning]);
	XCTAssertEqualObjects(a.service.unreadableFavoriteNames, @[@"Prod DB"]);
	XCTAssertTrue([pane.unreadableLabel.stringValue hasPrefix:@"Passwords that couldn't be read silently: Prod DB"], @"%@", pane.unreadableLabel.stringValue);
	XCTAssertTrue(pane.readFromKeychainButton.enabled);
	id<SPKeychainRouter> router = [SPKeychain router];
	XCTAssertNil([router routerPasswordForName:fName account:fAccount]);

	// Read from Keychain: read with the Keychain's UI, stored in the sync store, the list empties
	[pane readFromKeychain:pane.readFromKeychainButton];
	XCTAssertTrue([self waitUntil:^BOOL{ return a.service.unreadableFavoriteNames.count == 0 && pane.readFromKeychainButton.hidden; } timeout:30]);
	XCTAssertEqualObjects([router routerPasswordForName:fName account:fAccount], @"prod-secret");
	XCTAssertTrue(pane.unreadableLabel.hidden);

	// Paused (a cancelled first sync on a second Mac): the pane says how to continue
	SPServiceMac *b = [self macWithSection:Section(@[Fav(5, @"Five", @"h5")])];
	b.service.firstSyncPresenter = ^SPSyncFirstSyncChoice(NSUInteger localCount, NSUInteger accountCount) { return SPSyncFirstSyncChoiceCancel; };
	SPSyncPreferencePane *paneB = [[SPSyncPreferencePane alloc] initWithService:b.service];
	(void)[paneB preferencePaneView];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	XCTAssertTrue([self waitUntil:^BOOL{ return [paneB.messageLabel.stringValue isEqualToString:@"Sync paused — press Sync Now to continue"]; } timeout:10], @"%@", paneB.messageLabel.stringValue);
	XCTAssertTrue([self button:paneB.syncNowButton shows:YES]);

	// Signed out again (the person chose "Always Allow" when the Keychain asked, so the write-back's silent check reads it)
	[_keychain.unreadableKeys removeAllObjects];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service signOutWithCompletion:done]; }]);
	XCTAssertTrue([self waitUntil:^BOOL{ return [pane.statusLabel.stringValue isEqualToString:@"Signed out."]; } timeout:10], @"%@", pane.statusLabel.stringValue);
	XCTAssertTrue([self button:pane.signInButton shows:YES]);
	XCTAssertTrue(pane.syncNowButton.hidden && pane.favoritesOnlyRadio.hidden && pane.devicesPopUp.hidden);
}

- (void)testPromptsCarryTheSpecCopy
{
	NSAlert *first = [SPSyncSheets firstSyncAlertWithLocalCount:3 accountCount:5];
	XCTAssertEqualObjects(first.messageText, @"This Mac has 3 favorites and your account has 5.");
	NSMutableArray *titles = [NSMutableArray array];
	for (NSButton *b in first.buttons) [titles addObject:b.title];
	XCTAssertEqualObjects(titles, (@[@"Merge", @"Use This Mac's", @"Use the Account's", @"Cancel"]));

	NSAlert *deletion = [SPSyncSheets deletionAlertWithNames:@[@"A", @"B"] total:20];
	XCTAssertTrue([deletion.messageText hasPrefix:@"Sync would delete 2 favorites: A, B"], @"%@", deletion.messageText);
	[titles removeAllObjects];
	for (NSButton *b in deletion.buttons) [titles addObject:b.title];
	XCTAssertEqualObjects(titles, (@[@"Keep Them", @"Delete"]), @"shown left to right as [Delete] [Keep Them]; Keep Them is the default");

	XCTAssertEqualObjects([SPSyncSheets favoritesOnlyWarning], @"Favorites only: your connection settings sync, encrypted so only you can read them. Passwords and key files stay on this device.");
	XCTAssertEqualObjects([SPSyncSheets favoritesAndPasswordsWarning], @"Favorites and passwords: passwords, SSH key files and your Default Keys (Settings ▸ SSH Keys) leave this device's Keychain and sync to all your devices, encrypted with your account password. Anyone who knows your account password can read them.");
}

- (void)testPreferencesWindowHasSyncPane
{
	// The Preferences window (loaded, never shown): a Sync toolbar item that shows the pane built in code
	NSWindowController *controller = [[NSClassFromString(@"SPPreferenceController") alloc] init];
	NSWindow *window = controller.window;
	XCTAssertNotNil(window);
	XCTAssertFalse(window.visible);
	NSToolbarItem *syncItem = nil;
	for (NSToolbarItem *item in window.toolbar.items) if ([item.itemIdentifier isEqualToString:SPPreferenceToolbarSync]) syncItem = item;
	XCTAssertNotNil(syncItem);
	XCTAssertEqualObjects(syncItem.label, @"Sync");
	XCTAssertNotNil(syncItem.image);
	NSArray<NSToolbarItem *> *toolbarItems = window.toolbar.items;
	XCTAssertEqualObjects(toolbarItems[toolbarItems.count - 2].itemIdentifier, SPPreferenceToolbarSync, @"Sync, then SSH Keys, at the end");
	XCTAssertEqualObjects(toolbarItems.lastObject.itemIdentifier, SPPreferenceToolbarSSHKeys);

	SPSyncPreferencePane *pane = [controller valueForKey:@"syncPreferencePane"];
	XCTAssertTrue([pane isKindOfClass:[SPSyncPreferencePane class]]);
	[(id<SPServiceFavoritesControllerAPI>)controller displayPreferencePane:syncItem]; // (SPPreferenceController)
	XCTAssertEqual(pane.view.window, window);
	XCTAssertEqualObjects(window.toolbar.selectedItemIdentifier, SPPreferenceToolbarSync);
	XCTAssertEqualObjects(pane.statusLabel.stringValue, @"Signed out.");
	[window close];
}

#pragma mark - Fix round 1

/// A Mac in "Favorites and passwords" mode whose favorites' database passwords are in the Keychain but unreadable
/// silently (listed by the migration).
- (SPServiceMac *)passwordsMacWithUnreadable:(NSArray<NSDictionary *> *)favorites
{
	for (NSDictionary *f in favorites) {
		NSString *key = SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f]);
		_keychain.items[key] = [f[@"name"] stringByAppendingString:@"-secret"];
		[_keychain.unreadableKeys addObject:key];
	}
	SPServiceMac *a = [self macWithSection:Section(favorites)];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	[self waitUntil:^BOOL{ return a.service.unreadableFavoriteNames.count == favorites.count; } timeout:10];
	return a;
}

- (NSDictionary *)readFromKeychain:(SPSyncService *)service
{
	XCTestExpectation *finished = [self expectationWithDescription:@"read"];
	__block NSDictionary *result;
	[service readUnreadablePasswordsFromKeychainWithCompletion:^(NSArray *readNames, NSArray *stillUnreadable, NSArray *notFound) {
		result = @{@"read": readNames, @"unread": stillUnreadable, @"notFound": notFound};
		[finished fulfill];
	}];
	[self waitForExpectations:@[finished] timeout:30];
	return result;
}

- (void)testReadFromKeychainKeepsFavoritesWhoseItemIsGone
{
	NSDictionary *gone = Fav(7, @"Gone", @"h"), *locked = Fav(8, @"Locked", @"l"), *ok = Fav(9, @"Ok", @"o");
	SPServiceMac *a = [self passwordsMacWithUnreadable:@[gone, locked, ok]];
	NSString *goneName = [SPSyncPasswordRouter dbKeychainNameForFavorite:gone], *goneAccount = [SPSyncPasswordRouter dbKeychainAccountForFavorite:gone];
	NSString *lockedName = [SPSyncPasswordRouter dbKeychainNameForFavorite:locked], *lockedAccount = [SPSyncPasswordRouter dbKeychainAccountForFavorite:locked];
	NSString *okName = [SPSyncPasswordRouter dbKeychainNameForFavorite:ok], *okAccount = [SPSyncPasswordRouter dbKeychainAccountForFavorite:ok];
	// Gone's item isn't in the Keychain under its current name any more (renamed while unreadable); Locked's can't be
	// read even with the Keychain's UI (the person denied access)
	[_keychain.items removeObjectForKey:SPFakeKey(goneName, goneAccount)];
	[_keychain.deniedKeys addObject:SPFakeKey(lockedName, lockedAccount)];

	NSDictionary *r = [self readFromKeychain:a.service];
	XCTAssertEqualObjects(r[@"read"], @[@"Ok"]);
	XCTAssertEqualObjects(r[@"unread"], @[@"Locked"]);
	XCTAssertEqualObjects(r[@"notFound"], @[@"Gone"]);
	XCTAssertEqualObjects([a.service.unreadableFavoriteNames sortedArrayUsingSelector:@selector(compare:)], (@[@"Gone", @"Locked"]), @"Gone stays listed: no password of it reached the store");
	id<SPKeychainRouter> router = [SPKeychain router];
	XCTAssertEqualObjects([router routerPasswordForName:okName account:okAccount], @"Ok-secret");

	// The person enters Gone's password again in the favorite (stored through the router): the next read clears it
	[router routerSetPassword:@"typed" forName:goneName account:goneAccount];
	r = [self readFromKeychain:a.service];
	XCTAssertEqualObjects(r[@"notFound"], @[]);
	XCTAssertEqualObjects(r[@"unread"], @[@"Locked"]);
	XCTAssertEqualObjects(a.service.unreadableFavoriteNames, @[@"Locked"]);
}

- (void)testReadFromKeychainDropsResultWhenPasswordsModeWentOff
{
	NSDictionary *f = Fav(7, @"Prod DB", @"h");
	SPServiceMac *a = [self passwordsMacWithUnreadable:@[f]];
	NSString *name = [SPSyncPasswordRouter dbKeychainNameForFavorite:f], *account = [SPSyncPasswordRouter dbKeychainAccountForFavorite:f];
	id<SPKeychainRouter> router = [SPKeychain router];
	XCTAssertNotNil(router);

	// While the Keychain asks (main thread), the person switches to Favorites only: queued before the read's last step
	__block BOOL switched = NO;
	SPSyncService *service = a.service;
	_keychain.beforeNextUIRead = ^{
		[service setSyncPasswords:NO syncQueryScripts:NO completion:^(NSError *error) { switched = (error == nil); }];
	};
	NSDictionary *r = [self readFromKeychain:a.service];
	XCTAssertTrue([self waitUntil:^BOOL{ return switched; } timeout:30]);
	XCTAssertEqualObjects(r[@"read"], @[]);
	XCTAssertFalse(a.service.syncPasswords);
	XCTAssertNil([SPKeychain router]);
	XCTAssertNil([router routerPasswordForName:name account:account], @"nothing stored in the sync store after passwords mode went off");
	XCTAssertEqualObjects(_keychain.items[SPFakeKey(name, account)], @"Prod DB-secret", @"it stays in the Keychain");
}

- (void)testDeferredSignInWaitsForTheChoice
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:YES completion:done]; }]);

	SPServiceMac *b = [self macWithSection:Section(@[Fav(5, @"Five", @"h5")])];
	__block NSInteger asked = 0;
	b.service.firstSyncPresenter = ^SPSyncFirstSyncChoice(NSUInteger localCount, NSUInteger accountCount) { asked++; return SPSyncFirstSyncChoiceMerge; };
	b.service.debounceInterval = 0.2;
	[b.service start];
	NSError *error = [self await:^(void (^done)(NSError *)) {
		[b.service signInWithServer:SPServer email:@"a@b.c" password:@"pw" deferringFirstPass:YES completion:done];
	}];
	XCTAssertNil(error);
	XCTAssertTrue(b.service.signedIn);
	XCTAssertTrue(b.service.awaitingChoice);
	// The account's current choice is known before any pass (the choice sheet shows it)
	XCTAssertTrue(b.service.syncPasswords);
	XCTAssertTrue(b.service.syncQueryScripts);

	// No pass (so no first-sync question) until the choice is confirmed; automatic triggers wait too
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self spin:1.0];
	XCTAssertEqual(b.service.completedPassCount, 0u);
	XCTAssertEqual(asked, 0);

	// Confirmed with a different choice: the first pass runs in that mode and the account takes it
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [b.service confirmChoiceWithSyncPasswords:NO syncQueryScripts:YES completion:done]; }]);
	[self waitForPasses:1 of:b.service];
	XCTAssertFalse(b.service.awaitingChoice);
	XCTAssertEqual(asked, 1);
	XCTAssertFalse(b.service.syncPasswords);
	XCTAssertEqualObjects([[self favoritesByName:b.store.section].allKeys sortedArrayUsingSelector:@selector(compare:)], (@[@"Five", @"One"]));
	[self syncNow:a.service];
	XCTAssertFalse(a.service.syncPasswords, @"this Mac's choice reached the account");
	XCTAssertTrue(a.service.syncQueryScripts);
	[b.service stop];
}

#pragma mark - Fix round 2

- (void)testFormSheetCantBeCancelledWhileItsRequestRuns
{
	SPSyncFormSheet *sheet = [[SPSyncFormSheet alloc] initWithTitle:@"Sign In to Sync" okTitle:@"Sign In"];
	NSButton *forgot = [sheet addLeftButton:@"Forgot password?" target:nil action:nil];
	XCTAssertTrue(sheet.cancelButton.enabled && sheet.okButton.enabled && forgot.enabled);
	[sheet setBusy:YES];
	XCTAssertFalse(sheet.cancelButton.enabled, @"Cancel during the request would leave a finished sign-in without its choice sheet");
	XCTAssertFalse(sheet.okButton.enabled);
	XCTAssertFalse(forgot.enabled);
	[sheet setBusy:NO];
	XCTAssertTrue(sheet.cancelButton.enabled && sheet.okButton.enabled && forgot.enabled);
}

/// B signed in with the first pass deferred (account A has favorites).
- (SPServiceMac *)deferredMacJoining
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:NO syncQueryScripts:YES completion:done]; }]);
	SPServiceMac *b = [self macWithSection:Section(@[Fav(5, @"Five", @"h5")])];
	b.service.firstSyncPresenter = ^SPSyncFirstSyncChoice(NSUInteger localCount, NSUInteger accountCount) { return SPSyncFirstSyncChoiceMerge; };
	b.service.debounceInterval = 0.2;
	[b.service start];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [b.service signInWithServer:SPServer email:@"a@b.c" password:@"pw" deferringFirstPass:YES completion:done]; }]);
	XCTAssertTrue(b.service.awaitingChoice);
	XCTAssertEqual(b.service.completedPassCount, 0u);
	return b;
}

- (void)testConfirmingTheAccountsChoiceResumesSync
{
	// (b) the sheet was gone when the sign-in finished: the account's current choice is confirmed and sync starts
	SPServiceMac *b = [self deferredMacJoining];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [b.service confirmAccountChoiceWithCompletion:done]; }]);
	[self waitForPasses:1 of:b.service];
	XCTAssertFalse(b.service.awaitingChoice);
	XCTAssertFalse(b.service.syncPasswords);
	XCTAssertTrue(b.service.syncQueryScripts, @"the account's choice, unchanged");
	XCTAssertEqualObjects([[self favoritesByName:b.store.section].allKeys sortedArrayUsingSelector:@selector(compare:)], (@[@"Five", @"One"]));
	// automatic sync runs again
	NSUInteger passes = b.service.completedPassCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self waitForPasses:passes + 1 of:b.service];
	[b.service stop];
}

- (void)testPaneChoiceWhileAwaitingResumesSync
{
	// (c) the pane shows a cue while awaitingChoice; its radios confirm the choice (and resume automatic sync)
	SPServiceMac *b = [self deferredMacJoining];
	SPSyncPreferencePane *pane = [[SPSyncPreferencePane alloc] initWithService:b.service];
	(void)[pane preferencePaneView];
	[pane updateFromService];
	XCTAssertEqualObjects(pane.messageLabel.stringValue, @"Choose what syncs, or press Sync Now, to start syncing");
	XCTAssertTrue(pane.favoritesOnlyRadio.enabled);

	pane.syncQueryScriptsCheckbox.state = NSControlStateValueOff;
	[pane changeWhatSyncs:pane.syncQueryScriptsCheckbox];
	XCTAssertTrue([self waitUntil:^BOOL{ return !b.service.awaitingChoice && b.service.completedPassCount >= 1 && b.service.status == SPSyncStatusIdle; } timeout:30]);
	XCTAssertFalse(b.service.syncQueryScripts);
	XCTAssertFalse([pane.messageLabel.stringValue isEqualToString:@"Choose what syncs, or press Sync Now, to start syncing"]);
	NSUInteger passes = b.service.completedPassCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self waitForPasses:passes + 1 of:b.service];

	// setSyncPasswords: itself also ends the wait (any caller that changes the choice starts syncing)
	SPServiceMac *c = [self macWithSection:Section(@[])];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [c.service signInWithServer:SPServer email:@"a@b.c" password:@"pw" deferringFirstPass:YES completion:done]; }]);
	XCTAssertTrue(c.service.awaitingChoice);
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [c.service setSyncPasswords:NO syncQueryScripts:NO completion:done]; }]);
	XCTAssertFalse(c.service.awaitingChoice);
	XCTAssertGreaterThanOrEqual(c.service.completedPassCount, 1u);
	[b.service stop];
}


#pragma mark - Final fix wave

- (void)testRouterChangeSurvivesQuitBeforeStateSave
{
	NSDictionary *f = Fav(7, @"F", @"h");
	SPServiceMac *a = [[SPServiceMac alloc] init];
	a.dir = [_root URLByAppendingPathComponent:@"held"];
	[[NSFileManager defaultManager] createDirectoryAtURL:a.dir withIntermediateDirectories:YES attributes:nil error:NULL];
	a.store = [[SPServiceTestStore alloc] initWithDirectory:a.dir section:Section(@[f])];
	a.credentials = [[SPSyncInMemoryCredentialStore alloc] init];
	// A transport that can hold the service's queue inside a request (a pass waiting on the network)
	SPSyncTransport inner = [_server transport];
	__block BOOL hold = NO;
	dispatch_semaphore_t entered = dispatch_semaphore_create(0), released = dispatch_semaphore_create(0);
	SPSyncTransport held = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		BOOL wait = NO;
		@synchronized (entered) { wait = hold; hold = NO; }
		if (wait) { dispatch_semaphore_signal(entered); dispatch_semaphore_wait(released, DISPATCH_TIME_FOREVER); }
		inner(request, completion);
	};
	NSURL *syncDir = [a.dir URLByAppendingPathComponent:@"Sync"];
	a.service = [[SPSyncService alloc] initWithDirectory:syncDir credentialStore:a.credentials transport:held favorites:a.store];
	a.service.periodicInterval = 3600;
	[_services addObject:a.service];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	XCTAssertNotNil([SPKeychain router]);

	// The queue is busy (a pass waits on the network): the scheduled state save can't run
	@synchronized (entered) { hold = YES; }
	NSUInteger passesBefore = a.service.completedPassCount;
	[a.service syncNow];
	XCTAssertEqual(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);
	[[[SPKeychain alloc] init] addPassword:@"pass-q" forName:@"SSH" account:@"/keys/q"];

	// The app quits now: what a relaunch reads has the password
	NSData *vaultKey = [a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];
	SPSyncState *onDisk = [SPSyncState stateInDirectory:syncDir vaultKey:vaultKey error:NULL];
	XCTAssertEqualObjects(onDisk.secrets[@"SSH\n/keys/q"], @"pass-q", @"written before the setter returned");
	SPSyncService *relaunched = [self serviceInDirectory:syncDir credentials:a.credentials favorites:a.store];
	if ([relaunched respondsToSelector:@selector(restore)]) [(id<SPServiceFixWaveAPI>)relaunched restore]; // (no pass: A's is still running)
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:@"SSH" account:@"/keys/q"], @"pass-q");

	dispatch_semaphore_signal(released);
	[self waitForPasses:passesBefore + 1 of:a.service];
	// Once the state is saved, the journal is gone and the state file holds the password
	[self spin:0.5];
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[syncDir URLByAppendingPathComponent:@"secrets-journal.sps"].path]);
	[[NSFileManager defaultManager] removeItemAtURL:[syncDir URLByAppendingPathComponent:@"secrets-journal.sps"] error:NULL];
	XCTAssertEqualObjects([SPSyncState stateInDirectory:syncDir vaultKey:vaultKey error:NULL].secrets[@"SSH\n/keys/q"], @"pass-q");
}

/// The service address is hardcoded (https://sync.hklobster.com): signing in doesn't change it, and a relaunch talks to
/// it even when the saved state names another address (the Sync pane used to let you type one). Only a local test
/// server (127.0.0.1 / localhost) is kept, so tests never reach the real service.
- (void)testServiceAddressIsHardcoded
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	XCTAssertEqualObjects(a.service.serverURL, SPSyncDefaultServerURL, @"signing in (here at the test server) leaves the app's address alone");
	[a.service stop];

	NSURL *syncDir = [a.dir URLByAppendingPathComponent:@"Sync"];
	NSData *vaultKey = [a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];
	SPSyncState *state = [SPSyncState stateInDirectory:syncDir vaultKey:vaultKey error:NULL];
	XCTAssertEqualObjects(state.serverURL, SPServer);
	state.serverURL = @"https://old.example.com";
	XCTAssertTrue([state save:NULL]);

	// (the fake server answers whatever host is asked: nothing leaves this Mac)
	NSMutableArray<NSString *> *hosts = [NSMutableArray array];
	SPSyncTransport inner = [_server transport];
	SPSyncTransport recording = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		@synchronized (hosts) { [hosts addObject:request.URL.host ?: @""]; }
		inner(request, completion);
	};
	SPSyncService *relaunched = [[SPSyncService alloc] initWithDirectory:syncDir credentialStore:a.credentials transport:recording favorites:a.store];
	relaunched.periodicInterval = 3600;
	[_services addObject:relaunched];
	[relaunched start];
	XCTAssertTrue([self waitUntil:^BOOL{ return relaunched.signedIn; } timeout:10]);
	[self syncNow:relaunched];
	XCTAssertGreaterThan(hosts.count, 0u);
	@synchronized (hosts) { XCTAssertEqualObjects([NSSet setWithArray:hosts], [NSSet setWithObject:@"sync.hklobster.com"]); }
	XCTAssertEqualObjects(relaunched.serverURL, SPSyncDefaultServerURL);
	[relaunched stop];
}

- (void)testPendingChoiceSurvivesRelaunchAndMovesNoPassword
{
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	[SPKeychain setRouter:nil]; // (A's; this test watches B's)

	NSDictionary *f = Fav(5, @"Five", @"h5");
	NSString *itemKey = SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f]);
	_keychain.items[itemKey] = @"five-secret";
	SPServiceMac *b = [self macWithSection:Section(@[f])];
	SPSyncFirstSyncChoice (^merge)(NSUInteger, NSUInteger) = ^SPSyncFirstSyncChoice(NSUInteger l, NSUInteger c) { return SPSyncFirstSyncChoiceMerge; };
	b.service.firstSyncPresenter = merge;
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [b.service signInWithServer:SPServer email:@"a@b.c" password:@"pw" deferringFirstPass:YES completion:done]; }]);
	XCTAssertTrue(b.service.awaitingChoice);
	XCTAssertTrue(b.service.syncPasswords, @"the account's choice is shown");
	XCTAssertNil([SPKeychain router]);

	// Quit with the choice sheet up, relaunch
	[b.service stop];
	SPSyncService *relaunched = [self serviceInDirectory:[b.dir URLByAppendingPathComponent:@"Sync"] credentials:b.credentials favorites:b.store];
	relaunched.firstSyncPresenter = merge;
	relaunched.debounceInterval = 0.2;
	[relaunched start];
	XCTAssertTrue([self waitUntil:^BOOL{ return relaunched.signedIn; } timeout:10]);
	[self spin:1.0];
	[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:nil];
	[self spin:1.0];
	XCTAssertNil([SPKeychain router], @"no password moved before the choice");
	XCTAssertEqual(relaunched.completedPassCount, 0u, @"no pass before the choice");
	XCTAssertTrue(relaunched.awaitingChoice);
	XCTAssertTrue(relaunched.syncPasswords);
	XCTAssertEqualObjects(_keychain.items[itemKey], @"five-secret", @"Keychain untouched");
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u, @"nothing uploaded");
	NSData *vaultKey = [b.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];
	XCTAssertEqual([SPSyncState stateInDirectory:[b.dir URLByAppendingPathComponent:@"Sync"] vaultKey:vaultKey error:NULL].secrets.count, 0u);
	// The pane shows the cue (its radios and Sync Now confirm the choice)
	SPSyncPreferencePane *pane = [[SPSyncPreferencePane alloc] initWithService:relaunched];
	(void)[pane preferencePaneView];
	[pane updateFromService];
	XCTAssertEqualObjects(pane.messageLabel.stringValue, @"Choose what syncs, or press Sync Now, to start syncing");

	// Confirming moves the passwords and syncs
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [relaunched confirmAccountChoiceWithCompletion:done]; }]);
	[self waitForPasses:1 of:relaunched];
	XCTAssertFalse(relaunched.awaitingChoice);
	XCTAssertNotNil([SPKeychain router]);
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:f] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:f]], @"five-secret");
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u);
	[relaunched stop];
}

- (void)testExternalRenameKeepsSyncedPassword
{
	NSDictionary *f = Fav(7, @"F", @"h");
	_keychain.items[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f])] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	NSData *vaultKey = [a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];
	NSDictionary *onB = [self favoritesByName:b.store.section][@"F"];
	XCTAssertEqualObjects([SPSyncState stateInDirectory:[b.dir URLByAppendingPathComponent:@"Sync"] vaultKey:vaultKey error:NULL].secrets[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:onB], [SPSyncPasswordRouter dbKeychainAccountForFavorite:onB])], @"secret");

	// Favorites.plist edited by hand (renamed and re-hosted); the password stays under the old Keychain name
	NSMutableDictionary *g = [f mutableCopy];
	g[@"name"] = @"G"; g[@"host"] = @"h2";
	a.store.section = Section(@[g]);
	[self syncNow:a.service];
	[self syncNow:b.service];

	SPSyncState *stateA = [SPSyncState stateInDirectory:[a.dir URLByAppendingPathComponent:@"Sync"] vaultKey:vaultKey error:NULL];
	XCTAssertEqualObjects(stateA.secrets[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:g], [SPSyncPasswordRouter dbKeychainAccountForFavorite:g])], @"secret", @"moved to the new name here");
	XCTAssertNil(stateA.secrets[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f])]);
	NSDictionary *gOnB = [self favoritesByName:b.store.section][@"G"];
	XCTAssertEqualObjects(gOnB[@"host"], @"h2");
	SPSyncState *stateB = [SPSyncState stateInDirectory:[b.dir URLByAppendingPathComponent:@"Sync"] vaultKey:vaultKey error:NULL];
	XCTAssertEqualObjects(stateB.secrets[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:gOnB], [SPSyncPasswordRouter dbKeychainAccountForFavorite:gOnB])], @"secret", @"the other Mac still has it, under the new name");
}

- (void)testRenameWithClearedPasswordDoesNotRestoreIt
{
	NSDictionary *f = Fav(7, @"F", @"h");
	_keychain.items[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f])] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	SPServiceMac *b = [self macWithSection:Section(@[])];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	NSData *vaultKey = [a.credentials loadForService:SPSyncCredentialsService error:NULL][@"vaultKey"];
	NSDictionary *onB = [self favoritesByName:b.store.section][@"F"];
	id<SPKeychainRouter> routerB = [SPKeychain router]; // B signed in last: the app's router is B's
	XCTAssertEqualObjects([routerB routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:onB] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:onB]], @"secret");

	// B's connection editor renames and re-hosts F and clears its password in one save: the password is gone under
	// both the old and the new name
	NSMutableDictionary *g = [onB mutableCopy];
	g[@"name"] = @"G"; g[@"host"] = @"h2";
	[routerB routerDeletePasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:onB] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:onB]];
	b.store.section = Section(@[g]);
	[self syncNow:b.service];
	[self syncNow:a.service];

	SPSyncState *stateB = [SPSyncState stateInDirectory:[b.dir URLByAppendingPathComponent:@"Sync"] vaultKey:vaultKey error:NULL];
	XCTAssertEqual(stateB.secrets.count, 0u, @"the cleared password stays cleared here");
	NSDictionary *gOnA = [self favoritesByName:a.store.section][@"G"];
	XCTAssertEqualObjects(gOnA[@"host"], @"h2");
	SPSyncState *stateA = [SPSyncState stateInDirectory:[a.dir URLByAppendingPathComponent:@"Sync"] vaultKey:vaultKey error:NULL];
	XCTAssertEqual(stateA.secrets.count, 0u, @"and on the other Mac");
}

- (void)testRestoreInstallsRouterSynchronously
{
	NSDictionary *f = Fav(7, @"F", @"h");
	_keychain.items[SPFakeKey([SPSyncPasswordRouter dbKeychainNameForFavorite:f], [SPSyncPasswordRouter dbKeychainAccountForFavorite:f])] = @"secret";
	SPServiceMac *a = [self macWithSection:Section(@[f])];
	[self createAccount:a];
	XCTAssertNil([self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:NO completion:done]; }]);
	[SPKeychain setRouter:nil];

	// A relaunch: the app calls -restore in applicationWillFinishLaunching:, before application:openFiles:
	SPSyncService *relaunched = [self serviceInDirectory:[a.dir URLByAppendingPathComponent:@"Sync"] credentials:a.credentials favorites:a.store];
	XCTAssertTrue([relaunched respondsToSelector:@selector(restore)]);
	if ([relaunched respondsToSelector:@selector(restore)]) [(id<SPServiceFixWaveAPI>)relaunched restore];
	// no run loop turn: in place when -restore returns
	XCTAssertNotNil([SPKeychain router]);
	XCTAssertEqualObjects([[SPKeychain router] routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:f] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:f]], @"secret");
	XCTAssertEqual(relaunched.completedPassCount, 0u, @"-restore runs no pass");
}

#pragma mark - Query favorites

/// A Mac's query favorites lists: its own user defaults suite (removed at the end) and PostgreSQL store file.
- (SPSyncAppQueryFavorites *)queryFavoritesFor:(SPServiceMac *)mac suites:(NSMutableArray *)suites
{
	NSString *suite = [@"SPSyncServiceTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
	[suites addObject:suite];
	NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
	SPPostgresQueryStore *store = [[SPPostgresQueryStore alloc] initWithFileURL:[mac.dir URLByAppendingPathComponent:@"PostgresQueryFavorites.plist"]];
	SPSyncAppQueryFavorites *favorites = [[SPSyncAppQueryFavorites alloc] initWithDefaults:defaults postgresStore:store];
	mac.service.queryFavorites = favorites;
	return favorites;
}

- (void)testQueryFavoritesSyncWhenTheirCheckboxIsOnAndAnEditHereIsSent
{
	NSMutableArray *suites = [NSMutableArray array];
	SPServiceMac *a = [self macWithSection:Section(@[Fav(1, @"One", @"h1")])];
	SPSyncAppQueryFavorites *qa = [self queryFavoritesFor:a suites:suites];
	[qa.defaults setObject:@[@{@"name": @"Users", @"query": @"SELECT * FROM users"}] forKey:@"queryFavorites"];
	NSArray *locks = @[@{@"name": @"Locks", @"query": @"SELECT * FROM pg_locks"}];
	XCTAssertTrue([qa.postgresStore setItems:locks error:NULL]);
	[self createAccount:a];
	XCTAssertFalse(a.service.syncQueryFavorites, @"off until chosen");
	XCTAssertEqual([self liveItemsOfKind:@"queryfavorite"], 0u);

	// The pane's checkbox switches them on
	SPSyncPreferencePane *pane = [[SPSyncPreferencePane alloc] initWithService:a.service];
	(void)[pane preferencePaneView];
	[pane updateFromService];
	XCTAssertTrue([self button:pane.syncQueryFavoritesCheckbox shows:YES]);
	XCTAssertEqual(pane.syncQueryFavoritesCheckbox.state, NSControlStateValueOff);
	pane.syncQueryFavoritesCheckbox.state = NSControlStateValueOn;
	[pane changeWhatSyncs:pane.syncQueryFavoritesCheckbox];
	XCTAssertTrue([self waitUntil:^BOOL{ return a.service.syncQueryFavorites && a.service.status == SPSyncStatusIdle && [self liveItemsOfKind:@"queryfavorite"] == 2; } timeout:30],
	              @"%lu items", (unsigned long)[self liveItemsOfKind:@"queryfavorite"]);
	XCTAssertEqual(pane.syncQueryFavoritesCheckbox.state, NSControlStateValueOn);

	// Another Mac takes the account's choice and gets both lists; its open Query tabs are told
	SPServiceMac *b = [self macWithSection:nil];
	SPSyncAppQueryFavorites *qb = [self queryFavoritesFor:b suites:suites];
	__block NSUInteger mysqlNotes = 0;
	id observer = [[NSNotificationCenter defaultCenter] addObserverForName:@"QueryFavoritesHaveBeenUpdatedNotification" object:qb queue:nil usingBlock:^(NSNotification *note) { mysqlNotes++; }];
	XCTAssertNil([self signIn:b password:@"pw"]);
	[self waitForPasses:1 of:b.service];
	[[NSNotificationCenter defaultCenter] removeObserver:observer];
	XCTAssertTrue(b.service.syncQueryFavorites);
	XCTAssertEqualObjects([qb.defaults arrayForKey:@"queryFavorites"], (@[@{@"name": @"Users", @"query": @"SELECT * FROM users"}]));
	XCTAssertEqualObjects(qb.postgresStore.items, locks);
	XCTAssertEqual(mysqlNotes, 1u);

	// A favorite added here (as Save Query to Favorites… does: the preference only) is sent on its own
	b.service.periodicInterval = 0;
	b.service.debounceInterval = 0.2;
	[b.service start];
	[self spin:0.5];
	NSUInteger passes = b.service.completedPassCount;
	[qb.defaults setObject:@[@{@"name": @"Users", @"query": @"SELECT * FROM users"}, @{@"name": @"New", @"query": @"SELECT 2"}] forKey:@"queryFavorites"];
	[self waitForPasses:passes + 1 of:b.service];
	XCTAssertEqual([self liveItemsOfKind:@"queryfavorite"], 3u);
	[self syncNow:a.service];
	XCTAssertEqualObjects([qa.defaults arrayForKey:@"queryFavorites"], [qb.defaults arrayForKey:@"queryFavorites"]);

	// Sync's own write isn't taken for an edit here: no pass follows it
	passes = b.service.completedPassCount;
	[self spin:1.0];
	XCTAssertEqual(b.service.completedPassCount, passes);

	[b.service stop];
	for (NSString *suite in suites) [[NSUserDefaults standardUserDefaults] removePersistentDomainForName:suite];
}

@end
