//
//  SPSyncQueryFavorites.h
//  Sequel Plus
//
//  Query favorites <-> queryfavorite items ({schema, engine, name, query, order, editedAt}), one item per favorite of
//  the Query tab's Favorites menu, for SPSyncEngine (while the account's settings.syncQueryFavorites is on). Runs after
//  a pass round applied the favorites: per engine, merges the local list with the items, writes the list when it
//  changed (backing up a query a both-sides edit loses) and says what to push. The engine owns the remote view and the
//  pushes.
//

#import <Foundation/Foundation.h>
#import "SPSyncEngine.h"

@class SPSyncBackups;

NS_ASSUME_NONNULL_BEGIN

/// The engines whose query favorites sync, as in the payload's "engine".
extern __attribute__((visibility("default"))) NSString * const SPSyncQueryFavoriteEngineMySQL;      // @"mysql"
extern __attribute__((visibility("default"))) NSString * const SPSyncQueryFavoriteEnginePostgreSQL; // @"postgresql"

/// What one round decided for the queryfavorite items.
__attribute__((visibility("default")))
@interface SPSyncQueryFavoritesPlan : NSObject
/// item id → payload to PUT, or NSNull to DELETE.
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, id> *pushes;
/// item id → the payload this Mac and the server converge on.
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, NSDictionary *> *merged;
/// Items to forget (gone on the server and not wanted here).
@property (nonatomic, strong, readonly) NSMutableSet<NSString *> *drops;
@end

__attribute__((visibility("default")))
@interface SPSyncQueryFavorites : NSObject

/// YES when the store implements -queryFavoritesForEngine: and -applyQueryFavorites:forEngine:ifUnchangedSince:.
+ (BOOL)storeSyncsQueryFavorites:(id<SPSyncLocalStore>)store;

- (instancetype)initWithStore:(id<SPSyncLocalStore>)store backups:(SPSyncBackups *)backups;

/**
 * One round. on NO: every live item is deleted, the others forgotten; the lists here are left alone.
 * accountOff: the server's settings say syncQueryFavorites == NO, so a deleted item never removes a favorite (it went
 * because the account switched them off) and the favorite's item is made again.
 * Per engine, a favorite is its item when its name and query are the item's as last synced; else an item with the same
 * name (its query edited), else the same query (renamed); a new favorite with the name and query of an account item
 * this Mac hasn't synced yet joins that item. Changed on one side: that side wins; on both: per field, this Mac's edit
 * (made now) wins, and the query it replaces is backed up (name = item id). A removal loses to a name or query edit (not to a move); positions are
 * the order of the merged list.
 * remotePayloads: live queryfavorite items; deletedIDs / frozenIDs (undecryptable, never touched) / knownIDs (every
 * queryfavorite id the engine knows of); bases: id → base payload; takenIDs: ids a new item must not use; now: ms since 1970.
 */
- (SPSyncQueryFavoritesPlan *)planWithOn:(BOOL)on
                              accountOff:(BOOL)accountOff
                          remotePayloads:(NSDictionary<NSString *, NSDictionary *> *)remotePayloads
                              deletedIDs:(NSSet<NSString *> *)deletedIDs
                               frozenIDs:(NSSet<NSString *> *)frozenIDs
                                knownIDs:(NSSet<NSString *> *)knownIDs
                                   bases:(NSDictionary<NSString *, NSDictionary *> *)bases
                                takenIDs:(NSSet<NSString *> *)takenIDs
                                     now:(long long)now;

@end

NS_ASSUME_NONNULL_END
