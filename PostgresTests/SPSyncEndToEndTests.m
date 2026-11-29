#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncService.h"
#import "../Source/Sync/SPSyncPayloads.h"
#import "../Source/Sync/SPSyncPasswordRouter.h"
#import "SPKeychain.h"
#import "SPQueryScriptStore.h"

// End to end: two Macs (two SPSyncService instances on separate temp folders, in-memory credential stores, one fake
// Keychain backend — never the real Keychain or the real favorites) sync favorites, passwords and a query script both
// ways through a REAL sync server running locally.
//
// Skipped unless SP_SYNC_E2E_URL is set, and refused unless it is http://127.0.0.1… or http://localhost… (this test
// never runs against the deployed server: it needs the server's mails in its log, MAIL_LOG_ONLY).
//
// Run:
//   cd ~/workspace/sequel-plus-sync && ./mvnw -q -pl server package -DskipTests \
//     && docker compose -f docker/compose.yml --profile server up -d --build      # wait for GET /health
//   TEST_RUNNER_SP_SYNC_E2E_URL=http://127.0.0.1:8080 timeout 900 xcodebuild test -project sequel-plus.xcodeproj \
//     -scheme "Postgres Tests" -derivedDataPath build/DerivedData ARCHS=arm64 -only-testing:"Postgres Tests"/SPSyncEndToEndTests
// (xcodebuild passes TEST_RUNNER_<NAME> to the test process as <NAME>.)
//
// Each run invites a fresh e2e-<uuid>@example.com through POST /admin/invitations (admin token SP_SYNC_E2E_ADMIN_TOKEN,
// default dev-admin) and reads the invitation code from the server's log, printed by the shell command
// SP_SYNC_E2E_LOGS_CMD (default: docker compose -f ~/workspace/sequel-plus-sync/docker/compose.yml logs --no-color server).

@interface SPE2EFakeKeychain : NSObject <SPKeychainBackend>
@property (atomic, strong) NSMutableDictionary<NSString *, NSString *> *items;
@end

@implementation SPE2EFakeKeychain
- (instancetype)init { if ((self = [super init])) _items = [NSMutableDictionary dictionary]; return self; }
static NSString *SPE2EKey(NSString *name, NSString *account) { return [NSString stringWithFormat:@"%@\n%@", name ?: @"", account ?: @""]; }
- (OSStatus)keychainCopyPassword:(NSString **)password forName:(NSString *)name account:(NSString *)account allowUI:(BOOL)allowUI
{
	@synchronized (self) {
		NSString *p = self.items[SPE2EKey(name, account)];
		if (!p) return errSecItemNotFound;
		if (password) *password = p;
		return errSecSuccess;
	}
}
- (BOOL)keychainItemExistsForName:(NSString *)name account:(NSString *)account { @synchronized (self) { return self.items[SPE2EKey(name, account)] != nil; } }
- (OSStatus)keychainAddPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account label:(NSString *)label
{
	@synchronized (self) {
		NSString *key = SPE2EKey(name, account);
		if (self.items[key]) return errSecDuplicateItem;
		self.items[key] = password;
		return errSecSuccess;
	}
}
- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account
{
	@synchronized (self) {
		NSString *key = SPE2EKey(name, account);
		if (!self.items[key]) return errSecItemNotFound;
		[self.items removeObjectForKey:key];
		return errSecSuccess;
	}
}
- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	@synchronized (self) {
		NSString *key = SPE2EKey(name, account);
		if (!self.items[key]) return errSecItemNotFound;
		[self.items removeObjectForKey:key];
		self.items[SPE2EKey(newName, newAccount)] = password;
		return errSecSuccess;
	}
}
@end

/// Favorites in memory, mirrored to a Favorites.plist for backups.
@interface SPE2EStore : NSObject <SPSyncLocalStore>
@property (atomic, copy) NSDictionary *section;
@property (nonatomic, strong) NSURL *fileURL;
@end

@implementation SPE2EStore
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

/// A Mac: its service, favorites, query scripts and credentials.
@interface SPE2EMac : NSObject
@property (nonatomic, strong) SPSyncService *service;
@property (nonatomic, strong) SPE2EStore *store;
@property (nonatomic, strong) SPQueryScriptStore *scripts;
@property (nonatomic, strong) SPSyncInMemoryCredentialStore *credentials;
@end
@implementation SPE2EMac
@end

@interface SPSyncEndToEndTests : XCTestCase
@end

@implementation SPSyncEndToEndTests
{
	NSString *_server;
	SPE2EFakeKeychain *_keychain;
	NSURL *_root;
	NSMutableArray<SPE2EMac *> *_macs;
}

- (void)setUp
{
	NSDictionary *env = [[NSProcessInfo processInfo] environment];
	_server = env[@"SP_SYNC_E2E_URL"];
	if (!_server.length) return;
	_keychain = [[SPE2EFakeKeychain alloc] init];
	[SPKeychain setBackend:_keychain];
	_root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"SPSyncEndToEndTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:_root withIntermediateDirectories:YES attributes:nil error:NULL];
	_macs = [NSMutableArray array];
}

- (void)tearDown
{
	for (SPE2EMac *mac in _macs) {
		if (mac.service.signedIn) {
			XCTestExpectation *out = [self expectationWithDescription:@"sign out"];
			[mac.service signOutWithCompletion:^(NSError *error) { [out fulfill]; }];
			[self waitForExpectations:@[out] timeout:60];
		}
		[mac.service stop];
	}
	if (_server.length) {
		[SPKeychain setRouter:nil];
		[SPKeychain setBackend:nil];
		[SPQueryScriptAutosaver setDefaultBackupText:nil];
	}
	if (_root) [[NSFileManager defaultManager] removeItemAtURL:_root error:NULL];
}

#pragma mark - Helpers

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
	[self waitForExpectations:@[finished] timeout:180];
	return result;
}

- (void)waitForPasses:(NSUInteger)passes of:(SPSyncService *)service
{
	BOOL ok = [self waitUntil:^BOOL{ return service.completedPassCount >= passes && service.status != SPSyncStatusSyncing; } timeout:120];
	XCTAssertTrue(ok, @"%lu passes (wanted %lu), status %ld, %@", (unsigned long)service.completedPassCount, (unsigned long)passes, (long)service.status, service.lastErrorMessage);
	[self waitUntil:^BOOL{ return NO; } timeout:0.2]; // a scheduled follow-up pass, if any, starts now
	[self waitUntil:^BOOL{ return service.status != SPSyncStatusSyncing; } timeout:120];
}

- (void)syncNow:(SPE2EMac *)mac
{
	NSUInteger before = mac.service.completedPassCount;
	[mac.service syncNow];
	[self waitForPasses:before + 1 of:mac.service];
	XCTAssertEqual(mac.service.status, SPSyncStatusIdle, @"%@", mac.service.lastErrorMessage);
}

- (SPE2EMac *)macNamed:(NSString *)name section:(NSDictionary *)section
{
	NSURL *dir = [_root URLByAppendingPathComponent:name];
	[[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	SPE2EMac *mac = [[SPE2EMac alloc] init];
	mac.store = [[SPE2EStore alloc] initWithDirectory:dir section:section];
	mac.credentials = [[SPSyncInMemoryCredentialStore alloc] init];
	mac.scripts = [[SPQueryScriptStore alloc] initWithDirectoryURL:[dir URLByAppendingPathComponent:@"Scripts" isDirectory:YES]];
	mac.service = [[SPSyncService alloc] initWithDirectory:[dir URLByAppendingPathComponent:@"Sync"] credentialStore:mac.credentials transport:nil favorites:mac.store];
	mac.service.deviceName = [@"E2E " stringByAppendingString:name];
	mac.service.periodicInterval = 3600;
	mac.service.queryScriptStore = mac.scripts;
	[_macs addObject:mac];
	return mac;
}

static NSDictionary *SPE2EFav(id ident, NSString *name, NSString *host)
{
	return @{@"id": ident, @"name": name, @"host": host, @"user": @"root", @"port": @"3306", @"type": @0, @"colorIndex": @(-1)};
}

static NSDictionary *SPE2ESection(NSArray *children)
{
	return @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": children};
}

- (NSDictionary *)favoritesByName:(NSDictionary *)section
{
	NSMutableDictionary *out = [NSMutableDictionary dictionary];
	for (NSDictionary *f in [SPSyncPayloads favoritesByLocalKeyInSection:section].allValues) out[f[@"name"]] = f;
	return out;
}

- (NSString *)scriptKeyFor:(NSDictionary *)favorite
{
	return [SPQueryScriptStore keyForEngine:SPQueryScriptEngineMySQL favoriteID:[NSString stringWithFormat:@"%@", favorite[@"id"]]];
}

/// POST /admin/invitations, then the code from the server's log.
- (NSString *)inviteEmail:(NSString *)email
{
	NSDictionary *env = [[NSProcessInfo processInfo] environment];
	NSString *token = env[@"SP_SYNC_E2E_ADMIN_TOKEN"] ?: @"dev-admin";
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[_server stringByAppendingString:@"/admin/invitations"]]];
	request.HTTPMethod = @"POST";
	[request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
	[request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
	request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"email": email} options:0 error:NULL];
	XCTestExpectation *sent = [self expectationWithDescription:@"invite"];
	__block NSInteger statusCode = 0;
	__block NSError *failure = nil;
	[[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		statusCode = [(NSHTTPURLResponse *)response statusCode];
		failure = error;
		[sent fulfill];
	}] resume];
	[self waitForExpectations:@[sent] timeout:30];
	XCTAssertNil(failure);
	XCTAssertEqual(statusCode, 201);
	if (statusCode != 201) return nil;

	NSString *command = env[@"SP_SYNC_E2E_LOGS_CMD"] ?: @"docker compose -f \"$HOME/workspace/sequel-plus-sync/docker/compose.yml\" logs --no-color server";
	NSRegularExpression *codePattern = [NSRegularExpression regularExpressionWithPattern:@"Your invitation code: ([0-9]+)" options:0 error:NULL];
	NSString *marker = [@"MAIL to=" stringByAppendingString:email];
	for (NSInteger attempt = 0; attempt < 20; attempt++) {
		NSString *logs = [self runShell:command];
		NSRange mail = [logs rangeOfString:marker options:NSBackwardsSearch];
		if (mail.location != NSNotFound) {
			NSRange rest = NSMakeRange(mail.location, logs.length - mail.location);
			NSTextCheckingResult *match = [codePattern firstMatchInString:logs options:0 range:rest];
			if (match) return [logs substringWithRange:[match rangeAtIndex:1]];
		}
		[self waitUntil:^BOOL{ return NO; } timeout:0.5];
	}
	XCTFail(@"no invitation code for %@ in the output of: %@", email, command);
	return nil;
}

- (NSString *)runShell:(NSString *)command
{
	NSTask *task = [[NSTask alloc] init];
	task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
	task.arguments = @[@"-c", command];
	NSMutableDictionary *env = [[[NSProcessInfo processInfo] environment] mutableCopy];
	env[@"PATH"] = [NSString stringWithFormat:@"/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:%@", env[@"PATH"] ?: @""];
	if (!env[@"HOME"]) env[@"HOME"] = NSHomeDirectory();
	task.environment = env;
	NSPipe *pipe = [NSPipe pipe];
	task.standardOutput = pipe;
	task.standardError = pipe;
	NSError *error = nil;
	if (![task launchAndReturnError:&error]) { XCTFail(@"%@", error); return @""; }
	NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
	[task waitUntilExit];
	return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

/// The E2E runs only against a server on this Mac: http with host exactly 127.0.0.1 or localhost (any port).
static BOOL SPE2EIsLocalServer(NSString *address)
{
	NSURLComponents *url = address.length ? [NSURLComponents componentsWithString:address] : nil;
	if (!url || url.user || url.password) return NO;
	if (![url.scheme.lowercaseString isEqualToString:@"http"]) return NO;
	NSString *host = url.host.lowercaseString;
	return [host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"];
}

#pragma mark - Test

- (void)testLocalServerGate
{
	XCTAssertTrue(SPE2EIsLocalServer(@"http://127.0.0.1:8080"));
	XCTAssertTrue(SPE2EIsLocalServer(@"http://localhost:8080"));
	XCTAssertTrue(SPE2EIsLocalServer(@"http://127.0.0.1"));
	XCTAssertFalse(SPE2EIsLocalServer(@"http://127.0.0.1.example.com"));
	XCTAssertFalse(SPE2EIsLocalServer(@"http://localhost.example.com:8080"));
	XCTAssertFalse(SPE2EIsLocalServer(@"https://sync.hklobster.com"));
	XCTAssertFalse(SPE2EIsLocalServer(@"https://127.0.0.1:8080"));
	XCTAssertFalse(SPE2EIsLocalServer(@"http://user@sync.hklobster.com"));
	XCTAssertFalse(SPE2EIsLocalServer(@""));
}

- (void)testTwoMacsAgainstRealServer
{
	if (!_server.length) {
		XCTSkip(@"Set SP_SYNC_E2E_URL (TEST_RUNNER_SP_SYNC_E2E_URL for xcodebuild) to a local sync server, e.g. http://127.0.0.1:8080");
	}
	if (!SPE2EIsLocalServer(_server)) {
		XCTFail(@"SP_SYNC_E2E_URL must be a local server (http://127.0.0.1… or http://localhost…), not %@", _server);
		return;
	}

	NSString *email = [NSString stringWithFormat:@"e2e-%@@example.com", [[[NSUUID UUID] UUIDString] lowercaseString]];
	NSString *password = @"correct horse battery staple";
	NSString *code = [self inviteEmail:email];
	if (!code) return;

	// Mac A: one favorite with its password in the Keychain, and a query script for it
	NSDictionary *one = SPE2EFav(@1, @"E2E One", @"h1");
	_keychain.items[SPE2EKey([SPSyncPasswordRouter dbKeychainNameForFavorite:one], [SPSyncPasswordRouter dbKeychainAccountForFavorite:one])] = @"secret-1";
	SPE2EMac *a = [self macNamed:@"A" section:SPE2ESection(@[one])];
	XCTAssertTrue([a.scripts saveScript:@"SELECT 1;" forKey:[self scriptKeyFor:one] error:NULL]);

	NSError *error = [self await:^(void (^done)(NSError *)) {
		[a.service createAccountWithServer:self->_server email:email invitationCode:code password:password completion:done];
	}];
	XCTAssertNil(error, @"%@", error.localizedDescription);
	if (error) return;
	[self waitForPasses:1 of:a.service];
	XCTAssertEqual(a.service.status, SPSyncStatusIdle, @"%@", a.service.lastErrorMessage);

	// "Favorites and passwords" and query scripts on
	error = [self await:^(void (^done)(NSError *)) { [a.service setSyncPasswords:YES syncQueryScripts:YES completion:done]; }];
	XCTAssertNil(error, @"%@", error.localizedDescription);
	XCTAssertTrue(a.service.syncPasswords);
	XCTAssertTrue(a.service.syncQueryScripts);

	// Mac B signs in with nothing: it receives the favorite, its password and its script
	SPE2EMac *b = [self macNamed:@"B" section:SPE2ESection(@[])];
	error = [self await:^(void (^done)(NSError *)) {
		[b.service signInWithServer:self->_server email:[email uppercaseString] password:password completion:done];
	}];
	XCTAssertNil(error, @"%@", error.localizedDescription);
	if (error) return;
	[self waitForPasses:1 of:b.service];
	[self syncNow:b]; // the account's settings arrived with the first pass
	XCTAssertTrue(b.service.syncPasswords);
	XCTAssertTrue(b.service.syncQueryScripts);

	NSDictionary *bOne = [self favoritesByName:b.store.section][@"E2E One"];
	XCTAssertNotNil(bOne);
	XCTAssertEqualObjects(bOne[@"host"], @"h1");
	id<SPKeychainRouter> router = [SPKeychain router]; // B's: installed last
	XCTAssertNotNil(router);
	XCTAssertEqualObjects([router routerPasswordForName:[SPSyncPasswordRouter dbKeychainNameForFavorite:bOne] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:bOne]], @"secret-1");
	XCTAssertEqualObjects([b.scripts scriptForKey:[self scriptKeyFor:bOne]], @"SELECT 1;");

	// B edits the favorite and its script and adds a favorite with a password; A receives all of it
	NSMutableDictionary *bOneEdited = [bOne mutableCopy];
	bOneEdited[@"host"] = @"h1-from-b";
	NSDictionary *two = SPE2EFav([SPSyncPayloads newMySQLFavoriteID], @"E2E Two", @"h2");
	NSMutableArray *children = [NSMutableArray array];
	for (NSDictionary *f in b.store.section[@"Children"]) [children addObject:[f[@"name"] isEqual:@"E2E One"] ? bOneEdited : f];
	[children addObject:two];
	NSMutableDictionary *bSection = [b.store.section mutableCopy];
	bSection[@"Children"] = children;
	b.store.section = bSection;
	// as the connection editor does when the host changes: the password follows to the new Keychain account
	[[[SPKeychain alloc] init] updateItemWithName:[SPSyncPasswordRouter dbKeychainNameForFavorite:bOne] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:bOne]
	                                       toName:[SPSyncPasswordRouter dbKeychainNameForFavorite:bOneEdited] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:bOneEdited] password:@"secret-1"];
	[[[SPKeychain alloc] init] addPassword:@"secret-2" forName:[SPSyncPasswordRouter dbKeychainNameForFavorite:two] account:[SPSyncPasswordRouter dbKeychainAccountForFavorite:two]];
	[self waitUntil:^BOOL{ return NO; } timeout:0.05]; // a later edit time than A's script
	XCTAssertTrue([b.scripts saveScript:@"SELECT 2;" forKey:[self scriptKeyFor:bOne] error:NULL]);
	[self syncNow:b];
	[self syncNow:a];

	NSDictionary *aByName = [self favoritesByName:a.store.section];
	XCTAssertEqualObjects(aByName[@"E2E One"][@"host"], @"h1-from-b");
	XCTAssertEqualObjects(aByName[@"E2E One"][@"id"], @1, @"A keeps its local id");
	NSDictionary *aTwo = aByName[@"E2E Two"];
	XCTAssertEqualObjects(aTwo[@"host"], @"h2");
	XCTAssertEqualObjects([a.scripts scriptForKey:[self scriptKeyFor:one]], @"SELECT 2;");

	// A's passwords live in A's sync store (the router installed in this process is B's): signing A out writes them
	// back to the (fake) Keychain under A's names, which shows A received B's password
	error = [self await:^(void (^done)(NSError *)) { [a.service signOutWithCompletion:done]; }];
	XCTAssertNil(error, @"%@", error.localizedDescription);
	XCTAssertEqualObjects(_keychain.items[SPE2EKey([SPSyncPasswordRouter dbKeychainNameForFavorite:aTwo], [SPSyncPasswordRouter dbKeychainAccountForFavorite:aTwo])], @"secret-2");
	NSDictionary *aOne = aByName[@"E2E One"]; // the Keychain account follows the new host
	XCTAssertEqualObjects(_keychain.items[SPE2EKey([SPSyncPasswordRouter dbKeychainNameForFavorite:aOne], [SPSyncPasswordRouter dbKeychainAccountForFavorite:aOne])], @"secret-1");
}

@end
