//
//  SPSSHDefaultKeys.h
//  Sequel Plus
//
//  The SSH keys (Settings ▸ SSH Keys), kept as copies in Sequel Plus's own folder (keysDirectory: Data/SSH Keys):
//  the Default Keys (an ordered list of keys in the folder, tried for SSH connections set to Default Keys, before ssh's
//  own ~/.ssh keys and the ssh-agent) and the Other Keys (the folder's other keys, which a favorite can choose). Keys a
//  favorite uses that come through sync are written to the folder too. Once, the keys the favorites and the list
//  used elsewhere are copied in (-migrateOnceWithFavoritesSection:keychain:). While Sync includes passwords the
//  Default Keys are shared with the account's other devices (SPSyncEngine). Thread-safe.
//

#import <Foundation/Foundation.h>

@class SPKeychain;

NS_ASSUME_NONNULL_BEGIN

/// Posted (on the main thread, object: the list) after the list changes.
extern NSString * const SPSSHDefaultKeysDidChangeNotification __attribute__((visibility("default")));

__attribute__((visibility("default")))
@interface SPSSHDefaultKeys : NSObject

/// The app's keys: the standard user defaults, ~/.ssh and Data/SSH Keys (while tests run: an empty list in memory and
/// a temp folder, never the owner's).
+ (instancetype)sharedKeys;

/// defaults nil: the list is kept in memory only.
- (instancetype)initWithDefaults:(nullable NSUserDefaults *)defaults sshDirectory:(NSString *)sshDirectory keysDirectory:(NSString *)keysDirectory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Sequel Plus's own folder of keys.
@property (readonly, copy) NSString *keysDirectory;
@property (readonly, copy) NSString *sshDirectory;

/// The Default Keys' paths (tilde-expanded), in the order they're tried.
@property (readonly, copy) NSArray<NSString *> *paths;
/// The folder's keys that aren't Default Keys, by name.
- (NSArray<NSString *> *)otherKeyPaths;
/// Every key in the folder (no .pub or hidden files).
- (NSArray<NSString *> *)allKeyPaths;
/// YES for a file in the folder.
- (BOOL)isManagedPath:(NSString *)path;
/// Copies a private key file into the folder (0600; the folder 0700) and returns the copy's path: the same key already
/// there is that key; a name in use gets -2, -3…. A key in the folder is itself. nil (error) for a file that isn't a
/// private key or can't be copied. Doesn't make it a Default Key.
- (nullable NSString *)importKeyFileAtPath:(NSString *)path error:(NSError **)error;
/// Removes the key from the Default Keys and deletes its file when it's in the folder (never a file elsewhere).
- (BOOL)deleteKeyAtPath:(NSString *)path;

/**
 * Once (then nil every time): copies into the folder the Default Keys listed elsewhere (a list never set starts with
 * ~/.ssh/id_rsa) and the key files the favorites use, with their saved passphrases (keychain "SSH" items). A favorite
 * on ~/.ssh/id_rsa is set to Default Keys (and id_rsa's copy made a Default Key); one on another key file points at
 * its copy. A file that can't be copied (gone) is left as it was. Returns the converted favorites section to write,
 * or nil when nothing in it changed.
 */
- (nullable NSDictionary *)migrateOnceWithFavoritesSection:(nullable NSDictionary *)section keychain:(SPKeychain *)keychain;
/**
 * The favorites' keys into the folder, any time (idempotent; the app runs it at every launch and Settings ▸ SSH Keys'
 * Copy Keys In… runs it on request): a favorite on ~/.ssh/id_rsa is set to Default Keys (id_rsa's copy made a Default
 * Key); one on another key file outside the folder points at its copy (with its saved passphrase). A key file that
 * exists but can't be read now (iCloud Drive before Sequel Plus may read it) is left, and listed in notCopied.
 * Returns the converted section, or nil when nothing changed.
 */
- (nullable NSDictionary *)convertFavoritesSection:(nullable NSDictionary *)section keychain:(SPKeychain *)keychain notCopied:(NSArray<NSString *> * _Nullable * _Nullable)notCopied;
/// The key files (existing, tilde-expanded) the favorites use that aren't in the folder yet, by name.
- (NSArray<NSString *> *)favoriteKeyFilesOutsideFolderInSection:(nullable NSDictionary *)section;
/// A copy of the favorite set to Default Keys (no key file).
+ (NSDictionary *)favoriteWithoutKeyFile:(NSDictionary *)favorite;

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
