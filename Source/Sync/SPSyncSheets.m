//
//  SPSyncSheets.m
//  Sequel Plus
//
//  The sheets are built in code: a small form (rows of label + field, a note, an error line, a spinner and the buttons)
//  that runs its action asynchronously and stays open showing the error until the action succeeds.
//

#import "SPSyncSheets.h"
#import "SPSyncService.h"

static const CGFloat SPSyncSheetWidth = 440;

#pragma mark - Form sheet

/// One sheet: rows of fields, an optional note, an error line, [Cancel] [OK] and optional extra buttons on the left.
@interface SPSyncFormSheet ()
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSStackView *stack;
@property (nonatomic, strong) NSGridView *grid;
@property (nonatomic, strong) NSTextField *errorLabel;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, strong) NSButton *okButton;
@property (nonatomic, strong) NSButton *cancelButton;
@property (nonatomic, strong) NSStackView *buttonRow;
@property (nonatomic, strong) NSMutableArray<NSControl *> *controls;
@property (nonatomic, weak) NSWindow *parent;
/// Runs on OK; call done(nil) to close, done(error) to show the error and stay open.
@property (nonatomic, copy) void (^action)(SPSyncFormSheet *sheet, void (^done)(NSError *_Nullable error));
@property (nonatomic, copy) void (^onClose)(BOOL ok);
@property (nonatomic) BOOL forgot;
@property (nonatomic) BOOL closed;
@property (nonatomic, strong) NSMutableArray<NSButton *> *leftButtons;
/// Runs when the action succeeds after the sheet was closed some other way (nothing left to show its result).
@property (nonatomic, copy) void (^succeededAfterClose)(void);
@end

static NSMutableSet<SPSyncFormSheet *> *SPSyncOpenSheets(void)
{
	static NSMutableSet *open;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ open = [NSMutableSet set]; });
	return open;
}

static NSTextField *SPSyncWrappingLabel(NSString *text, BOOL small)
{
	NSTextField *label = [NSTextField wrappingLabelWithString:text ?: @""];
	if (small) {
		label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
		label.textColor = [NSColor secondaryLabelColor];
	}
	label.preferredMaxLayoutWidth = SPSyncSheetWidth - 40;
	label.selectable = NO;
	return label;
}

@implementation SPSyncFormSheet

- (instancetype)initWithTitle:(NSString *)title okTitle:(NSString *)okTitle
{
	if ((self = [super init])) {
		_controls = [NSMutableArray array];
		_leftButtons = [NSMutableArray array];
		_panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, SPSyncSheetWidth, 200) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
		_panel.releasedWhenClosed = NO;

		_stack = [[NSStackView alloc] init];
		_stack.orientation = NSUserInterfaceLayoutOrientationVertical;
		_stack.alignment = NSLayoutAttributeLeading;
		_stack.spacing = 12;
		_stack.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
		_stack.translatesAutoresizingMaskIntoConstraints = NO;

		NSTextField *titleLabel = [NSTextField labelWithString:title];
		titleLabel.font = [NSFont boldSystemFontOfSize:[NSFont systemFontSize]];
		[_stack addArrangedSubview:titleLabel];

		_grid = [NSGridView gridViewWithViews:@[]];
		_grid.rowSpacing = 8;
		_grid.columnSpacing = 8;
		[_stack addArrangedSubview:_grid];

		_errorLabel = SPSyncWrappingLabel(@"", NO);
		_errorLabel.textColor = [NSColor systemRedColor];
		_errorLabel.hidden = YES;
		[_stack addArrangedSubview:_errorLabel];

		_spinner = [[NSProgressIndicator alloc] init];
		_spinner.style = NSProgressIndicatorStyleSpinning;
		_spinner.controlSize = NSControlSizeSmall;
		_spinner.displayedWhenStopped = NO;

		_cancelButton = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", @"sync sheet: cancel") target:self action:@selector(cancel:)];
		_cancelButton.keyEquivalent = @"\e";
		_okButton = [NSButton buttonWithTitle:okTitle target:self action:@selector(ok:)];
		_okButton.keyEquivalent = @"\r";

		NSView *spacer = [[NSView alloc] init];
		[spacer setContentHuggingPriority:NSLayoutPriorityDefaultLow - 1 forOrientation:NSLayoutConstraintOrientationHorizontal];
		_buttonRow = [NSStackView stackViewWithViews:@[spacer, _spinner, _cancelButton, _okButton]];
		_buttonRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
		_buttonRow.spacing = 8;
		[_stack addArrangedSubview:_buttonRow];

		NSView *content = _panel.contentView;
		[content addSubview:_stack];
		[NSLayoutConstraint activateConstraints:@[
			[_stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
			[_stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
			[_stack.topAnchor constraintEqualToAnchor:content.topAnchor],
			[_stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
			[content.widthAnchor constraintEqualToConstant:SPSyncSheetWidth],
			[_buttonRow.widthAnchor constraintEqualToAnchor:_stack.widthAnchor constant:-40],
		]];
	}
	return self;
}

- (NSTextField *)addFieldWithLabel:(NSString *)label secure:(BOOL)secure value:(NSString *)value
{
	NSTextField *field = secure ? [[NSSecureTextField alloc] init] : [[NSTextField alloc] init];
	field.stringValue = value ?: @"";
	field.translatesAutoresizingMaskIntoConstraints = NO;
	[field.widthAnchor constraintEqualToConstant:260].active = YES;
	[_grid addRowWithViews:@[[NSTextField labelWithString:label], field]];
	[_grid cellForView:field].xPlacement = NSGridCellPlacementFill;
	[_grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
	[_controls addObject:field];
	if (_controls.count == 1) _panel.initialFirstResponder = field;
	return field;
}

/// A line of text below the fields.
- (NSTextField *)addNote:(NSString *)text
{
	NSTextField *note = SPSyncWrappingLabel(text, YES);
	[_stack insertArrangedSubview:note atIndex:[_stack.arrangedSubviews indexOfObject:_errorLabel]];
	return note;
}

/// A button at the left of the button row (e.g. "Forgot password?").
- (NSButton *)addLeftButton:(NSString *)title target:(id)target action:(SEL)action
{
	NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
	button.bezelStyle = NSBezelStyleInline;
	button.bordered = NO;
	button.contentTintColor = [NSColor linkColor];
	[_buttonRow insertArrangedSubview:button atIndex:0];
	[_leftButtons addObject:button];
	return button;
}

- (void)showError:(NSString *)message
{
	_errorLabel.stringValue = message ?: @"";
	_errorLabel.hidden = message.length == 0;
}

- (void)setBusy:(BOOL)busy
{
	if (busy) [_spinner startAnimation:nil]; else [_spinner stopAnimation:nil];
	// Nothing can be pressed while the request runs: a Cancel now would close the sheet while the sign-in still finishes
	_okButton.enabled = !busy;
	_cancelButton.enabled = !busy;
	for (NSButton *button in _leftButtons) button.enabled = !busy;
	for (NSControl *control in _controls) control.enabled = !busy;
}

- (void)beginOnWindow:(NSWindow *)window
{
	_parent = window;
	[SPSyncOpenSheets() addObject:self];
	[window beginSheet:_panel completionHandler:^(NSModalResponse response) {
		[SPSyncOpenSheets() removeObject:self];
	}];
}

- (void)close:(BOOL)ok
{
	self.closed = YES;
	NSWindow *parent = _parent ?: _panel.sheetParent;
	if (parent) [parent endSheet:_panel]; else [_panel orderOut:nil];
	void (^onClose)(BOOL) = self.onClose;
	self.onClose = nil;
	if (onClose) onClose(ok);
}

- (void)ok:(id)sender
{
	[self showError:nil];
	if (!self.action) { [self close:YES]; return; }
	[self setBusy:YES];
	__weak SPSyncFormSheet *weakSelf = self;
	void (^afterClose)(void) = self.succeededAfterClose;
	self.action(self, ^(NSError *error) {
		SPSyncFormSheet *sheet = weakSelf;
		if (!sheet || sheet.closed) {
			if (!error && afterClose) afterClose();
			return;
		}
		[sheet setBusy:NO];
		if (error) [sheet showError:error.localizedDescription];
		else [sheet close:YES];
	});
}

- (void)cancel:(id)sender
{
	[self close:NO];
}

/// The radio buttons' action (same action, same superview: AppKit groups them).
- (void)choiceChanged:(id)sender
{
}

/// "Forgot password?": closes this sheet; onClose sees forgot = YES.
- (void)forgot:(id)sender
{
	self.forgot = YES;
	[self close:NO];
}

@end

static NSError *SPSyncSheetError(NSString *message)
{
	return [NSError errorWithDomain:@"SPSyncSheets" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *SPSyncTrimmed(NSString *s)
{
	return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - SPSyncSheets

static __weak NSView *SPSyncPromptView;

@implementation SPSyncSheets

+ (NSString *)favoritesOnlyWarning
{
	return NSLocalizedString(@"Favorites only: your connection settings sync, encrypted so only you can read them. Passwords and key files stay on this device.", @"sync: favorites only warning (spec copy)");
}

+ (NSString *)favoritesAndPasswordsWarning
{
	return NSLocalizedString(@"Favorites and passwords: passwords, SSH key files and your Default Keys (Settings ▸ SSH Keys) leave this device's Keychain and sync to all your devices, encrypted with your account password. Anyone who knows your account password can read them.", @"sync: favorites and passwords warning (spec copy)");
}

#pragma mark Account sheets

+ (void)beginSignInSheetForWindow:(NSWindow *)window service:(SPSyncService *)service completion:(void (^)(BOOL))completion
{
	SPSyncFormSheet *sheet = [[SPSyncFormSheet alloc] initWithTitle:NSLocalizedString(@"Sign In to Sync", @"sync sign-in sheet: title")
	                                                        okTitle:NSLocalizedString(@"Sign In", @"sync sign-in sheet: sign in button")];
	NSTextField *email = [sheet addFieldWithLabel:NSLocalizedString(@"Email:", @"sync sheet: email label") secure:NO value:service.email];
	NSTextField *password = [sheet addFieldWithLabel:NSLocalizedString(@"Password:", @"sync sheet: password label") secure:YES value:nil];

	[sheet addLeftButton:NSLocalizedString(@"Forgot password?", @"sync sign-in sheet: forgot password") target:sheet action:@selector(forgot:)];
	__weak SPSyncFormSheet *weakSheet = sheet;

	sheet.action = ^(SPSyncFormSheet *s, void (^done)(NSError *)) {
		NSString *e = SPSyncTrimmed(email.stringValue);
		if (!e.length || !password.stringValue.length) { done(SPSyncSheetError(NSLocalizedString(@"Enter your email and password.", @"sync sheet: missing email or password"))); return; }
		[service signInWithServer:service.serverURL email:e password:password.stringValue deferringFirstPass:YES completion:done];
	};
	sheet.onClose = ^(BOOL ok) {
		if (ok) {
			// After the sheet has gone: what syncs
			dispatch_async(dispatch_get_main_queue(), ^{ [self beginChoiceSheetForWindow:window service:service completion:^{ if (completion) completion(YES); }]; });
		} else if (weakSheet.forgot) {
			dispatch_async(dispatch_get_main_queue(), ^{ [self beginResetRequestSheetForWindow:window service:service email:SPSyncTrimmed(email.stringValue) completion:completion]; });
		} else if (completion) {
			completion(NO);
		}
	};
	// Finished after its sheet went away: start syncing with the account's current choice (never stay waiting)
	sheet.succeededAfterClose = ^{ [service confirmAccountChoiceWithCompletion:nil]; };
	[sheet beginOnWindow:window];
}

/// Forgot password, step 1: the email; the server mails a code.
+ (void)beginResetRequestSheetForWindow:(NSWindow *)window service:(SPSyncService *)service email:(NSString *)initialEmail completion:(void (^)(BOOL))completion
{
	SPSyncFormSheet *sheet = [[SPSyncFormSheet alloc] initWithTitle:NSLocalizedString(@"Reset Sync Password", @"sync reset sheet: title")
	                                                        okTitle:NSLocalizedString(@"Send Code", @"sync reset sheet: send code button")];
	NSTextField *email = [sheet addFieldWithLabel:NSLocalizedString(@"Email:", @"sync sheet: email label") secure:NO value:initialEmail];
	[sheet addNote:NSLocalizedString(@"We'll email you a code to set a new password. Your synced data can't be recovered without the old password: resetting deletes it from the account, and every device has to sign in again. This Mac's favorites are kept and synced again.", @"sync reset sheet: explanation")];
	sheet.action = ^(SPSyncFormSheet *s, void (^done)(NSError *)) {
		NSString *e = SPSyncTrimmed(email.stringValue);
		if (!e.length) { done(SPSyncSheetError(NSLocalizedString(@"Enter your email.", @"sync sheet: missing email"))); return; }
		[service requestPasswordResetForEmail:e completion:done];
	};
	sheet.onClose = ^(BOOL ok) {
		if (ok) dispatch_async(dispatch_get_main_queue(), ^{ [self beginResetSheetForWindow:window service:service email:SPSyncTrimmed(email.stringValue) completion:completion]; });
		else if (completion) completion(NO);
	};
	[sheet beginOnWindow:window];
}

/// Forgot password, step 2: the mailed code and the new password.
+ (void)beginResetSheetForWindow:(NSWindow *)window service:(SPSyncService *)service email:(NSString *)emailAddress completion:(void (^)(BOOL))completion
{
	SPSyncFormSheet *sheet = [[SPSyncFormSheet alloc] initWithTitle:NSLocalizedString(@"Set a New Sync Password", @"sync reset sheet 2: title")
	                                                        okTitle:NSLocalizedString(@"Reset Password", @"sync reset sheet 2: reset button")];
	NSTextField *code = [sheet addFieldWithLabel:NSLocalizedString(@"Code:", @"sync reset sheet 2: code label") secure:NO value:nil];
	NSTextField *password = [sheet addFieldWithLabel:NSLocalizedString(@"New password:", @"sync reset sheet 2: new password label") secure:YES value:nil];
	NSTextField *again = [sheet addFieldWithLabel:NSLocalizedString(@"Repeat password:", @"sync sheet: repeat password label") secure:YES value:nil];
	[sheet addNote:[NSString stringWithFormat:NSLocalizedString(@"Enter the code we emailed to %@. Your synced data is lost: the account starts empty, this Mac's favorites are synced to it, and your other devices must sign in again with the new password.", @"sync reset sheet 2: explanation"), emailAddress]];
	[sheet addNote:NSLocalizedString(@"If you forget this password, your synced data can't be recovered.", @"sync sheet: password can't be recovered (spec copy)")];
	sheet.action = ^(SPSyncFormSheet *s, void (^done)(NSError *)) {
		NSString *c = SPSyncTrimmed(code.stringValue);
		if (!c.length || !password.stringValue.length) { done(SPSyncSheetError(NSLocalizedString(@"Enter the code and a new password.", @"sync reset sheet 2: missing fields"))); return; }
		if (![password.stringValue isEqualToString:again.stringValue]) { done(SPSyncSheetError(NSLocalizedString(@"The passwords don't match.", @"sync sheet: passwords differ"))); return; }
		[service completePasswordResetWithEmail:emailAddress code:c newPassword:password.stringValue deferringFirstPass:YES completion:done];
	};
	sheet.onClose = ^(BOOL ok) {
		if (ok) dispatch_async(dispatch_get_main_queue(), ^{ [self beginChoiceSheetForWindow:window service:service completion:^{ if (completion) completion(YES); }]; });
		else if (completion) completion(NO);
	};
	// Finished after its sheet went away: start syncing with the account's current choice (never stay waiting)
	sheet.succeededAfterClose = ^{ [service confirmAccountChoiceWithCompletion:nil]; };
	[sheet beginOnWindow:window];
}

+ (void)beginCreateAccountSheetForWindow:(NSWindow *)window service:(SPSyncService *)service completion:(void (^)(BOOL))completion
{
	SPSyncFormSheet *sheet = [[SPSyncFormSheet alloc] initWithTitle:NSLocalizedString(@"Create a Sync Account", @"sync create account sheet: title")
	                                                        okTitle:NSLocalizedString(@"Create Account", @"sync create account sheet: create button")];
	NSTextField *email = [sheet addFieldWithLabel:NSLocalizedString(@"Email:", @"sync sheet: email label") secure:NO value:nil];
	NSTextField *code = [sheet addFieldWithLabel:NSLocalizedString(@"Invitation code:", @"sync create account sheet: invitation code label") secure:NO value:nil];
	NSTextField *password = [sheet addFieldWithLabel:NSLocalizedString(@"Password:", @"sync sheet: password label") secure:YES value:nil];
	NSTextField *again = [sheet addFieldWithLabel:NSLocalizedString(@"Repeat password:", @"sync sheet: repeat password label") secure:YES value:nil];
	[sheet addNote:NSLocalizedString(@"If you forget this password, your synced data can't be recovered.", @"sync sheet: password can't be recovered (spec copy)")];
	sheet.action = ^(SPSyncFormSheet *s, void (^done)(NSError *)) {
		NSString *e = SPSyncTrimmed(email.stringValue), *c = SPSyncTrimmed(code.stringValue);
		if (!e.length || !c.length || !password.stringValue.length) { done(SPSyncSheetError(NSLocalizedString(@"Enter your email, the invitation code and a password.", @"sync create account sheet: missing fields"))); return; }
		if (![password.stringValue isEqualToString:again.stringValue]) { done(SPSyncSheetError(NSLocalizedString(@"The passwords don't match.", @"sync sheet: passwords differ"))); return; }
		[service createAccountWithServer:service.serverURL email:e invitationCode:c password:password.stringValue deferringFirstPass:YES completion:done];
	};
	sheet.onClose = ^(BOOL ok) {
		if (ok) dispatch_async(dispatch_get_main_queue(), ^{ [self beginChoiceSheetForWindow:window service:service completion:^{ if (completion) completion(YES); }]; });
		else if (completion) completion(NO);
	};
	// Finished after its sheet went away: start syncing with the account's current choice (never stay waiting)
	sheet.succeededAfterClose = ^{ [service confirmAccountChoiceWithCompletion:nil]; };
	[sheet beginOnWindow:window];
}

+ (void)beginChoiceSheetForWindow:(NSWindow *)window service:(SPSyncService *)service completion:(void (^)(void))completion
{
	SPSyncFormSheet *sheet = [[SPSyncFormSheet alloc] initWithTitle:NSLocalizedString(@"What should sync?", @"sync choice sheet: title")
	                                                        okTitle:NSLocalizedString(@"Done", @"sync choice sheet: done button")];
	// Right after sign-in (awaitingChoice) the first pass waits for this sheet: it closes at once and the confirmed
	// choice (Cancel: the account's current one) starts the pass, so the first-sync question comes after it, alone.
	BOOL confirming = service.awaitingChoice;
	sheet.cancelButton.hidden = !confirming;
	NSStackView *stack = sheet.stack;
	NSUInteger index = [stack.arrangedSubviews indexOfObject:sheet.errorLabel];

	NSButton *favoritesOnly = [NSButton radioButtonWithTitle:NSLocalizedString(@"Favorites only", @"sync: favorites only radio") target:sheet action:@selector(choiceChanged:)];
	NSButton *withPasswords = [NSButton radioButtonWithTitle:NSLocalizedString(@"Favorites and passwords", @"sync: favorites and passwords radio") target:sheet action:@selector(choiceChanged:)];
	NSButton *scripts = [NSButton checkboxWithTitle:NSLocalizedString(@"Sync query scripts", @"sync: sync query scripts checkbox") target:nil action:nil];
	NSButton *queryFavorites = [NSButton checkboxWithTitle:NSLocalizedString(@"Sync query favorites", @"sync: sync query favorites checkbox") target:nil action:nil];
	favoritesOnly.state = service.syncPasswords ? NSControlStateValueOff : NSControlStateValueOn;
	withPasswords.state = service.syncPasswords ? NSControlStateValueOn : NSControlStateValueOff;
	scripts.state = service.syncQueryScripts ? NSControlStateValueOn : NSControlStateValueOff;
	queryFavorites.state = service.syncQueryFavorites ? NSControlStateValueOn : NSControlStateValueOff;

	NSArray *views = @[favoritesOnly, SPSyncWrappingLabel([self favoritesOnlyWarning], YES), withPasswords, SPSyncWrappingLabel([self favoritesAndPasswordsWarning], YES), scripts, queryFavorites];
	for (NSView *view in views) [stack insertArrangedSubview:view atIndex:index++];
	[stack setCustomSpacing:4 afterView:favoritesOnly];
	[stack setCustomSpacing:4 afterView:withPasswords];

	if (confirming) {
		sheet.action = nil; // Done closes
		sheet.onClose = ^(BOOL ok) {
			BOOL passwords = ok ? withPasswords.state == NSControlStateValueOn : service.syncPasswords;
			BOOL syncScripts = ok ? scripts.state == NSControlStateValueOn : service.syncQueryScripts;
			BOOL syncQueryFavorites = ok ? queryFavorites.state == NSControlStateValueOn : service.syncQueryFavorites;
			dispatch_async(dispatch_get_main_queue(), ^{
				[service confirmChoiceWithSyncPasswords:passwords syncQueryScripts:syncScripts syncQueryFavorites:syncQueryFavorites completion:^(NSError *error) {
					if (error && window.visible) {
						NSAlert *alert = [[NSAlert alloc] init];
						alert.alertStyle = NSAlertStyleWarning;
						alert.messageText = NSLocalizedString(@"What syncs couldn't be changed", @"sync pane: change what syncs failed");
						alert.informativeText = error.localizedDescription ?: @"";
						if (window.attachedSheet) [alert runModal]; else [alert beginSheetModalForWindow:window completionHandler:nil];
					}
				}];
				if (completion) completion();
			});
		};
	} else {
		sheet.action = ^(SPSyncFormSheet *s, void (^done)(NSError *)) {
			BOOL passwords = withPasswords.state == NSControlStateValueOn;
			BOOL syncScripts = scripts.state == NSControlStateValueOn;
			BOOL syncQueryFavorites = queryFavorites.state == NSControlStateValueOn;
			if (passwords == service.syncPasswords && syncScripts == service.syncQueryScripts && syncQueryFavorites == service.syncQueryFavorites) { done(nil); return; }
			[service setSyncPasswords:passwords syncQueryScripts:syncScripts syncQueryFavorites:syncQueryFavorites completion:done];
		};
		sheet.onClose = ^(BOOL ok) { if (completion) completion(); };
	}
	[sheet beginOnWindow:window];
}

#pragma mark Questions

+ (NSAlert *)firstSyncAlertWithLocalCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount
{
	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"This Mac has %lu favorites and your account has %lu.", @"sync first-sync question: title (spec copy)"), (unsigned long)localCount, (unsigned long)accountCount];
	alert.informativeText = NSLocalizedString(@"Merge keeps both (matching favorites are joined). Use This Mac's makes the account match this Mac; Use the Account's makes this Mac match the account (after a backup of your favorites). Cancel pauses sync until you press Sync Now.", @"sync first-sync question: explanation");
	[alert addButtonWithTitle:NSLocalizedString(@"Merge", @"sync first-sync question: merge")];
	[alert addButtonWithTitle:NSLocalizedString(@"Use This Mac's", @"sync first-sync question: use this mac's")];
	[alert addButtonWithTitle:NSLocalizedString(@"Use the Account's", @"sync first-sync question: use the account's")];
	NSButton *cancel = [alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"sync first-sync question: cancel")];
	cancel.keyEquivalent = @"\e";
	return alert;
}

+ (NSAlert *)deletionAlertWithNames:(NSArray<NSString *> *)names total:(NSUInteger)total
{
	NSArray *shown = names.count > 10 ? [[names subarrayWithRange:NSMakeRange(0, 10)] arrayByAddingObject:@"…"] : names;
	NSAlert *alert = [[NSAlert alloc] init];
	alert.alertStyle = NSAlertStyleWarning;
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Sync would delete %lu favorites: %@", @"sync deletion question: title (spec copy)"), (unsigned long)names.count, [shown componentsJoinedByString:@", "]];
	alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"They were deleted on another device (%lu of your %lu favorites). A backup of your favorites is made before anything is deleted. Keep Them puts them back on all your devices.", @"sync deletion question: explanation (keep restores)"), (unsigned long)names.count, (unsigned long)total];
	// The first button is the default and sits on the right: [Delete] [Keep Them]
	[alert addButtonWithTitle:NSLocalizedString(@"Keep Them", @"sync deletion question: keep them")];
	NSButton *delete = [alert addButtonWithTitle:NSLocalizedString(@"Delete", @"sync deletion question: delete")];
	delete.hasDestructiveAction = YES;
	return alert;
}

+ (NSAlert *)removalAlertWithNames:(NSArray<NSString *> *)names total:(NSUInteger)total
{
	NSArray *shown = names.count > 10 ? [[names subarrayWithRange:NSMakeRange(0, 10)] arrayByAddingObject:@"…"] : names;
	NSAlert *alert = [[NSAlert alloc] init];
	alert.alertStyle = NSAlertStyleWarning;
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Remove %lu favorites from all your devices?", @"sync outgoing deletion question: title"), (unsigned long)names.count];
	alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"%@ (%lu of the %lu favorites in your account) are no longer on this Mac. Restore Them brings them back from your account; Remove deletes them on all your devices.", @"sync outgoing deletion question: explanation"), [shown componentsJoinedByString:@", "], (unsigned long)names.count, (unsigned long)total];
	// The first button is the default and sits on the right: [Remove] [Restore Them]
	[alert addButtonWithTitle:NSLocalizedString(@"Restore Them", @"sync outgoing deletion question: restore them")];
	NSButton *remove = [alert addButtonWithTitle:NSLocalizedString(@"Remove", @"sync outgoing deletion question: remove")];
	remove.hasDestructiveAction = YES;
	return alert;
}

/// Synchronously: a sheet on the prompt window (a nested modal run loop until it ends), else app-modal.
+ (NSModalResponse)runAlert:(NSAlert *)alert
{
	NSWindow *window = [self promptWindow];
	if (!window) {
		// App-modal; when Sequel Plus isn't the active app the Dock icon bounces until the person comes to answer
		if (!NSApp.active) [NSApp requestUserAttention:NSCriticalRequest];
		return [alert runModal];
	}
	[alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
		[NSApp stopModalWithCode:response];
	}];
	return [NSApp runModalForWindow:alert.window];
}

+ (SPSyncFirstSyncChoice)askFirstSyncWithLocalCount:(NSUInteger)localCount accountCount:(NSUInteger)accountCount
{
	switch ([self runAlert:[self firstSyncAlertWithLocalCount:localCount accountCount:accountCount]]) {
		case NSAlertFirstButtonReturn: return SPSyncFirstSyncChoiceMerge;
		case NSAlertSecondButtonReturn: return SPSyncFirstSyncChoiceUseThisMac;
		case NSAlertThirdButtonReturn: return SPSyncFirstSyncChoiceUseAccount;
		default: return SPSyncFirstSyncChoiceCancel;
	}
}

+ (BOOL)askDeletionOfNames:(NSArray<NSString *> *)names total:(NSUInteger)total
{
	return [self runAlert:[self deletionAlertWithNames:names total:total]] == NSAlertSecondButtonReturn;
}

+ (BOOL)askRemovalOfNames:(NSArray<NSString *> *)names total:(NSUInteger)total
{
	return [self runAlert:[self removalAlertWithNames:names total:total]] == NSAlertSecondButtonReturn;
}

+ (NSWindow *)promptWindow
{
	// Only a window the person is looking at: the app active and the Sync pane's window key or main (a sheet on a window
	// behind others or on another Space would leave the app looking frozen while the engine waits)
	NSWindow *window = SPSyncPromptView.window;
	if (!NSApp.active || !window.visible || window.miniaturized || window.attachedSheet) return nil;
	if (!window.keyWindow && !window.mainWindow) return nil;
	if (!(window.occlusionState & NSWindowOcclusionStateVisible)) return nil;
	return window;
}

+ (void)setPromptView:(NSView *)view
{
	SPSyncPromptView = view;
}

+ (void)installPresentersOnService:(SPSyncService *)service
{
	service.deletionPresenter = ^BOOL(NSArray<NSString *> *names, NSUInteger total) {
		return [SPSyncSheets askDeletionOfNames:names total:total];
	};
	service.removalPresenter = ^BOOL(NSArray<NSString *> *names, NSUInteger total) {
		return [SPSyncSheets askRemovalOfNames:names total:total];
	};
	service.firstSyncPresenter = ^SPSyncFirstSyncChoice(NSUInteger localCount, NSUInteger accountCount) {
		return [SPSyncSheets askFirstSyncWithLocalCount:localCount accountCount:accountCount];
	};
}

@end
