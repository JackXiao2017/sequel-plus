//
//  SPSSHDefaultKeys.h
//  Sequel Plus
//
//  The Default Keys (Settings ▸ SSH Keys): the private key files an SSH connection without its own key file tries, in
//  order, before ssh's own ~/.ssh keys and the ssh-agent. Kept in the user defaults as paths; the list starts (once)
//  with ~/.ssh/id_rsa when that file exists. While Sync includes passwords the list is shared with the account's other
//  devices (SPSyncEngine). Thread-safe.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Posted (on the main thread, object: the list) after the list changes.
extern NSString * const SPSSHDefaultKeysDidChangeNotification __attribute__((visibility("default")));

__attribute__((visibility("default")))
@interface SPSSHDefaultKeys : NSObject

/// The app's list: the standard user defaults and ~/.ssh (while tests run: an empty list in memory, no ~/.ssh).
+ (instancetype)sharedKeys;

/// defaults nil: the list is kept in memory only.
- (instancetype)initWithDefaults:(nullable NSUserDefaults *)defaults sshDirectory:(NSString *)sshDirectory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// The keys' paths (tilde-expanded), in the order they're tried.
@property (readonly, copy) NSArray<NSString *> *paths;

- (void)setPaths:(NSArray<NSString *> *)paths;
/// Sets the list unless it changed since readPaths was read. NO = it changed meanwhile (nothing set).
- (BOOL)setPaths:(NSArray<NSString *> *)paths ifUnchangedSince:(NSArray<NSString *> *)readPaths;
/// Appends a key. NO when it's already listed.
- (BOOL)addPath:(NSString *)path;
- (void)removePath:(NSString *)path;
- (void)movePath:(NSString *)path toIndex:(NSUInteger)index;
/// A listed key changed (its passphrase): posts SPSSHDefaultKeysDidChangeNotification so it syncs.
- (void)noteKeysChanged;

/// ssh's own identity files in directory, in ssh's order: id_rsa, id_ecdsa, id_ecdsa_sk, id_ed25519, id_ed25519_sk,
/// id_xmss, id_dsa.
+ (NSArray<NSString *> *)standardIdentityPathsInDirectory:(NSString *)directory;

/**
 * The identity files an SSH tunnel passes with -i. A favorite's own key file: just it. Otherwise the default keys that
 * exist, in order, then the standard identities that exist (ssh stops trying its own once any -i is given, so they are
 * passed too), each once; none when no default key exists (ssh then chooses as it always did). The ssh-agent and
 * ~/.ssh/config keep working either way.
 */
+ (NSArray<NSString *> *)identityFilesForKeyFile:(nullable NSString *)keyFile defaultKeys:(NSArray<NSString *> *)defaultKeys
                              standardIdentities:(NSArray<NSString *> *)standardIdentities;
/// As above with this list and the standard identities in its ssh directory.
- (NSArray<NSString *> *)identityFilesForKeyFile:(nullable NSString *)keyFile;

/// YES when the file at path looks like a private key file (a regular file of at most 64 KB containing "PRIVATE KEY").
+ (BOOL)isPrivateKeyFileAtPath:(NSString *)path;

@end

NS_ASSUME_NONNULL_END
