//
//  SPProductionWriteConfirmationTests.m
//  Sequel Plus
//
//  The alert a data grid write asks on a production connection (no server, no alert shown: an answerer stands in).
//

#import <Cocoa/Cocoa.h>
#import <XCTest/XCTest.h>

@interface NSObject (SPProductionWriteConfirmationTests)
+ (BOOL)confirmWriteToConnection:(NSString *)connectionName table:(NSString *)table changes:(NSArray<NSString *> *)changes;
+ (NSString *)changeLineForColumn:(NSString *)column from:(id)oldValue to:(id)newValue;
+ (void)setAnswerer:(BOOL (^)(NSAlert *alert))answerer;
@end

@interface SPProductionWriteConfirmationTests : XCTestCase
@property (strong) Class confirmation;
@property (strong) NSMutableArray<NSAlert *> *asked;
@property (assign) BOOL answer;
@end

@implementation SPProductionWriteConfirmationTests

- (void)setUp
{
	[super setUp];
	self.confirmation = NSClassFromString(@"SPProductionWriteConfirmation");
	XCTAssertNotNil(self.confirmation);
	NSMutableArray *asked = [NSMutableArray array];
	self.asked = asked;
	__weak SPProductionWriteConfirmationTests *weakSelf = self;
	[(id)self.confirmation setAnswerer:^BOOL(NSAlert *alert) {
		[asked addObject:alert];
		return weakSelf.answer;
	}];
	Class confirmation = self.confirmation;
	[self addTeardownBlock:^{ [(id)confirmation setAnswerer:nil]; }];
}

- (void)testNotProductionWritesWithoutAsking
{
	XCTAssertTrue([(id)self.confirmation confirmWriteToConnection:nil table:@"orders" changes:@[@"a: “1” → “2”"]]);
	XCTAssertEqual(self.asked.count, 0u);
}

- (void)testProductionAsksAndCancelIsTheDefault
{
	self.answer = NO;
	XCTAssertFalse([(id)self.confirmation confirmWriteToConnection:@"Prod" table:@"orders" changes:@[@"status: “new” → “paid”"]]);
	XCTAssertEqual(self.asked.count, 1u);

	NSAlert *alert = self.asked.firstObject;
	XCTAssertEqualObjects(alert.messageText, @"Save to the production database?");
	XCTAssertTrue([alert.informativeText containsString:@"“Prod” is marked Production"], @"%@", alert.informativeText);
	XCTAssertTrue([alert.informativeText containsString:@"“orders”"], @"%@", alert.informativeText);
	XCTAssertTrue([alert.informativeText containsString:@"status: “new” → “paid”"], @"%@", alert.informativeText);
	XCTAssertEqual(alert.alertStyle, NSAlertStyleCritical);

	// Return answers Cancel (the first button); Save takes ⌘S
	XCTAssertEqual(alert.buttons.count, 2u);
	XCTAssertEqualObjects(alert.buttons[0].title, @"Cancel");
	XCTAssertEqualObjects(alert.buttons[0].keyEquivalent, @"\r");
	XCTAssertEqualObjects(alert.buttons[1].title, @"Save");
	XCTAssertEqualObjects(alert.buttons[1].keyEquivalent, @"s");
	XCTAssertEqual(alert.buttons[1].keyEquivalentModifierMask, NSEventModifierFlagCommand);

	self.answer = YES;
	XCTAssertTrue([(id)self.confirmation confirmWriteToConnection:@"Prod" table:@"orders" changes:@[]]);
}

- (void)testLongChangeListIsCut
{
	NSMutableArray *changes = [NSMutableArray array];
	for (NSUInteger i = 1; i <= 15; i++) [changes addObject:[NSString stringWithFormat:@"c%lu: “x”", (unsigned long)i]];
	[(id)self.confirmation confirmWriteToConnection:@"Prod" table:@"t" changes:changes];
	NSString *text = self.asked.firstObject.informativeText;
	XCTAssertTrue([text containsString:@"c12: “x”"], @"%@", text);
	XCTAssertFalse([text containsString:@"c13: “x”"], @"%@", text);
	XCTAssertTrue([text hasSuffix:@"…and 3 more"], @"%@", text);
}

- (void)testChangeLines
{
	id c = self.confirmation;
	XCTAssertEqualObjects([c changeLineForColumn:@"name" from:@"Ann" to:@"Bob"], @"name: “Ann” → “Bob”");
	XCTAssertEqualObjects([c changeLineForColumn:@"name" from:[NSNull null] to:@""], @"name: NULL → “”");
	XCTAssertEqualObjects([c changeLineForColumn:@"name" from:@"Ann" to:[NSNull null]], @"name: “Ann” → NULL");
	XCTAssertEqualObjects([c changeLineForColumn:@"id" from:nil to:@"7"], @"id: “7”", @"a new row's value");
	XCTAssertEqualObjects([c changeLineForColumn:@"n" from:@1 to:@2], @"n: “1” → “2”");
	XCTAssertEqualObjects([c changeLineForColumn:@"blob" from:nil to:[NSData dataWithBytes:"abc" length:3]], @"blob: (3 bytes)");

	NSString *line = [c changeLineForColumn:@"note" from:nil to:[@"" stringByPaddingToLength:100 withString:@"a" startingAtIndex:0]];
	XCTAssertEqualObjects(line, ([NSString stringWithFormat:@"note: “%@…”", [@"" stringByPaddingToLength:60 withString:@"a" startingAtIndex:0]]));
	XCTAssertEqualObjects([c changeLineForColumn:@"note" from:nil to:@"first\nsecond"], @"note: “first…”");
}

@end
