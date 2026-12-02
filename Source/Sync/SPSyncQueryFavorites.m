//
//  SPSyncQueryFavorites.m
//  Sequel Plus
//

#import "SPSyncQueryFavorites.h"
#import "SPSyncMerge.h"
#import "SPSyncState.h"

NSString * const SPSyncQueryFavoriteEngineMySQL = @"mysql";
NSString * const SPSyncQueryFavoriteEnginePostgreSQL = @"postgresql";

static NSString *SPQFString(id value) { return [value isKindOfClass:[NSString class]] ? value : nil; }

static double SPQFOrder(NSDictionary *payload)
{
	id v = payload[@"order"];
	return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : 0;
}

static long long SPQFEditedAt(NSDictionary *payload)
{
	id v = payload[@"editedAt"];
	return [v isKindOfClass:[NSNumber class]] ? [v longLongValue] : 0;
}

/// The merged fields of a favorite: name, query, position.
static NSDictionary *SPQFFields(NSDictionary *payload)
{
	return @{@"name": SPQFString(payload[@"name"]) ?: @"", @"query": SPQFString(payload[@"query"]) ?: @"", @"order": @(SPQFOrder(payload))};
}

static BOOL SPQFSameFavorite(NSDictionary *a, NSDictionary *b)
{
	return [SPQFString(a[@"name"]) isEqualToString:SPQFString(b[@"name"]) ?: @""] && [SPQFString(a[@"query"]) isEqualToString:SPQFString(b[@"query"]) ?: @""];
}

/// One favorite as this round decided it.
@interface SPQFRecord : NSObject
@property (nonatomic, copy) NSString *itemID;
@property (nonatomic, copy) NSDictionary *fields;        // name, query, position (before renumbering)
@property (nonatomic) long long editedAt;
@property (nonatomic, copy, nullable) NSDictionary *localEntry; // the list's dictionary (its other keys are kept)
@end
@implementation SPQFRecord
@end

@implementation SPSyncQueryFavoritesPlan

- (instancetype)init
{
	if ((self = [super init])) {
		_pushes = [NSMutableDictionary dictionary];
		_merged = [NSMutableDictionary dictionary];
		_drops = [NSMutableSet set];
	}
	return self;
}

@end

@implementation SPSyncQueryFavorites
{
	id<SPSyncLocalStore> _store;
	SPSyncBackups *_backups;
}

+ (BOOL)storeSyncsQueryFavorites:(id<SPSyncLocalStore>)store
{
	return [store respondsToSelector:@selector(queryFavoritesForEngine:)] && [store respondsToSelector:@selector(applyQueryFavorites:forEngine:ifUnchangedSince:)];
}

- (instancetype)initWithStore:(id<SPSyncLocalStore>)store backups:(SPSyncBackups *)backups
{
	if ((self = [super init])) {
		_store = store;
		_backups = backups;
	}
	return self;
}

- (SPSyncQueryFavoritesPlan *)planWithOn:(BOOL)on
                              accountOff:(BOOL)accountOff
                          remotePayloads:(NSDictionary<NSString *, NSDictionary *> *)remotePayloads
                              deletedIDs:(NSSet<NSString *> *)deletedIDs
                               frozenIDs:(NSSet<NSString *> *)frozenIDs
                                knownIDs:(NSSet<NSString *> *)knownIDs
                                   bases:(NSDictionary<NSString *, NSDictionary *> *)bases
                                takenIDs:(NSSet<NSString *> *)takenIDs
                                     now:(long long)now
{
	SPSyncQueryFavoritesPlan *plan = [[SPSyncQueryFavoritesPlan alloc] init];
	NSMutableSet *allIDs = [knownIDs mutableCopy];
	[allIDs addObjectsFromArray:remotePayloads.allKeys];
	[allIDs addObjectsFromArray:deletedIDs.allObjects];
	NSArray<NSString *> *sortedIDs = [allIDs.allObjects sortedArrayUsingSelector:@selector(compare:)];

	if (!on) { // switched off: the items go, every device keeps its favorites
		for (NSString *itemID in sortedIDs) {
			if (remotePayloads[itemID]) plan.pushes[itemID] = [NSNull null];
			else if (![frozenIDs containsObject:itemID]) [plan.drops addObject:itemID];
		}
		return plan;
	}

	NSMutableSet *taken = [takenIDs mutableCopy];
	[taken addObjectsFromArray:allIDs.allObjects];
	NSMutableSet *handled = [NSMutableSet setWithSet:frozenIDs];
	for (NSString *engine in @[SPSyncQueryFavoriteEngineMySQL, SPSyncQueryFavoriteEnginePostgreSQL]) {
		NSMutableArray<NSString *> *ids = [NSMutableArray array];
		for (NSString *itemID in sortedIDs) {
			if ([frozenIDs containsObject:itemID]) continue;
			NSDictionary *payload = remotePayloads[itemID] ?: bases[itemID];
			if ([SPQFString(payload[@"engine"]) isEqualToString:engine]) [ids addObject:itemID];
		}
		[handled addObjectsFromArray:ids];
		NSArray *read = [_store queryFavoritesForEngine:engine];
		if (![read isKindOfClass:[NSArray class]]) { // can't be read now: its items stay as they are
			for (NSString *itemID in ids) if (remotePayloads[itemID]) plan.merged[itemID] = remotePayloads[itemID];
			continue;
		}
		[self planEngine:engine read:read ids:ids remotePayloads:remotePayloads bases:bases accountOff:accountOff taken:taken now:now into:plan];
	}

	// Items of an engine this version doesn't know: kept as they are.
	for (NSString *itemID in sortedIDs) {
		if ([handled containsObject:itemID]) continue;
		if (remotePayloads[itemID]) plan.merged[itemID] = remotePayloads[itemID];
		else [plan.drops addObject:itemID];
	}
	return plan;
}

- (void)planEngine:(NSString *)engine read:(NSArray *)read ids:(NSArray<NSString *> *)ids
    remotePayloads:(NSDictionary<NSString *, NSDictionary *> *)remotePayloads bases:(NSDictionary<NSString *, NSDictionary *> *)bases
        accountOff:(BOOL)accountOff taken:(NSMutableSet *)taken now:(long long)now into:(SPSyncQueryFavoritesPlan *)plan
{
	// The list's favorites (others, e.g. not dictionaries, are kept at the end, never synced)
	NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
	NSMutableArray *others = [NSMutableArray array];
	for (id entry in read) {
		if ([entry isKindOfClass:[NSDictionary class]] && SPQFString(entry[@"name"]) && SPQFString(entry[@"query"])) [entries addObject:entry];
		else [others addObject:entry];
	}

	// Which item each favorite is
	NSMutableArray<NSString *> *baseIDs = [NSMutableArray array], *newRemoteIDs = [NSMutableArray array];
	for (NSString *itemID in ids) {
		if (bases[itemID]) [baseIDs addObject:itemID];
		else if (remotePayloads[itemID]) [newRemoteIDs addObject:itemID];
	}
	NSMutableDictionary<NSNumber *, NSString *> *idAtIndex = [NSMutableDictionary dictionary];
	NSMutableSet *used = [NSMutableSet set];
	BOOL (^sameName)(NSDictionary *, NSDictionary *) = ^BOOL(NSDictionary *a, NSDictionary *b) { return [SPQFString(a[@"name"]) isEqualToString:SPQFString(b[@"name"]) ?: @""]; };
	BOOL (^sameQuery)(NSDictionary *, NSDictionary *) = ^BOOL(NSDictionary *a, NSDictionary *b) { return [SPQFString(a[@"query"]) isEqualToString:SPQFString(b[@"query"]) ?: @""]; };
	void (^match)(NSArray<NSString *> *, NSDictionary<NSString *, NSDictionary *> *, BOOL (^)(NSDictionary *, NSDictionary *)) =
		^(NSArray<NSString *> *candidates, NSDictionary<NSString *, NSDictionary *> *payloads, BOOL (^same)(NSDictionary *, NSDictionary *)) {
			for (NSUInteger i = 0; i < entries.count; i++) {
				if (idAtIndex[@(i)]) continue;
				for (NSString *itemID in candidates) {
					if ([used containsObject:itemID] || !same(entries[i], payloads[itemID])) continue;
					idAtIndex[@(i)] = itemID;
					[used addObject:itemID];
					break;
				}
			}
		};
	match(baseIDs, bases, ^BOOL(NSDictionary *a, NSDictionary *b) { return SPQFSameFavorite(a, b); });
	match(baseIDs, bases, sameName);   // its query was edited
	match(baseIDs, bases, sameQuery);  // renamed
	match(newRemoteIDs, remotePayloads, ^BOOL(NSDictionary *a, NSDictionary *b) { return SPQFSameFavorite(a, b); }); // the same favorite added on both
	NSMutableDictionary<NSString *, NSNumber *> *indexOfID = [NSMutableDictionary dictionary];
	for (NSNumber *i in idAtIndex) indexOfID[idAtIndex[i]] = i;

	NSMutableArray<SPQFRecord *> *records = [NSMutableArray array];
	NSMutableDictionary<NSString *, id> *pushes = [NSMutableDictionary dictionary];
	NSMutableSet *drops = [NSMutableSet set];
	NSMutableArray<NSArray<NSString *> *> *lostQueries = [NSMutableArray array]; // [query, item id]
	SPQFRecord *(^record)(NSString *, NSDictionary *, long long, NSNumber *) = ^SPQFRecord *(NSString *itemID, NSDictionary *fields, long long editedAt, NSNumber *index) {
		SPQFRecord *r = [[SPQFRecord alloc] init];
		r.itemID = itemID; r.fields = fields; r.editedAt = editedAt;
		r.localEntry = index ? entries[index.unsignedIntegerValue] : nil;
		[records addObject:r];
		return r;
	};

	for (NSString *itemID in ids) {
		NSDictionary *base = bases[itemID], *remote = remotePayloads[itemID];
		NSNumber *index = indexOfID[itemID];
		NSDictionary *local = index ? @{@"name": entries[index.unsignedIntegerValue][@"name"], @"query": entries[index.unsignedIntegerValue][@"query"], @"order": @(index.doubleValue)} : nil;
		if (!base) {
			if (local) record(itemID, local, SPQFEditedAt(remote) ?: now, index);    // joined: this Mac's place in the list
			else if (remote) record(itemID, SPQFFields(remote), SPQFEditedAt(remote), nil); // new in the account
			else [drops addObject:itemID];
			continue;
		}
		NSDictionary *baseFields = SPQFFields(base);
		BOOL remoteGone = remote == nil;
		if (remoteGone && accountOff) remote = base; // gone because the account switched them off: not a removal
		BOOL remoteChanged = remote && ![SPQFFields(remote) isEqual:baseFields];
		BOOL localChanged = local && ![local isEqual:baseFields];
		if (!local) { // removed here
			// A name or query edit beats a removal; a move doesn't (removing a favorite moves the ones below it)
			if (remote && !SPQFSameFavorite(remote, base)) record(itemID, SPQFFields(remote), SPQFEditedAt(remote), nil);
			else if (!remoteGone) pushes[itemID] = [NSNull null];
			else [drops addObject:itemID];
			continue;
		}
		if (!remote) { // removed in the account
			if (!SPQFSameFavorite(local, base)) record(itemID, local, now, index); // edited, not just moved: kept
			else [drops addObject:itemID];
			continue;
		}
		NSDictionary *remoteFields = SPQFFields(remote);
		NSDictionary *times = @{@"name": @(now), @"query": @(now), @"order": @(now)};
		NSDictionary *remoteTimes = @{@"name": @(SPQFEditedAt(remote)), @"query": @(SPQFEditedAt(remote)), @"order": @(SPQFEditedAt(remote))};
		NSDictionary *merged = [SPSyncMerge mergeFieldsWithBase:baseFields local:local localTimes:times remote:remoteFields remoteTimes:remoteTimes mergedTimes:NULL];
		BOOL queryEditedOnBoth = ![local[@"query"] isEqual:baseFields[@"query"]] && ![remoteFields[@"query"] isEqual:baseFields[@"query"]];
		if (queryEditedOnBoth && ![local[@"query"] isEqual:remoteFields[@"query"]]) {
			[lostQueries addObject:@[[merged[@"query"] isEqual:local[@"query"]] ? remoteFields[@"query"] : local[@"query"], itemID]];
		}
		long long editedAt = (localChanged && ![merged isEqual:remoteFields]) ? now : SPQFEditedAt(remote);
		record(itemID, merged, editedAt, index); // an item gone because the account switched them off is made again
	}
	for (NSUInteger i = 0; i < entries.count; i++) { // new here
		if (idAtIndex[@(i)]) continue;
		NSString *itemID;
		do { itemID = [[[NSUUID UUID] UUIDString] lowercaseString]; } while ([taken containsObject:itemID]);
		[taken addObject:itemID];
		record(itemID, @{@"name": entries[i][@"name"], @"query": entries[i][@"query"], @"order": @((double)i)}, now, @(i));
	}

	// The merged order; positions are renumbered 0…n-1.
	[records sortUsingComparator:^NSComparisonResult(SPQFRecord *a, SPQFRecord *b) {
		double pa = [a.fields[@"order"] doubleValue], pb = [b.fields[@"order"] doubleValue];
		if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
		return [a.itemID compare:b.itemID];
	}];
	NSMutableArray *list = [NSMutableArray array];
	NSMutableDictionary<NSString *, NSDictionary *> *merged = [NSMutableDictionary dictionary];
	[records enumerateObjectsUsingBlock:^(SPQFRecord *r, NSUInteger position, BOOL *stop) {
		NSDictionary *remote = remotePayloads[r.itemID];
		NSMutableDictionary *payload = remote ? [remote mutableCopy] : [NSMutableDictionary dictionary];
		payload[@"schema"] = @1;
		payload[@"engine"] = engine;
		payload[@"name"] = r.fields[@"name"];
		payload[@"query"] = r.fields[@"query"];
		payload[@"order"] = @(position);
		payload[@"editedAt"] = @(r.editedAt ?: now);
		if (remote && SPQFSameFavorite(remote, payload) && [remote[@"order"] isEqual:payload[@"order"]]) payload[@"editedAt"] = remote[@"editedAt"] ?: payload[@"editedAt"];
		merged[r.itemID] = payload;
		if (!remote || ![payload isEqual:remote]) pushes[r.itemID] = payload;
		else [pushes removeObjectForKey:r.itemID];
		NSMutableDictionary *entry = r.localEntry ? [r.localEntry mutableCopy] : [NSMutableDictionary dictionary];
		entry[@"name"] = r.fields[@"name"];
		entry[@"query"] = r.fields[@"query"];
		[list addObject:r.localEntry && [r.localEntry isEqual:entry] ? r.localEntry : [entry copy]];
	}];
	[list addObjectsFromArray:others];

	// The queries an edit on both sides replaced (here or in the account) are kept in Backups first; nothing changes
	// for this list if one can't be.
	for (NSArray<NSString *> *lost in lostQueries) {
		if ([_backups backupText:lost[0] name:lost[1]]) continue;
		NSLog(@"Sync: a query favorite couldn't be backed up; the %@ list is left as it is until the next sync.", engine);
		for (NSString *itemID in ids) if (remotePayloads[itemID]) plan.merged[itemID] = remotePayloads[itemID];
		return;
	}
	if (![list isEqualToArray:read]) {
		if (![_store applyQueryFavorites:list forEngine:engine ifUnchangedSince:read]) { // changed meanwhile: next round or pass
			for (NSString *itemID in ids) if (remotePayloads[itemID]) plan.merged[itemID] = remotePayloads[itemID];
			return;
		}
	}
	[plan.merged addEntriesFromDictionary:merged];
	[plan.drops unionSet:drops];
	[plan.pushes addEntriesFromDictionary:pushes];
}

@end
