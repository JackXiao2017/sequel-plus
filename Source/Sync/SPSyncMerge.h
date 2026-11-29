//
//  SPSyncMerge.h
//  Sequel Plus
//
//  Pure three-way merge (Foundation only) for sync: connection fields with per-field times, the layout tree and
//  query scripts.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSyncMerge : NSObject

/// Flat field merge. A key changed on one side only (vs base; removal counts) takes that side; changed on both to
/// different values takes the later time (a missing time is 0), ties go to remote. mergedTimes gets a time for EVERY key
/// of the base/local/remote union, removed keys included (the removal time): callers keep a fieldTimes entry for keys
/// they remove, so a newer removal beats an older edit on the next pass (extra fieldTimes entries are allowed).
+ (NSDictionary *)mergeFieldsWithBase:(nullable NSDictionary *)base
                                local:(NSDictionary *)local localTimes:(nullable NSDictionary *)localTimes
                               remote:(NSDictionary *)remote remoteTimes:(nullable NSDictionary *)remoteTimes
                          mergedTimes:(NSDictionary * _Nullable * _Nullable)mergedTimes;

/// Layout tree merge: folder {"name","expanded","children"}, connection {"connection": id}.
+ (NSArray *)mergeLayoutWithBase:(nullable NSArray *)base local:(NSArray *)local remote:(NSArray *)remote liveItemIDs:(NSSet *)liveItemIDs;

/// YES when the local script wins (strictly later edit; ties go to remote).
+ (BOOL)scriptWinnerLocal:(nullable NSString *)local localEditedAt:(long long)localEditedAt
                   remote:(nullable NSString *)remote remoteEditedAt:(long long)remoteEditedAt;

@end

NS_ASSUME_NONNULL_END
