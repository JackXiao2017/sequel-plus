#import <XCTest/XCTest.h>
#import "SPSyncMerge.h"

@interface SPSyncMergeTests : XCTestCase
@end

@implementation SPSyncMergeTests

- (void)testOneSideChangeWins
{
	NSDictionary *base = @{@"host": @"a", @"port": @"1"};
	NSDictionary *t = nil;
	NSDictionary *m = [SPSyncMerge mergeFieldsWithBase:base local:@{@"host": @"b", @"port": @"1"} localTimes:@{@"host": @100}
	                                            remote:@{@"host": @"a", @"port": @"2"} remoteTimes:@{@"port": @50} mergedTimes:&t];
	XCTAssertEqualObjects(m, (@{@"host": @"b", @"port": @"2"}));
	XCTAssertEqualObjects(t[@"host"], @100);
	XCTAssertEqualObjects(t[@"port"], @50);
}

- (void)testSameFieldLaterTimeWins
{
	NSDictionary *base = @{@"host": @"a"};
	NSDictionary *t = nil;
	NSDictionary *m = [SPSyncMerge mergeFieldsWithBase:base local:@{@"host": @"L"} localTimes:@{@"host": @200}
	                                            remote:@{@"host": @"R"} remoteTimes:@{@"host": @100} mergedTimes:&t];
	XCTAssertEqualObjects(m[@"host"], @"L");
	XCTAssertEqualObjects(t[@"host"], @200);
	m = [SPSyncMerge mergeFieldsWithBase:base local:@{@"host": @"L"} localTimes:@{@"host": @100}
	                              remote:@{@"host": @"R"} remoteTimes:@{@"host": @200} mergedTimes:&t];
	XCTAssertEqualObjects(m[@"host"], @"R");
	XCTAssertEqualObjects(t[@"host"], @200);
}

- (void)testTieGoesToRemote
{
	NSDictionary *m = [SPSyncMerge mergeFieldsWithBase:@{@"host": @"a"} local:@{@"host": @"L"} localTimes:@{@"host": @100}
	                                            remote:@{@"host": @"R"} remoteTimes:@{@"host": @100} mergedTimes:NULL];
	XCTAssertEqualObjects(m[@"host"], @"R");
	// Missing times count as 0 on both sides.
	m = [SPSyncMerge mergeFieldsWithBase:@{@"host": @"a"} local:@{@"host": @"L"} localTimes:@{}
	                              remote:@{@"host": @"R"} remoteTimes:nil mergedTimes:NULL];
	XCTAssertEqualObjects(m[@"host"], @"R");
}

- (void)testRemovedKeyIsAChange
{
	NSDictionary *t = nil;
	NSDictionary *base = @{@"host": @"a", @"user": @"u"};
	NSDictionary *m = [SPSyncMerge mergeFieldsWithBase:base local:@{@"host": @"a"} localTimes:@{@"host": @1, @"user": @5}
	                                            remote:@{@"host": @"a", @"user": @"u"} remoteTimes:@{@"host": @1, @"user": @1} mergedTimes:&t];
	XCTAssertEqualObjects(m, (@{@"host": @"a"}));
	XCTAssertEqualObjects(t[@"user"], @5);
}

- (void)testNewerRemovalBeatsOlderEdit
{
	NSDictionary *t = nil;
	NSDictionary *m = [SPSyncMerge mergeFieldsWithBase:@{@"K": @"a"} local:@{} localTimes:@{@"K": @300}
	                                            remote:@{@"K": @"b"} remoteTimes:@{@"K": @200} mergedTimes:&t];
	XCTAssertNil(m[@"K"]);
	XCTAssertEqualObjects(t[@"K"], @300);
}

- (void)testOlderRemovalLosesToNewerEdit
{
	NSDictionary *t = nil;
	NSDictionary *m = [SPSyncMerge mergeFieldsWithBase:@{@"K": @"a"} local:@{} localTimes:@{@"K": @200}
	                                            remote:@{@"K": @"b"} remoteTimes:@{@"K": @300} mergedTimes:&t];
	XCTAssertEqualObjects(m[@"K"], @"b");
	XCTAssertEqualObjects(t[@"K"], @300);
}

static NSDictionary *C(NSString *i) { return @{@"connection": i}; }
static NSDictionary *F(NSString *n, NSArray *c) { return @{@"name": n, @"expanded": @YES, @"children": c}; }

- (void)testLayoutBothSidesAddKeepsBoth
{
	NSArray *base = @[F(@"Work", @[C(@"a")])];
	NSArray *local = @[F(@"Work", @[C(@"a"), C(@"l")])];
	NSArray *remote = @[F(@"Work", @[C(@"a"), C(@"r")]), C(@"r2")];
	NSSet *live = [NSSet setWithObjects:@"a", @"l", @"r", @"r2", nil];
	NSArray *m = [SPSyncMerge mergeLayoutWithBase:base local:local remote:remote liveItemIDs:live];
	NSArray *expected = @[F(@"Work", @[C(@"a"), C(@"r"), C(@"l")]), C(@"r2")];
	XCTAssertEqualObjects(m, expected);
}

- (void)testLayoutLocalDeleteRemovesOnlyThat
{
	// The local side took b out of the tree (the favorite itself lives on, so b stays live).
	NSArray *base = @[F(@"Work", @[C(@"a"), C(@"b")]), C(@"d")];
	NSArray *local = @[F(@"Work", @[C(@"a")]), C(@"d")];
	NSArray *remote = @[F(@"Work", @[C(@"a"), C(@"b")]), C(@"d"), C(@"e")];
	NSSet *live = [NSSet setWithObjects:@"a", @"b", @"d", @"e", nil];
	NSArray *m = [SPSyncMerge mergeLayoutWithBase:base local:local remote:remote liveItemIDs:live];
	// b is gone from Work (re-appended at the root as a live id nobody places); everything else stays put.
	NSArray *expected = @[F(@"Work", @[C(@"a")]), C(@"d"), C(@"e"), C(@"b")];
	XCTAssertEqualObjects(m, expected);
}

- (void)testLayoutDropsDeadAndAppendsMissing
{
	NSArray *tree = @[F(@"Work", @[C(@"a"), C(@"dead")]), C(@"b")];
	NSSet *live = [NSSet setWithObjects:@"a", @"b", @"new", nil];
	NSArray *m = [SPSyncMerge mergeLayoutWithBase:tree local:tree remote:tree liveItemIDs:live];
	NSArray *expected = @[F(@"Work", @[C(@"a")]), C(@"b"), C(@"new")];
	XCTAssertEqualObjects(m, expected);
}

- (void)testScriptLaterEditWins
{
	XCTAssertTrue([SPSyncMerge scriptWinnerLocal:@"l" localEditedAt:200 remote:@"r" remoteEditedAt:100]);
	XCTAssertFalse([SPSyncMerge scriptWinnerLocal:@"l" localEditedAt:100 remote:@"r" remoteEditedAt:200]);
	XCTAssertFalse([SPSyncMerge scriptWinnerLocal:@"l" localEditedAt:100 remote:@"r" remoteEditedAt:100]);
}

@end
