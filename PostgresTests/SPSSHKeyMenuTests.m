//
//  SPSSHKeyMenuTests.m
//  The connection editor's SSH Key pop-up menu. Temp files only.
//

#import <XCTest/XCTest.h>
#import "../Source/SSHKeys/SPSSHKeyMenu.h"

@interface SPSSHKeyMenuTests : XCTestCase
@end

@implementation SPSSHKeyMenuTests
{
	NSString *_dir;
}

- (void)setUp
{
	_dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"SPSSHKeyMenuTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
	[[NSFileManager defaultManager] createDirectoryAtPath:_dir withIntermediateDirectories:YES attributes:nil error:NULL];
}

- (void)tearDown { [[NSFileManager defaultManager] removeItemAtPath:_dir error:NULL]; }

- (NSString *)key:(NSString *)name
{
	NSString *path = [_dir stringByAppendingPathComponent:name];
	[@"KEY" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return path;
}

- (void)testMenuListsTheKeysByName
{
	NSString *rsa = [self key:@"id_rsa"], *work = [self key:@"work"], *jump = [self key:@"jump"];
	NSString *gone = [_dir stringByAppendingPathComponent:@"gone"];
	NSMenu *menu = [SPSSHKeyMenu menuWithDefaultKeys:@[rsa, work] otherKeys:@[jump, gone] selectedKeyPath:work noKey:NO target:self action:@selector(description)];
	NSArray<NSMenuItem *> *items = menu.itemArray;
	XCTAssertEqualObjects([items valueForKey:@"title"], (@[@"Default Keys", @"No SSH key", @"", @"id_rsa", @"work", @"", @"jump", @"gone (missing)", @"", @"Manage SSH Keys…"]));
	XCTAssertEqual(items[0].tag, SPSSHKeyMenuDefaultKeys);
	XCTAssertEqual(items[1].tag, SPSSHKeyMenuNoKey);
	XCTAssertEqual(items[4].tag, SPSSHKeyMenuKeyFile);
	XCTAssertEqualObjects(items[4].representedObject, work);
	XCTAssertEqual(items[9].tag, SPSSHKeyMenuManageKeys);
	for (NSMenuItem *item in items) if (!item.isSeparatorItem) XCTAssertEqual(item.target, self);
	XCTAssertFalse([[items valueForKey:@"title"] containsObject:@"Choose File…"], @"no file is chosen here");

	XCTAssertEqual([SPSSHKeyMenu itemInMenu:menu forSelectedKeyPath:work noKey:NO], items[4]);
	XCTAssertEqual([SPSSHKeyMenu itemInMenu:menu forSelectedKeyPath:nil noKey:NO], items[0]);
	XCTAssertEqual([SPSSHKeyMenu itemInMenu:menu forSelectedKeyPath:work noKey:YES], items[1]);
}

- (void)testAKeyOutsideTheListsIsShownByName
{
	NSString *elsewhere = [self key:@"legacy_key"];
	NSMenu *menu = [SPSSHKeyMenu menuWithDefaultKeys:@[] otherKeys:@[] selectedKeyPath:elsewhere noKey:NO target:nil action:@selector(description)];
	XCTAssertEqualObjects([menu.itemArray valueForKey:@"title"], (@[@"Default Keys", @"No SSH key", @"", @"legacy_key (not in SSH Keys)", @"", @"Manage SSH Keys…"]));
	XCTAssertEqualObjects([SPSSHKeyMenu itemInMenu:menu forSelectedKeyPath:elsewhere noKey:NO].representedObject, elsewhere);
}

@end
