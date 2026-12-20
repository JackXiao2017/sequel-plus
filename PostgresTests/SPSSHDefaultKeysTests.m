//
//  SPSSHDefaultKeysTests.m
//  The SSH keys (Settings ▸ SSH Keys): the Default Keys list, the keys folder, the one-time copy of the favorites' keys
//  into it, and the identities an SSH tunnel passes. Only temp files, a throwaway defaults suite and an in-memory
//  Keychain; never the owner's ~/.ssh, preferences or Keychain.
//

#import <XCTest/XCTest.h>
#import <sys/stat.h>
#import "../Source/SSHKeys/SPSSHDefaultKeys.h"
#import "SPKeychain.h"

@interface SPSSHKeysFakeKeychain : NSObject <SPKeychainBackend>
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *items;
@end

@implementation SPSSHKeysFakeKeychain
- (instancetype)init { if ((self = [super init])) _items = [NSMutableDictionary dictionary]; return self; }
- (NSString *)k:(NSString *)name :(NSString *)account { return [NSString stringWithFormat:@"%@\n%@", name, account]; }
- (OSStatus)keychainCopyPassword:(NSString **)password forName:(NSString *)name account:(NSString *)account allowUI:(BOOL)allowUI
{
	NSString *p = _items[[self k:name :account]];
	if (!p) return errSecItemNotFound;
	if (password) *password = p;
	return errSecSuccess;
}
- (BOOL)keychainItemExistsForName:(NSString *)name account:(NSString *)account { return _items[[self k:name :account]] != nil; }
- (OSStatus)keychainAddPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account label:(NSString *)label
{
	_items[[self k:name :account]] = password;
	return errSecSuccess;
}
- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account { [_items removeObjectForKey:[self k:name :account]]; return errSecSuccess; }
- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password { return errSecSuccess; }
@end

@interface SPSSHDefaultKeysTests : XCTestCase
@end

@implementation SPSSHDefaultKeysTests
{
	NSString *_suite;
	NSUserDefaults *_defaults;
	NSString *_root, *_ssh, *_folder;
	SPSSHKeysFakeKeychain *_fake;
}

- (void)setUp
{
	_suite = [@"SPSSHDefaultKeysTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
	_defaults = [[NSUserDefaults alloc] initWithSuiteName:_suite];
	_root = [NSTemporaryDirectory() stringByAppendingPathComponent:_suite];
	_ssh = [_root stringByAppendingPathComponent:@"ssh"];
	_folder = [_root stringByAppendingPathComponent:@"SSH Keys"];
	[[NSFileManager defaultManager] createDirectoryAtPath:_ssh withIntermediateDirectories:YES attributes:nil error:NULL];
	_fake = [[SPSSHKeysFakeKeychain alloc] init];
	[SPKeychain setBackend:_fake];
}

- (void)tearDown
{
	[SPKeychain setBackend:nil];
	[_defaults removePersistentDomainForName:_suite];
	[[NSFileManager defaultManager] removeItemAtPath:_root error:NULL];
}

- (NSString *)key:(NSString *)name
{
	return [self key:name content:name];
}

- (NSString *)key:(NSString *)name content:(NSString *)content
{
	NSString *path = [_ssh stringByAppendingPathComponent:name];
	[[NSString stringWithFormat:@"-----BEGIN OPENSSH PRIVATE KEY-----\n%@\n-----END OPENSSH PRIVATE KEY-----\n", content] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return path;
}

- (NSString *)inFolder:(NSString *)name { return [_folder stringByAppendingPathComponent:name]; }

- (SPSSHDefaultKeys *)keys
{
	return [[SPSSHDefaultKeys alloc] initWithDefaults:_defaults sshDirectory:_ssh keysDirectory:_folder];
}

static mode_t ModeOf(NSString *path) { struct stat st; return stat(path.fileSystemRepresentation, &st) == 0 ? (st.st_mode & 0777) : 0; }

- (void)testImportCopiesIntoTheFolder
{
	SPSSHDefaultKeys *keys = [self keys];
	NSString *a = [self key:@"work"];
	NSError *error = nil;
	NSString *copy = [keys importKeyFileAtPath:a error:&error];
	XCTAssertEqualObjects(copy, [self inFolder:@"work"], @"%@", error);
	XCTAssertEqualObjects([NSData dataWithContentsOfFile:copy], [NSData dataWithContentsOfFile:a]);
	XCTAssertEqual(ModeOf(copy), (mode_t)0600);
	XCTAssertEqual(ModeOf(_folder), (mode_t)0700);
	XCTAssertTrue([keys isManagedPath:copy]);
	XCTAssertFalse([keys isManagedPath:a]);

	// The same key again is that copy; another key with the same name gets -2; a key in the folder is itself
	XCTAssertEqualObjects([keys importKeyFileAtPath:a error:NULL], copy);
	NSString *other = [_root stringByAppendingPathComponent:@"work"];
	[@"-----BEGIN OPENSSH PRIVATE KEY-----\nother\n" writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	XCTAssertEqualObjects([keys importKeyFileAtPath:other error:NULL], [self inFolder:@"work-2"]);
	XCTAssertEqualObjects([keys importKeyFileAtPath:copy error:NULL], copy);

	// Not a private key: refused
	NSString *pub = [_ssh stringByAppendingPathComponent:@"work.pub"];
	[@"ssh-ed25519 AAAA me" writeToFile:pub atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	XCTAssertNil([keys importKeyFileAtPath:pub error:&error]);
	XCTAssertTrue([error.localizedDescription containsString:@"work.pub"]);
}

- (void)testDefaultAndOtherKeys
{
	SPSSHDefaultKeys *keys = [self keys];
	NSString *a = [keys importKeyFileAtPath:[self key:@"b_key"] error:NULL];
	NSString *b = [keys importKeyFileAtPath:[self key:@"a_key"] error:NULL];
	NSString *c = [keys importKeyFileAtPath:[self key:@"c_key"] error:NULL];
	XCTAssertEqualObjects(keys.paths, @[]);
	XCTAssertEqualObjects([keys otherKeyPaths], (@[b, a, c]), @"by name");

	XCTAssertTrue([keys addPath:c]);
	XCTAssertTrue([keys addPath:a]);
	XCTAssertFalse([keys addPath:a]);
	XCTAssertEqualObjects(keys.paths, (@[c, a]));
	XCTAssertEqualObjects([keys otherKeyPaths], (@[b]));
	[keys movePath:a toIndex:0];
	XCTAssertEqualObjects(keys.paths, (@[a, c]));

	// Back to Other Keys: the file stays
	[keys removePath:c];
	XCTAssertEqualObjects([keys otherKeyPaths], (@[b, c]));
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:c]);

	// Deleted: gone from both lists and the folder
	XCTAssertTrue([keys deleteKeyAtPath:a]);
	XCTAssertEqualObjects(keys.paths, @[]);
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:a]);
	// Never a file outside the folder
	NSString *outside = [self key:@"outside"];
	[keys addPath:outside];
	XCTAssertFalse([keys deleteKeyAtPath:outside]);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:outside]);
	XCTAssertEqualObjects(keys.paths, @[]);

	XCTAssertFalse([keys setPaths:@[b] ifUnchangedSince:@[c]]);
	XCTAssertTrue(([keys setPaths:@[b] ifUnchangedSince:@[]]));
	XCTAssertEqualObjects([self keys].paths, (@[b]), @"kept in the defaults");
}

- (void)testChangesArePosted
{
	SPSSHDefaultKeys *keys = [self keys];
	XCTestExpectation *posted = [self expectationForNotification:SPSSHDefaultKeysDidChangeNotification object:keys handler:nil];
	[keys addPath:[self key:@"a"]];
	[self waitForExpectations:@[posted] timeout:5];
}

- (void)testMigrationMovesTheFavoritesKeysIntoTheFolder
{
	NSString *rsa = [self key:@"id_rsa"];
	NSString *work = [self key:@"work_key"];
	NSString *gone = [_ssh stringByAppendingPathComponent:@"gone_key"];
	[_fake keychainAddPassword:@"work-pass" forName:@"SSH" account:work label:nil];
	NSDictionary *section = @{@"Name": @"Favorites", @"Children": @[
		@{@"id": @1, @"name": @"On id_rsa", @"type": @2, @"sshKeyLocationEnabled": @1, @"sshKeyLocation": @"~/x-not-used"},
		@{@"id": @2, @"name": @"On rsa", @"type": @2, @"sshKeyLocationEnabled": @1, @"sshKeyLocation": rsa},
		@{@"Name": @"Folder", @"Children": @[
			@{@"id": @3, @"name": @"Work", @"type": @2, @"sshKeyLocationEnabled": @1, @"sshKeyLocation": work},
			@{@"postgresFavoriteID": @"u", @"engine": @"postgresql", @"name": @"PG work", @"sshKeyPath": work},
			@{@"postgresFavoriteID": @"v", @"engine": @"postgresql", @"name": @"PG rsa", @"sshKeyPath": rsa},
		]},
		@{@"id": @4, @"name": @"Gone", @"type": @2, @"sshKeyLocationEnabled": @1, @"sshKeyLocation": gone},
		@{@"id": @5, @"name": @"No key", @"type": @2, @"sshKeyLocationEnabled": @0, @"sshKeyLocation": work},
	]};
	SPSSHDefaultKeys *keys = [self keys];
	NSDictionary *migrated = [keys migrateOnceWithFavoritesSection:section keychain:[[SPKeychain alloc] init]];
	XCTAssertNotNil(migrated);
	NSArray *top = migrated[@"Children"];
	NSArray *folder = top[2][@"Children"];

	// ~/.ssh/id_rsa: Default Keys, and its copy is the (first) Default Key
	XCTAssertEqualObjects(top[1][@"sshKeyLocationEnabled"], @0);
	XCTAssertNil(folder[2][@"sshKeyPath"]);
	XCTAssertEqualObjects(keys.paths, @[[self inFolder:@"id_rsa"]]);
	// Another key: its copy, with its passphrase
	XCTAssertEqualObjects(folder[0][@"sshKeyLocation"], [self inFolder:@"work_key"]);
	XCTAssertEqualObjects(folder[1][@"sshKeyPath"], [self inFolder:@"work_key"]);
	XCTAssertEqualObjects(_fake.items[[@"SSH\n" stringByAppendingString:[self inFolder:@"work_key"]]], @"work-pass");
	XCTAssertEqualObjects([keys otherKeyPaths], @[[self inFolder:@"work_key"]]);
	// A file that's gone, or a key that's off, is left as it was; the originals stay
	XCTAssertEqualObjects(top[3], section[@"Children"][3]);
	XCTAssertEqualObjects(top[4], section[@"Children"][4]);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:rsa]);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:work]);

	// Once only
	XCTAssertNil([[self keys] migrateOnceWithFavoritesSection:section keychain:[[SPKeychain alloc] init]]);
}

- (void)testMigrationStartsTheListWithIdRsa
{
	[self key:@"id_rsa"];
	SPSSHDefaultKeys *keys = [self keys];
	XCTAssertNil([keys migrateOnceWithFavoritesSection:nil keychain:[[SPKeychain alloc] init]]);
	XCTAssertEqualObjects(keys.paths, @[[self inFolder:@"id_rsa"]]);

	// A list already set elsewhere is copied in as it is (an emptied list stays empty)
	NSString *suite2 = [_suite stringByAppendingString:@"-2"];
	NSUserDefaults *d2 = [[NSUserDefaults alloc] initWithSuiteName:suite2];
	[self addTeardownBlock:^{ [d2 removePersistentDomainForName:suite2]; }];
	SPSSHDefaultKeys *emptied = [[SPSSHDefaultKeys alloc] initWithDefaults:d2 sshDirectory:_ssh keysDirectory:[_root stringByAppendingPathComponent:@"other folder"]];
	[emptied setPaths:@[]];
	[emptied migrateOnceWithFavoritesSection:nil keychain:[[SPKeychain alloc] init]];
	XCTAssertEqualObjects(emptied.paths, @[]);
}

- (void)testConvertRunsAgainAndReportsKeysItCantRead
{
	NSString *pem = [self key:@"server.pem"];
	NSDictionary *section = @{@"Name": @"Favorites", @"Children": @[
		@{@"id": @1, @"name": @"Web", @"type": @2, @"sshKeyLocationEnabled": @1, @"sshKeyLocation": pem}]};
	SPSSHDefaultKeys *keys = [self keys];
	XCTAssertEqualObjects([keys favoriteKeyFilesOutsideFolderInSection:section], @[pem]);

	// Not readable now (as a key in iCloud Drive before Sequel Plus may read it): left, and reported
	chmod(pem.fileSystemRepresentation, 0000);
	NSArray *notCopied = nil;
	XCTAssertNil([keys convertFavoritesSection:section keychain:[[SPKeychain alloc] init] notCopied:&notCopied]);
	XCTAssertEqualObjects(notCopied, @[pem]);
	XCTAssertEqualObjects([keys otherKeyPaths], @[]);

	// Readable: copied in and the favorite points at the copy; then nothing is left outside
	chmod(pem.fileSystemRepresentation, 0600);
	NSDictionary *converted = [keys convertFavoritesSection:section keychain:[[SPKeychain alloc] init] notCopied:&notCopied];
	XCTAssertEqualObjects(converted[@"Children"][0][@"sshKeyLocation"], [self inFolder:@"server.pem"]);
	XCTAssertEqualObjects(notCopied, @[]);
	XCTAssertEqualObjects([keys favoriteKeyFilesOutsideFolderInSection:converted], @[]);
	XCTAssertNil([keys convertFavoritesSection:converted keychain:[[SPKeychain alloc] init] notCopied:NULL], @"nothing more to do");
}

- (void)testIdentityFiles
{
	NSString *rsa = [self key:@"id_rsa"], *ed = [self key:@"id_ed25519"], *mine = [self key:@"mine"], *own = [self key:@"own"];
	NSString *missing = [_ssh stringByAppendingPathComponent:@"gone"];
	NSArray *standard = [SPSSHDefaultKeys standardIdentityPathsInDirectory:_ssh];
	XCTAssertEqualObjects(standard.firstObject, rsa);

	XCTAssertEqualObjects([SPSSHDefaultKeys identityFilesForKeyFile:own defaultKeys:@[mine] standardIdentities:standard], @[own]);
	XCTAssertEqualObjects([SPSSHDefaultKeys identityFilesForKeyFile:nil defaultKeys:@[] standardIdentities:standard], @[]);
	XCTAssertEqualObjects([SPSSHDefaultKeys identityFilesForKeyFile:nil defaultKeys:@[missing] standardIdentities:standard], @[]);
	XCTAssertEqualObjects(([SPSSHDefaultKeys identityFilesForKeyFile:nil defaultKeys:@[mine, missing, ed] standardIdentities:standard]), (@[mine, ed, rsa]));
}

@end
