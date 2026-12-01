//
//  SPSSHKeysPreferencePane.h
//  Sequel Plus
//
//  Settings ▸ SSH Keys: the Default Keys (SPSSHDefaultKeys: tried in order for SSH connections without their own key
//  file; Add…, Remove, Move Up / Move Down, Passphrase…) and, read-only, the key files the favorites use. The view is
//  built in code.
//

#import <Cocoa/Cocoa.h>
#import "SPPreferencePane.h"

@class SPSSHDefaultKeys, SPKeychain;

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSSHKeysPreferencePane : SPPreferencePane <SPPreferencePaneProtocol, NSTableViewDataSource, NSTableViewDelegate>

/// The app's pane: +[SPSSHDefaultKeys sharedKeys].
- (instancetype)init;
- (instancetype)initWithDefaultKeys:(SPSSHDefaultKeys *)defaultKeys NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSNibName)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) SPSSHDefaultKeys *defaultKeys;
/// Where key passphrases are kept ("SSH" items, account = the key's path). Default: a new SPKeychain.
@property (nonatomic, strong) SPKeychain *keychain;
/// The favorites (Favorites.plist dictionaries) whose key files are listed. Default: the app's favorites.
@property (nonatomic, copy) NSArray<NSDictionary *> *(^favoritesProvider)(void);
/// Whether the list is shared with the account's other devices now (Sync signed in with passwords). Default: the app's sync.
@property (nonatomic, copy) BOOL (^sharingProvider)(void);
/// Shows an alert (tests capture it). Default: a sheet on the pane's window, else modal.
@property (nonatomic, copy, nullable) void (^alertPresenter)(NSAlert *alert);

/// Re-reads the list, the favorites' key files and the sharing note.
- (void)reload;

/// Adds the files (Add…'s choice): private key files not listed yet are appended; others are refused with an alert.
- (void)addKeyFilesAtPaths:(NSArray<NSString *> *)paths;
/// Stores (non-empty) or removes (empty) the passphrase of a key; a listed key's change syncs like a list change.
- (void)setPassphrase:(NSString *)passphrase forKeyAtPath:(NSString *)path;

- (IBAction)addKeys:(nullable id)sender;
- (IBAction)removeKey:(nullable id)sender;
- (IBAction)moveKeyUp:(nullable id)sender;
- (IBAction)moveKeyDown:(nullable id)sender;
- (IBAction)editPassphrase:(nullable id)sender;

#pragma mark Controls (tests read their state)

@property (nonatomic, strong, readonly) NSTableView *keysTable;
@property (nonatomic, strong, readonly) NSTableView *favoriteKeysTable;
@property (nonatomic, strong, readonly) NSButton *addButton, *removeButton, *moveUpButton, *moveDownButton, *passphraseButton;
@property (nonatomic, strong, readonly) NSTextField *sharingLabel;
/// The favorites' key files: {path, favorites (names, comma-separated), found (NSNumber)}, by file name.
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *favoriteKeyFiles;

@end

NS_ASSUME_NONNULL_END
