//
//  SPSyncService.h
//  Sequel Plus
//
//  The sync client as the app sees it: sign in / create account / password reset / sign out, the account's settings
//  (passwords, query scripts), the triggers (launch and every periodicInterval — the checks for changes from other
//  devices, every 5 minutes unless chosen otherwise, or off —, 3 s after the favorites were saved, 10 s after a query
//  script was saved, Sync Now) and
//  the status. Main-thread API; network and passes run on a private serial queue, one pass at a time (a trigger during
//  a pass schedules one more). Properties are updated on the main thread (never read SPSyncState from the UI).
//

#import <Foundation/Foundation.h>
#import "SPSyncAPI.h"
#import "SPSyncCredentials.h"
#import "SPSyncEngine.h"

@class SPSSHDefaultKeys;
@class SPKeychain, SPQueryScriptStore, SPSyncAppQueryFavorites;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SPSyncStatus) {
	SPSyncStatusOff = 0,     // not signed in
	SPSyncStatusIdle,        // signed in, last pass fine (lastErrorMessage may still report skipped items)
	SPSyncStatusSyncing,
	SPSyncStatusError,       // the last pass failed (lastErrorMessage); automatic sync may be paused (paused)
	SPSyncStatusNeedsSignIn, // the device was signed out elsewhere or the vault was reset: nothing syncs until sign-in
};

/// https://sync.hklobster.com
extern __attribute__((visibility("default"))) NSString * const SPSyncDefaultServerURL;
/// The Keychain service of the account's credentials item.
extern __attribute__((visibility("default"))) NSString * const SPSyncCredentialsService;
/// settingsDefaults key of periodicInterval (seconds, an NSNumber; 0 = automatic sync off).
extern __attribute__((visibility("default"))) NSString * const SPSyncAutoSyncIntervalKey;

__attribute__((visibility("default")))
@interface SPSyncService : NSObject <SPSyncEngineDelegate>

#if TARGET_OS_IPHONE
// Sequel Plus for iPad has no shared service: the app makes its own with -initWithDirectory:… and its own favorites store
#else
/// The app's service: Data/Sync, the Keychain, SPFavoritesController, SPQueryScriptStore.
+ (instancetype)sharedService;
#endif

/// directory: the sync folder (state.sps, Keys/, Backups/). favorites: the favorites (the engine's required methods).
- (instancetype)initWithDirectory:(NSURL *)directory credentialStore:(id<SPSyncCredentialStore>)credentialStore
                        transport:(nullable SPSyncTransport)transport favorites:(id<SPSyncLocalStore>)favorites;
- (instancetype)init NS_UNAVAILABLE;

#pragma mark Status (main thread; SPSyncStatusDidChangeNotification after changes)

@property (nonatomic, readonly) SPSyncStatus status;
@property (nonatomic, readonly, nullable) NSDate *lastSyncDate;
@property (nonatomic, readonly, nullable) NSString *lastErrorMessage;
@property (nonatomic, readonly, nullable) NSString *email;
/// The service address sign-in, account creation and password reset use: always SPSyncDefaultServerURL
/// (https://sync.hklobster.com) in the app, never shown or changed in its UI. Tests set it to their own server.
@property (nonatomic, copy) NSString *serverURL;
@property (nonatomic, readonly) BOOL syncPasswords;
@property (nonatomic, readonly) BOOL syncQueryScripts;
/// The account's settings.syncQueryFavorites: the Query tabs' favorites (MySQL's global ones, PostgreSQL's) sync.
@property (nonatomic, readonly) BOOL syncQueryFavorites;
/// Favorites whose Keychain items this build couldn't read silently ("Favorites and passwords"): no password is
/// synced for them until re-entered (renaming one leaves its Keychain item behind under the old name).
@property (nonatomic, readonly) NSArray<NSString *> *unreadableFavoriteNames;
/// Automatic sync is paused after a cancelled first sync, until -syncNow.
@property (nonatomic, readonly) BOOL paused;
/// Favorites or query scripts were saved here since the last successful pass (persisted: sent at the next launch).
@property (nonatomic, readonly) BOOL localChangesPending;
@property (nonatomic, readonly, getter=isSignedIn) BOOL signedIn;

#pragma mark Account

/// Gets the KDF parameters, derives the keys, opens a session, unwraps the vault key and stores the credentials;
/// then syncs. completion on the main thread (nil = signed in).
- (void)signInWithServer:(NSString *)server email:(NSString *)email password:(NSString *)password completion:(nullable void (^)(NSError *_Nullable error))completion;
/// Creates the account (a new vault key wrapped with the password) and signs in.
- (void)createAccountWithServer:(NSString *)server email:(NSString *)email invitationCode:(NSString *)code password:(NSString *)password completion:(nullable void (^)(NSError *_Nullable error))completion;
/// The same with defer = YES (Settings ▸ Sync): after signing in, the account's settings are read (so syncPasswords /
/// syncQueryScripts show the account's choice) and no pass runs — automatic triggers included — until
/// -confirmChoiceWithSyncPasswords:syncQueryScripts:completion: (awaitingChoice until then).
- (void)signInWithServer:(NSString *)server email:(NSString *)email password:(NSString *)password deferringFirstPass:(BOOL)defer completion:(nullable void (^)(NSError *_Nullable error))completion;
- (void)createAccountWithServer:(NSString *)server email:(NSString *)email invitationCode:(NSString *)code password:(NSString *)password deferringFirstPass:(BOOL)defer completion:(nullable void (^)(NSError *_Nullable error))completion;
- (void)completePasswordResetWithEmail:(NSString *)email code:(NSString *)code newPassword:(NSString *)password deferringFirstPass:(BOOL)defer completion:(nullable void (^)(NSError *_Nullable error))completion;
/// Ends awaitingChoice: applies the choice (as -setSyncPasswords:syncQueryScripts:completion:, which runs the pass).
- (void)confirmChoiceWithSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts completion:(nullable void (^)(NSError *_Nullable error))completion;
- (void)confirmChoiceWithSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts syncQueryFavorites:(BOOL)syncQueryFavorites completion:(nullable void (^)(NSError *_Nullable error))completion;
/// Confirms the account's current choice (what syncPasswords / syncQueryScripts show): ends awaitingChoice and syncs.
- (void)confirmAccountChoiceWithCompletion:(nullable void (^)(NSError *_Nullable error))completion;
/// Signed in with defer and the choice not confirmed yet (persisted: still so after a relaunch): no pass runs and no
/// password is moved (Sync Now confirms the account's choice; -setSyncPasswords:… and the confirm calls end it too).
@property (nonatomic, readonly) BOOL awaitingChoice;

/// Asks the server (serverURL) to email a reset code.
- (void)requestPasswordResetForEmail:(NSString *)email completion:(nullable void (^)(NSError *_Nullable error))completion;
/// Sets a new password with the emailed code: a new vault key (the server drops the synced data and every device must
/// sign in again), then signs this Mac in and syncs its favorites into the emptied account.
- (void)completePasswordResetWithEmail:(NSString *)email code:(NSString *)code newPassword:(NSString *)password completion:(nullable void (^)(NSError *_Nullable error))completion;

/// Changes the account's settings: passwords on moves the Keychain's passwords into the sync store (and routes
/// SPKeychain there); off writes them back to the Keychain first (an error, and nothing changed, when some can't be).
/// Then syncs; completion gets the pass's error.
- (void)setSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts completion:(nullable void (^)(NSError *_Nullable error))completion;
/// The same with query favorites (the two-choice calls keep syncQueryFavorites as it is).
- (void)setSyncPasswords:(BOOL)syncPasswords syncQueryScripts:(BOOL)syncQueryScripts syncQueryFavorites:(BOOL)syncQueryFavorites completion:(nullable void (^)(NSError *_Nullable error))completion;

/// "Read from Keychain": reads the Keychain items of unreadableFavoriteNames on the main thread with the Keychain's
/// normal UI (the person can allow access) and stores what was read in the sync store through the password router —
/// only while "Favorites and passwords" is still on when the read ends (otherwise the result is dropped; the passwords
/// stay in the Keychain); then syncs. completion (main), by favorite name:
/// - readNames: a password was read and stored;
/// - stillUnreadable: an item exists in the Keychain but couldn't be read (listed still);
/// - notFoundNames: no item under the favorite's current Keychain names (e.g. renamed while unreadable) and no password
///   of it in the store: listed still, until its password is entered again in the favorite (and a later read sees it
///   in the store).
- (void)readUnreadablePasswordsFromKeychainWithCompletion:(nullable void (^)(NSArray<NSString *> *readNames, NSArray<NSString *> *stillUnreadable, NSArray<NSString *> *notFoundNames))completion;

/// A pass now (also resumes a paused automatic sync).
- (void)syncNow;
/// Writes synced passwords back to the Keychain, ends the session on the server and removes the credentials and the
/// sync folder (except Backups and Keys, which favorites may point at). When passwords can't all be written back,
/// nothing is removed and completion gets the error.
- (void)signOutWithCompletion:(nullable void (^)(NSError *_Nullable error))completion;
- (void)signOut;

/// The account's devices ({id, name, createdAt, lastSeenAt, current}).
- (void)devicesWithCompletion:(void (^)(NSArray<NSDictionary *> *_Nullable devices, NSError *_Nullable error))completion;
- (void)removeDevice:(NSString *)deviceID completion:(nullable void (^)(NSError *_Nullable error))completion;

#pragma mark Triggers

/// Restores the account from the stored credentials synchronously and installs the password router if needed (the app
/// calls it in applicationWillFinishLaunching:, before files opened at launch read passwords). Idempotent; -start calls it.
- (void)restore;
/// Restores the account (-restore), then syncs: at launch when a check is due (periodicInterval since the last pass) or
/// changes made here weren't sent yet (localChangesPending); whenever a check is due (never while periodicInterval is 0);
/// debounceInterval after the last SPFavoritesDidSaveNotification and scriptDebounceInterval after the last
/// SPQueryScriptDidSaveNotification while query scripts sync (always: changes made here are sent whatever the
/// interval). Not called under XCTest by the app.
- (void)start;
/// Stops the timers and observers.
- (void)stop;

#pragma mark Prompts (engine delegate; main thread)

/// The deletion guard's question (favorites deleted on another device; NO = Keep Them, which puts them back in the
/// account). nil: an alert in the app (Keep Them under XCTest).
@property (nonatomic, copy, nullable) BOOL (^deletionPresenter)(NSArray<NSString *> *names, NSUInteger total);
/// The deletion guard's question with a third answer, Defer, for a device that can't always show it (Sequel Plus for
/// iPad: the app in the background, the question unanswered): the pass ends with SPSyncErrorDeletionDeferred, writing
/// nothing for those favorites, and the next pass asks again. Set: asked instead of deletionPresenter. nil (the Mac):
/// deletionPresenter / the alert, as before.
@property (nonatomic, copy, nullable) SPSyncDeletionAnswer (^deletionAnswerPresenter)(NSArray<NSString *> *names, NSUInteger total);
/// The outgoing deletion guard's question (favorites removed on this Mac; YES = Remove from all devices, NO = Restore
/// Them here from the account). nil: an alert in the app (Restore Them under XCTest).
@property (nonatomic, copy, nullable) BOOL (^removalPresenter)(NSArray<NSString *> *names, NSUInteger total);
/// The first-sync question. nil: an alert in the app (Merge under XCTest).
@property (nonatomic, copy, nullable) SPSyncFirstSyncChoice (^firstSyncPresenter)(NSUInteger localCount, NSUInteger accountCount);

#pragma mark Configuration (before -start / sign-in)

@property (nonatomic) NSTimeInterval debounceInterval; // 3
@property (nonatomic) NSTimeInterval scriptDebounceInterval; // 10
/// How often this Mac checks the account for changes from other devices (seconds; 0 = never, automatic sync off). 300
/// unless settingsDefaults has a choice. Can change at any time; kept in settingsDefaults. Changes made on this Mac are
/// sent whatever it is (a pass that sends them also brings in what changed elsewhere).
@property (nonatomic) NSTimeInterval periodicInterval;
/// Where periodicInterval is kept (SPSyncAutoSyncIntervalKey); setting it reads the saved choice. nil: not kept. The
/// app's: the standard user defaults (per Mac; not synced).
@property (nonatomic, strong, nullable) NSUserDefaults *settingsDefaults;
/// The choices Settings ▸ Sync offers, in order: 1, 5, 10, 15, 30 minutes, 1 hour, 4 hours, 1 day, then 0 (off).
+ (NSArray<NSNumber *> *)autoSyncIntervals;
/// The name the server shows for this Mac (default: the computer name).
@property (nonatomic, copy) NSString *deviceName;
/// The Keychain for migration, write-back and renames (bypassesRouter is set). Tests install a fake backend.
@property (nonatomic, strong) SPKeychain *keychain;
/// nil: query scripts aren't synced by this instance. The app's: +[SPQueryScriptStore sharedStore].
@property (nonatomic, strong, nullable) SPQueryScriptStore *queryScriptStore;
/// nil: query favorites aren't synced by this instance. The app's: +[SPSyncAppQueryFavorites appQueryFavorites]. Set before signing in.
@property (nonatomic, strong, nullable) SPSyncAppQueryFavorites *queryFavorites;
/// The Default Keys list (Settings ▸ SSH Keys) shared with the account while passwords sync; nil: not shared.
/// sharedService uses +[SPSSHDefaultKeys sharedKeys]. Set before signing in.
@property (nonatomic, strong, nullable) SPSSHDefaultKeys *defaultKeys;
/// The engine's clock (ms since 1970); tests inject one.
@property (nonatomic, copy, nullable) long long (^clock)(void);

/// Passes that ran (tests).
@property (nonatomic, readonly) NSUInteger completedPassCount;
/// The backup name sync uses for a query script key: its item id, else a SHA-256 hex of the key (never the key).
- (NSString *)backupNameForScriptKey:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
