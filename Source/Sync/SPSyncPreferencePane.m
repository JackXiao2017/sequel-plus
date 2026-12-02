//
//  SPSyncPreferencePane.m
//  Sequel Plus
//
//  Layout (fixed size, top-down):
//    (no service address: it is https://sync.hklobster.com; tests set SPSyncService.serverURL)
//    <status>                                  [Sign In…] [Create Account…]   (signed in: [Sync Now] [Sign Out])
//    <message: paused / error / mode message>
//    ─────────────────────────────────────────────────────
//    What syncs:  (•) Favorites only
//                 ( ) Favorites and passwords
//                 <the selected mode's warning>
//                 [x] Sync query scripts
//    Auto sync:   [Every 5 minutes ▾]  (how often it checks other devices; changes here are always sent)
//    Passwords that couldn't be read silently: …          [Read from Keychain]
//    Devices:     [MacBook Pro (this Mac)      ▾]          [Sign Out Device]
//

#import "SPSyncPreferencePane.h"
#import "SPSyncService.h"
#import "SPSyncSheets.h"
#import "SPConstants.h"

static const CGFloat SPSyncPaneWidth = 600;
static const CGFloat SPSyncPaneHeight = 410;

/// Top-down coordinates.
@interface SPSyncPaneView : NSView
@end

@implementation SPSyncPaneView
- (BOOL)isFlipped { return YES; }
@end

@interface SPSyncPreferencePane ()
@property (nonatomic, strong, readwrite) NSTextField *statusLabel;
@property (nonatomic, strong, readwrite) NSTextField *messageLabel;
@property (nonatomic, strong, readwrite) NSButton *signInButton;
@property (nonatomic, strong, readwrite) NSButton *createAccountButton;
@property (nonatomic, strong, readwrite) NSButton *syncNowButton;
@property (nonatomic, strong, readwrite) NSButton *signOutButton;
@property (nonatomic, strong, readwrite) NSButton *favoritesOnlyRadio;
@property (nonatomic, strong, readwrite) NSButton *favoritesAndPasswordsRadio;
@property (nonatomic, strong, readwrite) NSTextField *modeDescriptionLabel;
@property (nonatomic, strong, readwrite) NSButton *syncQueryScriptsCheckbox;
@property (nonatomic, strong, readwrite) NSButton *syncQueryFavoritesCheckbox;
@property (nonatomic, strong, readwrite) NSPopUpButton *autoSyncPopUp;
@property (nonatomic, strong, readwrite) NSTextField *autoSyncNoteLabel;
@property (nonatomic, strong, readwrite) NSTextField *unreadableLabel;
@property (nonatomic, strong, readwrite) NSButton *readFromKeychainButton;
@property (nonatomic, strong, readwrite) NSPopUpButton *devicesPopUp;
@property (nonatomic, strong, readwrite) NSButton *signOutDeviceButton;
@end

@implementation SPSyncPreferencePane
{
	NSTextField *_whatSyncsLabel;
	NSTextField *_autoSyncLabel;
	NSTextField *_devicesLabel;
	NSBox *_separator;
	NSArray<NSDictionary *> *_devices;
	BOOL _wasSignedIn;
	BOOL _applyingChoice;
	BOOL _readingKeychain;
	BOOL _busy; // sign-out, device removal
}

#pragma mark - Setup

- (instancetype)init
{
	return [self initWithService:[SPSyncService sharedService]];
}

- (instancetype)initWithService:(SPSyncService *)service
{
	if ((self = [super initWithNibName:nil bundle:nil])) {
		_service = service;
		[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(statusDidChange:) name:SPSyncStatusDidChangeNotification object:service];
	}
	return self;
}

- (instancetype)initWithNibName:(NSNibName)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
	return [self initWithService:[SPSyncService sharedService]];
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
	return [self initWithService:[SPSyncService sharedService]];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

static NSTextField *SPSyncLabel(NSString *text, NSRect frame)
{
	NSTextField *label = [NSTextField labelWithString:text ?: @""];
	label.frame = frame;
	label.lineBreakMode = NSLineBreakByTruncatingTail;
	return label;
}

static NSTextField *SPSyncSmallWrappingLabel(NSRect frame)
{
	NSTextField *label = [NSTextField wrappingLabelWithString:@""];
	label.frame = frame;
	label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
	label.textColor = [NSColor secondaryLabelColor];
	label.selectable = NO;
	label.preferredMaxLayoutWidth = frame.size.width;
	return label;
}

- (NSButton *)pushButton:(NSString *)title action:(SEL)action frame:(NSRect)frame
{
	NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
	button.frame = frame;
	return button;
}

- (void)loadView
{
	SPSyncPaneView *view = [[SPSyncPaneView alloc] initWithFrame:NSMakeRect(0, 0, SPSyncPaneWidth, SPSyncPaneHeight)];
	const CGFloat left = 20, column = 120, right = SPSyncPaneWidth - 20, buttonH = 32;

	// Status and the account buttons (signed out / signed in share the same places)
	self.statusLabel = SPSyncLabel(@"", NSMakeRect(left, 22, 280, 17));
	[view addSubview:self.statusLabel];
	CGFloat b2 = 150, b1 = 110;
	self.createAccountButton = [self pushButton:NSLocalizedString(@"Create Account…", @"sync pane: create account button") action:@selector(createAccount:) frame:NSMakeRect(right - b2, 14, b2, buttonH)];
	self.signInButton = [self pushButton:NSLocalizedString(@"Sign In…", @"sync pane: sign in button") action:@selector(signIn:) frame:NSMakeRect(right - b2 - b1, 14, b1, buttonH)];
	self.signOutButton = [self pushButton:NSLocalizedString(@"Sign Out", @"sync pane: sign out button") action:@selector(signOut:) frame:NSMakeRect(right - b1, 14, b1, buttonH)];
	self.syncNowButton = [self pushButton:NSLocalizedString(@"Sync Now", @"sync pane: sync now button") action:@selector(syncNow:) frame:NSMakeRect(right - b1 - b1, 14, b1, buttonH)];
	for (NSButton *b in @[self.createAccountButton, self.signInButton, self.signOutButton, self.syncNowButton]) [view addSubview:b];

	// Paused / error / mode message
	self.messageLabel = SPSyncSmallWrappingLabel(NSMakeRect(left, 50, right - left, 30));
	[view addSubview:self.messageLabel];

	_separator = [[NSBox alloc] initWithFrame:NSMakeRect(left, 86, right - left, 1)];
	_separator.boxType = NSBoxSeparator;
	[view addSubview:_separator];

	// What syncs
	_whatSyncsLabel = SPSyncLabel(NSLocalizedString(@"What syncs:", @"sync pane: what syncs label"), NSMakeRect(left, 100, column - left - 8, 17));
	_whatSyncsLabel.alignment = NSTextAlignmentRight;
	[view addSubview:_whatSyncsLabel];
	self.favoritesOnlyRadio = [NSButton radioButtonWithTitle:NSLocalizedString(@"Favorites only", @"sync: favorites only radio") target:self action:@selector(changeWhatSyncs:)];
	self.favoritesOnlyRadio.frame = NSMakeRect(column, 99, right - column, 18);
	self.favoritesAndPasswordsRadio = [NSButton radioButtonWithTitle:NSLocalizedString(@"Favorites and passwords", @"sync: favorites and passwords radio") target:self action:@selector(changeWhatSyncs:)];
	self.favoritesAndPasswordsRadio.frame = NSMakeRect(column, 121, right - column, 18);
	self.modeDescriptionLabel = SPSyncSmallWrappingLabel(NSMakeRect(column + 18, 143, right - column - 18, 44));
	self.syncQueryScriptsCheckbox = [NSButton checkboxWithTitle:NSLocalizedString(@"Sync query scripts", @"sync: sync query scripts checkbox") target:self action:@selector(changeWhatSyncs:)];
	self.syncQueryScriptsCheckbox.frame = NSMakeRect(column, 191, right - column, 18);
	self.syncQueryScriptsCheckbox.toolTip = NSLocalizedString(@"The Query editor's text of each favorite syncs to your other devices.", @"sync pane: sync query scripts tooltip");
	self.syncQueryFavoritesCheckbox = [NSButton checkboxWithTitle:NSLocalizedString(@"Sync query favorites", @"sync: sync query favorites checkbox") target:self action:@selector(changeWhatSyncs:)];
	self.syncQueryFavoritesCheckbox.frame = NSMakeRect(column, 213, right - column, 18);
	self.syncQueryFavoritesCheckbox.toolTip = NSLocalizedString(@"The Query tab's Favorites menu (MySQL's global favorites and PostgreSQL's) syncs to your other devices. Favorites saved in a .spf file stay in it.", @"sync pane: sync query favorites tooltip");
	for (NSView *v in @[self.favoritesOnlyRadio, self.favoritesAndPasswordsRadio, self.modeDescriptionLabel, self.syncQueryScriptsCheckbox, self.syncQueryFavoritesCheckbox]) [view addSubview:v];

	// How often other devices' changes are checked
	_autoSyncLabel = SPSyncLabel(NSLocalizedString(@"Auto sync:", @"sync pane: automatic sync interval label"), NSMakeRect(left, 248, column - left - 8, 17));
	_autoSyncLabel.alignment = NSTextAlignmentRight;
	self.autoSyncPopUp = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(column - 3, 242, 190, 26) pullsDown:NO];
	for (NSNumber *interval in [SPSyncService autoSyncIntervals]) {
		[self.autoSyncPopUp addItemWithTitle:[SPSyncPreferencePane titleForAutoSyncInterval:interval.doubleValue]];
		self.autoSyncPopUp.lastItem.representedObject = interval;
	}
	self.autoSyncPopUp.target = self;
	self.autoSyncPopUp.action = @selector(changeAutoSyncInterval:);
	self.autoSyncNoteLabel = SPSyncSmallWrappingLabel(NSMakeRect(column, 272, right - column, 30));
	self.autoSyncNoteLabel.stringValue = NSLocalizedString(@"How often this Mac checks for changes from your other devices. Changes made on this Mac are always sent a few seconds after you make them.", @"sync pane: automatic sync interval note");
	for (NSView *v in @[_autoSyncLabel, self.autoSyncPopUp, self.autoSyncNoteLabel]) [view addSubview:v];

	// Passwords that couldn't be read silently
	CGFloat readW = 160;
	self.unreadableLabel = SPSyncSmallWrappingLabel(NSMakeRect(left, 312, right - left - readW - 12, 44));
	self.unreadableLabel.textColor = [NSColor labelColor];
	self.readFromKeychainButton = [self pushButton:NSLocalizedString(@"Read from Keychain", @"sync pane: read unreadable passwords from the keychain button") action:@selector(readFromKeychain:) frame:NSMakeRect(right - readW, 312, readW, buttonH)];
	self.readFromKeychainButton.toolTip = NSLocalizedString(@"Reads these passwords from the Keychain (macOS may ask you to allow it) and syncs them.", @"sync pane: read from keychain tooltip");
	[view addSubview:self.unreadableLabel];
	[view addSubview:self.readFromKeychainButton];

	// Devices
	_devicesLabel = SPSyncLabel(NSLocalizedString(@"Devices:", @"sync pane: devices label"), NSMakeRect(left, 362, column - left - 8, 17));
	_devicesLabel.alignment = NSTextAlignmentRight;
	[view addSubview:_devicesLabel];
	CGFloat deviceW = 150;
	self.devicesPopUp = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(column, 356, right - column - deviceW - 12, 26) pullsDown:NO];
	self.devicesPopUp.target = self;
	self.devicesPopUp.action = @selector(deviceSelected:);
	self.signOutDeviceButton = [self pushButton:NSLocalizedString(@"Sign Out Device", @"sync pane: sign out device button") action:@selector(signOutDevice:) frame:NSMakeRect(right - deviceW, 353, deviceW, buttonH)];
	self.signOutDeviceButton.toolTip = NSLocalizedString(@"Signs the selected device out of sync. It keeps its favorites and has to sign in again to sync.", @"sync pane: sign out device tooltip");
	[view addSubview:self.devicesPopUp];
	[view addSubview:self.signOutDeviceButton];

	self.view = view;
	[SPSyncSheets setPromptView:view];
	[self updateFromService];
}

#pragma mark - SPPreferencePaneProtocol

- (NSView *)preferencePaneView
{
	return self.view;
}

- (NSImage *)preferencePaneIcon
{
	return [NSImage imageWithSystemSymbolName:@"arrow.triangle.2.circlepath" accessibilityDescription:NSLocalizedString(@"Sync", @"sync preference pane name")];
}

- (NSString *)preferencePaneName
{
	return NSLocalizedString(@"Sync", @"sync preference pane name");
}

- (NSString *)preferencePaneIdentifier
{
	return SPPreferenceToolbarSync;
}

- (NSString *)preferencePaneToolTip
{
	return NSLocalizedString(@"Sync Preferences", @"sync preference pane tooltip");
}

- (BOOL)preferencePaneAllowsResizing
{
	return NO;
}

- (void)preferencePaneWillBeShown
{
	(void)self.view;
	[SPSyncSheets setPromptView:self.view];
	[self updateFromService];
	if (self.service.signedIn) [self reloadDevices];
}

#pragma mark - Status

- (void)statusDidChange:(NSNotification *)notification
{
	if (!self.isViewLoaded) return;
	[self updateFromService];
}

- (NSString *)lastSyncedText
{
	NSDate *date = self.service.lastSyncDate;
	if (!date) return NSLocalizedString(@"Not synced yet", @"sync pane: never synced");
	NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
	formatter.timeStyle = NSDateFormatterShortStyle;
	formatter.dateStyle = [[NSCalendar currentCalendar] isDateInToday:date] ? NSDateFormatterNoStyle : NSDateFormatterShortStyle;
	return [NSString stringWithFormat:NSLocalizedString(@"Last synced %@", @"sync pane: last synced (time)"), [formatter stringFromDate:date]];
}

- (void)updateFromService
{
	if (!self.isViewLoaded) return;
	SPSyncService *service = self.service;
	SPSyncStatus status = service.status;
	BOOL signedIn = service.signedIn;
	BOOL needsSignIn = status == SPSyncStatusNeedsSignIn;
	BOOL syncing = status == SPSyncStatusSyncing;

	// Service address: editable only while signed out (signed in, it is the account's)

	// Status line
	if (!signedIn) {
		self.statusLabel.stringValue = NSLocalizedString(@"Signed out.", @"sync pane: signed out status");
	} else {
		NSString *state = needsSignIn ? NSLocalizedString(@"Sign in again to sync", @"sync pane: needs sign-in status")
		                : syncing ? NSLocalizedString(@"Syncing…", @"sync pane: syncing status")
		                : [self lastSyncedText];
		self.statusLabel.stringValue = [NSString stringWithFormat:@"%@ · %@", service.email ?: @"", state];
	}
	self.statusLabel.toolTip = self.statusLabel.stringValue;

	// Account buttons
	self.signInButton.hidden = signedIn && !needsSignIn;
	self.signInButton.enabled = !_busy;
	self.createAccountButton.hidden = signedIn;
	self.createAccountButton.enabled = !_busy;
	self.syncNowButton.hidden = !signedIn || needsSignIn;
	self.syncNowButton.enabled = !syncing && !_busy;
	self.signOutButton.hidden = !signedIn;
	self.signOutButton.enabled = !_busy;
	// NeedsSignIn shows [Sign In…] [Sign Out] in the two right-hand places
	NSRect signInFrame = self.signInButton.frame;
	signInFrame.origin.x = needsSignIn ? NSMinX(self.signOutButton.frame) - NSWidth(signInFrame) : NSMinX(self.createAccountButton.frame) - NSWidth(signInFrame);
	self.signInButton.frame = signInFrame;

	// Message: the pause, else the service's error or mode message
	NSString *message = @"";
	NSColor *color = [NSColor secondaryLabelColor];
	if (signedIn && service.awaitingChoice && !needsSignIn) {
		message = NSLocalizedString(@"Choose what syncs, or press Sync Now, to start syncing", @"sync pane: waiting for the choice after sign-in");
		color = [NSColor systemOrangeColor];
	} else if (signedIn && service.paused && !syncing) {
		message = NSLocalizedString(@"Sync paused — press Sync Now to continue", @"sync pane: paused message");
		color = [NSColor systemOrangeColor];
	} else if (service.lastErrorMessage.length && signedIn) {
		message = service.lastErrorMessage;
		if (status == SPSyncStatusError || needsSignIn) color = [NSColor systemRedColor];
	}
	self.messageLabel.stringValue = message;
	self.messageLabel.textColor = color;
	self.messageLabel.toolTip = message.length ? message : nil;

	// What syncs
	BOOL showChoice = signedIn;
	BOOL canChoose = signedIn && !needsSignIn && !_applyingChoice;
	_separator.hidden = !showChoice;
	_whatSyncsLabel.hidden = !showChoice;
	for (NSButton *b in @[self.favoritesOnlyRadio, self.favoritesAndPasswordsRadio, self.syncQueryScriptsCheckbox, self.syncQueryFavoritesCheckbox]) {
		b.hidden = !showChoice;
		b.enabled = canChoose;
	}
	self.modeDescriptionLabel.hidden = !showChoice;
	if (!_applyingChoice) {
		self.favoritesOnlyRadio.state = service.syncPasswords ? NSControlStateValueOff : NSControlStateValueOn;
		self.favoritesAndPasswordsRadio.state = service.syncPasswords ? NSControlStateValueOn : NSControlStateValueOff;
		self.syncQueryScriptsCheckbox.state = service.syncQueryScripts ? NSControlStateValueOn : NSControlStateValueOff;
		self.syncQueryFavoritesCheckbox.state = service.syncQueryFavorites ? NSControlStateValueOn : NSControlStateValueOff;
	}
	[self updateModeDescription];

	// Auto sync (this Mac's choice)
	for (NSView *v in @[_autoSyncLabel, self.autoSyncPopUp, self.autoSyncNoteLabel]) v.hidden = !showChoice;
	self.autoSyncPopUp.enabled = signedIn && !needsSignIn;
	[self selectAutoSyncInterval];

	// Passwords that couldn't be read silently
	NSArray<NSString *> *unreadable = service.unreadableFavoriteNames;
	BOOL showUnreadable = signedIn && service.syncPasswords && unreadable.count > 0;
	self.unreadableLabel.hidden = !showUnreadable;
	self.readFromKeychainButton.hidden = !showUnreadable;
	self.readFromKeychainButton.enabled = !_readingKeychain;
	if (showUnreadable) {
		NSArray *shown = unreadable.count > 6 ? [[unreadable subarrayWithRange:NSMakeRange(0, 6)] arrayByAddingObject:@"…"] : unreadable;
		self.unreadableLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"Passwords that couldn't be read silently: %@. They don't sync until you read them from the Keychain or enter them again in the favorite.", @"sync pane: unreadable passwords (names)"), [shown componentsJoinedByString:@", "]];
		self.unreadableLabel.toolTip = [unreadable componentsJoinedByString:@"\n"];
	}

	// Devices
	BOOL showDevices = signedIn && !needsSignIn;
	_devicesLabel.hidden = !showDevices;
	self.devicesPopUp.hidden = !showDevices;
	self.signOutDeviceButton.hidden = !showDevices;
	if (signedIn && !_wasSignedIn) {
		_devices = nil;
		[self.devicesPopUp removeAllItems];
		if (showDevices) [self reloadDevices];
	}
	if (!signedIn) {
		_devices = nil;
		[self.devicesPopUp removeAllItems];
	}
	_wasSignedIn = signedIn;
	[self updateDeviceButton];
}

- (void)updateModeDescription
{
	BOOL passwords = self.favoritesAndPasswordsRadio.state == NSControlStateValueOn;
	self.modeDescriptionLabel.stringValue = passwords ? [SPSyncSheets favoritesAndPasswordsWarning] : [SPSyncSheets favoritesOnlyWarning];
}

#pragma mark - Auto sync

+ (NSString *)titleForAutoSyncInterval:(NSTimeInterval)interval
{
	switch ((NSInteger)interval) {
		case 0: return NSLocalizedString(@"Off", @"sync pane: automatic sync off");
		case 60: return NSLocalizedString(@"Every minute", @"sync pane: automatic sync every minute");
		case 300: return NSLocalizedString(@"Every 5 minutes", @"sync pane: automatic sync every 5 minutes");
		case 600: return NSLocalizedString(@"Every 10 minutes", @"sync pane: automatic sync every 10 minutes");
		case 900: return NSLocalizedString(@"Every 15 minutes", @"sync pane: automatic sync every 15 minutes");
		case 1800: return NSLocalizedString(@"Every 30 minutes", @"sync pane: automatic sync every 30 minutes");
		case 3600: return NSLocalizedString(@"Every hour", @"sync pane: automatic sync every hour");
		case 14400: return NSLocalizedString(@"Every 4 hours", @"sync pane: automatic sync every 4 hours");
		case 86400: return NSLocalizedString(@"Every day", @"sync pane: automatic sync every day");
		default: return [NSString stringWithFormat:NSLocalizedString(@"Every %ld seconds", @"sync pane: automatic sync other interval (seconds)"), (long)interval];
	}
}

/// Shows the service's interval (one that isn't a choice, e.g. a test's, gets its own item).
- (void)selectAutoSyncInterval
{
	NSTimeInterval current = self.service.periodicInterval;
	for (NSMenuItem *item in self.autoSyncPopUp.itemArray) {
		if ([item.representedObject doubleValue] == current) { [self.autoSyncPopUp selectItem:item]; return; }
	}
	for (NSMenuItem *item in [self.autoSyncPopUp.itemArray copy]) {
		if (![[SPSyncService autoSyncIntervals] containsObject:item.representedObject]) [self.autoSyncPopUp removeItemAtIndex:[self.autoSyncPopUp indexOfItem:item]];
	}
	[self.autoSyncPopUp addItemWithTitle:[SPSyncPreferencePane titleForAutoSyncInterval:current]];
	self.autoSyncPopUp.lastItem.representedObject = @(current);
	[self.autoSyncPopUp selectItem:self.autoSyncPopUp.lastItem];
}

- (IBAction)changeAutoSyncInterval:(id)sender
{
	NSNumber *interval = self.autoSyncPopUp.selectedItem.representedObject;
	if (![interval isKindOfClass:[NSNumber class]]) return;
	self.service.periodicInterval = interval.doubleValue;
}

#pragma mark - Devices

- (void)reloadDevices
{
	if (!self.service.signedIn) return;
	__weak SPSyncPreferencePane *weakSelf = self;
	[self.service devicesWithCompletion:^(NSArray<NSDictionary *> *devices, NSError *error) {
		SPSyncPreferencePane *pane = weakSelf;
		if (!pane || !devices) return;
		[pane showDevices:devices];
	}];
}

- (void)showDevices:(NSArray<NSDictionary *> *)devices
{
	NSString *selectedID = [self selectedDevice][@"id"];
	_devices = [devices copy];
	[self.devicesPopUp removeAllItems];
	for (NSDictionary *device in _devices) {
		NSString *name = [device[@"name"] isKindOfClass:[NSString class]] && [device[@"name"] length] ? device[@"name"] : NSLocalizedString(@"Unnamed device", @"sync pane: device without a name");
		if ([device[@"current"] boolValue]) name = [NSString stringWithFormat:NSLocalizedString(@"%@ (this Mac)", @"sync pane: this Mac's device name"), name];
		// Duplicate titles collapse in a pop-up: add, then retitle the new item
		[self.devicesPopUp addItemWithTitle:[NSString stringWithFormat:@"%lu", (unsigned long)self.devicesPopUp.numberOfItems]];
		NSMenuItem *item = self.devicesPopUp.lastItem;
		item.title = name;
		item.representedObject = device;
		if (selectedID && [device[@"id"] isEqual:selectedID]) [self.devicesPopUp selectItem:item];
	}
	[self updateDeviceButton];
}

- (NSDictionary *)selectedDevice
{
	id device = self.devicesPopUp.selectedItem.representedObject;
	return [device isKindOfClass:[NSDictionary class]] ? device : nil;
}

- (void)deviceSelected:(id)sender
{
	[self updateDeviceButton];
}

- (void)updateDeviceButton
{
	NSDictionary *device = [self selectedDevice];
	// This Mac signs out with Sign Out (which writes the synced passwords back first)
	self.signOutDeviceButton.enabled = device && ![device[@"current"] boolValue] && !_busy;
}

- (IBAction)signOutDevice:(id)sender
{
	NSDictionary *device = [self selectedDevice];
	NSString *deviceID = device[@"id"];
	if (![deviceID isKindOfClass:[NSString class]] || [device[@"current"] boolValue]) return;

	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Sign out “%@”?", @"sync pane: sign out device question"), self.devicesPopUp.titleOfSelectedItem];
	alert.informativeText = NSLocalizedString(@"That device stops syncing and keeps its favorites. It can sign in again with the account password.", @"sync pane: sign out device explanation");
	[alert addButtonWithTitle:NSLocalizedString(@"Sign Out Device", @"sync pane: sign out device button")];
	NSButton *cancel = [alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"sync sheet: cancel")];
	cancel.keyEquivalent = @"\e";
	[self runAlert:alert then:^(NSModalResponse response) {
		if (response != NSAlertFirstButtonReturn) return;
		self->_busy = YES;
		[self updateFromService];
		[self.service removeDevice:deviceID completion:^(NSError *error) {
			self->_busy = NO;
			[self updateFromService];
			if (error) [self showError:error title:NSLocalizedString(@"The device couldn't be signed out", @"sync pane: sign out device failed")];
			[self reloadDevices];
		}];
	}];
}

#pragma mark - Actions

- (IBAction)signIn:(id)sender
{
	NSWindow *window = self.view.window;
	if (!window) return;
	[SPSyncSheets beginSignInSheetForWindow:window service:self.service completion:^(BOOL signedIn) {
		[self updateFromService];
		if (signedIn) [self reloadDevices];
	}];
}

- (IBAction)createAccount:(id)sender
{
	NSWindow *window = self.view.window;
	if (!window) return;
	[SPSyncSheets beginCreateAccountSheetForWindow:window service:self.service completion:^(BOOL signedIn) {
		[self updateFromService];
		if (signedIn) [self reloadDevices];
	}];
}

- (IBAction)syncNow:(id)sender
{
	[self.service syncNow];
}

- (IBAction)signOut:(id)sender
{
	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = NSLocalizedString(@"Sign out of sync?", @"sync pane: sign out question");
	alert.informativeText = NSLocalizedString(@"Your favorites stay on this Mac. Synced passwords are written back to the Keychain. Your other devices keep syncing.", @"sync pane: sign out explanation");
	[alert addButtonWithTitle:NSLocalizedString(@"Sign Out", @"sync pane: sign out button")];
	NSButton *cancel = [alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"sync sheet: cancel")];
	cancel.keyEquivalent = @"\e";
	[self runAlert:alert then:^(NSModalResponse response) {
		if (response != NSAlertFirstButtonReturn) return;
		self->_busy = YES;
		[self updateFromService];
		[self.service signOutWithCompletion:^(NSError *error) {
			self->_busy = NO;
			[self updateFromService];
			if (error) [self showError:error title:NSLocalizedString(@"Sync couldn't sign out", @"sync pane: sign out failed")];
		}];
	}];
}

- (IBAction)changeWhatSyncs:(id)sender
{
	SPSyncService *service = self.service;
	if (!service.signedIn || _applyingChoice) return;
	BOOL passwords = self.favoritesAndPasswordsRadio.state == NSControlStateValueOn;
	BOOL scripts = self.syncQueryScriptsCheckbox.state == NSControlStateValueOn;
	BOOL queryFavorites = self.syncQueryFavoritesCheckbox.state == NSControlStateValueOn;
	[self updateModeDescription];
	if (passwords == service.syncPasswords && scripts == service.syncQueryScripts && queryFavorites == service.syncQueryFavorites) return;

	_applyingChoice = YES;
	[self updateFromService];
	void (^finished)(NSError *) = ^(NSError *error) {
		self->_applyingChoice = NO;
		[self updateFromService]; // the controls show the account's choice (unchanged when it failed)
		if (error) [self showError:error title:NSLocalizedString(@"What syncs couldn't be changed", @"sync pane: change what syncs failed")];
	};
	// Right after a deferred sign-in the choice made here is the confirmation: syncing starts with it
	if (service.awaitingChoice) [service confirmChoiceWithSyncPasswords:passwords syncQueryScripts:scripts syncQueryFavorites:queryFavorites completion:finished];
	else [service setSyncPasswords:passwords syncQueryScripts:scripts syncQueryFavorites:queryFavorites completion:finished];
}

- (IBAction)readFromKeychain:(id)sender
{
	if (_readingKeychain) return;
	_readingKeychain = YES;
	[self updateFromService];
	[self.service readUnreadablePasswordsFromKeychainWithCompletion:^(NSArray<NSString *> *readNames, NSArray<NSString *> *stillUnreadable, NSArray<NSString *> *notFoundNames) {
		self->_readingKeychain = NO;
		[self updateFromService];
		if (stillUnreadable.count || notFoundNames.count) {
			NSMutableArray *parts = [NSMutableArray array];
			if (stillUnreadable.count) [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"Couldn't be read: %@. Allow Sequel Plus to use these Keychain items when macOS asks (Always Allow), or enter the passwords again in the favorites.", @"sync pane: read from keychain, still unreadable (names)"), [stillUnreadable componentsJoinedByString:@", "]]];
			if (notFoundNames.count) [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"Not found in the Keychain: %@. Their passwords aren't stored under the favorites' current names (renamed?). Enter the passwords again in the favorites, then press Read from Keychain once more.", @"sync pane: read from keychain, not found (names)"), [notFoundNames componentsJoinedByString:@", "]]];
			NSAlert *alert = [[NSAlert alloc] init];
			alert.messageText = NSLocalizedString(@"Some passwords still couldn't be read", @"sync pane: read from keychain incomplete");
			alert.informativeText = [parts componentsJoinedByString:@"\n\n"];
			[self runAlert:alert then:nil];
		}
	}];
}

#pragma mark - Alerts

/// A sheet on the pane's window. Without a window (tests, a closed window) the alert isn't shown and the answer is the
/// second button (Cancel), so nothing happens that the person didn't confirm.
- (void)runAlert:(NSAlert *)alert then:(void (^)(NSModalResponse response))then
{
	NSWindow *window = self.view.window;
	if (!window) {
		if (then) then(NSAlertSecondButtonReturn);
		return;
	}
	[alert beginSheetModalForWindow:window completionHandler:then];
}

- (void)showError:(NSError *)error title:(NSString *)title
{
	NSAlert *alert = [[NSAlert alloc] init];
	alert.alertStyle = NSAlertStyleWarning;
	alert.messageText = title;
	alert.informativeText = error.localizedDescription ?: @"";
	if (self.view.window) [self runAlert:alert then:nil];
	else NSLog(@"%@: %@", title, error.localizedDescription);
}

@end
