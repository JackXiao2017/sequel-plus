#import <XCTest/XCTest.h>
#import "../Source/Postgres/SPPostgresFavorite.h"
#import "../Source/Postgres/SPPostgresConnectionScreenAdapter.h"
#import "../Source/Postgres/SPPostgresFavoritesStore.h"

// App classes without exported symbols: looked up at run time
@interface NSObject (SPProductionFlagTests)
- (void)loadNib;
- (BOOL)production;
- (void)setProduction:(BOOL)production;
@end

/// No passwords: nothing is read from or written to the login keychain.
@interface SPProductionFlagNoKeychain : NSObject <SPPostgresKeychainAccess>
@end

@implementation SPProductionFlagNoKeychain
- (void)addPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account {}
- (NSString *)getPasswordForName:(NSString *)name account:(NSString *)account { return nil; }
- (void)deletePasswordForName:(NSString *)name account:(NSString *)account {}
- (BOOL)passwordExistsForName:(NSString *)name account:(NSString *)account { return NO; }
- (void)updateItemWithName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password {}
@end

/// The connection editor's "Production" checkbox (MySQL and PostgreSQL) and the favorite's flag, as Sequel Plus for Android's.
@interface SPProductionFlagTests : XCTestCase
@property (strong) id controller;
@property (strong) SPPostgresConnectionScreenAdapter *adapter;
@end

@implementation SPProductionFlagTests

#pragma mark - Favorite

- (void)testPostgresFavoriteKeepsTheFlag
{
	SPPostgresFavorite *favorite = [[SPPostgresFavorite alloc] init];
	XCTAssertFalse(favorite.production, @"off by default");
	XCTAssertNil([favorite dictionaryRepresentation][@"production"], @"off: not saved (the default)");

	favorite.production = YES;
	XCTAssertTrue(((SPPostgresFavorite *)[favorite copy]).production);
	NSDictionary *saved = [favorite dictionaryRepresentation];
	XCTAssertEqualObjects(saved[@"production"], @YES, @"the key Sequel Plus for Android reads");
	XCTAssertTrue([SPPostgresFavorite favoriteWithDictionary:saved].production);

	// A favorite saved before the option is not production
	NSMutableDictionary *older = [saved mutableCopy];
	[older removeObjectForKey:@"production"];
	XCTAssertFalse([SPPostgresFavorite favoriteWithDictionary:older].production);
}

#pragma mark - Connection editor

static NSArray *SPProductionFormOutlets(void)
{
	return @[@"standardConnectionFormContainer", @"socketConnectionFormContainer", @"sshConnectionFormContainer"];
}

static NSArray *SPProductionColorOutlets(void)
{
	return @[@"standardColorField", @"socketColorField", @"sshColorField"];
}

- (void)loadConnectionScreen
{
	// Controllers are kept alive (the nib's objects outlive a test)
	static NSMutableArray *keepAlive;
	if (!keepAlive) keepAlive = [NSMutableArray array];
	self.controller = [[NSClassFromString(@"SPConnectionController") alloc] init];
	[keepAlive addObject:self.controller];
	[self.controller loadNib];
	SPPostgresFavoritesStore *store = [[SPPostgresFavoritesStore alloc] initInMemory];
	self.adapter = [[SPPostgresConnectionScreenAdapter alloc] initWithConnectionController:self.controller store:store];
	self.adapter.keychain = [[SPProductionFlagNoKeychain alloc] init];
	[keepAlive addObjectsFromArray:@[store, self.adapter]];
	[self.adapter installEngineControlInContainer:[self.controller valueForKey:@"connectionResizeContainer"]];
	[self.controller setValue:self.adapter forKey:@"postgresAdapter"];
	[self.controller resizeTabViewToConnectionType:0 animating:NO];
}

- (NSButton *)checkboxIn:(NSView *)container
{
	for (NSView *view in [container subviews]) {
		if ([view isKindOfClass:[NSButton class]] && [[(NSButton *)view title] isEqualToString:@"Production"]) return (NSButton *)view;
	}
	return nil;
}

- (NSView *)fieldBoundTo:(NSString *)keyPath in:(NSView *)container
{
	for (NSView *view in [container subviews]) {
		if ([[[view infoForBinding:NSValueBinding] objectForKey:NSObservedKeyPathKey] isEqualToString:keyPath]) return view;
	}
	return nil;
}

/// Every form has the checkbox in its own row right under the colour selector, clear of the rows around it.
- (void)testCheckboxUnderTheColourRowInEveryForm
{
	[self loadConnectionScreen];
	for (NSUInteger i = 0; i < 3; i++) {
		NSString *outlet = SPProductionFormOutlets()[i];
		NSView *container = [self.controller valueForKey:outlet];
		NSView *color = [self.controller valueForKey:SPProductionColorOutlets()[i]];
		NSButton *checkbox = [self checkboxIn:container];
		XCTAssertNotNil(checkbox, @"%@", outlet);
		XCTAssertEqual(color.superview, container, @"%@", outlet);
		XCTAssertFalse(checkbox.hidden, @"%@", outlet);
		XCTAssertEqual(NSMinX(checkbox.frame), NSMinX(color.frame) - 2, @"%@: aligned with the colours", outlet);
		XCTAssertLessThanOrEqual(NSMaxY(checkbox.frame), NSMinY(color.frame), @"%@: under the colour row", outlet);
		XCTAssertTrue(NSContainsRect(container.bounds, checkbox.frame), @"%@", outlet);
		for (NSView *view in container.subviews) {
			if (view == checkbox || view == color) continue;
			XCTAssertFalse(NSIntersectsRect(NSInsetRect(view.frame, 0, 1), checkbox.frame), @"%@: overlaps %@", outlet, view);
		}
		XCTAssertEqualObjects([checkbox infoForBinding:NSValueBinding][NSObservedKeyPathKey], @"production", @"%@", outlet);
	}
}

/// Clicking the checkbox is an edit of the form; every tab's checkbox follows; a Postgres favorite saves and loads it.
- (void)testCheckboxEditsTheFormAndIsSavedInThePostgresFavorite
{
	[self loadConnectionScreen];
	[self.adapter setSelectedEngine:SPConnectionEnginePostgreSQL];
	NSButton *checkbox = [self checkboxIn:[self.controller valueForKey:@"standardConnectionFormContainer"]];
	NSButton *sshCheckbox = [self checkboxIn:[self.controller valueForKey:@"sshConnectionFormContainer"]];

	XCTAssertFalse([self.controller production]);
	XCTAssertFalse([self.adapter favoriteFromForm].production);
	XCTAssertFalse([[self.controller valueForKey:@"isEditingConnection"] boolValue]);

	[checkbox performClick:nil];
	XCTAssertTrue([self.controller production]);
	XCTAssertTrue([[self.controller valueForKey:@"isEditingConnection"] boolValue], @"Save Changes shows");
	XCTAssertEqual(sshCheckbox.state, NSControlStateValueOn, @"every tab's checkbox follows");
	XCTAssertTrue([self.adapter favoriteFromForm].production);

	SPPostgresFavorite *favorite = [[SPPostgresFavorite alloc] init];
	favorite.name = @"prod";
	favorite.host = @"127.0.0.1";
	[self.adapter loadFavoriteIntoForm:favorite];
	XCTAssertEqual(checkbox.state, NSControlStateValueOff);
	favorite.production = YES;
	[self.adapter loadFavoriteIntoForm:favorite];
	XCTAssertEqual(checkbox.state, NSControlStateValueOn);
}

@end
