//
//  SPMySQLProductionWriteTests.m
//  Sequel Plus
//
//  On a production MySQL connection the Content grid's row saves, a view's cell saves and the Query results' cell
//  saves ask first; Cancel writes nothing (Content keeps the row being edited, with its edits). On the throwaway
//  docker container sp-mysql8 (127.0.0.1:55438, user sp_test, database sp_test; see SPMySQLFieldEditorSheetTests),
//  skipped when it isn't running. Tables pw_*, made and dropped here. The alert is answered by a stand-in.
//

#import <Cocoa/Cocoa.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import "../Source/SPWindowController.h"

@interface NSObject (SPMySQLProductionWriteTests)
+ (void)setAnswerer:(BOOL (^)(NSAlert *alert))answerer;
- (id)connectionController;
- (void)initiateConnection:(id)sender;
- (id)getConnection;
- (BOOL)isConnected;
- (BOOL)isWorking;
- (id)queryString:(NSString *)query;
- (NSArray *)getRowAsArray;
- (BOOL)queryErrored;
- (NSString *)lastErrorMessage;
- (void)loadTable:(NSString *)table ofType:(NSInteger)type;
- (void)viewContent:(id)sender;
- (void)viewQuery:(id)sender;
- (id)tableContentInstance;
- (id)addNewConnection;
- (id)customQueryInstance;
- (void)updateTables:(id)sender;
- (void)performQueries:(NSArray *)queries withCallback:(SEL)callback;
- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row;
- (void)tableView:(NSTableView *)tableView setObjectValue:(id)value forTableColumn:(NSTableColumn *)column row:(NSInteger)row;
- (id)cellDataAtRow:(NSUInteger)row column:(NSUInteger)column;
- (void)addRow:(id)sender;
@end

/// What -productionBannerName gives while a test runs (nil: not a production connection).
static NSString *SPPWProductionName = nil;

@interface SPMySQLProductionWriteTests : XCTestCase
@property (strong) id document;
@property (strong) SPWindowController *controller;
@property (strong) id content;
@property (strong) NSTableView *grid;
@property (strong) NSMutableArray<NSAlert *> *asked;
@property (assign) BOOL answer;
@end

@implementation SPMySQLProductionWriteTests

- (BOOL)spinUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout
{
	NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
	while (!condition()) {
		if ([end timeIntervalSinceNow] < 0) return NO;
		[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
	}
	return YES;
}

- (void)spin:(NSTimeInterval)seconds
{
	[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

- (void)run:(NSString *)sql
{
	id connection = [self.document getConnection];
	[connection queryString:sql];
	XCTAssertFalse([connection queryErrored], @"%@: %@", sql, [connection lastErrorMessage]);
}

- (id)value:(NSString *)sql
{
	return [[[[self.document getConnection] queryString:sql] getRowAsArray] firstObject];
}

- (void)dropFixture:(id)connection
{
	[connection queryString:@"DROP VIEW IF EXISTS pw_view"];
	[connection queryString:@"DROP TABLE IF EXISTS pw_items"];
}

- (void)setUp
{
	[super setUp];
	self.continueAfterFailure = NO;
	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	NSDictionary *original = [prefs volatileDomainForName:NSArgumentDomain] ?: @{};
	NSMutableDictionary *domain = [original mutableCopy];
	[domain addEntriesFromDictionary:@{@"EditInSheetEnabled": @NO, @"LoadBlobsAsNeeded": @NO, @"ReloadAfterEditingRow": @YES, @"ReloadAfterAddingRow": @YES}];
	[prefs removeVolatileDomainForName:NSArgumentDomain];
	[prefs setVolatileDomain:domain forName:NSArgumentDomain];

	// The alert's stand-in
	Class confirmation = NSClassFromString(@"SPProductionWriteConfirmation");
	XCTAssertNotNil(confirmation);
	NSMutableArray *asked = [NSMutableArray array];
	self.asked = asked;
	__weak SPMySQLProductionWriteTests *weakSelf = self;
	[(id)confirmation setAnswerer:^BOOL(NSAlert *alert) {
		[asked addObject:alert];
		return weakSelf.answer;
	}];

	SPWindowController *controller = [[SPWindowController alloc] initWithWindowNibName:@"MainWindow"];
	[controller showWindow:nil];
	id mysql = [controller addNewConnection];
	self.document = mysql;
	self.controller = controller;

	// Production as the test says
	Method method = class_getInstanceMethod([mysql class], @selector(productionBannerName));
	XCTAssertTrue(method != NULL);
	IMP originalBanner = method_getImplementation(method);
	method_setImplementation(method, imp_implementationWithBlock(^NSString *(id me) { return SPPWProductionName; }));
	SPPWProductionName = @"Prod";

	[self spin:0.3];
	[self addTeardownBlock:^{
		[(id)confirmation setAnswerer:nil];
		NSWindow *window = [controller window];
		for (NSInteger tries = 0; window.attachedSheet && tries < 5; tries++) { [window endSheet:window.attachedSheet]; [weakSelf spin:0.1]; }
		SPPWProductionName = nil;
		if ([[mysql getConnection] isConnected]) [weakSelf dropFixture:[mysql getConnection]];
		NSTabView *tabView = [controller valueForKey:@"tabView"];
		for (NSTabViewItem *item in [tabView tabViewItems]) [tabView removeTabViewItem:item];
		[window orderOut:nil];
		[weakSelf spin:0.5];
		method_setImplementation(method, originalBanner);
		[prefs removeVolatileDomainForName:NSArgumentDomain];
		[prefs setVolatileDomain:original forName:NSArgumentDomain];
	}];

	id form = [mysql connectionController];
	[form setValue:@0 forKey:@"type"]; // SPTCPIPConnection
	[form setValue:@"127.0.0.1" forKey:@"host"];
	[form setValue:@"55438" forKey:@"port"];
	[form setValue:@"sp_test" forKey:@"user"];
	[form setValue:@"sptest" forKey:@"password"];
	[form setValue:@"sp_test" forKey:@"database"];
	[form initiateConnection:nil];
	if (![self spinUntil:^BOOL{ return [[mysql getConnection] isConnected] && ![mysql isWorking]; } timeout:20]) {
		for (NSWindow *window in [NSApp windows]) if ([window attachedSheet]) [window endSheet:[window attachedSheet]];
		return;
	}

	[self dropFixture:[mysql getConnection]];
	[self run:@"CREATE TABLE pw_items (id INT PRIMARY KEY, name VARCHAR(40) NULL) ENGINE=InnoDB"];
	[self run:@"INSERT INTO pw_items VALUES (1, 'Ann'), (2, 'Bob'), (3, 'Cy')"];
	[self run:@"CREATE VIEW pw_view AS SELECT id, name FROM pw_items"];
	[[mysql valueForKey:@"tablesListInstance"] updateTables:nil];
	[[controller window] makeKeyAndOrderFront:nil];

	self.content = [mysql tableContentInstance];
	self.grid = [self.content valueForKey:@"tableContentView"];
}

- (BOOL)connected
{
	return [[self.document getConnection] isConnected] && self.grid;
}

- (void)showTable:(NSString *)table ofType:(NSInteger)type
{
	[self.document loadTable:table ofType:type];
	[self.document viewContent:nil];
	__weak SPMySQLProductionWriteTests *weakSelf = self;
	XCTAssertTrue([self spinUntil:^BOOL{ return ![weakSelf.document isWorking] && [weakSelf.grid numberOfRows] == 3 && [weakSelf column:@"name" of:weakSelf.grid]; } timeout:20], @"%@", table);
	[self spin:0.2];
}

- (NSTableColumn *)column:(NSString *)name of:(NSTableView *)grid
{
	for (NSTableColumn *column in [grid tableColumns]) {
		if ([[[column headerCell] stringValue] isEqualToString:name]) return column;
	}
	return nil;
}

- (NSInteger)rowWithId:(NSString *)value
{
	for (NSInteger row = 0; row < [self.grid numberOfRows]; row++) {
		if ([[self.content tableView:self.grid objectValueForTableColumn:[self column:@"id" of:self.grid] row:row] isEqual:value]) return row;
	}
	XCTFail(@"no row %@", value);
	return -1;
}

- (id)stored:(NSString *)name row:(NSInteger)row
{
	return [[self.content valueForKey:@"tableValues"] cellDataAtRow:(NSUInteger)row column:(NSUInteger)[[[self column:name of:self.grid] identifier] integerValue]];
}

/// Edits a cell of a row in the grid (as the in-cell editor ending), then selects another row: the row's save.
- (void)editRowWithId:(NSString *)rowId name:(NSString *)name thenSelectRowWithId:(NSString *)otherId
{
	NSInteger row = [self rowWithId:rowId];
	[self.grid selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
	[self.content tableView:self.grid setObjectValue:name forTableColumn:[self column:@"name" of:self.grid] row:row];
	[self.grid selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)[self rowWithId:otherId]] byExtendingSelection:NO];
	__weak SPMySQLProductionWriteTests *weakSelf = self;
	[self spinUntil:^BOOL{ return ![weakSelf.document isWorking]; } timeout:20];
	[self spin:0.2];
}

#pragma mark - Content

- (void)testCancelledRowSaveWritesNothingAndKeepsTheRowEdited
{
	if (![self connected]) return;
	[self showTable:@"pw_items" ofType:0];

	self.answer = NO;
	[self editRowWithId:@"2" name:@"Bobby" thenSelectRowWithId:@"3"];

	XCTAssertEqual(self.asked.count, 1u);
	NSString *text = self.asked.firstObject.informativeText;
	XCTAssertTrue([text containsString:@"“Prod”"], @"%@", text);
	XCTAssertTrue([text containsString:@"“pw_items”"], @"%@", text);
	XCTAssertTrue([text containsString:@"name: “Bob” → “Bobby”"], @"%@", text);
	XCTAssertFalse([text containsString:@"id:"], @"only the changed column: %@", text);

	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 2"], @"Bob", @"nothing written");
	XCTAssertTrue([[self.content valueForKey:@"isEditingRow"] boolValue], @"the row is still being edited");
	NSInteger row = [[self.content valueForKey:@"currentlyEditingRow"] integerValue];
	XCTAssertEqual([self.grid selectedRow], row, @"and selected again");
	XCTAssertEqualObjects([self stored:@"name" row:row], @"Bobby", @"with its edit");

	// Saved when confirmed (leaving the row again)
	self.answer = YES;
	[self.grid selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)[self rowWithId:@"3"]] byExtendingSelection:NO];
	[self spinUntil:^BOOL{ return ![self.document isWorking]; } timeout:20];
	XCTAssertEqual(self.asked.count, 2u);
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 2"], @"Bobby");
	XCTAssertFalse([[self.content valueForKey:@"isEditingRow"] boolValue]);
}

- (void)testConfirmedRowSaveWrites
{
	if (![self connected]) return;
	[self showTable:@"pw_items" ofType:0];

	self.answer = YES;
	[self editRowWithId:@"1" name:@"Annie" thenSelectRowWithId:@"3"];
	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 1"], @"Annie");
}

- (void)testNotProductionSavesWithoutAsking
{
	if (![self connected]) return;
	SPPWProductionName = nil;
	[self showTable:@"pw_items" ofType:0];

	self.answer = NO;
	[self editRowWithId:@"1" name:@"Annie" thenSelectRowWithId:@"3"];
	XCTAssertEqual(self.asked.count, 0u);
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 1"], @"Annie");
}

- (void)testCancelledNewRowIsNotInsertedAndStaysEdited
{
	if (![self connected]) return;
	[self showTable:@"pw_items" ofType:0];

	[self.content addRow:nil];
	[[self.controller window] makeFirstResponder:self.grid]; // ends the in-cell editor addRow: starts
	NSInteger row = [self.grid numberOfRows] - 1;
	[self.content tableView:self.grid setObjectValue:@"9" forTableColumn:[self column:@"id" of:self.grid] row:row];
	[self.content tableView:self.grid setObjectValue:@"Dee" forTableColumn:[self column:@"name" of:self.grid] row:row];

	self.answer = NO;
	[self.grid selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
	[self spin:0.2];

	XCTAssertEqual(self.asked.count, 1u);
	NSString *text = self.asked.firstObject.informativeText;
	XCTAssertTrue([text containsString:@"id: “9”"], @"%@", text);
	XCTAssertTrue([text containsString:@"name: “Dee”"], @"%@", text);
	XCTAssertEqualObjects([self value:@"SELECT COUNT(*) FROM pw_items"], @"3", @"nothing inserted");
	XCTAssertTrue([[self.content valueForKey:@"isEditingNewRow"] boolValue], @"the new row is still being edited");
	XCTAssertEqual([self.grid selectedRow], row);
	XCTAssertEqualObjects([self stored:@"name" row:row], @"Dee");
}

- (void)testCancelledViewCellWritesNothing
{
	if (![self connected]) return;
	[self showTable:@"pw_view" ofType:1]; // SPTableTypeView

	self.answer = NO;
	NSInteger row = [self rowWithId:@"2"];
	[self.content tableView:self.grid setObjectValue:@"Bobby" forTableColumn:[self column:@"name" of:self.grid] row:row];
	[self spinUntil:^BOOL{ return ![self.document isWorking]; } timeout:20];

	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertTrue([self.asked.firstObject.informativeText containsString:@"name: “Bob” → “Bobby”"], @"%@", self.asked.firstObject.informativeText);
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 2"], @"Bob");

	// The cell is being edited again, with the edit; saved once confirmed
	XCTAssertTrue([self spinUntil:^BOOL{ return [self.grid currentEditor] != nil; } timeout:2]);
	XCTAssertEqual([self.grid editedRow], row);
	XCTAssertEqualObjects([[self.grid currentEditor] string], @"Bobby");
	self.answer = YES;
	XCTAssertTrue([[self.grid window] makeFirstResponder:nil]);
	[self spinUntil:^BOOL{ return ![self.document isWorking]; } timeout:20];
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 2"], @"Bobby");
}

#pragma mark - Query results

- (void)testCancelledQueryResultCellWritesNothing
{
	if (![self connected]) return;
	id query = [self.document customQueryInstance];
	NSTableView *grid = [query valueForKey:@"customQueryView"];
	[self.document viewQuery:nil];
	[query performQueries:@[@"SELECT id, name FROM pw_items ORDER BY id"] withCallback:NULL];
	XCTAssertTrue([self spinUntil:^BOOL{ return ![self.document isWorking] && [grid numberOfRows] == 3; } timeout:20]);

	self.answer = NO;
	[query tableView:grid setObjectValue:@"Cyrus" forTableColumn:[self column:@"name" of:grid] row:2];
	[self spinUntil:^BOOL{ return ![self.document isWorking]; } timeout:20];
	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertTrue([self.asked.firstObject.informativeText containsString:@"“pw_items”"], @"%@", self.asked.firstObject.informativeText);
	XCTAssertTrue([self.asked.firstObject.informativeText containsString:@"name: “Cy” → “Cyrus”"], @"%@", self.asked.firstObject.informativeText);
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 3"], @"Cy");

	// The cell is being edited again, with the edit; saved once confirmed
	XCTAssertTrue([self spinUntil:^BOOL{ return [grid currentEditor] != nil; } timeout:2]);
	XCTAssertEqual([grid editedRow], 2);
	XCTAssertEqualObjects([[grid currentEditor] string], @"Cyrus");
	self.answer = YES;
	XCTAssertTrue([[grid window] makeFirstResponder:nil]);
	[self spinUntil:^BOOL{ return ![self.document isWorking]; } timeout:20];
	XCTAssertEqual(self.asked.count, 2u);
	XCTAssertEqualObjects([self value:@"SELECT name FROM pw_items WHERE id = 3"], @"Cyrus");
}

@end
