#import <XCTest/XCTest.h>
#import <PostgresKit/PostgresKit.h>
#import "SPPostgresTestServers.h"
#import "../Source/ERDiagram/SPERDiagram.h"
#import "../Source/ERDiagram/SPERDiagramMySQLReader.h"
#import "../Source/Postgres/SPPostgresCatalog.h"

static NSString * const SPERTestDatabase = @"sp_erd_test";
static NSString * const SPERTestOtherDatabase = @"sp_erd_other";
static NSString * const SPERTestSchema = @"sp_erd";
static NSString * const SPERTestOtherSchema = @"sp_erd_other";

/**
 * The ER diagram readers on real servers: MySQL on the throwaway docker container sp-mysql8 (127.0.0.1:55438,
 * root / sptest; skipped when it isn't running), which gets the test's own databases sp_erd_test and sp_erd_other;
 * PostgreSQL on the test servers (Scripts/pg-test-servers.sh), whose pgkit_test database gets the schemas sp_erd and
 * sp_erd_other. Each test creates them and removes them again.
 */
/// SPMySQLConnection's methods these tests use.
@interface NSObject (SPERDiagramReaderTestsMySQL)
- (id)queryString:(NSString *)query;
- (BOOL)queryErrored;
- (NSString *)lastErrorMessage;
- (BOOL)connect;
- (BOOL)isConnected;
- (void)disconnect;
@end

@interface SPERDiagramReaderTests : XCTestCase
@property (strong) id mysql; // SPMySQLConnection (its headers aren't ARC-clean)
@end

@implementation SPERDiagramReaderTests

#pragma mark - MySQL

- (void)runMySQL:(NSString *)sql
{
	[self.mysql queryString:sql];
	XCTAssertFalse([self.mysql queryErrored], @"%@: %@", sql, [self.mysql lastErrorMessage]);
}

- (void)dropMySQLDatabases
{
	// Only the databases this test creates
	for (NSString *database in @[SPERTestDatabase, SPERTestOtherDatabase]) [self runMySQL:[NSString stringWithFormat:@"DROP DATABASE IF EXISTS %@", database]];
}

- (BOOL)connectMySQL
{
	id connection = [[NSClassFromString(@"SPMySQLConnection") alloc] init];
	[connection setValue:@"127.0.0.1" forKey:@"host"];
	[connection setValue:@55438 forKey:@"port"];
	[connection setValue:@"root" forKey:@"username"];
	[connection setValue:@"sptest" forKey:@"password"];
	[connection setValue:@5 forKey:@"timeout"];
	if (![connection connect] || ![connection isConnected]) return NO;
	self.mysql = connection;
	return YES;
}

- (void)tearDown
{
	if (self.mysql) {
		[self dropMySQLDatabases];
		[self.mysql disconnect];
		self.mysql = nil;
	}
	for (NSNumber *port in [SPPostgresTestServers ports]) [self dropPostgresSchemasOnPort:port.unsignedIntegerValue];
	[SPPostgresTestServers disconnectConnectionsOpenedDuringCurrentTest];
	[super tearDown];
}

- (void)testMySQLDatabase
{
	if (![self connectMySQL]) { XCTSkip(@"no MySQL test server on 127.0.0.1:55438 (docker sp-mysql8)"); }
	[self dropMySQLDatabases];
	[self runMySQL:@"CREATE DATABASE sp_erd_other"];
	[self runMySQL:@"CREATE TABLE sp_erd_other.elsewhere (id INT PRIMARY KEY)"];
	[self runMySQL:@"CREATE DATABASE sp_erd_test"];
	[self runMySQL:@"CREATE TABLE sp_erd_test.customers (id INT PRIMARY KEY, name VARCHAR(80) NOT NULL)"];
	[self runMySQL:@"CREATE TABLE sp_erd_test.orders (id BIGINT UNSIGNED PRIMARY KEY, customer_id INT NULL, region CHAR(2) NOT NULL, "
	 "CONSTRAINT fk_customer FOREIGN KEY (customer_id) REFERENCES customers (id), UNIQUE KEY (id, region))"];
	[self runMySQL:@"CREATE TABLE sp_erd_test.order_lines (order_id BIGINT UNSIGNED NOT NULL, region CHAR(2) NOT NULL, line_no INT NOT NULL, "
	 "elsewhere_id INT, PRIMARY KEY (order_id, line_no), "
	 "CONSTRAINT fk_order FOREIGN KEY (order_id, region) REFERENCES orders (id, region), "
	 "CONSTRAINT fk_elsewhere FOREIGN KEY (elsewhere_id) REFERENCES sp_erd_other.elsewhere (id))"];
	[self runMySQL:@"CREATE VIEW sp_erd_test.big_orders AS SELECT id FROM sp_erd_test.orders"];

	NSError *error = nil;
	SPERDiagram *diagram = [SPERDiagramMySQLReader diagramForDatabase:SPERTestDatabase connection:self.mysql error:&error];
	XCTAssertNotNil(diagram, @"%@", error);
	XCTAssertEqualObjects([diagram.tables valueForKey:@"name"], (@[@"customers", @"order_lines", @"orders"]), @"no view");

	SPERTable *orders = [diagram tableNamed:@"orders"];
	XCTAssertEqualObjects([orders.columns valueForKey:@"name"], (@[@"id", @"customer_id", @"region"]));
	XCTAssertEqualObjects(orders.columns[0].type, @"bigint unsigned");
	XCTAssertTrue(orders.columns[0].primaryKey);
	XCTAssertFalse(orders.columns[0].nullable);
	XCTAssertTrue(orders.columns[1].foreignKey);
	XCTAssertTrue(orders.columns[1].nullable);
	SPERTable *lines = [diagram tableNamed:@"order_lines"];
	XCTAssertTrue(lines.columns[0].primaryKey);
	XCTAssertFalse(lines.columns[1].primaryKey);
	XCTAssertTrue(lines.columns[2].primaryKey);
	XCTAssertFalse(lines.columns[3].foreignKey, @"its key goes to another database");

	XCTAssertEqual(diagram.relations.count, 2u);
	SPERRelation *order = diagram.relations[0];
	XCTAssertEqualObjects(order.name, @"fk_order");
	XCTAssertEqualObjects(order.fromTable, @"order_lines");
	XCTAssertEqualObjects(order.fromColumns, (@[@"order_id", @"region"]));
	XCTAssertEqualObjects(order.toTable, @"orders");
	XCTAssertEqualObjects(order.toColumns, (@[@"id", @"region"]));
	XCTAssertEqualObjects(diagram.relations[1].name, @"fk_customer");
}

- (void)testMySQLDatabaseThatDoesntExistIsEmpty
{
	if (![self connectMySQL]) { XCTSkip(@"no MySQL test server on 127.0.0.1:55438 (docker sp-mysql8)"); }
	[self dropMySQLDatabases];
	NSError *error = nil;
	SPERDiagram *diagram = [SPERDiagramMySQLReader diagramForDatabase:SPERTestDatabase connection:self.mysql error:&error];
	XCTAssertNotNil(diagram, @"%@", error);
	XCTAssertEqual(diagram.tables.count, 0u);
}

- (void)testMySQLFailureIsAnError
{
	if (![self connectMySQL]) { XCTSkip(@"no MySQL test server on 127.0.0.1:55438 (docker sp-mysql8)"); }
	id gone = self.mysql;
	self.mysql = nil;
	[gone disconnect];
	NSError *error = nil;
	XCTAssertNil([SPERDiagramMySQLReader diagramForDatabase:SPERTestDatabase connection:gone error:&error]);
	XCTAssertEqualObjects(error.domain, SPERDiagramErrorDomain);
	XCTAssertGreaterThan(error.localizedDescription.length, 0u);
}

#pragma mark - PostgreSQL

- (void)dropPostgresSchemasOnPort:(NSUInteger)port
{
	PGPostgresConnection *connection = [SPPostgresTestServers connectedConnectionOnPort:port database:@"pgkit_test"];
	// The objects these tests create, one by one (no CASCADE)
	for (NSString *sql in @[@"DROP VIEW IF EXISTS sp_erd.big_orders", @"DROP TABLE IF EXISTS sp_erd.order_lines", @"DROP TABLE IF EXISTS sp_erd.orders",
							@"DROP TABLE IF EXISTS sp_erd.events", @"DROP TABLE IF EXISTS sp_erd.customers", @"DROP TABLE IF EXISTS sp_erd_other.elsewhere",
							@"DROP SCHEMA IF EXISTS sp_erd", @"DROP SCHEMA IF EXISTS sp_erd_other"]) {
		XCTAssertNotNil([connection execute:sql], @"%@: %@", sql, [[connection lastError] errorPrimaryMessage]);
	}
}

- (void)testPostgresSchema
{
	for (NSNumber *port in [SPPostgresTestServers ports]) {
		NSUInteger p = port.unsignedIntegerValue;
		[self dropPostgresSchemasOnPort:p];
		PGPostgresConnection *connection = [SPPostgresTestServers connectedConnectionOnPort:p database:@"pgkit_test"];
		for (NSString *sql in @[@"CREATE SCHEMA sp_erd_other", @"CREATE TABLE sp_erd_other.elsewhere (id int PRIMARY KEY)",
								@"CREATE SCHEMA sp_erd",
								@"CREATE TABLE sp_erd.customers (id int PRIMARY KEY, name varchar(80) NOT NULL)",
								@"CREATE TABLE sp_erd.orders (id bigint PRIMARY KEY, customer_id int REFERENCES sp_erd.customers (id), region char(2) NOT NULL, UNIQUE (id, region))",
								@"CREATE TABLE sp_erd.order_lines (order_id bigint NOT NULL, region char(2) NOT NULL, line_no int NOT NULL, elsewhere_id int REFERENCES sp_erd_other.elsewhere (id), "
								"PRIMARY KEY (order_id, line_no), CONSTRAINT fk_order FOREIGN KEY (order_id, region) REFERENCES sp_erd.orders (id, region))",
								@"ALTER TABLE sp_erd.order_lines DROP COLUMN line_no CASCADE",
								@"ALTER TABLE sp_erd.order_lines ADD COLUMN line_no int NOT NULL DEFAULT 1",
								@"CREATE TABLE sp_erd.events (id int, customer_id int REFERENCES sp_erd.customers (id), at date NOT NULL) PARTITION BY RANGE (at)",
								@"CREATE TABLE sp_erd.events_2026 PARTITION OF sp_erd.events FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')",
								@"CREATE VIEW sp_erd.big_orders AS SELECT id FROM sp_erd.orders"]) {
			XCTAssertNotNil([connection execute:sql], @"%@: %@", sql, [[connection lastError] errorPrimaryMessage]);
		}

		NSError *error = nil;
		SPERDiagram *diagram = [[[SPPostgresCatalog alloc] initWithConnection:connection] erDiagramInSchema:SPERTestSchema error:&error];
		XCTAssertNotNil(diagram, @"%@", error);
		XCTAssertEqualObjects([diagram.tables valueForKey:@"name"], (@[@"customers", @"events", @"order_lines", @"orders"]), @"port %lu: no view, no partition", (unsigned long)p);

		SPERTable *orders = [diagram tableNamed:@"orders"];
		XCTAssertEqualObjects([orders.columns valueForKey:@"name"], (@[@"id", @"customer_id", @"region"]));
		XCTAssertEqualObjects(orders.columns[0].type, @"bigint");
		XCTAssertEqualObjects(orders.columns[2].type, @"character(2)");
		XCTAssertTrue(orders.columns[0].primaryKey);
		XCTAssertFalse(orders.columns[0].nullable);
		XCTAssertTrue(orders.columns[1].foreignKey);
		XCTAssertTrue(orders.columns[1].nullable);
		SPERTable *lines = [diagram tableNamed:@"order_lines"];
		XCTAssertEqualObjects([lines.columns valueForKey:@"name"], (@[@"order_id", @"region", @"elsewhere_id", @"line_no"]), @"no dropped column");
		XCTAssertFalse(lines.columns[0].primaryKey, @"the key went with the dropped column");
		XCTAssertFalse(lines.columns[2].foreignKey, @"its key goes to another schema");

		NSArray *names = [diagram.relations valueForKey:@"name"];
		XCTAssertEqual(names.count, 3u, @"%@", names);
		SPERRelation *order = nil;
		for (SPERRelation *relation in diagram.relations) if ([relation.name isEqualToString:@"fk_order"]) order = relation;
		XCTAssertEqualObjects(order.fromColumns, (@[@"order_id", @"region"]));
		XCTAssertEqualObjects(order.toColumns, (@[@"id", @"region"]));
		XCTAssertEqualObjects([diagram.relations valueForKey:@"fromTable"], (@[@"events", @"order_lines", @"orders"]), @"the partitioned table's key once");
	}
}

- (void)testPostgresFailureIsAnError
{
	NSUInteger port = [SPPostgresTestServers ports].firstObject.unsignedIntegerValue;
	PGPostgresConnection *connection = [SPPostgresTestServers connectedConnectionOnPort:port database:@"pgkit_test"];
	[connection execute:@"BEGIN"];
	[connection execute:@"SELECT 1/0"];
	NSError *error = nil;
	XCTAssertNil([[[SPPostgresCatalog alloc] initWithConnection:connection] erDiagramInSchema:SPERTestSchema error:&error]);
	XCTAssertGreaterThan(error.localizedDescription.length, 0u);
	[connection execute:@"ROLLBACK"];
}

@end
