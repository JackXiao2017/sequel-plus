//
//  SPSyncSheets.h
//  Sequel Plus
//
//  The sync sheets and prompts: sign in (with "Forgot password?"), create account, the choice of what syncs, and the
//  engine's two questions (first sync, large deletion). The questions are asked synchronously on the main thread (the
//  engine waits for the answer): as a sheet on the Sync preference pane's window while it is open, otherwise as an
//  app-modal alert.
//

#import <Cocoa/Cocoa.h>
#import "SPSyncEngine.h"

@class SPSyncService;

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("default")))
@interface SPSyncSheets : NSObject

/// The spec's text for the two modes.
+ (NSString *)favoritesOnlyWarning;
+ (NSString *)favoritesAndPasswordsWarning;

/// Sign-in sheet (email, password, Forgot password?). completion(YES) once signed in (then the choice sheet was shown).
+ (void)beginSignInSheetForWindow:(NSWindow *)window service:(SPSyncService *)service completion:(nullable void (^)(BOOL signedIn))completion;
/// Create-account sheet (email, invitation code, password twice).
+ (void)beginCreateAccountSheetForWindow:(NSWindow *)window service:(SPSyncService *)service completion:(nullable void (^)(BOOL signedIn))completion;
/// What syncs: the account's current choice, the spec's warnings, "Sync query scripts". While the service is
/// awaitingChoice (after a deferred sign-in) it confirms the choice (Cancel keeps the account's), which starts the pass.
+ (void)beginChoiceSheetForWindow:(NSWindow *)window service:(SPSyncService *)service completion:(nullable void (^)(void))completion;

/// The engine's questions, built (tests read their text and buttons).
+ (NSAlert *)firstSyncAlertWithLocalCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount;
+ (NSAlert *)deletionAlertWithNames:(NSArray<NSString *> *)names total:(NSUInteger)total;
/// This Mac removed many of the account's favorites: [Remove] [Restore Them] (Restore Them is the default).
+ (NSAlert *)removalAlertWithNames:(NSArray<NSString *> *)names total:(NSUInteger)total;
/// Asked synchronously (main thread): a sheet on +promptWindow, else app-modal.
+ (SPSyncFirstSyncChoice)askFirstSyncWithLocalCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount;
+ (BOOL)askDeletionOfNames:(NSArray<NSString *> *)names total:(NSUInteger)total;
/// YES = Remove from all devices; NO = Restore Them.
+ (BOOL)askRemovalOfNames:(NSArray<NSString *> *)names total:(NSUInteger)total;

/// The window the questions go on as sheets: the Sync pane's window while the app is active and that window is key or
/// main, on screen and without a sheet; nil otherwise (the questions are then app-modal).
+ (nullable NSWindow *)promptWindow;
+ (void)setPromptView:(nullable NSView *)view;

/// Sets the service's deletion, removal and first-sync presenters to the questions above (the app's service, at launch).
+ (void)installPresentersOnService:(SPSyncService *)service;

@end

/// One sheet built in code: rows of fields, notes, an error line, [Cancel] [OK] (and link buttons on the left). OK runs
/// its action asynchronously; while it runs (busy) nothing can be pressed, Cancel included.
__attribute__((visibility("default")))
@interface SPSyncFormSheet : NSObject
- (instancetype)initWithTitle:(NSString *)title okTitle:(NSString *)okTitle;
@property (nonatomic, strong, readonly) NSButton *okButton;
@property (nonatomic, strong, readonly) NSButton *cancelButton;
- (NSButton *)addLeftButton:(NSString *)title target:(nullable id)target action:(nullable SEL)action;
- (void)setBusy:(BOOL)busy;
@end

NS_ASSUME_NONNULL_END
