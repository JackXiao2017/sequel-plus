#import <XCTest/XCTest.h>
#import "SPSyncState.h"
#import "SPSyncCredentials.h"
#import "SPSyncCrypto.h"
#import <sys/stat.h>

@interface SPSyncStateTests : XCTestCase
@property (nonatomic, strong) NSURL *dir;
@end

@implementation SPSyncStateTests

- (void)setUp
{
	self.dir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[@"SPSyncStateTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:self.dir withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)tearDown
{
	[[NSFileManager defaultManager] removeItemAtURL:self.dir error:nil];
}

- (NSData *)key:(uint8_t)b
{
	NSMutableData *d = [NSMutableData dataWithLength:32];
	memset(d.mutableBytes, b, 32);
	return d;
}

- (void)testStateRoundTripsEncrypted
{
	NSError *err = nil;
	SPSyncState *s = [SPSyncState stateInDirectory:self.dir vaultKey:[self key:7] error:&err];
	XCTAssertNotNil(s, @"%@", err);
	XCTAssertFalse(s.firstSyncDone);
	s.serverURL = @"https://sync.example.com";
	s.email = @"a@b.c";
	s.accountID = @"acc";
	s.deviceID = @"dev";
	s.vaultGeneration = 3;
	s.accountVersion = 9007199254740993LL;
	s.syncPasswords = YES;
	s.syncQueryScripts = YES;
	s.firstSyncDone = YES;
	s.lastSyncAt = 1700000000123LL;
	s.lastError = @"boom";
	s.items[@"item-1"] = @{@"kind": @"connection", @"version": @4, @"base": @{@"name": @"Prod", @"port": @"5432"}};
	s.itemIDByLocalKey[@"mysql:12"] = @"item-1";
	s.itemIDByScriptKey[@"s1"] = @"item-2";
	s.itemIDByKeyPath[@"/Users/x/key.pem"] = @"item-3";
	s.secrets[@"Name\nacct"] = @"hunter2-plaintext";
	s.unreadableKeychainFavorites = @[@"mysql:5"];
	XCTAssertTrue([s save:&err], @"%@", err);

	NSURL *file = [self.dir URLByAppendingPathComponent:@"state.sps"];
	NSData *bytes = [NSData dataWithContentsOfURL:file];
	XCTAssertTrue(bytes.length > 0);
	XCTAssertTrue([bytes rangeOfData:[@"hunter2-plaintext" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, bytes.length)].location == NSNotFound);
	XCTAssertTrue([bytes rangeOfData:[@"a@b.c" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, bytes.length)].location == NSNotFound);
	NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:file.path error:nil];
	XCTAssertEqual([attrs[NSFilePosixPermissions] unsignedIntegerValue], (NSUInteger)0600);

	SPSyncState *r = [SPSyncState stateInDirectory:self.dir vaultKey:[self key:7] error:&err];
	XCTAssertNotNil(r, @"%@", err);
	XCTAssertEqualObjects(r.serverURL, @"https://sync.example.com");
	XCTAssertEqualObjects(r.email, @"a@b.c");
	XCTAssertEqualObjects(r.accountID, @"acc");
	XCTAssertEqualObjects(r.deviceID, @"dev");
	XCTAssertEqual(r.vaultGeneration, 3);
	XCTAssertEqual(r.accountVersion, 9007199254740993LL);
	XCTAssertTrue(r.syncPasswords);
	XCTAssertTrue(r.syncQueryScripts);
	XCTAssertTrue(r.firstSyncDone);
	XCTAssertEqual(r.lastSyncAt, 1700000000123LL);
	XCTAssertEqualObjects(r.lastError, @"boom");
	XCTAssertEqualObjects(r.items, s.items);
	XCTAssertEqualObjects(r.itemIDByLocalKey, s.itemIDByLocalKey);
	XCTAssertEqualObjects(r.itemIDByScriptKey, s.itemIDByScriptKey);
	XCTAssertEqualObjects(r.itemIDByKeyPath, s.itemIDByKeyPath);
	XCTAssertEqualObjects(r.secrets, s.secrets);
	XCTAssertEqualObjects(r.unreadableKeychainFavorites, @[@"mysql:5"]);

	[r deleteFromDisk];
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:file.path]);
}

- (void)testWrongKeyFailsCleanly
{
	NSError *err = nil;
	SPSyncState *s = [SPSyncState stateInDirectory:self.dir vaultKey:[self key:1] error:&err];
	s.email = @"x@y.z";
	XCTAssertTrue([s save:&err]);
	err = nil;
	SPSyncState *bad = [SPSyncState stateInDirectory:self.dir vaultKey:[self key:2] error:&err];
	XCTAssertNil(bad);
	XCTAssertNotNil(err);
	XCTAssertEqualObjects(err.domain, SPSyncErrorDomain);
	// The file is untouched.
	XCTAssertNotNil([SPSyncState stateInDirectory:self.dir vaultKey:[self key:1] error:nil]);
}

- (void)testBackupsKeepNewestTen
{
	NSURL *bdir = [self.dir URLByAppendingPathComponent:@"Backups"];
	SPSyncBackups *b = [[SPSyncBackups alloc] initWithDirectory:bdir];
	NSURL *src = [self.dir URLByAppendingPathComponent:@"Favorites.plist"];
	for (int i = 0; i < 13; i++) {
		[[NSString stringWithFormat:@"v%d", i] writeToURL:src atomically:YES encoding:NSUTF8StringEncoding error:nil];
		XCTAssertTrue([b backupFile:src prefix:@"Favorites"]);
		[b backupText:[NSString stringWithFormat:@"script %d", i] name:@"Script A"];
		[b backupText:@"other" name:@"Script B"];
	}
	NSArray *all = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:bdir.path error:nil];
	NSUInteger favs = 0, a = 0, other = 0;
	NSMutableArray *favNames = [NSMutableArray array];
	for (NSString *n in all) {
		if ([n hasPrefix:@"Favorites-"]) { favs++; [favNames addObject:n]; }
		if ([n hasPrefix:@"Script A-"]) a++;
		if ([n hasPrefix:@"Script B-"]) other++;
	}
	XCTAssertEqual(favs, (NSUInteger)10);
	XCTAssertEqual(a, (NSUInteger)10);
	XCTAssertEqual(other, (NSUInteger)10);
	// The newest survive: v12 is kept, v0 is gone.
	NSMutableSet *contents = [NSMutableSet set];
	for (NSString *n in favNames) [contents addObject:[NSString stringWithContentsOfFile:[bdir.path stringByAppendingPathComponent:n] encoding:NSUTF8StringEncoding error:nil]];
	XCTAssertTrue([contents containsObject:@"v12"]);
	XCTAssertTrue([contents containsObject:@"v3"]);
	XCTAssertFalse([contents containsObject:@"v2"]);
	XCTAssertFalse([contents containsObject:@"v0"]);
}

- (void)testCredentialStoreRoundTrip
{
	SPSyncInMemoryCredentialStore *store = [[SPSyncInMemoryCredentialStore alloc] init];
	NSError *err = nil;
	XCTAssertNil([store loadForService:@"svc" error:&err]);
	XCTAssertNil(err);
	NSData *vk = [self key:9];
	NSDictionary *c = @{@"vaultKey": vk, @"refreshToken": @"rt", @"email": @"a@b.c"};
	XCTAssertTrue([store save:c forService:@"svc" error:&err]);
	XCTAssertEqualObjects([store loadForService:@"svc" error:&err], c);
	XCTAssertTrue([store removeForService:@"svc" error:&err]);
	XCTAssertNil([store loadForService:@"svc" error:&err]);
}

- (void)testUnreadableStateFileIsAnErrorNotFresh
{
	NSError *err = nil;
	SPSyncState *s = [SPSyncState stateInDirectory:self.dir vaultKey:[self key:4] error:&err];
	s.email = @"keep@me.x";
	XCTAssertTrue([s save:&err]);
	NSString *path = [self.dir URLByAppendingPathComponent:@"state.sps"].path;
	NSData *before = [NSData dataWithContentsOfFile:path];
	XCTAssertEqual(chmod(path.fileSystemRepresentation, 0), 0);
	err = nil;
	SPSyncState *r = [SPSyncState stateInDirectory:self.dir vaultKey:[self key:4] error:&err];
	chmod(path.fileSystemRepresentation, 0600);
	XCTAssertNil(r);
	XCTAssertNotNil(err);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:path]);
	XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], before);
}

- (void)testCorruptOrIncompleteCredentialsAreErrorsNotEmpty
{
	SPSyncInMemoryCredentialStore *store = [[SPSyncInMemoryCredentialStore alloc] init];
	NSError *err = nil;
	[store setRawData:[@"not json" dataUsingEncoding:NSUTF8StringEncoding] forService:@"svc"];
	XCTAssertNil([store loadForService:@"svc" error:&err]);
	XCTAssertEqualObjects(err.domain, SPSyncErrorDomain);
	err = nil;
	[store setRawData:[@"{\"refreshToken\":\"x\"}" dataUsingEncoding:NSUTF8StringEncoding] forService:@"svc"];
	XCTAssertNil([store loadForService:@"svc" error:&err]);
	XCTAssertEqualObjects(err.domain, SPSyncErrorDomain);
	err = nil;
	XCTAssertNil([store loadForService:@"other" error:&err]);
	XCTAssertNil(err);
}

- (void)testDirectoryForcedPrivateAndFilesPrivate
{
	NSURL *d = [self.dir URLByAppendingPathComponent:@"Sync"];
	[[NSFileManager defaultManager] createDirectoryAtURL:d withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @(0755)} error:nil];
	NSError *err = nil;
	SPSyncState *s = [SPSyncState stateInDirectory:d vaultKey:[self key:5] error:&err];
	XCTAssertTrue([s save:&err]);
	NSFileManager *fm = [NSFileManager defaultManager];
	XCTAssertEqual([[fm attributesOfItemAtPath:d.path error:nil][NSFilePosixPermissions] unsignedIntegerValue], (NSUInteger)0700);
	XCTAssertEqual([[fm attributesOfItemAtPath:[d.path stringByAppendingPathComponent:@"state.sps"] error:nil][NSFilePosixPermissions] unsignedIntegerValue], (NSUInteger)0600);

	NSURL *bd = [self.dir URLByAppendingPathComponent:@"Backups"];
	[fm createDirectoryAtURL:bd withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @(0755)} error:nil];
	SPSyncBackups *b = [[SPSyncBackups alloc] initWithDirectory:bd];
	NSURL *src = [self.dir URLByAppendingPathComponent:@"F.plist"];
	[@"x" writeToURL:src atomically:YES encoding:NSUTF8StringEncoding error:nil];
	XCTAssertTrue([b backupFile:src prefix:@"F"]);
	XCTAssertTrue([b backupText:@"t" name:@"T"]);
	XCTAssertEqual([[fm attributesOfItemAtPath:bd.path error:nil][NSFilePosixPermissions] unsignedIntegerValue], (NSUInteger)0700);
	for (NSString *n in [fm contentsOfDirectoryAtPath:bd.path error:nil])
		XCTAssertEqual([[fm attributesOfItemAtPath:[bd.path stringByAppendingPathComponent:n] error:nil][NSFilePosixPermissions] unsignedIntegerValue], (NSUInteger)0600, @"%@", n);
}

@end
