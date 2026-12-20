//
//  SPSyncKeyFilesTests.m
//  Task 8: SSH key files <-> keyfile items. Only temp files; never the owner's ~/.ssh.
//

#import <XCTest/XCTest.h>
#import <sys/stat.h>
#import "../Source/Sync/SPSyncKeyFiles.h"
#import "../Source/Sync/SPSyncEngine.h"
#import "../Source/Sync/SPSyncAPI.h"
#import "../Source/Sync/SPSyncCrypto.h"
#import "../Source/Sync/SPSyncState.h"
#import "../Source/Sync/SPSyncPayloads.h"
#import "SPSyncFakeServer.h"

@interface SPKeyFilesStore : NSObject <SPSyncLocalStore>
@property (atomic, copy) NSDictionary *section;
@property (nonatomic, strong) NSURL *fileURL;
@property (atomic, copy) NSArray<NSString *> *defaultKeys;
@end
@implementation SPKeyFilesStore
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
- (NSArray<NSString *> *)defaultSSHKeyPaths { @synchronized (self) { return _defaultKeys ?: @[]; } }
- (BOOL)applyDefaultSSHKeyPaths:(NSArray<NSString *> *)paths ifUnchangedSince:(NSArray<NSString *> *)readPaths
{
	@synchronized (self) {
		if (![(_defaultKeys ?: @[]) isEqualToArray:readPaths]) return NO;
		_defaultKeys = [paths copy];
		return YES;
	}
}
@end

@interface SPKeyFilesMac : NSObject
@property (nonatomic, strong) SPSyncState *state;
@property (nonatomic, strong) SPKeyFilesStore *store;
@property (nonatomic, strong) SPSyncEngine *engine;
@property (nonatomic, strong) NSURL *keysDir;
@end
@implementation SPKeyFilesMac
@end

@interface SPSyncKeyFilesTests : XCTestCase
@end

@implementation SPSyncKeyFilesTests
{
	NSURL *_root;
	SPSyncKeyFiles *_kf;
	SPSyncFakeServer *_server;
	NSData *_vaultKey;
	NSInteger _macs;
	long long _clock;
}

- (void)setUp
{
	_root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"SPSyncKeyFilesTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:_root withIntermediateDirectories:YES attributes:nil error:NULL];
	_kf = [[SPSyncKeyFiles alloc] initWithKeysDirectory:[_root URLByAppendingPathComponent:@"Keys"]];
	_clock = 1700000000000;
}

- (void)tearDown { [[NSFileManager defaultManager] removeItemAtURL:_root error:NULL]; }

- (NSString *)writeFile:(NSString *)name content:(NSString *)content
{
	NSString *dir = [_root.path stringByAppendingPathComponent:@"src"];
	[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	NSString *path = [dir stringByAppendingPathComponent:name];
	[content writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return path;
}

- (NSDictionary *)payloadName:(NSString *)name content:(NSString *)content macPath:(NSString *)macPath
{
	return @{@"schema": @1, @"name": name, @"macPath": macPath, @"passphrase": @"",
	         @"content": [[content dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]};
}

static mode_t ModeOf(NSString *path) { struct stat st; return stat(path.fileSystemRepresentation, &st) == 0 ? (st.st_mode & 0777) : 0; }

#pragma mark - SPSyncKeyFiles

- (void)testUploadReadsKeyFile
{
	NSString *path = [self writeFile:@"id_test" content:@"KEY-BYTES\n"];
	NSDictionary *p = [_kf payloadForKeyPath:path passphrase:@"secret"];
	XCTAssertEqualObjects(p[@"schema"], @1);
	XCTAssertEqualObjects(p[@"name"], @"id_test");
	XCTAssertEqualObjects(p[@"macPath"], path);
	XCTAssertEqualObjects(p[@"passphrase"], @"secret");
	XCTAssertEqualObjects([[NSData alloc] initWithBase64EncodedString:p[@"content"] options:0], [@"KEY-BYTES\n" dataUsingEncoding:NSUTF8StringEncoding]);
	XCTAssertEqualObjects([_kf payloadForKeyPath:path passphrase:nil][@"passphrase"], @"");
	XCTAssertNil([_kf payloadForKeyPath:[_root.path stringByAppendingPathComponent:@"missing"] passphrase:nil]);
	NSString *big = [self writeFile:@"big" content:[@"" stringByPaddingToLength:65 * 1024 withString:@"x" startingAtIndex:0]];
	XCTAssertNil([_kf payloadForKeyPath:big passphrase:nil]);
	NSString *edge = [self writeFile:@"edge" content:[@"" stringByPaddingToLength:64 * 1024 withString:@"x" startingAtIndex:0]];
	XCTAssertNotNil([_kf payloadForKeyPath:edge passphrase:nil]);
}

- (void)testArrivingKeyWithExistingIdenticalPathIsReused
{
	NSString *path = [self writeFile:@"id_same" content:@"SAME"];
	NSDictionary *p = [self payloadName:@"id_same" content:@"SAME" macPath:path];
	XCTAssertEqualObjects([_kf localPathForPayload:p], path);
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[_root.path stringByAppendingPathComponent:@"Keys"]]); // nothing written
	// A path that exists with other content is not reused.
	NSDictionary *other = [self payloadName:@"id_same" content:@"OTHER" macPath:path];
	NSString *local = [_kf localPathForPayload:other];
	XCTAssertNotEqualObjects(local, path);
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL], @"SAME");
	// Asking twice for the same key doesn't write a second copy.
	XCTAssertEqualObjects([_kf localPathForPayload:other], local);
}

- (void)testArrivingKeyIsWrittenWith0600
{
	NSDictionary *p = [self payloadName:@"id_new" content:@"NEW-KEY" macPath:@"/nonexistent-elsewhere/id_new"];
	NSString *local = [_kf localPathForPayload:p];
	XCTAssertEqualObjects(local, [[_root.path stringByAppendingPathComponent:@"Keys"] stringByAppendingPathComponent:@"id_new"]);
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:local encoding:NSUTF8StringEncoding error:NULL], @"NEW-KEY");
	XCTAssertEqual(ModeOf(local), (mode_t)0600);
	XCTAssertEqual(ModeOf([_root.path stringByAppendingPathComponent:@"Keys"]), (mode_t)0700);
	// A hostile name can't leave the folder.
	NSString *evil = [_kf localPathForPayload:[self payloadName:@"../../evil" content:@"E" macPath:@"/nonexistent/x"]];
	XCTAssertEqualObjects(evil.stringByDeletingLastPathComponent, [_root.path stringByAppendingPathComponent:@"Keys"]);
	NSDictionary *bad = @{@"name": @"x", @"content": @"!!!not base64"};
	XCTAssertNil([_kf localPathForPayload:bad]);
}

- (void)testNameClashGetsSuffix
{
	NSString *keys = [_root.path stringByAppendingPathComponent:@"Keys"];
	NSString *a = [_kf localPathForPayload:[self payloadName:@"id_rsa" content:@"ONE" macPath:@"/nope/a"]];
	NSString *b = [_kf localPathForPayload:[self payloadName:@"id_rsa" content:@"TWO" macPath:@"/nope/b"]];
	NSString *c = [_kf localPathForPayload:[self payloadName:@"id_rsa" content:@"THREE" macPath:@"/nope/c"]];
	XCTAssertEqualObjects(a, [keys stringByAppendingPathComponent:@"id_rsa"]);
	XCTAssertEqualObjects(b, [keys stringByAppendingPathComponent:@"id_rsa-2"]);
	XCTAssertEqualObjects(c, [keys stringByAppendingPathComponent:@"id_rsa-3"]);
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:b encoding:NSUTF8StringEncoding error:NULL], @"TWO");
	XCTAssertEqual(ModeOf(b), (mode_t)0600);
	// The same key again maps to its earlier copy.
	XCTAssertEqualObjects([_kf localPathForPayload:[self payloadName:@"id_rsa" content:@"TWO" macPath:@"/nope/z"]], b);
}

#pragma mark - Engine

- (void)onBackground:(void (^)(void))block
{
	XCTestExpectation *done = [self expectationWithDescription:@"background"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(); [done fulfill]; });
	[self waitForExpectationsWithTimeout:60 handler:nil];
}

- (SPKeyFilesMac *)macWithSection:(NSDictionary *)section
{
	SPKeyFilesMac *mac = [[SPKeyFilesMac alloc] init];
	NSURL *dir = [_root URLByAppendingPathComponent:[NSString stringWithFormat:@"mac%ld", (long)++_macs]];
	[[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[_server transport]];
	[self onBackground:^{
		NSError *e = nil;
		XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&e], @"%@", e);
	}];
	NSError *e = nil;
	mac.state = [SPSyncState stateInDirectory:[dir URLByAppendingPathComponent:@"Sync"] vaultKey:_vaultKey error:&e];
	XCTAssertNotNil(mac.state, @"%@", e);
	mac.store = [[SPKeyFilesStore alloc] init];
	mac.store.fileURL = [dir URLByAppendingPathComponent:@"Favorites.plist"];
	mac.store.section = section;
	[@{@"Favorites Root": section ?: @{}} writeToURL:mac.store.fileURL atomically:YES];
	mac.keysDir = [dir URLByAppendingPathComponent:@"Keys"];
	mac.engine = [[SPSyncEngine alloc] initWithAPI:api state:mac.state vaultKey:_vaultKey localStore:mac.store
	                                       backups:[[SPSyncBackups alloc] initWithDirectory:[dir URLByAppendingPathComponent:@"Backups"]] delegate:nil];
	mac.engine.keyFiles = [[SPSyncKeyFiles alloc] initWithKeysDirectory:mac.keysDir];
	__weak SPSyncKeyFilesTests *weakSelf = self;
	mac.engine.clock = ^long long { SPSyncKeyFilesTests *s = weakSelf; @synchronized (s) { return s ? (s->_clock += 1000) : 0; } };
	return mac;
}

- (void)sync:(SPKeyFilesMac *)mac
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

- (NSDictionary *)onlyFavoriteOf:(SPKeyFilesMac *)mac
{
	return [SPSyncPayloads favoritesByLocalKeyInSection:mac.store.section].allValues.firstObject;
}

- (void)newAccount
{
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

- (void)testPasswordsOffKeepsEachMacsKeyPath
{
	[self newAccount];
	NSString *keyPath = [self writeFile:@"id_off" content:@"OFF-KEY"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": keyPath};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	NSString *moved = [keyPath stringByAppendingString:@".moved"];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:keyPath toPath:moved error:NULL]);
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:moved toPath:keyPath error:NULL]);
	NSString *bPath = [self onlyFavoriteOf:b][@"sshKeyLocation"];
	XCTAssertEqualObjects(bPath, [b.keysDir.path stringByAppendingPathComponent:@"id_off"]);

	a.state.syncPasswords = NO;
	[self sync:a]; [self sync:b]; [self sync:a]; [self sync:b]; [self sync:a];
	XCTAssertFalse(b.state.syncPasswords);
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocation"], keyPath);
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocation"], bPath);
}

- (void)testUndecryptablePassKeepsKeyPathMark
{
	[self newAccount];
	NSString *keyPath = [self writeFile:@"id_mark" content:@"MARK-KEY"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": keyPath};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	a.state.syncPasswords = NO;
	[self sync:a];
	NSString *connID = [self liveItemIDsOfKind:@"connection"].firstObject;
	NSDictionary *mark = a.state.keyPathsStripped[connID];
	XCTAssertEqualObjects(mark[@"sshKeyLocation"], keyPath);

	// Another device writes the item with a key this Mac can't decrypt: frozen, and the mark stays.
	long long version = [_server.itemsByID[connID][@"version"] longLongValue];
	[self onBackground:^{
		SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[self->_server transport]];
		NSError *e = nil;
		XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Other" error:&e], @"%@", e);
		NSString *ct = [SPSyncCrypto encryptPayload:[@"{\"schema\":1}" dataUsingEncoding:NSUTF8StringEncoding] vaultKey:[SPSyncCrypto newVaultKey] itemID:connID kind:@"connection"];
		XCTAssertNotNil([api putItemWithID:connID kind:@"connection" ciphertext:ct ifMatch:version error:&e], @"%@", e);
	}];
	[self sync:a];
	XCTAssertNotNil(a.state.lastError);
	XCTAssertEqualObjects(a.state.keyPathsStripped[connID], mark);
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocation"], keyPath);
}

/// Another device writing a connection payload (as Sequel Plus for Android does), with the fields and keyFile given.
- (void)otherDeviceWritesConnection:(NSString *)connID change:(void (^)(NSMutableDictionary *payload, NSMutableDictionary *fields, NSMutableDictionary *times))change
{
	NSMutableDictionary *payload = [[self serverPayload:connID] mutableCopy];
	NSMutableDictionary *fields = [payload[@"fields"] mutableCopy];
	NSMutableDictionary *times = [payload[@"fieldTimes"] mutableCopy] ?: [NSMutableDictionary dictionary];
	change(payload, fields, times);
	payload[@"fields"] = fields;
	payload[@"fieldTimes"] = times;
	NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
	long long version = [_server.itemsByID[connID][@"version"] longLongValue];
	[self onBackground:^{
		SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[self->_server transport]];
		NSError *e = nil;
		XCTAssertNotNil([api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Tablet" error:&e], @"%@", e);
		XCTAssertNotNil([api putItemWithID:connID kind:@"connection" ciphertext:[SPSyncCrypto encryptPayload:json vaultKey:self->_vaultKey itemID:connID kind:@"connection"] ifMatch:version error:&e], @"%@", e);
	}];
}

/// An earlier Sequel Plus for Android read a keyed favorite (path left out of its fields) as using the Default Keys and
/// wrote keyFile null back, the key still on in its fields. That null names no key: this Mac, whose favorite still uses
/// a readable key file, sends its keyfile item again (the account was stuck at null before).
- (void)testKeyFileNulledElsewhereWithTheKeyStillOnIsSentAgain
{
	[self newAccount];
	NSString *keyPath = [self writeFile:@"bastion.pem" content:@"BASTION-KEY"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": keyPath};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	NSString *connID = [self liveItemIDsOfKind:@"connection"].firstObject;
	NSString *keyID = [self liveItemIDsOfKind:@"keyfile"].firstObject;
	XCTAssertEqualObjects([self serverPayload:connID][@"keyFile"], keyID);
	XCTAssertNil([self serverPayload:connID][@"fields"][@"sshKeyLocation"], @"the path is per Mac");

	[self otherDeviceWritesConnection:connID change:^(NSMutableDictionary *payload, NSMutableDictionary *fields, NSMutableDictionary *times) {
		payload[@"keyFile"] = [NSNull null];
		times[@"keyFile"] = @(self->_clock + 10000000);
	}];
	[self sync:a];

	XCTAssertEqualObjects([self serverPayload:connID][@"keyFile"], keyID);
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocation"], keyPath);
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocationEnabled"], @YES);
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	[self assertNoWritesSince:start];
}

/// The key turned off elsewhere (Default Keys chosen on a tablet: sshKeyLocationEnabled off, keyFile null) still wins.
- (void)testKeyTurnedOffElsewhereIsKept
{
	[self newAccount];
	NSString *keyPath = [self writeFile:@"bastion.pem" content:@"BASTION-KEY"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": keyPath};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	NSString *connID = [self liveItemIDsOfKind:@"connection"].firstObject;

	[self otherDeviceWritesConnection:connID change:^(NSMutableDictionary *payload, NSMutableDictionary *fields, NSMutableDictionary *times) {
		payload[@"keyFile"] = [NSNull null];
		fields[@"sshKeyLocationEnabled"] = @0;
		times[@"keyFile"] = @(self->_clock + 10000000);
		times[@"sshKeyLocationEnabled"] = @(self->_clock + 10000000);
	}];
	[self sync:a];

	XCTAssertEqualObjects([self serverPayload:connID][@"keyFile"], [NSNull null]);
	XCTAssertFalse([[self onlyFavoriteOf:a][@"sshKeyLocationEnabled"] boolValue]);
}

- (void)testFavoriteWithoutKeyFileItemKeepsItsPathInFields
{
	[self newAccount];
	NSString *missing = [_root.path stringByAppendingPathComponent:@"no-such-key"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": missing};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 0u);
	NSDictionary *fields = [self serverPayload:[self liveItemIDsOfKind:@"connection"].firstObject][@"fields"];
	XCTAssertEqualObjects(fields[@"sshKeyLocation"], missing);
	XCTAssertEqualObjects(fields[@"sshKeyLocationEnabled"], @YES);
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocation"], missing);
}

- (void)testHoldsKeyIgnoresNonRegularAndOversizedFiles
{
	NSDictionary *p = [self payloadName:@"k" content:@"KEY" macPath:@"/nope"];
	NSString *dir = [_root.path stringByAppendingPathComponent:@"adir"];
	[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
	XCTAssertFalse([_kf path:dir holdsKeyOfPayload:p]);
	NSString *ok = [self writeFile:@"k" content:@"KEY"];
	XCTAssertTrue([_kf path:ok holdsKeyOfPayload:p]);

	// Rejected without hanging: (a) a FIFO, (b) a file over 64 KB whose first bytes are the key. (NSData already refuses
	// non-regular files, so this documents the outcome; it doesn't isolate readKeyAtPath:'s own type guard.)
	NSString *fifo = [_root.path stringByAppendingPathComponent:@"fifo"];
	XCTAssertEqual(mkfifo(fifo.fileSystemRepresentation, 0600), 0);
	NSString *big = [self writeFile:@"bigk" content:[@"KEY" stringByPaddingToLength:65 * 1024 withString:@"x" startingAtIndex:0]];
	__block BOOL fifoHolds = YES, bigHolds = YES;
	XCTestExpectation *done = [self expectationWithDescription:@"guarded reads return"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		fifoHolds = [self->_kf path:fifo holdsKeyOfPayload:p];
		bigHolds = [self->_kf path:big holdsKeyOfPayload:p];
		[done fulfill];
	});
	[self waitForExpectationsWithTimeout:5 handler:nil];
	XCTAssertFalse(fifoHolds);
	XCTAssertFalse(bigHolds);
}

- (void)testSymlinkedKeyIsReadAndNotRepointed
{
	NSString *target = [self writeFile:@"dotfiles_key" content:@"LINKED-KEY"];
	NSString *link = [_root.path stringByAppendingPathComponent:@"id_link"];
	XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:link withDestinationPath:target error:NULL]);
	NSDictionary *payload = [_kf payloadForKeyPath:link passphrase:nil];
	XCTAssertNotNil(payload);
	XCTAssertEqualObjects(payload[@"name"], @"id_link");
	XCTAssertTrue([_kf path:link holdsKeyOfPayload:payload]);

	[self newAccount];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": link};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 1u);
	[self sync:a];
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocation"], link);
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:a.keysDir.path]);
}

- (void)edit:(SPKeyFilesMac *)mac changes:(NSDictionary *)changes // NSNull removes a key
{
	NSDictionary *fav = [self onlyFavoriteOf:mac];
	NSMutableDictionary *m = [fav mutableCopy];
	for (NSString *k in changes) { if ([changes[k] isKindOfClass:[NSNull class]]) [m removeObjectForKey:k]; else m[k] = changes[k]; }
	mac.store.section = @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[m]};
}

- (NSDictionary *)plainFavorite
{
	return @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump"};
}

- (void)testAddingKeyPathSyncsInFavoritesOnly
{
	[self newAccount];
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[[self plainFavorite]]}];
	[self sync:a];
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	[self edit:a changes:@{@"sshKeyLocationEnabled": @YES, @"sshKeyLocation": @"/Users/a/.ssh/id_x"}];
	[self sync:a]; [self sync:b];
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocation"], @"/Users/a/.ssh/id_x");
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocationEnabled"], @YES);
}

- (void)testRemovingKeyPathSyncsInFavoritesOnly
{
	[self newAccount];
	NSMutableDictionary *fav = [[self plainFavorite] mutableCopy];
	fav[@"sshKeyLocationEnabled"] = @YES; fav[@"sshKeyLocation"] = @"/Users/a/.ssh/id_x";
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	[self sync:a];
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocation"], @"/Users/a/.ssh/id_x");
	[self edit:a changes:@{@"sshKeyLocation": [NSNull null], @"sshKeyLocationEnabled": @NO}];
	[self sync:a]; [self sync:b];
	XCTAssertNil([self onlyFavoriteOf:b][@"sshKeyLocation"]);
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocationEnabled"], @NO);
}

- (void)testRepointAfterSwitchOffReachesOtherMac
{
	[self newAccount];
	NSString *keyPath = [self writeFile:@"id_re" content:@"RE-KEY"];
	NSMutableDictionary *fav = [[self plainFavorite] mutableCopy];
	fav[@"sshKeyLocationEnabled"] = @YES; fav[@"sshKeyLocation"] = keyPath;
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.state.syncPasswords = YES;
	[self sync:a];
	NSString *moved = [keyPath stringByAppendingString:@".moved"];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:keyPath toPath:moved error:NULL]);
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:moved toPath:keyPath error:NULL]);
	NSString *bPath = [self onlyFavoriteOf:b][@"sshKeyLocation"];
	a.state.syncPasswords = NO;
	[self sync:a]; [self sync:b]; [self sync:a]; [self sync:b];
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocation"], keyPath);
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocation"], bPath);
	// Now key paths sync like any field.
	[self edit:a changes:@{@"sshKeyLocation": @"/Users/a/.ssh/other"}];
	[self sync:a]; [self sync:b];
	XCTAssertEqualObjects([self onlyFavoriteOf:b][@"sshKeyLocation"], @"/Users/a/.ssh/other");
}

- (void)testEngineSyncsKeyFileOnlyWithPasswords
{
	[self newAccount];

	NSString *keyPath = [self writeFile:@"id_engine" content:@"ENGINE-KEY"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": keyPath};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	NSString *secretKey = [NSString stringWithFormat:@"SSH\n%@", keyPath];
	@synchronized (a.state.secretsLock) { a.state.secrets[secretKey] = @"pass-1"; }

	// Favorites only: no keyfile item, no keyFile field, the favorite keeps its path.
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 0u);
	XCTAssertEqual([self liveItemIDsOfKind:@"connection"].count, 1u);

	// Favorites and passwords: the key goes up once, the favorite refers to it.
	a.state.syncPasswords = YES;
	[self sync:a];
	NSArray *keyItems = [self liveItemIDsOfKind:@"keyfile"];
	XCTAssertEqual(keyItems.count, 1u);
	NSString *keyID = keyItems.firstObject;
	NSDictionary *kp = [self serverPayload:keyID];
	XCTAssertEqualObjects(kp[@"name"], @"id_engine");
	XCTAssertEqualObjects(kp[@"macPath"], keyPath);
	XCTAssertEqualObjects(kp[@"passphrase"], @"pass-1");
	XCTAssertEqualObjects([[NSString alloc] initWithData:[[NSData alloc] initWithBase64EncodedString:kp[@"content"] options:0] encoding:NSUTF8StringEncoding], @"ENGINE-KEY");
	NSString *connID = [self liveItemIDsOfKind:@"connection"].firstObject;
	XCTAssertEqualObjects([self serverPayload:connID][@"keyFile"], keyID);
	XCTAssertEqualObjects(a.state.itemIDByKeyPath[keyPath], keyID);

	// Quiet second pass.
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}

	// Another Mac gets the key as a file of its own, 0600, with the passphrase, and the favorite points at it.
	// (Both "Macs" share this disk: a's file is moved away so the key's macPath doesn't exist for b.)
	NSString *moved = [keyPath stringByAppendingString:@".moved"];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:keyPath toPath:moved error:NULL]);
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:moved toPath:keyPath error:NULL]);
	NSDictionary *bFav = [self onlyFavoriteOf:b];
	NSString *bPath = bFav[@"sshKeyLocation"];
	XCTAssertEqualObjects(bPath, [b.keysDir.path stringByAppendingPathComponent:@"id_engine"]);
	XCTAssertEqualObjects(bFav[@"sshKeyLocationEnabled"], @YES);
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:bPath encoding:NSUTF8StringEncoding error:NULL], @"ENGINE-KEY");
	XCTAssertEqual(ModeOf(bPath), (mode_t)0600);
	NSString *bSecretKey = [NSString stringWithFormat:@"SSH\n%@", bPath];
	NSString *bPass;
	@synchronized (b.state.secretsLock) { bPass = b.state.secrets[bSecretKey]; }
	XCTAssertEqualObjects(bPass, @"pass-1");
	XCTAssertEqualObjects(b.state.itemIDByKeyPath[bPath], keyID);

	// b's path doesn't flow back into a's favorite, and nothing churns.
	start = _server.requestLog.count;
	[self sync:b];
	[self sync:a];
	XCTAssertEqualObjects([self onlyFavoriteOf:a][@"sshKeyLocation"], keyPath);
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}

	// Back to favorites only: the keyfile item is deleted, files stay on disk.
	a.state.syncPasswords = NO;
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 0u);
	XCTAssertEqualObjects([self serverPayload:connID][@"keyFile"], [NSNull null], @"no key file: null");
	[self sync:b];
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:bPath]);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:keyPath]);
}

#pragma mark - Default Keys (one list for the account)

- (NSArray<NSString *> *)defaultKeyItemIDs
{
	NSMutableArray *ids = [NSMutableArray array];
	for (NSString *itemID in [self liveItemIDsOfKind:@"keyfile"]) if ([[self serverPayload:itemID][@"defaultKey"] boolValue]) [ids addObject:itemID];
	return ids;
}

- (NSDictionary *)defaultKeyPayloadNamed:(NSString *)name
{
	for (NSString *itemID in [self defaultKeyItemIDs]) if ([[self serverPayload:itemID][@"name"] isEqual:name]) return [self serverPayload:itemID];
	return nil;
}

- (void)assertNoWritesSince:(NSUInteger)start
{
	for (NSString *line in [_server.requestLog subarrayWithRange:NSMakeRange(start, _server.requestLog.count - start)]) {
		XCTAssertFalse([line hasPrefix:@"PUT"] || [line hasPrefix:@"DELETE"], @"%@", line);
	}
}

- (NSString *)passphraseOf:(SPKeyFilesMac *)mac path:(NSString *)path
{
	@synchronized (mac.state.secretsLock) { return mac.state.secrets[[@"SSH\n" stringByAppendingString:path]]; }
}

- (void)testDefaultKeysAreOneListForTheAccount
{
	[self newAccount];
	NSString *rsa = [self writeFile:@"id_rsa" content:@"DEFAULT-RSA"];
	NSString *ed = [self writeFile:@"id_ed25519" content:@"DEFAULT-ED"];
	SPKeyFilesMac *a = [self macWithSection:nil];
	a.store.defaultKeys = @[rsa, ed];
	@synchronized (a.state.secretsLock) { a.state.secrets[[@"SSH\n" stringByAppendingString:ed]] = @"ed-pass"; }

	// Favorites only: the list stays on this Mac
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 0u);

	// Favorites and passwords: each key goes up with its place and passphrase
	a.state.syncPasswords = YES;
	[self sync:a];
	XCTAssertEqual([self defaultKeyItemIDs].count, 2u);
	XCTAssertEqualObjects([self defaultKeyPayloadNamed:@"id_rsa"][@"defaultOrder"], @0);
	XCTAssertEqualObjects([self defaultKeyPayloadNamed:@"id_ed25519"][@"defaultOrder"], @1);
	XCTAssertEqualObjects([self defaultKeyPayloadNamed:@"id_ed25519"][@"passphrase"], @"ed-pass");
	XCTAssertEqualObjects([self defaultKeyPayloadNamed:@"id_rsa"][@"macPath"], rsa);
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	[self assertNoWritesSince:start];

	// Another Mac gets the same list (an identical file at the key's path is used as it is) and its passphrases
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqualObjects(b.store.defaultKeys, (@[rsa, ed]));
	XCTAssertEqualObjects([self passphraseOf:b path:ed], @"ed-pass");
	start = _server.requestLog.count;
	[self sync:b];
	[self sync:a];
	[self assertNoWritesSince:start];

	// Removed on one Mac: removed from the account and from the other Mac's list (the file stays)
	b.store.defaultKeys = @[ed];
	[self sync:b];
	XCTAssertEqual([self defaultKeyItemIDs].count, 1u);
	[self sync:a];
	XCTAssertEqualObjects(a.store.defaultKeys, (@[ed]));
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:rsa]);

	// Added on one Mac: joins the other's list at the end
	NSString *extra = [self writeFile:@"work_key" content:@"WORK-KEY"];
	a.store.defaultKeys = @[ed, extra];
	[self sync:a];
	[self sync:b];
	XCTAssertEqualObjects(b.store.defaultKeys, (@[ed, extra]));

	// Reordered on one Mac: the other follows
	b.store.defaultKeys = @[extra, ed];
	[self sync:b];
	XCTAssertEqualObjects([self defaultKeyPayloadNamed:@"work_key"][@"defaultOrder"], @0);
	[self sync:a];
	XCTAssertEqualObjects(a.store.defaultKeys, (@[extra, ed]));
	start = _server.requestLog.count;
	[self sync:a];
	[self sync:b];
	[self assertNoWritesSince:start];

	// Back to favorites only: the items go, each Mac keeps its list
	a.state.syncPasswords = NO;
	[self sync:a];
	[self sync:b];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 0u);
	XCTAssertEqualObjects(a.store.defaultKeys, (@[extra, ed]));
	XCTAssertEqualObjects(b.store.defaultKeys, (@[extra, ed]));
}

- (void)testDefaultKeyFromElsewhereIsWrittenToKeys
{
	[self newAccount];
	NSString *ed = [self writeFile:@"id_ed25519" content:@"A-ED"];
	SPKeyFilesMac *a = [self macWithSection:nil];
	a.store.defaultKeys = @[ed];
	a.state.syncPasswords = YES;
	[self sync:a];

	// b doesn't have a's file: the key is written to b's Keys folder (0600), never at a's path
	NSString *moved = [ed stringByAppendingString:@".moved"];
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:ed toPath:moved error:NULL]);
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:ed]);
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:moved toPath:ed error:NULL]);
	NSString *bPath = [b.keysDir.path stringByAppendingPathComponent:@"id_ed25519"];
	XCTAssertEqualObjects(b.store.defaultKeys, @[bPath]);
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:bPath encoding:NSUTF8StringEncoding error:NULL], @"A-ED");
	XCTAssertEqual(ModeOf(bPath), (mode_t)0600);

	// A key changed elsewhere is written to Keys/ again, never over the file here
	[@"A-ED-2" writeToFile:ed atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	[self sync:a];
	[self sync:b];
	XCTAssertEqual(b.store.defaultKeys.count, 1u);
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:b.store.defaultKeys.firstObject encoding:NSUTF8StringEncoding error:NULL], @"A-ED-2");
	XCTAssertEqualObjects([NSString stringWithContentsOfFile:bPath encoding:NSUTF8StringEncoding error:NULL], @"A-ED");
}

- (void)testDefaultKeyAlsoUsedByAFavoriteIsOneItem
{
	[self newAccount];
	NSString *ed = [self writeFile:@"id_ed25519" content:@"DEFAULT-ED"];
	NSDictionary *fav = @{@"id": @1, @"name": @"ssh", @"host": @"h", @"user": @"u", @"type": @2, @"sshHost": @"jump",
	                      @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": ed};
	SPKeyFilesMac *a = [self macWithSection:@{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[fav]}];
	a.store.defaultKeys = @[ed];
	a.state.syncPasswords = YES;
	[self sync:a];
	NSArray *keys = [self liveItemIDsOfKind:@"keyfile"];
	XCTAssertEqual(keys.count, 1u);
	XCTAssertEqualObjects([self serverPayload:keys.firstObject][@"defaultKey"], @YES);
	XCTAssertEqualObjects([self serverPayload:[self liveItemIDsOfKind:@"connection"].firstObject][@"keyFile"], keys.firstObject);
	NSUInteger start = _server.requestLog.count;
	[self sync:a];
	[self assertNoWritesSince:start];

	// Removed from the list, the favorite still uses it: it stays on the account as that favorite's key file
	a.store.defaultKeys = @[];
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 1u);
	XCTAssertEqualObjects([self serverPayload:keys.firstObject][@"defaultKey"], @NO);
	SPKeyFilesMac *b = [self macWithSection:nil];
	[self sync:b];
	XCTAssertEqualObjects(b.store.defaultKeys ?: @[], @[]);
	start = _server.requestLog.count;
	[self sync:a];
	[self assertNoWritesSince:start];
}

- (void)testSameKeyListedOnTwoMacsIsOneItem
{
	[self newAccount];
	NSString *ed = [self writeFile:@"id_ed25519" content:@"SHARED-ED"];
	NSString *copy = [self writeFile:@"id_ed25519_copy" content:@"SHARED-ED"];
	SPKeyFilesMac *a = [self macWithSection:nil];
	a.store.defaultKeys = @[ed];
	a.state.syncPasswords = YES;
	[self sync:a];

	SPKeyFilesMac *b = [self macWithSection:nil];
	b.store.defaultKeys = @[copy]; // the same key, elsewhere on b
	[self sync:b];
	[self sync:b];
	[self sync:a];
	XCTAssertEqual([self liveItemIDsOfKind:@"keyfile"].count, 1u, @"b's copy is a's key");
	XCTAssertEqualObjects(b.store.defaultKeys, @[copy]);
	XCTAssertEqualObjects(a.store.defaultKeys, @[ed]);
}

@end
