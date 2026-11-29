#import <Cocoa/Cocoa.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import "../Source/SPWindowController.h"

@interface NSObject (SPProductionBandFilterTests)
- (void)showFilter;
- (void)updateTabBar;
@end

/// A production connection's red PRODUCTION band (a titlebar accessory) was built with layout constraints, which put
/// the window under Auto Layout: the MySQL table list's split views then shared their space out evenly, so the
/// 24 pt filter box over the table list grew to half the list and the filter field slid out of view.
@interface SPProductionBandFilterTests : XCTestCase
@end

@implementation SPProductionBandFilterTests

- (void)spin:(NSTimeInterval)s { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }

- (void)testProductionBandKeepsTheTableListFilterBoxInPlace
{
	SPWindowController *controller = [[SPWindowController alloc] initWithWindowNibName:@"MainWindow"];
	[controller showWindow:nil];
	id mysql = [controller addNewConnection];
	XCTAssertNotNil(mysql);
	[self spin:0.3];
	NSWindow *window = [controller window];
	id tablesList = [mysql valueForKey:@"tablesListInstance"];
	NSSplitView *filterSplit = [tablesList valueForKey:@"tableListFilterSplitView"];
	NSSplitView *infoSplit = [tablesList valueForKey:@"tableListSplitView"];
	XCTAssertNotNil(filterSplit);
	XCTAssertNotNil(infoSplit);

	// The production band, as -productionBannerName gives it while connected to a production connection
	Method method = class_getInstanceMethod([mysql class], @selector(productionBannerName));
	XCTAssertTrue(method != NULL);
	IMP original = method_getImplementation(method);
	method_setImplementation(method, imp_implementationWithBlock(^NSString *(id me) { return @"Prod"; }));
	[self addTeardownBlock:^{
		method_setImplementation(method, original);
		NSTabView *tabView = [controller valueForKey:@"tabView"];
		for (NSTabViewItem *item in [tabView tabViewItems]) [tabView removeTabViewItem:item];
		[window orderOut:nil];
		[self spin:0.5];
	}];

	// More than 20 tables: the table list shows its filter
	[tablesList showFilter];
	[self spin:0.6];
	CGFloat filterBox = NSHeight([filterSplit.subviews[0] frame]);
	CGFloat listPane = NSHeight([infoSplit.subviews[0] frame]);
	XCTAssertEqualWithAccuracy(filterBox, 24, 1);

	[controller updateTabBar];
	[self spin:0.6];

	XCTAssertEqualWithAccuracy(NSHeight([filterSplit.subviews[0] frame]), 24, 2.5, @"the filter box keeps its height under the band");
	XCTAssertGreaterThan(NSHeight([infoSplit.subviews[0] frame]), listPane - 40, @"the table list gives up only the band's height, not half its space to the info pane");
}

@end
