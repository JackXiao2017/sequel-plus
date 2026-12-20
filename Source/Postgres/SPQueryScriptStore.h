#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>
#else
#import <Cocoa/Cocoa.h>
#endif

/// Engine names used in query script keys
extern NSString * const SPQueryScriptEngineMySQL __attribute__((visibility("default")));
extern NSString * const SPQueryScriptEnginePostgreSQL __attribute__((visibility("default")));

/**
 * The Query editor's text, saved per connection (MySQL and PostgreSQL): one UTF-8 file per connection key in
 * one folder. The file's name is a hash of the key. An empty script removes the file.
 */
__attribute__((visibility("default")))
@interface SPQueryScriptStore : NSObject

/// The store in ~/Library/Application Support/Sequel Plus/Data/Query Scripts.
+ (instancetype)sharedStore;

- (instancetype)initWithDirectoryURL:(NSURL *)directoryURL;

@property (readonly) NSURL *directoryURL;

- (NSURL *)fileURLForKey:(NSString *)key;
/// The saved script, or nil.
- (NSString *)scriptForKey:(NSString *)key;
/// Saves `script` (an empty one removes the saved script).
- (BOOL)saveScript:(NSString *)script forKey:(NSString *)key error:(NSError **)error;
/// When the saved script was last written (its file's modification time), in ms since 1970; 0 when none is saved.
- (long long)editedAtForKey:(NSString *)key;

/// A saved favorite's key: the same however the favorite is renamed or edited.
+ (NSString *)keyForEngine:(NSString *)engine favoriteID:(NSString *)favoriteID;
/// A connection without a saved favorite (Quick Connect): its server details. The host is compared ignoring case.
+ (NSString *)keyForEngine:(NSString *)engine type:(NSInteger)type host:(NSString *)host port:(NSString *)port user:(NSString *)user socket:(NSString *)socket sshHost:(NSString *)sshHost sshUser:(NSString *)sshUser;

@end

#if TARGET_OS_IPHONE
// SPQueryScriptAutosaver (an NSTextView's autosave) is Mac-only
#else
/**
 * Saves a Query editor's text to a store as the user edits it: shortly after each edit (`delay`), when the app
 * quits, and on -invalidate. Only the user's edits are saved, so an editor that wasn't edited never replaces
 * what is saved.
 *
 * When sync writes this key's script (SPQueryScriptDidChangeExternallyNotification), the editor shows the new script
 * if it still shows what was loaded or last saved (or nothing) and has no edit waiting to be saved; otherwise the
 * editor keeps its text, and its next save makes it the later edit.
 */
__attribute__((visibility("default")))
@interface SPQueryScriptAutosaver : NSObject

- (instancetype)initWithTextView:(NSTextView *)textView store:(SPQueryScriptStore *)store key:(NSString *)key;

@property (readonly) NSString *key;
@property (readonly) NSTextView *textView;
/// Seconds between the last edit and the save (default 1).
@property (assign) NSTimeInterval delay;
/// Puts a script that sync wrote into the editor (replacing all of its text). nil: an undoable replacement of the
/// text view's string. Dropped on -invalidate.
@property (copy) void (^replaceText)(NSString *script);
/// Called before a save overwrites a saved script the editor never showed (one sync wrote while the editor had an
/// unsaved edit or text of its own), with that script and the key, so it isn't lost. nil (the default): the class's
/// +defaultBackupText at the time of the save is used. Dropped on -invalidate.
@property (copy) void (^backupText)(NSString *text, NSString *key);
/// The handler every autosaver without its own backupText uses when it saves, whenever it was created (the sync
/// service sets it while query scripts sync; nil: none).
+ (void)setDefaultBackupText:(void (^)(NSString *text, NSString *key))handler;
+ (void (^)(NSString *text, NSString *key))defaultBackupText;

/**
 * When the editor is empty and a script is saved, puts the script in the editor with `insert` (nil: -setString:)
 * and returns YES. That doesn't count as an edit.
 */
- (BOOL)loadIntoEmptyEditorUsing:(void (^)(NSString *script))insert;

/// Saves now if the editor was edited since the last save.
- (void)saveIfEdited;

/// Saves an edit not saved yet, then stops watching the editor.
- (void)invalidate;

@end
#endif
