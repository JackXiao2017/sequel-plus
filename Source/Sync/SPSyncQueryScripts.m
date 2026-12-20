//
//  SPSyncQueryScripts.m
//  Sequel Plus
//
//  Per favorite with a script key S and connection item C, one round:
//  - the item: the smallest live id among the items for C (two devices may each have created one before seeing the
//    other's; every device picks the same one and deletes the rest), else the item S was mapped to.
//  - base: the text last agreed for S. Remote side: the latest-edited text among the items for C that differ from the
//    base (none: unchanged; the mapped item deleted: emptied). Local side: the script file (editedAt = its mtime).
//  - one side changed: it wins. Both: equal texts converge; an edit beats an emptied script or a deleted item; else the
//    later edit wins (SPSyncMerge scriptWinnerLocal:…). Text that is lost here is backed up first (name = item id).
//  - an empty result deletes the items; otherwise the item carries {connection C, text, editedAt}.
//

#import "SPSyncQueryScripts.h"
#import "SPSyncMerge.h"
#import "SPSyncState.h"
#import "SPConstants.h"

static NSString *SPSyncScriptText(NSDictionary *payload)
{
	id text = payload[@"text"];
	return ([text isKindOfClass:[NSString class]] && [text length]) ? text : nil;
}

static long long SPSyncScriptEditedAt(NSDictionary *payload)
{
	id t = payload[@"editedAt"];
	return [t isKindOfClass:[NSNumber class]] ? [t longLongValue] : 0;
}

static BOOL SPSyncSameText(NSString *a, NSString *b) { return a == b || (a && b && [a isEqualToString:b]); }

@implementation SPSyncQueryScriptsPlan

- (instancetype)init
{
	if ((self = [super init])) {
		_pushes = [NSMutableDictionary dictionary];
		_merged = [NSMutableDictionary dictionary];
		_drops = [NSMutableSet set];
		_itemIDByScriptKey = [NSMutableDictionary dictionary];
	}
	return self;
}

@end

@implementation SPSyncQueryScripts
{
	id<SPSyncLocalStore> _store;
	SPSyncBackups *_backups;
}

+ (BOOL)storeSyncsScripts:(id<SPSyncLocalStore>)store
{
	return [store respondsToSelector:@selector(scriptForKey:)] && [store respondsToSelector:@selector(setScript:forKey:)]
		&& [store respondsToSelector:@selector(scriptKeyForLocalKey:)];
}

- (instancetype)initWithStore:(id<SPSyncLocalStore>)store backups:(SPSyncBackups *)backups
{
	if ((self = [super init])) {
		_store = store;
		_backups = backups;
	}
	return self;
}

- (NSString *)localScriptForKey:(NSString *)key
{
	NSString *script = [_store scriptForKey:key];
	return ([script isKindOfClass:[NSString class]] && script.length) ? script : nil;
}

- (SPSyncQueryScriptsPlan *)planWithScriptsOn:(BOOL)scriptsOn
                            accountScriptsOff:(BOOL)accountScriptsOff
                       connectionIDByLocalKey:(NSDictionary<NSString *, NSString *> *)connectionIDByLocalKey
                            liveConnectionIDs:(NSSet<NSString *> *)liveConnectionIDs
                               remotePayloads:(NSDictionary<NSString *, NSDictionary *> *)remotePayloads
                                   deletedIDs:(NSSet<NSString *> *)deletedIDs
                                    frozenIDs:(NSSet<NSString *> *)frozenIDs
                                     knownIDs:(NSSet<NSString *> *)knownIDs
                                        bases:(NSDictionary<NSString *, NSDictionary *> *)bases
                            itemIDByScriptKey:(NSDictionary<NSString *, NSString *> *)itemIDByScriptKey
                                     takenIDs:(NSSet<NSString *> *)takenIDs
                                          now:(long long)now
{
	SPSyncQueryScriptsPlan *plan = [[SPSyncQueryScriptsPlan alloc] init];
	NSMutableSet *allIDs = [knownIDs mutableCopy];
	[allIDs addObjectsFromArray:remotePayloads.allKeys];
	[allIDs addObjectsFromArray:deletedIDs.allObjects];

	if (!scriptsOn) { // the account turned scripts off: the items go, every device keeps its files
		for (NSString *itemID in [allIDs.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
			if (remotePayloads[itemID]) plan.pushes[itemID] = [NSNull null];
			else if (![frozenIDs containsObject:itemID]) [plan.drops addObject:itemID];
		}
		return plan;
	}

	NSMutableDictionary<NSString *, NSMutableArray *> *liveByConnection = [NSMutableDictionary dictionary];
	for (NSString *itemID in [remotePayloads.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		NSString *connection = remotePayloads[itemID][@"connection"];
		if (![connection isKindOfClass:[NSString class]]) continue;
		if (!liveByConnection[connection]) liveByConnection[connection] = [NSMutableArray array];
		[liveByConnection[connection] addObject:itemID];
	}
	NSMutableSet *handled = [NSMutableSet set], *taken = [takenIDs mutableCopy];
	[taken addObjectsFromArray:allIDs.allObjects];

	for (NSString *localKey in [connectionIDByLocalKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		NSString *connection = connectionIDByLocalKey[localKey];
		NSString *scriptKey = [_store scriptKeyForLocalKey:localKey];
		if (!scriptKey.length) continue;
		NSString *mapped = itemIDByScriptKey[scriptKey];
		NSArray<NSString *> *candidates = liveByConnection[connection] ?: @[];
		[handled addObjectsFromArray:candidates];
		if (mapped) [handled addObject:mapped];
		if ((mapped && [frozenIDs containsObject:mapped])) { plan.itemIDByScriptKey[scriptKey] = mapped; continue; } // frozen

		NSString *baseText = SPSyncScriptText(bases[mapped] ?: (candidates.count ? bases[candidates.firstObject] : nil));

		// Remote side: the latest edit among the items that changed since the base.
		NSString *remoteText = baseText, *chosen = nil;
		long long remoteEditedAt = 0;
		NSMutableArray<NSString *> *changedTexts = [NSMutableArray array];
		for (NSString *itemID in candidates) {
			NSString *text = SPSyncScriptText(remotePayloads[itemID]);
			if (SPSyncSameText(text, baseText)) continue;
			if (text) [changedTexts addObject:text];
			long long editedAt = SPSyncScriptEditedAt(remotePayloads[itemID]);
			if (!chosen || editedAt > remoteEditedAt) { chosen = itemID; remoteEditedAt = editedAt; remoteText = text; }
		}
		// A tombstone from switching scripts off isn't an emptied script: the local script stays.
		BOOL remoteDeleted = !accountScriptsOff && !candidates.count && mapped && [deletedIDs containsObject:mapped] && baseText;
		if (remoteDeleted) remoteText = nil;
		BOOL remoteChanged = chosen != nil || remoteDeleted;

		NSString *localText = [self localScriptForKey:scriptKey];
		long long localEditedAt = 0;
		if (localText && [_store respondsToSelector:@selector(scriptEditedAtForKey:)]) localEditedAt = [_store scriptEditedAtForKey:scriptKey];
		if (localText && localEditedAt <= 0) localEditedAt = now;
		BOOL localChanged = !SPSyncSameText(localText, baseText);

		NSString *result;
		BOOL fromLocal;
		if (!remoteChanged) { result = localText; fromLocal = YES; }
		else if (!localChanged) { result = remoteText; fromLocal = NO; }
		else if (SPSyncSameText(localText, remoteText)) { result = localText; fromLocal = NO; }
		else if (!localText) { result = remoteText; fromLocal = NO; }   // an edit beats an emptied script
		else if (!remoteText) { result = localText; fromLocal = YES; }  // an edit beats a deleted item
		else {
			fromLocal = [SPSyncMerge scriptWinnerLocal:localText localEditedAt:localEditedAt remote:remoteText remoteEditedAt:remoteEditedAt];
			result = fromLocal ? localText : remoteText;
		}

		// Text that goes away here and isn't on record elsewhere: backed up before anything is written or pushed.
		NSString *item = candidates.firstObject ?: mapped;
		NSMutableOrderedSet<NSString *> *lost = [NSMutableOrderedSet orderedSet];
		if (localText && !SPSyncSameText(localText, result) && (localChanged || !result)) [lost addObject:localText];
		for (NSString *text in changedTexts) if (!SPSyncSameText(text, result) && !SPSyncSameText(text, localText)) [lost addObject:text];
		BOOL backedUp = YES;
		for (NSString *text in lost) {
			if (![_backups backupText:text name:item ?: scriptKey]) { backedUp = NO; break; }
		}
		if (!backedUp) { // nothing changes for this script this round
			NSLog(@"Sync: a query script couldn't be backed up; it is left as it is until the next sync.");
			for (NSString *itemID in candidates) plan.merged[itemID] = remotePayloads[itemID];
			if (mapped) plan.itemIDByScriptKey[scriptKey] = mapped;
			continue;
		}

		if (!SPSyncSameText(result, localText)) {
			// Written only if the script is still what was read (the editor may have saved since); else next round/pass.
			if (!SPSyncSameText([self localScriptForKey:scriptKey], localText)) {
				for (NSString *itemID in candidates) plan.merged[itemID] = remotePayloads[itemID];
				if (mapped) plan.itemIDByScriptKey[scriptKey] = mapped;
				continue;
			}
			[_store setScript:result forKey:scriptKey];
			dispatch_async(dispatch_get_main_queue(), ^{
				[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidChangeExternallyNotification object:nil userInfo:@{@"key": scriptKey}];
			});
		}

		if (!result) {
			for (NSString *itemID in candidates) plan.pushes[itemID] = [NSNull null];
			if (mapped && ![candidates containsObject:mapped]) [plan.drops addObject:mapped];
			continue;
		}

		NSString *primary = candidates.firstObject;
		if (!primary) {
			primary = (mapped && ![deletedIDs containsObject:mapped]) ? mapped : nil;
			if (!primary) {
				do { primary = [[[NSUUID UUID] UUIDString] lowercaseString]; } while ([taken containsObject:primary]);
				[taken addObject:primary];
			}
		}
		if (mapped && ![mapped isEqualToString:primary] && ![candidates containsObject:mapped]) [plan.drops addObject:mapped];
		for (NSString *itemID in candidates) if (![itemID isEqualToString:primary]) plan.pushes[itemID] = [NSNull null];
		plan.itemIDByScriptKey[scriptKey] = primary;

		NSDictionary *current = remotePayloads[primary];
		if (current && SPSyncSameText(SPSyncScriptText(current), result) && [current[@"connection"] isEqual:connection]) {
			plan.merged[primary] = current;
			continue;
		}
		NSMutableDictionary *payload = current ? [current mutableCopy] : [NSMutableDictionary dictionary];
		payload[@"schema"] = @1;
		payload[@"connection"] = connection;
		payload[@"text"] = result;
		payload[@"editedAt"] = @(fromLocal ? localEditedAt : (chosen ? remoteEditedAt : (SPSyncScriptEditedAt(current) ?: now)));
		plan.merged[primary] = payload;
		plan.pushes[primary] = payload;
	}

	// Items no favorite here took: an item whose favorite is gone is deleted; others are kept as they are.
	for (NSString *itemID in [allIDs.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
		if ([handled containsObject:itemID] || [frozenIDs containsObject:itemID]) continue;
		NSDictionary *payload = remotePayloads[itemID];
		if (!payload) { [plan.drops addObject:itemID]; continue; }
		NSString *connection = payload[@"connection"];
		if ([connection isKindOfClass:[NSString class]] && [liveConnectionIDs containsObject:connection]) plan.merged[itemID] = payload;
		else plan.pushes[itemID] = [NSNull null];
	}
	return plan;
}

@end
