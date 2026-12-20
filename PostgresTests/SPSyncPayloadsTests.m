#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncPayloads.h"

@interface SPSyncPayloadsTests : XCTestCase
@end

@implementation SPSyncPayloadsTests

static NSDictionary *MySQLFav(NSNumber *ident, NSString *name)
{
	return @{@"id": ident, @"name": name, @"host": @"db.example.com", @"port": @"3306", @"user": @"root", @"type": @0, @"futureKey": @{@"a": @[@1, @2]}};
}

static NSDictionary *PGFav(NSString *uuid, NSString *name)
{
	return @{@"engine": @"postgresql", @"postgresFavoriteID": uuid, @"name": name, @"host": @"pg.example.com", @"port": @"5432", @"user": @"pg", @"otherThing": @"kept"};
}

static NSDictionary *Group(NSString *name, BOOL expanded, NSArray *children)
{
	return @{@"Name": name, @"IsExpanded": @(expanded), @"Children": children};
}

/// Section -> (item ids by local key) -> payload-like pieces -> section, the way the engine will do it.
static NSDictionary *RoundTrip(NSDictionary *section)
{
	NSDictionary *byKey = [SPSyncPayloads favoritesByLocalKeyInSection:section];
	NSMutableDictionary *itemIDs = [NSMutableDictionary dictionary];
	NSMutableDictionary *favoritesByItemID = [NSMutableDictionary dictionary];
	NSUInteger n = 0;
	for (NSString *key in [byKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		NSString *itemID = [NSString stringWithFormat:@"item-%lu", (unsigned long)n++];
		itemIDs[key] = itemID;
		NSDictionary *fields = [SPSyncPayloads fieldsFromFavorite:byKey[key]];
		favoritesByItemID[itemID] = [SPSyncPayloads favoriteFromFields:fields itemID:itemID existingLocalKey:key];
	}
	NSArray *tree = [SPSyncPayloads layoutTreeFromSection:section itemIDForLocalKey:itemIDs];
	return [SPSyncPayloads sectionFromLayoutTree:tree favoritesByItemID:favoritesByItemID previousSection:section];
}

- (void)testRoundTripKeepsEveryKey
{
	NSDictionary *section = Group(@"Favorites", YES, @[MySQLFav(@123456, @"m"), PGFav(@"AAAA-1", @"p")]);
	XCTAssertEqualObjects([SPSyncPayloads localKeyForFavorite:MySQLFav(@5, @"m")], @"mysql:5");
	XCTAssertEqualObjects([SPSyncPayloads localKeyForFavorite:PGFav(@"U-1", @"p")], @"postgresql:U-1");
	NSDictionary *fields = [SPSyncPayloads fieldsFromFavorite:MySQLFav(@5, @"m")];
	XCTAssertNil(fields[@"id"]);
	XCTAssertNotNil(fields[@"futureKey"]);
	XCTAssertNil([SPSyncPayloads fieldsFromFavorite:PGFav(@"U-1", @"p")][@"postgresFavoriteID"]);
	XCTAssertEqualObjects(RoundTrip(section), section);
}

- (void)testNestedFoldersAndOrderRoundTrip
{
	NSDictionary *section = Group(@"Favorites", YES, @[
		MySQLFav(@1, @"a"),
		Group(@"Prod", NO, @[PGFav(@"U-2", @"b"), Group(@"Deep", YES, @[MySQLFav(@3, @"c")]), MySQLFav(@4, @"d")]),
		PGFav(@"U-5", @"e"),
	]);
	XCTAssertEqualObjects(RoundTrip(section), section);
	NSArray *tree = [SPSyncPayloads layoutTreeFromSection:section itemIDForLocalKey:@{@"mysql:1": @"i1", @"postgresql:U-2": @"i2", @"mysql:3": @"i3", @"mysql:4": @"i4", @"postgresql:U-5": @"i5"}];
	NSDictionary *first = @{@"connection": @"i1"};
	XCTAssertEqualObjects(tree[0], first);
	XCTAssertEqualObjects(tree[1][@"name"], @"Prod");
	XCTAssertEqualObjects(tree[1][@"expanded"], @NO);
	XCTAssertEqualObjects(tree[1][@"children"][1][@"expanded"], @YES);
	XCTAssertEqualObjects(tree[1][@"children"][1][@"children"], @[@{@"connection": @"i3"}]);
}

- (void)testOrphanConnectionAppendedAtRoot
{
	NSDictionary *a = MySQLFav(@1, @"a"), *b = MySQLFav(@2, @"b");
	NSDictionary *prev = Group(@"Favorites", YES, @[]);
	NSDictionary *section = [SPSyncPayloads sectionFromLayoutTree:@[@{@"connection": @"ia"}] favoritesByItemID:@{@"ia": a, @"ib": b} previousSection:prev];
	XCTAssertEqualObjects(section[@"Children"], (@[a, b]));
	XCTAssertEqualObjects(section[@"Name"], @"Favorites");
}

- (void)testNewPostgresFavoriteUsesItemID
{
	NSDictionary *f = [SPSyncPayloads favoriteFromFields:@{@"engine": @"postgresql", @"name": @"x"} itemID:@"item-uuid" existingLocalKey:nil];
	XCTAssertEqualObjects(f[@"postgresFavoriteID"], @"item-uuid");
	XCTAssertNil(f[@"id"]);
	XCTAssertEqualObjects([SPSyncPayloads localKeyForFavorite:f], @"postgresql:item-uuid");
}

- (void)testNewMySQLFavoriteGetsNumericID
{
	NSDictionary *f = [SPSyncPayloads favoriteFromFields:@{@"name": @"x"} itemID:@"item" existingLocalKey:nil];
	XCTAssertTrue([f[@"id"] isKindOfClass:[NSNumber class]]);
	XCTAssertNil(f[@"engine"]);
	NSDictionary *kept = [SPSyncPayloads favoriteFromFields:@{@"name": @"x"} itemID:@"item" existingLocalKey:@"mysql:-987654"];
	XCTAssertEqualObjects(kept[@"id"], @(-987654));
}

- (void)testMatchSignatureIgnoresCaseAndMissingEngine
{
	NSDictionary *a = @{@"host": @"DB.Example.com", @"port": @"3306", @"user": @"Root", @"sshHost": @"", @"name": @"Prod"};
	NSDictionary *b = @{@"engine": @"MySQL", @"host": @"db.example.com", @"port": @3306, @"user": @"root", @"name": @"prod"};
	XCTAssertEqualObjects([SPSyncPayloads matchSignatureForFields:a], @"mysql|db.example.com|3306|root||prod");
	XCTAssertEqualObjects([SPSyncPayloads matchSignatureForFields:a], [SPSyncPayloads matchSignatureForFields:b]);
	NSDictionary *pg = @{@"engine": @"postgresql", @"host": @"db.example.com"};
	XCTAssertNotEqualObjects([SPSyncPayloads matchSignatureForFields:a], [SPSyncPayloads matchSignatureForFields:pg]);
}

@end
