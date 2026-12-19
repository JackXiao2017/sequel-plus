#import <XCTest/XCTest.h>
#import "../Source/ERDiagram/SPERDiagram.h"

/// A column row as the readers give them.
static NSDictionary *SPCol(NSString *table, NSString *column, BOOL pk)
{
	return @{@"table": table, @"column": column, @"type": pk ? @"int" : @"varchar(20)", @"nullable": @(!pk), @"primaryKey": @(pk)};
}

/// A foreign key column row.
static NSDictionary *SPFK(NSString *name, NSString *table, NSString *column, NSString *toTable, NSString *toColumn)
{
	return @{@"name": name, @"table": table, @"column": column, @"referencedTable": toTable, @"referencedColumn": toColumn};
}

/// Tables named in names, each with an id primary key and a parent_id per entry of edges (child → parent).
static SPERDiagram *SPDiagram(NSArray<NSString *> *names, NSArray<NSArray<NSString *> *> *edges)
{
	NSMutableArray *columns = [NSMutableArray array];
	NSMutableArray *keys = [NSMutableArray array];
	for (NSString *name in names) {
		[columns addObject:SPCol(name, @"id", YES)];
		for (NSArray *edge in edges) {
			if ([edge[0] isEqualToString:name]) [columns addObject:SPCol(name, [edge[1] stringByAppendingString:@"_id"], NO)];
		}
	}
	for (NSArray *edge in edges) {
		[keys addObject:SPFK([NSString stringWithFormat:@"fk_%@_%@", edge[0], edge[1]], edge[0], [edge[1] stringByAppendingString:@"_id"], edge[1], @"id")];
	}
	return [SPERDiagram diagramWithColumnRows:columns foreignKeyRows:keys];
}

/// 160 wide, 30 + 20 per column tall.
static NSSize SPSize(SPERTable *table)
{
	return NSMakeSize(160, 30 + 20 * table.columns.count);
}

@interface SPERDiagramTests : XCTestCase
@end

@implementation SPERDiagramTests

#pragma mark - Model

- (void)testTablesAndColumnsKeepTheirOrderAndKeys
{
	SPERDiagram *diagram = [SPERDiagram diagramWithColumnRows:@[SPCol(@"orders", @"id", YES), SPCol(@"orders", @"customer_id", NO),
																SPCol(@"customers", @"id", YES), SPCol(@"customers", @"name", NO),
																SPCol(@"Table10", @"id", YES), SPCol(@"Table2", @"id", YES)]
											   foreignKeyRows:@[SPFK(@"fk_customer", @"orders", @"customer_id", @"customers", @"id")]];
	XCTAssertEqualObjects([diagram.tables valueForKey:@"name"], (@[@"customers", @"orders", @"Table2", @"Table10"]));
	SPERTable *orders = [diagram tableNamed:@"orders"];
	XCTAssertEqualObjects([orders.columns valueForKey:@"name"], (@[@"id", @"customer_id"]));
	XCTAssertTrue(orders.columns[0].primaryKey);
	XCTAssertFalse(orders.columns[0].foreignKey);
	XCTAssertFalse(orders.columns[0].nullable);
	XCTAssertTrue(orders.columns[1].foreignKey);
	XCTAssertTrue(orders.columns[1].nullable);
	XCTAssertEqualObjects(orders.columns[1].type, @"varchar(20)");
	XCTAssertEqual([orders indexOfColumn:@"customer_id"], 1u);
	XCTAssertEqual([orders indexOfColumn:@"nope"], (NSUInteger)NSNotFound);
	XCTAssertNil([diagram tableNamed:@"nope"]);

	XCTAssertEqual(diagram.relations.count, 1u);
	SPERRelation *relation = diagram.relations[0];
	XCTAssertEqualObjects(relation.name, @"fk_customer");
	XCTAssertEqualObjects(relation.fromTable, @"orders");
	XCTAssertEqualObjects(relation.fromColumns, @[@"customer_id"]);
	XCTAssertEqualObjects(relation.toTable, @"customers");
	XCTAssertEqualObjects(relation.toColumns, @[@"id"]);
}

- (void)testACompositeKeyIsOneRelationInItsColumnOrder
{
	SPERDiagram *diagram = [SPERDiagram diagramWithColumnRows:@[SPCol(@"lines", @"order_no", NO), SPCol(@"lines", @"region", NO),
																SPCol(@"orders", @"region", YES), SPCol(@"orders", @"order_no", YES)]
											   foreignKeyRows:@[SPFK(@"fk", @"lines", @"region", @"orders", @"region"),
																SPFK(@"fk", @"lines", @"order_no", @"orders", @"order_no")]];
	XCTAssertEqual(diagram.relations.count, 1u);
	XCTAssertEqualObjects(diagram.relations[0].fromColumns, (@[@"region", @"order_no"]));
	XCTAssertEqualObjects(diagram.relations[0].toColumns, (@[@"region", @"order_no"]));
}

- (void)testTwoKeysOfTheSameNameOnDifferentTablesStayApart
{
	// PostgreSQL constraint names are only unique per table
	SPERDiagram *diagram = [SPERDiagram diagramWithColumnRows:@[SPCol(@"a", @"p_id", NO), SPCol(@"b", @"p_id", NO), SPCol(@"p", @"id", YES)]
											   foreignKeyRows:@[SPFK(@"fk", @"a", @"p_id", @"p", @"id"), SPFK(@"fk", @"b", @"p_id", @"p", @"id")]];
	XCTAssertEqualObjects([diagram.relations valueForKey:@"fromTable"], (@[@"a", @"b"]));
}

- (void)testKeysToTablesOrColumnsOutsideTheDiagramAreLeftOut
{
	SPERDiagram *diagram = [SPERDiagram diagramWithColumnRows:@[SPCol(@"a", @"x_id", NO), SPCol(@"a", @"b_id", NO), SPCol(@"b", @"id", YES)]
											   foreignKeyRows:@[SPFK(@"fk_x", @"a", @"x_id", @"other_schema_table", @"id"),
																SPFK(@"fk_b", @"a", @"b_id", @"b", @"missing")]];
	XCTAssertEqual(diagram.relations.count, 0u);
	XCTAssertFalse([diagram tableNamed:@"a"].columns[0].foreignKey, @"not marked for a key that isn't drawn");
}

- (void)testASelfReferenceIsKept
{
	SPERDiagram *diagram = SPDiagram(@[@"staff"], @[@[@"staff", @"staff"]]);
	XCTAssertEqual(diagram.relations.count, 1u);
	XCTAssertEqualObjects(diagram.relations[0].toTable, @"staff");
}

- (void)testMalformedRowsAreSkipped
{
	SPERDiagram *diagram = [SPERDiagram diagramWithColumnRows:@[@{@"table": @"a"}, @{@"column": @"x"}, @{@"table": [NSNull null], @"column": @"x"}, SPCol(@"b", @"id", YES)]
											   foreignKeyRows:@[@{@"name": @"fk"}]];
	XCTAssertEqualObjects([diagram.tables valueForKey:@"name"], @[@"b"]);
	XCTAssertEqualObjects([diagram tableNamed:@"b"].columns[0].type, @"int");
}

#pragma mark - Layout

- (void)assertNoOverlapIn:(NSDictionary<NSString *, NSValue *> *)frames
{
	NSArray *names = [frames.allKeys sortedArrayUsingSelector:@selector(compare:)];
	for (NSUInteger i = 0; i < names.count; i++) {
		NSRect a = [frames[names[i]] rectValue];
		XCTAssertGreaterThanOrEqual(NSMinX(a), SPERDiagramMargin);
		XCTAssertGreaterThanOrEqual(NSMinY(a), SPERDiagramMargin);
		for (NSUInteger j = i + 1; j < names.count; j++) {
			XCTAssertFalse(NSIntersectsRect(a, [frames[names[j]] rectValue]), @"%@ and %@", names[i], names[j]);
		}
	}
}

- (void)testEveryTableGetsItsSizeAndNoneOverlap
{
	SPERDiagram *diagram = SPDiagram(@[@"a", @"b", @"c", @"d", @"e"], @[@[@"b", @"a"], @[@"c", @"a"], @[@"d", @"c"]]);
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:diagram sizer:^NSSize(SPERTable *table) { return SPSize(table); }];
	XCTAssertEqual(frames.count, 5u);
	for (SPERTable *table in diagram.tables) {
		XCTAssertTrue(NSEqualSizes([frames[table.name] rectValue].size, SPSize(table)), @"%@", table.name);
	}
	[self assertNoOverlapIn:frames];
}

- (void)testReferencedTablesAreLeftOfTheTablesReferencingThem
{
	// a ← b ← c, and a ← c directly: c goes after b
	SPERDiagram *diagram = SPDiagram(@[@"c", @"b", @"a"], @[@[@"b", @"a"], @[@"c", @"b"], @[@"c", @"a"]]);
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:diagram sizer:^NSSize(SPERTable *table) { return SPSize(table); }];
	XCTAssertLessThan(NSMaxX([frames[@"a"] rectValue]), NSMinX([frames[@"b"] rectValue]));
	XCTAssertLessThan(NSMaxX([frames[@"b"] rectValue]), NSMinX([frames[@"c"] rectValue]));
}

- (void)testATableReferencedOnlyFurtherRightSitsNextToWhatReferencesIt
{
	// a ← b ← c and d ← c: d goes in b's column (its line then doesn't pass b), not with a
	SPERDiagram *diagram = SPDiagram(@[@"a", @"b", @"c", @"d"], @[@[@"b", @"a"], @[@"c", @"b"], @[@"c", @"d"]]);
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:diagram sizer:^NSSize(SPERTable *table) { return SPSize(table); }];
	XCTAssertEqual(NSMinX([frames[@"d"] rectValue]), NSMinX([frames[@"b"] rectValue]));
	XCTAssertLessThan(NSMaxX([frames[@"a"] rectValue]), NSMinX([frames[@"b"] rectValue]));
	[self assertNoOverlapIn:frames];
}

- (void)testACycleIsLaidOut
{
	SPERDiagram *diagram = SPDiagram(@[@"a", @"b", @"c"], @[@[@"a", @"b"], @[@"b", @"c"], @[@"c", @"a"], @[@"a", @"a"]]);
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:diagram sizer:^NSSize(SPERTable *table) { return SPSize(table); }];
	XCTAssertEqual(frames.count, 3u);
	[self assertNoOverlapIn:frames];
}

- (void)testJoinedTablesComeBeforeTablesWithNoKey
{
	SPERDiagram *diagram = SPDiagram(@[@"aaa_alone", @"child", @"parent"], @[@[@"child", @"parent"]]);
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:diagram sizer:^NSSize(SPERTable *table) { return SPSize(table); }];
	NSRect parent = [frames[@"parent"] rectValue];
	XCTAssertEqual(NSMinX(parent), SPERDiagramMargin);
	XCTAssertEqual(NSMinY(parent), SPERDiagramMargin);
	NSRect alone = [frames[@"aaa_alone"] rectValue];
	XCTAssertTrue(NSMinX(alone) > NSMaxX([frames[@"child"] rectValue]) || NSMinY(alone) > NSMaxY(parent), @"after the joined tables");
	[self assertNoOverlapIn:frames];
}

- (void)testTheSameDiagramGivesTheSameFrames
{
	NSMutableArray *names = [NSMutableArray array];
	NSMutableArray *edges = [NSMutableArray array];
	for (NSUInteger i = 0; i < 40; i++) {
		[names addObject:[NSString stringWithFormat:@"t%02lu", (unsigned long)i]];
		if (i > 0 && i % 3) [edges addObject:@[names[i], names[(i * 7) % i]]];
	}
	SPERTableSizer sizer = ^NSSize(SPERTable *table) { return SPSize(table); };
	NSDictionary *first = [SPERDiagramLayout framesForDiagram:SPDiagram(names, edges) sizer:sizer];
	NSDictionary *second = [SPERDiagramLayout framesForDiagram:SPDiagram([[names reverseObjectEnumerator] allObjects], edges) sizer:sizer];
	XCTAssertEqualObjects(first, second);
	[self assertNoOverlapIn:first];
}

- (void)testManyTablesWithNoKeysMakeARoughlySquareGrid
{
	NSMutableArray *names = [NSMutableArray array];
	for (NSUInteger i = 0; i < 200; i++) [names addObject:[NSString stringWithFormat:@"t%03lu", (unsigned long)i]];
	NSDictionary *frames = [SPERDiagramLayout framesForDiagram:SPDiagram(names, @[]) sizer:^NSSize(SPERTable *table) { return SPSize(table); }];
	NSRect all = NSZeroRect;
	for (NSValue *value in frames.allValues) all = NSUnionRect(all, [value rectValue]);
	CGFloat aspect = NSWidth(all) / NSHeight(all);
	XCTAssertGreaterThan(aspect, 0.5);
	XCTAssertLessThan(aspect, 3.0);
	[self assertNoOverlapIn:frames];
}

- (void)testAnEmptyDiagramHasNoFrames
{
	XCTAssertEqual([SPERDiagramLayout framesForDiagram:SPDiagram(@[], @[]) sizer:^NSSize(SPERTable *table) { return SPSize(table); }].count, 0u);
}

@end
