//
//  SPSyncPreferencePane.h
//  Sequel Plus
//
//  Settings ▸ Sync: the service address, sign-in / account creation, the account's status (last sync, errors, a pause),
//  Sync Now / Sign Out, what syncs (favorites only, or favorites and passwords; query scripts), the favorites whose
//  passwords couldn't be read silently (Read from Keychain), and the account's devices. The view is built in code
//  (-loadView); it follows SPSyncStatusDidChangeNotification. Sheets go on the pane's window (SPSyncSheets).
//

#import <Cocoa/Cocoa.h>
#import "SPPreferencePane.h"

@class SPSyncService;

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSyncPreferencePane : SPPreferencePane <SPPreferencePaneProtocol>

/// The app's pane: +[SPSyncService sharedService].
- (instancetype)init;
- (instancetype)initWithService:(SPSyncService *)service NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSNibName)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) SPSyncService *service;

/// Re-reads the service's status into the controls (also on every SPSyncStatusDidChangeNotification).
- (void)updateFromService;
/// Asks the service for the account's devices (shown when signed in).
- (void)reloadDevices;

#pragma mark Actions

- (IBAction)signIn:(nullable id)sender;
- (IBAction)createAccount:(nullable id)sender;
- (IBAction)syncNow:(nullable id)sender;
- (IBAction)signOut:(nullable id)sender;
- (IBAction)changeWhatSyncs:(nullable id)sender;
- (IBAction)readFromKeychain:(nullable id)sender;
- (IBAction)signOutDevice:(nullable id)sender;
- (IBAction)serverChanged:(nullable id)sender;

#pragma mark Controls (tests read their state)

@property (nonatomic, strong, readonly) NSTextField *serverField;
@property (nonatomic, strong, readonly) NSTextField *statusLabel;
@property (nonatomic, strong, readonly) NSTextField *messageLabel;
@property (nonatomic, strong, readonly) NSButton *signInButton;
@property (nonatomic, strong, readonly) NSButton *createAccountButton;
@property (nonatomic, strong, readonly) NSButton *syncNowButton;
@property (nonatomic, strong, readonly) NSButton *signOutButton;
@property (nonatomic, strong, readonly) NSButton *favoritesOnlyRadio;
@property (nonatomic, strong, readonly) NSButton *favoritesAndPasswordsRadio;
@property (nonatomic, strong, readonly) NSTextField *modeDescriptionLabel;
@property (nonatomic, strong, readonly) NSButton *syncQueryScriptsCheckbox;
@property (nonatomic, strong, readonly) NSTextField *unreadableLabel;
@property (nonatomic, strong, readonly) NSButton *readFromKeychainButton;
@property (nonatomic, strong, readonly) NSPopUpButton *devicesPopUp;
@property (nonatomic, strong, readonly) NSButton *signOutDeviceButton;

@end

NS_ASSUME_NONNULL_END
