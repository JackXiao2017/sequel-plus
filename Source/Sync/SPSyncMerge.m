//
//  SPSyncMerge.m
//  Sequel Plus
//

#import "SPSyncMerge.h"

static BOOL SPSyncSame(id a, id b)
{
	if (a == b) return YES;
	if (!a || !b) return NO;
	return [a isEqual:b];
}

static long long SPSyncTime(NSDictionary *times, NSString *key)
{
	id v = times[key];
	return [v isKindOfClass:[NSNumber class]] ? [v longLongValue] : 0;
}

static BOOL SPSyncIsConnection(NSDictionary *node) { return node[@"connection"] != nil; }

static void SPSyncCollectIDs(NSArray *tree, NSMutableSet *ids)
{
	for (NSDictionary *n in tree) {
		if (![n isKindOfClass:[NSDictionary class]]) continue;
		if (SPSyncIsConnection(n)) [ids addObject:n[@"connection"]];
		else SPSyncCollectIDs(n[@"children"], ids);
	}
}

static void SPSyncCollectFolderPaths(NSArray *tree, NSArray *prefix, NSMutableSet *paths)
{
	for (NSDictionary *n in tree) {
		if (![n isKindOfClass:[NSDictionary class]] || SPSyncIsConnection(n)) continue;
		NSArray *p = [prefix arrayByAddingObject:(n[@"name"] ?: @"")];
		[paths addObject:p];
		SPSyncCollectFolderPaths(n[@"children"], p, paths);
	}
}

/// Pairs (connection id, parent folder path) for every connection of the tree.
static void SPSyncCollectParents(NSArray *tree, NSArray *prefix, NSMutableArray *out)
{
	for (NSDictionary *n in tree) {
		if (![n isKindOfClass:[NSDictionary class]]) continue;
		if (SPSyncIsConnection(n)) [out addObject:@[n[@"connection"], prefix]];
		else SPSyncCollectParents(n[@"children"], [prefix arrayByAddingObject:(n[@"name"] ?: @"")], out);
	}
}

static NSMutableArray *SPSyncDeepMutable(NSArray *tree)
{
	NSMutableArray *out = [NSMutableArray array];
	for (NSDictionary *n in tree) {
		if (![n isKindOfClass:[NSDictionary class]]) continue;
		NSMutableDictionary *m = [n mutableCopy];
		if (!SPSyncIsConnection(n)) m[@"children"] = SPSyncDeepMutable(n[@"children"] ?: @[]);
		[out addObject:m];
	}
	return out;
}

/// The children array for a folder path (created when missing); an empty path is the root.
static NSMutableArray *SPSyncChildrenAtPath(NSMutableArray *root, NSArray *path)
{
	NSMutableArray *level = root;
	for (NSString *name in path) {
		NSMutableDictionary *found = nil;
		for (NSMutableDictionary *n in level) {
			if (!SPSyncIsConnection(n) && [(n[@"name"] ?: @"") isEqual:name]) { found = n; break; }
		}
		if (!found) {
			found = [@{@"name": name, @"expanded": @YES, @"children": [NSMutableArray array]} mutableCopy];
			[level addObject:found];
		}
		level = found[@"children"];
	}
	return level;
}

// Removes connections whose id is in drop (or, with keep != nil, not in keep); removes folders in emptyCandidates
// (by path) that end up empty.
static void SPSyncPrune(NSMutableArray *level, NSArray *prefix, NSSet *dropIDs, NSSet *keepIDs, NSSet *dropFolderPaths)
{
	for (NSInteger i = (NSInteger)level.count - 1; i >= 0; i--) {
		NSMutableDictionary *n = level[i];
		if (SPSyncIsConnection(n)) {
			id cid = n[@"connection"];
			if ([dropIDs containsObject:cid] || (keepIDs && ![keepIDs containsObject:cid])) [level removeObjectAtIndex:i];
		} else {
			NSArray *p = [prefix arrayByAddingObject:(n[@"name"] ?: @"")];
			SPSyncPrune(n[@"children"], p, dropIDs, keepIDs, dropFolderPaths);
			if ([(NSArray *)n[@"children"] count] == 0 && [dropFolderPaths containsObject:p]) [level removeObjectAtIndex:i];
		}
	}
}

@implementation SPSyncMerge

+ (NSDictionary *)mergeFieldsWithBase:(NSDictionary *)base
                                local:(NSDictionary *)local localTimes:(NSDictionary *)localTimes
                               remote:(NSDictionary *)remote remoteTimes:(NSDictionary *)remoteTimes
                          mergedTimes:(NSDictionary **)mergedTimes
{
	NSMutableSet *keys = [NSMutableSet setWithArray:local.allKeys];
	[keys addObjectsFromArray:remote.allKeys];
	[keys addObjectsFromArray:base.allKeys];

	NSMutableDictionary *result = [NSMutableDictionary dictionary];
	NSMutableDictionary *times = [NSMutableDictionary dictionary];

	for (NSString *key in keys) {
		id b = base[key], l = local[key], r = remote[key];
		long long lt = SPSyncTime(localTimes, key), rt = SPSyncTime(remoteTimes, key);
		id value;
		long long time;

		BOOL localChanged = !SPSyncSame(b, l), remoteChanged = !SPSyncSame(b, r);
		if (SPSyncSame(l, r)) {
			value = r; time = MAX(lt, rt);
		} else if (localChanged && !remoteChanged) {
			value = l; time = lt;
		} else if (remoteChanged && !localChanged) {
			value = r; time = rt;
		} else if (lt > rt) {
			value = l; time = lt;
		} else {
			value = r; time = rt;
		}
		if (value) result[key] = value;
		times[key] = @(time);
	}
	if (mergedTimes) *mergedTimes = times;
	return result;
}

+ (NSArray *)mergeLayoutWithBase:(NSArray *)base local:(NSArray *)local remote:(NSArray *)remote liveItemIDs:(NSSet *)liveItemIDs
{
	NSArray *baseTree = base ?: @[];
	NSMutableArray *tree;

	if ([local isEqual:baseTree]) {
		tree = SPSyncDeepMutable(remote);
	} else if ([remote isEqual:baseTree] || [local isEqual:remote]) {
		tree = SPSyncDeepMutable(local);
	} else {
		tree = SPSyncDeepMutable(remote);

		NSMutableSet *baseIDs = [NSMutableSet set], *localIDs = [NSMutableSet set], *remoteIDs = [NSMutableSet set];
		SPSyncCollectIDs(baseTree, baseIDs);
		SPSyncCollectIDs(local, localIDs);
		SPSyncCollectIDs(remote, remoteIDs);

		// Local-only additions go to the end of their local parent folder.
		NSMutableArray *localParents = [NSMutableArray array];
		SPSyncCollectParents(local, @[], localParents);
		for (NSArray *pair in localParents) {
			id cid = pair[0];
			if ([baseIDs containsObject:cid] || [remoteIDs containsObject:cid]) continue;
			[SPSyncChildrenAtPath(tree, pair[1]) addObject:[@{@"connection": cid} mutableCopy]];
		}

		// Connections and folders the local side removed since base.
		NSMutableSet *removedIDs = [baseIDs mutableCopy];
		[removedIDs minusSet:localIDs];
		NSMutableSet *basePaths = [NSMutableSet set], *localPaths = [NSMutableSet set];
		SPSyncCollectFolderPaths(baseTree, @[], basePaths);
		SPSyncCollectFolderPaths(local, @[], localPaths);
		[basePaths minusSet:localPaths];
		SPSyncPrune(tree, @[], removedIDs, nil, basePaths);
	}

	// Dead ids out, live ids that are missing in.
	SPSyncPrune(tree, @[], [NSSet set], liveItemIDs, [NSSet set]);
	NSMutableSet *present = [NSMutableSet set];
	SPSyncCollectIDs(tree, present);
	NSArray *missing = [[liveItemIDs allObjects] sortedArrayUsingSelector:@selector(compare:)];
	for (NSString *cid in missing) {
		if (![present containsObject:cid]) [tree addObject:[@{@"connection": cid} mutableCopy]];
	}
	return tree;
}

+ (BOOL)scriptWinnerLocal:(NSString *)local localEditedAt:(long long)localEditedAt
                   remote:(NSString *)remote remoteEditedAt:(long long)remoteEditedAt
{
	return localEditedAt > remoteEditedAt;
}

@end
