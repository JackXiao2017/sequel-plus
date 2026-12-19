//
//  SPERDiagram.m
//  Sequel Plus
//

#import "SPERDiagram.h"

const CGFloat SPERDiagramMargin = 40;

/// Between columns of tables (room for the lines), between tables in a column, between groups.
static const CGFloat SPERLayerGap = 100;
static const CGFloat SPERRowGap = 30;
static const CGFloat SPERGroupGap = 60;

static NSString *SPERString(id value)
{
	if ([value isKindOfClass:[NSString class]]) return value;
	if ([value isKindOfClass:[NSNumber class]]) return [value stringValue];
	return nil;
}

static BOOL SPERBool(id value)
{
	if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
	if ([value isKindOfClass:[NSString class]]) {
		NSString *lower = [value lowercaseString];
		return [lower isEqualToString:@"t"] || [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"] || [lower isEqualToString:@"1"];
	}
	return NO;
}

@implementation SPERColumn
@end

@implementation SPERTable

- (NSUInteger)indexOfColumn:(NSString *)name
{
	NSUInteger index = 0;
	for (SPERColumn *column in self.columns) {
		if ([column.name isEqualToString:name]) return index;
		index++;
	}
	return NSNotFound;
}

@end

@implementation SPERRelation
@end

@implementation SPERDiagram
{
	NSDictionary<NSString *, SPERTable *> *_tablesByName;
}

+ (instancetype)diagramWithColumnRows:(NSArray<NSDictionary *> *)columnRows foreignKeyRows:(NSArray<NSDictionary *> *)foreignKeyRows
{
	return [[self alloc] initWithColumnRows:columnRows foreignKeyRows:foreignKeyRows];
}

- (instancetype)initWithColumnRows:(NSArray<NSDictionary *> *)columnRows foreignKeyRows:(NSArray<NSDictionary *> *)foreignKeyRows
{
	if (!(self = [super init])) return nil;

	// Columns, grouped by table in the order given
	NSMutableDictionary<NSString *, NSMutableArray<SPERColumn *> *> *columnsByTable = [NSMutableDictionary dictionary];
	for (NSDictionary *row in columnRows) {
		if (![row isKindOfClass:[NSDictionary class]]) continue;
		NSString *table = SPERString(row[@"table"]), *name = SPERString(row[@"column"]);
		if (![table length] || ![name length]) continue;
		SPERColumn *column = [[SPERColumn alloc] init];
		column.name = name;
		column.type = SPERString(row[@"type"]) ?: @"";
		column.nullable = SPERBool(row[@"nullable"]);
		column.primaryKey = SPERBool(row[@"primaryKey"]);
		NSMutableArray *list = columnsByTable[table];
		if (!list) columnsByTable[table] = list = [NSMutableArray array];
		[list addObject:column];
	}
	NSMutableDictionary<NSString *, SPERTable *> *byName = [NSMutableDictionary dictionary];
	for (NSString *name in columnsByTable) {
		SPERTable *table = [[SPERTable alloc] init];
		table.name = name;
		table.columns = columnsByTable[name];
		byName[name] = table;
	}
	_tablesByName = byName;
	_tables = [[byName allValues] sortedArrayUsingComparator:^NSComparisonResult(SPERTable *a, SPERTable *b) {
		NSComparisonResult result = [a.name localizedStandardCompare:b.name];
		return result != NSOrderedSame ? result : [a.name compare:b.name];
	}];

	// Foreign keys: the rows of one key (same table and name) in the order given
	NSMutableArray<NSString *> *keyOrder = [NSMutableArray array];
	NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *rowsByKey = [NSMutableDictionary dictionary];
	for (NSDictionary *row in foreignKeyRows) {
		if (![row isKindOfClass:[NSDictionary class]]) continue;
		NSString *table = SPERString(row[@"table"]), *name = SPERString(row[@"name"]);
		if (![table length] || !name) continue;
		NSString *key = [NSString stringWithFormat:@"%@\n%@", table, name];
		NSMutableArray *list = rowsByKey[key];
		if (!list) {
			rowsByKey[key] = list = [NSMutableArray array];
			[keyOrder addObject:key];
		}
		[list addObject:row];
	}
	NSMutableArray<SPERRelation *> *relations = [NSMutableArray array];
	for (NSString *key in keyOrder) {
		NSArray<NSDictionary *> *rows = rowsByKey[key];
		NSString *fromName = SPERString(rows[0][@"table"]), *toName = SPERString(rows[0][@"referencedTable"]);
		SPERTable *from = byName[fromName], *to = toName ? byName[toName] : nil;
		if (!from || !to) continue;
		NSMutableArray *fromColumns = [NSMutableArray array], *toColumns = [NSMutableArray array];
		BOOL complete = YES;
		for (NSDictionary *row in rows) {
			NSString *column = SPERString(row[@"column"]), *toColumn = SPERString(row[@"referencedColumn"]);
			if (!column || !toColumn || [from indexOfColumn:column] == NSNotFound || [to indexOfColumn:toColumn] == NSNotFound
				|| ![SPERString(row[@"referencedTable"]) isEqualToString:toName]) {
				complete = NO;
				break;
			}
			[fromColumns addObject:column];
			[toColumns addObject:toColumn];
		}
		if (!complete || ![fromColumns count]) continue;
		SPERRelation *relation = [[SPERRelation alloc] init];
		relation.name = SPERString(rows[0][@"name"]);
		relation.fromTable = fromName;
		relation.fromColumns = fromColumns;
		relation.toTable = toName;
		relation.toColumns = toColumns;
		[relations addObject:relation];
		for (NSString *column in fromColumns) from.columns[[from indexOfColumn:column]].foreignKey = YES;
	}
	[relations sortUsingComparator:^NSComparisonResult(SPERRelation *a, SPERRelation *b) {
		NSComparisonResult result = [a.fromTable compare:b.fromTable];
		return result != NSOrderedSame ? result : [a.name compare:b.name];
	}];
	_relations = relations;
	return self;
}

- (SPERTable *)tableNamed:(NSString *)name
{
	return name ? _tablesByName[name] : nil;
}

@end

#pragma mark - Layout

/// A table's column: one past its parents' (the tables it references); a parent on the current path (a cycle) is ignored.
static NSUInteger SPERLayer(NSUInteger table, NSArray<NSIndexSet *> *parents, NSMutableDictionary<NSNumber *, NSNumber *> *layerOf, NSMutableSet<NSNumber *> *onPath)
{
	NSNumber *known = layerOf[@(table)];
	if (known) return [known unsignedIntegerValue];
	[onPath addObject:@(table)];
	NSUInteger value = 0;
	for (NSUInteger parent = [parents[table] firstIndex]; parent != NSNotFound; parent = [parents[table] indexGreaterThanIndex:parent]) {
		if ([onPath containsObject:@(parent)]) continue;
		value = MAX(value, SPERLayer(parent, parents, layerOf, onPath) + 1);
	}
	[onPath removeObject:@(table)];
	layerOf[@(table)] = @(value);
	return value;
}

@implementation SPERDiagramLayout

+ (NSDictionary<NSString *, NSValue *> *)framesForDiagram:(SPERDiagram *)diagram sizer:(SPERTableSizer)sizer
{
	NSArray<SPERTable *> *tables = diagram.tables;
	NSUInteger count = tables.count;
	if (!count) return @{};

	// Tables by their index in the diagram's (name) order: every choice below breaks ties by it
	NSMutableDictionary<NSString *, NSNumber *> *indexOf = [NSMutableDictionary dictionary];
	for (NSUInteger i = 0; i < count; i++) indexOf[tables[i].name] = @(i);
	NSMutableArray<NSMutableIndexSet *> *neighbours = [NSMutableArray array], *parents = [NSMutableArray array];
	for (NSUInteger i = 0; i < count; i++) {
		[neighbours addObject:[NSMutableIndexSet indexSet]];
		[parents addObject:[NSMutableIndexSet indexSet]];
	}
	for (SPERRelation *relation in diagram.relations) {
		NSUInteger from = [indexOf[relation.fromTable] unsignedIntegerValue], to = [indexOf[relation.toTable] unsignedIntegerValue];
		if (from == to) continue;
		[neighbours[from] addIndex:to];
		[neighbours[to] addIndex:from];
		[parents[from] addIndex:to];
	}
	NSMutableArray<NSValue *> *sizes = [NSMutableArray array];
	for (SPERTable *table in tables) [sizes addObject:[NSValue valueWithSize:sizer(table)]];

	// The groups of joined tables (breadth first, in name order)
	NSMutableArray<NSArray<NSNumber *> *> *groups = [NSMutableArray array];
	NSMutableIndexSet *seen = [NSMutableIndexSet indexSet];
	for (NSUInteger start = 0; start < count; start++) {
		if ([seen containsIndex:start]) continue;
		NSMutableArray<NSNumber *> *group = [NSMutableArray array];
		NSMutableArray<NSNumber *> *queue = [NSMutableArray arrayWithObject:@(start)];
		[seen addIndex:start];
		while (queue.count) {
			NSUInteger table = [queue[0] unsignedIntegerValue];
			[queue removeObjectAtIndex:0];
			[group addObject:@(table)];
			[neighbours[table] enumerateIndexesUsingBlock:^(NSUInteger other, BOOL *stop) {
				if ([seen containsIndex:other]) return;
				[seen addIndex:other];
				[queue addObject:@(other)];
			}];
		}
		[group sortUsingSelector:@selector(compare:)];
		[groups addObject:group];
	}
	[groups sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
		if (a.count != b.count) return a.count > b.count ? NSOrderedAscending : NSOrderedDescending;
		return [a[0] compare:b[0]];
	}];

	// Each group laid out on its own (origin 0, 0)
	NSMutableArray<NSDictionary<NSNumber *, NSValue *> *> *groupFrames = [NSMutableArray array];
	NSMutableArray<NSValue *> *groupSizes = [NSMutableArray array];
	CGFloat area = 0, widest = 0;
	for (NSArray<NSNumber *> *group in groups) {
		NSSize size = NSZeroSize;
		[groupFrames addObject:[self framesForGroup:group parents:parents neighbours:neighbours sizes:sizes size:&size]];
		[groupSizes addObject:[NSValue valueWithSize:size]];
		area += (size.width + SPERGroupGap) * (size.height + SPERGroupGap);
		widest = MAX(widest, size.width);
	}

	// Groups packed in rows, about as wide as the whole is tall
	CGFloat wrap = MAX(widest, sqrt(area) * 1.3);
	CGFloat x = 0, y = 0, rowHeight = 0;
	NSMutableDictionary<NSString *, NSValue *> *frames = [NSMutableDictionary dictionary];
	for (NSUInteger g = 0; g < groups.count; g++) {
		NSSize size = [groupSizes[g] sizeValue];
		if (x > 0 && x + size.width > wrap) {
			x = 0;
			y += rowHeight + SPERGroupGap;
			rowHeight = 0;
		}
		[groupFrames[g] enumerateKeysAndObjectsUsingBlock:^(NSNumber *table, NSValue *value, BOOL *stop) {
			NSRect frame = [value rectValue];
			frame.origin.x += SPERDiagramMargin + x;
			frame.origin.y += SPERDiagramMargin + y;
			frames[tables[[table unsignedIntegerValue]].name] = [NSValue valueWithRect:frame];
		}];
		x += size.width + SPERGroupGap;
		rowHeight = MAX(rowHeight, size.height);
	}
	return frames;
}

/// One group's tables in columns: a table's column is one past its parents' (the tables it references), a reference
/// back into the current path ignored (a cycle); each column ordered by its tables' neighbours in the column before
/// and after (a few sweeps), top aligned.
+ (NSDictionary<NSNumber *, NSValue *> *)framesForGroup:(NSArray<NSNumber *> *)group parents:(NSArray<NSIndexSet *> *)parents
											  neighbours:(NSArray<NSIndexSet *> *)neighbours sizes:(NSArray<NSValue *> *)sizes size:(NSSize *)outSize
{
	NSMutableDictionary<NSNumber *, NSNumber *> *layerOf = [NSMutableDictionary dictionary];
	NSMutableSet<NSNumber *> *onPath = [NSMutableSet set];
	NSUInteger layerCount = 0;
	for (NSNumber *table in group) layerCount = MAX(layerCount, SPERLayer([table unsignedIntegerValue], parents, layerOf, onPath) + 1);

	// A table referenced only from further right moves to the column just left of its nearest referencing table (its
	// lines then don't cross the columns between). Right to left, so a table's referencing tables have settled.
	NSArray<NSNumber *> *byLayer = [group sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
		NSComparisonResult result = [layerOf[b] compare:layerOf[a]];
		return result != NSOrderedSame ? result : [a compare:b];
	}];
	for (NSNumber *table in byLayer) {
		NSUInteger current = [layerOf[table] unsignedIntegerValue], nearest = NSNotFound;
		for (NSNumber *other in group) {
			if (![parents[[other unsignedIntegerValue]] containsIndex:[table unsignedIntegerValue]]) continue;
			NSUInteger layer = [layerOf[other] unsignedIntegerValue];
			if (layer > current) nearest = MIN(nearest, layer);
		}
		if (nearest != NSNotFound && nearest - 1 > current) layerOf[table] = @(nearest - 1);
	}

	NSMutableArray<NSMutableArray<NSNumber *> *> *layers = [NSMutableArray array];
	for (NSUInteger i = 0; i < layerCount; i++) [layers addObject:[NSMutableArray array]];
	for (NSNumber *table in group) [layers[[layerOf[table] unsignedIntegerValue]] addObject:table];

	// Fewer crossings: order each column by where its neighbours in the next column (towards the sweep's start) are
	void (^order)(NSUInteger, NSUInteger) = ^(NSUInteger target, NSUInteger reference) {
		NSMutableDictionary<NSNumber *, NSNumber *> *position = [NSMutableDictionary dictionary];
		NSArray<NSNumber *> *referenceTables = layers[reference];
		for (NSUInteger i = 0; i < referenceTables.count; i++) position[referenceTables[i]] = @(i);
		NSMutableDictionary<NSNumber *, NSNumber *> *key = [NSMutableDictionary dictionary];
		NSArray<NSNumber *> *targetTables = [layers[target] copy];
		for (NSUInteger i = 0; i < targetTables.count; i++) {
			NSNumber *table = targetTables[i];
			__block double sum = 0;
			__block NSUInteger n = 0;
			[neighbours[[table unsignedIntegerValue]] enumerateIndexesUsingBlock:^(NSUInteger other, BOOL *stop) {
				NSNumber *p = position[@(other)];
				if (p) { sum += [p doubleValue]; n++; }
			}];
			// No neighbour there: keep its place, scaled to the other column
			double place = referenceTables.count > 1 && targetTables.count > 1 ? (double)i * (referenceTables.count - 1) / (targetTables.count - 1) : i;
			key[table] = @(n ? sum / n : place);
		}
		[layers[target] sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
			NSComparisonResult result = [key[a] compare:key[b]];
			return result != NSOrderedSame ? result : [a compare:b];
		}];
	};
	for (NSUInteger sweep = 0; sweep < 4 && layerCount > 1; sweep++) {
		for (NSUInteger i = 1; i < layerCount; i++) order(i, i - 1);
		for (NSUInteger i = layerCount - 1; i > 0; i--) order(i - 1, i);
	}

	NSMutableDictionary<NSNumber *, NSValue *> *frames = [NSMutableDictionary dictionary];
	CGFloat x = 0, height = 0;
	for (NSArray<NSNumber *> *column in layers) {
		CGFloat y = 0, width = 0;
		for (NSNumber *table in column) {
			NSSize size = [sizes[[table unsignedIntegerValue]] sizeValue];
			frames[table] = [NSValue valueWithRect:NSMakeRect(x, y, size.width, size.height)];
			y += size.height + SPERRowGap;
			width = MAX(width, size.width);
		}
		height = MAX(height, y - SPERRowGap);
		x += width + SPERLayerGap;
	}
	*outSize = NSMakeSize(x - SPERLayerGap, height);
	return frames;
}

@end
