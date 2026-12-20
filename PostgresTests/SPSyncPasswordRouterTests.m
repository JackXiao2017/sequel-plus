#import <XCTest/XCTest.h>
#import <Security/Security.h>
#import <dlfcn.h>

// The test bundle doesn't link Security.framework; the host app has it loaded, so its functions are looked up at run
// time (unevaluated __typeof__ keeps the signatures without a link-time reference).
#define SPSEC(fn) ((__typeof__(&fn))dlsym(RTLD_DEFAULT, #fn))
#import "SPKeychain.h"
#import "SPSyncPasswordRouter.h"
#import "SPSyncState.h"

/// The SPSSHTunnel methods used here (the class is looked up at run time; its header pulls in SPMySQL).
@protocol SPRouterTunnel <NSObject>
- (id)initToHost:(NSString *)theHost port:(NSInteger)thePort login:(NSString *)theLogin tunnellingToPort:(NSInteger)targetPort onHost:(NSString *)targetHost;
- (BOOL)setPasswordKeychainName:(NSString *)theName account:(NSString *)theAccount;
- (NSString *)getPasswordWithVerificationHash:(NSString *)theHash;
- (NSString *)getPasswordForQuery:(NSString *)theQuery verificationHash:(NSString *)theHash;
@end

/// In-memory stand-in for the Keychain (installed with +[SPKeychain setBackend:]), so these tests never read, write or
/// delete a real Keychain item. Items marked unreadable answer errSecInteractionNotAllowed to silent reads and count a
/// "prompt" when read with UI allowed.
@interface SPRouterFakeKeychain : NSObject <SPKeychainBackend>
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *items;   // "<name>\n<account>" → password
@property (nonatomic, strong) NSMutableSet<NSString *> *unreadable;
@property (nonatomic) NSUInteger prompts;
@property (nonatomic) NSUInteger calls;
/// SecKeychainGetUserInteractionAllowed() at each silent read (allowUI NO): must be NO — legacy (file keychain) items
/// ignore kSecUseAuthenticationUIFail, only the process-wide switch stops their prompt.
@property (nonatomic, strong) NSMutableArray<NSNumber *> *interactionAllowedAtSilentReads;
@property (nonatomic) BOOL failUpdates;
@end

@implementation SPRouterFakeKeychain

- (instancetype)init
{
	if ((self = [super init])) {
		_items = [NSMutableDictionary dictionary];
		_unreadable = [NSMutableSet set];
		_interactionAllowedAtSilentReads = [NSMutableArray array];
	}
	return self;
}

static NSString *SPRouterKey(NSString *name, NSString *account) { return [NSString stringWithFormat:@"%@\n%@", name ?: @"", account ?: @""]; }

- (OSStatus)keychainCopyPassword:(NSString **)password forName:(NSString *)name account:(NSString *)account allowUI:(BOOL)allowUI
{
	self.calls++;
	if (!allowUI) {
		Boolean allowed = true;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		SPSEC(SecKeychainGetUserInteractionAllowed)(&allowed);
#pragma clang diagnostic pop
		[self.interactionAllowedAtSilentReads addObject:@(allowed ? YES : NO)];
	}
	NSString *key = SPRouterKey(name, account);
	if (!self.items[key]) return errSecItemNotFound;
	if ([self.unreadable containsObject:key]) {
		if (!allowUI) return errSecInteractionNotAllowed;
		self.prompts++;
	}
	if (password) *password = self.items[key];
	return errSecSuccess;
}

- (BOOL)keychainItemExistsForName:(NSString *)name account:(NSString *)account
{
	self.calls++;
	return self.items[SPRouterKey(name, account)] != nil;
}

- (OSStatus)keychainAddPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account label:(NSString *)label
{
	self.calls++;
	NSString *key = SPRouterKey(name, account);
	if (self.items[key]) return errSecDuplicateItem;
	self.items[key] = password;
	return errSecSuccess;
}

- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account
{
	self.calls++;
	NSString *key = SPRouterKey(name, account);
	if (!self.items[key]) return errSecItemNotFound;
	[self.items removeObjectForKey:key];
	[self.unreadable removeObject:key];
	return errSecSuccess;
}

- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	self.calls++;
	if (self.failUpdates) return errSecAuthFailed;
	NSString *key = SPRouterKey(name, account);
	if (!self.items[key]) return errSecItemNotFound;
	[self.items removeObjectForKey:key];
	self.items[SPRouterKey(newName, newAccount)] = password;
	return errSecSuccess;
}

@end

@interface SPSyncPasswordRouterTests : XCTestCase
@property (nonatomic, strong) NSURL *dir;
@property (nonatomic, strong) SPRouterFakeKeychain *fake;
@property (nonatomic, strong) SPSyncState *state;
@property (nonatomic, strong) SPSyncPasswordRouter *router;
@property (nonatomic, strong) SPKeychain *keychain;
@end

@implementation SPSyncPasswordRouterTests

- (void)setUp
{
	self.dir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[@"SPSyncPasswordRouterTests-" stringByAppendingString:[[NSUUID UUID] UUIDString]]]];
	[[NSFileManager defaultManager] createDirectoryAtURL:self.dir withIntermediateDirectories:YES attributes:nil error:nil];
	self.fake = [[SPRouterFakeKeychain alloc] init];
	[SPKeychain setBackend:self.fake];
	NSError *err = nil;
	self.state = [SPSyncState stateInDirectory:self.dir vaultKey:[NSMutableData dataWithLength:32] error:&err];
	XCTAssertNotNil(self.state, @"%@", err);
	self.router = [[SPSyncPasswordRouter alloc] initWithState:self.state];
	self.keychain = [[SPKeychain alloc] init];
}

- (void)tearDown
{
	[SPKeychain setRouter:nil];
	[SPKeychain setBackend:nil];
	[[NSFileManager defaultManager] removeItemAtURL:self.dir error:nil];
}

#pragma mark - Favorites

- (NSDictionary *)mysqlFavorite
{
	return @{@"id": @(1234567), @"name": @"Prod DB", @"type": @2, @"host": @"db.internal", @"user": @"alice", @"database": @"shop",
	         @"sshHost": @"bastion", @"sshUser": @"bob", @"sshKeyLocationEnabled": @1, @"sshKeyLocation": @"~/.ssh/prod_key"};
}

- (NSDictionary *)mysqlSocketFavorite
{
	return @{@"id": @"42", @"name": @"Local", @"type": @1, @"host": @"ignored", @"user": @"root", @"database": @""};
}

- (NSDictionary *)postgresFavorite
{
	return @{@"engine": @"postgresql", @"postgresFavoriteID": @"5c0d3b1e-0000-4000-8000-00000000abcd", @"name": @"Analytics",
	         @"host": @"pg.internal", @"user": @"carol", @"database": @"warehouse", @"sshHost": @"jump", @"sshUser": @"dave",
	         @"sshKeyPath": @"/keys/pg_key"};
}

- (NSDictionary *)section:(NSArray *)favorites
{
	return @{@"Name": @"Favorites", @"IsExpanded": @YES, @"Children": @[@{@"Name": @"Group", @"IsExpanded": @NO, @"Children": favorites}]};
}

- (NSString *)mysqlDbName { return @"Sequel Plus : Prod DB (1234567)"; }
- (NSString *)mysqlDbAccount { return @"alice@db.internal/shop"; }
- (NSString *)mysqlSSHName { return @"Sequel Plus SSHTunnel : Prod DB (1234567)"; }
- (NSString *)mysqlSSHAccount { return @"bob@bastion"; }
- (NSString *)pgDbName { return @"Sequel Plus (PostgreSQL) : Analytics (5c0d3b1e-0000-4000-8000-00000000abcd)"; }
- (NSString *)pgDbAccount { return @"carol@pg.internal/warehouse"; }
- (NSString *)pgSSHName { return @"Sequel Plus (PostgreSQL) SSHTunnel : Analytics (5c0d3b1e-0000-4000-8000-00000000abcd)"; }
- (NSString *)pgSSHAccount { return @"dave@jump"; }

#pragma mark - Tests

- (void)testRouterAnswersFavoritePasswords
{
	[SPKeychain setRouter:self.router];
	XCTAssertEqual([SPKeychain router], self.router);

	[self.keychain addPassword:@"db-secret" forName:[self mysqlDbName] account:[self mysqlDbAccount]];
	[self.keychain addPassword:@"pg-secret" forName:[self pgSSHName] account:[self pgSSHAccount]];
	[self.keychain addPassword:@"passphrase" forName:@"SSH" account:@"/keys/pg_key" withLabel:@"SSH: /keys/pg_key"];

	XCTAssertEqual(self.fake.items.count, 0u, @"nothing reaches the Keychain");
	XCTAssertEqual(self.fake.calls, 0u, @"the Keychain isn't even asked");
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]], @"db-secret");
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self pgSSHName] account:[self pgSSHAccount]], @"pg-secret");
	XCTAssertEqualObjects([self.keychain getPasswordForName:@"SSH" account:@"/keys/pg_key"], @"passphrase");
	XCTAssertTrue([self.keychain passwordExistsForName:[self mysqlDbName] account:[self mysqlDbAccount]]);
	XCTAssertFalse([self.keychain passwordExistsForName:[self mysqlSSHName] account:[self mysqlSSHAccount]]);
	XCTAssertNil([self.keychain getPasswordForName:[self mysqlSSHName] account:[self mysqlSSHAccount]]);
	XCTAssertEqualObjects(self.state.secrets[SPRouterKey([self mysqlDbName], [self mysqlDbAccount])], @"db-secret");

	// add over an existing one replaces it (in password mode the store is the only copy)
	[self.keychain addPassword:@"db-secret-2" forName:[self mysqlDbName] account:[self mysqlDbAccount]];
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]], @"db-secret-2");
	[self.keychain updateItemWithName:[self mysqlDbName] account:[self mysqlDbAccount] toPassword:@"db-secret-3"];
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]], @"db-secret-3");

	[self.keychain deletePasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]];
	XCTAssertFalse([self.keychain passwordExistsForName:[self mysqlDbName] account:[self mysqlDbAccount]]);
	XCTAssertEqual(self.fake.calls, 0u);

	// without the router the Keychain answers again
	[SPKeychain setRouter:nil];
	XCTAssertNil([self.keychain getPasswordForName:[self pgSSHName] account:[self pgSSHAccount]]);
	XCTAssertGreaterThan(self.fake.calls, 0u);
}

- (void)testNonFavoriteNamesStillUseKeychain
{
	[SPKeychain setRouter:self.router];
	[self.keychain addPassword:@"other" forName:@"Some Other Service" account:@"me"];
	[self.keychain addPassword:@"near-miss" forName:@"Sequel Plus Sync" account:@"credentials"];
	[self.keychain addPassword:@"old-app" forName:@"Sequel Pro : Old (1)" account:@"u@h/d"];

	XCTAssertEqualObjects(self.fake.items[@"Some Other Service\nme"], @"other");
	XCTAssertEqualObjects(self.fake.items[@"Sequel Pro : Old (1)\nu@h/d"], @"old-app");
	XCTAssertEqualObjects(self.fake.items[@"Sequel Plus Sync\ncredentials"], @"near-miss", @"the sync account's own item isn't a favorite password");
	XCTAssertEqual(self.state.secrets.count, 0u, @"none of them is routed");
	XCTAssertEqualObjects([self.keychain getPasswordForName:@"Some Other Service" account:@"me"], @"other");
	XCTAssertTrue([self.keychain passwordExistsForName:@"Sequel Pro : Old (1)" account:@"u@h/d"]);
	[self.keychain deletePasswordForName:@"Some Other Service" account:@"me"];
	XCTAssertNil(self.fake.items[@"Some Other Service\nme"]);
	XCTAssertFalse([SPKeychain routesName:@"Some Other Service"]);
	XCTAssertFalse([SPKeychain routesName:@"SSH Agent"]);
	XCTAssertTrue([SPKeychain routesName:@"SSH"]);
	XCTAssertTrue([SPKeychain routesName:[self pgDbName]]);
	XCTAssertTrue([SPKeychain routesName:[self mysqlSSHName]]);
}

- (void)testRenameMovesSyncedPassword
{
	[SPKeychain setRouter:self.router];
	[self.keychain addPassword:@"db-secret" forName:[self mysqlDbName] account:[self mysqlDbAccount]];

	NSString *renamed = @"Sequel Plus : Production (1234567)";
	[self.keychain updateItemWithName:[self mysqlDbName] account:[self mysqlDbAccount] toName:renamed account:@"alice@db2.internal/shop" password:@"db-secret"];

	XCTAssertNil([self.keychain getPasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]], @"nothing left under the old name");
	XCTAssertEqualObjects([self.keychain getPasswordForName:renamed account:@"alice@db2.internal/shop"], @"db-secret");
	XCTAssertEqual(self.state.secrets.count, 1u, @"moved, not copied");
	XCTAssertEqual(self.fake.calls, 0u, @"the Keychain isn't touched");

	// a rename that also changes the password; a rename of a favorite without a stored password stores the new one
	[self.keychain updateItemWithName:renamed account:@"alice@db2.internal/shop" toName:[self mysqlDbName] account:[self mysqlDbAccount] password:@"changed"];
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:[self mysqlFavorite]], @"changed");
	[self.keychain updateItemWithName:[self pgDbName] account:@"x@y/z" toName:[self pgDbName] account:[self pgDbAccount] password:@"fresh"];
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:[self postgresFavorite]], @"fresh");
	XCTAssertEqual(self.state.secrets.count, 2u);
}

- (void)testUnreadableItemsAreListedNotPrompted
{
	NSDictionary *mysql = [self mysqlFavorite], *pg = [self postgresFavorite], *socket = [self mysqlSocketFavorite];
	// MySQL: db readable, ssh unreadable (made by an older, differently signed build); its key passphrase readable
	self.fake.items[[NSString stringWithFormat:@"%@\n%@", [self mysqlDbName], [self mysqlDbAccount]]] = @"mysql-db";
	NSString *mysqlSSHKey = [NSString stringWithFormat:@"%@\n%@", [self mysqlSSHName], [self mysqlSSHAccount]];
	self.fake.items[mysqlSSHKey] = @"mysql-ssh";
	[self.fake.unreadable addObject:mysqlSSHKey];
	NSString *expandedKey = [@"~/.ssh/prod_key" stringByExpandingTildeInPath];
	self.fake.items[[@"SSH\n" stringByAppendingString:expandedKey]] = @"key-pass";
	// PostgreSQL: both readable
	self.fake.items[[NSString stringWithFormat:@"%@\n%@", [self pgDbName], [self pgDbAccount]]] = @"pg-db";
	self.fake.items[[NSString stringWithFormat:@"%@\n%@", [self pgSSHName], [self pgSSHAccount]]] = @"pg-ssh";
	// socket favorite: only an unreadable db password (account uses localhost)
	NSString *socketKey = @"Sequel Plus : Local (42)\nroot@localhost/";
	self.fake.items[socketKey] = @"sock";
	[self.fake.unreadable addObject:socketKey];
	// an unrelated item is never touched
	self.fake.items[@"Other\nx"] = @"other";

	[self.router migrateFromKeychain:self.keychain favorites:[self section:@[mysql, pg, socket]]];

	XCTAssertEqual(self.fake.prompts, 0u, @"no Keychain prompt");
	XCTAssertEqualObjects([NSSet setWithArray:self.state.unreadableKeychainFavorites], ([NSSet setWithObjects:@"mysql:1234567", @"mysql:42", nil]));
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:mysql], @"mysql-db");
	XCTAssertNil([self.router sshPasswordForFavorite:mysql], @"the unreadable one stays in the Keychain");
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:pg], @"pg-db");
	XCTAssertEqualObjects([self.router sshPasswordForFavorite:pg], @"pg-ssh");
	XCTAssertEqualObjects([self.router keyPassphraseForKeyPath:@"~/.ssh/prod_key"], @"key-pass");
	XCTAssertNil([self.router dbPasswordForFavorite:socket]);
	XCTAssertEqual(self.state.secrets.count, 4u);
	XCTAssertEqual(self.fake.items.count, 7u, @"migration copies, it doesn't delete");

	// after the first successful upload: migrated items deleted, unreadable and unrelated ones kept
	[SPKeychain setRouter:self.router];
	self.fake.items[[NSString stringWithFormat:@"%@\n%@", [self pgSSHName], [self pgSSHAccount]]] = @"pg-ssh-changed-meanwhile";
	[self.router deleteMigratedKeychainItems:self.keychain];
	XCTAssertEqual(self.fake.prompts, 0u);
	XCTAssertEqualObjects([NSSet setWithArray:self.fake.items.allKeys], ([NSSet setWithObjects:mysqlSSHKey, socketKey, @"Other\nx",
		[NSString stringWithFormat:@"%@\n%@", [self pgSSHName], [self pgSSHAccount]], nil]), @"an item that no longer matches its synced copy is kept");
	XCTAssertEqual(self.state.secrets.count, 4u, @"the store keeps its copies");

	// a later migration (after "Read from Keychain" made it readable) takes the item off the list
	[self.fake.unreadable removeObject:socketKey];
	[self.router migrateFromKeychain:self.keychain favorites:[self section:@[mysql, pg, socket]]];
	XCTAssertEqualObjects(self.state.unreadableKeychainFavorites, @[@"mysql:1234567"]);
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:socket], @"sock");
	XCTAssertEqualObjects([self.router sshPasswordForFavorite:pg], @"pg-ssh", @"an existing synced copy is kept");
	XCTAssertEqual(self.fake.prompts, 0u);
}

- (void)testWriteBackRestoresKeychain
{
	NSDictionary *mysql = [self mysqlFavorite], *pg = [self postgresFavorite];
	[self.router setDbPassword:@"mysql-db" sshPassword:@"mysql-ssh" forFavorite:mysql];
	[self.router setDbPassword:@"pg-db" sshPassword:nil forFavorite:pg];
	[self.router setKeyPassphrase:@"key-pass" forKeyPath:@"/keys/pg_key"];
	self.state.unreadableKeychainFavorites = @[@"mysql:1234567"];
	// an item still in the Keychain with an older password is updated, not duplicated
	self.fake.items[[NSString stringWithFormat:@"%@\n%@", [self pgDbName], [self pgDbAccount]]] = @"pg-old";
	[SPKeychain setRouter:self.router];

	XCTAssertTrue([self.router writeBackToKeychain:self.keychain]);

	XCTAssertEqualObjects(self.fake.items[([NSString stringWithFormat:@"%@\n%@", [self mysqlDbName], [self mysqlDbAccount]])], @"mysql-db");
	XCTAssertEqualObjects(self.fake.items[([NSString stringWithFormat:@"%@\n%@", [self mysqlSSHName], [self mysqlSSHAccount]])], @"mysql-ssh");
	XCTAssertEqualObjects(self.fake.items[([NSString stringWithFormat:@"%@\n%@", [self pgDbName], [self pgDbAccount]])], @"pg-db");
	XCTAssertEqualObjects(self.fake.items[@"SSH\n/keys/pg_key"], @"key-pass");
	XCTAssertEqual(self.fake.items.count, 4u);
	XCTAssertEqual(self.state.secrets.count, 0u, @"the store's copies are cleared");
	XCTAssertEqual(self.state.unreadableKeychainFavorites.count, 0u);
	XCTAssertEqual(self.fake.prompts, 0u);

	// once the router is gone the app reads them from the Keychain as before
	[SPKeychain setRouter:nil];
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]], @"mysql-db");
}

- (void)testDbAndSshPasswordForFavoriteBothEngines
{
	[SPKeychain setRouter:self.router];
	// written by the app under the names it computes → read by the router from the favorite dictionaries
	[self.keychain addPassword:@"m-db" forName:[self.keychain nameForFavoriteName:@"Prod DB" id:@"1234567"] account:[self.keychain accountForUser:@"alice" host:@"db.internal" database:@"shop"]];
	[self.keychain addPassword:@"m-ssh" forName:[self.keychain nameForSSHForFavoriteName:@"Prod DB" id:@"1234567"] account:[self.keychain accountForSSHUser:@"bob" sshHost:@"bastion"]];
	[self.keychain addPassword:@"p-db" forName:[self pgDbName] account:[self pgDbAccount]];
	[self.keychain addPassword:@"p-ssh" forName:[self pgSSHName] account:[self pgSSHAccount]];
	[self.keychain addPassword:@"s-db" forName:@"Sequel Plus : Local (42)" account:@"root@localhost/"];

	XCTAssertEqualObjects([self.router dbPasswordForFavorite:[self mysqlFavorite]], @"m-db");
	XCTAssertEqualObjects([self.router sshPasswordForFavorite:[self mysqlFavorite]], @"m-ssh");
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:[self postgresFavorite]], @"p-db");
	XCTAssertEqualObjects([self.router sshPasswordForFavorite:[self postgresFavorite]], @"p-ssh");
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:[self mysqlSocketFavorite]], @"s-db", @"socket favorites use localhost");

	// the engine's apply: set and remove; the app then finds them under its own names
	[self.router setDbPassword:@"m-db-2" sshPassword:nil forFavorite:[self mysqlFavorite]];
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self mysqlDbName] account:[self mysqlDbAccount]], @"m-db-2");
	XCTAssertFalse([self.keychain passwordExistsForName:[self mysqlSSHName] account:[self mysqlSSHAccount]]);
	[self.router setDbPassword:nil sshPassword:@"p-ssh-2" forFavorite:[self postgresFavorite]];
	XCTAssertNil([self.keychain getPasswordForName:[self pgDbName] account:[self pgDbAccount]]);
	XCTAssertEqualObjects([self.keychain getPasswordForName:[self pgSSHName] account:[self pgSSHAccount]], @"p-ssh-2");
	XCTAssertEqual(self.fake.calls, 0u);
}

- (void)testSSHTunnelTakesRouterPasswords
{
	[SPKeychain setRouter:self.router];
	[self.router setDbPassword:nil sshPassword:@"tunnel-pw" forFavorite:[self postgresFavorite]];
	[self.router setKeyPassphrase:@"key-pass" forKeyPath:@"/keys/pg_key"];

	id<SPRouterTunnel> tunnel = [(id<SPRouterTunnel>)[NSClassFromString(@"SPSSHTunnel") alloc] initToHost:@"jump" port:22 login:@"dave" tunnellingToPort:5432 onHost:@"pg.internal"];
	XCTAssertNotNil(tunnel);
	NSString *hash = [(NSObject *)tunnel valueForKey:@"tunnelConnectionVerifyHash"];
	[tunnel setPasswordKeychainName:[self pgSSHName] account:[self pgSSHAccount]];
	XCTAssertEqualObjects([tunnel getPasswordWithVerificationHash:hash], @"tunnel-pw", @"handed to the assistant over the app's connection, not as a Keychain name");
	// asked off the main thread with a timeout: without the router's passphrase the tunnel would wait for its sheet
	__block NSString *passphrase = nil;
	XCTestExpectation *asked = [self expectationWithDescription:@"passphrase"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		passphrase = [tunnel getPasswordForQuery:@"Enter passphrase for key '/keys/pg_key':" verificationHash:hash];
		[asked fulfill];
	});
	[self waitForExpectations:@[asked] timeout:5];
	XCTAssertEqualObjects(passphrase, @"key-pass", @"the synced passphrase, no prompt");

	// a favorite without a synced password keeps the Keychain-name path (the assistant reads the Keychain item)
	id<SPRouterTunnel> other = [(id<SPRouterTunnel>)[NSClassFromString(@"SPSSHTunnel") alloc] initToHost:@"jump" port:22 login:@"dave" tunnellingToPort:5432 onHost:@"pg.internal"];
	[other setPasswordKeychainName:[self mysqlSSHName] account:[self mysqlSSHAccount]];
	XCTAssertNil([other getPasswordWithVerificationHash:[(NSObject *)other valueForKey:@"tunnelConnectionVerifyHash"]]);
	XCTAssertEqual(self.fake.calls, 0u);
}

#pragma mark - Fix round 1

static BOOL SPRouterInteractionAllowed(void)
{
	Boolean allowed = false;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	SPSEC(SecKeychainGetUserInteractionAllowed)(&allowed);
#pragma clang diagnostic pop
	return allowed ? YES : NO;
}

- (void)testMigrationAndDeletionRunWithoutKeychainUserInteraction
{
	XCTAssertTrue(SPRouterInteractionAllowed(), @"precondition: the process allows Keychain UI");
	self.fake.items[SPRouterKey([self mysqlDbName], [self mysqlDbAccount])] = @"mysql-db";
	NSString *ssh = SPRouterKey([self mysqlSSHName], [self mysqlSSHAccount]);
	self.fake.items[ssh] = @"mysql-ssh";
	[self.fake.unreadable addObject:ssh];

	[self.router migrateFromKeychain:self.keychain favorites:[self section:@[[self mysqlFavorite]]]];
	XCTAssertGreaterThan(self.fake.interactionAllowedAtSilentReads.count, 0u);
	XCTAssertFalse([self.fake.interactionAllowedAtSilentReads containsObject:@YES], @"every silent read ran with Keychain UI off: %@", self.fake.interactionAllowedAtSilentReads);
	XCTAssertTrue(SPRouterInteractionAllowed(), @"restored afterwards");

	[self.fake.interactionAllowedAtSilentReads removeAllObjects];
	XCTAssertEqual([self.router deleteMigratedKeychainItems:self.keychain], 1u);
	XCTAssertGreaterThan(self.fake.interactionAllowedAtSilentReads.count, 0u);
	XCTAssertFalse([self.fake.interactionAllowedAtSilentReads containsObject:@YES]);
	XCTAssertTrue(SPRouterInteractionAllowed());

	// a caller that had switched it off keeps it off
	[self.keychain performWithoutUserInteraction:^{
		XCTAssertFalse(SPRouterInteractionAllowed());
		[self.keychain performWithoutUserInteraction:^{ XCTAssertFalse(SPRouterInteractionAllowed()); }];
		XCTAssertFalse(SPRouterInteractionAllowed(), @"nested: the outer setting is restored");
	}];
	XCTAssertTrue(SPRouterInteractionAllowed());
	XCTAssertEqual(self.fake.prompts, 0u);
}

- (void)testWriteBackKeepsSecretUnlessKeychainHoldsIt
{
	NSDictionary *pg = [self postgresFavorite], *mysql = [self mysqlFavorite];
	[self.router setDbPassword:@"pg-new" sshPassword:nil forFavorite:pg];
	[self.router setDbPassword:@"mysql-new" sshPassword:@"mysql-ssh-new" forFavorite:mysql];
	self.state.unreadableKeychainFavorites = @[@"mysql:1234567"];
	// pg db: an existing item whose update is refused
	NSString *pgKey = SPRouterKey([self pgDbName], [self pgDbAccount]);
	self.fake.items[pgKey] = @"pg-old";
	self.fake.failUpdates = YES;
	// mysql ssh: an existing item this build can't read silently (the update "succeeds" but can't be confirmed)
	NSString *sshKey = SPRouterKey([self mysqlSSHName], [self mysqlSSHAccount]);
	self.fake.items[sshKey] = @"mysql-ssh-old";
	[self.fake.unreadable addObject:sshKey];

	XCTAssertFalse([self.router writeBackToKeychain:self.keychain]);
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:pg], @"pg-new", @"refused update: the newer password stays in the store");
	XCTAssertEqualObjects([self.router sshPasswordForFavorite:mysql], @"mysql-ssh-new", @"unconfirmed: kept");
	XCTAssertNil([self.router dbPasswordForFavorite:mysql], @"the new item was written and confirmed");
	XCTAssertEqualObjects(self.fake.items[SPRouterKey([self mysqlDbName], [self mysqlDbAccount])], @"mysql-new");
	XCTAssertEqualObjects(self.state.unreadableKeychainFavorites, @[@"mysql:1234567"], @"not cleared while something is left");
	XCTAssertEqual(self.fake.prompts, 0u);
}

- (void)testWriteBackOffMainNeverReachesTheKeychainErrorAlert
{
	NSDictionary *pg = [self postgresFavorite];
	[self.router setDbPassword:@"pg-new" sshPassword:nil forFavorite:pg];
	NSString *pgKey = SPRouterKey([self pgDbName], [self pgDbAccount]);
	self.fake.items[pgKey] = @"pg-old";
	self.fake.failUpdates = YES; // the Keychain refuses the update
	// SPKeychain's error path (SPOnewayAlertSheet on [NSApp mainWindow]) reports here under tests instead
	__block NSUInteger reports = 0;
	[SPKeychain setErrorReporter:^(NSString *title, NSString *message) { @synchronized (self) { reports++; } }];

	__block BOOL ok = YES;
	XCTestExpectation *done = [self expectationWithDescription:@"write-back on the sync queue"];
	dispatch_async(dispatch_queue_create("write-back", DISPATCH_QUEUE_SERIAL), ^{
		ok = [self.router writeBackToKeychain:self.keychain];
		[done fulfill];
	});
	[self waitForExpectations:@[done] timeout:30];
	[SPKeychain setErrorReporter:nil];

	XCTAssertFalse(ok);
	XCTAssertEqual(reports, 0u, @"write-back uses silent Keychain calls only: no error alert (AppKit) off the main thread");
	XCTAssertEqualObjects([self.router dbPasswordForFavorite:pg], @"pg-new", @"kept in the store");
	XCTAssertEqualObjects(self.fake.items[pgKey], @"pg-old");
}

- (void)testSecretsLockIsStableAcrossReassignment
{
	id lock = self.state.secretsLock;
	XCTAssertNotNil(lock);
	self.state.secrets = [NSMutableDictionary dictionary];
	XCTAssertEqual(self.state.secretsLock, lock, @"one lock for the state's lifetime, whatever secrets holds");
	[self.router setDbPassword:@"x" sshPassword:nil forFavorite:[self mysqlFavorite]];
	XCTAssertEqualObjects(self.state.secrets[SPRouterKey([self mysqlDbName], [self mysqlDbAccount])], @"x");

	// concurrent writers and saves don't crash
	dispatch_apply(200, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
		if (i % 10 == 0) [self.state save:NULL];
		else [self.router setKeyPassphrase:[NSString stringWithFormat:@"p%zu", i] forKeyPath:[NSString stringWithFormat:@"/k/%zu", i]];
	});
	XCTAssertTrue([self.state save:NULL]);
}

/// Proof on the real Keychain API, never the owner's keychain: a temporary keychain file holds a legacy generic
/// password whose access list trusts no application (as an item made by a differently signed build). The silent read
/// must fail at once with "not allowed", not raise a Keychain dialog. Run off the main thread with a timeout so a
/// dialog would show up as a failure rather than a hang.
- (void)testSilentReadOfLegacyItemTrustingNoAppDoesNotPrompt
{
	// Opt-in: the test briefly adds a temporary keychain to the user's keychain search list (and removes it again),
	// which is a visible change to the person's real Keychain setup, so it only runs when asked for.
	if (![[NSProcessInfo processInfo].environment[@"SP_SYNC_KEYCHAIN_PROOF"] isEqualToString:@"1"]) {
		XCTSkip(@"set SP_SYNC_KEYCHAIN_PROOF=1 to run (it briefly adds a temporary keychain to the keychain search list)");
	}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	NSString *path = [self.dir.path stringByAppendingPathComponent:@"router-test.keychain"];
	const char *kcPassword = "router-test-password";
	SecKeychainRef kc = NULL;
	OSStatus created = SPSEC(SecKeychainCreate)(path.fileSystemRepresentation, (UInt32)strlen(kcPassword), kcPassword, false, NULL, &kc);
	XCTAssertEqual(created, errSecSuccess);
	if (created != errSecSuccess || !kc) return;
	@try {
		XCTAssertEqual(SPSEC(SecKeychainUnlock)(kc, (UInt32)strlen(kcPassword), kcPassword, true), errSecSuccess);

		SecAccessRef access = NULL;
		XCTAssertEqual(SPSEC(SecAccessCreate)(CFSTR("Sequel Plus : RouterTest (1)"), (__bridge CFArrayRef)@[], &access), errSecSuccess, @"an access list trusting no application");
		const char *service = "Sequel Plus : RouterTest (1)", *account = "u@h/d", *secret = "secret";
		SecKeychainAttribute attrs[3] = {
			{kSecServiceItemAttr, (UInt32)strlen(service), (void *)service},
			{kSecAccountItemAttr, (UInt32)strlen(account), (void *)account},
			{kSecLabelItemAttr, (UInt32)strlen(service), (void *)service},
		};
		SecKeychainAttributeList list = {3, attrs};
		OSStatus added = SPSEC(SecKeychainItemCreateFromContent)(kSecGenericPasswordItemClass, &list, (UInt32)strlen(secret), secret, kc, access, NULL);
		if (access) CFRelease(access);
		XCTAssertEqual(added, errSecSuccess);

		__block OSStatus status = errSecSuccess;
		__block NSString *read = @"not read";
		__block NSTimeInterval took = 0;
		SPKeychain *keychain = self.keychain;
		XCTestExpectation *done = [self expectationWithDescription:@"silent read"];
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			NSDate *start = [NSDate date];
			read = [keychain passwordSilentlyForName:@"Sequel Plus : RouterTest (1)" account:@"u@h/d" keychain:kc status:&status];
			took = -[start timeIntervalSinceNow];
			[done fulfill];
		});
		[self waitForExpectations:@[done] timeout:20];
		NSLog(@"SPSyncPasswordRouterTests: silent read of a no-app-trusted legacy item → status %d in %.3f s", (int)status, took);
		XCTAssertNil(read);
		XCTAssertNotEqual(status, errSecSuccess);
		XCTAssertNotEqual(status, errSecItemNotFound, @"the item is found but not readable without asking");
		XCTAssertTrue(status == errSecInteractionNotAllowed || status == errSecAuthFailed, @"status %d", (int)status);
		XCTAssertLessThan(took, 2.0, @"answered at once — no dialog waited for");
	}
	@finally {
		SPSEC(SecKeychainDelete)(kc);
		CFRelease(kc);
	}
#pragma clang diagnostic pop
}

@end
