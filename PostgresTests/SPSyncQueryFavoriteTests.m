//
//  SPSyncQueryFavoriteTests.m
//  Query favorites <-> queryfavorite items ({schema, engine, name, query, order, editedAt}), one item per favorite,
//  while the account's settings.syncQueryFavorites is on. Only memory and temp folders: each "Mac" has its own lists.
//

#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncEngine.h"
#import "../Source/Sync/SPSyncAPI.h"
#import "../Source/Sync/SPSyncCrypto.h"
#import "../Source/Sync/SPSyncState.h"
#import "SPSyncFakeServer.h"

/// No favorites (connections); query favorites per engine in memory. An engine set to nil can't be read.
@interface SPQueryFavoritesLocalStore : NSObject <SPSyncLocalStore>
@property (nonatomic, strong) NSURL *fileURL;
@property (atomic, strong) NSMutableDictionary<NSString *, id> *lists; // engine → NSArray, or NSNull (unreadable)
@property (atomic) NSInteger writes;
@end
@implementation SPQueryFavoritesLocalStore
- (NSDictionary *)favoritesSection { return nil; }
- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection { return YES; }
- (NSURL *)favoritesFileURL { return _fileURL; }
- (NSArray *)queryFavoritesForEngine:(NSString *)engine
{
	@synchronized (self) {
		id list = _lists[engine];
		return [list isKindOfClass:[NSArray class]] ? [list copy] : (list ? nil : @[]);
	}
}
- (BOOL)applyQueryFavorites:(NSArray *)favorites forEngine:(NSString *)engine ifUnchangedSince:(NSArray *)readFavorites
{
	@synchronized (self) {
		NSArray *current = [self queryFavoritesForEngine:engine];
		if (!current || ![current isEqualToArray:readFavorites ?: @[]]) return NO;
		_lists[engine] = [favorites copy];
		_writes++;
		return YES;
	}
}
@end

@interface SPQueryFavoritesMac : NSObject
@property (nonatomic, strong) SPSyncState *state;
@property (nonatomic, strong) SPQueryFavoritesLocalStore *store;
@property (nonatomic, strong) SPSyncEngine *engine;
@property (nonatomic, strong) NSURL *backupsDir;
@end
@implementation SPQueryFavoritesMac
@end

@interface SPSyncQueryFavoriteTests : XCTestCase
@end

@implementation SPSyncQueryFavoriteTests
{
	NSURL *_root;
	SPSyncFakeServer *_server;
	NSData *_vaultKey;
	NSInteger _macs;
	long long _clock;
}

- (void)setUp
{
	_root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"SPSyncQueryFavoriteTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:_root withIntermediateDirectories:YES attributes:nil error:NULL];
	_clock = 1700000000000;
	_server = [[SPSyncFakeServer alloc] init];
	[_server inviteEmail:@"a@b.c" code:@"CODE"];
	_vaultKey = [SPSyncCrypto newVaultKey];
	[self onBackground:^{
		SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[self->_server transport]];
		NSError *e = nil;
		NSDictionary *kdf = @{@"alg": @"pbkdf2-sha256", @"iterations": @600000};
		XCTAssertNotNil([api createAccountWithEmail:@"a@b.c" invitationCode:@"CODE" authKey:@"AK" kdf:kdf wrappedVaultKey:@"v1.x.y" error:&e], @"%@", e);
	}];
}

- (void)tearDown { [[NSFileManager defaultManager] removeItemAtURL:_root error:NULL]; }

#pragma mark - Helpers

- (void)onBackground:(void (^)(void))block
{
	XCTestExpectation *done = [self expectationWithDescription:@"background"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(); [done fulfill]; });
	[self waitForExpectationsWithTimeout:60 handler:nil];
}

- (SPSyncAPI *)signedInAPI
{
	SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[_server transport]];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&e], @"%@", e);
	}];
	return api;
}

- (SPQueryFavoritesMac *)macWithMySQL:(NSArray *)mysql postgres:(NSArray *)postgres
{
	SPQueryFavoritesMac *mac = [[SPQueryFavoritesMac alloc] init];
	NSURL *dir = [_root URLByAppendingPathComponent:[NSString stringWithFormat:@"mac%ld", (long)++_macs]];
	[[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	SPSyncAPI *api = [self signedInAPI];
	NSError *e = nil;
	mac.state = [SPSyncState stateInDirectory:[dir URLByAppendingPathComponent:@"Sync"] vaultKey:_vaultKey error:&e];
	XCTAssertNotNil(mac.state, @"%@", e);
	mac.state.syncQueryFavorites = YES;
	mac.store = [[SPQueryFavoritesLocalStore alloc] init];
	mac.store.fileURL = [dir URLByAppendingPathComponent:@"Favorites.plist"];
	mac.store.lists = [@{@"mysql": mysql ?: @[], @"postgresql": postgres ?: @[]} mutableCopy];
	mac.backupsDir = [dir URLByAppendingPathComponent:@"Backups"];
	mac.engine = [[SPSyncEngine alloc] initWithAPI:api state:mac.state vaultKey:_vaultKey localStore:mac.store
	                                       backups:[[SPSyncBackups alloc] initWithDirectory:mac.backupsDir] delegate:nil];
	__weak SPSyncQueryFavoriteTests *weakSelf = self;
	mac.engine.clock = ^long long { SPSyncQueryFavoriteTests *s = weakSelf; @synchronized (s) { return s ? (s->_clock += 1000) : 0; } };
	return mac;
}

- (void)sync:(SPQueryFavoritesMac *)mac
{
	__block BOOL ok = NO; __block NSError *err = nil;
	[self onBackground:^{ NSError *e = nil; ok = [mac.engine syncOnce:&e]; err = e; }];
	XCTAssertTrue(ok, @"%@", err);
}

- (NSDictionary *)serverPayload:(NSString *)itemID
{
	NSDictionary *item = _server.itemsByID[itemID];
	if (!item || [item[@"deleted"] boolValue]) return nil;
	NSData *json = [SPSyncCrypto decryptPayload:item[@"ciphertext"] vaultKey:_vaultKey itemID:itemID kind:item[@"kind"] error:NULL];
	return json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] : nil;
}

- (NSArray<NSString *> *)liveItemIDsOfKind:(NSString *)kind
{
	NSMutableArray *ids = [NSMutableArray array];
	for (NSString *itemID in _server.itemsByID) {
		NSDictionary *i = _server.itemsByID[itemID];
		if ([i[@"kind"] isEqual:kind] && ![i[@"deleted"] boolValue]) [ids addObject:itemID];
	}
	return [ids sortedArrayUsingSelector:@selector(compare:)];
}

- (NSArray<NSString *> *)liveFavoriteIDs { return [self liveItemIDsOfKind:@"queryfavorite"]; }

static NSDictionary *F(NSString *name, NSString *query) { return @{@"name": name, @"query": query}; }

/// "name=query" per favorite, in order.
- (NSArray<NSString *> *)list:(SPQueryFavoritesMac *)mac engine:(NSString *)engine
{
	NSMutableArray *out = [NSMutableArray array];
	for (NSDictionary *f in [mac.store queryFavoritesForEngine:engine]) [out addObject:[NSString stringWithFormat:@"%@=%@", f[@"name"], f[@"query"]]];
	return out;
}

- (void)setList:(NSArray *)list engine:(NSString *)engine on:(SPQueryFavoritesMac *)mac
{
	@synchronized (mac.store) { mac.store.lists[engine] = [list copy]; }
}

- (NSArray<NSString *> *)backupTextsOf:(SPQueryFavoritesMac *)mac
{
	NSMutableArray *texts = [NSMutableArray array];
	for (NSString *file in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:mac.backupsDir.path error:NULL]) {
		if (![file.pathExtension isEqualToString:@"txt"]) continue;
		[texts addObject:[NSString stringWithContentsOfFile:[mac.backupsDir.path stringByAppendingPathComponent:file] encoding:NSUTF8StringEncoding error:NULL] ?: @""];
	}
	return texts;
}

#pragma mark - Tests

- (void)testFavoritesUploadAndArriveInOrderPerEngine
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"Users", @"SELECT * FROM users"), F(@"Count", @"SELECT COUNT(*) FROM t")]
	                                   postgres:@[F(@"Locks", @"SELECT * FROM pg_locks")]];
	[self sync:a];

	NSArray *ids = [self liveFavoriteIDs];
	XCTAssertEqual(ids.count, 3u);
	NSMutableSet *seen = [NSMutableSet set];
	for (NSString *itemID in ids) {
		NSDictionary *p = [self serverPayload:itemID];
		XCTAssertEqualObjects(p[@"schema"], @1);
		XCTAssertNotNil(p[@"editedAt"]);
		[seen addObject:[NSString stringWithFormat:@"%@|%@|%@|%@", p[@"engine"], p[@"order"], p[@"name"], p[@"query"]]];
	}
	NSSet *expected = [NSSet setWithArray:@[@"mysql|0|Users|SELECT * FROM users", @"mysql|1|Count|SELECT COUNT(*) FROM t", @"postgresql|0|Locks|SELECT * FROM pg_locks"]];
	XCTAssertEqualObjects(seen, expected);
	XCTAssertTrue([[self serverPayload:SPSyncSettingsItemID][@"syncQueryFavorites"] boolValue]);

	// A quiet second pass.
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}
	XCTAssertEqual(a.store.writes, 0);

	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"Users=SELECT * FROM users", @"Count=SELECT COUNT(*) FROM t"]));
	XCTAssertEqualObjects([self list:b engine:@"postgresql"], @[@"Locks=SELECT * FROM pg_locks"]);
	XCTAssertEqualObjects([self liveFavoriteIDs], ids);
}

- (void)testNothingSyncsWhileOff
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"Users", @"SELECT 1")] postgres:nil];
	a.state.syncQueryFavorites = NO;
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 0u);
	XCTAssertFalse([[self serverPayload:SPSyncSettingsItemID][@"syncQueryFavorites"] boolValue]);
}

- (void)testEditRemovalAndReorderArriveInTheSameItems
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"C", @"SELECT 3")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	NSArray *ids = [self liveFavoriteIDs];

	// A query edited, a favorite renamed: the same items
	[self setList:@[F(@"A", @"SELECT 10"), F(@"Bee", @"SELECT 2"), F(@"C", @"SELECT 3")] engine:@"mysql" on:a];
	[self sync:a];
	XCTAssertEqualObjects([self liveFavoriteIDs], ids);
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"A=SELECT 10", @"Bee=SELECT 2", @"C=SELECT 3"]));

	// Reordered on B
	[self setList:@[F(@"C", @"SELECT 3"), F(@"A", @"SELECT 10"), F(@"Bee", @"SELECT 2")] engine:@"mysql" on:b];
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"C=SELECT 3", @"A=SELECT 10", @"Bee=SELECT 2"]));

	// Removed on A
	[self setList:@[F(@"C", @"SELECT 3"), F(@"Bee", @"SELECT 2")] engine:@"mysql" on:a];
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"C=SELECT 3", @"Bee=SELECT 2"]));

	// Quiet afterwards on both
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	[self sync:b];
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}
}

- (void)testAddsOnBothMacsAreKeptAndIdenticalOnesAreJoined
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"Same", @"SELECT 1"), F(@"OnA", @"SELECT 'a'")] postgres:nil];
	SPQueryFavoritesMac *b = [self macWithMySQL:@[F(@"Same", @"SELECT 1"), F(@"OnB", @"SELECT 'b'")] postgres:nil];
	[self sync:a];
	[self sync:b];
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 3u, @"the identical favorite is one item");
	NSSet *expected = [NSSet setWithArray:@[@"Same=SELECT 1", @"OnA=SELECT 'a'", @"OnB=SELECT 'b'"]];
	XCTAssertEqualObjects([NSSet setWithArray:[self list:a engine:@"mysql"]], expected);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], [self list:b engine:@"mysql"]);
	XCTAssertEqual([self list:a engine:@"mysql"].count, 3u);
}

- (void)testAnEditBeatsARemovalElsewhere
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];

	[self setList:@[F(@"B", @"SELECT 2")] engine:@"mysql" on:a];
	[self setList:@[F(@"A", @"SELECT 100"), F(@"B", @"SELECT 2")] engine:@"mysql" on:b];
	[self sync:a];
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([NSSet setWithArray:[self list:a engine:@"mysql"]], ([NSSet setWithArray:@[@"A=SELECT 100", @"B=SELECT 2"]]));
	XCTAssertEqualObjects([self list:a engine:@"mysql"], [self list:b engine:@"mysql"]);
}

- (void)testBothEditedTheLaterEditWinsAndTheOtherQueryIsBackedUp
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];

	[self setList:@[F(@"A", @"SELECT 'from a'")] engine:@"mysql" on:a];
	[self setList:@[F(@"A", @"SELECT 'from b'")] engine:@"mysql" on:b];
	[self sync:a];
	[self sync:b]; // B's edit is seen later
	[self sync:a];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 'from b'"]);
	XCTAssertEqualObjects([self list:b engine:@"mysql"], @[@"A=SELECT 'from b'"]);
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
	XCTAssertTrue([[self backupTextsOf:b] containsObject:@"SELECT 'from a'"], @"%@", [self backupTextsOf:b]);
}

- (void)testTurningItOffDeletesTheItemsAndKeepsEveryMacsFavorites
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:@[F(@"P", @"SELECT 2")]];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	XCTAssertEqual([self list:b engine:@"mysql"].count, 1u);

	a.state.syncQueryFavorites = NO;
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 0u);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
	[self sync:b];
	XCTAssertFalse(b.state.syncQueryFavorites, @"the account's choice reaches the other Mac");
	XCTAssertEqualObjects([self list:b engine:@"mysql"], @[@"A=SELECT 1"]);
	XCTAssertEqualObjects([self list:b engine:@"postgresql"], @[@"P=SELECT 2"]);

	// On again: the favorites both Macs have are joined, not doubled
	b.state.syncQueryFavorites = YES;
	[self sync:b];
	[self sync:a];
	XCTAssertTrue(a.state.syncQueryFavorites);
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
}

- (void)testSettingsWrittenWithoutTheKeyKeepTheChoice
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a];
	// An app that doesn't know query favorites rewrites the settings without the key
	NSDictionary *item = _server.itemsByID[SPSyncSettingsItemID];
	NSDictionary *payload = @{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @NO};
	NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
	NSString *ciphertext = [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:SPSyncSettingsItemID kind:@"settings"];
	SPSyncAPI *api = [self signedInAPI];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([api putItemWithID:SPSyncSettingsItemID kind:@"settings" ciphertext:ciphertext ifMatch:[item[@"version"] longLongValue] error:&e], @"%@", e);
	}];
	[self sync:a];
	XCTAssertTrue(a.state.syncQueryFavorites);
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
}

- (void)testAListThatCantBeReadIsLeftAlone
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:@[F(@"P", @"SELECT 2")]];
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
	@synchronized (a.store) { a.store.lists[@"postgresql"] = [NSNull null]; }
	[self setList:@[F(@"A", @"SELECT 1"), F(@"New", @"SELECT 3")] engine:@"mysql" on:a];
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 3u, @"the PostgreSQL item stays, the new MySQL one is added");

	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"postgresql"], @[@"P=SELECT 2"]);
}

- (void)testAServerThatDoesntTakeQueryFavoritesYetIsNoError
{
	_server.refusedKinds = [NSSet setWithObject:@"queryfavorite"];
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a]; // succeeds: the favorites wait
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 0u);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
	XCTAssertNil(a.state.lastError);

	_server.refusedKinds = nil; // the server is updated
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
}

- (void)testRemovalsOnTwoMacsBothStickAMoveDoesntBeatARemoval
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"W", @"SELECT 0"), F(@"X", @"SELECT 1"), F(@"Y", @"SELECT 2"), F(@"Z", @"SELECT 3")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];

	// A removes X, B removes Y (below X): Y's place shifts on A, which isn't an edit of Y
	[self setList:@[F(@"W", @"SELECT 0"), F(@"Y", @"SELECT 2"), F(@"Z", @"SELECT 3")] engine:@"mysql" on:a];
	[self setList:@[F(@"W", @"SELECT 0"), F(@"X", @"SELECT 1"), F(@"Z", @"SELECT 3")] engine:@"mysql" on:b];
	[self sync:a];
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"W=SELECT 0", @"Z=SELECT 3"]));
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"W=SELECT 0", @"Z=SELECT 3"]));
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);

	// Moved on A, removed on B: the removal wins
	[self setList:@[F(@"Z", @"SELECT 3"), F(@"W", @"SELECT 0")] engine:@"mysql" on:a];
	[self setList:@[F(@"Z", @"SELECT 3")] engine:@"mysql" on:b];
	[self sync:b];
	[self sync:a];
	[self sync:b];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"Z=SELECT 3"]);
	XCTAssertEqualObjects([self list:b engine:@"mysql"], @[@"Z=SELECT 3"]);
}

@end
