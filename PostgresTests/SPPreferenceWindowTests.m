#import <XCTest/XCTest.h>
#import "SPConstants.h"
#import "SPPreferenceController.h"

@interface SPPreferenceWindowTests : XCTestCase
@end

@implementation SPPreferenceWindowTests

/// Settings is wide enough for all its toolbar icons (at 580 pt, Sync and others went behind the » menu), on every
/// pane, and each pane is centred in it. The window is loaded, never shown.
- (void)testEveryPaneKeepsTheWindowWideEnoughForAllToolbarIcons
{
	SPPreferenceController *controller = [[NSClassFromString(@"SPPreferenceController") alloc] init]; // by name: the class isn't exported to the test bundle
	NSWindow *window = controller.window;
	XCTAssertNotNil(window);
	XCTAssertFalse(window.visible);
	NSArray<NSToolbarItem *> *items = window.toolbar.items;
	XCTAssertGreaterThanOrEqual(items.count, 7u);
	for (NSToolbarItem *item in items) {
		[controller displayPreferencePane:item];
		CGFloat width = [window contentRectForFrameRect:window.frame].size.width;
		XCTAssertGreaterThanOrEqual(width, 840, @"%@", item.label);
		NSView *container = window.contentView.subviews.firstObject;
		NSView *pane = container.subviews.firstObject;
		XCTAssertNotNil(pane, @"%@", item.label);
		XCTAssertEqualWithAccuracy(NSMidX(pane.frame), NSWidth(container.frame) / 2, 1, @"%@ is centred", item.label);
	}
	// Every icon fits (none behind the » menu), SSH Keys included
	NSPredicate *isSSHKeys = [NSPredicate predicateWithFormat:@"itemIdentifier == %@", SPPreferenceToolbarSSHKeys];
	XCTAssertEqual([items filteredArrayUsingPredicate:isSSHKeys].count, 1u);
	NSArray *visible = window.toolbar.visibleItems;
	if (visible) XCTAssertEqual(visible.count, items.count, @"%@", [visible valueForKey:@"label"]);
	[window orderOut:nil];
}

@end
