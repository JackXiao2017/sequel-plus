//
//  SPSyncQueryScriptTests.m
//  Task 9: query scripts <-> queryscript items, and the Query editor reloading a script sync wrote.
//  Only temp folders: each "Mac" has its own SPQueryScriptStore, favorites and backups.
//

#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncEngine.h"
#import "../Source/Sync/SPSyncAPI.h"
#import "../Source/Sync/SPSyncCrypto.h"
#import "../Source/Sync/SPSyncState.h"
#import "../Source/Sync/SPSyncPayloads.h"
#import "../Source/Postgres/SPQueryScriptStore.h"
#import "../Source/SPConstants.h"
#import "SPSyncFakeServer.h"

/// Favorites in memory, scripts in a real SPQueryScriptStore (as the app's store will do).
@interface SPScriptsLocalStore : NSObject <SPSyncLocalStore>
@property (atomic, copy) NSDictionary *section;
@property (nonatomic, strong) NSURL *fileURL;
@property (nonatomic, strong) SPQueryScriptStore *scripts;
@end
@implementation SPScriptsLocalStore
- (NSDictionary *)favoritesSection { @synchronized (self) { return _section; } }
- (BOOL)applyFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	@synchronized (self) {
		if (_section != readSection && ![_section isEqual:readSection]) return NO;
		_section = [section copy];
		[@{@"Favorites Root": _section} writeToURL:_fileURL atomically:YES];
		return YES;
	}
}
- (NSURL *)favoritesFileURL { return _fileURL; }
- (NSString *)scriptForKey:(NSString *)key { return [_scripts scriptForKey:key]; }
- (void)setScript:(NSString *)script forKey:(NSString *)key { [_scripts saveScript:script ?: @"" forKey:key error:NULL]; }
- (long long)scriptEditedAtForKey:(NSString *)key { return [_scripts editedAtForKey:key]; }
- (NSString *)scriptKeyForLocalKey:(NSString *)localKey
{
	if ([localKey hasPrefix:@"mysql:"]) return [SPQueryScriptStore keyForEngine:SPQueryScriptEngineMySQL favoriteID:[localKey substringFromIndex:6]];
	if ([localKey hasPrefix:@"postgresql:"]) return [SPQueryScriptStore keyForEngine:SPQueryScriptEnginePostgreSQL favoriteID:[localKey substringFromIndex:11]];
	return nil;
}
@end

@interface SPScriptsMac : NSObject
@property (nonatomic, strong) SPSyncState *state;
@property (nonatomic, strong) SPScriptsLocalStore *store;
@property (nonatomic, strong) SPSyncEngine *engine;
@property (nonatomic, strong) NSURL *backupsDir;
@end
@implementation SPScriptsMac
@end

/// Answers the engine's questions as the person deleting on purpose would (Remove / Delete / Merge).
@interface SPScriptsRemovalApprover : NSObject <SPSyncEngineDelegate>
@property (atomic) NSInteger removalAsks;
@end
@implementation SPScriptsRemovalApprover
- (BOOL)syncEngine:(SPSyncEngine *)engine shouldDeleteFavoriteNames:(NSArray<NSString *> *)names ofTotal:(NSUInteger)total { return YES; }
- (BOOL)syncEngine:(SPSyncEngine *)engine shouldRemoveFavoriteNames:(NSArray<NSString *> *)names fromAccountOfTotal:(NSUInteger)total { self.removalAsks++; return YES; }
- (SPSyncFirstSyncChoice)syncEngineFirstSyncChoice:(SPSyncEngine *)engine localCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount { return SPSyncFirstSyncChoiceMerge; }
@end

@interface SPSyncQueryScriptTests : XCTestCase
@end

@implementation SPSyncQueryScriptTests
{
	NSURL *_root;
	SPSyncFakeServer *_server;
	NSData *_vaultKey;
	NSInteger _macs;
	long long _clock;
}

- (void)setUp
{
	_root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"SPSyncQueryScriptTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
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

- (SPScriptsMac *)macWithFavorites:(NSArray *)favorites { return [self macWithFavorites:favorites transport:nil]; }

- (SPScriptsMac *)macWithFavorites:(NSArray *)favorites transport:(SPSyncTransport)transport
{
	SPScriptsMac *mac = [[SPScriptsMac alloc] init];
	NSURL *dir = [_root URLByAppendingPathComponent:[NSString stringWithFormat:@"mac%ld", (long)++_macs]];
	[[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:transport ?: [_server transport]];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&e], @"%@", e);
	}];
	NSError *e = nil;
	mac.state = [SPSyncState stateInDirectory:[dir URLByAppendingPathComponent:@"Sync"] vaultKey:_vaultKey error:&e];
	XCTAssertNotNil(mac.state, @"%@", e);
	mac.state.syncQueryScripts = YES;
	mac.store = [[SPScriptsLocalStore alloc] init];
	mac.store.fileURL = [dir URLByAppendingPathComponent:@"Favorites.plist"];
	mac.store.section = favorites ? @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": favorites} : nil;
	[@{@"Favorites Root": mac.store.section ?: @{}} writeToURL:mac.store.fileURL atomically:YES];
	mac.store.scripts = [[SPQueryScriptStore alloc] initWithDirectoryURL:[dir URLByAppendingPathComponent:@"Query Scripts" isDirectory:YES]];
	mac.backupsDir = [dir URLByAppendingPathComponent:@"Backups"];
	mac.engine = [[SPSyncEngine alloc] initWithAPI:api state:mac.state vaultKey:_vaultKey localStore:mac.store
	                                       backups:[[SPSyncBackups alloc] initWithDirectory:mac.backupsDir] delegate:nil];
	__weak SPSyncQueryScriptTests *weakSelf = self;
	mac.engine.clock = ^long long { SPSyncQueryScriptTests *s = weakSelf; @synchronized (s) { return s ? (s->_clock += 1000) : 0; } };
	return mac;
}

- (void)sync:(SPScriptsMac *)mac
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
	return ids;
}

/// The script key of a Mac's only favorite.
- (NSString *)scriptKeyOf:(SPScriptsMac *)mac
{
	NSString *localKey = [SPSyncPayloads favoritesByLocalKeyInSection:mac.store.section].allKeys.firstObject;
	return localKey ? [mac.store scriptKeyForLocalKey:localKey] : nil;
}

/// Saves a script as the editor does, then sets its file's modification time (ms since 1970) for the merge.
- (void)saveScript:(NSString *)script on:(SPScriptsMac *)mac editedAt:(long long)ms
{
	NSString *key = [self scriptKeyOf:mac];
	XCTAssertTrue([mac.store.scripts saveScript:script forKey:key error:NULL]);
	if (!script.length) return;
	NSDate *date = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
	XCTAssertTrue([[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: date} ofItemAtPath:[mac.store.scripts fileURLForKey:key].path error:NULL]);
}

- (NSString *)scriptOf:(SPScriptsMac *)mac { return [mac.store.scripts scriptForKey:[self scriptKeyOf:mac]]; }

- (NSArray<NSString *> *)backupTextsOf:(SPScriptsMac *)mac name:(NSString *)name
{
	NSMutableArray *texts = [NSMutableArray array];
	for (NSString *file in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:mac.backupsDir.path error:NULL]) {
		if (![file hasPrefix:[name stringByAppendingString:@"-"]] || ![file.pathExtension isEqualToString:@"txt"]) continue;
		[texts addObject:[NSString stringWithContentsOfFile:[mac.backupsDir.path stringByAppendingPathComponent:file] encoding:NSUTF8StringEncoding error:NULL] ?: @""];
	}
	return texts;
}

- (NSDictionary *)mysqlFavorite { return @{@"id": @1, @"name": @"db", @"host": @"h", @"user": @"u", @"type": @0}; }

#pragma mark - Engine

- (void)testScriptUploadsAndArrives
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"SELECT 1;" on:a editedAt:1700000005000];
	[self sync:a];

	NSArray *scriptIDs = [self liveItemIDsOfKind:@"queryscript"];
	XCTAssertEqual(scriptIDs.count, 1u);
	NSString *connID = [self liveItemIDsOfKind:@"connection"].firstObject;
	NSDictionary *payload = [self serverPayload:scriptIDs.firstObject];
	XCTAssertEqualObjects(payload[@"schema"], @1);
	XCTAssertEqualObjects(payload[@"connection"], connID);
	XCTAssertEqualObjects(payload[@"text"], @"SELECT 1;");
	XCTAssertEqualObjects(payload[@"editedAt"], @1700000005000);

	// A quiet second pass.
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}

	// Another Mac gets the favorite and its script, and the open editor is told.
	SPScriptsMac *b = [self macWithFavorites:nil];
	__block NSString *notifiedKey = nil;
	id observer = [[NSNotificationCenter defaultCenter] addObserverForName:SPQueryScriptDidChangeExternallyNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
		XCTAssertTrue([NSThread isMainThread]);
		notifiedKey = note.userInfo[@"key"];
	}];
	[self sync:b];
	[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
	[[NSNotificationCenter defaultCenter] removeObserver:observer];
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");
	XCTAssertNotNil([self scriptKeyOf:b]);
	XCTAssertEqualObjects(notifiedKey, [self scriptKeyOf:b]);
	XCTAssertEqualObjects(b.state.itemIDByScriptKey[[self scriptKeyOf:b]], scriptIDs.firstObject);

	// An edit there comes back, in the same item.
	[self saveScript:@"SELECT 2;" on:b editedAt:1700000009000];
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([self scriptOf:a], @"SELECT 2;");
	XCTAssertEqualObjects([self liveItemIDsOfKind:@"queryscript"], scriptIDs);
}

- (void)testEmptiedScriptDeletesItem
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"SELECT 1;" on:a editedAt:1700000005000];
	[self sync:a];
	SPScriptsMac *b = [self macWithFavorites:nil];
	[self sync:b];
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");

	[self saveScript:@"" on:a editedAt:0];
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
	XCTAssertEqual(a.state.itemIDByScriptKey.count, 0u);
	[self sync:b];
	XCTAssertNil([self scriptOf:b]);
	XCTAssertEqual(b.state.itemIDByScriptKey.count, 0u);

	// A favorite without a script has no item; a new script makes one again.
	[self saveScript:@"SELECT 3;" on:b editedAt:1700000020000];
	[self sync:b];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 1u);
	[self sync:a];
	XCTAssertEqualObjects([self scriptOf:a], @"SELECT 3;");
}

- (void)testBothEditedLaterWinsLoserBackedUp
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"v0" on:a editedAt:1700000001000];
	[self sync:a];
	SPScriptsMac *b = [self macWithFavorites:nil];
	[self sync:b];
	NSString *itemID = [self liveItemIDsOfKind:@"queryscript"].firstObject;

	// b's edit is later: it wins on b, a's goes to b's backups; a then takes b's.
	[self saveScript:@"A-edit" on:a editedAt:1700000010000];
	[self saveScript:@"B-edit" on:b editedAt:1700000020000];
	[self sync:a];
	[self sync:b];
	XCTAssertEqualObjects([self scriptOf:b], @"B-edit");
	XCTAssertEqualObjects([self serverPayload:itemID][@"text"], @"B-edit");
	XCTAssertEqualObjects([self serverPayload:itemID][@"editedAt"], @1700000020000);
	XCTAssertEqualObjects([self backupTextsOf:b name:itemID], @[@"A-edit"]);
	[self sync:a];
	XCTAssertEqualObjects([self scriptOf:a], @"B-edit");

	// a's edit is later: on b the local one loses and is backed up, a's is kept.
	[self saveScript:@"A-2" on:a editedAt:1700000040000];
	[self saveScript:@"B-2" on:b editedAt:1700000030000];
	[self sync:a];
	[self sync:b];
	XCTAssertEqualObjects([self scriptOf:b], @"A-2");
	XCTAssertEqualObjects([self serverPayload:itemID][@"text"], @"A-2");
	XCTAssertTrue([[self backupTextsOf:b name:itemID] containsObject:@"B-2"]);
	[self sync:a];
	XCTAssertEqualObjects([self scriptOf:a], @"A-2");
	XCTAssertEqualObjects([self liveItemIDsOfKind:@"queryscript"], @[itemID]);
}

- (void)testScriptsOffDeletesItemsKeepsFiles
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"SELECT 1;" on:a editedAt:1700000005000];
	[self sync:a];
	SPScriptsMac *b = [self macWithFavorites:nil];
	[self sync:b];
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");

	a.state.syncQueryScripts = NO;
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
	XCTAssertEqual([self liveItemIDsOfKind:@"connection"].count, 1u);
	XCTAssertEqualObjects([self scriptOf:a], @"SELECT 1;");
	[self sync:b];
	XCTAssertFalse(b.state.syncQueryScripts);
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");

	// While off, edits stay local.
	[self saveScript:@"SELECT 2;" on:a editedAt:1700000009000];
	[self sync:a];
	[self sync:b];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");
}

/// A signed-in API of another device (a tablet), straight on the fake server. Call on a background thread.
- (SPSyncAPI *)otherDeviceAPI
{
	SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[_server transport]];
	NSError *e = nil;
	XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Tablet" error:&e], @"%@", e);
	return api;
}

- (void)testScriptsOffDeletesOnlyAfterSettingsSayOff
{
	// a turns scripts off, but its settings PUT meets a 409 (the tablet wrote settings between a's pull and push).
	// No queryscript tombstone may exist while the server's settings still say on; b, syncing right then, keeps its file.
	__block BOOL raceSettings = NO, violation = NO;
	__block SPScriptsMac *b = nil;
	SPSyncTransport inner = [_server transport];
	__weak SPSyncQueryScriptTests *weakSelf = self;
	SPSyncTransport transport = ^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		SPSyncQueryScriptTests *me = weakSelf;
		NSString *path = request.URL.path;
		if (raceSettings && [request.HTTPMethod isEqualToString:@"PUT"] && [path hasSuffix:SPSyncSettingsItemID]) {
			raceSettings = NO;
			SPSyncAPI *tablet = [me otherDeviceAPI];
			NSDictionary *settings = @{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @YES, @"tablet": @"was here"};
			NSData *json = [NSJSONSerialization dataWithJSONObject:settings options:0 error:NULL];
			NSString *ct = [SPSyncCrypto encryptPayload:json vaultKey:me->_vaultKey itemID:SPSyncSettingsItemID kind:@"settings"];
			long long version = [me->_server.itemsByID[SPSyncSettingsItemID][@"version"] longLongValue];
			NSError *e = nil;
			XCTAssertNotNil([tablet putItemWithID:SPSyncSettingsItemID kind:@"settings" ciphertext:ct ifMatch:version error:&e], @"%@", e);
		}
		if ([request.HTTPMethod isEqualToString:@"DELETE"]) {
			NSString *itemID = path.lastPathComponent;
			if ([me->_server.itemsByID[itemID][@"kind"] isEqual:@"queryscript"]) {
				if ([[me serverPayload:SPSyncSettingsItemID][@"syncQueryScripts"] boolValue]) violation = YES;
				inner(request, ^(NSHTTPURLResponse *response, NSData *data, NSError *error) {
					NSError *be = nil; // b syncs right after the tombstone lands
					if (b) XCTAssertTrue([b.engine syncOnce:&be], @"%@", be);
					completion(response, data, error);
				});
				return;
			}
		}
		inner(request, completion);
	};
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]] transport:transport];
	[self saveScript:@"SELECT 1;" on:a editedAt:1700000005000];
	[self sync:a];
	b = [self macWithFavorites:nil];
	[self sync:b];
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");

	a.state.syncQueryScripts = NO;
	raceSettings = YES;
	[self sync:a];
	XCTAssertFalse(raceSettings, @"the tablet's settings write happened");
	XCTAssertFalse(violation, @"a queryscript tombstone appeared while the server's settings said on");
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");

	// Converged: settings off, items gone, every Mac keeps its file.
	[self sync:a]; [self sync:b]; [self sync:a];
	XCTAssertEqualObjects([self serverPayload:SPSyncSettingsItemID][@"syncQueryScripts"], @NO);
	XCTAssertEqualObjects([self serverPayload:SPSyncSettingsItemID][@"tablet"], @"was here");
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
	XCTAssertFalse(b.state.syncQueryScripts);
	XCTAssertEqualObjects([self scriptOf:a], @"SELECT 1;");
	XCTAssertEqualObjects([self scriptOf:b], @"SELECT 1;");
}

- (void)testDuplicateItemsForOneFavoriteConverge
{
	// Two devices created an item for the same favorite before seeing each other's: every Mac ends on one item (the
	// smallest id) with the later text; the other text is kept in a backup.
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"from-a" on:a editedAt:1700000010000];
	[self sync:a];
	SPScriptsMac *b = [self macWithFavorites:nil];
	[self sync:b];
	NSString *first = [self liveItemIDsOfKind:@"queryscript"].firstObject;
	NSString *connID = [self liveItemIDsOfKind:@"connection"].firstObject;
	NSString *other = [first isEqualToString:@"00000000-0000-4000-8000-0000000000ff"] ? @"ffffffff-0000-4000-8000-0000000000ff" : @"00000000-0000-4000-8000-0000000000ff";
	NSDictionary *payload = @{@"schema": @1, @"connection": connID, @"text": @"from-elsewhere", @"editedAt": @1700000020000};
	[self onBackground:^{
		SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[self->_server transport]];
		NSError *e = nil;
		XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Tablet" error:&e], @"%@", e);
		NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
		NSString *ct = [SPSyncCrypto encryptPayload:json vaultKey:self->_vaultKey itemID:other kind:@"queryscript"];
		XCTAssertNotNil([api putItemWithID:other kind:@"queryscript" ciphertext:ct ifMatch:0 error:&e], @"%@", e);
	}];
	[self sync:a]; [self sync:b]; [self sync:a]; [self sync:b];
	NSString *keep = [first compare:other] == NSOrderedAscending ? first : other;
	XCTAssertEqualObjects([self liveItemIDsOfKind:@"queryscript"], @[keep]);
	XCTAssertEqualObjects([self serverPayload:keep][@"text"], @"from-elsewhere");
	XCTAssertEqualObjects([self scriptOf:a], @"from-elsewhere");
	XCTAssertEqualObjects([self scriptOf:b], @"from-elsewhere");
	XCTAssertEqualObjects(a.state.itemIDByScriptKey[[self scriptKeyOf:a]], keep);
	XCTAssertEqualObjects(b.state.itemIDByScriptKey[[self scriptKeyOf:b]], keep);
}

- (void)testDeletedFavoriteDeletesItsScriptItem
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"SELECT 1;" on:a editedAt:1700000005000];
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 1u);
	// Removing the account's only favorite is asked about (the outgoing deletion guard): the answer is Remove
	SPScriptsRemovalApprover *approver = [[SPScriptsRemovalApprover alloc] init];
	a.engine.delegate = approver;
	a.store.section = @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[]};
	[self sync:a];
	XCTAssertEqual(approver.removalAsks, 1);
	XCTAssertEqual([self liveItemIDsOfKind:@"connection"].count, 0u);
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
}

#pragma mark - Autosaver

- (void)testAutosaverBacksUpArrivedScriptItOverwrites
{
	SPQueryScriptStore *store = [[SPQueryScriptStore alloc] initWithDirectoryURL:[_root URLByAppendingPathComponent:@"Editor Scripts" isDirectory:YES]];
	XCTAssertTrue([store saveScript:@"one" forKey:@"k" error:NULL]);
	NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
	SPQueryScriptAutosaver *autosaver = [[SPQueryScriptAutosaver alloc] initWithTextView:textView store:store key:@"k"];
	autosaver.delay = 60;
	NSMutableArray *backups = [NSMutableArray array];
	autosaver.backupText = ^(NSString *text, NSString *key) { [backups addObject:@[text, key]]; };
	XCTAssertTrue([autosaver loadIntoEmptyEditorUsing:nil]);

	// An ordinary edit and save: nothing to back up (the file held what the editor had loaded).
	[textView setSelectedRange:NSMakeRange(textView.string.length, 0)];
	[textView insertText:@" two" replacementRange:textView.selectedRange];
	[autosaver saveIfEdited];
	XCTAssertEqual(backups.count, 0u);

	// An unsaved edit, then a script arrives: the editor keeps its text, the arrived one is backed up before the save.
	[textView insertText:@" three" replacementRange:NSMakeRange(textView.string.length, 0)];
	XCTAssertTrue([store saveScript:@"ARRIVED" forKey:@"k" error:NULL]);
	[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidChangeExternallyNotification object:nil userInfo:@{@"key": @"k"}];
	XCTAssertEqualObjects(textView.string, @"one two three");
	[autosaver saveIfEdited];
	XCTAssertEqualObjects([store scriptForKey:@"k"], @"one two three");
	XCTAssertEqualObjects(backups, (@[@[@"ARRIVED", @"k"]]));

	// Text set by code (never saved), edited, saved over an arrived script: backed up too.
	[textView setString:@"BY CODE"];
	XCTAssertTrue([store saveScript:@"ARRIVED 2" forKey:@"k" error:NULL]);
	[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidChangeExternallyNotification object:nil userInfo:@{@"key": @"k"}];
	[textView insertText:@"!" replacementRange:NSMakeRange(textView.string.length, 0)];
	[autosaver saveIfEdited];
	XCTAssertEqualObjects([store scriptForKey:@"k"], @"BY CODE!");
	XCTAssertEqualObjects(backups.lastObject, (@[@"ARRIVED 2", @"k"]));
	XCTAssertEqual(backups.count, 2u);
	[autosaver invalidate];
	XCTAssertNil(autosaver.backupText);

	// An autosaver without its own handler uses the class-wide one current at save time (the sync service sets it while
	// scripts sync, nil while sync is off): an editor opened before sign-in gets it, and none once sync is off.
	SPQueryScriptAutosaver *next = [[SPQueryScriptAutosaver alloc] initWithTextView:textView store:store key:@"k"];
	next.delay = 60;
	XCTAssertNil(next.backupText);
	NSMutableArray *classBackups = [NSMutableArray array];
	[SPQueryScriptAutosaver setDefaultBackupText:^(NSString *text, NSString *key) { [classBackups addObject:text]; }];
	XCTAssertTrue([store saveScript:@"ARRIVED 3" forKey:@"k" error:NULL]);
	[textView insertText:@"?" replacementRange:NSMakeRange(textView.string.length, 0)];
	[next saveIfEdited];
	XCTAssertEqualObjects(classBackups, @[@"ARRIVED 3"]);

	[SPQueryScriptAutosaver setDefaultBackupText:nil];
	XCTAssertTrue([store saveScript:@"ARRIVED 4" forKey:@"k" error:NULL]);
	[textView insertText:@"?" replacementRange:NSMakeRange(textView.string.length, 0)];
	[next saveIfEdited];
	XCTAssertEqual(classBackups.count, 1u);
	[next invalidate];
}

- (void)testAutosaverReloadsOnlyWhenUnedited
{
	SPQueryScriptStore *store = [[SPQueryScriptStore alloc] initWithDirectoryURL:[_root URLByAppendingPathComponent:@"Editor Scripts" isDirectory:YES]];
	XCTAssertTrue([store saveScript:@"one" forKey:@"k" error:NULL]);
	NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
	SPQueryScriptAutosaver *autosaver = [[SPQueryScriptAutosaver alloc] initWithTextView:textView store:store key:@"k"];
	autosaver.delay = 60;
	XCTAssertTrue([autosaver loadIntoEmptyEditorUsing:nil]);
	XCTAssertEqualObjects(textView.string, @"one");
	void (^arrive)(NSString *, NSString *) = ^(NSString *script, NSString *key) {
		if (script) XCTAssertTrue([store saveScript:script forKey:key error:NULL]);
		[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidChangeExternallyNotification object:nil userInfo:@{@"key": key}];
	};

	// Unedited since loaded: replaced, and the replacement isn't an edit (nothing saved over a later write).
	arrive(@"two", @"k");
	XCTAssertEqualObjects(textView.string, @"two");
	XCTAssertTrue([store saveScript:@"written later" forKey:@"k" error:NULL]);
	[autosaver saveIfEdited];
	XCTAssertEqualObjects([store scriptForKey:@"k"], @"written later");
	arrive(nil, @"k");
	XCTAssertEqualObjects(textView.string, @"written later");

	// Another key: untouched.
	arrive(@"other", @"other key");
	XCTAssertEqualObjects(textView.string, @"written later");

	// Edited and not saved yet: the local text stays, and its save makes it the later edit.
	[textView setSelectedRange:NSMakeRange(textView.string.length, 0)];
	[textView insertText:@" + mine" replacementRange:textView.selectedRange];
	arrive(@"three", @"k");
	XCTAssertEqualObjects(textView.string, @"written later + mine");
	[autosaver saveIfEdited];
	XCTAssertEqualObjects([store scriptForKey:@"k"], @"written later + mine");

	// Saved since: unedited again, so the next one replaces it; an emptied script empties the editor.
	arrive(@"four", @"k");
	XCTAssertEqualObjects(textView.string, @"four");
	XCTAssertTrue([store saveScript:@"" forKey:@"k" error:NULL]);
	arrive(nil, @"k");
	XCTAssertEqualObjects(textView.string, @"");

	// Text set by code (a "Run in new tab" or an spf file), never loaded or saved: kept.
	[textView setString:@"SET BY CODE"];
	arrive(@"five", @"k");
	XCTAssertEqualObjects(textView.string, @"SET BY CODE");

	// A custom replacement is used; after invalidate nothing changes.
	[textView setString:@""];
	__block NSUInteger replaced = 0;
	autosaver.replaceText = ^(NSString *script) { replaced++; [textView setString:script]; };
	arrive(@"six", @"k");
	XCTAssertEqual(replaced, 1u);
	XCTAssertEqualObjects(textView.string, @"six");
	[autosaver invalidate];
	XCTAssertNil(autosaver.replaceText);
	arrive(@"seven", @"k");
	XCTAssertEqualObjects(textView.string, @"six");
}

#pragma mark - Turned off and on again elsewhere

- (void)testScriptsTurnedOffAndOnElsewhereWhileThisMacDidntSyncAreKept
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"select 1" on:a editedAt:1700000005000];
	[self sync:a];
	SPScriptsMac *b = [self macWithFavorites:nil];
	[self sync:b];
	XCTAssertEqualObjects([self scriptOf:b], @"select 1");
	b.state.syncQueryScripts = NO;
	[self sync:b];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
	// A third device turns scripts on again; a hasn't synced since
	SPScriptsMac *c = [self macWithFavorites:nil];
	[self sync:c];
	XCTAssertFalse(c.state.syncQueryScripts);
	c.state.syncQueryScripts = YES;
	[self sync:c];

	[self sync:a];
	XCTAssertEqualObjects([self scriptOf:a], @"select 1", @"the removals from turning scripts off don't empty a's script");
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 1u);
	[self sync:c];
	XCTAssertEqualObjects([self scriptOf:c], @"select 1");
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 1u);
}

- (void)testAnEpochChangeWithNothingDeletedKeepsTheScriptAndAnEmptyingHere
{
	SPScriptsMac *a = [self macWithFavorites:@[[self mysqlFavorite]]];
	[self saveScript:@"select 1" on:a editedAt:1700000005000];
	[self sync:a];
	[self sync:a];
	NSArray *ids = [self liveItemIDsOfKind:@"queryscript"];
	XCTAssertEqual(ids.count, 1u);
	XCTAssertNotNil(a.state.scriptsEpoch);
	// An older build rewrites the settings without the epochs
	NSDictionary *item = _server.itemsByID[SPSyncSettingsItemID];
	NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"schema": @1, @"syncPasswords": @NO, @"syncQueryScripts": @YES} options:0 error:NULL];
	NSString *ciphertext = [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:SPSyncSettingsItemID kind:@"settings"];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([[self otherDeviceAPI] putItemWithID:SPSyncSettingsItemID kind:@"settings" ciphertext:ciphertext ifMatch:[item[@"version"] longLongValue] error:&e], @"%@", e);
	}];
	[self sync:a];
	XCTAssertEqualObjects([self scriptOf:a], @"select 1");
	XCTAssertEqualObjects([self liveItemIDsOfKind:@"queryscript"], ids, @"the same item, nothing doubled");
	// Then emptied here: the item goes
	[self saveScript:@"" on:a editedAt:1700000009000];
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"queryscript"].count, 0u);
	XCTAssertEqualObjects([self scriptOf:a] ?: @"", @"");
}

@end
