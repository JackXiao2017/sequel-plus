//
//  SPSSHDefaultKeysTests.m
//  The Default Keys list (Settings ▸ SSH Keys) and the identities an SSH tunnel passes. Only temp files and a
//  throwaway defaults suite; never the owner's ~/.ssh or preferences.
//

#import <XCTest/XCTest.h>
#import "../Source/SSHKeys/SPSSHDefaultKeys.h"

@interface SPSSHDefaultKeysTests : XCTestCase
@end

@implementation SPSSHDefaultKeysTests
{
	NSString *_suite;
	NSUserDefaults *_defaults;
	NSString *_ssh;
}

- (void)setUp
{
	_suite = [@"SPSSHDefaultKeysTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
	_defaults = [[NSUserDefaults alloc] initWithSuiteName:_suite];
	_ssh = [NSTemporaryDirectory() stringByAppendingPathComponent:_suite];
	[[NSFileManager defaultManager] createDirectoryAtPath:_ssh withIntermediateDirectories:YES attributes:nil error:NULL];
}

- (void)tearDown
{
	[_defaults removePersistentDomainForName:_suite];
	[[NSFileManager defaultManager] removeItemAtPath:_ssh error:NULL];
}

- (NSString *)key:(NSString *)name
{
	NSString *path = [_ssh stringByAppendingPathComponent:name];
	[@"-----BEGIN OPENSSH PRIVATE KEY-----\nx\n-----END OPENSSH PRIVATE KEY-----\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return path;
}

- (SPSSHDefaultKeys *)keys
{
	return [[SPSSHDefaultKeys alloc] initWithDefaults:_defaults sshDirectory:_ssh];
}

- (void)testStartsWithIdRsaOnce
{
	NSString *rsa = [self key:@"id_rsa"];
	[self key:@"id_ed25519"];
	SPSSHDefaultKeys *keys = [self keys];
	XCTAssertEqualObjects(keys.paths, @[rsa], @"~/.ssh/id_rsa is the first default key");

	// Removed by the person, it doesn't come back
	[keys removePath:rsa];
	XCTAssertEqualObjects([self keys].paths, @[]);
}

- (void)testStartsEmptyWithoutIdRsa
{
	[self key:@"id_ed25519"];
	XCTAssertEqualObjects([self keys].paths, @[]);
	// Seeded once: an id_rsa made later isn't added by itself
	[self key:@"id_rsa"];
	XCTAssertEqualObjects([self keys].paths, @[]);
}

- (void)testAddRemoveAndMove
{
	SPSSHDefaultKeys *keys = [self keys];
	NSString *a = [self key:@"a"], *b = [self key:@"b"], *c = [self key:@"c"];
	XCTAssertTrue([keys addPath:a]);
	XCTAssertTrue([keys addPath:b]);
	XCTAssertTrue([keys addPath:c]);
	XCTAssertFalse([keys addPath:b], @"already listed");
	XCTAssertEqualObjects(keys.paths, (@[a, b, c]));
	[keys movePath:c toIndex:0];
	XCTAssertEqualObjects(keys.paths, (@[c, a, b]));
	[keys movePath:c toIndex:2];
	XCTAssertEqualObjects(keys.paths, (@[a, b, c]));
	[keys removePath:b];
	XCTAssertEqualObjects([self keys].paths, (@[a, c]), @"kept in the defaults");

	XCTAssertFalse([keys setPaths:@[a] ifUnchangedSince:@[c]]);
	XCTAssertEqualObjects(keys.paths, (@[a, c]));
	XCTAssertTrue(([keys setPaths:@[c] ifUnchangedSince:@[a, c]]));
	XCTAssertEqualObjects(keys.paths, (@[c]));
}

- (void)testTildePathsAreExpanded
{
	SPSSHDefaultKeys *keys = [self keys];
	XCTAssertTrue([keys addPath:@"~/some-key-that-is-not-there"]);
	XCTAssertEqualObjects(keys.paths, @[[@"~/some-key-that-is-not-there" stringByExpandingTildeInPath]]);
}

- (void)testChangesArePosted
{
	SPSSHDefaultKeys *keys = [self keys];
	XCTestExpectation *posted = [self expectationForNotification:SPSSHDefaultKeysDidChangeNotification object:keys handler:nil];
	[keys addPath:[self key:@"a"]];
	[self waitForExpectations:@[posted] timeout:5];
}

- (void)testIdentityFiles
{
	NSString *rsa = [self key:@"id_rsa"], *ed = [self key:@"id_ed25519"], *mine = [self key:@"mine"], *own = [self key:@"own"];
	NSString *missing = [_ssh stringByAppendingPathComponent:@"gone"];
	NSArray *standard = [SPSSHDefaultKeys standardIdentityPathsInDirectory:_ssh];
	XCTAssertEqualObjects(standard.firstObject, rsa);
	XCTAssertTrue([standard containsObject:ed]);
	XCTAssertTrue([standard containsObject:[_ssh stringByAppendingPathComponent:@"id_ecdsa"]]);

	// A favorite's own key file: just it
	XCTAssertEqualObjects([SPSSHDefaultKeys identityFilesForKeyFile:own defaultKeys:@[mine] standardIdentities:standard], @[own]);
	// No default keys: nothing (ssh chooses as it always did)
	XCTAssertEqualObjects([SPSSHDefaultKeys identityFilesForKeyFile:nil defaultKeys:@[] standardIdentities:standard], @[]);
	XCTAssertEqualObjects([SPSSHDefaultKeys identityFilesForKeyFile:nil defaultKeys:@[missing] standardIdentities:standard], @[]);
	// Default keys in order, then ssh's own that exist (once each); missing files skipped
	XCTAssertEqualObjects(([SPSSHDefaultKeys identityFilesForKeyFile:nil defaultKeys:@[mine, missing, ed] standardIdentities:standard]), (@[mine, ed, rsa]));
}

@end
