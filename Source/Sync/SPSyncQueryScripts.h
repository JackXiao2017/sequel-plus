//
//  SPSyncQueryScripts.h
//  Sequel Plus
//
//  Query scripts <-> queryscript items ({schema, connection, text, editedAt}), for SPSyncEngine. Runs after a pass round
//  applied the favorites (so a cancelled or declined pass never touches scripts): merges each favorite's script with
//  its item, writes arrived scripts (posting SPQueryScriptDidChangeExternallyNotification), backs up the text a
//  both-sides edit loses, and says what to push. The engine owns the remote view and the pushes.
//

#import <Foundation/Foundation.h>
#import "SPSyncEngine.h"

@class SPSyncBackups;

NS_ASSUME_NONNULL_BEGIN

/// What one round decided for the queryscript items.
__attribute__((visibility("default")))
@interface SPSyncQueryScriptsPlan : NSObject
/// item id → payload to PUT, or NSNull to DELETE.
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, id> *pushes;
/// item id → the payload this Mac and the server converge on (the new base of a live item).
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, NSDictionary *> *merged;
/// Items to forget (gone on the server and not wanted here).
@property (nonatomic, strong, readonly) NSMutableSet<NSString *> *drops;
/// script key → item id, after this round.
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, NSString *> *itemIDByScriptKey;
@end

__attribute__((visibility("default")))
@interface SPSyncQueryScripts : NSObject

/// YES when the store implements -scriptForKey:, -setScript:forKey: and -scriptKeyForLocalKey:.
+ (BOOL)storeSyncsScripts:(id<SPSyncLocalStore>)store;

- (instancetype)initWithStore:(id<SPSyncLocalStore>)store backups:(SPSyncBackups *)backups;

/// One round. scriptsOn NO: every queryscript item is deleted (live) or forgotten, local scripts are left alone.
/// accountScriptsOff: the server's settings say syncQueryScripts == NO; a deleted item then never empties a script
/// (it was removed because scripts were switched off, not emptied).
/// connectionIDByLocalKey: the favorites on this Mac now → their connection item ids. liveConnectionIDs: connection
/// items that still exist (merged this round, or frozen). remotePayloads: live queryscript items; deletedIDs /
/// frozenIDs (undecryptable, never touched) / knownIDs (every queryscript id the engine knows of); bases: id → base
/// payload. takenIDs: ids a new item must not use. now: ms since 1970 (a local edit without a time counts as now).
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
                                          now:(long long)now;

@end

NS_ASSUME_NONNULL_END
