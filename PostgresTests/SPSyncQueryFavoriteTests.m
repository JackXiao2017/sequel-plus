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
#import "../Source/Sync/SPSyncAppStore.h"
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

/// A store of a build without query favorites sync (no favorites, no query favorites).
@interface SPNoQueryFavoritesStore : NSObject <SPSyncLocalStore>
@property (nonatomic, strong) NSURL *fileURL;
@end
@implementation SPNoQueryFavoritesStore
- (NSDictionary *)favoritesSection { return nil; }
- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection { return YES; }
- (NSURL *)favoritesFileURL { return _fileURL; }
@end

/// A device that keeps neither query scripts nor query favorites and says so (Sequel Plus for iPad's store).
@interface SPKeepsNoQueryItemsStore : SPNoQueryFavoritesStore
@end
@implementation SPKeepsNoQueryItemsStore
- (BOOL)keepsQueryScripts { return NO; }
- (BOOL)keepsQueryFavorites { return NO; }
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

/// Rewrites an item's payload on the server, as another device would.
- (void)putPayload:(NSDictionary *)payload itemID:(NSString *)itemID
{
	NSDictionary *item = _server.itemsByID[itemID];
	NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:NULL];
	NSString *ciphertext = [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:itemID kind:@"queryfavorite"];
	SPSyncAPI *api = [self signedInAPI];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([api putItemWithID:itemID kind:@"queryfavorite" ciphertext:ciphertext ifMatch:[item[@"version"] longLongValue] error:&e], @"%@", e);
	}];
}

- (void)testOrdersWithGapsFromAnotherDeviceAreNotPushedAgain
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"C", @"SELECT 3")] postgres:nil];
	[self sync:a];
	// Another device that holds a favorite back numbers them 0, 2, 3
	NSDictionary *gaps = @{@"A": @0, @"B": @2, @"C": @3};
	for (NSString *itemID in [self liveFavoriteIDs]) {
		NSMutableDictionary *p = [[self serverPayload:itemID] mutableCopy];
		p[@"order"] = gaps[p[@"name"]];
		[self putPayload:p itemID:itemID];
	}

	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	[self sync:b];
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"A=SELECT 1", @"B=SELECT 2", @"C=SELECT 3"]));
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"A=SELECT 1", @"B=SELECT 2", @"C=SELECT 3"]));

	// A move there still arrives here (and a move here still goes out)
	for (NSString *itemID in [self liveFavoriteIDs]) {
		NSMutableDictionary *p = [[self serverPayload:itemID] mutableCopy];
		if ([p[@"name"] isEqual:@"C"]) { p[@"order"] = @1; [self putPayload:p itemID:itemID]; }
	}
	[self sync:a];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"A=SELECT 1", @"C=SELECT 3", @"B=SELECT 2"]));
	[self setList:@[F(@"B", @"SELECT 2"), F(@"A", @"SELECT 1"), F(@"C", @"SELECT 3")] engine:@"mysql" on:a];
	[self sync:a];
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"B=SELECT 2", @"A=SELECT 1", @"C=SELECT 3"]));
}

- (void)testAnAddHereDoesntUndoAMoveElsewhere
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"C", @"SELECT 3")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];

	// B moves C to the top; A adds a favorite at the top (which shifts A's indexes, but moves nothing)
	[self setList:@[F(@"C", @"SELECT 3"), F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] engine:@"mysql" on:b];
	[self sync:b];
	[self setList:@[F(@"New", @"SELECT 0"), F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"C", @"SELECT 3")] engine:@"mysql" on:a];
	[self sync:a];
	[self sync:b];
	NSArray *expected = @[@"New=SELECT 0", @"C=SELECT 3", @"A=SELECT 1", @"B=SELECT 2"];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], expected);
	XCTAssertEqualObjects([self list:b engine:@"mysql"], expected);
}

- (void)testAReorderWhosePushFailedIsntTakenForAMoveHere
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"C", @"SELECT 3")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];

	// A favorite arrives on A at the top; A's renumbering push fails
	[self setList:@[F(@"Top", @"SELECT 0"), F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"C", @"SELECT 3")] engine:@"mysql" on:b];
	[self sync:b];
	_server.refusedKinds = [NSSet setWithObject:@"queryfavorite"]; // A's pushes don't land
	[self sync:a];
	_server.refusedKinds = nil;
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"Top=SELECT 0", @"A=SELECT 1", @"B=SELECT 2", @"C=SELECT 3"]));
	// Meanwhile B moves C up
	[self setList:@[F(@"Top", @"SELECT 0"), F(@"C", @"SELECT 3"), F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] engine:@"mysql" on:b];
	[self sync:b];
	[self sync:a];
	[self sync:b];
	NSArray *expected = @[@"Top=SELECT 0", @"C=SELECT 3", @"A=SELECT 1", @"B=SELECT 2"];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], expected);
	XCTAssertEqualObjects([self list:b engine:@"mysql"], expected);
}

/// Rewrites a Mac's state file as a build without query favorites sync saved it: no syncQueryFavorites key.
- (void)dropFavoritesKeyFromStateOf:(SPQueryFavoritesMac *)mac
{
	XCTAssertTrue([mac.state save:NULL]);
	NSURL *file = [[mac.state valueForKey:@"directory"] URLByAppendingPathComponent:@"state.sps"];
	NSString *sealed = [[NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:NULL] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	NSData *json = [SPSyncCrypto openSealed:sealed key:_vaultKey aad:@"state" error:NULL];
	XCTAssertNotNil(json);
	NSMutableDictionary *d = [[NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] mutableCopy];
	[d removeObjectForKey:@"syncQueryFavorites"];
	NSString *resealed = [SPSyncCrypto sealData:[NSJSONSerialization dataWithJSONObject:d options:0 error:NULL] key:_vaultKey aad:@"state" nonce:nil];
	XCTAssertTrue([resealed writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
}

- (void)testAMacUpdatedFromABuildWithoutItGetsWhatSyncedMeanwhileWithoutDuplicates
{
	SPQueryFavoritesMac *tablet = [self macWithMySQL:@[F(@"Shared", @"SELECT 1"), F(@"Tablet", @"SELECT 2")] postgres:nil];
	[self sync:tablet];

	// This Mac ran a build that didn't know query favorites: their items were kept aside, the account version passed them
	SPQueryFavoritesMac *mac = [self macWithMySQL:@[F(@"Shared", @"SELECT 1"), F(@"Mac", @"SELECT 3")] postgres:nil];
	SPQueryFavoritesLocalStore *lists = mac.store;
	SPNoQueryFavoritesStore *old = [[SPNoQueryFavoritesStore alloc] init];
	old.fileURL = lists.fileURL;
	mac.state.syncQueryFavorites = NO;
	SPSyncEngine *oldEngine = [[SPSyncEngine alloc] initWithAPI:[self signedInAPI] state:mac.state vaultKey:_vaultKey localStore:old
	                                                    backups:[[SPSyncBackups alloc] initWithDirectory:mac.backupsDir] delegate:nil];
	__block BOOL ok = NO;
	[self onBackground:^{ ok = [oldEngine syncOnce:NULL]; }];
	XCTAssertTrue(ok);
	[self dropFavoritesKeyFromStateOf:mac];

	// Updated: the state as that build left it, the account's choice (on) and every favorite, the shared one once
	NSError *e = nil;
	mac.state = [SPSyncState stateInDirectory:[mac.state valueForKey:@"directory"] vaultKey:_vaultKey error:&e];
	XCTAssertNotNil(mac.state, @"%@", e);
	XCTAssertTrue(mac.state.syncQueryFavorites, @"the account's choice as last synced");
	mac.engine = [[SPSyncEngine alloc] initWithAPI:[self signedInAPI] state:mac.state vaultKey:_vaultKey localStore:lists
	                                       backups:[[SPSyncBackups alloc] initWithDirectory:mac.backupsDir] delegate:nil];
	[self sync:mac];
	XCTAssertEqual([self liveFavoriteIDs].count, 3u, @"the shared favorite is one item");
	XCTAssertEqualObjects([NSSet setWithArray:[self list:mac engine:@"mysql"]], ([NSSet setWithArray:@[@"Shared=SELECT 1", @"Tablet=SELECT 2", @"Mac=SELECT 3"]]));
	XCTAssertEqual([self list:mac engine:@"mysql"].count, 3u);
	[self sync:tablet];
	XCTAssertEqualObjects([self list:tablet engine:@"mysql"], [self list:mac engine:@"mysql"]);
}

#pragma mark - Turned off and on again elsewhere (settings epochs)

- (NSDictionary *)settingsPayload { return [self serverPayload:SPSyncSettingsItemID]; }

/// Writes the settings item as another device does (call on a background thread, with an API signed in beforehand).
- (void)putSettings:(NSDictionary *)payload api:(SPSyncAPI *)api
{
	NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
	NSString *ciphertext = [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:SPSyncSettingsItemID kind:@"settings"];
	NSError *e = nil;
	XCTAssertNotNil([api putItemWithID:SPSyncSettingsItemID kind:@"settings" ciphertext:ciphertext ifMatch:[_server.itemsByID[SPSyncSettingsItemID][@"version"] longLongValue] error:&e], @"%@", e);
}

static BOOL SPIsLowercaseUUID(id value)
{
	return [value isKindOfClass:[NSString class]] && [value length] == 36 && [[value lowercaseString] isEqualToString:value] && [[NSUUID alloc] initWithUUIDString:value];
}

- (void)testTurnedOffAndOnElsewhereWhileThisMacDidntSyncItKeepsItsFavorites
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	XCTAssertEqual([self list:b engine:@"mysql"].count, 2u);
	b.state.syncQueryFavorites = NO;
	[self sync:b];
	XCTAssertEqual([self liveFavoriteIDs].count, 0u);
	// A third device with no favorites turns them on again; a hasn't synced since
	SPQueryFavoritesMac *c = [self macWithMySQL:nil postgres:nil];
	[self sync:c];
	XCTAssertFalse(c.state.syncQueryFavorites);
	c.state.syncQueryFavorites = YES;
	[self sync:c];

	[self sync:a];
	NSArray *expected = @[@"A=SELECT 1", @"B=SELECT 2"];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], expected, @"the removals from turning them off don't delete a's favorites");
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
	[self sync:c];
	XCTAssertEqualObjects([self list:c engine:@"mysql"], expected);
	[self sync:a];
	[self sync:c];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], expected);
	XCTAssertEqualObjects([self list:c engine:@"mysql"], expected);
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
}

- (void)testTheSettingsCarryANewEpochEachTimeItIsTurnedOn
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a];
	NSString *first = [self settingsPayload][@"queryFavoritesEpoch"];
	XCTAssertTrue(SPIsLowercaseUUID(first), @"%@", first);
	XCTAssertFalse([[self settingsPayload].allKeys containsObject:@"queryScriptsEpoch"], @"off: the key is left out, not null");

	a.state.syncQueryScripts = YES; // another settings change keeps it
	[self sync:a];
	XCTAssertEqualObjects([self settingsPayload][@"queryFavoritesEpoch"], first);
	NSString *scripts = [self settingsPayload][@"queryScriptsEpoch"];
	XCTAssertTrue(SPIsLowercaseUUID(scripts), @"%@", scripts);

	a.state.syncQueryFavorites = NO;
	[self sync:a];
	XCTAssertFalse([[self settingsPayload].allKeys containsObject:@"queryFavoritesEpoch"]);
	XCTAssertEqualObjects([self settingsPayload][@"queryScriptsEpoch"], scripts);

	a.state.syncQueryFavorites = YES;
	[self sync:a];
	NSString *second = [self settingsPayload][@"queryFavoritesEpoch"];
	XCTAssertTrue(SPIsLowercaseUUID(second), @"%@", second);
	XCTAssertNotEqualObjects(second, first);
	// A quiet pass doesn't change it
	[self sync:a];
	XCTAssertEqualObjects([self settingsPayload][@"queryFavoritesEpoch"], second);
}

- (void)testAMacWritingOverANewerAccountKeepsItsEpoch
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a];
	SPSyncAPI *tablet = [self signedInAPI];
	// While a writes its settings, the tablet turned favorites off and on again: a's PUT meets a 409
	SPSyncTransport inner = [_server transport];
	__block BOOL injected = NO;
	__weak SPSyncQueryFavoriteTests *weakSelf = self;
	SPSyncTransport hooked = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		if (!injected && [request.HTTPMethod isEqualToString:@"PUT"] && [request.URL.path hasSuffix:SPSyncSettingsItemID]) {
			injected = YES;
			[weakSelf putSettings:@{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @NO, @"syncQueryFavorites": @YES,
			                        @"queryFavoritesEpoch": @"0b7c3a0e-5f1d-4d6e-9a43-1f2e3d4c5b6a", @"tabletOnly": @"kept"} api:tablet];
		}
		inner(request, completion);
	};
	SPSyncAPI *hookedAPI = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:hooked];
	[self onBackground:^{ NSError *e = nil; XCTAssertNotNil([hookedAPI signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&e], @"%@", e); }];
	SPSyncEngine *hookedEngine = [[SPSyncEngine alloc] initWithAPI:hookedAPI state:a.state vaultKey:_vaultKey localStore:a.store
	                                                       backups:[[SPSyncBackups alloc] initWithDirectory:a.backupsDir] delegate:nil];
	hookedEngine.clock = a.engine.clock;

	a.state.syncQueryScripts = YES;
	__block BOOL ok = NO; __block NSError *err = nil;
	[self onBackground:^{ NSError *e = nil; ok = [hookedEngine syncOnce:&e]; err = e; }];
	XCTAssertTrue(ok, @"%@", err);
	XCTAssertTrue(injected);
	NSDictionary *settings = [self settingsPayload];
	XCTAssertEqualObjects(settings[@"syncQueryScripts"], @YES);
	XCTAssertEqualObjects(settings[@"queryFavoritesEpoch"], @"0b7c3a0e-5f1d-4d6e-9a43-1f2e3d4c5b6a", @"the account's newer epoch, from the 409");
	XCTAssertEqualObjects(settings[@"tabletOnly"], @"kept", @"keys this Mac doesn't know survive");
	XCTAssertTrue(SPIsLowercaseUUID(settings[@"queryScriptsEpoch"]));
	XCTAssertEqualObjects(a.state.scriptsEpoch, settings[@"queryScriptsEpoch"], @"made here: this Mac's bases are agreed under it");
	XCTAssertNotEqualObjects(a.state.favoritesEpoch, settings[@"queryFavoritesEpoch"], @"kept from the account: the next pass drops the older bases");
	[self sync:a];
	XCTAssertEqualObjects(a.state.favoritesEpoch, settings[@"queryFavoritesEpoch"]);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
}

- (void)testAnAccountAndAStateWithoutEpochsKeepTheirBasesUntilItIsTurnedOffAndOnElsewhere
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] postgres:nil];
	[self sync:a];
	[self sync:a];
	NSArray *ids = [self liveFavoriteIDs];
	XCTAssertEqual(ids.count, 2u);
	// Settings written by a build before epochs, and a state from before them
	SPSyncAPI *older = [self signedInAPI];
	[self onBackground:^{ [self putSettings:@{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @NO, @"syncQueryFavorites": @YES} api:older]; }];
	a.state.favoritesEpoch = nil;
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"nothing is planned again: %@", line);
	}
	XCTAssertFalse([[self settingsPayload].allKeys containsObject:@"queryFavoritesEpoch"], @"staying on keeps the account's none");
	NSUInteger based = 0;
	for (NSString *itemID in ids) if ([a.state.items[itemID][@"base"] isKindOfClass:[NSDictionary class]]) based++;
	XCTAssertEqual(based, 2u);

	// Another device turns them off and on again: a plans afresh once, nothing doubled
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	b.state.syncQueryFavorites = NO;
	[self sync:b];
	b.state.syncQueryFavorites = YES;
	[self sync:b];
	[self sync:a];
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"A=SELECT 1", @"B=SELECT 2"]));
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"A=SELECT 1", @"B=SELECT 2"]));
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
}

- (void)testAnEpochChangeWithNothingDeletedNeitherDoublesNorLosesAnEditMadeHere
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] postgres:nil];
	[self sync:a];
	[self sync:a];
	NSArray *ids = [self liveFavoriteIDs];
	XCTAssertNotNil(a.state.favoritesEpoch);
	// An older build rewrites the settings without the epochs; the items stay live and unchanged
	SPSyncAPI *older = [self signedInAPI];
	[self onBackground:^{ [self putSettings:@{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @NO, @"syncQueryFavorites": @YES} api:older]; }];
	// Meanwhile a edits, renames and removes here
	[self setList:@[F(@"A", @"SELECT 10"), F(@"Bee", @"SELECT 2")] engine:@"mysql" on:a];
	[self sync:a];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], (@[@"A=SELECT 10", @"Bee=SELECT 2"]));
	XCTAssertEqualObjects([self liveFavoriteIDs], ids, @"the same items, nothing doubled");
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"mysql"], (@[@"A=SELECT 10", @"Bee=SELECT 2"]));
}

- (void)testAnOffThatOnlyCameInA409NeitherDeletesTheListNorIsTakenAsThisMacsEpoch
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a];
	[self sync:a];
	NSString *epoch = a.state.favoritesEpoch;
	XCTAssertNotNil(epoch);
	SPSyncAPI *tablet = [self signedInAPI];
	// While a writes its settings, the tablet turns favorites off: their items go, and a's PUT meets a 409
	SPSyncTransport inner = [_server transport];
	__block BOOL injected = NO;
	__weak SPSyncQueryFavoriteTests *weakSelf = self;
	SPSyncTransport hooked = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		SPSyncQueryFavoriteTests *me = weakSelf;
		if (me && !injected && [request.HTTPMethod isEqualToString:@"PUT"] && [request.URL.path hasSuffix:SPSyncSettingsItemID]) {
			injected = YES;
			[me putSettings:@{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @NO, @"syncQueryFavorites": @NO} api:tablet];
			for (NSString *itemID in [me liveFavoriteIDs]) {
				NSError *e = nil;
				XCTAssertNotNil([tablet deleteItemWithID:itemID ifMatch:[me->_server.itemsByID[itemID][@"version"] longLongValue] error:&e], @"%@", e);
			}
		}
		inner(request, completion);
	};
	SPSyncAPI *hookedAPI = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:hooked];
	[self onBackground:^{ NSError *e = nil; XCTAssertNotNil([hookedAPI signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&e], @"%@", e); }];
	SPSyncEngine *hookedEngine = [[SPSyncEngine alloc] initWithAPI:hookedAPI state:a.state vaultKey:_vaultKey localStore:a.store
	                                                       backups:[[SPSyncBackups alloc] initWithDirectory:a.backupsDir] delegate:nil];
	hookedEngine.clock = a.engine.clock;
	a.state.syncQueryScripts = YES;
	__block BOOL ok = NO; __block NSError *err = nil;
	[self onBackground:^{ NSError *e = nil; ok = [hookedEngine syncOnce:&e]; err = e; }];
	XCTAssertTrue(ok, @"%@", err);
	XCTAssertTrue(injected);
	XCTAssertFalse(a.state.syncQueryFavorites, @"the account's off wins: it changed there, not here");
	XCTAssertFalse([[self settingsPayload].allKeys containsObject:@"queryFavoritesEpoch"]);
	XCTAssertEqualObjects(a.state.favoritesEpoch, epoch, @"not taken from what a wrote");
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
	// On again elsewhere: a's favorite goes back up, once
	SPQueryFavoritesMac *c = [self macWithMySQL:nil postgres:nil];
	[self sync:c];
	c.state.syncQueryFavorites = YES;
	[self sync:c];
	[self sync:a];
	[self sync:c];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
	XCTAssertEqualObjects([self list:c engine:@"mysql"], @[@"A=SELECT 1"]);
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
}

- (void)testReEnabledElsewhereWithTheSameFavoritesUnderNewIDsIsntDoubledHere
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2"), F(@"D", @"SELECT 4")] postgres:nil];
	[self sync:a];
	SPQueryFavoritesMac *b = [self macWithMySQL:nil postgres:nil];
	[self sync:b];
	b.state.syncQueryFavorites = NO;
	[self sync:b];
	// b has A and B only (D removed while off), then turns them on again: new items for the same favorites
	[self setList:@[F(@"A", @"SELECT 1"), F(@"B", @"SELECT 2")] engine:@"mysql" on:b];
	b.state.syncQueryFavorites = YES;
	[self sync:b];
	XCTAssertEqual([self liveFavoriteIDs].count, 2u);
	[self sync:a];
	NSArray *expected = @[@"A=SELECT 1", @"B=SELECT 2", @"D=SELECT 4"];
	XCTAssertEqualObjects([self list:a engine:@"mysql"], expected, @"paired with b's new items, and D (only here now) kept");
	XCTAssertEqual([self liveFavoriteIDs].count, 3u);
	[self sync:b];
	XCTAssertEqualObjects([self list:b engine:@"mysql"], expected);
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 3u);
}


#pragma mark - A device that keeps neither query scripts nor query favorites

- (void)putItem:(NSString *)itemID kind:(NSString *)kind payload:(NSDictionary *)payload
{
	NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
	NSString *ciphertext = [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:itemID kind:kind];
	SPSyncAPI *api = [self signedInAPI];
	long long version = [_server.itemsByID[itemID][@"version"] longLongValue];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([api putItemWithID:itemID kind:kind ciphertext:ciphertext ifMatch:version error:&e], @"%@", e);
	}];
}

/// {version, ciphertext} of every item (deleted ones included).
- (NSDictionary *)serverItemsSnapshot
{
	NSMutableDictionary *out = [NSMutableDictionary dictionary];
	for (NSString *itemID in _server.itemsByID) {
		NSDictionary *i = _server.itemsByID[itemID];
		out[itemID] = @[i[@"version"] ?: @0, i[@"ciphertext"] ?: [NSNull null], @([i[@"deleted"] boolValue])];
	}
	return out;
}

/// A device whose store keeps neither and says so (Sequel Plus for iPad: SPSyncAppStore over such a store, without a
/// script store or query favorites; or that store itself) follows the account's choices without writing them: settings without syncQueryFavorites stay so,
/// choices that are on stay on, and queryscript / queryfavorite items are never deleted, whatever its own state says.
- (void)testStoreWithoutScriptsOrQueryFavoritesLeavesThoseItems
{
	SPQueryFavoritesMac *a = [self macWithMySQL:@[F(@"A", @"SELECT 1")] postgres:nil];
	[self sync:a];
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
	// A script item (its favorite isn't on the devices below) and settings written without syncQueryFavorites
	[self putItem:@"7d3c1a52-90b4-4a0e-8f51-2b6c0d9e1f00" kind:@"queryscript"
	      payload:@{@"schema": @1, @"connection": @"0f4e2d1c-3b5a-4c69-8d7e-9a1b2c3d4e5f", @"text": @"SELECT 42;", @"editedAt": @1700000000000}];
	SPSyncAPI *writer = [self signedInAPI];
	[self onBackground:^{ [self putSettings:@{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @YES,
	                                          @"queryScriptsEpoch": @"5c0b2e7a-1d3f-4e8a-9b6c-0d1e2f3a4b5c"} api:writer]; }];

	NSMutableArray<SPSyncEngine *> *devices = [NSMutableArray array];
	NSMutableArray<SPSyncState *> *states = [NSMutableArray array];
	for (NSInteger i = 0; i < 2; i++) {
		NSURL *dir = [_root URLByAppendingPathComponent:[NSString stringWithFormat:@"device%ld", (long)i]];
		[[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
		NSError *e = nil;
		SPSyncState *state = [SPSyncState stateInDirectory:[dir URLByAppendingPathComponent:@"Sync"] vaultKey:_vaultKey error:&e];
		XCTAssertNotNil(state, @"%@", e);
		// Its own state says off for both (a fresh device)
		state.syncQueryScripts = NO;
		state.syncQueryFavorites = NO;
		SPKeepsNoQueryItemsStore *bare = [[SPKeepsNoQueryItemsStore alloc] init];
		bare.fileURL = [dir URLByAppendingPathComponent:@"Favorites.plist"];
		// Device 0: the app store as SPSyncService makes it, without a script store or query favorites; device 1: the store itself
		id<SPSyncLocalStore> store = i == 0 ? (id<SPSyncLocalStore>)[[SPSyncAppStore alloc] initWithFavorites:bare scriptStore:nil] : bare;
		SPSyncEngine *engine = [[SPSyncEngine alloc] initWithAPI:[self signedInAPI] state:state vaultKey:_vaultKey localStore:store
		                                                 backups:[[SPSyncBackups alloc] initWithDirectory:[dir URLByAppendingPathComponent:@"Backups"]] delegate:nil];
		engine.clock = a.engine.clock;
		[devices addObject:engine];
		[states addObject:state];
	}

	NSDictionary *before = [self serverItemsSnapshot];
	for (NSInteger pass = 0; pass < 2; pass++) {
		for (SPSyncEngine *engine in devices) {
			__block BOOL ok = NO; __block NSError *err = nil;
			[self onBackground:^{ NSError *e = nil; ok = [engine syncOnce:&e]; err = e; }];
			XCTAssertTrue(ok, @"%@", err);
		}
	}
	NSDictionary *after = [self serverItemsSnapshot];
	for (NSString *itemID in before) {
		NSString *kind = _server.itemsByID[itemID][@"kind"];
		if ([kind isEqual:@"settings"] || [kind isEqual:@"queryscript"] || [kind isEqual:@"queryfavorite"]) {
			XCTAssertEqualObjects(after[itemID], before[itemID], @"%@ %@ changed", kind, itemID);
		}
	}
	XCTAssertFalse([[self settingsPayload].allKeys containsObject:@"syncQueryFavorites"], @"absent stays absent");
	XCTAssertEqualObjects([self settingsPayload][@"syncQueryScripts"], @YES);
	XCTAssertEqual([self liveFavoriteIDs].count, 1u);
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 1u);
	for (SPSyncState *state in states) XCTAssertTrue(state.syncQueryScripts, @"follows the account's choice");

	// The Mac that keeps them still has its favorite and its choice
	[self sync:a];
	XCTAssertTrue(a.state.syncQueryFavorites);
	XCTAssertEqualObjects([self list:a engine:@"mysql"], @[@"A=SELECT 1"]);
}

@end
