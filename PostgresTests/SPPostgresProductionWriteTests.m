//
//  SPPostgresProductionWriteTests.m
//  Sequel Plus
//
//  On a production Postgres connection the Content grid's cell saves, Add, Duplicate and a new row's insert, and the
//  Query results' cell saves ask first; Cancel writes nothing. On the pg18 test server (content fixture). The alert is
//  answered by a stand-in.
//

#import <XCTest/XCTest.h>
#import <PostgresKit/PostgresKit.h>
#import "SPPostgresTestServers.h"
#import "../Source/SPWindowController.h"
#import "../Source/Postgres/SPPostgresDocument.h"
#import "../Source/Postgres/SPPostgresSidebarController.h"
#import "../Source/Postgres/SPPostgresConnector.h"
#import "../Source/Postgres/SPPostgresFavorite.h"
#import "../Source/Postgres/SPPostgresContentController.h"
#import "../Source/Postgres/SPPostgresQueryController.h"
#import "../Source/Postgres/SPPostgresTaskRunner.h"

static const NSUInteger SPPWTestPort = 55418;

@interface NSObject (SPPostgresProductionWriteTests)
+ (void)setAnswerer:(BOOL (^)(NSAlert *alert))answerer;
@end

@interface SPPostgresProductionWriteTests : XCTestCase
@property (strong) SPWindowController *controller;
@property (strong) SPPostgresFavorite *favorite;
@property (strong) SPPostgresDocument *document;
@property (strong) PGPostgresConnection *other;
@property (strong) NSMutableArray<NSAlert *> *alerts;
@property (strong) NSMutableArray<NSAlert *> *asked;
@property (assign) BOOL answer;
@end

@implementation SPPostgresProductionWriteTests

- (BOOL)spinUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout
{
	NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
	while (!condition() && [deadline timeIntervalSinceNow] > 0) {
		[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
	}
	return condition();
}

- (void)setUp
{
	self.continueAfterFailure = NO;
	[SPPostgresTestServers loadFixtureNamed:@"content" onPort:SPPWTestPort];

	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	NSDictionary *original = [prefs volatileDomainForName:NSArgumentDomain] ?: @{};
	NSMutableDictionary *domain = [original mutableCopy];
	[domain addEntriesFromDictionary:@{@"EditInSheetEnabled": @NO, @"LimitResults": @YES, @"LimitResultsValue": @1000}];
	[prefs removeVolatileDomainForName:NSArgumentDomain];
	[prefs setVolatileDomain:domain forName:NSArgumentDomain];

	Class confirmation = NSClassFromString(@"SPProductionWriteConfirmation");
	XCTAssertNotNil(confirmation);
	NSMutableArray *asked = [NSMutableArray array];
	self.asked = asked;
	__weak SPPostgresProductionWriteTests *weakSelf = self;
	[(id)confirmation setAnswerer:^BOOL(NSAlert *alert) {
		[asked addObject:alert];
		return weakSelf.answer;
	}];
	[self addTeardownBlock:^{
		[(id)confirmation setAnswerer:nil];
		[prefs removeVolatileDomainForName:NSArgumentDomain];
		[prefs setVolatileDomain:original forName:NSArgumentDomain];
	}];

	SPPostgresFavorite *favorite = [[SPPostgresFavorite alloc] init];
	favorite.name = @"Prod PG";
	favorite.type = SPPostgresTCPIPConnection;
	favorite.host = @"127.0.0.1";
	favorite.port = SPPWTestPort;
	favorite.user = @"pgkit_test";
	favorite.database = @"pgkit_test";
	favorite.production = YES;
	self.favorite = favorite;

	self.controller = [[SPWindowController alloc] initWithWindowNibName:@"MainWindow"];
	XCTAssertNotNil([self.controller window]);

	SPPostgresConnector *connector = [[SPPostgresConnector alloc] initWithFavorite:favorite password:@"pgkit" sshPassword:nil parentWindow:nil];
	__block PGPostgresConnection *connection = nil;
	__block NSError *error = nil;
	__block BOOL done = NO;
	[connector connectWithCompletion:^(PGPostgresConnection *theConnection, NSError *theError) {
		connection = theConnection;
		error = theError;
		done = YES;
	}];
	XCTAssertTrue([self spinUntil:^BOOL{ return done; } timeout:20]);
	XCTAssertNotNil(connection, @"%@", error);

	self.document = [[SPPostgresDocument alloc] initWithConnection:connection connector:connector favorite:favorite];
	NSMutableArray *alerts = [NSMutableArray array];
	self.alerts = alerts;
	self.document.alertPresenter = ^(NSAlert *alert) { [alerts addObject:alert]; };
	[self.controller addTabDocument:self.document atIndex:0 select:YES];
	[self.controller showWindow:nil]; // a cell edited again after Cancel needs the grid in a window
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30]);

	self.other = [SPPostgresTestServers connectedConnectionOnPort:SPPWTestPort];
}

- (void)tearDown
{
	NSWindow *window = [self.controller window];
	if (window.attachedSheet) [window endSheet:window.attachedSheet];
	[SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30];
	NSTabView *tabView = [self.controller valueForKey:@"tabView"];
	for (NSTabViewItem *item in [tabView tabViewItems]) [tabView removeTabViewItem:item];
	[window orderOut:nil];
	self.document = nil;
	self.controller = nil;
	[self.other execute:@"DROP TABLE IF EXISTS content_test.pw_required"];
	[self.other disconnect];
	self.other = nil;
	[super tearDown];
}

#pragma mark - Helpers

- (SPPostgresContentController *)content
{
	return self.document.contentController;
}

- (NSTableView *)grid
{
	return self.content.tableView;
}

- (void)selectTable:(NSString *)table
{
	[self.document.sidebar reloadSchema:@"content_test"];
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30]);
	XCTAssertTrue([self.document.sidebar selectTableNamed:table], @"%@", table);
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30]);
	self.content.taskRunner = [SPPostgresTaskRunner inlineRunnerWithConnection:self.document.connection];
}

- (NSTableColumn *)columnNamed:(NSString *)name in:(NSTableView *)grid
{
	for (NSTableColumn *column in [grid tableColumns]) {
		if ([[[column headerCell] stringValue] isEqualToString:name]) return column;
	}
	XCTFail(@"No column %@", name);
	return nil;
}

- (id)valueAtRow:(NSInteger)row column:(NSString *)name
{
	return [[[self grid] dataSource] tableView:[self grid] objectValueForTableColumn:[self columnNamed:name in:[self grid]] row:row];
}

- (id)serverValue:(NSString *)sql
{
	PGPostgresResult *result = [self.other execute:sql];
	XCTAssertNotNil(result, @"%@", [[self.other lastError] errorPrimaryMessage]);
	return [[result rowAsArray] firstObject];
}

- (void)setValue:(id)value atRow:(NSInteger)row column:(NSString *)name
{
	[(id<NSTableViewDataSource>)[[self grid] dataSource] tableView:[self grid] setObjectValue:value forTableColumn:[self columnNamed:name in:[self grid]] row:row];
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.content.taskRunner timeout:30]);
}

#pragma mark - Content

- (void)testCancelledCellEditWritesNothing
{
	[self selectTable:@"items"];
	self.answer = NO;
	[self setValue:@"renamed" atRow:1 column:@"name"];

	XCTAssertEqual(self.asked.count, 1u);
	NSString *text = self.asked.firstObject.informativeText;
	XCTAssertTrue([text containsString:@"“Prod PG”"], @"%@", text);
	XCTAssertTrue([text containsString:@"“content_test.items”"], @"%@", text);
	XCTAssertTrue([text containsString:@"name: “item 2” → “renamed”"], @"%@", text);
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 2"], @"item 2");
	XCTAssertEqual(self.alerts.count, 0u, @"%@", self.alerts.firstObject.informativeText);

	// The cell is being edited again, with the edit
	XCTAssertTrue([self spinUntil:^BOOL{ return [[self grid] currentEditor] != nil; } timeout:2]);
	XCTAssertEqual([[self grid] editedRow], 1);
	XCTAssertEqual([[self grid] editedColumn], [[self grid] columnWithIdentifier:[[self columnNamed:@"name" in:[self grid]] identifier]]);
	XCTAssertEqualObjects([[[self grid] currentEditor] string], @"renamed");

	// Saved when the edit ends again and the save is confirmed
	self.answer = YES;
	XCTAssertTrue([[[self grid] window] makeFirstResponder:nil]);
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.content.taskRunner timeout:30]);
	XCTAssertEqual(self.asked.count, 2u);
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 2"], @"renamed");
}

- (void)testCancelledSheetEditOpensTheSheetAgainWithTheEdit
{
	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	NSMutableDictionary *domain = [[prefs volatileDomainForName:NSArgumentDomain] mutableCopy];
	domain[@"EditInSheetEnabled"] = @YES;
	[prefs removeVolatileDomainForName:NSArgumentDomain];
	[prefs setVolatileDomain:domain forName:NSArgumentDomain];
	[self selectTable:@"items"];

	NSMutableArray<NSString *> *shown = [NSMutableArray array];
	NSMutableArray *completions = [NSMutableArray array];
	self.content.fieldEditorPresenter = ^(NSString *value, NSString *columnName, NSString *typeName, BOOL editable, BOOL allowNull, void (^completion)(id newValue)) {
		[shown addObject:value];
		[completions addObject:[completion copy]];
	};
	NSTableColumn *name = [self columnNamed:@"name" in:[self grid]];
	XCTAssertFalse([(id<NSTableViewDelegate>)[[self grid] delegate] tableView:[self grid] shouldEditTableColumn:name row:1]);
	XCTAssertEqualObjects(shown, @[@"item 2"]);

	self.answer = NO;
	((void (^)(id))completions.lastObject)(@"from the sheet");
	XCTAssertTrue([self spinUntil:^BOOL{ return shown.count == 2; } timeout:2]);
	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertEqualObjects(shown.lastObject, @"from the sheet", @"the sheet again, with the edit");
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 2"], @"item 2");

	self.answer = YES;
	((void (^)(id))completions.lastObject)(@"from the sheet");
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.content.taskRunner timeout:30]);
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 2"], @"from the sheet");
	XCTAssertEqual(shown.count, 2u);
}

- (void)testNotProductionDoesNotAsk
{
	self.document.favorite.production = NO; // the tab's copy of the favorite
	[self selectTable:@"items"];
	[self setValue:@"renamed" atRow:1 column:@"name"];
	XCTAssertEqual(self.asked.count, 0u);
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 2"], @"renamed");
}

- (void)testCancelledAddAndDuplicateInsertNothing
{
	[self selectTable:@"items"];
	self.answer = NO;

	[self.content addRow:nil];
	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertEqualObjects([self serverValue:@"SELECT count(*) FROM content_test.items"], @30);
	XCTAssertEqual([[self grid] numberOfRows], 30);

	[[self grid] selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO];
	[self.content duplicateRow:nil];
	XCTAssertEqual(self.asked.count, 2u);
	XCTAssertTrue([self.asked[1].informativeText containsString:@"name: “item 2”"], @"%@", self.asked[1].informativeText);
	XCTAssertEqualObjects([self serverValue:@"SELECT count(*) FROM content_test.items"], @30);
	XCTAssertEqual([[self grid] numberOfRows], 30);
	XCTAssertEqual(self.alerts.count, 0u, @"%@", self.alerts.firstObject.informativeText);

	self.answer = YES;
	[self.content duplicateRow:nil];
	XCTAssertEqualObjects([self serverValue:@"SELECT count(*) FROM content_test.items"], @31);
}

- (void)testCancelledNewRowStaysToBeFinished
{
	XCTAssertNotNil([self.other execute:@"CREATE TABLE content_test.pw_required (id serial PRIMARY KEY, username text NOT NULL)"]);
	[self selectTable:@"pw_required"];
	XCTAssertEqual([[self grid] numberOfRows], 0);

	[self.content addRow:nil];
	XCTAssertEqual(self.asked.count, 0u, @"a row with a required column is only in the grid until it's left");
	[[[self grid] window] makeFirstResponder:nil];
	[self setValue:@"alice" atRow:0 column:@"username"];

	self.answer = NO;
	[self.content controlTextDidEndEditing:[NSNotification notificationWithName:NSControlTextDidEndEditingNotification object:[self grid]
																	   userInfo:@{@"NSTextMovement": @(NSReturnTextMovement)}]];
	[self spinUntil:^BOOL{ return NO; } timeout:0.2];
	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertTrue([self.asked.firstObject.informativeText containsString:@"username: “alice”"], @"%@", self.asked.firstObject.informativeText);
	XCTAssertEqualObjects([self serverValue:@"SELECT count(*) FROM content_test.pw_required"], @0);
	XCTAssertEqual([[self grid] numberOfRows], 1, @"the row stays, to be finished");
	XCTAssertEqualObjects([self valueAtRow:0 column:@"username"], @"alice");
	XCTAssertEqual(self.alerts.count, 0u, @"%@", self.alerts.firstObject.informativeText);
}

#pragma mark - Query results

- (void)testCancelledQueryResultCellWritesNothing
{
	[self selectTable:@"items"];
	[self.document viewQuery:nil];
	SPPostgresQueryController *query = self.document.queryController;
	[query.editor setString:@"SELECT id, name FROM content_test.items ORDER BY id LIMIT 3"];
	[query.editor setSelectedRange:NSMakeRange(0, 0)];
	[query runAllQueries:nil];
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30]);
	NSTableView *grid = query.resultsView;
	XCTAssertEqual([grid numberOfRows], 3);
	NSTableColumn *name = [self columnNamed:@"name" in:grid];

	self.answer = NO;
	XCTAssertTrue([(id<NSTableViewDelegate>)[grid delegate] tableView:grid shouldEditTableColumn:name row:0]);
	[(id<NSTableViewDataSource>)[grid dataSource] tableView:grid setObjectValue:@"first" forTableColumn:name row:0];
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30]);
	XCTAssertEqual(self.asked.count, 1u);
	XCTAssertTrue([self.asked.firstObject.informativeText containsString:@"name: “item 1” → “first”"], @"%@", self.asked.firstObject.informativeText);
	XCTAssertTrue([self.asked.firstObject.informativeText containsString:@"content_test.items"], @"%@", self.asked.firstObject.informativeText);
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 1"], @"item 1");

	// The cell is being edited again, with the edit; saved once confirmed
	XCTAssertTrue([self spinUntil:^BOOL{ return [grid currentEditor] != nil; } timeout:2]);
	XCTAssertEqual([grid editedRow], 0);
	XCTAssertEqualObjects([[grid currentEditor] string], @"first");
	self.answer = YES;
	XCTAssertTrue([[grid window] makeFirstResponder:nil]);
	XCTAssertTrue([SPPostgresTestServers waitForRunner:self.document.taskRunner timeout:30]);
	XCTAssertEqual(self.asked.count, 2u);
	XCTAssertEqualObjects([self serverValue:@"SELECT name FROM content_test.items WHERE id = 1"], @"first");
}

@end
