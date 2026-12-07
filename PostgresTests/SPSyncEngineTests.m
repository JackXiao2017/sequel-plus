#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncEngine.h"
#import "../Source/Sync/SPSyncAPI.h"
#import "../Source/Sync/SPSyncCrypto.h"
#import "../Source/Sync/SPSyncState.h"
#import "../Source/Sync/SPSyncPayloads.h"
#import "SPSyncFakeServer.h"

#pragma mark - In-memory local store

/// Holds the favorites section in memory and mirrors it into a Favorites.plist in a temp dir (for backups).
@interface SPEngineTestStore : NSObject <SPSyncLocalStore>
@property (atomic, copy) NSDictionary *section;
@property (nonatomic, strong) NSURL *fileURL;
@property (atomic) NSInteger applyCount;
/// Runs at the start of an apply (before the unchanged check); may edit `section` to simulate the person typing.
@property (atomic, copy) void (^onApply)(SPEngineTestStore *store, NSDictionary *newSection);
/// Task 7 hook: localKey → {dbPassword?, sshPassword?, keyFile}; nil = the store doesn't know (engine keeps last synced).
@property (atomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *secretsByKey;
@property (atomic) NSInteger secretsApplyCount;
@end

@implementation SPEngineTestStore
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

- (NSDictionary *)favoritesSection
{
	NSDictionary *s = self.section;
	if (!s) return nil;
	return (__bridge_transfer NSDictionary *)CFPropertyListCreateDeepCopy(kCFAllocatorDefault, (__bridge CFPropertyListRef)s, kCFPropertyListImmutable);
}

- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	self.applyCount++;
	if (self.onApply) self.onApply(self, section);
	@synchronized (self) {
		if (_section != readSection && ![_section isEqual:readSection]) return NO;
		self.section = section;
		return YES;
	}
}

- (NSURL *)favoritesFileURL { return _fileURL; }

- (NSDictionary *)syncSecretsForFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey
{
	@synchronized (self) { return _secretsByKey ? (_secretsByKey[localKey] ?: @{}) : nil; }
}

- (void)applySyncSecrets:(NSDictionary *)secrets toFavorite:(NSDictionary *)favorite localKey:(NSString *)localKey
{
	@synchronized (self) {
		if (!_secretsByKey) _secretsByKey = [NSMutableDictionary dictionary];
		_secretsByKey[localKey] = secrets;
		_secretsApplyCount++;
	}
}

@end

#pragma mark - Delegate

@interface SPEngineTestDelegate : NSObject <SPSyncEngineDelegate>
@property (atomic) BOOL allowDeletes;
@property (atomic) SPSyncFirstSyncChoice choice;
@property (atomic, copy) NSArray *askedNames;
@property (atomic) NSUInteger askedTotal;
@property (atomic) NSInteger firstSyncAsks;
@property (atomic) NSUInteger askedLocalCount, askedAccountCount;
@property (atomic) BOOL calledOnMain;
@property (atomic, strong) NSMutableArray<NSNumber *> *deleteAnswers; // consumed in order before allowDeletes
@property (atomic) NSInteger deleteAsks;
@property (atomic) BOOL allowRemovals;               // the outgoing guard's answer (YES = remove from the account)
@property (atomic, copy) NSArray *askedRemovalNames;
@property (atomic) NSUInteger askedRemovalTotal;
@property (atomic) NSInteger removalAsks;
@end

@implementation SPEngineTestDelegate

- (instancetype)init { if ((self = [super init])) { _allowDeletes = YES; _allowRemovals = YES; _choice = SPSyncFirstSyncChoiceMerge; _calledOnMain = YES; } return self; }

- (BOOL)syncEngine:(SPSyncEngine *)engine shouldRemoveFavoriteNames:(NSArray *)names fromAccountOfTotal:(NSUInteger)total
{
	if (![NSThread isMainThread]) self.calledOnMain = NO;
	self.askedRemovalNames = names; self.askedRemovalTotal = total; self.removalAsks++;
	return self.allowRemovals;
}

- (BOOL)syncEngine:(SPSyncEngine *)engine shouldDeleteFavoriteNames:(NSArray *)names ofTotal:(NSUInteger)total
{
	if (![NSThread isMainThread]) self.calledOnMain = NO;
	self.askedNames = names; self.askedTotal = total; self.deleteAsks++;
	if (self.deleteAnswers.count) { BOOL a = self.deleteAnswers.firstObject.boolValue; [self.deleteAnswers removeObjectAtIndex:0]; return a; }
	return self.allowDeletes;
}

- (SPSyncFirstSyncChoice)syncEngineFirstSyncChoice:(SPSyncEngine *)engine localCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount
{
	if (![NSThread isMainThread]) self.calledOnMain = NO;
	self.firstSyncAsks++; self.askedLocalCount = localCount; self.askedAccountCount = accountCount;
	return self.choice;
}

@end

/// A device that can put the deletion question off (Sequel Plus for iPad): answers the three-way question in order.
@interface SPEngineTestDeferringDelegate : SPEngineTestDelegate
@property (atomic, strong) NSMutableArray<NSNumber *> *deletionAnswers; // SPSyncDeletionAnswer values, consumed in order
@end

@implementation SPEngineTestDeferringDelegate

- (SPSyncDeletionAnswer)syncEngine:(SPSyncEngine *)engine answerForDeletingFavoriteNames:(NSArray *)names ofTotal:(NSUInteger)total
{
	if (![NSThread isMainThread]) self.calledOnMain = NO;
	self.askedNames = names; self.askedTotal = total; self.deleteAsks++;
	SPSyncDeletionAnswer a = self.deletionAnswers.count ? self.deletionAnswers.firstObject.integerValue : SPSyncDeletionAnswerDefer;
	if (self.deletionAnswers.count) [self.deletionAnswers removeObjectAtIndex:0];
	return a;
}

@end

#pragma mark - A Mac

@interface SPEngineTestMac : NSObject
@property (nonatomic, strong) SPSyncAPI *api;
@property (nonatomic, strong) SPSyncState *state;
@property (nonatomic, strong) SPEngineTestStore *store;
@property (nonatomic, strong) SPEngineTestDelegate *delegate;
@property (nonatomic, strong) SPSyncEngine *engine;
@property (nonatomic, strong) NSURL *backupsDir;
@end
@implementation SPEngineTestMac
@end

#pragma mark - Tests

@interface SPSyncEngineTests : XCTestCase
@end

@implementation SPSyncEngineTests
{
	SPSyncFakeServer *_server;
	NSData *_vaultKey;
	NSURL *_root;
	NSInteger _macs;
	long long _clock;
}

- (void)setUp
{
	_server = [[SPSyncFakeServer alloc] init];
	[_server inviteEmail:@"a@b.c" code:@"CODE"];
	_vaultKey = [SPSyncCrypto newVaultKey];
	_root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"SPSyncEngineTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:_root withIntermediateDirectories:YES attributes:nil error:NULL];
	_clock = 1700000000000;
	[self onBackground:^{
		SPSyncAPI *api = [self newAPI];
		NSError *e = nil;
		NSDictionary *kdf = @{@"alg": @"pbkdf2-sha256", @"iterations": @600000};
		XCTAssertNotNil([api createAccountWithEmail:@"a@b.c" invitationCode:@"CODE" authKey:@"AK" kdf:kdf wrappedVaultKey:@"v1.x.y" error:&e], @"%@", e);
	}];
}

- (void)tearDown
{
	[[NSFileManager defaultManager] removeItemAtURL:_root error:NULL];
}

- (SPSyncAPI *)newAPI
{
	return [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[_server transport]];
}

- (void)onBackground:(void (^)(void))block
{
	XCTestExpectation *done = [self expectationWithDescription:@"background"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(); [done fulfill]; });
	[self waitForExpectationsWithTimeout:60 handler:nil];
}

- (SPEngineTestMac *)macWithSection:(NSDictionary *)section
{
	return [self macWithSection:section transport:nil];
}

- (SPEngineTestMac *)macWithSection:(NSDictionary *)section transport:(SPSyncTransport)transport
{
	SPEngineTestMac *mac = [[SPEngineTestMac alloc] init];
	NSURL *dir = [_root URLByAppendingPathComponent:[NSString stringWithFormat:@"mac%ld", (long)++_macs]];
	[[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	mac.api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:transport ?: [_server transport]];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([mac.api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&e], @"%@", e);
	}];
	NSError *e = nil;
	mac.state = [SPSyncState stateInDirectory:[dir URLByAppendingPathComponent:@"Sync"] vaultKey:_vaultKey error:&e];
	XCTAssertNotNil(mac.state, @"%@", e);
	mac.store = [[SPEngineTestStore alloc] initWithDirectory:dir section:section];
	mac.delegate = [[SPEngineTestDelegate alloc] init];
	mac.backupsDir = [[dir URLByAppendingPathComponent:@"Sync"] URLByAppendingPathComponent:@"Backups"];
	SPSyncBackups *backups = [[SPSyncBackups alloc] initWithDirectory:mac.backupsDir];
	mac.engine = [[SPSyncEngine alloc] initWithAPI:mac.api state:mac.state vaultKey:_vaultKey localStore:mac.store backups:backups delegate:mac.delegate];
	__weak SPSyncEngineTests *weakSelf = self;
	mac.engine.clock = ^long long { SPSyncEngineTests *s = weakSelf; @synchronized (s) { return s ? (s->_clock += 1000) : 0; } };
	return mac;
}

- (BOOL)sync:(SPEngineTestMac *)mac error:(NSError **)outError
{
	__block BOOL ok = NO;
	__block NSError *err = nil;
	[self onBackground:^{ NSError *e = nil; ok = [mac.engine syncOnce:&e]; err = e; }];
	if (outError) *outError = err;
	return ok;
}

- (void)sync:(SPEngineTestMac *)mac
{
	NSError *e = nil;
	XCTAssertTrue([self sync:mac error:&e], @"%@", e);
}

#pragma mark Favorites helpers

static NSDictionary *Fav(long long ident, NSString *name, NSString *host)
{
	return @{@"id": @(ident), @"name": name, @"host": host, @"user": @"root", @"port": @"3306", @"type": @0, @"colorIndex": @(-1)};
}

static NSDictionary *Folder(NSString *name, NSArray *children)
{
	return @{@"Name": name, @"IsExpanded": @YES, @"Children": children};
}

static NSDictionary *Section(NSArray *children)
{
	return @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": children};
}

- (NSDictionary *)favoritesByName:(SPEngineTestMac *)mac
{
	NSMutableDictionary *out = [NSMutableDictionary dictionary];
	NSDictionary *byKey = [SPSyncPayloads favoritesByLocalKeyInSection:mac.store.section];
	for (NSDictionary *f in byKey.allValues) {
		XCTAssertNil(out[f[@"name"]], @"duplicate favorite %@", f[@"name"]);
		out[f[@"name"]] = f;
	}
	return out;
}

- (NSUInteger)favoriteCount:(SPEngineTestMac *)mac
{
	return [SPSyncPayloads favoritesByLocalKeyInSection:mac.store.section].count;
}

- (NSUInteger)liveItemsOfKind:(NSString *)kind
{
	NSUInteger n = 0;
	for (NSDictionary *i in _server.itemsByID.allValues) if ([i[@"kind"] isEqual:kind] && ![i[@"deleted"] boolValue]) n++;
	return n;
}

- (NSDictionary *)editFavoriteNamed:(NSString *)name in:(NSDictionary *)section with:(NSDictionary *)changes
{
	NSMutableArray *children = [NSMutableArray array];
	for (NSDictionary *n in section[@"Children"]) {
		if (n[@"Children"]) { [children addObject:[self editFavoriteNamed:name in:n with:changes]]; continue; }
		if ([n[@"name"] isEqual:name]) {
			if (!changes) continue; // delete
			NSMutableDictionary *m = [n mutableCopy]; [m addEntriesFromDictionary:changes]; [children addObject:m];
		} else [children addObject:n];
	}
	NSMutableDictionary *s = [section mutableCopy]; s[@"Children"] = children; return s;
}

- (void)edit:(SPEngineTestMac *)mac favorite:(NSString *)name changes:(NSDictionary *)changes
{
	mac.store.section = [self editFavoriteNamed:name in:mac.store.section with:changes];
}

- (NSArray *)logSince:(NSUInteger)start
{
	NSArray *log = _server.requestLog;
	return [log subarrayWithRange:NSMakeRange(start, log.count - start)];
}

static NSUInteger CountPrefix(NSArray *log, NSString *prefix)
{
	NSUInteger n = 0;
	for (NSString *l in log) if ([l hasPrefix:prefix]) n++;
	return n;
}

/// An engine on mac's state/store/delegate whose transport runs `before` ahead of each request; return NO from it to
/// fail that request with a network error instead of sending it.
- (SPSyncEngine *)hookedEngineFor:(SPEngineTestMac *)mac before:(BOOL (^)(NSURLRequest *request))before statuses:(NSMutableArray *)statuses
{
	SPSyncTransport inner = [_server transport];
	SPSyncTransport hooked = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		if (before && !before(request)) { completion(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]); return; }
		inner(request, ^(NSHTTPURLResponse *r, NSData *d, NSError *e) {
			if (statuses) @synchronized (statuses) { [statuses addObject:[NSString stringWithFormat:@"%@ %@ %ld", request.HTTPMethod, request.URL.path, (long)r.statusCode]]; }
			completion(r, d, e);
		});
	};
	SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:hooked];
	api.accessToken = mac.api.accessToken; api.refreshToken = mac.api.refreshToken;
	SPSyncEngine *engine = [[SPSyncEngine alloc] initWithAPI:api state:mac.state vaultKey:_vaultKey localStore:mac.store
	                                                 backups:[[SPSyncBackups alloc] initWithDirectory:mac.backupsDir] delegate:mac.delegate];
	engine.clock = mac.engine.clock;
	return engine;
}

- (BOOL)runEngine:(SPSyncEngine *)engine error:(NSError **)outError
{
	__block BOOL ok = NO; __block NSError *err = nil;
	[self onBackground:^{ NSError *e = nil; ok = [engine syncOnce:&e]; err = e; }];
	if (outError) *outError = err;
	return ok;
}

static BOOL IsItemPut(NSURLRequest *request, NSString *itemID)
{
	return [request.HTTPMethod isEqualToString:@"PUT"] && [request.URL.path isEqualToString:[@"/v1/items/" stringByAppendingString:itemID]];
}

- (NSString *)itemIDOf:(NSString *)name on:(SPEngineTestMac *)mac
{
	return mac.state.itemIDByLocalKey[[SPSyncPayloads localKeyForFavorite:[self favoritesByName:mac][name]]];
}

- (NSDictionary *)serverPayload:(NSString *)itemID
{
	NSDictionary *item = _server.itemsByID[itemID];
	if ([item[@"deleted"] boolValue]) return nil;
	NSData *json = [SPSyncCrypto decryptPayload:item[@"ciphertext"] vaultKey:_vaultKey itemID:itemID kind:item[@"kind"] error:NULL];
	return json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] : nil;
}

- (NSArray *)fiveFavorites
{
	return @[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2"), Fav(3, @"three", @"h3"), Fav(4, @"four", @"h4"), Fav(5, @"five", @"h5")];
}

#pragma mark - Tests

- (void)testFirstUploadThenSecondMacReceives
{
	NSData *blob = [@"cert-bytes" dataUsingEncoding:NSUTF8StringEncoding];
	NSDate *when = [NSDate dateWithTimeIntervalSince1970:1700000000.123];
	NSMutableDictionary *pg = [@{@"engine": @"postgresql", @"postgresFavoriteID": @"7E1B2C3D-0000-4000-8000-00000000AAAA", @"name": @"pg", @"host": @"db", @"production": @YES} mutableCopy];
	NSMutableDictionary *withData = [Fav(11, @"blobby", @"h2") mutableCopy];
	withData[@"sslCert"] = blob; withData[@"addedAt"] = when; withData[@"unknownAndroidKey"] = @{@"x": @[@1, @"y"]};
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(10, @"alpha", @"h1"), Folder(@"Work", @[withData, pg])])];
	[self sync:a];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 3u);
	XCTAssertEqual([self liveItemsOfKind:@"layout"], 1u);
	XCTAssertEqual([self liveItemsOfKind:@"settings"], 1u);
	XCTAssertNotNil(_server.itemsByID[@"00000000-0000-4000-8000-000000000001"]);
	XCTAssertNotNil(_server.itemsByID[@"00000000-0000-4000-8000-000000000002"]);
	XCTAssertTrue(a.state.firstSyncDone);
	XCTAssertEqual(a.state.accountVersion, 0); // pulled before pushing: the next pull sees its own pushes as unchanged

	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqual(b.delegate.firstSyncAsks, 0); // nothing local: no question
	NSDictionary *byName = [self favoritesByName:b];
	XCTAssertEqual(byName.count, 3u);
	XCTAssertEqualObjects(byName[@"alpha"][@"host"], @"h1");
	XCTAssertEqualObjects(byName[@"blobby"][@"sslCert"], blob);
	XCTAssertEqualObjects(byName[@"blobby"][@"addedAt"], [NSDate dateWithTimeIntervalSince1970:1700000000.123]);
	XCTAssertEqualObjects(byName[@"blobby"][@"unknownAndroidKey"], (@{@"x": @[@1, @"y"]}));
	XCTAssertEqualObjects(byName[@"pg"][@"production"], @YES);
	XCTAssertNotNil(byName[@"alpha"][@"id"]);
	NSArray *children = b.store.section[@"Children"];
	XCTAssertEqualObjects(children[0][@"name"], @"alpha");
	XCTAssertEqualObjects(children[1][@"Name"], @"Work");
	XCTAssertEqual([children[1][@"Children"] count], 2u);
	XCTAssertTrue(b.delegate.calledOnMain);

	// A second pass on each Mac is quiet: no PUT or DELETE.
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	[self sync:b];
	NSArray *log = [self logSince:start];
	XCTAssertEqual(CountPrefix(log, @"PUT"), 0u, @"%@", log);
	XCTAssertEqual(CountPrefix(log, @"DELETE"), 0u, @"%@", log);
}

- (void)testDifferentFavoritesEditedOnTwoMacsBothSurvive
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	[self edit:a favorite:@"one" changes:@{@"host": @"a-host"}];
	[self edit:b favorite:@"two" changes:@{@"host": @"b-host"}];
	NSMutableArray *bChildren = [b.store.section[@"Children"] mutableCopy];
	[bChildren addObject:Fav(3, @"three", @"h3")];
	b.store.section = Section(bChildren);
	[self sync:a];
	[self sync:b];
	[self sync:a];

	for (SPEngineTestMac *m in @[a, b]) {
		NSDictionary *byName = [self favoritesByName:m];
		XCTAssertEqual(byName.count, 3u);
		XCTAssertEqualObjects(byName[@"one"][@"host"], @"a-host");
		XCTAssertEqualObjects(byName[@"two"][@"host"], @"b-host");
		XCTAssertEqualObjects(byName[@"three"][@"host"], @"h3");
	}
}

- (void)testSameFavoriteDifferentFieldsMerge
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	[self edit:a favorite:@"one" changes:@{@"host": @"a-host"}];
	[self edit:b favorite:@"one" changes:@{@"user": @"b-user", @"database": @"b-db"}];
	[self sync:a];
	[self sync:b];
	[self sync:a];

	for (SPEngineTestMac *m in @[a, b]) {
		NSDictionary *one = [self favoritesByName:m][@"one"];
		XCTAssertEqualObjects(one[@"host"], @"a-host");
		XCTAssertEqualObjects(one[@"user"], @"b-user");
		XCTAssertEqualObjects(one[@"database"], @"b-db");
	}
	// Same field on both: the later edit wins.
	[self edit:a favorite:@"one" changes:@{@"port": @"1111"}];
	[self sync:a];
	[self edit:b favorite:@"one" changes:@{@"port": @"2222"}];
	[self sync:b]; // b's edit is found by this pass, later than a's
	[self sync:a];
	XCTAssertEqualObjects([self favoritesByName:a][@"one"][@"port"], @"2222");
	XCTAssertEqualObjects([self favoritesByName:b][@"one"][@"port"], @"2222");
}

- (void)testDeleteVsEditKeepsEdit
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2"), Fav(3, @"three", @"h3"), Fav(4, @"four", @"h4"), Fav(5, @"five", @"h5")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	// a deletes "one" and syncs first (tombstone); b edited it meanwhile → kept everywhere with b's edit.
	[self edit:a favorite:@"one" changes:nil];
	[self sync:a];
	[self edit:b favorite:@"one" changes:@{@"host": @"edited"}];
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([self favoritesByName:a][@"one"][@"host"], @"edited");
	XCTAssertEqualObjects([self favoritesByName:b][@"one"][@"host"], @"edited");

	// Other order: b edits "two" and syncs first, then a deletes it → a gets it back.
	[self edit:b favorite:@"two" changes:@{@"host": @"edited2"}];
	[self sync:b];
	[self edit:a favorite:@"two" changes:nil];
	[self sync:a];
	[self sync:b];
	XCTAssertEqualObjects([self favoritesByName:a][@"two"][@"host"], @"edited2");
	XCTAssertEqualObjects([self favoritesByName:b][@"two"][@"host"], @"edited2");

	// A plain delete still propagates.
	[self edit:a favorite:@"three" changes:nil];
	[self sync:a];
	[self sync:b];
	XCTAssertNil([self favoritesByName:b][@"three"]);
	XCTAssertEqual([self favoriteCount:b], 4u);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 4u);
}

- (void)testConflictRetriesAndConverges
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	// c is a: same server, but its transport makes b push first when a sends its first connection PUT → a gets a 409.
	SPSyncTransport inner = [_server transport];
	__block BOOL injected = NO;
	NSMutableArray *statuses = [NSMutableArray array];
	__block SPEngineTestMac *bRef = b;
	SPSyncTransport hooked = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		if (!injected && [request.HTTPMethod isEqualToString:@"PUT"] && [request.URL.path hasPrefix:@"/v1/items/"]) {
			NSDictionary *body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:NULL];
			if ([body[@"kind"] isEqual:@"connection"]) {
				injected = YES;
				NSError *e = nil;
				XCTAssertTrue([bRef.engine syncOnce:&e], @"%@", e);
			}
		}
		inner(request, ^(NSHTTPURLResponse *r, NSData *d, NSError *e) {
			@synchronized (statuses) { [statuses addObject:[NSString stringWithFormat:@"%@ %@ %ld", request.HTTPMethod, request.URL.path, (long)r.statusCode]]; }
			completion(r, d, e);
		});
	};
	// a's engine with the hooked transport, sharing a's state and store.
	SPSyncAPI *hookedAPI = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:hooked];
	hookedAPI.accessToken = a.api.accessToken; hookedAPI.refreshToken = a.api.refreshToken;
	SPSyncEngine *hookedEngine = [[SPSyncEngine alloc] initWithAPI:hookedAPI state:a.state vaultKey:_vaultKey localStore:a.store
	                                                       backups:[[SPSyncBackups alloc] initWithDirectory:a.backupsDir] delegate:a.delegate];
	hookedEngine.clock = a.engine.clock;

	[self edit:a favorite:@"one" changes:@{@"host": @"a-host"}];
	[self edit:b favorite:@"one" changes:@{@"user": @"b-user"}];
	__block BOOL ok = NO; __block NSError *err = nil;
	[self onBackground:^{ NSError *e = nil; ok = [hookedEngine syncOnce:&e]; err = e; }];
	XCTAssertTrue(ok, @"%@", err);
	XCTAssertTrue(injected);
	BOOL saw409 = NO;
	for (NSString *s in statuses) if ([s hasPrefix:@"PUT"] && [s hasSuffix:@" 409"]) saw409 = YES;
	XCTAssertTrue(saw409, @"%@", statuses);

	[self sync:b];
	for (SPEngineTestMac *m in @[a, b]) {
		NSDictionary *one = [self favoritesByName:m][@"one"];
		XCTAssertEqualObjects(one[@"host"], @"a-host");
		XCTAssertEqualObjects(one[@"user"], @"b-user");
	}
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 1u);
}

- (NSArray *)twentyFavorites
{
	NSMutableArray *favs = [NSMutableArray array];
	for (NSInteger i = 0; i < 20; i++) [favs addObject:Fav(100 + i, [NSString stringWithFormat:@"fav%02ld", (long)i], @"h")];
	return favs;
}

- (void)testLargeDeletionAsksAndDeclineKeepsEverything
{
	SPEngineTestMac *a = [self macWithSection:Section([self twentyFavorites])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqual([self favoriteCount:b], 20u);

	NSMutableArray *kept = [[self twentyFavorites] mutableCopy];
	[kept removeObjectsInRange:NSMakeRange(0, 12)];
	a.store.section = Section(kept);
	[self sync:a]; // a's own question (removing 12 of 20 from the account) is answered Remove
	XCTAssertEqual(a.delegate.removalAsks, 1);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 8u);

	// "Keep Them": nothing is removed here, and the pass completes by putting them back in the account
	b.delegate.allowDeletes = NO;
	NSUInteger start = _server.requestLog.count;
	NSError *e = nil;
	XCTAssertTrue([self sync:b error:&e], @"a declined deletion doesn't stop the pass: %@", e);
	XCTAssertEqual(b.delegate.deleteAsks, 1);
	XCTAssertEqual(b.delegate.askedNames.count, 12u);
	XCTAssertEqual(b.delegate.askedTotal, 20u);
	XCTAssertTrue([b.delegate.askedNames containsObject:@"fav00"]);
	XCTAssertTrue(b.delegate.calledOnMain);
	XCTAssertEqual([self favoriteCount:b], 20u);
	NSArray *log = [self logSince:start];
	XCTAssertEqual(CountPrefix(log, @"DELETE"), 0u, @"%@", log);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 20u, @"the kept favorites are live in the account again");

	// The next pass doesn't ask again, and the other Mac gets them back
	[self sync:b];
	XCTAssertEqual(b.delegate.deleteAsks, 1);
	[self sync:a];
	XCTAssertEqual([self favoriteCount:a], 20u);
	XCTAssertNotNil([self favoritesByName:a][@"fav00"]);
	XCTAssertEqual(a.delegate.deleteAsks, 0, @"coming back is no deletion");
}

/// A device that puts the deletion question off (an iPad that couldn't show it): the pass stops with
/// SPSyncErrorDeletionDeferred before anything is applied or sent; the favorites stay here and stay deleted in the
/// account; the next pass asks again, and Remove then removes them. (The Mac's delegate has no Defer: it is unchanged.)
- (void)testDeferredDeletionWritesNothingAndAsksAgain
{
	SPEngineTestMac *a = [self macWithSection:Section([self twentyFavorites])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	SPEngineTestDeferringDelegate *deferring = [[SPEngineTestDeferringDelegate alloc] init];
	b.delegate = deferring;
	b.engine.delegate = deferring;
	[self sync:b];
	XCTAssertEqual([self favoriteCount:b], 20u);

	NSMutableArray *kept = [[self twentyFavorites] mutableCopy];
	[kept removeObjectsInRange:NSMakeRange(0, 12)];
	a.store.section = Section(kept);
	[self sync:a];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 8u);

	// Put off twice: nothing applied here, nothing sent
	deferring.deletionAnswers = [@[@(SPSyncDeletionAnswerDefer), @(SPSyncDeletionAnswerDefer)] mutableCopy];
	NSInteger applies = b.store.applyCount;
	for (NSInteger pass = 1; pass <= 2; pass++) {
		NSUInteger start = _server.requestLog.count;
		NSError *e = nil;
		XCTAssertFalse([self sync:b error:&e], @"pass %ld", (long)pass);
		XCTAssertEqualObjects(e.domain, SPSyncErrorDomain);
		XCTAssertEqual(e.code, SPSyncErrorDeletionDeferred);
		XCTAssertEqualObjects(e.localizedDescription, @"Waiting for your answer");
		XCTAssertEqual(deferring.deleteAsks, pass, @"asked again on every pass");
		XCTAssertEqual(deferring.askedNames.count, 12u);
		XCTAssertTrue(deferring.calledOnMain);
		XCTAssertEqual(b.store.applyCount, applies, @"nothing applied here");
		XCTAssertEqual([self favoriteCount:b], 20u);
		NSArray *log = [self logSince:start];
		XCTAssertEqual(CountPrefix(log, @"PUT"), 0u, @"%@", log);
		XCTAssertEqual(CountPrefix(log, @"DELETE"), 0u, @"%@", log);
		XCTAssertEqual(CountPrefix(log, @"POST"), 0u, @"%@", log);
		XCTAssertEqual([self liveItemsOfKind:@"connection"], 8u, @"the account still lacks them");
	}

	// Answered Remove on the next pass: removed here, the account unchanged
	deferring.deletionAnswers = [@[@(SPSyncDeletionAnswerRemove)] mutableCopy];
	[self sync:b];
	XCTAssertEqual(deferring.deleteAsks, 3);
	XCTAssertEqual([self favoriteCount:b], 8u);
	XCTAssertNil([self favoritesByName:b][@"fav00"]);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 8u);
	[self sync:b];
	XCTAssertEqual(deferring.deleteAsks, 3, @"not asked again");
}

- (void)testOutgoingMassDeletionAsksAndRestoreBringsThemBack
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Folder(@"Work", [self twentyFavorites])])];
	[self sync:a];
	NSDictionary *layoutBefore = [self serverPayload:SPSyncLayoutItemID];

	NSMutableArray *kept = [[self twentyFavorites] mutableCopy];
	[kept removeObjectsInRange:NSMakeRange(0, 12)];
	a.store.section = Section(@[Folder(@"Work", kept)]);
	a.delegate.allowRemovals = NO; // "Restore Them"
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	XCTAssertEqual(a.delegate.removalAsks, 1);
	XCTAssertEqual(a.delegate.askedRemovalNames.count, 12u);
	XCTAssertEqual(a.delegate.askedRemovalTotal, 20u);
	XCTAssertTrue([a.delegate.askedRemovalNames containsObject:@"fav00"]);
	XCTAssertTrue(a.delegate.calledOnMain);
	NSArray *log = [self logSince:start];
	XCTAssertEqual(CountPrefix(log, @"DELETE"), 0u, @"%@", log);
	XCTAssertEqual(CountPrefix(log, @"PUT"), 0u, @"restored from the account: nothing to push: %@", log);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 20u);
	XCTAssertEqual([self favoriteCount:a], 20u, @"re-created here");
	XCTAssertEqual([a.store.section[@"Children"] count], 1u, @"back in their folder");
	XCTAssertEqual([a.store.section[@"Children"][0][@"Children"] count], 20u);
	XCTAssertEqualObjects([self serverPayload:SPSyncLayoutItemID], layoutBefore);

	// Answering Remove deletes them from the account
	a.store.section = Section(@[Folder(@"Work", kept)]);
	a.delegate.allowRemovals = YES;
	[self sync:a];
	XCTAssertEqual(a.delegate.removalAsks, 2);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 8u);
	XCTAssertEqual([self favoriteCount:a], 8u);
}

- (void)testEmptyLocalSectionAsksBeforeAnyDelete
{
	SPEngineTestMac *a = [self macWithSection:Section([self fiveFavorites])];
	[self sync:a];
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 5u);

	// Favorites.plist gone (or emptied): every favorite would be deleted from the account
	a.store.section = nil;
	a.delegate.allowRemovals = NO;
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	XCTAssertEqual(a.delegate.removalAsks, 1);
	XCTAssertEqual(a.delegate.askedRemovalNames.count, 5u);
	XCTAssertEqual(CountPrefix([self logSince:start], @"DELETE"), 0u);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 5u);
	XCTAssertEqual([self favoriteCount:a], 5u, @"restored from the account");

	// An emptied section (the file there, no favorites in it) on another Mac: the same question
	SPEngineTestMac *c = [self macWithSection:nil];
	[self sync:c];
	XCTAssertEqual([self favoriteCount:c], 5u);
	c.store.section = Section(@[]);
	c.delegate.allowRemovals = NO;
	[self sync:c];
	XCTAssertEqual(c.delegate.removalAsks, 1);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 5u);
}

- (NSArray *)backupFiles:(SPEngineTestMac *)mac
{
	NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:mac.backupsDir.path error:NULL] ?: @[];
	return [names filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'Favorites-'"]];
}

- (void)testBackupWrittenBeforeRemoval
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2"), Fav(3, @"three", @"h3"), Fav(4, @"four", @"h4"), Fav(5, @"five", @"h5")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqual([self backupFiles:b].count, 0u); // only additions so far: nothing destructive

	[self edit:a favorite:@"three" changes:nil];
	[self sync:a];

	__block NSArray *backupsAtApply = nil;
	__block NSDictionary *backedUp = nil;
	__weak SPSyncEngineTests *weakSelf = self;
	b.store.onApply = ^(SPEngineTestStore *store, NSDictionary *newSection) {
		backupsAtApply = [weakSelf backupFiles:b];
		if (backupsAtApply.count) backedUp = [NSDictionary dictionaryWithContentsOfURL:[b.backupsDir URLByAppendingPathComponent:backupsAtApply.lastObject]];
	};
	[self sync:b];
	XCTAssertEqual(backupsAtApply.count, 1u);
	XCTAssertEqual([backedUp[@"Favorites Root"][@"Children"] count], 5u); // the file as it was, with "three"
	XCTAssertEqual([self favoriteCount:b], 4u);
	XCTAssertEqual(b.delegate.askedNames.count, 0u); // 1 of 5 is under both thresholds
}

- (void)testFirstSyncMatchesLookalikesInsteadOfDuplicating
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"prod", @"db.example"), Fav(2, @"stage", @"stage.example")])];
	[self sync:a];

	NSMutableDictionary *lookalike = [Fav(77, @"prod", @"db.example") mutableCopy];
	lookalike[@"database"] = @"localdb";
	SPEngineTestMac *b = [self macWithSection:Section(@[lookalike, Fav(78, @"local-only", @"localhost")])];
	b.delegate.choice = SPSyncFirstSyncChoiceMerge;
	[self sync:b];
	XCTAssertEqual(b.delegate.firstSyncAsks, 1);
	XCTAssertEqual(b.delegate.askedLocalCount, 2u);
	XCTAssertEqual(b.delegate.askedAccountCount, 2u);

	NSDictionary *byName = [self favoritesByName:b];
	XCTAssertEqual(byName.count, 3u);
	XCTAssertEqualObjects(byName[@"prod"][@"id"], @77); // the local favorite kept its identity
	XCTAssertEqualObjects(byName[@"prod"][@"database"], @"localdb");
	XCTAssertNotNil(byName[@"stage"]);
	XCTAssertNotNil(byName[@"local-only"]);
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 3u);

	[self sync:a];
	XCTAssertEqual([self favoritesByName:a].count, 3u);
	XCTAssertEqualObjects([self favoritesByName:a][@"prod"][@"database"], @"localdb");

	// Later passes don't ask again.
	[self sync:b];
	XCTAssertEqual(b.delegate.firstSyncAsks, 1);
}

- (void)testFirstSyncUseAccountReplacesLocal
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"prod", @"db.example"), Fav(2, @"stage", @"stage.example")])];
	[self sync:a];

	NSMutableDictionary *lookalike = [Fav(77, @"prod", @"db.example") mutableCopy];
	lookalike[@"database"] = @"localdb";
	SPEngineTestMac *b = [self macWithSection:Section(@[lookalike, Fav(78, @"local-only", @"localhost"), Fav(79, @"local-two", @"localhost")])];
	b.delegate.choice = SPSyncFirstSyncChoiceUseAccount;
	[self sync:b];
	XCTAssertEqual(b.delegate.firstSyncAsks, 1);
	XCTAssertEqual(b.delegate.askedNames.count, 0u); // the person chose it: no deletion question

	NSDictionary *byName = [self favoritesByName:b];
	XCTAssertEqual(byName.count, 2u);
	XCTAssertNotNil(byName[@"prod"]);
	XCTAssertNotNil(byName[@"stage"]);
	XCTAssertNil(byName[@"local-only"]);
	XCTAssertNil(byName[@"prod"][@"database"]); // the account's version
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 2u);
	XCTAssertEqual([self backupFiles:b].count, 1u);

	// Cancel changes nothing at all.
	SPEngineTestMac *c = [self macWithSection:Section(@[Fav(90, @"c-only", @"c")])];
	c.delegate.choice = SPSyncFirstSyncChoiceCancel;
	NSUInteger start = _server.requestLog.count;
	NSError *e = nil;
	XCTAssertFalse([self sync:c error:&e]);
	XCTAssertEqual(e.code, SPSyncErrorCancelled);
	XCTAssertEqual([self favoriteCount:c], 1u);
	XCTAssertEqual(CountPrefix([self logSince:start], @"PUT"), 0u);
	XCTAssertFalse(c.state.firstSyncDone);
}

- (void)testVaultResetStopsAndKeepsLocal
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2")])];
	[self sync:a];
	[_server resetVault];
	[self edit:a favorite:@"one" changes:@{@"host": @"after-reset"}];
	NSDictionary *before = a.store.section;
	NSInteger applies = a.store.applyCount;

	NSError *e = nil;
	XCTAssertFalse([self sync:a error:&e]);
	XCTAssertEqualObjects(e.userInfo[SPSyncServerErrorKey], @"vault-reset");
	XCTAssertNotNil(a.state.lastError);
	XCTAssertEqualObjects(a.store.section, before);
	XCTAssertEqual(a.store.applyCount, applies);
	XCTAssertEqual(_server.itemsByID.count, 0u);
	XCTAssertEqual([self backupFiles:a].count, 0u);
}

- (void)testResyncRequiredPullsFromZero
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];
	[self edit:a favorite:@"one" changes:@{@"host": @"new"}];
	[self sync:a];
	XCTAssertGreaterThan(b.state.accountVersion, 0);

	[_server failNextRequestWithStatus:410 error:@"resync-required" message:@"Pull again from zero."];
	NSUInteger start = _server.requests.count;
	[self sync:b];
	NSArray *requests = [_server.requests subarrayWithRange:NSMakeRange(start, _server.requests.count - start)];
	XCTAssertGreaterThanOrEqual(requests.count, 2u);
	XCTAssertTrue([[requests[0] URL].query containsString:@"since="] && ![[requests[0] URL].query containsString:@"since=0&"]);
	XCTAssertTrue([[requests[1] URL].query containsString:@"since=0&"], @"%@", [requests[1] URL]);
	NSArray *log = [self logSince:_server.requestLog.count - (requests.count)];
	XCTAssertEqual(CountPrefix(log, @"PUT"), 0u, @"bases kept: nothing to push %@", log);
	XCTAssertEqual([self favoritesByName:b].count, 2u);
	XCTAssertEqualObjects([self favoritesByName:b][@"one"][@"host"], @"new");
	XCTAssertEqual(b.state.accountVersion, _server.accountVersion);
}

- (void)testUndecryptableItemIsSkippedNotDeleted
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	// "one"'s item is replaced by something sealed with another key, and a new unreadable item appears.
	NSString *oneID = b.state.itemIDByLocalKey[[SPSyncPayloads localKeyForFavorite:[self favoritesByName:b][@"one"]]];
	XCTAssertNotNil(oneID);
	NSData *otherKey = [SPSyncCrypto newVaultKey];
	NSData *junk = [NSJSONSerialization dataWithJSONObject:@{@"schema": @1, @"fields": @{@"name": @"x"}} options:0 error:NULL];
	[self onBackground:^{
		NSError *e = nil;
		long long v = [self->_server.itemsByID[oneID][@"version"] longLongValue];
		XCTAssertNotNil([a.api putItemWithID:oneID kind:@"connection" ciphertext:[SPSyncCrypto encryptPayload:junk vaultKey:otherKey itemID:oneID kind:@"connection"] ifMatch:v error:&e], @"%@", e);
		NSString *newID = [[[NSUUID UUID] UUIDString] lowercaseString];
		XCTAssertNotNil([a.api putItemWithID:newID kind:@"connection" ciphertext:[SPSyncCrypto encryptPayload:junk vaultKey:otherKey itemID:newID kind:@"connection"] ifMatch:0 error:&e], @"%@", e);
	}];
	[self edit:b favorite:@"two" changes:@{@"host": @"b-edit"}];

	NSUInteger start = _server.requestLog.count;
	[self sync:b];
	NSArray *log = [self logSince:start];
	XCTAssertEqual(CountPrefix(log, @"DELETE"), 0u, @"%@", log);
	XCTAssertEqual(CountPrefix(log, [@"PUT /v1/items/" stringByAppendingString:oneID]), 0u, @"%@", log);
	XCTAssertNotNil(b.state.lastError);
	NSDictionary *byName = [self favoritesByName:b];
	XCTAssertEqual(byName.count, 2u);
	XCTAssertEqualObjects(byName[@"one"][@"host"], @"h1");
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 3u);

	// The rest still synced.
	[self sync:a];
	XCTAssertEqualObjects([self favoritesByName:a][@"two"][@"host"], @"b-edit");
	// And the unreadable items are pulled again next time (not skipped for good).
	XCTAssertLessThan(b.state.accountVersion, _server.accountVersion);
}

- (void)testLocalEditDuringApplyIsMergedAgain
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2")])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	[self edit:a favorite:@"one" changes:@{@"host": @"from-a"}];
	[self sync:a];

	__block BOOL edited = NO;
	__weak SPSyncEngineTests *weakSelf = self;
	b.store.onApply = ^(SPEngineTestStore *store, NSDictionary *newSection) {
		if (edited) return;
		edited = YES; // the person edits while the pass is applying: the apply is refused
		store.section = [weakSelf editFavoriteNamed:@"one" in:store.section with:@{@"user": @"typed-on-b"}];
	};
	NSInteger applies = b.store.applyCount;
	[self sync:b];
	XCTAssertTrue(edited);
	XCTAssertGreaterThanOrEqual(b.store.applyCount - applies, 2);
	NSDictionary *one = [self favoritesByName:b][@"one"];
	XCTAssertEqualObjects(one[@"host"], @"from-a");
	XCTAssertEqualObjects(one[@"user"], @"typed-on-b");

	[self sync:a];
	XCTAssertEqualObjects([self favoritesByName:a][@"one"][@"user"], @"typed-on-b");
	XCTAssertEqualObjects([self favoritesByName:a][@"one"][@"host"], @"from-a");
}

#pragma mark - Fix round 1

- (void)testDeleteLandingDuringPushKeepsEdit
{
	SPEngineTestMac *a = [self macWithSection:Section([self fiveFavorites])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];
	NSString *oneID = [self itemIDOf:@"one" on:a];

	// a edits "one"; while a PUTs it, b deletes it and syncs (tombstone) → a's PUT gets a 409 carrying the tombstone.
	__block BOOL injected = NO;
	__weak SPSyncEngineTests *weakSelf = self;
	NSMutableArray *statuses = [NSMutableArray array];
	SPSyncEngine *hooked = [self hookedEngineFor:a before:^BOOL(NSURLRequest *request) {
		if (!injected && IsItemPut(request, oneID)) {
			injected = YES;
			[weakSelf edit:b favorite:@"one" changes:nil];
			NSError *e = nil;
			XCTAssertTrue([b.engine syncOnce:&e], @"%@", e);
		}
		return YES;
	} statuses:statuses];
	[self edit:a favorite:@"one" changes:@{@"host": @"a-edit"}];
	NSError *e = nil;
	XCTAssertTrue([self runEngine:hooked error:&e], @"%@", e);
	XCTAssertTrue(injected);
	NSString *conflict = [NSString stringWithFormat:@"PUT /v1/items/%@ 409", oneID];
	XCTAssertTrue([statuses containsObject:conflict], @"%@", statuses);

	XCTAssertEqualObjects([self favoritesByName:a][@"one"][@"host"], @"a-edit"); // edit wins over delete
	[self sync:b];
	XCTAssertEqualObjects([self favoritesByName:b][@"one"][@"host"], @"a-edit");
	XCTAssertEqual([self liveItemsOfKind:@"connection"], 5u);
}

- (void)testFailedPushDoesNotRevertRemoteEdit
{
	SPEngineTestMac *a = [self macWithSection:Section([self fiveFavorites])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];
	NSString *oneID = [self itemIDOf:@"one" on:a];

	// b changes host; a changes user on the same favorite, so a's pass applies b's host and then PUTs — which fails.
	[self edit:b favorite:@"one" changes:@{@"host": @"b-first"}];
	[self sync:b];
	[self edit:a favorite:@"one" changes:@{@"user": @"a-user"}];
	SPSyncEngine *failing = [self hookedEngineFor:a before:^BOOL(NSURLRequest *request) { return !IsItemPut(request, oneID); } statuses:nil];
	XCTAssertFalse([self runEngine:failing error:NULL]);
	XCTAssertEqualObjects([self favoritesByName:a][@"one"][@"host"], @"b-first"); // applied before the push failed

	// b edits host again (its time is older than a's next "now"); a's next pass must take it, not revert to b-first.
	[self edit:b favorite:@"one" changes:@{@"host": @"b-second"}];
	[self sync:b];
	[self sync:a];
	[self sync:b];
	for (SPEngineTestMac *m in @[a, b]) {
		NSDictionary *one = [self favoritesByName:m][@"one"];
		XCTAssertEqualObjects(one[@"host"], @"b-second");
		XCTAssertEqualObjects(one[@"user"], @"a-user");
	}
}

- (void)testSecretsTravelOnlyWhileSyncPasswordsIsOn
{
	SPEngineTestMac *a = [self macWithSection:Section(@[Fav(1, @"one", @"h1"), Fav(2, @"two", @"h2")])];
	a.store.secretsByKey = [@{@"mysql:1": @{@"dbPassword": @"pw1", @"sshPassword": @"ssh1"}} mutableCopy];
	a.state.syncPasswords = YES;
	[self sync:a];
	NSString *oneID = [self itemIDOf:@"one" on:a];
	NSDictionary *payload = [self serverPayload:oneID];
	XCTAssertEqualObjects(payload[@"dbPassword"], @"pw1");
	XCTAssertEqualObjects(payload[@"sshPassword"], @"ssh1");
	XCTAssertEqualObjects(payload[@"keyFile"], [NSNull null]);
	XCTAssertNotNil(payload[@"fieldTimes"][@"dbPassword"]);
	XCTAssertEqualObjects([self serverPayload:@"00000000-0000-4000-8000-000000000001"][@"syncPasswords"], @YES);

	// A second pass is quiet (keyFile null is stable, no re-push).
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	XCTAssertEqual(CountPrefix([self logSince:start], @"PUT"), 0u, @"%@", [self logSince:start]);

	SPEngineTestMac *b = [self macWithSection:nil];
	b.store.secretsByKey = [NSMutableDictionary dictionary];
	[self sync:b];
	XCTAssertTrue(b.state.syncPasswords); // the account's setting
	NSString *bKey = [SPSyncPayloads localKeyForFavorite:[self favoritesByName:b][@"one"]];
	XCTAssertEqualObjects(b.store.secretsByKey[bKey][@"dbPassword"], @"pw1");
	XCTAssertEqualObjects(b.store.secretsByKey[bKey][@"sshPassword"], @"ssh1");

	// A password changed on b arrives on a.
	NSMutableDictionary *changed = [b.store.secretsByKey[bKey] mutableCopy];
	changed[@"dbPassword"] = @"pw2";
	b.store.secretsByKey[bKey] = changed;
	[self sync:b];
	XCTAssertEqualObjects([self serverPayload:oneID][@"dbPassword"], @"pw2");
	[self sync:a];
	XCTAssertEqualObjects(a.store.secretsByKey[@"mysql:1"][@"dbPassword"], @"pw2");
	XCTAssertEqualObjects(a.store.secretsByKey[@"mysql:1"][@"sshPassword"], @"ssh1");

	// Turning it off strips secrets (and their times) from what is pushed, and the other Mac follows the setting.
	a.state.syncPasswords = NO;
	[self sync:a];
	XCTAssertEqualObjects([self serverPayload:@"00000000-0000-4000-8000-000000000001"][@"syncPasswords"], @NO);
	for (NSString *itemID in @[oneID, [self itemIDOf:@"two" on:a]]) {
		NSDictionary *p = [self serverPayload:itemID];
		XCTAssertNotNil(p);
		for (NSString *k in @[@"dbPassword", @"sshPassword", @"keyFile"]) {
			// keyFile stays, as null: every connection payload carries it (Android requires it)
			if ([k isEqual:@"keyFile"]) XCTAssertEqualObjects(p[k], [NSNull null], @"%@", p);
			else XCTAssertNil(p[k], @"%@ still in %@", k, p);
			XCTAssertNil(p[@"fieldTimes"][k], @"%@ time still in %@", k, p);
		}
	}
	[self sync:b];
	XCTAssertFalse(b.state.syncPasswords);
	// Edits after that carry no secrets.
	[self edit:b favorite:@"two" changes:@{@"host": @"later"}];
	[self sync:b];
	XCTAssertNil([self serverPayload:[self itemIDOf:@"two" on:a]][@"dbPassword"]);
	XCTAssertEqualObjects([self serverPayload:[self itemIDOf:@"two" on:a]][@"fields"][@"host"], @"later");
}

- (void)testEngineErrorCodesDontCollideWithHTTPStatuses
{
	NSArray *codes = @[@(SPSyncErrorCancelled), @(SPSyncErrorDeletionDeclined), @(SPSyncErrorLocalKeptChanging),
	                   @(SPSyncErrorBackupFailed), @(SPSyncErrorConflictsPersist), @(SPSyncErrorBadPayload)];
	for (NSNumber *c in codes) {
		XCTAssertGreaterThanOrEqual(c.integerValue, 1000); // HTTP statuses are 100–599, crypto codes 100–101
	}
	XCTAssertEqual([NSSet setWithArray:codes].count, codes.count);
}

- (void)testRemovalFoundInConflictRoundIsAskedAgain
{
	SPEngineTestMac *a = [self macWithSection:Section([self twentyFavorites])];
	[self sync:a];
	SPEngineTestMac *b = [self macWithSection:nil];
	[self sync:b];

	// a deletes fav00..fav11 (12 of 20).
	NSString *xID = [self itemIDOf:@"fav19" on:a];
	NSMutableArray *kept = [[self twentyFavorites] mutableCopy];
	[kept removeObjectsInRange:NSMakeRange(0, 12)];
	a.store.section = Section(kept);
	[self sync:a];

	// fav19 is rewritten by another client without fieldTimes, so b re-PUTs it (adding times) without a local edit.
	NSMutableDictionary *raw = [[self serverPayload:xID] mutableCopy];
	raw[@"fieldTimes"] = @{};
	[self onBackground:^{
		NSError *e = nil;
		NSData *json = [NSJSONSerialization dataWithJSONObject:raw options:0 error:NULL];
		long long v = [self->_server.itemsByID[xID][@"version"] longLongValue];
		XCTAssertNotNil([a.api putItemWithID:xID kind:@"connection" ciphertext:[SPSyncCrypto encryptPayload:json vaultKey:self->_vaultKey itemID:xID kind:@"connection"] ifMatch:v error:&e], @"%@", e);
	}];

	// While b PUTs fav19, it is deleted elsewhere → 409 with a tombstone → a 13th removal the person never saw.
	__block BOOL injected = NO;
	SPSyncEngine *hooked = [self hookedEngineFor:b before:^BOOL(NSURLRequest *request) {
		if (!injected && IsItemPut(request, xID)) {
			injected = YES;
			NSError *e = nil;
			long long v = [self->_server.itemsByID[xID][@"version"] longLongValue];
			XCTAssertNotNil([a.api deleteItemWithID:xID ifMatch:v error:&e], @"%@", e);
		}
		return YES;
	} statuses:nil];
	b.delegate.deleteAnswers = [@[@YES, @NO] mutableCopy];
	NSError *e = nil;
	BOOL ok = [self runEngine:hooked error:&e];
	XCTAssertTrue(injected);
	XCTAssertEqual(b.delegate.deleteAsks, 2);
	XCTAssertEqualObjects(b.delegate.askedNames, @[@"fav19"]);
	XCTAssertTrue(ok, @"Keep Them completes the pass: %@", e);
	XCTAssertNotNil([self favoritesByName:b][@"fav19"]); // declined: kept
	XCTAssertEqual([self favoriteCount:b], 8u);
	XCTAssertNotNil([self serverPayload:xID], @"kept: put back in the account");
}

#pragma mark Interop with Sequel Plus for Android

/// Every connection payload carries production (from fields.production) and keyFile (null without a synced key file),
/// also while passwords don't sync: Android reads both.
- (void)testConnectionPayloadsCarryProductionAndKeyFile
{
	NSMutableDictionary *prod = [Fav(1, @"Prod", @"prod.example.com") mutableCopy];
	prod[@"production"] = @YES;
	SPEngineTestMac *mac = [self macWithSection:Section(@[prod, Fav(2, @"Dev", @"dev.example.com")])];
	[self sync:mac];

	NSDictionary *p = [self serverPayload:[self itemIDOf:@"Prod" on:mac]];
	NSDictionary *d = [self serverPayload:[self itemIDOf:@"Dev" on:mac]];
	XCTAssertEqualObjects(p[@"production"], @YES);
	XCTAssertEqualObjects(d[@"production"], @NO);
	// JSON true/false, not 1/0 (@YES equals @1, so check the type): Android reads only a boolean literal as a boolean
	XCTAssertEqual(CFGetTypeID((__bridge CFTypeRef)p[@"production"]), CFBooleanGetTypeID());
	XCTAssertEqual(CFGetTypeID((__bridge CFTypeRef)d[@"production"]), CFBooleanGetTypeID());
	XCTAssertEqualObjects(p[@"keyFile"], [NSNull null]);
	XCTAssertEqualObjects(d[@"keyFile"], [NSNull null]);
	XCTAssertNil(p[@"dbPassword"], @"passwords stay out while they don't sync");
}

static NSDictionary *FolderExpanded(NSString *name, BOOL expanded, NSArray *children)
{
	return @{@"Name": name, @"IsExpanded": @(expanded), @"Children": children};
}

- (NSDictionary *)expansionSection
{
	return Section(@[
		FolderExpanded(@"Work", YES, @[FolderExpanded(@"Sub", YES, @[Fav(1, @"A", @"a.example.com")])]),
		FolderExpanded(@"Old", NO, @[Fav(2, @"B", @"b.example.com")]),
	]);
}

static NSDictionary *FolderNamed(NSArray *children, NSString *name)
{
	for (NSDictionary *n in children) if ([n[@"Name"] isEqual:name]) return n;
	return nil;
}

/// The layout lists its expanded folders' paths (names joined by "/") in its top-level "expanded", the one place
/// Android keeps (its tree has no per-folder flag).
- (void)testLayoutListsExpandedFolderPaths
{
	SPEngineTestMac *mac = [self macWithSection:[self expansionSection]];
	[self sync:mac];
	NSDictionary *layout = [self serverPayload:@"00000000-0000-4000-8000-000000000002"];
	XCTAssertEqualObjects(layout[@"expanded"], (@[@"Work", @"Work/Sub"]));
}

/// A layout written by Android (folders without "expanded", the top-level list kept) keeps the folders' expansion.
- (void)testAndroidLayoutKeepsFolderExpansion
{
	SPEngineTestMac *a = [self macWithSection:[self expansionSection]];
	[self sync:a];
	NSString *layoutID = @"00000000-0000-4000-8000-000000000002";
	NSDictionary *layout = [self serverPayload:layoutID];
	__block NSArray *(^strip)(NSArray *) = nil;
	NSArray *(^stripRef)(NSArray *) = strip = ^NSArray *(NSArray *tree) {
		NSMutableArray *out = [NSMutableArray array];
		for (NSDictionary *n in tree) {
			if (n[@"connection"]) [out addObject:@{@"connection": n[@"connection"]}];
			else [out addObject:@{@"name": n[@"name"], @"children": strip(n[@"children"])}];
		}
		return out;
	};
	NSDictionary *android = @{@"schema": @1, @"tree": stripRef(layout[@"tree"]), @"expanded": layout[@"expanded"]};
	NSData *json = [NSJSONSerialization dataWithJSONObject:android options:0 error:NULL];
	NSString *sealed = [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:layoutID kind:@"layout"];
	long long version = [_server.itemsByID[layoutID][@"version"] longLongValue];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([a.api putItemWithID:layoutID kind:@"layout" ciphertext:sealed ifMatch:version error:&e], @"%@", e);
	}];
	strip = nil;

	SPEngineTestMac *b = [self macWithSection:Section(@[])];
	[self sync:b];
	[self sync:a];
	for (SPEngineTestMac *mac in @[a, b]) {
		NSDictionary *work = FolderNamed(mac.store.section[@"Children"], @"Work");
		XCTAssertEqualObjects(work[@"IsExpanded"], @YES);
		XCTAssertEqualObjects(FolderNamed(work[@"Children"], @"Sub")[@"IsExpanded"], @YES);
		XCTAssertEqualObjects(FolderNamed(mac.store.section[@"Children"], @"Old")[@"IsExpanded"], @NO);
	}
}

@end
