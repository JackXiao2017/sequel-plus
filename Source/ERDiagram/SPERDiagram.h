//
//  SPERDiagram.h
//  Sequel Plus
//
//  Database ▸ Show ER Diagram…: the tables of one MySQL database or PostgreSQL schema, their columns and the foreign
//  keys between them (the model), and where each table goes (the layout). Engine-neutral: each engine's reader turns
//  its catalog into the rows +diagramWithColumnRows:foreignKeyRows: takes.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPERColumn : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *type;
@property (nonatomic) BOOL primaryKey;
/// Part of a foreign key to a table in the diagram.
@property (nonatomic) BOOL foreignKey;
@property (nonatomic) BOOL nullable;
@end

__attribute__((visibility("default")))
@interface SPERTable : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSArray<SPERColumn *> *columns;
/// NSNotFound when the table has no such column.
- (NSUInteger)indexOfColumn:(NSString *)name;
@end

/// One foreign key: fromTable's fromColumns reference toTable's toColumns (in the same order).
__attribute__((visibility("default")))
@interface SPERRelation : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *fromTable;
@property (nonatomic, copy) NSArray<NSString *> *fromColumns;
@property (nonatomic, copy) NSString *toTable;
@property (nonatomic, copy) NSArray<NSString *> *toColumns;
@end

__attribute__((visibility("default")))
@interface SPERDiagram : NSObject

/**
 * columnRows: one per column, in each table's column order: @"table", @"column", @"type" (NSString), @"nullable",
 * @"primaryKey" (NSNumber). foreignKeyRows: one per column of a foreign key, in the key's column order: @"name",
 * @"table", @"column", @"referencedTable", @"referencedColumn". A foreign key to a table that has no columns here
 * (another database or schema) is left out; one naming a missing column is left out too.
 */
+ (instancetype)diagramWithColumnRows:(NSArray<NSDictionary *> *)columnRows foreignKeyRows:(NSArray<NSDictionary *> *)foreignKeyRows;

/// By name (localized standard order).
@property (nonatomic, readonly, copy) NSArray<SPERTable *> *tables;
/// By table, then name.
@property (nonatomic, readonly, copy) NSArray<SPERRelation *> *relations;
- (nullable SPERTable *)tableNamed:(NSString *)name;

@end

typedef NSSize (^SPERTableSizer)(SPERTable *table);

/**
 * Where the tables go: each group of tables joined by foreign keys is laid out in columns, the referenced tables left
 * of the tables referencing them (a cycle is broken), each column ordered to keep lines short; the groups, largest
 * first, then the tables with no foreign key, are packed in rows. No two frames overlap. The same diagram and sizes
 * always give the same frames. Frames are in a flipped space (y down), starting at (SPERDiagramMargin, SPERDiagramMargin).
 */
__attribute__((visibility("default")))
@interface SPERDiagramLayout : NSObject
+ (NSDictionary<NSString *, NSValue *> *)framesForDiagram:(SPERDiagram *)diagram sizer:(SPERTableSizer)sizer;
@end

__attribute__((visibility("default"))) extern const CGFloat SPERDiagramMargin;

NS_ASSUME_NONNULL_END
