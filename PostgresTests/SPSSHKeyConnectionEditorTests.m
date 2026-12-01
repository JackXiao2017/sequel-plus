//
//  SPSSHKeyConnectionEditorTests.m
//  The connection editor's SSH Key pop-up (SPSSHKeyMenu): SSH Password always shows, the key is chosen by name from
//  Settings ▸ SSH Keys, or Default Keys, or No SSH key; no file is chosen there.
//  (Named to run after SPConnectionScreenLayoutTests, which counts the layouts of every connection editor alive.)
//

#import <Cocoa/Cocoa.h>
#import <XCTest/XCTest.h>
#import "../Source/SPWindowController.h"
#import "../Source/SSHKeys/SPSSHKeyMenu.h"

@interface NSObject (SPSSHKeyConnectionEditorTests)
- (id)connectionController;
- (IBAction)sshKeyPopUpChanged:(id)sender;
- (NSInteger)sshKeyLocationEnabled;
- (NSString *)sshKeyLocation;
- (NSInteger)sshNoKey;
- (void)setSshKeyLocationEnabled:(NSInteger)enabled;
- (void)setSshKeyLocation:(NSString *)location;
- (void)setSshNoKey:(NSInteger)noKey;
@end

@interface SPSSHKeyConnectionEditorTests : XCTestCase
@end

@implementation SPSSHKeyConnectionEditorTests

- (NSMenuItem *)item:(SPSSHKeyMenuTag)tag path:(NSString *)path
{
	NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"x" action:nil keyEquivalent:@""];
	item.tag = tag;
	item.representedObject = path;
	return item;
}

- (void)testSSHKeyPopUpChoosesByName
{
	SPWindowController *controller = [[SPWindowController alloc] initWithWindowNibName:@"MainWindow"];
	XCTAssertNotNil([controller window]);
	id mysql = [controller addNewConnection];
	XCTAssertNotNil(mysql);
	id connection = [mysql connectionController];
	[self addTeardownBlock:^{
		NSTabView *tabView = [controller valueForKey:@"tabView"];
		for (NSTabViewItem *item in [tabView tabViewItems]) [tabView removeTabViewItem:item];
		[[controller window] orderOut:nil];
		[[controller window] close];
		[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
	}];

	NSPopUpButton *popUp = [connection valueForKey:@"sshKeyPopUp"];
	NSButton *oldButton = [connection valueForKey:@"sshSSHKeyButton"];
	NSTextField *password = nil, *passwordLabel = nil, *keyLabel = nil;
	for (NSView *view in popUp.superview.subviews) {
		if ([[[view infoForBinding:NSValueBinding] objectForKey:NSObservedKeyPathKey] isEqualToString:@"sshPassword"]) password = (NSTextField *)view;
		if ([view isKindOfClass:[NSTextField class]] && !view.hidden && [[(NSTextField *)view stringValue] isEqualToString:@"SSH Password:"]) passwordLabel = (NSTextField *)view;
		if ([view isKindOfClass:[NSTextField class]] && !view.hidden && [[(NSTextField *)view stringValue] isEqualToString:@"SSH Key:"]) keyLabel = (NSTextField *)view;
	}
	XCTAssertNotNil(password);
	XCTAssertNotNil(keyLabel, @"labelled SSH Key:");
	XCTAssertEqualWithAccuracy(NSMidY(keyLabel.frame), NSMidY(popUp.frame), 4, @"the label is on the pop-up's row");
	XCTAssertEqualWithAccuracy(NSMinX(popUp.frame), NSMinX(password.frame) - 3, 1, @"lined up with SSH Password");
	XCTAssertEqualWithAccuracy(NSMinY(password.frame) - NSMinY(popUp.frame), 36, 4, @"the row right under SSH Password");
	XCTAssertEqualWithAccuracy(NSMidY(passwordLabel.frame), NSMidY(password.frame), 4);
	XCTAssertNotNil(popUp);
	XCTAssertEqual(popUp.superview, oldButton.superview, @"in the SSH form");
	XCTAssertTrue(oldButton.hidden, @"no file chooser");
	XCTAssertFalse(password.hidden);
	XCTAssertLessThan(NSMaxY(popUp.frame), NSMinY(password.frame) + 1, @"under SSH Password");
	XCTAssertEqualObjects(popUp.titleOfSelectedItem, @"Default Keys");
	XCTAssertNil([[popUp.itemArray valueForKey:@"title"] firstObjectCommonWithArray:@[@"Choose File…"]]);

	NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SPSSHKeyConnectionEditorTests-id_test"];
	[connection sshKeyPopUpChanged:[self item:SPSSHKeyMenuKeyFile path:path]];
	XCTAssertEqual([connection sshKeyLocationEnabled], NSOnState);
	XCTAssertEqual([connection sshNoKey], NSOffState);
	XCTAssertEqualObjects([connection sshKeyLocation], path);
	XCTAssertTrue([popUp.titleOfSelectedItem hasPrefix:@"SPSSHKeyConnectionEditorTests-id_test"], @"%@", popUp.titleOfSelectedItem);
	XCTAssertFalse(password.hidden, @"the password stays");

	[connection sshKeyPopUpChanged:[self item:SPSSHKeyMenuNoKey path:nil]];
	XCTAssertEqual([connection sshNoKey], NSOnState);
	XCTAssertEqual([connection sshKeyLocationEnabled], NSOffState);
	XCTAssertEqualObjects(popUp.titleOfSelectedItem, @"No SSH key");

	[connection sshKeyPopUpChanged:[self item:SPSSHKeyMenuDefaultKeys path:nil]];
	XCTAssertEqual([connection sshNoKey], NSOffState);
	XCTAssertEqual([connection sshKeyLocationEnabled], NSOffState);
	XCTAssertEqualObjects(popUp.titleOfSelectedItem, @"Default Keys");

	// A favorite loaded with No SSH key shows it
	[connection setSshNoKey:NSOnState];
	XCTAssertEqualObjects(popUp.titleOfSelectedItem, @"No SSH key");
}

@end
