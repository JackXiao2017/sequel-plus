#import "SPSyncPayloads.h"

static NSString *const SPSyncMySQLPrefix = @"mysql:";
static NSString *const SPSyncPostgresPrefix = @"postgresql:";

static BOOL SPSyncIsPostgres(NSDictionary *favorite)
{
	id engine = favorite[@"engine"];
	return [engine isKindOfClass:[NSString class]] && [(NSString *)engine caseInsensitiveCompare:@"postgresql"] == NSOrderedSame;
}

static BOOL SPSyncIsGroup(NSDictionary *node)
{
	return [node[@"Children"] isKindOfClass:[NSArray class]];
}

static NSString *SPSyncString(id value)
{
	if ([value isKindOfClass:[NSString class]]) return value;
	if ([value respondsToSelector:@selector(stringValue)]) return [value stringValue];
	return @"";
}

@implementation SPSyncPayloads

+ (NSString *)localKeyForFavorite:(NSDictionary *)favorite
{
	if (SPSyncIsPostgres(favorite)) {
		NSString *uuid = favorite[@"postgresFavoriteID"];
		return ([uuid isKindOfClass:[NSString class]] && uuid.length) ? [SPSyncPostgresPrefix stringByAppendingString:uuid] : nil;
	}
	id ident = favorite[@"id"];
	if (![ident isKindOfClass:[NSNumber class]] && ![ident isKindOfClass:[NSString class]]) return nil;
	return [SPSyncMySQLPrefix stringByAppendingString:SPSyncString(ident)];
}

+ (NSDictionary *)favoritesByLocalKeyInSection:(NSDictionary *)section
{
	NSMutableDictionary *result = [NSMutableDictionary dictionary];
	for (NSDictionary *node in section[@"Children"]) {
		if (![node isKindOfClass:[NSDictionary class]]) continue;
		if (SPSyncIsGroup(node)) {
			[result addEntriesFromDictionary:[self favoritesByLocalKeyInSection:node]];
		} else {
			NSString *key = [self localKeyForFavorite:node];
			if (key) result[key] = node;
		}
	}
	return result;
}

+ (NSDictionary *)fieldsFromFavorite:(NSDictionary *)favorite
{
	NSMutableDictionary *fields = [favorite mutableCopy];
	[fields removeObjectForKey:@"id"];
	[fields removeObjectForKey:@"postgresFavoriteID"];
	return fields;
}

+ (NSNumber *)newMySQLFavoriteID
{
	return [NSNumber numberWithInteger:[[NSString stringWithFormat:@"%f", [[NSDate date] timeIntervalSince1970]] hash]];
}

+ (NSDictionary *)favoriteFromFields:(NSDictionary *)fields itemID:(NSString *)itemID existingLocalKey:(NSString *)existingLocalKey
{
	NSMutableDictionary *favorite = [fields mutableCopy];
	if (SPSyncIsPostgres(fields)) {
		[favorite removeObjectForKey:@"id"];
		NSString *uuid = itemID;
		if ([existingLocalKey hasPrefix:SPSyncPostgresPrefix] && existingLocalKey.length > SPSyncPostgresPrefix.length) {
			uuid = [existingLocalKey substringFromIndex:SPSyncPostgresPrefix.length];
		}
		favorite[@"postgresFavoriteID"] = uuid;
	} else {
		[favorite removeObjectForKey:@"postgresFavoriteID"];
		NSNumber *ident = nil;
		if ([existingLocalKey hasPrefix:SPSyncMySQLPrefix]) {
			NSString *raw = [existingLocalKey substringFromIndex:SPSyncMySQLPrefix.length];
			if (raw.length) ident = @(raw.longLongValue);
		}
		favorite[@"id"] = ident ?: [self newMySQLFavoriteID];
	}
	return favorite;
}

+ (NSArray *)layoutTreeFromSection:(NSDictionary *)section itemIDForLocalKey:(NSDictionary *)itemIDForLocalKey
{
	NSMutableArray *tree = [NSMutableArray array];
	for (NSDictionary *node in section[@"Children"]) {
		if (![node isKindOfClass:[NSDictionary class]]) continue;
		if (SPSyncIsGroup(node)) {
			[tree addObject:@{
				@"name": SPSyncString(node[@"Name"]),
				@"expanded": @([node[@"IsExpanded"] boolValue]),
				@"children": [self layoutTreeFromSection:node itemIDForLocalKey:itemIDForLocalKey],
			}];
		} else {
			NSString *key = [self localKeyForFavorite:node];
			NSString *itemID = key ? itemIDForLocalKey[key] : nil;
			if (itemID) [tree addObject:@{@"connection": itemID}];
		}
	}
	return tree;
}

+ (NSArray *)sectionChildrenFromTree:(NSArray *)tree favorites:(NSDictionary *)favoritesByItemID used:(NSMutableSet *)used
{
	NSMutableArray *children = [NSMutableArray array];
	for (NSDictionary *node in tree) {
		if (![node isKindOfClass:[NSDictionary class]]) continue;
		NSString *connection = node[@"connection"];
		if ([connection isKindOfClass:[NSString class]]) {
			NSDictionary *favorite = favoritesByItemID[connection];
			if (favorite && ![used containsObject:connection]) {
				[used addObject:connection];
				[children addObject:favorite];
			}
		} else if ([node[@"children"] isKindOfClass:[NSArray class]] || node[@"name"]) {
			NSArray *sub = [node[@"children"] isKindOfClass:[NSArray class]] ? node[@"children"] : @[];
			[children addObject:@{
				@"Name": SPSyncString(node[@"name"]),
				@"IsExpanded": @([node[@"expanded"] boolValue]),
				@"Children": [self sectionChildrenFromTree:sub favorites:favoritesByItemID used:used],
			}];
		}
	}
	return children;
}

+ (NSDictionary *)sectionFromLayoutTree:(NSArray *)tree favoritesByItemID:(NSDictionary *)favoritesByItemID previousSection:(NSDictionary *)previousSection
{
	NSMutableSet *used = [NSMutableSet set];
	NSMutableArray *children = [[self sectionChildrenFromTree:tree favorites:favoritesByItemID used:used] mutableCopy];
	for (NSString *itemID in [favoritesByItemID.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		if (![used containsObject:itemID]) [children addObject:favoritesByItemID[itemID]];
	}
	NSMutableDictionary *section = previousSection ? [previousSection mutableCopy] : [NSMutableDictionary dictionary];
	if (!section[@"Name"]) section[@"Name"] = @"Favorites";
	if (!section[@"IsExpanded"]) section[@"IsExpanded"] = @YES;
	section[@"Children"] = children;
	return section;
}

+ (NSString *)matchSignatureForFields:(NSDictionary *)fields
{
	NSString *engine = SPSyncString(fields[@"engine"]);
	if (!engine.length) engine = @"mysql";
	NSArray *parts = @[engine, SPSyncString(fields[@"host"]), SPSyncString(fields[@"port"]), SPSyncString(fields[@"user"]),
					   SPSyncString(fields[@"sshHost"]), SPSyncString(fields[@"name"])];
	return [[parts componentsJoinedByString:@"|"] lowercaseString];
}

+ (void)collectExpandedPathsInTree:(NSArray *)tree prefix:(NSString *)prefix into:(NSMutableArray *)paths
{
	for (NSDictionary *node in tree) {
		if (![node isKindOfClass:[NSDictionary class]] || node[@"connection"]) continue;
		NSString *path = prefix ? [NSString stringWithFormat:@"%@/%@", prefix, SPSyncString(node[@"name"])] : SPSyncString(node[@"name"]);
		if ([node[@"expanded"] respondsToSelector:@selector(boolValue)] && [node[@"expanded"] boolValue]) [paths addObject:path];
		if ([node[@"children"] isKindOfClass:[NSArray class]]) [self collectExpandedPathsInTree:node[@"children"] prefix:path into:paths];
	}
}

+ (NSArray<NSString *> *)expandedFolderPathsInTree:(NSArray *)tree
{
	NSMutableArray *paths = [NSMutableArray array];
	[self collectExpandedPathsInTree:tree prefix:nil into:paths];
	return paths;
}

+ (NSArray *)layoutTree:(NSArray *)tree prefix:(NSString *)prefix expanded:(NSSet *)expanded
{
	NSMutableArray *out = [NSMutableArray arrayWithCapacity:tree.count];
	for (id node in tree) {
		if (![node isKindOfClass:[NSDictionary class]] || node[@"connection"]) { [out addObject:node]; continue; }
		NSString *path = prefix ? [NSString stringWithFormat:@"%@/%@", prefix, SPSyncString(node[@"name"])] : SPSyncString(node[@"name"]);
		NSMutableDictionary *folder = [node mutableCopy];
		if (!folder[@"expanded"]) folder[@"expanded"] = @([expanded containsObject:path]);
		if ([folder[@"children"] isKindOfClass:[NSArray class]]) folder[@"children"] = [self layoutTree:folder[@"children"] prefix:path expanded:expanded];
		[out addObject:folder];
	}
	return out;
}

+ (NSArray *)layoutTree:(NSArray *)tree withExpandedFolderPaths:(NSArray *)expandedPaths
{
	NSMutableSet *expanded = [NSMutableSet set];
	if ([expandedPaths isKindOfClass:[NSArray class]]) for (id p in expandedPaths) if ([p isKindOfClass:[NSString class]]) [expanded addObject:p];
	return [self layoutTree:tree prefix:nil expanded:expanded];
}

@end
