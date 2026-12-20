//
//  SPSyncPayloads.h
//  Sequel Plus
//
//  Pure data mapping between the Favorites.plist section (group {Name, IsExpanded, Children}, MySQL favorites with a
//  numeric "id" and no "engine", PostgreSQL favorites with engine = postgresql and "postgresFavoriteID") and the sync
//  payloads: connection "fields" (the favorite minus its local identity) and the "layout" tree
//  (folder {"name","expanded","children":[...]}, connection {"connection":"<item id>"}). The layout payload also lists
//  its expanded folders' paths (names joined by "/") in a top-level "expanded": Sequel Plus for Android keeps only that
//  list (its folders carry no "expanded"), so a folder without its own flag takes it from there.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSyncPayloads : NSObject

/// "mysql:<id>" or "postgresql:<uuid>"; nil when the favorite has no local identity.
+ (nullable NSString *)localKeyForFavorite:(NSDictionary *)favorite;

/// Every favorite leaf of the section (nested groups included) keyed by its local key.
+ (NSDictionary<NSString *, NSDictionary *> *)favoritesByLocalKeyInSection:(NSDictionary *)section;

/// The favorite minus "id" / "postgresFavoriteID".
+ (NSDictionary *)fieldsFromFavorite:(NSDictionary *)favorite;

/// The favorite dictionary for synced fields. MySQL (no/other engine): keeps the numeric id of existingLocalKey or makes
/// a new one; PostgreSQL: the UUID of existingLocalKey or the item id.
+ (NSDictionary *)favoriteFromFields:(NSDictionary *)fields itemID:(NSString *)itemID existingLocalKey:(nullable NSString *)existingLocalKey;

/// A new MySQL favorite id, made as -[SPConnectionController _createNewFavoriteID] does (an NSNumber).
+ (NSNumber *)newMySQLFavoriteID;

/// The layout "tree" (array of nodes) of the section; favorites without an item id are left out.
+ (NSArray *)layoutTreeFromSection:(NSDictionary *)section itemIDForLocalKey:(NSDictionary<NSString *, NSString *> *)itemIDForLocalKey;

/// A section for a layout tree. Name/IsExpanded (and other keys) come from previousSection; favorites that the tree
/// doesn't reference are appended at the root (ordered by item id) so nothing is dropped.
+ (NSDictionary *)sectionFromLayoutTree:(NSArray *)tree favoritesByItemID:(NSDictionary<NSString *, NSDictionary *> *)favoritesByItemID previousSection:(nullable NSDictionary *)previousSection;

/// The paths (names joined by "/") of the tree's expanded folders, parents before children.
+ (NSArray<NSString *> *)expandedFolderPathsInTree:(NSArray *)tree;

/// The tree with "expanded" set on each folder that lacks it: YES when its path is in expandedPaths.
+ (NSArray *)layoutTree:(NSArray *)tree withExpandedFolderPaths:(nullable NSArray *)expandedPaths;

/// Lowercase "engine|host|port|user|sshHost|name" (engine "mysql" when absent) for matching favorites across devices.
+ (NSString *)matchSignatureForFields:(NSDictionary *)fields;

@end

NS_ASSUME_NONNULL_END
