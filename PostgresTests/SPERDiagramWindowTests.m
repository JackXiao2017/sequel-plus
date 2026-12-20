#import <XCTest/XCTest.h>
#import "../Source/ERDiagram/SPERDiagram.h"
#import "../Source/ERDiagram/SPERDiagramView.h"
#import "../Source/ERDiagram/SPERDiagramWindowController.h"

/// customers ← orders ← order_lines, products ← order_lines, and audit_log on its own.
static SPERDiagram *SPShopDiagram(void)
{
	NSMutableArray *columns = [NSMutableArray array];
	void (^add)(NSString *, NSString *, NSString *, BOOL) = ^(NSString *table, NSString *column, NSString *type, BOOL pk) {
		[columns addObject:@{@"table": table, @"column": column, @"type": type, @"nullable": @(!pk), @"primaryKey": @(pk)}];
	};
	add(@"customers", @"id", @"int", YES); add(@"customers", @"name", @"varchar(80)", NO); add(@"customers", @"email", @"varchar(255)", NO);
	add(@"orders", @"id", @"bigint", YES); add(@"orders", @"customer_id", @"int", NO); add(@"orders", @"placed_at", @"timestamp with time zone", NO);
	add(@"order_lines", @"order_id", @"bigint", YES); add(@"order_lines", @"line_no", @"int", YES); add(@"order_lines", @"product_id", @"int", NO);
	add(@"order_lines", @"quantity", @"int", NO);
	add(@"products", @"id", @"int", YES); add(@"products", @"title", @"text", NO); add(@"products", @"parent_id", @"int", NO);
	add(@"audit_log", @"id", @"bigint", YES); add(@"audit_log", @"message", @"text", NO);
	NSArray *keys = @[@{@"name": @"fk_customer", @"table": @"orders", @"column": @"customer_id", @"referencedTable": @"customers", @"referencedColumn": @"id"},
					  @{@"name": @"fk_order", @"table": @"order_lines", @"column": @"order_id", @"referencedTable": @"orders", @"referencedColumn": @"id"},
					  @{@"name": @"fk_product", @"table": @"order_lines", @"column": @"product_id", @"referencedTable": @"products", @"referencedColumn": @"id"},
					  @{@"name": @"fk_parent", @"table": @"products", @"column": @"parent_id", @"referencedTable": @"products", @"referencedColumn": @"id"}];
	return [SPERDiagram diagramWithColumnRows:columns foreignKeyRows:keys];
}

@interface SPERDiagramWindowTests : XCTestCase
@property (strong) NSMutableArray<SPERDiagramLoadCompletion> *pending;
@property (strong) NSObject *owner;
@end

@implementation SPERDiagramWindowTests

- (void)setUp
{
	self.continueAfterFailure = NO;
	self.pending = [NSMutableArray array];
	self.owner = [[NSObject alloc] init];
}

- (void)tearDown
{
	[SPERDiagramWindowController closeDiagramsOfOwner:self.owner];
	XCTAssertEqual([SPERDiagramWindowController openControllers].count, 0u);
	[super tearDown];
}

- (void)spin
{
	[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

/// A window whose loader waits for the test (self.pending).
- (SPERDiagramWindowController *)showWithKey:(NSString *)key
{
	__weak SPERDiagramWindowTests *weakSelf = self;
	return [SPERDiagramWindowController showDiagramWithTitle:[@"ER Diagram — " stringByAppendingString:key] owner:self.owner key:key loader:^(SPERDiagramLoadCompletion done) {
		[weakSelf.pending addObject:done];
	}];
}

- (SPERDiagramWindowController *)loadedWindow
{
	SPERDiagramWindowController *controller = [self showWithKey:@"shop"];
	self.pending.lastObject(SPShopDiagram(), nil);
	[self spin];
	return controller;
}

#pragma mark - Window

- (void)testLoadingThenTheDiagram
{
	SPERDiagramWindowController *controller = [self showWithKey:@"shop"];
	XCTAssertTrue(controller.window.isVisible);
	XCTAssertEqualObjects(controller.window.title, @"ER Diagram — shop");
	XCTAssertTrue(controller.isLoading);
	XCTAssertEqual(self.pending.count, 1u);
	XCTAssertEqualObjects(controller.statusLabel.stringValue, @"Reading tables…");
	XCTAssertNil(controller.diagramView.diagram);

	// From another thread, as the readers do
	SPERDiagramLoadCompletion done = self.pending[0];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ done(SPShopDiagram(), nil); });
	for (NSUInteger i = 0; i < 40 && controller.isLoading; i++) [self spin];
	XCTAssertFalse(controller.isLoading);
	XCTAssertEqual(controller.diagramView.diagram.tables.count, 5u);
	XCTAssertEqualObjects(controller.statusLabel.stringValue, @"5 tables, 4 foreign keys");
}

- (void)testOneTableAndOneKeyAreSingular
{
	SPERDiagramWindowController *controller = [self showWithKey:@"one"];
	self.pending[0]([SPERDiagram diagramWithColumnRows:@[@{@"table": @"t", @"column": @"id", @"type": @"int", @"primaryKey": @YES},
														 @{@"table": @"t", @"column": @"t_id", @"type": @"int"}]
										foreignKeyRows:@[@{@"name": @"fk", @"table": @"t", @"column": @"t_id", @"referencedTable": @"t", @"referencedColumn": @"id"}]], nil);
	[self spin];
	XCTAssertEqualObjects(controller.statusLabel.stringValue, @"1 table, 1 foreign key");
}

- (void)testAnEmptyDatabaseSaysSo
{
	SPERDiagramWindowController *controller = [self showWithKey:@"empty"];
	self.pending[0]([SPERDiagram diagramWithColumnRows:@[] foreignKeyRows:@[]], nil);
	[self spin];
	XCTAssertEqualObjects(controller.statusLabel.stringValue, @"No tables");
}

- (void)testAFailureShowsWhyAndReloadReadsAgain
{
	SPERDiagramWindowController *controller = [self showWithKey:@"shop"];
	self.pending[0](nil, [NSError errorWithDomain:@"test" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Access denied"}]);
	[self spin];
	XCTAssertFalse(controller.isLoading);
	XCTAssertEqualObjects(controller.statusLabel.stringValue, @"The tables couldn't be read: Access denied");
	XCTAssertNil(controller.diagramView.diagram);

	[controller reload:nil];
	XCTAssertEqual(self.pending.count, 2u);
	XCTAssertTrue(controller.isLoading);
	self.pending[1](SPShopDiagram(), nil);
	[self spin];
	XCTAssertEqual(controller.diagramView.diagram.tables.count, 5u);
}

- (void)testAnOlderReadArrivingLateIsIgnored
{
	SPERDiagramWindowController *controller = [self showWithKey:@"shop"];
	[controller reload:nil];
	XCTAssertEqual(self.pending.count, 2u);
	self.pending[1](SPShopDiagram(), nil);
	self.pending[0](nil, [NSError errorWithDomain:@"test" code:1 userInfo:@{NSLocalizedDescriptionKey: @"stale"}]);
	[self spin];
	XCTAssertEqualObjects(controller.statusLabel.stringValue, @"5 tables, 4 foreign keys");
	XCTAssertNotNil(controller.diagramView.diagram);
}

- (void)testShowingTheSameKeyAgainReusesTheWindowAndReads
{
	SPERDiagramWindowController *first = [self showWithKey:@"shop"];
	self.pending[0](SPShopDiagram(), nil);
	[self spin];
	SPERDiagramWindowController *again = [self showWithKey:@"shop"];
	XCTAssertEqual(again, first);
	XCTAssertEqual(self.pending.count, 2u, @"read again");
	SPERDiagramWindowController *other = [self showWithKey:@"other"];
	XCTAssertNotEqual(other, first);
	XCTAssertEqual([SPERDiagramWindowController openControllers].count, 2u);

	// Another owner's window with the same key is its own
	NSObject *otherOwner = [[NSObject alloc] init];
	SPERDiagramWindowController *otherOwners = [SPERDiagramWindowController showDiagramWithTitle:@"x" owner:otherOwner key:@"shop" loader:^(SPERDiagramLoadCompletion done) {}];
	XCTAssertNotEqual(otherOwners, first);
	[SPERDiagramWindowController closeDiagramsOfOwner:otherOwner];
	XCTAssertEqual([SPERDiagramWindowController openControllers].count, 2u);
}

- (void)testClosingTheWindowForgetsIt
{
	SPERDiagramWindowController *controller = [self showWithKey:@"shop"];
	[controller.window performClose:nil];
	[self spin];
	XCTAssertEqual([SPERDiagramWindowController openControllers].count, 0u);
	// A read finishing after the close changes nothing (and doesn't crash)
	self.pending[0](SPShopDiagram(), nil);
	[self spin];
}

- (void)testFindPrefersExactThenPrefixThenContaining
{
	SPERDiagramWindowController *controller = [self loadedWindow];
	XCTAssertTrue([controller findTable:@"ORDERS"]);
	XCTAssertEqualObjects(controller.diagramView.selectedTable, @"orders");
	XCTAssertTrue([controller findTable:@"order"]);
	XCTAssertEqualObjects(controller.diagramView.selectedTable, @"order_lines", @"the first prefix match by name");
	XCTAssertTrue([controller findTable:@"duct"]);
	XCTAssertEqualObjects(controller.diagramView.selectedTable, @"products");
	XCTAssertFalse([controller findTable:@"nothing"]);
	XCTAssertEqualObjects(controller.diagramView.selectedTable, @"products", @"unchanged");
	XCTAssertFalse([controller findTable:@"  "]);

	controller.findField.stringValue = @"audit";
	[controller find:controller.findField];
	XCTAssertEqualObjects(controller.diagramView.selectedTable, @"audit_log");
}

- (void)testZoom
{
	SPERDiagramWindowController *controller = [self loadedWindow];
	CGFloat start = controller.scrollView.magnification;
	[controller zoomIn:nil];
	XCTAssertGreaterThan(controller.scrollView.magnification, start);
	[controller zoomOut:nil];
	[controller zoomOut:nil];
	XCTAssertLessThan(controller.scrollView.magnification, start);
	for (NSUInteger i = 0; i < 50; i++) [controller zoomOut:nil];
	XCTAssertGreaterThanOrEqual(controller.scrollView.magnification, controller.scrollView.minMagnification);
	[controller zoomToFit:nil];
	XCTAssertLessThanOrEqual(controller.scrollView.magnification, 1.0, @"never larger than actual size");
}

- (void)testExportWritesPNGAndPDF
{
	SPERDiagramWindowController *controller = [self loadedWindow];
	controller.diagramView.selectedTable = @"orders";
	NSURL *directory = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]] isDirectory:YES];
	[[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL];
	[self addTeardownBlock:^{ [[NSFileManager defaultManager] removeItemAtURL:directory error:NULL]; }];

	NSError *error = nil;
	NSURL *png = [directory URLByAppendingPathComponent:@"shop.png"];
	XCTAssertTrue([controller writeToURL:png error:&error], @"%@", error);
	NSData *pngData = [NSData dataWithContentsOfURL:png];
	const unsigned char signature[] = {0x89, 'P', 'N', 'G'};
	XCTAssertEqual(memcmp(pngData.bytes, signature, 4), 0);
	NSBitmapImageRep *image = [NSBitmapImageRep imageRepWithData:pngData];
	// The tables and the margin, at 2x (not the rest of the window)
	NSSize used = NSZeroSize;
	for (SPERTable *table in controller.diagramView.diagram.tables) {
		NSRect frame = [controller.diagramView frameOfTable:table.name];
		used = NSMakeSize(MAX(used.width, NSMaxX(frame) + SPERDiagramMargin), MAX(used.height, NSMaxY(frame) + SPERDiagramMargin));
	}
	XCTAssertLessThan(used.width, NSWidth(controller.diagramView.bounds), @"the window is wider than the tables");
	XCTAssertEqual(image.pixelsWide, (NSInteger)ceil(used.width * 2), @"2x");
	XCTAssertEqual(image.pixelsHigh, (NSInteger)ceil(used.height * 2));

	NSURL *pdf = [directory URLByAppendingPathComponent:@"shop.PDF"];
	XCTAssertTrue([controller writeToURL:pdf error:&error], @"%@", error);
	NSData *pdfData = [NSData dataWithContentsOfURL:pdf];
	XCTAssertEqualObjects([[NSString alloc] initWithData:[pdfData subdataWithRange:NSMakeRange(0, 4)] encoding:NSASCIIStringEncoding], @"%PDF");
	XCTAssertEqualObjects(controller.diagramView.selectedTable, @"orders", @"the selection is back after the export");

	XCTAssertFalse([controller writeToURL:[NSURL fileURLWithPath:@"/nonexistent-directory/x.png"] error:&error]);
	XCTAssertNotNil(error);
}

#pragma mark - View

- (void)testTablesAreWhereTheLayoutPutsThemAndCanBeMoved
{
	SPERDiagramView *view = [[SPERDiagramView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
	view.diagram = SPShopDiagram();
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:view.diagram sizer:^NSSize(SPERTable *table) { return [SPERDiagramView sizeOfTable:table]; }];
	for (SPERTable *table in view.diagram.tables) XCTAssertTrue(NSEqualRects([view frameOfTable:table.name], [frames[table.name] rectValue]), @"%@", table.name);
	XCTAssertTrue(NSEqualRects([view frameOfTable:@"nope"], NSZeroRect));

	// The view holds every table
	for (SPERTable *table in view.diagram.tables) XCTAssertTrue(NSContainsRect(view.bounds, [view frameOfTable:table.name]));

	NSRect orders = [view frameOfTable:@"orders"];
	XCTAssertEqualObjects([view tableAtPoint:NSMakePoint(NSMidX(orders), NSMidY(orders))], @"orders");
	XCTAssertNil([view tableAtPoint:NSMakePoint(1, 1)]);

	[view moveTable:@"orders" toOrigin:NSMakePoint(3000, 2000)];
	XCTAssertTrue(NSEqualPoints([view frameOfTable:@"orders"].origin, NSMakePoint(3000, 2000)));
	XCTAssertGreaterThan(NSWidth(view.bounds), 3000 + NSWidth(orders));
	[view moveTable:@"orders" toOrigin:NSMakePoint(-50, -10)];
	XCTAssertTrue(NSEqualPoints([view frameOfTable:@"orders"].origin, NSZeroPoint), @"not off the top left");

	[view arrange];
	XCTAssertTrue(NSEqualRects([view frameOfTable:@"orders"], [frames[@"orders"] rectValue]));
}

- (void)testATableIsSizedToItsLongestNameAndType
{
	SPERTable *table = [SPShopDiagram() tableNamed:@"orders"];
	NSSize size = [SPERDiagramView sizeOfTable:table];
	SPERTable *wider = [SPShopDiagram() tableNamed:@"orders"];
	wider.columns[2].type = [@"" stringByPaddingToLength:40 withString:@"x" startingAtIndex:0];
	XCTAssertGreaterThan([SPERDiagramView sizeOfTable:wider].width, size.width);
	XCTAssertEqual([SPERDiagramView sizeOfTable:wider].height, size.height);
	SPERTable *huge = [SPShopDiagram() tableNamed:@"orders"];
	huge.columns[2].type = [@"" stringByPaddingToLength:500 withString:@"x" startingAtIndex:0];
	XCTAssertLessThanOrEqual([SPERDiagramView sizeOfTable:huge].width, 460, @"capped (the type is cut short)");
	XCTAssertGreaterThan([SPERDiagramView sizeOfTable:[SPShopDiagram() tableNamed:@"order_lines"]].height, size.height, @"one more column");
}

- (void)testClickingSelectsAndDraggingMoves
{
	SPERDiagramWindowController *controller = [self loadedWindow];
	SPERDiagramView *view = controller.diagramView;
	__block NSString *reported = @"none";
	view.selectionDidChange = ^(NSString *table) { reported = table; };
	NSRect products = [view frameOfTable:@"products"];
	NSPoint inside = NSMakePoint(NSMinX(products) + 20, NSMinY(products) + 10);
	NSEvent *(^mouse)(NSEventType, NSPoint) = ^NSEvent *(NSEventType type, NSPoint point) {
		NSPoint inWindow = [view convertPoint:point toView:nil];
		return [NSEvent mouseEventWithType:type location:inWindow modifierFlags:0 timestamp:0 windowNumber:view.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
	};
	[view mouseDown:mouse(NSEventTypeLeftMouseDown, inside)];
	XCTAssertEqualObjects(view.selectedTable, @"products");
	XCTAssertEqualObjects(reported, @"products");
	[view mouseDragged:mouse(NSEventTypeLeftMouseDragged, NSMakePoint(inside.x + 30, inside.y + 40))];
	[view mouseUp:mouse(NSEventTypeLeftMouseUp, NSMakePoint(inside.x + 30, inside.y + 40))];
	XCTAssertTrue(NSEqualPoints([view frameOfTable:@"products"].origin, NSMakePoint(NSMinX(products) + 30, NSMinY(products) + 40)));

	// A click on nothing clears the selection
	NSRect all = NSZeroRect;
	for (SPERTable *table in view.diagram.tables) all = NSUnionRect(all, [view frameOfTable:table.name]);
	[view mouseDown:mouse(NSEventTypeLeftMouseDown, NSMakePoint(5, 5))];
	[view mouseUp:mouse(NSEventTypeLeftMouseUp, NSMakePoint(5, 5))];
	XCTAssertNil(view.selectedTable);
	XCTAssertNil(reported);
}

/// Not a check: draws the sample diagram (light and dark) to PNGs for a person to look at, when SP_ER_DIAGRAM_SNAPSHOT_DIR is set.
- (void)testSnapshotForReview
{
	NSString *directory = [[NSProcessInfo processInfo] environment][@"SP_ER_DIAGRAM_SNAPSHOT_DIR"];
	if (![directory length]) directory = [[NSUserDefaults standardUserDefaults] stringForKey:@"SPERDiagramSnapshotDir"];
	if (![directory length]) { XCTSkip(@"set SP_ER_DIAGRAM_SNAPSHOT_DIR to write snapshots"); }
	SPERDiagramWindowController *controller = [self loadedWindow];
	controller.diagramView.selectedTable = @"orders";
	for (NSString *name in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
		controller.window.appearance = [NSAppearance appearanceNamed:name];
		[controller.window displayIfNeeded];
		NSView *content = controller.window.contentView;
		NSBitmapImageRep *rep = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
		[content cacheDisplayInRect:content.bounds toBitmapImageRep:rep];
		[[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[directory stringByAppendingPathComponent:[name stringByAppendingString:@".png"]] atomically:YES];
	}
	[controller writeToURL:[NSURL fileURLWithPath:[directory stringByAppendingPathComponent:@"export.png"]] error:NULL];
}

@end
