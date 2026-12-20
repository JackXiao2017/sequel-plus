//
//  SPSSHKeysPreferencePaneTests.m
//  Settings ▸ SSH Keys. A throwaway defaults suite, temp key files and an in-memory Keychain; never shown.
//

#import <XCTest/XCTest.h>
#import <sys/stat.h>
#import "../Source/SSHKeys/SPSSHDefaultKeys.h"
#import "../Source/SSHKeys/SPSSHKeysPreferencePane.h"
#import "SPKeychain.h"

@interface SPSSHPaneFakeKeychain : NSObject <SPKeychainBackend>
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *items;
@end

@implementation SPSSHPaneFakeKeychain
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
- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account
{
	[_items removeObjectForKey:[self k:name :account]];
	return errSecSuccess;
}
- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	return errSecSuccess;
}
@end

@interface SPSSHKeysPreferencePaneTests : XCTestCase
@end

@implementation SPSSHKeysPreferencePaneTests
{
	NSString *_suite;
	NSUserDefaults *_defaults;
	NSString *_dir, *_folder;
	SPSSHPaneFakeKeychain *_fake;
	SPSSHDefaultKeys *_keys;
	SPSSHKeysPreferencePane *_pane;
	NSMutableArray<NSAlert *> *_alerts;
	NSArray *_favorites;
}

- (void)setUp
{
	_suite = [@"SPSSHKeysPreferencePaneTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
	_defaults = [[NSUserDefaults alloc] initWithSuiteName:_suite];
	_dir = [NSTemporaryDirectory() stringByAppendingPathComponent:_suite];
	_folder = [_dir stringByAppendingPathComponent:@"SSH Keys"];
	[[NSFileManager defaultManager] createDirectoryAtPath:_dir withIntermediateDirectories:YES attributes:nil error:NULL];
	_fake = [[SPSSHPaneFakeKeychain alloc] init];
	[SPKeychain setBackend:_fake];
	_keys = [[SPSSHDefaultKeys alloc] initWithDefaults:_defaults sshDirectory:_dir keysDirectory:_folder];
	_pane = [[SPSSHKeysPreferencePane alloc] initWithDefaultKeys:_keys];
	_pane.keychain = [[SPKeychain alloc] init];
	_favorites = @[];
	__weak SPSSHKeysPreferencePaneTests *weakSelf = self;
	_pane.favoritesProvider = ^NSArray *{ SPSSHKeysPreferencePaneTests *me = weakSelf; return me ? me->_favorites : @[]; };
	_pane.sharingProvider = ^BOOL{ return NO; };
	_alerts = [NSMutableArray array];
	NSMutableArray *alerts = _alerts;
	_pane.alertPresenter = ^(NSAlert *alert) { [alerts addObject:alert]; };
	(void)_pane.view;
}

- (void)tearDown
{
	[SPKeychain setBackend:nil];
	[_defaults removePersistentDomainForName:_suite];
	[[NSFileManager defaultManager] removeItemAtPath:_dir error:NULL];
}

- (NSString *)key:(NSString *)name
{
	NSString *path = [_dir stringByAppendingPathComponent:name];
	[[NSString stringWithFormat:@"-----BEGIN OPENSSH PRIVATE KEY-----\n%@\n-----END OPENSSH PRIVATE KEY-----\n", name] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return path;
}

- (NSString *)inFolder:(NSString *)name { return [_folder stringByAppendingPathComponent:name]; }

- (void)select:(NSInteger)row in:(NSTableView *)table
{
	[table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
}

- (void)testAddCopiesIntoTheFolderInEitherSection
{
	NSString *a = [self key:@"id_a"], *b = [self key:@"id_b"], *c = [self key:@"id_c"];
	NSString *pub = [_dir stringByAppendingPathComponent:@"id_a.pub"];
	[@"ssh-ed25519 AAAA me" writeToFile:pub atomically:YES encoding:NSUTF8StringEncoding error:NULL];

	[_pane addKeyFilesAtPaths:@[a, pub, b] asDefault:YES];
	XCTAssertEqualObjects(_keys.paths, (@[[self inFolder:@"id_a"], [self inFolder:@"id_b"]]), @"copies, not the files chosen");
	XCTAssertEqual(_pane.defaultKeysTable.numberOfRows, 2);
	XCTAssertEqual(_alerts.count, 1u, @"the .pub file is refused");
	XCTAssertEqual(_pane.defaultKeysTable.selectedRow, 1, @"the last added is selected");

	[_pane addKeyFilesAtPaths:@[c] asDefault:NO];
	XCTAssertEqualObjects([_keys otherKeyPaths], @[[self inFolder:@"id_c"]]);
	XCTAssertEqual(_pane.otherKeysTable.numberOfRows, 1);
	XCTAssertEqual(_pane.otherKeysTable.selectedRow, 0);
	XCTAssertEqual(_pane.defaultKeysTable.selectedRow, -1, @"one key selected at a time");
	XCTAssertTrue(_pane.makeDefaultButton.enabled);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:c], @"the original stays");
}

- (void)testReorderMakeDefaultAndRemove
{
	[_pane addKeyFilesAtPaths:@[[self key:@"id_a"], [self key:@"id_b"]] asDefault:YES];
	[_pane addKeyFilesAtPaths:@[[self key:@"id_c"]] asDefault:NO];
	NSString *a = [self inFolder:@"id_a"], *b = [self inFolder:@"id_b"], *c = [self inFolder:@"id_c"];

	[self select:1 in:_pane.defaultKeysTable];
	[_pane moveKeyUp:nil];
	XCTAssertEqualObjects(_keys.paths, (@[b, a]));
	XCTAssertEqual(_pane.defaultKeysTable.selectedRow, 0);

	[self select:0 in:_pane.otherKeysTable];
	[_pane makeDefault:nil];
	XCTAssertEqualObjects(_keys.paths, (@[b, a, c]));
	XCTAssertEqual(_pane.otherKeysTable.numberOfRows, 0);

	// Removing a Default Key a favorite uses keeps it, as an Other Key; one nobody uses is deleted
	_favorites = @[@{@"name": @"Prod", @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": a}];
	[_pane reload];
	XCTAssertEqualObjects([_pane favoriteNamesUsingKeyAtPath:a], @[@"Prod"]);
	[self select:1 in:_pane.defaultKeysTable];
	[_pane removeDefaultKey:nil];
	XCTAssertEqualObjects(_keys.paths, (@[b, c]));
	XCTAssertEqualObjects([_keys otherKeyPaths], @[a]);
	[self select:0 in:_pane.defaultKeysTable];
	[_pane removeDefaultKey:nil];
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:b]);

	// An Other Key in use isn't removed (the alert names the favorites); unused, it's deleted
	[self select:0 in:_pane.otherKeysTable];
	[_pane removeOtherKey:nil];
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:a]);
	XCTAssertTrue([_alerts.lastObject.informativeText containsString:@"Prod"]);
	_favorites = @[];
	[_pane reload];
	[self select:0 in:_pane.otherKeysTable];
	[_pane removeOtherKey:nil];
	XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:a]);
}

- (void)testPassphraseIsSavedInTheKeychainAndSyncs
{
	[_pane addKeyFilesAtPaths:@[[self key:@"id_a"]] asDefault:YES];
	NSString *a = [self inFolder:@"id_a"];
	XCTestExpectation *posted = [self expectationForNotification:SPSSHDefaultKeysDidChangeNotification object:_keys handler:nil];
	[_pane setPassphrase:@"secret" forKeyAtPath:a];
	[self waitForExpectations:@[posted] timeout:5];
	XCTAssertEqualObjects(_fake.items[[@"SSH\n" stringByAppendingString:a]], @"secret");
	[_pane setPassphrase:@"" forKeyAtPath:a];
	XCTAssertNil(_fake.items[[@"SSH\n" stringByAppendingString:a]]);
}

- (void)testCopyKeysInAsksForTheFolderOfAKeyItCantRead
{
	NSString *pem = [self key:@"server.pem"];
	__block NSDictionary *section = @{@"Name": @"Favorites", @"Children": @[
		@{@"id": @1, @"name": @"Web", @"type": @2, @"sshKeyLocationEnabled": @1, @"sshKeyLocation": pem}]};
	_pane.favoritesSectionProvider = ^NSDictionary *{ return section; };
	_pane.favoritesSectionWriter = ^BOOL(NSDictionary *newSection, NSDictionary *readSection) { section = newSection; return YES; };
	_pane.favoritesProvider = ^NSArray *{ return section[@"Children"]; };
	__block NSUInteger asked = 0;
	_pane.folderChooser = ^NSURL *(NSString *keyPath) {
		asked++;
		chmod(pem.fileSystemRepresentation, 0600); // choosing the folder lets Sequel Plus read it
		return [NSURL fileURLWithPath:[keyPath stringByDeletingLastPathComponent]];
	};
	[_pane reload];
	XCTAssertFalse(_pane.keysInButton.hidden);
	XCTAssertTrue([_pane.outsideLabel.stringValue containsString:@"server.pem"]);

	chmod(pem.fileSystemRepresentation, 0000);
	[_pane copyKeysIn:nil];
	XCTAssertEqual(asked, 1u);
	XCTAssertEqualObjects(section[@"Children"][0][@"sshKeyLocation"], [self inFolder:@"server.pem"]);
	XCTAssertEqualObjects([_keys otherKeyPaths], @[[self inFolder:@"server.pem"]]);
	XCTAssertTrue(_pane.keysInButton.hidden, @"nothing left outside");
	XCTAssertEqual(_alerts.count, 0u);
	XCTAssertEqualObjects([_pane favoriteNamesUsingKeyAtPath:[self inFolder:@"server.pem"]], @[@"Web"]);
}

- (void)testSharingNote
{
	_pane.sharingProvider = ^BOOL{ return YES; };
	[_pane reload];
	XCTAssertTrue([_pane.sharingLabel.stringValue containsString:@"shared with your other Macs"]);
}

@end
