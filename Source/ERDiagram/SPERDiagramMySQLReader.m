//
//  SPERDiagramMySQLReader.m
//  Sequel Plus
//
//  Manual retain/release (SPMySQL's headers aren't ARC-clean).
//

#import "SPERDiagramMySQLReader.h"
#import "SPERDiagram.h"
#import <SPMySQL/SPMySQL.h>

NSString * const SPERDiagramErrorDomain = @"SPERDiagramErrorDomain";

@implementation SPERDiagramMySQLReader

/// Every row of sql as an array of strings (NULL as NSNull); nil with *error when the query fails.
+ (NSArray<NSArray *> *)rowsOf:(NSString *)sql connection:(SPMySQLConnection *)connection error:(NSError **)error
{
	SPMySQLResult *result = [connection queryString:sql];
	if ([connection queryErrored] || !result) {
		if (error) {
			NSString *message = [connection lastErrorMessage];
			if (![message length]) message = [connection isConnected] ? NSLocalizedString(@"The database's tables couldn't be read.", @"ER diagram: MySQL read failed")
																	  : NSLocalizedString(@"There is no connection to the server.", @"ER diagram: MySQL not connected");
			*error = [NSError errorWithDomain:SPERDiagramErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
		}
		return nil;
	}
	[result setReturnDataAsStrings:YES];
	NSMutableArray *rows = [NSMutableArray array];
	NSArray *row = nil;
	while ((row = [result getRowAsArray])) [rows addObject:row];
	return rows;
}

+ (SPERDiagram *)diagramForDatabase:(NSString *)database connection:(SPMySQLConnection *)connection error:(NSError **)error
{
	if (![connection isConnected]) {
		if (error) *error = [NSError errorWithDomain:SPERDiagramErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"There is no connection to the server.", @"ER diagram: MySQL not connected")}];
		return nil;
	}
	NSString *schema = [connection escapeAndQuoteString:database ?: @""];
	NSArray *columns = [self rowsOf:[NSString stringWithFormat:
		@"SELECT c.TABLE_NAME, c.COLUMN_NAME, c.COLUMN_TYPE, c.IS_NULLABLE, c.COLUMN_KEY "
		 "FROM information_schema.COLUMNS c JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME "
		 "WHERE c.TABLE_SCHEMA = %@ AND t.TABLE_TYPE = 'BASE TABLE' ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION", schema] connection:connection error:error];
	if (!columns) return nil;
	NSArray *keys = [self rowsOf:[NSString stringWithFormat:
		@"SELECT CONSTRAINT_NAME, TABLE_NAME, COLUMN_NAME, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME "
		 "FROM information_schema.KEY_COLUMN_USAGE "
		 "WHERE TABLE_SCHEMA = %@ AND REFERENCED_TABLE_SCHEMA = %@ AND REFERENCED_TABLE_NAME IS NOT NULL "
		 "ORDER BY TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION", schema, schema] connection:connection error:error];
	if (!keys) return nil;

	NSMutableArray *columnRows = [NSMutableArray arrayWithCapacity:[columns count]];
	for (NSArray *row in columns) {
		if ([row count] < 5) continue;
		[columnRows addObject:@{@"table": row[0], @"column": row[1], @"type": row[2],
								@"nullable": @([row[3] isKindOfClass:[NSString class]] && [row[3] isEqualToString:@"YES"]),
								@"primaryKey": @([row[4] isKindOfClass:[NSString class]] && [row[4] isEqualToString:@"PRI"])}];
	}
	NSMutableArray *keyRows = [NSMutableArray arrayWithCapacity:[keys count]];
	for (NSArray *row in keys) {
		if ([row count] < 5) continue;
		[keyRows addObject:@{@"name": row[0], @"table": row[1], @"column": row[2], @"referencedTable": row[3], @"referencedColumn": row[4]}];
	}
	return [SPERDiagram diagramWithColumnRows:columnRows foreignKeyRows:keyRows];
}

@end
