//
//  SPSSHKeysPreferencePane.h
//  Sequel Plus
//
//  Settings ▸ SSH Keys, in two sections. Default Keys: the keys tried, in order, for SSH connections set to Default
//  Keys (Add…, Remove, Move Up / Move Down, Passphrase…). Other Keys: the keys a favorite can choose (Add…, Remove,
//  Make Default, Passphrase…). Each shows the favorites that use it. Add… copies the chosen file into Sequel Plus's
//  own folder (SPSSHDefaultKeys); it's the only place a file is chosen. The view is built in code.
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
/// The favorites (Favorites.plist dictionaries), for "Used by". Default: the favorites of favoritesSectionProvider.
@property (nonatomic, copy) NSArray<NSDictionary *> *(^favoritesProvider)(void);
/// The favorites section ({Name, Children}) Copy Keys In… converts, and how it writes it back (NO: changed meanwhile).
/// Default: the app's favorites (none while tests run).
@property (nonatomic, copy) NSDictionary *_Nullable (^favoritesSectionProvider)(void);
@property (nonatomic, copy) BOOL (^favoritesSectionWriter)(NSDictionary *section, NSDictionary *readSection);
/// Asks for the folder of a key that can't be read (Copy Keys In…): returns the folder chosen, or nil. Default: an
/// open panel at that folder (choosing it lets Sequel Plus read it, as for iCloud Drive).
@property (nonatomic, copy) NSURL *_Nullable (^folderChooser)(NSString *keyPath);
/// Whether the Default Keys are shared with the account's other devices now. Default: the app's sync.
@property (nonatomic, copy) BOOL (^sharingProvider)(void);
/// Shows an alert (tests capture it). Default: a sheet on the pane's window, else modal.
@property (nonatomic, copy, nullable) void (^alertPresenter)(NSAlert *alert);

/// Re-reads both lists, the favorites using each key and the sharing note.
- (void)reload;

/// Add…'s choice: each private key file is copied into the folder and, asDefault, appended to the Default Keys; other
/// files are refused with an alert.
- (void)addKeyFilesAtPaths:(NSArray<NSString *> *)paths asDefault:(BOOL)asDefault;
/// Stores (non-empty) or removes (empty) the passphrase of a key; a Default Key's change syncs like a list change.
- (void)setPassphrase:(NSString *)passphrase forKeyAtPath:(NSString *)path;
/// The favorites' names using the key at path, sorted.
- (NSArray<NSString *> *)favoriteNamesUsingKeyAtPath:(NSString *)path;

- (IBAction)addDefaultKeys:(nullable id)sender;
- (IBAction)addOtherKeys:(nullable id)sender;
/// A Default Key leaves the list: to Other Keys while a favorite uses it, else deleted.
- (IBAction)removeDefaultKey:(nullable id)sender;
/// An Other Key is deleted, unless a favorite uses it (an alert names them).
- (IBAction)removeOtherKey:(nullable id)sender;
- (IBAction)makeDefault:(nullable id)sender;
- (IBAction)moveKeyUp:(nullable id)sender;
- (IBAction)moveKeyDown:(nullable id)sender;
- (IBAction)editPassphrase:(nullable id)sender;
/// Copies the keys the favorites use from outside the folder into it and points the favorites at the copies; for a key
/// that can't be read, asks for its folder (folderChooser) and tries again.
- (IBAction)copyKeysIn:(nullable id)sender;
/// The key files the favorites use from outside the folder (what Copy Keys In… copies).
@property (nonatomic, copy, readonly) NSArray<NSString *> *keyFilesOutsideFolder;

#pragma mark Controls (tests read their state)

@property (nonatomic, strong, readonly) NSTableView *defaultKeysTable;
@property (nonatomic, strong, readonly) NSTableView *otherKeysTable;
@property (nonatomic, strong, readonly) NSButton *addDefaultButton, *removeDefaultButton, *moveUpButton, *moveDownButton, *defaultPassphraseButton;
@property (nonatomic, strong, readonly) NSButton *addOtherButton, *removeOtherButton, *makeDefaultButton, *otherPassphraseButton;
@property (nonatomic, strong, readonly) NSTextField *sharingLabel;
@property (nonatomic, strong, readonly) NSTextField *outsideLabel;
@property (nonatomic, strong, readonly) NSButton *keysInButton;

@end

NS_ASSUME_NONNULL_END
