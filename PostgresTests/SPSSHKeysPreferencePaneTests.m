//
//  SPSSHKeysPreferencePaneTests.m
//  Settings ▸ SSH Keys. A throwaway defaults suite, temp key files and an in-memory Keychain; never shown.
//

#import <XCTest/XCTest.h>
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
	NSString *_dir;
	SPSSHPaneFakeKeychain *_fake;
	SPSSHDefaultKeys *_keys;
	SPSSHKeysPreferencePane *_pane;
	NSMutableArray<NSAlert *> *_alerts;
}

- (void)setUp
{
	_suite = [@"SPSSHKeysPreferencePaneTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
	_defaults = [[NSUserDefaults alloc] initWithSuiteName:_suite];
	_dir = [NSTemporaryDirectory() stringByAppendingPathComponent:_suite];
	[[NSFileManager defaultManager] createDirectoryAtPath:_dir withIntermediateDirectories:YES attributes:nil error:NULL];
	_fake = [[SPSSHPaneFakeKeychain alloc] init];
	[SPKeychain setBackend:_fake];
	_keys = [[SPSSHDefaultKeys alloc] initWithDefaults:_defaults sshDirectory:_dir];
	_pane = [[SPSSHKeysPreferencePane alloc] initWithDefaultKeys:_keys];
	_pane.keychain = [[SPKeychain alloc] init];
	_pane.favoritesProvider = ^NSArray *{ return @[]; };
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
	[@"-----BEGIN OPENSSH PRIVATE KEY-----\nx\n-----END OPENSSH PRIVATE KEY-----\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return path;
}

- (void)select:(NSInteger)row
{
	[_pane.keysTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
}

- (void)testAddRemoveAndReorder
{
	XCTAssertEqual(_pane.keysTable.numberOfRows, 0);
	XCTAssertFalse(_pane.removeButton.enabled);
	NSString *a = [self key:@"id_a"], *b = [self key:@"id_b"];
	NSString *pub = [_dir stringByAppendingPathComponent:@"id_a.pub"];
	[@"ssh-ed25519 AAAA me" writeToFile:pub atomically:YES encoding:NSUTF8StringEncoding error:NULL];

	[_pane addKeyFilesAtPaths:@[a, pub, b]];
	XCTAssertEqualObjects(_keys.paths, (@[a, b]));
	XCTAssertEqual(_pane.keysTable.numberOfRows, 2);
	XCTAssertEqual(_alerts.count, 1u, @"the .pub file is refused");
	XCTAssertTrue([_alerts.firstObject.messageText containsString:@"id_a.pub"]);
	XCTAssertEqual(_pane.keysTable.selectedRow, 1, @"the last added is selected");
	XCTAssertTrue(_pane.moveUpButton.enabled);
	XCTAssertFalse(_pane.moveDownButton.enabled);

	[_pane moveKeyUp:nil];
	XCTAssertEqualObjects(_keys.paths, (@[b, a]));
	XCTAssertEqual(_pane.keysTable.selectedRow, 0, @"the moved key stays selected");
	XCTAssertFalse(_pane.moveUpButton.enabled);
	[_pane moveKeyDown:nil];
	XCTAssertEqualObjects(_keys.paths, (@[a, b]));

	[self select:0];
	[_pane removeKey:nil];
	XCTAssertEqualObjects(_keys.paths, (@[b]));
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:a], @"the file stays");
}

- (void)testPassphraseIsSavedInTheKeychainAndSyncs
{
	NSString *a = [self key:@"id_a"];
	[_keys addPath:a];
	[_pane reload];
	XCTestExpectation *posted = [self expectationForNotification:SPSSHDefaultKeysDidChangeNotification object:_keys handler:nil];
	[_pane setPassphrase:@"secret" forKeyAtPath:a];
	[self waitForExpectations:@[posted] timeout:5];
	XCTAssertEqualObjects(_fake.items[[@"SSH\n" stringByAppendingString:a]], @"secret");
	[_pane setPassphrase:@"" forKeyAtPath:a];
	XCTAssertNil(_fake.items[[@"SSH\n" stringByAppendingString:a]]);
}

- (void)testFavoritesKeyFilesAndSharingNote
{
	NSString *a = [self key:@"id_work"];
	NSString *gone = [_dir stringByAppendingPathComponent:@"id_gone"];
	_pane.favoritesProvider = ^NSArray *{
		return @[@{@"name": @"Prod", @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": a},
		         @{@"name": @"Analytics", @"engine": @"postgresql", @"sshKeyPath": a},
		         @{@"name": @"Old", @"sshKeyLocationEnabled": @YES, @"sshKeyLocation": gone},
		         @{@"name": @"No key", @"sshKeyLocationEnabled": @NO, @"sshKeyLocation": a}];
	};
	_pane.sharingProvider = ^BOOL{ return YES; };
	[_pane reload];
	XCTAssertEqual(_pane.favoriteKeysTable.numberOfRows, 2);
	XCTAssertEqualObjects([_pane.favoriteKeyFiles valueForKey:@"path"], (@[gone, a]));
	XCTAssertEqualObjects(_pane.favoriteKeyFiles[1][@"favorites"], @"Analytics, Prod");
	XCTAssertEqualObjects(_pane.favoriteKeyFiles[0][@"found"], @NO);
	XCTAssertTrue([_pane.sharingLabel.stringValue hasPrefix:@"Shared with your other Macs"]);
}

@end
