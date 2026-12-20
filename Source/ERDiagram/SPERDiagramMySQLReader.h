//
//  SPERDiagramMySQLReader.h
//  Sequel Plus
//
//  The ER diagram of a MySQL database, read from information_schema: its base tables (not views) with their columns,
//  and the foreign keys between them (a key to another database is left out).
//

#import <Foundation/Foundation.h>

@class SPERDiagram, SPMySQLConnection;

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default"))) extern NSString * const SPERDiagramErrorDomain;

__attribute__((visibility("default")))
@interface SPERDiagramMySQLReader : NSObject

/// Two queries on connection (any thread; the connection serialises them). nil with *error (the server's message) when
/// one fails.
+ (nullable SPERDiagram *)diagramForDatabase:(NSString *)database connection:(SPMySQLConnection *)connection error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
