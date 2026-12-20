//
//  SPSyncEngine.m
//  Sequel Plus
//
//  How a pass keeps edits safe:
//  - remote view: per item, what the server holds (from the stored base + this pass's pull): live / deleted / missing /
//    undecryptable. Undecryptable items are frozen: their favorite stays as it is locally, nothing is pushed or deleted.
//  - mergeBase[id]: the common ancestor of the local side and the remote side (the stored base; after an apply, the
//    remote payload the apply merged against). localRef[id]: the payload the local favorite is known to match (its
//    fieldTimes give the time of fields the person didn't change; a field that differs from it gets "now").
//  - each round: read the section → plan (merge everything) → guards → backup → apply (re-read and re-plan if the
//    person changed favorites meanwhile, ≤ 3 more times) → push. A 409 updates the remote view and runs another round
//    (≤ 3 retries), so the conflict is merged exactly like a pulled change.
//  Kinds: connection, layout and settings are handled here; keyfile items too while keyFiles is set (Task 8), and
//  queryscript items through SPSyncQueryScripts when the local store keeps scripts (Task 9: after each round's apply).
//  Otherwise those items are kept in state.items as {kind, version, remote: payload | deleted: YES}.
//

#import "SPSyncEngine.h"
#import "SPSyncKeyFiles.h"
#import "SPSyncQueryScripts.h"
#import "SPSyncQueryFavorites.h"
#import "SPSyncAPI.h"
#import "SPSyncCrypto.h"
#import "SPSyncMerge.h"
#import "SPSyncPayloads.h"
#import "SPSyncState.h"

NSString * const SPSyncSettingsItemID = @"00000000-0000-4000-8000-000000000001";
NSString * const SPSyncLayoutItemID = @"00000000-0000-4000-8000-000000000002";
NSString * const SPSyncKindConnection = @"connection";
NSString * const SPSyncKindKeyFile = @"keyfile";
NSString * const SPSyncKindQueryScript = @"queryscript";
NSString * const SPSyncKindQueryFavorite = @"queryfavorite";
NSString * const SPSyncKindSettings = @"settings";
NSString * const SPSyncKindLayout = @"layout";

static const NSUInteger SPSyncMaxCiphertext = 262144;
static const NSInteger SPSyncApplyRetries = 3;
static const NSInteger SPSyncConflictRetries = 3;

static NSArray<NSString *> *SPSyncSecretKeys(void) { return @[@"dbPassword", @"sshPassword", @"keyFile"]; }

/// The fields don't turn the favorite's SSH key off: sshKeyLocationEnabled isn't off and No SSH key isn't on.
static BOOL SPSyncKeyStillOn(NSDictionary *fields)
{
	id enabled = fields[@"sshKeyLocationEnabled"], noKey = fields[@"sshNoKey"];
	if ([enabled respondsToSelector:@selector(boolValue)] && ![enabled boolValue]) return NO;
	return !([noKey respondsToSelector:@selector(boolValue)] && [noKey boolValue]);
}

#pragma mark - JSON-safe values (Ruling E)

/// Favorite values → JSON: NSData → {"$data": b64url}, NSDate → {"$date": ms}.
static id SPSyncJSONValue(id v)
{
	if ([v isKindOfClass:[NSData class]]) return @{@"$data": [SPSyncCrypto base64URLStringFromData:v]};
	if ([v isKindOfClass:[NSDate class]]) return @{@"$date": @((long long)llround([(NSDate *)v timeIntervalSince1970] * 1000.0))};
	if ([v isKindOfClass:[NSDictionary class]]) {
		NSMutableDictionary *d = [NSMutableDictionary dictionary];
		[(NSDictionary *)v enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
			d[[key isKindOfClass:[NSString class]] ? key : [key description]] = SPSyncJSONValue(obj);
		}];
		return d;
	}
	if ([v isKindOfClass:[NSArray class]]) {
		NSMutableArray *a = [NSMutableArray array];
		for (id obj in (NSArray *)v) [a addObject:SPSyncJSONValue(obj)];
		return a;
	}
	if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSNull class]]) return v;
	return [v description];
}

/// JSON → property-list values (the inverse; JSON null has no plist form and is dropped).
static id SPSyncPlistValue(id v)
{
	if ([v isKindOfClass:[NSDictionary class]]) {
		NSDictionary *d = v;
		if (d.count == 1 && [d[@"$data"] isKindOfClass:[NSString class]]) {
			NSData *data = [SPSyncCrypto dataFromBase64URLString:d[@"$data"]];
			if (data) return data;
		}
		if (d.count == 1 && [d[@"$date"] isKindOfClass:[NSNumber class]]) {
			return [NSDate dateWithTimeIntervalSince1970:[d[@"$date"] longLongValue] / 1000.0];
		}
		NSMutableDictionary *out = [NSMutableDictionary dictionary];
		[d enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
			id p = SPSyncPlistValue(obj);
			if (p) out[key] = p;
		}];
		return out;
	}
	if ([v isKindOfClass:[NSArray class]]) {
		NSMutableArray *out = [NSMutableArray array];
		for (id obj in (NSArray *)v) { id p = SPSyncPlistValue(obj); if (p) [out addObject:p]; }
		return out;
	}
	if ([v isKindOfClass:[NSNull class]]) return nil;
	return v;
}

static BOOL SPSyncSame(id a, id b) { return a == b || (a && b && [a isEqual:b]); }

static NSDictionary *SPSyncDict(id v) { return [v isKindOfClass:[NSDictionary class]] ? v : nil; }

static NSDictionary *SPSyncSecretsOf(NSDictionary *payload)
{
	NSMutableDictionary *s = [NSMutableDictionary dictionary];
	for (NSString *k in SPSyncSecretKeys()) if (payload[k]) s[k] = payload[k];
	return s;
}

/// The secrets as the merge compares them: while passwords don't sync, the payloads' "keyFile": null (always carried,
/// for Android) isn't one, as this Mac has none then.
static NSDictionary *SPSyncMergeSecretsOf(NSDictionary *payload, BOOL syncPasswords)
{
	NSDictionary *s = SPSyncSecretsOf(payload);
	if (syncPasswords || s[@"keyFile"] != [NSNull null]) return s;
	NSMutableDictionary *m = [s mutableCopy];
	[m removeObjectForKey:@"keyFile"];
	return m;
}

static NSString *SPSyncNewItemID(void) { return [[[NSUUID UUID] UUIDString] lowercaseString]; }

/// A settings epoch (queryScriptsEpoch / queryFavoritesEpoch) as stored: a non-empty string, else none.
static NSString *SPSyncEpochOf(id value) { return ([value isKindOfClass:[NSString class]] && [value length]) ? value : nil; }

/// The epoch to write for a setting: none while off; on in the account (current) too: the account's (none in an account
/// from before epochs); turned on: a new one.
static void SPSyncSetEpoch(NSMutableDictionary *payload, NSString *key, NSString *setting, BOOL on, NSDictionary *current)
{
	NSString *epoch = nil;
	if (on) epoch = [current[setting] boolValue] ? SPSyncEpochOf(current[key]) : SPSyncNewItemID();
	if (epoch) payload[key] = epoch; else [payload removeObjectForKey:key];
}

/// A setting this device doesn't take part in, as the account has it: its keys are copied from the account's settings
/// (current), and a key the account doesn't have isn't added (absent stays absent: nothing reads as switched off).
static void SPSyncKeepAccountSetting(NSMutableDictionary *payload, NSArray<NSString *> *keys, NSDictionary *current)
{
	for (NSString *key in keys) {
		id value = current[key];
		if (value) payload[key] = value; else [payload removeObjectForKey:key];
	}
}

static NSError *SPSyncEngineError(NSInteger code, NSString *message)
{
	return [NSError errorWithDomain:SPSyncErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

#pragma mark - Remote view

typedef NS_ENUM(NSInteger, SPSyncRemoteStatus) {
	SPSyncRemoteLive = 1,        // non-zero: a nil item's status (0) matches no case
	SPSyncRemoteDeleted,
	SPSyncRemoteMissing,        // not on the server at all (If-Match must be 0)
	SPSyncRemoteUndecryptable,
};

@interface SPSyncRemoteItem : NSObject
@property (nonatomic, copy) NSString *kind;
@property (nonatomic) long long version;
@property (nonatomic) SPSyncRemoteStatus status;
@property (nonatomic, copy) NSDictionary *payload; // live only
@end
@implementation SPSyncRemoteItem
@end

/// One planned server write.
@interface SPSyncPush : NSObject
@property (nonatomic, copy) NSString *itemID;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, copy) NSDictionary *payload; // nil = DELETE
@property (nonatomic) long long ifMatch;
/// Sent only while the server's settings say this setting (syncQueryScripts, syncQueryFavorites) is NO (switched-off
/// deletions): never a tombstone another device could take for an emptied script or a removed favorite. Otherwise
/// skipped; the next round or pass plans it again.
@property (nonatomic, copy) NSString *requiresSettingOff;
@end
@implementation SPSyncPush
@end

/// The outcome of merging one read of the section with the remote view.
@interface SPSyncPlan : NSObject
@property (nonatomic, strong) NSDictionary *section;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *merged; // id → payload that local + remote converge on
@property (nonatomic, strong) NSMutableArray<SPSyncPush *> *pushes;
@property (nonatomic, strong) NSMutableSet<NSString *> *drops;      // forget the item (gone on both sides)
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *itemIDByLocalKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *remoteRemoved; // item id → name, removed locally because deleted remotely
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *localRemovals; // item id → name, deleted from the account because removed here
@property (nonatomic) NSUInteger localCount;
@property (nonatomic) NSUInteger accountCount; // the account's live (and frozen) favorites as this plan sees them
@property (nonatomic) BOOL syncPasswords, syncQueryScripts, syncQueryFavorites;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *secretsToApply; // localKey → secrets
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *favoriteForLocalKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *keyIDByPath; // key file path → keyfile item id
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *keyPathsStripped; // see SPSyncState.keyPathsStripped
@property (nonatomic, copy) NSArray<NSString *> *defaultKeyPathsAsRead;  // the Default Keys list as read (nil: not taking part)
@property (nonatomic, strong) NSMutableArray<NSString *> *defaultKeyPaths; // the list to write back
@property (nonatomic, strong) NSMutableArray<NSString *> *defaultKeyIDs;   // its items, for state.defaultKeyItemIDs
@property (nonatomic, strong) NSMutableSet<NSString *> *defaultKeyRemovals; // default key items deleted because removed here
@end
@implementation SPSyncPlan
- (instancetype)init
{
	if ((self = [super init])) {
		_merged = [NSMutableDictionary dictionary]; _pushes = [NSMutableArray array]; _drops = [NSMutableSet set];
		_remoteRemoved = [NSMutableDictionary dictionary]; _localRemovals = [NSMutableDictionary dictionary]; _secretsToApply = [NSMutableDictionary dictionary];
		_favoriteForLocalKey = [NSMutableDictionary dictionary];
	}
	return self;
}
@end

#pragma mark - Engine

@implementation SPSyncEngine
{
	SPSyncAPI *_api;
	SPSyncState *_state;
	NSData *_vaultKey;
	id<SPSyncLocalStore> _store;
	SPSyncBackups *_backups;
	NSUInteger _undecryptable;
	NSMutableDictionary<NSString *, NSString *> *_localKeyIDByPath; // this plan: local key path → keyfile item id
	SPSyncQueryScripts *_scripts; // nil: the store doesn't keep query scripts
	SPSyncQueryFavorites *_queryFavorites; // nil: the store doesn't keep query favorites
	// The store says it keeps none at all (-keepsQueryScripts / -keepsQueryFavorites NO): the account's choice and the
	// items of that kind are left as they are
	BOOL _leavesScripts, _leavesQueryFavorites;
	// This pass's answers to the deletion guards: favorites kept here although deleted elsewhere (put back in the account
	// as local edits), and favorites removed here that are restored from the account (no deletion sent).
	NSMutableSet<NSString *> *_keptIDs, *_restoreIDs;
	NSDictionary *_settingsAtPassStart; // the settings item's base as this pass found it (this Mac's last synced settings)
}

@synthesize clock = _clock;
@synthesize keyFiles = _keyFiles;

- (instancetype)initWithAPI:(SPSyncAPI *)api state:(SPSyncState *)state vaultKey:(NSData *)vaultKey
                 localStore:(id<SPSyncLocalStore>)localStore backups:(SPSyncBackups *)backups
                   delegate:(id<SPSyncEngineDelegate>)delegate
{
	if ((self = [super init])) {
		_api = api; _state = state; _vaultKey = [vaultKey copy]; _store = localStore; _backups = backups; _delegate = delegate;
		_leavesScripts = [localStore respondsToSelector:@selector(keepsQueryScripts)] && ![localStore keepsQueryScripts];
		_leavesQueryFavorites = [localStore respondsToSelector:@selector(keepsQueryFavorites)] && ![localStore keepsQueryFavorites];
		if (!_leavesScripts && [SPSyncQueryScripts storeSyncsScripts:localStore]) _scripts = [[SPSyncQueryScripts alloc] initWithStore:localStore backups:backups];
		if (!_leavesQueryFavorites && [SPSyncQueryFavorites storeSyncsQueryFavorites:localStore]) _queryFavorites = [[SPSyncQueryFavorites alloc] initWithStore:localStore backups:backups];
	}
	return self;
}

- (long long (^)(void))clock
{
	@synchronized (self) {
		if (!_clock) return ^long long { return (long long)llround([[NSDate date] timeIntervalSince1970] * 1000.0); };
		return _clock;
	}
}

- (void)setClock:(long long (^)(void))clock { @synchronized (self) { _clock = [clock copy]; } }

- (long long)now { return self.clock(); }

#pragma mark Pass

- (BOOL)syncOnce:(NSError **)error
{
	NSAssert(![NSThread isMainThread], @"SPSyncEngine passes block; never run them on the main thread");
	@synchronized (_state) {
		NSError *passError = nil;
		_undecryptable = 0;
		BOOL ok = [self runPass:&passError];
		if (ok) {
			_state.lastError = _undecryptable
				? [NSString stringWithFormat:NSLocalizedString(@"%lu synced items couldn't be read or sent and were skipped.", @"sync: items skipped"), (unsigned long)_undecryptable]
				: nil;
		} else {
			_state.lastError = passError.localizedDescription ?: NSLocalizedString(@"Sync failed.", @"sync: generic failure");
		}
		NSError *saveError = nil;
		if (![_state save:&saveError] && ok) { ok = NO; passError = saveError; }
		if (!ok && error) *error = passError;
		return ok;
	}
}

- (BOOL)runPass:(NSError **)error
{
	NSMutableDictionary<NSString *, SPSyncRemoteItem *> *remote = nil;
	long long pulledVersion = 0;
	NSMutableDictionary *otherKinds = [NSMutableDictionary dictionary];
	if (![self pullInto:&remote otherKinds:otherKinds accountVersion:&pulledVersion error:error]) return NO;
	_settingsAtPassStart = SPSyncDict(_state.items[SPSyncSettingsItemID][@"base"]);
	[self forgetBasesOfOldEpochsIn:remote];

	NSMutableDictionary<NSString *, NSDictionary *> *mergeBase = [NSMutableDictionary dictionary];
	for (NSString *itemID in _state.items) {
		NSDictionary *base = SPSyncDict(_state.items[itemID][@"base"]);
		if (base) mergeBase[itemID] = base;
	}
	NSMutableDictionary<NSString *, NSDictionary *> *localRef = [mergeBase mutableCopy];

	// First sync: ask (only when both sides have favorites), then match lookalikes to the account's items.
	BOOL firstSync = !_state.firstSyncDone;
	SPSyncFirstSyncChoice mode = SPSyncFirstSyncChoiceMerge;
	if (firstSync) {
		NSDictionary *section = [self readSection:NULL error:error];
		if (!section) return NO;
		NSDictionary *localByKey = [SPSyncPayloads favoritesByLocalKeyInSection:section];
		NSMutableArray *accountIDs = [NSMutableArray array];
		for (NSString *itemID in remote) {
			SPSyncRemoteItem *r = remote[itemID];
			if ([r.kind isEqualToString:SPSyncKindConnection] && r.status == SPSyncRemoteLive) [accountIDs addObject:itemID];
		}
		if (localByKey.count && accountIDs.count) {
			mode = [self askFirstSyncWithLocalCount:localByKey.count accountCount:accountIDs.count];
			if (mode == SPSyncFirstSyncChoiceCancel) {
				if (error) *error = SPSyncEngineError(SPSyncErrorCancelled, NSLocalizedString(@"Sync was cancelled before the first sync.", @"sync: first sync cancelled"));
				return NO;
			}
		}
		NSMutableSet *mappedIDs = [NSMutableSet setWithArray:_state.itemIDByLocalKey.allValues];
		NSMutableDictionary *idBySignature = [NSMutableDictionary dictionary];
		for (NSString *itemID in [accountIDs sortedArrayUsingSelector:@selector(compare:)]) {
			if ([mappedIDs containsObject:itemID]) continue;
			NSString *sig = [SPSyncPayloads matchSignatureForFields:SPSyncDict(remote[itemID].payload[@"fields"]) ?: @{}];
			if (!idBySignature[sig]) idBySignature[sig] = itemID;
		}
		for (NSString *key in [localByKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
			if (_state.itemIDByLocalKey[key]) continue;
			NSString *sig = [SPSyncPayloads matchSignatureForFields:SPSyncJSONValue([SPSyncPayloads fieldsFromFavorite:localByKey[key]])];
			NSString *itemID = idBySignature[sig];
			if (!itemID) continue;
			[idBySignature removeObjectForKey:sig];
			_state.itemIDByLocalKey[key] = itemID;
		}
	}

	// Deletion guards over the whole pass: removals found in a later (409) round count with the earlier ones, and any
	// removal the person hasn't approved is asked about once the pass's total crosses the threshold (> 10 or > 25 %).
	// Incoming (deleted elsewhere): "Keep Them" puts them back in the account. Outgoing (removed here): "Restore Them"
	// brings them back here from the account.
	_keptIDs = [NSMutableSet set];
	_restoreIDs = [NSMutableSet set];
	NSMutableSet *approvedRemovals = [NSMutableSet set], *removedThisPass = [NSMutableSet set];
	NSMutableSet *approvedOutgoing = [NSMutableSet set], *removedOutThisPass = [NSMutableSet set];
	NSUInteger passTotal = NSNotFound, accountTotal = NSNotFound;
	for (NSInteger round = 0; ; round++) {
		SPSyncFirstSyncChoice roundMode = round == 0 ? mode : SPSyncFirstSyncChoiceMerge;
		SPSyncPlan *plan = nil;
		for (NSInteger attempt = 0; ; attempt++) {
			NSDictionary *asRead = nil;
			NSDictionary *section = [self readSection:&asRead error:error];
			if (!section) return NO;
			for (;;) {
				plan = [self planWithSection:section remote:remote mergeBase:mergeBase localRef:localRef mode:roundMode firstSync:firstSync && round == 0];
				if (!plan) { if (error) *error = SPSyncEngineError(SPSyncErrorBadPayload, NSLocalizedString(@"A favorite couldn't be prepared for sync.", @"sync: plan failed")); return NO; }
				BOOL replan = NO;

				if (passTotal == NSNotFound) passTotal = plan.localCount;
				NSMutableSet *unapproved = [NSMutableSet setWithArray:plan.remoteRemoved.allKeys];
				[unapproved minusSet:approvedRemovals];
				NSMutableSet *cumulative = [removedThisPass mutableCopy];
				[cumulative addObjectsFromArray:plan.remoteRemoved.allKeys];
				if (unapproved.count && (cumulative.count > 10 || cumulative.count * 4 > passTotal)) {
					NSMutableArray *names = [NSMutableArray array];
					for (NSString *itemID in [unapproved.allObjects sortedArrayUsingSelector:@selector(compare:)]) [names addObject:plan.remoteRemoved[itemID]];
					SPSyncDeletionAnswer answer = [self askDeleteNames:names total:passTotal];
					if (answer == SPSyncDeletionAnswerDefer) {
						// Nothing for this plan is applied or pushed (what earlier 409 rounds sent stays sent): the
						// removals are pulled again by the next pass, which asks again
						if (error) *error = SPSyncEngineError(SPSyncErrorDeletionDeferred, NSLocalizedString(@"Waiting for your answer", @"sync: deletion question put off"));
						return NO;
					}
					if (answer == SPSyncDeletionAnswerRemove) {
						[approvedRemovals addObjectsFromArray:plan.remoteRemoved.allKeys];
					} else {
						[_keptIDs unionSet:unapproved]; // kept: planned again as edited here (edit wins over delete)
						replan = YES;
					}
				}

				if (accountTotal == NSNotFound) accountTotal = plan.accountCount;
				NSMutableSet *unapprovedOut = [NSMutableSet setWithArray:plan.localRemovals.allKeys];
				[unapprovedOut minusSet:approvedOutgoing];
				NSMutableSet *cumulativeOut = [removedOutThisPass mutableCopy];
				[cumulativeOut addObjectsFromArray:plan.localRemovals.allKeys];
				if (!replan && unapprovedOut.count && (cumulativeOut.count > 10 || cumulativeOut.count * 4 > accountTotal || plan.localCount == 0)) {
					NSMutableArray *names = [NSMutableArray array];
					for (NSString *itemID in [unapprovedOut.allObjects sortedArrayUsingSelector:@selector(compare:)]) [names addObject:plan.localRemovals[itemID]];
					if ([self askRemoveNames:names total:accountTotal]) {
						[approvedOutgoing addObjectsFromArray:plan.localRemovals.allKeys];
					} else {
						[_restoreIDs unionSet:unapprovedOut]; // restored: planned again as changed in the account
						replan = YES;
					}
				}
				if (!replan) break;
			}
			if ([plan.section isEqual:section]) break;

			if ([self isDestructiveFrom:section to:plan.section]) {
				NSURL *file = [_store favoritesFileURL];
				if (!file || ![_backups backupFile:file prefix:@"Favorites"]) {
					if (error) *error = SPSyncEngineError(SPSyncErrorBackupFailed, NSLocalizedString(@"Sync stopped: your favorites couldn't be backed up before changing them.", @"sync: backup failed"));
					return NO;
				}
			}
			if ([_store applyFavoritesSection:plan.section ifUnchangedSince:asRead]) break;
			if (attempt >= SPSyncApplyRetries) {
				if (error) *error = SPSyncEngineError(SPSyncErrorLocalKeptChanging, NSLocalizedString(@"Sync stopped: your favorites kept changing while it ran. It will try again.", @"sync: local kept changing"));
				return NO;
			}
		}

		// Local now matches plan.section.
		[removedThisPass addObjectsFromArray:plan.remoteRemoved.allKeys];
		[removedOutThisPass addObjectsFromArray:plan.localRemovals.allKeys];
		_state.syncPasswords = plan.syncPasswords;
		_state.syncQueryScripts = plan.syncQueryScripts;
		_state.syncQueryFavorites = plan.syncQueryFavorites;
		[_state.itemIDByLocalKey setDictionary:plan.itemIDByLocalKey];
		if (_keyFiles) {
			[_state.itemIDByKeyPath setDictionary:plan.keyIDByPath ?: @{}];
			_state.keyPathsStripped = [plan.keyPathsStripped copy] ?: @{};
			if (!plan.syncPasswords) {
				_state.defaultKeyItemIDs = @[]; // the list stays here; turning passwords on again joins it to the account's
			} else if (plan.defaultKeyPathsAsRead) {
				// Changed here meanwhile: the ids stay as they were, so the next pass merges that change too
				BOOL written = [plan.defaultKeyPaths isEqualToArray:plan.defaultKeyPathsAsRead]
					|| [_store applyDefaultSSHKeyPaths:plan.defaultKeyPaths ifUnchangedSince:plan.defaultKeyPathsAsRead];
				if (written) _state.defaultKeyItemIDs = [plan.defaultKeyIDs copy];
			}
		}
		if (plan.syncPasswords && [_store respondsToSelector:@selector(applySyncSecrets:toFavorite:localKey:)]) {
			for (NSString *key in plan.secretsToApply) {
				NSDictionary *favorite = plan.favoriteForLocalKey[key];
				if (favorite) [_store applySyncSecrets:plan.secretsToApply[key] toFavorite:favorite localKey:key];
			}
		}
		if (_scripts) [self planQueryScriptsInto:plan remote:remote mergeBase:mergeBase];
		if (_queryFavorites) [self planQueryFavoritesInto:plan remote:remote mergeBase:mergeBase];
		for (NSString *itemID in plan.drops) [self forgetItem:itemID mergeBase:mergeBase localRef:localRef];
		for (NSString *itemID in plan.merged) {
			SPSyncRemoteItem *r = remote[itemID];
			localRef[itemID] = plan.merged[itemID];
			if (r.status == SPSyncRemoteLive) mergeBase[itemID] = r.payload; else [mergeBase removeObjectForKey:itemID];
			// The server state as read is now the base, pushed or not: if a push below fails, the next pass sees the
			// remote values already applied as unchanged (not as local edits stamped "now"), and only real local edits as edits.
			if (r.status == SPSyncRemoteLive) _state.items[itemID] = @{@"kind": r.kind, @"version": @(r.version), @"base": r.payload};
		}
		for (SPSyncPush *p in plan.pushes) if (!p.payload) [localRef removeObjectForKey:p.itemID];

		BOOL conflicts = NO;
		if (![self push:plan.pushes remote:remote mergeBase:mergeBase localRef:localRef conflicts:&conflicts error:error]) return NO;
		if (!conflicts) break;
		if (round >= SPSyncConflictRetries) {
			if (error) *error = SPSyncEngineError(SPSyncErrorConflictsPersist, NSLocalizedString(@"Sync stopped: items kept changing on the server. It will try again.", @"sync: conflicts persist"));
			return NO;
		}
	}

	[_state.items addEntriesFromDictionary:otherKinds];
	_state.accountVersion = pulledVersion;
	_state.firstSyncDone = YES;
	_state.lastSyncAt = [self now];
	return YES;
}

/// With the account's settings (this pull's, else the stored ones: the remote view starts from the bases) syncing query
/// scripts or favorites under another epoch than this Mac's bases were agreed under, they were turned off and on again
/// since this Mac last synced: the deletions turning them off made are in the account, and with the old bases they would
/// read as removals made on purpose. So the bases of the items that aren't live any more go (nothing is deleted on the
/// server): this Mac's scripts and favorites they stood for are planned as new and go up again, or pair by content with
/// what the account has now. An item still live kept its base: it outlived the switch (an older build rewriting the
/// settings without the epochs changes them with nothing deleted), so it merges as before and an edit here isn't doubled.
- (void)forgetBasesOfOldEpochsIn:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote
{
	SPSyncRemoteItem *settings = remote[SPSyncSettingsItemID];
	if (settings.status != SPSyncRemoteLive) return;
	NSDictionary *account = settings.payload;
	NSString *scripts = SPSyncEpochOf(account[@"queryScriptsEpoch"]), *favorites = SPSyncEpochOf(account[@"queryFavoritesEpoch"]);
	BOOL forgetScripts = [account[@"syncQueryScripts"] boolValue] && !SPSyncSame(scripts, _state.scriptsEpoch);
	BOOL forgetFavorites = [account[@"syncQueryFavorites"] boolValue] && !SPSyncSame(favorites, _state.favoritesEpoch);
	if (forgetScripts) {
		for (NSString *key in _state.itemIDByScriptKey.allKeys) {
			if (remote[_state.itemIDByScriptKey[key]].status != SPSyncRemoteLive) [_state.itemIDByScriptKey removeObjectForKey:key];
		}
		_state.scriptsEpoch = scripts;
	}
	if (forgetFavorites) _state.favoritesEpoch = favorites;
	if (!forgetScripts && !forgetFavorites) return;
	for (NSString *itemID in _state.items.allKeys) {
		NSDictionary *entry = _state.items[itemID];
		BOOL kind = (forgetScripts && [entry[@"kind"] isEqual:SPSyncKindQueryScript]) || (forgetFavorites && [entry[@"kind"] isEqual:SPSyncKindQueryFavorite]);
		if (!kind || !SPSyncDict(entry[@"base"]) || remote[itemID].status == SPSyncRemoteLive) continue;
		NSMutableDictionary *forgotten = [entry mutableCopy];
		[forgotten removeObjectForKey:@"base"];
		_state.items[itemID] = forgotten;
	}
}

/// A settings PUT that landed with an epoch this Mac made (the setting was off in the account it wrote over) while this
/// Mac's own last sync had the setting off too (so it holds no bases from an earlier on): its bases are agreed under the
/// new epoch, and its next pass doesn't forget them. Not when only the account had it off (a 409's copy: this Mac never
/// synced that off, its old bases and the tombstones are still to be reconciled), nor for an epoch kept from the account:
/// those are dropped at the start of the next pass.
- (void)adoptEpochsWrittenIn:(NSDictionary *)written over:(NSDictionary *)previous
{
	for (NSArray *k in @[@[@"syncQueryScripts", @"queryScriptsEpoch"], @[@"syncQueryFavorites", @"queryFavoritesEpoch"]]) {
		NSString *setting = k[0];
		if (![written[setting] boolValue] || [previous[setting] boolValue] || [_settingsAtPassStart[setting] boolValue]) continue;
		NSString *epoch = SPSyncEpochOf(written[k[1]]);
		if ([setting isEqualToString:@"syncQueryScripts"]) _state.scriptsEpoch = epoch; else _state.favoritesEpoch = epoch;
	}
}

- (void)forgetItem:(NSString *)itemID mergeBase:(NSMutableDictionary *)mergeBase localRef:(NSMutableDictionary *)localRef
{
	[_state.items removeObjectForKey:itemID];
	[mergeBase removeObjectForKey:itemID];
	[localRef removeObjectForKey:itemID];
	for (NSString *key in [_state.itemIDByLocalKey allKeysForObject:itemID]) [_state.itemIDByLocalKey removeObjectForKey:key];
	for (NSString *key in [_state.itemIDByScriptKey allKeysForObject:itemID]) [_state.itemIDByScriptKey removeObjectForKey:key];
}

#pragma mark Pull

- (SPSyncRemoteItem *)remoteItemFromServerItem:(NSDictionary *)item
{
	SPSyncRemoteItem *r = [[SPSyncRemoteItem alloc] init];
	NSString *itemID = item[@"id"], *kind = item[@"kind"];
	r.kind = [kind isKindOfClass:[NSString class]] ? kind : @"";
	r.version = [item[@"version"] longLongValue];
	if ([item[@"deleted"] boolValue]) { r.status = SPSyncRemoteDeleted; return r; }
	r.status = SPSyncRemoteUndecryptable;
	NSString *ciphertext = item[@"ciphertext"];
	if (![itemID isKindOfClass:[NSString class]] || ![ciphertext isKindOfClass:[NSString class]]) return r;
	NSData *json = [SPSyncCrypto decryptPayload:ciphertext vaultKey:_vaultKey itemID:itemID kind:r.kind error:NULL];
	NSDictionary *payload = json ? SPSyncDict([NSJSONSerialization JSONObjectWithData:json options:0 error:NULL]) : nil;
	if (!payload) return r;
	id schema = payload[@"schema"];
	if (schema && (![schema isKindOfClass:[NSNumber class]] || [schema integerValue] > 1)) return r; // a newer format: don't touch it
	if ([r.kind isEqualToString:SPSyncKindConnection] && !SPSyncDict(payload[@"fields"])) return r;
	if ([r.kind isEqualToString:SPSyncKindLayout] && ![payload[@"tree"] isKindOfClass:[NSArray class]]) return r;
	if ([r.kind isEqualToString:SPSyncKindLayout]) {
		// Android's folders have no "expanded": theirs comes from the layout's list of expanded folder paths
		NSMutableDictionary *layout = [payload mutableCopy];
		layout[@"tree"] = [SPSyncPayloads layoutTree:payload[@"tree"] withExpandedFolderPaths:payload[@"expanded"]];
		payload = layout;
	}
	if ([r.kind isEqualToString:SPSyncKindQueryScript] && (![payload[@"connection"] isKindOfClass:[NSString class]]
	    || (payload[@"text"] && ![payload[@"text"] isKindOfClass:[NSString class]]))) return r;
	if ([r.kind isEqualToString:SPSyncKindQueryFavorite] && ![self payload:payload isValidForKind:r.kind]) return r;
	r.payload = payload;
	r.status = SPSyncRemoteLive;
	return r;
}

/// The kinds this engine merges (others are kept aside in state.items for a client that does).
- (BOOL)handlesKind:(NSString *)kind
{
	if (![kind isKindOfClass:[NSString class]]) return NO;
	return [kind isEqualToString:SPSyncKindConnection] || [kind isEqualToString:SPSyncKindLayout] || [kind isEqualToString:SPSyncKindSettings]
		|| (_keyFiles && [kind isEqualToString:SPSyncKindKeyFile]) || (_scripts && [kind isEqualToString:SPSyncKindQueryScript])
		|| (_queryFavorites && [kind isEqualToString:SPSyncKindQueryFavorite]);
}

/// A queryfavorite payload has its engine, name and query as strings.
- (BOOL)payload:(NSDictionary *)payload isValidForKind:(NSString *)kind
{
	if (![payload isKindOfClass:[NSDictionary class]]) return NO;
	if (![kind isEqualToString:SPSyncKindQueryFavorite]) return YES;
	return [payload[@"engine"] isKindOfClass:[NSString class]] && [payload[@"name"] isKindOfClass:[NSString class]] && [payload[@"query"] isKindOfClass:[NSString class]];
}

- (BOOL)pullInto:(NSMutableDictionary **)outRemote otherKinds:(NSMutableDictionary *)otherKinds accountVersion:(long long *)outVersion error:(NSError **)error
{
	BOOL resynced = NO;
	for (;;) {
		long long since = _state.accountVersion, cursor = since, accountVersion = since, firstBad = LLONG_MAX;
		NSMutableDictionary<NSString *, SPSyncRemoteItem *> *remote = [NSMutableDictionary dictionary];
		for (NSString *itemID in _state.items) {
			NSDictionary *entry = _state.items[itemID];
			NSDictionary *base = SPSyncDict(entry[@"base"]);
			if (!base && [self handlesKind:entry[@"kind"]] && (SPSyncDict(entry[@"remote"]) || [entry[@"deleted"] boolValue])) {
				// Kept aside by a build that didn't handle this kind (the account version passed it): seen as pulled
				SPSyncRemoteItem *r = [[SPSyncRemoteItem alloc] init];
				r.kind = entry[@"kind"]; r.version = [entry[@"version"] longLongValue];
				r.status = [entry[@"deleted"] boolValue] ? SPSyncRemoteDeleted : ([self payload:entry[@"remote"] isValidForKind:r.kind] ? SPSyncRemoteLive : SPSyncRemoteUndecryptable);
				if (r.status == SPSyncRemoteLive) r.payload = entry[@"remote"];
				remote[itemID] = r;
				continue;
			}
			if (!base) continue;
			SPSyncRemoteItem *r = [[SPSyncRemoteItem alloc] init];
			r.kind = entry[@"kind"]; r.version = [entry[@"version"] longLongValue]; r.status = SPSyncRemoteLive; r.payload = base;
			remote[itemID] = r;
		}
		NSMutableSet *seen = [NSMutableSet set];
		[otherKinds removeAllObjects];
		_undecryptable = 0;
		BOOL restart = NO;
		for (;;) {
			NSError *pageError = nil;
			NSDictionary *page = [_api itemsSince:cursor error:&pageError];
			if (!page) {
				if (pageError.code == 410 && !resynced) { restart = YES; break; }
				if (error) *error = pageError;
				return NO;
			}
			NSArray *items = [page[@"items"] isKindOfClass:[NSArray class]] ? page[@"items"] : @[];
			for (NSDictionary *item in items) {
				if (![item isKindOfClass:[NSDictionary class]] || ![item[@"id"] isKindOfClass:[NSString class]]) continue;
				NSString *itemID = item[@"id"];
				SPSyncRemoteItem *r = [self remoteItemFromServerItem:item];
				cursor = MAX(cursor, r.version);
				[seen addObject:itemID];
				if (r.status == SPSyncRemoteUndecryptable) { _undecryptable++; firstBad = MIN(firstBad, r.version); }
				if ([self handlesKind:r.kind]) {
					remote[itemID] = r;
				} else if (r.status == SPSyncRemoteLive) { // kept for a client that handles them
					otherKinds[itemID] = @{@"kind": r.kind, @"version": @(r.version), @"remote": r.payload};
				} else if (r.status == SPSyncRemoteDeleted) {
					otherKinds[itemID] = @{@"kind": r.kind, @"version": @(r.version), @"deleted": @YES};
				}
			}
			accountVersion = MAX(accountVersion, [page[@"accountVersion"] longLongValue]);
			if (![page[@"more"] boolValue] || !items.count) break;
		}
		if (restart) { resynced = YES; _state.accountVersion = 0; continue; } // 410 resync-required: keep the bases, pull from 0
		if (since == 0) {
			// A full pull: what isn't on the server any more is "missing" (not a deletion).
			for (NSString *itemID in remote.allKeys) {
				if ([seen containsObject:itemID]) continue;
				remote[itemID].status = SPSyncRemoteMissing; remote[itemID].version = 0; remote[itemID].payload = nil;
			}
		}
		// Keep undecryptable items in reach of the next pull.
		*outVersion = firstBad == LLONG_MAX ? accountVersion : MIN(accountVersion, firstBad - 1);
		*outRemote = remote;
		return YES;
	}
}

#pragma mark Local reads

/// Reads the section; favorites without local identity (or with a duplicated one) get one first, written back.
- (NSDictionary *)readSection:(NSDictionary **)asRead error:(NSError **)error
{
	for (NSInteger attempt = 0; attempt <= SPSyncApplyRetries; attempt++) {
		NSDictionary *raw = [_store favoritesSection];
		if (asRead) *asRead = raw;
		NSDictionary *section = raw ?: @{};
		NSMutableSet *used = [NSMutableSet set];
		[self collectLocalKeys:section into:used];
		NSMutableSet *seen = [NSMutableSet set];
		BOOL changed = NO;
		NSDictionary *fixed = [self section:section withIdentitiesSeen:seen used:used changed:&changed];
		if (!changed) return section;
		if ([_store applyFavoritesSection:fixed ifUnchangedSince:raw]) { if (asRead) *asRead = fixed; return fixed; }
	}
	if (error) *error = SPSyncEngineError(SPSyncErrorLocalKeptChanging, NSLocalizedString(@"Sync stopped: your favorites kept changing while it ran. It will try again.", @"sync: local kept changing"));
	return nil;
}

- (void)collectLocalKeys:(NSDictionary *)node into:(NSMutableSet *)keys
{
	for (NSDictionary *child in node[@"Children"]) {
		if (![child isKindOfClass:[NSDictionary class]]) continue;
		if ([child[@"Children"] isKindOfClass:[NSArray class]]) [self collectLocalKeys:child into:keys];
		else { NSString *k = [SPSyncPayloads localKeyForFavorite:child]; if (k) [keys addObject:k]; }
	}
}

- (NSDictionary *)section:(NSDictionary *)node withIdentitiesSeen:(NSMutableSet *)seen used:(NSMutableSet *)used changed:(BOOL *)changed
{
	if (![node[@"Children"] isKindOfClass:[NSArray class]]) return node;
	NSMutableArray *children = [NSMutableArray array];
	BOOL any = NO;
	for (NSDictionary *child in node[@"Children"]) {
		if (![child isKindOfClass:[NSDictionary class]]) { [children addObject:child]; continue; }
		if ([child[@"Children"] isKindOfClass:[NSArray class]]) {
			BOOL sub = NO;
			[children addObject:[self section:child withIdentitiesSeen:seen used:used changed:&sub]];
			any = any || sub;
			continue;
		}
		NSString *key = [SPSyncPayloads localKeyForFavorite:child];
		if (key && ![seen containsObject:key]) { [seen addObject:key]; [children addObject:child]; continue; }
		NSString *newKey = nil;
		NSDictionary *fixed = [self favorite:child withNewIdentityUsed:used newKey:&newKey];
		[seen addObject:newKey];
		[children addObject:fixed];
		any = YES;
	}
	if (!any) return node;
	*changed = YES;
	NSMutableDictionary *m = [node mutableCopy];
	m[@"Children"] = children;
	return m;
}

/// A fresh local identity unused in `used` (MySQL: the app's generator, stepped past collisions; PostgreSQL: a UUID).
- (NSDictionary *)favorite:(NSDictionary *)favorite withNewIdentityUsed:(NSMutableSet *)used newKey:(NSString **)newKey
{
	NSMutableDictionary *m = [favorite mutableCopy];
	NSString *key;
	if ([favorite[@"engine"] isKindOfClass:[NSString class]] && [favorite[@"engine"] caseInsensitiveCompare:@"postgresql"] == NSOrderedSame) {
		NSString *uuid;
		do { uuid = [[NSUUID UUID] UUIDString]; key = [@"postgresql:" stringByAppendingString:uuid]; } while ([used containsObject:key]);
		m[@"postgresFavoriteID"] = uuid;
	} else {
		long long ident = [[SPSyncPayloads newMySQLFavoriteID] longLongValue];
		while ([used containsObject:(key = [NSString stringWithFormat:@"mysql:%lld", ident])]) ident++;
		m[@"id"] = @(ident);
	}
	[used addObject:key];
	*newKey = key;
	return m;
}

#pragma mark Plan

- (NSDictionary *)localTimesFor:(NSDictionary *)local ref:(NSDictionary *)ref refTimes:(NSDictionary *)refTimes now:(long long)now zero:(BOOL)zero
{
	NSMutableSet *keys = [NSMutableSet setWithArray:local.allKeys];
	[keys addObjectsFromArray:ref.allKeys];
	NSMutableDictionary *times = [NSMutableDictionary dictionary];
	for (NSString *key in keys) {
		if (ref && SPSyncSame(local[key], ref[key])) times[key] = [refTimes[key] isKindOfClass:[NSNumber class]] ? refTimes[key] : @0;
		else times[key] = @(zero ? 0 : now);
	}
	return times;
}

/// The connection payload: template's unknown top-level keys kept, fields/fieldTimes/secrets set.
- (NSDictionary *)connectionPayloadFromTemplate:(NSDictionary *)template fields:(NSDictionary *)fields secrets:(NSDictionary *)secrets times:(NSDictionary *)times syncPasswords:(BOOL)syncPasswords
{
	NSMutableDictionary *p = template ? [template mutableCopy] : [NSMutableDictionary dictionary];
	NSMutableDictionary *t = [times mutableCopy];
	for (NSString *k in SPSyncSecretKeys()) [p removeObjectForKey:k];
	if (syncPasswords) {
		[p addEntriesFromDictionary:secrets];
		if (!p[@"keyFile"]) p[@"keyFile"] = [NSNull null];
	} else {
		for (NSString *k in SPSyncSecretKeys()) [t removeObjectForKey:k];
	}
	// Always carried (Android requires both): production mirrors fields.production; no synced key file = null
	id production = fields[@"production"];
	p[@"production"] = ([production respondsToSelector:@selector(boolValue)] && [production boolValue]) ? @YES : @NO; // JSON true/false, not 1/0
	if (!p[@"keyFile"]) p[@"keyFile"] = [NSNull null];
	p[@"schema"] = @1;
	p[@"fields"] = fields;
	p[@"fieldTimes"] = t;
	return p;
}

- (NSDictionary *)localSecretsForFavorite:(NSDictionary *)favorite key:(NSString *)key ref:(NSDictionary *)ref syncPasswords:(BOOL)syncPasswords
{
	NSDictionary *secrets = [self storeSecretsForFavorite:favorite key:key ref:ref syncPasswords:syncPasswords];
	if (!syncPasswords || !_keyFiles) return secrets;
	// The favorite's key file: its keyfile item's id. A path that can't be read keeps what was last synced; no path at
	// all clears it, except for a key this Mac never materialized (its item couldn't be applied yet).
	NSString *path = [SPSyncKeyFiles keyPathForFavorite:favorite];
	NSString *keyID = path ? _localKeyIDByPath[path] : nil;
	if (!keyID) {
		id last = SPSyncSecretsOf(ref)[@"keyFile"];
		BOOL keep = path ? YES : ([last isKindOfClass:[NSString class]] && ![_state.itemIDByKeyPath.allValues containsObject:last]);
		if (!keep) return secrets;
		keyID = [last isKindOfClass:[NSString class]] ? last : nil;
		if (!keyID) return secrets;
	}
	NSMutableDictionary *m = [secrets mutableCopy];
	m[@"keyFile"] = keyID;
	return m;
}

- (NSDictionary *)storeSecretsForFavorite:(NSDictionary *)favorite key:(NSString *)key ref:(NSDictionary *)ref syncPasswords:(BOOL)syncPasswords
{
	if (!syncPasswords) return @{};
	BOOL withRef = [_store respondsToSelector:@selector(syncSecretsForFavorite:localKey:refFavorite:refSecrets:)];
	if (withRef || [_store respondsToSelector:@selector(syncSecretsForFavorite:localKey:)]) {
		NSDictionary *s;
		if (withRef) {
			// The favorite as last synced (its local identity kept): when its Keychain names differ from the current ones
			// (renamed outside the paths that move passwords), the store moves or keeps the secret instead of losing it
			NSDictionary *refFields = SPSyncDict(ref[@"fields"]);
			NSDictionary *refFavorite = refFields ? [SPSyncPayloads favoriteFromFields:(SPSyncPlistValue(refFields) ?: @{}) itemID:@"" existingLocalKey:key] : nil;
			s = [_store syncSecretsForFavorite:favorite localKey:key refFavorite:refFavorite refSecrets:(ref ? SPSyncSecretsOf(ref) : nil)];
		} else {
			s = [_store syncSecretsForFavorite:favorite localKey:key];
		}
		if (s) {
			NSMutableDictionary *m = [NSMutableDictionary dictionary];
			for (NSString *k in SPSyncSecretKeys()) if (s[k]) m[k] = s[k];
			if (!m[@"keyFile"]) m[@"keyFile"] = [NSNull null]; // as carried in payloads: no key file = null
			return m;
		}
	}
	return SPSyncSecretsOf(ref); // no hook: unchanged since the last sync
}

- (SPSyncPlan *)planWithSection:(NSDictionary *)section remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote
                      mergeBase:(NSDictionary *)mergeBase localRef:(NSDictionary *)localRef
                           mode:(SPSyncFirstSyncChoice)mode firstSync:(BOOL)firstSync
{
	long long now = [self now];
	SPSyncPlan *plan = [[SPSyncPlan alloc] init];
	NSDictionary *localByKey = [SPSyncPayloads favoritesByLocalKeyInSection:section];
	plan.localCount = localByKey.count;
	NSMutableDictionary *idByKey = [_state.itemIDByLocalKey mutableCopy];
	plan.itemIDByLocalKey = idByKey;

	// Settings first: syncPasswords decides what the connection payloads carry.
	{
		SPSyncRemoteItem *r = remote[SPSyncSettingsItemID];
		NSDictionary *local = @{@"syncPasswords": @(_state.syncPasswords), @"syncQueryScripts": @(_state.syncQueryScripts), @"syncQueryFavorites": @(_state.syncQueryFavorites)};
		NSDictionary *merged = local;
		if (r.status == SPSyncRemoteLive) {
			NSDictionary *base = mergeBase[SPSyncSettingsItemID];
			NSDictionary *b = base ? @{@"syncPasswords": @([base[@"syncPasswords"] boolValue]), @"syncQueryScripts": @([base[@"syncQueryScripts"] boolValue])} : nil;
			NSDictionary *rv = @{@"syncPasswords": @([r.payload[@"syncPasswords"] boolValue]), @"syncQueryScripts": @([r.payload[@"syncQueryScripts"] boolValue])};
			merged = [[SPSyncMerge mergeFieldsWithBase:b local:@{@"syncPasswords": local[@"syncPasswords"], @"syncQueryScripts": local[@"syncQueryScripts"]}
			                                localTimes:nil remote:rv remoteTimes:nil mergedTimes:NULL] mutableCopy];
			// Newer than the other settings: a side without the key (a base from before it, an app that doesn't know it
			// rewriting the settings) has no say, so it reads as unchanged
			id baseFavorites = base[@"syncQueryFavorites"], remoteFavorites = r.payload[@"syncQueryFavorites"];
			BOOL bv = baseFavorites ? [baseFavorites boolValue] : _state.syncQueryFavorites;
			BOOL rvf = remoteFavorites ? [remoteFavorites boolValue] : bv;
			((NSMutableDictionary *)merged)[@"syncQueryFavorites"] = @(rvf != bv ? rvf : _state.syncQueryFavorites);
		}
		plan.syncPasswords = [merged[@"syncPasswords"] boolValue];
		plan.syncQueryScripts = [merged[@"syncQueryScripts"] boolValue];
		plan.syncQueryFavorites = [merged[@"syncQueryFavorites"] boolValue];
		// A device that keeps no query scripts / favorites at all (its store says so) has no say in them: it follows
		// the account's choice and never writes it (see SPSyncKeepAccountSetting below)
		NSDictionary *account = r.status == SPSyncRemoteLive ? r.payload : nil;
		if (_leavesScripts) plan.syncQueryScripts = account ? [account[@"syncQueryScripts"] boolValue] : _state.syncQueryScripts;
		if (_leavesQueryFavorites) plan.syncQueryFavorites = account ? [account[@"syncQueryFavorites"] boolValue] : _state.syncQueryFavorites;
		if (r.status != SPSyncRemoteUndecryptable) {
			NSMutableDictionary *payload = r.status == SPSyncRemoteLive ? [r.payload mutableCopy] : [NSMutableDictionary dictionary];
			payload[@"schema"] = @1;
			payload[@"syncPasswords"] = @(plan.syncPasswords);
			payload[@"syncQueryScripts"] = @(plan.syncQueryScripts);
			payload[@"syncQueryFavorites"] = @(plan.syncQueryFavorites);
			// Worked out from the account's settings as last read (a 409's copy in a later round), never from this Mac's choice
			NSDictionary *current = r.status == SPSyncRemoteLive ? r.payload : nil;
			SPSyncSetEpoch(payload, @"queryScriptsEpoch", @"syncQueryScripts", plan.syncQueryScripts, current);
			SPSyncSetEpoch(payload, @"queryFavoritesEpoch", @"syncQueryFavorites", plan.syncQueryFavorites, current);
			if (_leavesScripts) SPSyncKeepAccountSetting(payload, @[@"syncQueryScripts", @"queryScriptsEpoch"], current);
			if (_leavesQueryFavorites) SPSyncKeepAccountSetting(payload, @[@"syncQueryFavorites", @"queryFavoritesEpoch"], current);
			plan.merged[SPSyncSettingsItemID] = payload;
			if (r.status != SPSyncRemoteLive || ![payload isEqual:r.payload]) [self plan:plan push:SPSyncSettingsItemID kind:SPSyncKindSettings payload:payload remote:r];
		}
	}

	// New local favorites get item ids.
	NSMutableSet *takenIDs = [NSMutableSet setWithArray:remote.allKeys];
	[takenIDs addObjectsFromArray:_state.items.allKeys];
	[takenIDs addObjectsFromArray:idByKey.allValues];
	for (NSString *key in [localByKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		if (idByKey[key]) continue;
		NSString *itemID;
		do { itemID = SPSyncNewItemID(); } while ([takenIDs containsObject:itemID]);
		[takenIDs addObject:itemID];
		idByKey[key] = itemID;
	}
	[self planLocalKeyFilesInto:plan remote:remote mergeBase:mergeBase localByKey:localByKey takenIDs:takenIDs];
	NSMutableDictionary *keyByID = [NSMutableDictionary dictionary], *deletedKeyByID = [NSMutableDictionary dictionary];
	for (NSString *key in idByKey) {
		if (localByKey[key]) keyByID[idByKey[key]] = key;
	}
	for (NSString *key in idByKey) {
		if (!localByKey[key] && !keyByID[idByKey[key]]) deletedKeyByID[idByKey[key]] = key;
	}
	NSArray *localTree = [SPSyncPayloads layoutTreeFromSection:section itemIDForLocalKey:idByKey];

	NSMutableSet *candidates = [NSMutableSet setWithArray:keyByID.allKeys];
	[candidates addObjectsFromArray:deletedKeyByID.allKeys];
	for (NSString *itemID in remote) if ([remote[itemID].kind isEqualToString:SPSyncKindConnection]) [candidates addObject:itemID];
	for (NSString *itemID in localRef) if ([_state.items[itemID][@"kind"] isEqual:SPSyncKindConnection]) [candidates addObject:itemID];

	for (NSString *itemID in remote) {
		SPSyncRemoteItem *r = remote[itemID];
		if ([r.kind isEqualToString:SPSyncKindConnection] && (r.status == SPSyncRemoteLive || r.status == SPSyncRemoteUndecryptable)) plan.accountCount++;
	}

	NSMutableSet *usedKeys = [NSMutableSet setWithArray:localByKey.allKeys];
	NSMutableDictionary *favoritesByItemID = [NSMutableDictionary dictionary];
	NSMutableSet *frozenIDs = [NSMutableSet set];

	for (NSString *itemID in [candidates.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
		SPSyncRemoteItem *r = remote[itemID];
		NSString *key = keyByID[itemID];
		NSDictionary *favorite = key ? localByKey[key] : nil;
		NSDictionary *base = mergeBase[itemID], *ref = localRef[itemID];
		BOOL remoteLive = r.status == SPSyncRemoteLive;
		BOOL keyed = NO; // key paths are per Mac: not part of the synced fields of a favorite that has a keyfile item
		NSDictionary *seed = nil; // key paths the account's copy doesn't carry (yet): not a change made here
		[self keyPathTreatmentForItemID:itemID favorite:favorite remote:r plan:plan keyed:&keyed seed:&seed];
		NSMutableSet *dropNames = [NSMutableSet set];
		if (keyed) [dropNames addObjectsFromArray:[SPSyncKeyFiles keyPathFieldNames]];
		for (NSString *name in seed) if (!SPSyncDict(r.payload[@"fields"])[name]) [dropNames addObject:name];

		if (r.status == SPSyncRemoteUndecryptable) { // frozen: nothing changes on either side
			[frozenIDs addObject:itemID];
			if (favorite) favoritesByItemID[itemID] = favorite;
			continue;
		}

		NSDictionary *merged = nil;
		NSString *existingKey = key;
		if (favorite) {
			NSDictionary *fields = [self fields:SPSyncJSONValue([SPSyncPayloads fieldsFromFavorite:favorite]) keyed:keyed seed:seed];
			NSDictionary *secrets = [self localSecretsForFavorite:favorite key:key ref:ref syncPasswords:plan.syncPasswords];
			// "Changed here" is judged against the common ancestor (not localRef): after a round applied and pushed an edit,
			// local == localRef but still differs from what the other device deleted.
			BOOL locallyChanged = !base || ![fields isEqual:[self fields:SPSyncDict(base[@"fields"]) keyed:keyed seed:seed]] || ![secrets isEqual:SPSyncMergeSecretsOf(base, plan.syncPasswords)]
				|| [_keptIDs containsObject:itemID]; // "Keep Them": put back in the account
			if (firstSync && mode == SPSyncFirstSyncChoiceUseAccount && !base && !remoteLive) {
				[idByKey removeObjectForKey:key]; // the person chose the account's set: Mac-only favorites go
				continue;
			}
			if (remoteLive && firstSync && mode == SPSyncFirstSyncChoiceUseAccount && !base) {
				merged = r.payload;
			} else if (remoteLive) {
				NSDictionary *refTimes = SPSyncDict(ref[@"fieldTimes"]);
				NSMutableDictionary *localTimes = [[self localTimesFor:fields ref:(ref ? ([self fields:SPSyncDict(ref[@"fields"]) keyed:keyed seed:seed] ?: @{}) : nil) refTimes:refTimes now:now zero:NO] mutableCopy];
				[localTimes addEntriesFromDictionary:[self localTimesFor:secrets ref:(ref ? SPSyncMergeSecretsOf(ref, plan.syncPasswords) : nil) refTimes:refTimes now:now zero:NO]];
				NSDictionary *remoteTimes = SPSyncDict(r.payload[@"fieldTimes"]);
				NSDictionary *fieldTimes = nil, *secretTimes = nil;
				NSDictionary *mergedFields = [SPSyncMerge mergeFieldsWithBase:[self fields:SPSyncDict(base[@"fields"]) keyed:keyed seed:seed] local:fields localTimes:localTimes
				                                                       remote:[self fields:SPSyncDict(r.payload[@"fields"]) keyed:keyed seed:seed] remoteTimes:remoteTimes mergedTimes:&fieldTimes];
				NSDictionary *mergedSecrets = [SPSyncMerge mergeFieldsWithBase:(base ? SPSyncMergeSecretsOf(base, plan.syncPasswords) : nil) local:secrets localTimes:localTimes
				                                                        remote:SPSyncMergeSecretsOf(r.payload, plan.syncPasswords) remoteTimes:remoteTimes mergedTimes:&secretTimes];
				// No key file named while the merged fields still have the key on, and this Mac's favorite uses a readable
				// key file: that null names no key (an earlier Sequel Plus for Android wrote it back for keyed favorites),
				// so this Mac's keyfile item is sent again. Turning the key off elsewhere turns it off in the fields too.
				if (plan.syncPasswords && [secrets[@"keyFile"] isKindOfClass:[NSString class]] && ![mergedSecrets[@"keyFile"] isKindOfClass:[NSString class]] && SPSyncKeyStillOn(mergedFields)) {
					NSMutableDictionary *s = [mergedSecrets mutableCopy];
					s[@"keyFile"] = secrets[@"keyFile"];
					mergedSecrets = s;
					NSMutableDictionary *st = [secretTimes mutableCopy] ?: [NSMutableDictionary dictionary];
					st[@"keyFile"] = @(now);
					secretTimes = st;
				}
				mergedFields = [self fields:mergedFields without:dropNames];
				NSMutableDictionary *times = [remoteTimes ?: @{} mutableCopy]; // keeps removal times
				[times addEntriesFromDictionary:fieldTimes];
				[times addEntriesFromDictionary:secretTimes];
				merged = [self connectionPayloadFromTemplate:r.payload fields:mergedFields secrets:mergedSecrets times:times syncPasswords:plan.syncPasswords];
			} else if (r.status == SPSyncRemoteDeleted && base && !locallyChanged) {
				// Deleted on another device, untouched here: remove it locally.
				plan.remoteRemoved[itemID] = [favorite[@"name"] description] ?: @"";
				[plan.drops addObject:itemID];
				[idByKey removeObjectForKey:key];
				continue;
			} else {
				// New here, or edited here while deleted / missing remotely (edit wins over delete).
				NSDictionary *refTimes = SPSyncDict(ref[@"fieldTimes"]);
				NSMutableDictionary *times = [refTimes ?: @{} mutableCopy];
				[times addEntriesFromDictionary:[self localTimesFor:fields ref:(ref ? ([self fields:SPSyncDict(ref[@"fields"]) keyed:keyed seed:seed] ?: @{}) : nil) refTimes:refTimes now:now zero:NO]];
				[times addEntriesFromDictionary:[self localTimesFor:secrets ref:(ref ? SPSyncMergeSecretsOf(ref, plan.syncPasswords) : nil) refTimes:refTimes now:now zero:NO]];
				merged = [self connectionPayloadFromTemplate:ref fields:fields secrets:secrets times:times syncPasswords:plan.syncPasswords];
			}
			if (plan.syncPasswords && ![SPSyncSecretsOf(merged) isEqual:secrets]) plan.secretsToApply[key] = SPSyncSecretsOf(merged);
		} else if (deletedKeyByID[itemID] || ref) {
			// Deleted here since the last sync.
			if (remoteLive && (!base || ![r.payload isEqual:base] || [_restoreIDs containsObject:itemID])) {
				merged = r.payload; // changed elsewhere meanwhile: the edit wins, it comes back (or "Restore Them")
				existingKey = deletedKeyByID[itemID];
				if (existingKey && [usedKeys containsObject:existingKey]) existingKey = nil;
			} else if (remoteLive) {
				plan.localRemovals[itemID] = [SPSyncDict(r.payload[@"fields"])[@"name"] description] ?: @"";
				[self plan:plan push:itemID kind:SPSyncKindConnection payload:nil remote:r];
				continue;
			} else {
				[plan.drops addObject:itemID];
				if (deletedKeyByID[itemID]) [idByKey removeObjectForKey:deletedKeyByID[itemID]];
				continue;
			}
		} else {
			// Only on the server.
			if (!remoteLive) { if (r) [plan.drops addObject:itemID]; continue; }
			if (firstSync && mode == SPSyncFirstSyncChoiceUseThisMac) {
				[self plan:plan push:itemID kind:SPSyncKindConnection payload:nil remote:r];
				continue;
			}
			merged = r.payload;
		}

		// The local favorite for the merged payload (the existing dictionary when its fields are unchanged).
		NSDictionary *fieldsJSON = [self fields:(SPSyncDict(merged[@"fields"]) ?: @{}) without:dropNames];
		NSDictionary *result = nil;
		if (favorite && [[self fields:SPSyncJSONValue([SPSyncPayloads fieldsFromFavorite:favorite]) without:dropNames] isEqual:fieldsJSON]) {
			result = favorite;
		} else {
			NSDictionary *plistFields = SPSyncPlistValue(fieldsJSON);
			NSString *useKey = existingKey;
			if (!useKey) {
				NSDictionary *probe = [SPSyncPayloads favoriteFromFields:plistFields itemID:itemID existingLocalKey:nil];
				NSString *probeKey = [SPSyncPayloads localKeyForFavorite:probe];
				if ([probeKey hasPrefix:@"postgresql:"] && ![usedKeys containsObject:probeKey]) useKey = probeKey;
				else [self favorite:plistFields withNewIdentityUsed:usedKeys newKey:&useKey];
			}
			result = [SPSyncPayloads favoriteFromFields:plistFields itemID:itemID existingLocalKey:useKey];
			if (dropNames.count && favorite) { // keeps this Mac's own key path
				NSMutableDictionary *kept = [result mutableCopy];
				for (NSString *name in dropNames) if (favorite[name]) kept[name] = favorite[name];
				result = kept;
			}
			NSString *resultKey = [SPSyncPayloads localKeyForFavorite:result];
			if (key && ![resultKey isEqualToString:key]) [idByKey removeObjectForKey:key];
			if (deletedKeyByID[itemID] && ![resultKey isEqualToString:deletedKeyByID[itemID]]) [idByKey removeObjectForKey:deletedKeyByID[itemID]];
			if (resultKey) { idByKey[resultKey] = itemID; [usedKeys addObject:resultKey]; }
			if (plan.syncPasswords && !favorite && resultKey) {
				NSDictionary *s = SPSyncSecretsOf(merged);
				if (s.count) plan.secretsToApply[resultKey] = s;
			}
			if (plan.secretsToApply[key] && resultKey && ![resultKey isEqualToString:key]) {
				plan.secretsToApply[resultKey] = plan.secretsToApply[key];
				[plan.secretsToApply removeObjectForKey:key];
			}
		}
		if (plan.syncPasswords && _keyFiles) result = [self favorite:result withSyncedKeyOf:merged remote:remote plan:plan];
		favoritesByItemID[itemID] = result;
		NSString *resultKey = [SPSyncPayloads localKeyForFavorite:result];
		if (resultKey) plan.favoriteForLocalKey[resultKey] = result;
		plan.merged[itemID] = merged;
		if (!remoteLive || ![merged isEqual:r.payload]) [self plan:plan push:itemID kind:SPSyncKindConnection payload:merged remote:r];
	}

	[self finishKeyFilesPlan:plan remote:remote mergeBase:mergeBase hasFrozenConnections:frozenIDs.count > 0];

	// Layout.
	{
		SPSyncRemoteItem *r = remote[SPSyncLayoutItemID];
		NSArray *baseTree = [mergeBase[SPSyncLayoutItemID][@"tree"] isKindOfClass:[NSArray class]] ? mergeBase[SPSyncLayoutItemID][@"tree"] : nil;
		NSArray *remoteTree = r.status == SPSyncRemoteLive ? r.payload[@"tree"] : (baseTree ?: @[]);
		// Kept / restored favorites count as added on the side that has them, so they keep their place in that side's tree
		NSMutableSet *guarded = [_keptIDs mutableCopy] ?: [NSMutableSet set];
		if (_restoreIDs) [guarded unionSet:_restoreIDs];
		if (baseTree && guarded.count) baseTree = [self tree:baseTree withoutConnections:guarded];
		NSMutableSet *live = [NSMutableSet setWithArray:favoritesByItemID.allKeys];
		// Undecryptable items keep their place in the tree (but aren't added to it).
		NSMutableSet *treeIDs = [NSMutableSet set];
		[self collectConnectionIDs:baseTree into:treeIDs];
		[self collectConnectionIDs:remoteTree into:treeIDs];
		[self collectConnectionIDs:localTree into:treeIDs];
		for (NSString *itemID in frozenIDs) if ([treeIDs containsObject:itemID]) [live addObject:itemID];

		NSArray *tree;
		if (r.status == SPSyncRemoteUndecryptable) {
			tree = [SPSyncMerge mergeLayoutWithBase:localTree local:localTree remote:localTree liveItemIDs:live];
		} else if (firstSync && mode == SPSyncFirstSyncChoiceUseThisMac) {
			tree = [SPSyncMerge mergeLayoutWithBase:remoteTree local:localTree remote:remoteTree liveItemIDs:live];
		} else if (firstSync && mode == SPSyncFirstSyncChoiceUseAccount) {
			tree = [SPSyncMerge mergeLayoutWithBase:localTree local:localTree remote:remoteTree liveItemIDs:live];
		} else {
			tree = [SPSyncMerge mergeLayoutWithBase:baseTree local:localTree remote:remoteTree liveItemIDs:live];
		}
		if (r.status != SPSyncRemoteUndecryptable) {
			NSMutableDictionary *payload = r.status == SPSyncRemoteLive ? [r.payload mutableCopy] : [NSMutableDictionary dictionary];
			payload[@"schema"] = @1;
			payload[@"tree"] = tree;
			payload[@"expanded"] = [SPSyncPayloads expandedFolderPathsInTree:tree];
			plan.merged[SPSyncLayoutItemID] = payload;
			if (r.status != SPSyncRemoteLive || ![payload isEqual:r.payload]) [self plan:plan push:SPSyncLayoutItemID kind:SPSyncKindLayout payload:payload remote:r];
		}
		plan.section = [SPSyncPayloads sectionFromLayoutTree:tree favoritesByItemID:favoritesByItemID previousSection:section];
	}

	// Push order: settings, connections, layout, then deletions.
	[plan.pushes sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(SPSyncPush *a, SPSyncPush *b) {
		NSInteger (^rank)(SPSyncPush *) = ^NSInteger(SPSyncPush *p) {
			if (!p.payload) return 3;
			if ([p.kind isEqualToString:SPSyncKindSettings]) return 0;
			if ([p.kind isEqualToString:SPSyncKindLayout]) return 2;
			return 1;
		};
		return [@(rank(a)) compare:@(rank(b))];
	}];
	return plan;
}

#pragma mark Query scripts

/// After a round's apply: the queryscript items for the favorites now on this Mac (see SPSyncQueryScripts).
- (void)planQueryScriptsInto:(SPSyncPlan *)plan remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote mergeBase:(NSDictionary *)mergeBase
{
	NSMutableDictionary *connectionIDByLocalKey = [NSMutableDictionary dictionary];
	for (NSString *key in [SPSyncPayloads favoritesByLocalKeyInSection:plan.section]) {
		if (plan.itemIDByLocalKey[key]) connectionIDByLocalKey[key] = plan.itemIDByLocalKey[key];
	}
	NSMutableSet *liveConnections = [NSMutableSet setWithArray:plan.merged.allKeys];
	NSMutableDictionary *payloads = [NSMutableDictionary dictionary], *bases = [NSMutableDictionary dictionary];
	NSMutableSet *deleted = [NSMutableSet set], *frozen = [NSMutableSet set], *known = [NSMutableSet set];
	for (NSString *itemID in remote) {
		SPSyncRemoteItem *r = remote[itemID];
		if ([r.kind isEqualToString:SPSyncKindConnection] && r.status == SPSyncRemoteUndecryptable) [liveConnections addObject:itemID];
		if (![r.kind isEqualToString:SPSyncKindQueryScript]) continue;
		[known addObject:itemID];
		if (r.status == SPSyncRemoteLive) payloads[itemID] = r.payload;
		else if (r.status == SPSyncRemoteDeleted) [deleted addObject:itemID];
		else if (r.status == SPSyncRemoteUndecryptable) [frozen addObject:itemID];
	}
	for (NSString *itemID in _state.items) if ([_state.items[itemID][@"kind"] isEqual:SPSyncKindQueryScript]) [known addObject:itemID];
	for (NSString *itemID in known) if (SPSyncDict(mergeBase[itemID])) bases[itemID] = mergeBase[itemID];
	NSMutableSet *taken = [NSMutableSet setWithArray:remote.allKeys];
	[taken addObjectsFromArray:_state.items.allKeys];
	[taken addObjectsFromArray:plan.itemIDByLocalKey.allValues];

	SPSyncRemoteItem *settings = remote[SPSyncSettingsItemID];
	BOOL accountOff = settings.status == SPSyncRemoteLive && ![settings.payload[@"syncQueryScripts"] boolValue];
	SPSyncQueryScriptsPlan *s = [_scripts planWithScriptsOn:plan.syncQueryScripts accountScriptsOff:accountOff connectionIDByLocalKey:connectionIDByLocalKey
	                                      liveConnectionIDs:liveConnections remotePayloads:payloads deletedIDs:deleted frozenIDs:frozen
	                                               knownIDs:known bases:bases itemIDByScriptKey:_state.itemIDByScriptKey
	                                               takenIDs:taken now:[self now]];
	[_state.itemIDByScriptKey setDictionary:s.itemIDByScriptKey];
	[plan.drops unionSet:s.drops];
	[plan.merged addEntriesFromDictionary:s.merged];
	NSMutableArray *deletions = [NSMutableArray array];
	for (NSString *itemID in [s.pushes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		id payload = s.pushes[itemID];
		if ([payload isKindOfClass:[NSDictionary class]]) [self plan:plan push:itemID kind:SPSyncKindQueryScript payload:payload remote:remote[itemID]];
		else [deletions addObject:itemID];
	}
	for (NSString *itemID in deletions) {
		[self plan:plan push:itemID kind:SPSyncKindQueryScript payload:nil remote:remote[itemID]];
		if (!plan.syncQueryScripts) plan.pushes.lastObject.requiresSettingOff = @"syncQueryScripts";
	}
}

#pragma mark Query favorites

/// After a round's apply: the queryfavorite items for the Query tabs' favorites lists (see SPSyncQueryFavorites).
- (void)planQueryFavoritesInto:(SPSyncPlan *)plan remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote mergeBase:(NSDictionary *)mergeBase
{
	NSMutableDictionary *payloads = [NSMutableDictionary dictionary], *bases = [NSMutableDictionary dictionary];
	NSMutableSet *deleted = [NSMutableSet set], *frozen = [NSMutableSet set], *known = [NSMutableSet set];
	for (NSString *itemID in remote) {
		SPSyncRemoteItem *r = remote[itemID];
		if (![r.kind isEqualToString:SPSyncKindQueryFavorite]) continue;
		[known addObject:itemID];
		if (r.status == SPSyncRemoteLive) payloads[itemID] = r.payload;
		else if (r.status == SPSyncRemoteUndecryptable) [frozen addObject:itemID];
		else [deleted addObject:itemID]; // deleted, or no longer on the server
	}
	for (NSString *itemID in _state.items) if ([_state.items[itemID][@"kind"] isEqual:SPSyncKindQueryFavorite]) [known addObject:itemID];
	for (NSString *itemID in known) if (SPSyncDict(mergeBase[itemID])) bases[itemID] = mergeBase[itemID];
	NSMutableSet *taken = [NSMutableSet setWithArray:remote.allKeys];
	[taken addObjectsFromArray:_state.items.allKeys];
	[taken addObjectsFromArray:plan.itemIDByLocalKey.allValues];

	SPSyncRemoteItem *settings = remote[SPSyncSettingsItemID];
	id accountValue = settings.status == SPSyncRemoteLive ? settings.payload[@"syncQueryFavorites"] : nil;
	BOOL accountOff = accountValue && ![accountValue boolValue];
	SPSyncQueryFavoritesPlan *q = [_queryFavorites planWithOn:plan.syncQueryFavorites accountOff:accountOff remotePayloads:payloads
	                                               deletedIDs:deleted frozenIDs:frozen knownIDs:known bases:bases takenIDs:taken now:[self now]];
	[plan.drops unionSet:q.drops];
	[plan.merged addEntriesFromDictionary:q.merged];
	NSMutableArray *deletions = [NSMutableArray array];
	for (NSString *itemID in [q.pushes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		id payload = q.pushes[itemID];
		if ([payload isKindOfClass:[NSDictionary class]]) [self plan:plan push:itemID kind:SPSyncKindQueryFavorite payload:payload remote:remote[itemID]];
		else [deletions addObject:itemID];
	}
	for (NSString *itemID in deletions) {
		[self plan:plan push:itemID kind:SPSyncKindQueryFavorite payload:nil remote:remote[itemID]];
		if (!plan.syncQueryFavorites) plan.pushes.lastObject.requiresSettingOff = @"syncQueryFavorites";
	}
}

#pragma mark Key files

/// How a favorite's key path fields take part in the merge. keyed: the favorite has a keyfile item (this Mac's key file
/// is readable, or the account's copy refers to one), so its path is per Mac and not synced; the item is marked in
/// state.keyPathsStripped. After it stops being keyed (passwords switched off) the stored copies lack the path, so this
/// Mac's value is recorded in the mark and seeded into the base/remote views while it is unchanged: that is neither a
/// local edit nor a remote removal, and nothing is pushed (two Macs pushing their own paths would swap them). Once the
/// value is edited here, or the account's copy carries another one, the mark goes and the field syncs like any other.
/// Without a mark nothing is seeded. dropNames: seeded names the account's copy lacks (kept out of the pushed fields).
- (void)keyPathTreatmentForItemID:(NSString *)itemID favorite:(NSDictionary *)favorite remote:(SPSyncRemoteItem *)r plan:(SPSyncPlan *)plan keyed:(BOOL *)keyed seed:(NSDictionary **)seed
{
	if (!_keyFiles) return;
	NSString *path = favorite ? [SPSyncKeyFiles keyPathForFavorite:favorite] : nil;
	if (plan.syncPasswords) {
		BOOL remoteKey = r.status == SPSyncRemoteLive && [r.payload[@"keyFile"] isKindOfClass:[NSString class]];
		BOOL baseKey = [_state.items[itemID][@"base"][@"keyFile"] isKindOfClass:[NSString class]];
		if ((path && _localKeyIDByPath[path]) || remoteKey || baseKey) { *keyed = YES; plan.keyPathsStripped[itemID] = @{}; return; }
	}
	NSDictionary *mark = plan.keyPathsStripped[itemID];
	if (!mark) return;
	if (r.status == SPSyncRemoteUndecryptable && favorite) return; // frozen: the mark waits until the item can be read
	if (!favorite || r.status != SPSyncRemoteLive) { [plan.keyPathsStripped removeObjectForKey:itemID]; return; }
	NSMutableDictionary *kept = [NSMutableDictionary dictionary];
	for (NSString *name in [SPSyncKeyFiles keyPathFieldNames]) {
		if (!favorite[name]) continue;
		id value = SPSyncJSONValue(favorite[name]);
		if (!mark.count || [mark[name] isEqual:value]) kept[name] = value; // first pass after keyed, or still unchanged
	}
	if (kept.count) { plan.keyPathsStripped[itemID] = kept; *seed = kept; }
	else [plan.keyPathsStripped removeObjectForKey:itemID];
}

/// The view of fields used in the merge: key path entries removed (keyed) or the seed's missing ones added.
- (NSDictionary *)fields:(NSDictionary *)fields keyed:(BOOL)keyed seed:(NSDictionary *)seed
{
	if (!fields) return fields;
	if (keyed) return [self fields:fields without:[NSSet setWithArray:[SPSyncKeyFiles keyPathFieldNames]]];
	if (!seed.count) return fields;
	NSMutableDictionary *m = [fields mutableCopy];
	for (NSString *name in seed) if (!m[name]) m[name] = seed[name];
	return m;
}

- (NSDictionary *)fields:(NSDictionary *)fields without:(NSSet *)names
{
	if (!fields || !names.count) return fields;
	NSMutableDictionary *m = [fields mutableCopy];
	[m removeObjectsForKeys:names.allObjects];
	return m;
}

/// A keyfile payload is one of the account's Default Keys (with its place in the list, defaultOrder).
static BOOL SPSyncIsDefaultKey(NSDictionary *payload)
{
	id flag = payload[@"defaultKey"];
	return [flag respondsToSelector:@selector(boolValue)] && [flag boolValue];
}

/// Two keyfile payloads carry the same key (macPath is per Mac and not compared).
static BOOL SPSyncSameKey(NSDictionary *a, NSDictionary *b)
{
	for (NSString *k in @[@"name", @"content", @"passphrase"]) if (!SPSyncSame(a[k], b[k])) return NO;
	if (SPSyncIsDefaultKey(a) != SPSyncIsDefaultKey(b)) return NO;
	return !SPSyncIsDefaultKey(a) || [a[@"defaultOrder"] integerValue] == [b[@"defaultOrder"] integerValue];
}

static NSString *SPSyncPassphraseKey(NSString *path) { return [@"SSH\n" stringByAppendingString:path]; }

- (NSString *)passphraseForKeyPath:(NSString *)path
{
	@synchronized (_state.secretsLock) { return _state.secrets[SPSyncPassphraseKey(path)]; }
}

/// Plans the keyfile items for the key files this Mac's favorites use (pushing new/changed ones), and deletes every
/// keyfile item while "Favorites and passwords" is off.
- (void)planLocalKeyFilesInto:(SPSyncPlan *)plan remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote mergeBase:(NSDictionary *)mergeBase
                   localByKey:(NSDictionary *)localByKey takenIDs:(NSMutableSet *)takenIDs
{
	_localKeyIDByPath = [NSMutableDictionary dictionary];
	plan.keyIDByPath = [_state.itemIDByKeyPath mutableCopy];
	plan.keyPathsStripped = [_state.keyPathsStripped mutableCopy] ?: [NSMutableDictionary dictionary];
	if (!_keyFiles) return;

	if (!plan.syncPasswords) {
		NSMutableSet *known = [NSMutableSet set];
		for (NSString *itemID in remote) if ([remote[itemID].kind isEqualToString:SPSyncKindKeyFile]) [known addObject:itemID];
		for (NSString *itemID in _state.items) if ([_state.items[itemID][@"kind"] isEqual:SPSyncKindKeyFile]) [known addObject:itemID];
		for (NSString *itemID in [known.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
			SPSyncRemoteItem *r = remote[itemID];
			if (r.status == SPSyncRemoteLive) [self plan:plan push:itemID kind:SPSyncKindKeyFile payload:nil remote:r];
			else if (r.status != SPSyncRemoteUndecryptable) [plan.drops addObject:itemID];
		}
		[plan.keyIDByPath removeAllObjects];
		return;
	}

	// The key files the favorites use (a key that is also one of the Default Keys is that item, planned with the list)
	NSMutableArray<NSString *> *paths = [NSMutableArray array];
	for (NSString *key in [localByKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		NSString *path = [SPSyncKeyFiles keyPathForFavorite:localByKey[key]];
		if (path && ![paths containsObject:path]) [paths addObject:path];
	}
	[self planDefaultKeysInto:plan remote:remote mergeBase:mergeBase favoritePaths:[NSSet setWithArray:paths] takenIDs:takenIDs];

	for (NSString *path in paths) {
		if (_localKeyIDByPath[path]) continue; // one of the Default Keys
		NSMutableDictionary *payload = [[_keyFiles payloadForKeyPath:path passphrase:[self passphraseForKeyPath:path]] mutableCopy];
		if (!payload) continue; // unreadable: the favorite keeps what was synced
		payload[@"defaultKey"] = @NO; // a key file only (no longer one of the Default Keys, if it was)
		[payload removeObjectForKey:@"defaultOrder"];

		NSString *itemID = plan.keyIDByPath[path];
		SPSyncRemoteItem *r = itemID ? remote[itemID] : nil;
		if (r.status == SPSyncRemoteDeleted) { [plan.drops addObject:itemID]; itemID = nil; r = nil; } // gone elsewhere: send it again as a new item
		if (!itemID) {
			do { itemID = SPSyncNewItemID(); } while ([takenIDs containsObject:itemID]);
			[takenIDs addObject:itemID];
			plan.keyIDByPath[path] = itemID;
			r = nil;
		}
		_localKeyIDByPath[path] = itemID;
		if (r.status == SPSyncRemoteUndecryptable) continue; // frozen
		if (r.status == SPSyncRemoteLive) {
			NSDictionary *base = mergeBase[itemID];
			if (!base || !SPSyncSameKey(r.payload, base) || SPSyncSameKey(payload, r.payload)) {
				plan.merged[itemID] = r.payload; // changed elsewhere (it wins, applied with the connection) or unchanged
			} else {
				NSMutableDictionary *merged = [r.payload mutableCopy];
				[merged addEntriesFromDictionary:payload];
				if (!SPSyncIsDefaultKey(merged)) [merged removeObjectForKey:@"defaultOrder"];
				plan.merged[itemID] = merged;
				[self plan:plan push:itemID kind:SPSyncKindKeyFile payload:merged remote:r];
			}
		} else {
			plan.merged[itemID] = payload;
			[self plan:plan push:itemID kind:SPSyncKindKeyFile payload:payload remote:r];
		}
	}
}

#pragma mark Default Keys

/**
 * The Default Keys list (Settings ▸ SSH Keys) is one list for the whole account: each key is a keyfile item with
 * "defaultKey": true and its place, "defaultOrder". Against the ids this Mac knew at its last sync
 * (state.defaultKeyItemIDs): a key deleted elsewhere (or no longer a default key) leaves the list; a key removed here
 * is deleted from the account (unless a favorite still uses that file as its key file: it stays as that); a key added
 * elsewhere joins the list (written to Keys/ unless an identical file is already listed or at its macPath; never into
 * ~/.ssh); a key added here is sent. The account's order is taken unless the list was reordered here. A listed key
 * whose file is gone stays listed and its item is left as it is.
 */
- (void)planDefaultKeysInto:(SPSyncPlan *)plan remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote mergeBase:(NSDictionary *)mergeBase
              favoritePaths:(NSSet<NSString *> *)favoritePaths takenIDs:(NSMutableSet *)takenIDs
{
	plan.defaultKeyRemovals = [NSMutableSet set];
	if (![_store respondsToSelector:@selector(defaultSSHKeyPaths)] || ![_store respondsToSelector:@selector(applyDefaultSSHKeyPaths:ifUnchangedSince:)]) return;
	NSArray<NSString *> *read = [_store defaultSSHKeyPaths] ?: @[];
	plan.defaultKeyPathsAsRead = read;
	NSMutableArray<NSString *> *list = [read mutableCopy];
	NSSet<NSString *> *known = [NSSet setWithArray:_state.defaultKeyItemIDs ?: @[]];
	NSMutableDictionary<NSString *, NSString *> *idByPath = plan.keyIDByPath;
	NSString *(^listedPathOf)(NSString *) = ^NSString *(NSString *itemID) {
		for (NSString *path in list) if ([idByPath[path] isEqualToString:itemID]) return path;
		return nil;
	};
	BOOL (^isLiveDefault)(SPSyncRemoteItem *) = ^BOOL(SPSyncRemoteItem *r) {
		return r.status == SPSyncRemoteLive && [r.kind isEqualToString:SPSyncKindKeyFile] && SPSyncIsDefaultKey(r.payload);
	};

	// Deleted elsewhere, or no longer a default key: it leaves the list
	for (NSString *itemID in [known.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
		SPSyncRemoteItem *r = remote[itemID];
		if (r.status == SPSyncRemoteUndecryptable || isLiveDefault(r)) continue;
		NSString *path = listedPathOf(itemID);
		if (path) [list removeObject:path];
		if (r.status != SPSyncRemoteLive) {
			[plan.drops addObject:itemID];
			for (NSString *p in [idByPath allKeysForObject:itemID]) [idByPath removeObjectForKey:p];
		}
	}

	// Removed here: deleted from the account (kept as a key file while a favorite uses it)
	for (NSString *itemID in [known.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
		SPSyncRemoteItem *r = remote[itemID];
		if (!isLiveDefault(r) || listedPathOf(itemID)) continue;
		BOOL usedByFavorite = NO;
		for (NSString *p in [idByPath allKeysForObject:itemID]) if ([favoritePaths containsObject:p]) usedByFavorite = YES;
		if (usedByFavorite) continue; // the favorites' loop sends it as a key file only
		[self plan:plan push:itemID kind:SPSyncKindKeyFile payload:nil remote:r];
		[plan.defaultKeyRemovals addObject:itemID];
		for (NSString *p in [idByPath allKeysForObject:itemID]) [idByPath removeObjectForKey:p];
	}

	// Added elsewhere: joins the list in the account's order (an identical key already listed here is that key)
	NSMutableArray<NSString *> *remoteDefaults = [NSMutableArray array];
	for (NSString *itemID in remote) if (isLiveDefault(remote[itemID])) [remoteDefaults addObject:itemID];
	NSInteger (^orderOf)(NSString *) = ^NSInteger(NSString *itemID) { return [remote[itemID].payload[@"defaultOrder"] integerValue]; };
	[remoteDefaults sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
		NSInteger oa = orderOf(a), ob = orderOf(b);
		return oa < ob ? NSOrderedAscending : oa > ob ? NSOrderedDescending : [a compare:b];
	}];
	for (NSString *itemID in remoteDefaults) {
		if ([known containsObject:itemID] || listedPathOf(itemID)) continue;
		NSDictionary *payload = remote[itemID].payload;
		NSString *adopted = nil;
		for (NSString *path in list) {
			NSString *otherID = idByPath[path];
			if (otherID && isLiveDefault(remote[otherID])) continue;
			if ([_keyFiles path:path holdsKeyOfPayload:payload]) { adopted = path; break; }
		}
		if (adopted) { idByPath[adopted] = itemID; continue; }
		NSString *path = [_keyFiles localPathForPayload:payload];
		if (!path) continue; // can't be written now: next time
		[list removeObject:path];
		NSUInteger at = list.count;
		for (NSUInteger i = 0; i < list.count; i++) {
			NSString *otherID = idByPath[list[i]];
			if (otherID && isLiveDefault(remote[otherID]) && orderOf(otherID) > orderOf(itemID)) { at = i; break; }
		}
		[list insertObject:path atIndex:at];
		for (NSString *p in [idByPath allKeysForObject:itemID]) [idByPath removeObjectForKey:p];
		idByPath[path] = itemID;
		[self adoptPassphraseOf:payload forKeyPath:path];
	}

	// The account's order, unless the list was reordered here
	BOOL reorderedHere = NO;
	NSInteger lastBaseOrder = NSIntegerMin;
	for (NSString *path in read) {
		NSDictionary *base = idByPath[path] ? mergeBase[idByPath[path]] : nil;
		if (!base || !SPSyncIsDefaultKey(base)) continue;
		NSInteger order = [base[@"defaultOrder"] integerValue];
		if (order < lastBaseOrder) { reorderedHere = YES; break; }
		lastBaseOrder = order;
	}
	if (!reorderedHere) {
		NSMutableArray *ordered = [NSMutableArray array], *rest = [NSMutableArray array];
		for (NSString *path in list) [(idByPath[path] && isLiveDefault(remote[idByPath[path]]) ? ordered : rest) addObject:path];
		[ordered sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSString *a, NSString *b) {
			NSInteger oa = orderOf(idByPath[a]), ob = orderOf(idByPath[b]);
			return oa < ob ? NSOrderedAscending : oa > ob ? NSOrderedDescending : NSOrderedSame;
		}];
		[list setArray:[ordered arrayByAddingObjectsFromArray:rest]];
	}

	// Each listed key, sent with its place
	NSMutableArray<NSString *> *ids = [NSMutableArray array];
	for (NSUInteger i = 0; i < list.count; i++) {
		NSString *path = list[i];
		NSString *itemID = idByPath[path];
		SPSyncRemoteItem *r = itemID ? remote[itemID] : nil;
		NSMutableDictionary *payload = [[_keyFiles payloadForKeyPath:path passphrase:[self passphraseForKeyPath:path]] mutableCopy];
		if (!payload) { // the file is gone: listed still, its item left as it is
			if (itemID) {
				_localKeyIDByPath[path] = itemID;
				[ids addObject:itemID];
				if (r.status == SPSyncRemoteLive) plan.merged[itemID] = r.payload;
			}
			continue;
		}
		payload[@"defaultKey"] = @YES;
		payload[@"defaultOrder"] = @(i);
		if (r.status == SPSyncRemoteDeleted) { [plan.drops addObject:itemID]; itemID = nil; r = nil; }
		if (!itemID) {
			do { itemID = SPSyncNewItemID(); } while ([takenIDs containsObject:itemID]);
			[takenIDs addObject:itemID];
			idByPath[path] = itemID;
		}
		_localKeyIDByPath[path] = itemID;
		[ids addObject:itemID];
		if (r.status == SPSyncRemoteUndecryptable) continue; // frozen
		if (r.status != SPSyncRemoteLive) {
			plan.merged[itemID] = payload;
			[self plan:plan push:itemID kind:SPSyncKindKeyFile payload:payload remote:r];
			continue;
		}
		NSDictionary *base = mergeBase[itemID];
		if (SPSyncSameKey(payload, r.payload)) {
			plan.merged[itemID] = r.payload;
		} else if (base && SPSyncSameKey(payload, base) && !SPSyncSameKey(r.payload, base)) {
			// Changed elsewhere only: its passphrase and key are taken (a changed key is written to Keys/, never over the file here)
			if (![_keyFiles path:path holdsKeyOfPayload:r.payload]) {
				NSString *newPath = [_keyFiles localPathForPayload:r.payload];
				if (newPath && ![newPath isEqualToString:path]) {
					[idByPath removeObjectForKey:path];
					[_localKeyIDByPath removeObjectForKey:path];
					list[i] = newPath;
					idByPath[newPath] = itemID;
					_localKeyIDByPath[newPath] = itemID;
					path = newPath;
				}
			}
			[self adoptPassphraseOf:r.payload forKeyPath:path];
			plan.merged[itemID] = r.payload;
		} else {
			NSMutableDictionary *merged = [r.payload mutableCopy];
			[merged addEntriesFromDictionary:payload];
			plan.merged[itemID] = merged;
			[self plan:plan push:itemID kind:SPSyncKindKeyFile payload:merged remote:r];
		}
	}
	plan.defaultKeyPaths = list;
	plan.defaultKeyIDs = ids;
}

/// Takes a synced key's passphrase for the file at path (the SSH tunnel asks the Keychain's "SSH" item for it).
- (void)adoptPassphraseOf:(NSDictionary *)payload forKeyPath:(NSString *)path
{
	NSString *passphrase = [payload[@"passphrase"] isKindOfClass:[NSString class]] ? payload[@"passphrase"] : @"";
	@synchronized (_state.secretsLock) {
		NSString *key = SPSyncPassphraseKey(path);
		if (passphrase.length && ![_state.secrets[key] isEqualToString:passphrase]) _state.secrets[key] = passphrase;
		else if (!passphrase.length && _state.secrets[key]) [_state.secrets removeObjectForKey:key];
	}
}

/// After the connections are merged: records arrived keyfile items and deletes the ones no favorite uses any more.
- (void)finishKeyFilesPlan:(SPSyncPlan *)plan remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote mergeBase:(NSDictionary *)mergeBase hasFrozenConnections:(BOOL)frozen
{
	if (!_keyFiles || !plan.syncPasswords) return;
	NSMutableSet *used = [NSMutableSet setWithArray:_localKeyIDByPath.allValues];
	for (NSDictionary *merged in plan.merged.allValues) if ([merged[@"keyFile"] isKindOfClass:[NSString class]]) [used addObject:merged[@"keyFile"]];
	for (NSString *itemID in [remote.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		SPSyncRemoteItem *r = remote[itemID];
		if (![r.kind isEqualToString:SPSyncKindKeyFile] || r.status != SPSyncRemoteLive || plan.merged[itemID]) continue;
		if ([plan.defaultKeyRemovals containsObject:itemID]) continue;
		// The Default Keys are decided with the list (planDefaultKeysInto:), never here
		BOOL defaultKey = SPSyncIsDefaultKey(r.payload);
		if (!frozen && !defaultKey && ![used containsObject:itemID] && mergeBase[itemID]) { // ours before, nothing refers to it now
			[self plan:plan push:itemID kind:SPSyncKindKeyFile payload:nil remote:r];
			for (NSString *path in [plan.keyIDByPath allKeysForObject:itemID]) [plan.keyIDByPath removeObjectForKey:path];
		} else {
			plan.merged[itemID] = r.payload;
		}
	}
}

/// Points the favorite at a file on this Mac that holds the key of its merged keyFile item (writing it to Keys/ if
/// needed) and adopts the key's passphrase. A favorite that already uses a file with that content keeps its path.
- (NSDictionary *)favorite:(NSDictionary *)result withSyncedKeyOf:(NSDictionary *)merged remote:(NSDictionary<NSString *, SPSyncRemoteItem *> *)remote plan:(SPSyncPlan *)plan
{
	id keyID = merged[@"keyFile"];
	if (![keyID isKindOfClass:[NSString class]]) return result;
	SPSyncRemoteItem *r = remote[keyID];
	NSDictionary *payload = plan.merged[keyID] ?: (r.status == SPSyncRemoteLive ? r.payload : nil);
	if (!payload || (r && ![r.kind isEqualToString:SPSyncKindKeyFile])) return result;
	NSString *current = [SPSyncKeyFiles keyPathForFavorite:result];
	NSString *path = (current && [_keyFiles path:current holdsKeyOfPayload:payload]) ? current : [_keyFiles localPathForPayload:payload];
	if (!path) return result;
	for (NSString *other in [plan.keyIDByPath allKeysForObject:keyID]) if (![other isEqualToString:path]) [plan.keyIDByPath removeObjectForKey:other];
	plan.keyIDByPath[path] = keyID;
	NSString *passphrase = [payload[@"passphrase"] isKindOfClass:[NSString class]] ? payload[@"passphrase"] : @"";
	if (passphrase.length) {
		@synchronized (_state.secretsLock) {
			if (![_state.secrets[SPSyncPassphraseKey(path)] isEqualToString:passphrase]) _state.secrets[SPSyncPassphraseKey(path)] = passphrase;
		}
	}
	return [path isEqualToString:current] ? result : [SPSyncKeyFiles favorite:result withKeyPath:path];
}

- (NSArray *)tree:(NSArray *)tree withoutConnections:(NSSet *)ids
{
	NSMutableArray *out = [NSMutableArray array];
	for (id node in tree) {
		if (![node isKindOfClass:[NSDictionary class]]) { [out addObject:node]; continue; }
		if ([node[@"connection"] isKindOfClass:[NSString class]]) { if (![ids containsObject:node[@"connection"]]) [out addObject:node]; continue; }
		if ([node[@"children"] isKindOfClass:[NSArray class]]) {
			NSMutableDictionary *m = [node mutableCopy];
			m[@"children"] = [self tree:node[@"children"] withoutConnections:ids];
			[out addObject:m];
		} else [out addObject:node];
	}
	return out;
}

- (void)collectConnectionIDs:(NSArray *)tree into:(NSMutableSet *)ids
{
	if (![tree isKindOfClass:[NSArray class]]) return;
	for (NSDictionary *node in tree) {
		if (![node isKindOfClass:[NSDictionary class]]) continue;
		if ([node[@"connection"] isKindOfClass:[NSString class]]) [ids addObject:node[@"connection"]];
		else [self collectConnectionIDs:node[@"children"] into:ids];
	}
}

- (void)plan:(SPSyncPlan *)plan push:(NSString *)itemID kind:(NSString *)kind payload:(NSDictionary *)payload remote:(SPSyncRemoteItem *)r
{
	SPSyncPush *p = [[SPSyncPush alloc] init];
	p.itemID = itemID; p.kind = kind; p.payload = payload;
	p.ifMatch = (r && r.status != SPSyncRemoteMissing) ? r.version : 0;
	[plan.pushes addObject:p];
}

/// Removes a favorite or a folder, or changes a value of an existing favorite.
- (BOOL)isDestructiveFrom:(NSDictionary *)old to:(NSDictionary *)new
{
	NSDictionary *before = [SPSyncPayloads favoritesByLocalKeyInSection:old], *after = [SPSyncPayloads favoritesByLocalKeyInSection:new];
	for (NSString *key in before) {
		NSDictionary *a = before[key], *b = after[key];
		if (!b) return YES;
		for (NSString *field in a) if (!SPSyncSame(a[field], b[field])) return YES;
	}
	NSMutableSet *oldFolders = [NSMutableSet set], *newFolders = [NSMutableSet set];
	[self collectFolders:old prefix:@"" into:oldFolders];
	[self collectFolders:new prefix:@"" into:newFolders];
	return ![oldFolders isSubsetOfSet:newFolders];
}

- (void)collectFolders:(NSDictionary *)node prefix:(NSString *)prefix into:(NSMutableSet *)paths
{
	for (NSDictionary *child in node[@"Children"]) {
		if (![child isKindOfClass:[NSDictionary class]] || ![child[@"Children"] isKindOfClass:[NSArray class]]) continue;
		NSString *path = [NSString stringWithFormat:@"%@/%@", prefix, child[@"Name"]];
		[paths addObject:path];
		[self collectFolders:child prefix:path into:paths];
	}
}

#pragma mark Push

- (BOOL)push:(NSArray<SPSyncPush *> *)pushes remote:(NSMutableDictionary<NSString *, SPSyncRemoteItem *> *)remote
   mergeBase:(NSMutableDictionary *)mergeBase localRef:(NSMutableDictionary *)localRef conflicts:(BOOL *)conflicts error:(NSError **)error
{
	for (SPSyncPush *p in pushes) {
		if (p.requiresSettingOff) { // settings are pushed first: this sees this round's settings PUT (or its 409)
			SPSyncRemoteItem *settings = remote[SPSyncSettingsItemID];
			if (settings.status != SPSyncRemoteLive || [settings.payload[p.requiresSettingOff] boolValue]) continue;
		}
		NSError *e = nil;
		NSDictionary *answer;
		if (p.payload) {
			if (![NSJSONSerialization isValidJSONObject:p.payload]) {
				if (error) *error = SPSyncEngineError(SPSyncErrorBadPayload, NSLocalizedString(@"A favorite couldn't be encoded for sync.", @"sync: bad payload"));
				return NO;
			}
			NSData *json = [NSJSONSerialization dataWithJSONObject:p.payload options:NSJSONWritingSortedKeys error:NULL];
			NSString *ciphertext = json ? [SPSyncCrypto encryptPayload:json vaultKey:_vaultKey itemID:p.itemID kind:p.kind] : nil;
			if (!ciphertext) {
				if (error) *error = SPSyncEngineError(SPSyncErrorBadPayload, NSLocalizedString(@"A favorite couldn't be encrypted for sync.", @"sync: encrypt failed"));
				return NO;
			}
			if (ciphertext.length > SPSyncMaxCiphertext) { _undecryptable++; continue; } // too large: skipped, reported, retried next pass
			answer = [_api putItemWithID:p.itemID kind:p.kind ciphertext:ciphertext ifMatch:p.ifMatch error:&e];
		} else {
			answer = [_api deleteItemWithID:p.itemID ifMatch:p.ifMatch error:&e];
			if (!answer && e.code == 404) answer = @{}; // already gone
		}

		if (answer) {
			SPSyncRemoteItem *r = remote[p.itemID] ?: [[SPSyncRemoteItem alloc] init];
			if (p.payload && [p.kind isEqualToString:SPSyncKindSettings]) [self adoptEpochsWrittenIn:p.payload over:r.status == SPSyncRemoteLive ? r.payload : nil];
			r.kind = p.kind;
			remote[p.itemID] = r;
			if (p.payload) {
				r.version = [answer[@"version"] longLongValue]; r.status = SPSyncRemoteLive; r.payload = p.payload;
				mergeBase[p.itemID] = p.payload;
				_state.items[p.itemID] = @{@"kind": p.kind, @"version": @(r.version), @"base": p.payload};
			} else {
				r.status = SPSyncRemoteDeleted; r.payload = nil;
				if (answer[@"version"]) r.version = [answer[@"version"] longLongValue];
				[self forgetItem:p.itemID mergeBase:mergeBase localRef:localRef];
			}
			continue;
		}
		if (e.code == 409 && [e.userInfo[SPSyncServerErrorKey] isEqual:@"conflict"]) {
			NSDictionary *item = SPSyncDict(e.userInfo[SPSyncConflictItemKey]);
			SPSyncRemoteItem *r;
			if (item) {
				NSMutableDictionary *full = [item mutableCopy];
				if (!full[@"id"]) full[@"id"] = p.itemID;
				r = [self remoteItemFromServerItem:full];
				if (r.status == SPSyncRemoteUndecryptable) _undecryptable++;
			} else { // If-Match != 0 on an item the server doesn't have: create it next round
				r = [[SPSyncRemoteItem alloc] init];
				r.kind = p.kind; r.status = SPSyncRemoteMissing; r.version = 0;
			}
			remote[p.itemID] = r;
			*conflicts = YES;
			continue;
		}
		if (e.code == 400 && [p.kind isEqualToString:SPSyncKindQueryFavorite] && [e.userInfo[SPSyncServerErrorKey] isEqual:@"invalid-request"]) {
			continue; // a server that doesn't take query favorites yet: they wait (nothing recorded), tried again next pass
		}
		if (error) *error = e; // vault-reset, bad-refresh, network…: stop; what was pushed is recorded in state
		return NO;
	}
	return YES;
}

#pragma mark Delegate (main thread)

- (SPSyncDeletionAnswer)askDeleteNames:(NSArray *)names total:(NSUInteger)total
{
	id<SPSyncEngineDelegate> delegate = self.delegate;
	if (!delegate) return SPSyncDeletionAnswerKeep;
	__block SPSyncDeletionAnswer answer = SPSyncDeletionAnswerKeep;
	void (^ask)(void) = ^{
		if ([delegate respondsToSelector:@selector(syncEngine:answerForDeletingFavoriteNames:ofTotal:)]) {
			answer = [delegate syncEngine:self answerForDeletingFavoriteNames:names ofTotal:total];
		} else {
			answer = [delegate syncEngine:self shouldDeleteFavoriteNames:names ofTotal:total] ? SPSyncDeletionAnswerRemove : SPSyncDeletionAnswerKeep;
		}
	};
	if ([NSThread isMainThread]) ask(); else dispatch_sync(dispatch_get_main_queue(), ask);
	return answer;
}

- (BOOL)askRemoveNames:(NSArray *)names total:(NSUInteger)total
{
	id<SPSyncEngineDelegate> delegate = self.delegate;
	if (!delegate) return NO; // nobody to ask: restore, never a silent mass deletion
	__block BOOL answer = NO;
	void (^ask)(void) = ^{ answer = [delegate syncEngine:self shouldRemoveFavoriteNames:names fromAccountOfTotal:total]; };
	if ([NSThread isMainThread]) ask(); else dispatch_sync(dispatch_get_main_queue(), ask);
	return answer;
}

- (SPSyncFirstSyncChoice)askFirstSyncWithLocalCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount
{
	id<SPSyncEngineDelegate> delegate = self.delegate;
	if (!delegate) return SPSyncFirstSyncChoiceMerge;
	__block SPSyncFirstSyncChoice answer = SPSyncFirstSyncChoiceMerge;
	void (^ask)(void) = ^{ answer = [delegate syncEngineFirstSyncChoice:self localCount:localCount accountCount:accountCount]; };
	if ([NSThread isMainThread]) ask(); else dispatch_sync(dispatch_get_main_queue(), ask);
	return answer;
}

@end
