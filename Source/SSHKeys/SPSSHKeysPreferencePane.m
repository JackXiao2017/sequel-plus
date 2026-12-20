//
//  SPSSHKeysPreferencePane.m
//  Sequel Plus
//

#import "SPSSHKeysPreferencePane.h"
#import "SPSSHDefaultKeys.h"
#import "SPKeychain.h"
#import "SPConstants.h"
#import "SPSyncService.h"
#import "SPSyncAppStore.h"
#import "SPSyncPayloads.h"
#import "SPSyncKeyFiles.h"
#import "SPSequelPlusMigration.h"
#import "SPFavoritesController.h"

static const CGFloat SPSSHKeysPaneWidth = 600;
static const CGFloat SPSSHKeysPaneHeight = 520;
static NSString * const SPSSHKeychainName = @"SSH";

/// Top-down coordinates.
@interface SPSSHKeysPaneView : NSView
@end

@implementation SPSSHKeysPaneView
- (BOOL)isFlipped { return YES; }
@end

@interface SPSSHKeysPreferencePane ()
@property (nonatomic, strong, readwrite) NSTableView *defaultKeysTable;
@property (nonatomic, strong, readwrite) NSTableView *otherKeysTable;
@property (nonatomic, strong, readwrite) NSButton *addDefaultButton, *removeDefaultButton, *moveUpButton, *moveDownButton, *defaultPassphraseButton;
@property (nonatomic, strong, readwrite) NSButton *addOtherButton, *removeOtherButton, *makeDefaultButton, *otherPassphraseButton;
@property (nonatomic, strong, readwrite) NSTextField *sharingLabel;
@property (nonatomic, strong, readwrite) NSTextField *outsideLabel;
@property (nonatomic, strong, readwrite) NSButton *keysInButton;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *keyFilesOutsideFolder;
@end

@implementation SPSSHKeysPreferencePane
{
	NSArray<NSString *> *_defaultPaths;
	NSArray<NSString *> *_otherPaths;
	NSDictionary<NSString *, NSArray<NSString *> *> *_usedBy; // key path → favorite names
}

- (instancetype)init
{
	return [self initWithDefaultKeys:[SPSSHDefaultKeys sharedKeys]];
}

- (instancetype)initWithDefaultKeys:(SPSSHDefaultKeys *)defaultKeys
{
	if ((self = [super initWithNibName:nil bundle:nil])) {
		_defaultKeys = defaultKeys;
		_keychain = [[SPKeychain alloc] init];
		_defaultPaths = @[];
		_otherPaths = @[];
		_usedBy = @{};
		_keyFilesOutsideFolder = @[];
		_favoritesSectionProvider = ^NSDictionary *{
			if (SPSequelPlusIsRunningTests()) return nil; // never the owner's favorites
			return [[SPFavoritesController sharedFavoritesController] favoritesSectionCopy];
		};
		_favoritesSectionWriter = ^BOOL(NSDictionary *section, NSDictionary *readSection) {
			if (SPSequelPlusIsRunningTests()) return NO;
			SPFavoritesController *favorites = [SPFavoritesController sharedFavoritesController];
			if (![favorites replaceFavoritesSection:section ifUnchangedSince:readSection]) return NO;
			[favorites saveFavorites];
			return YES;
		};
		__weak SPSSHKeysPreferencePane *weakSelf = self;
		_favoritesProvider = ^NSArray *{
			SPSSHKeysPreferencePane *me = weakSelf;
			NSDictionary *section = me.favoritesSectionProvider ? me.favoritesSectionProvider() : nil;
			return section ? [SPSyncPayloads favoritesByLocalKeyInSection:section].allValues : @[];
		};
		_folderChooser = ^NSURL *(NSString *keyPath) {
			SPSSHKeysPreferencePane *me = weakSelf;
			NSOpenPanel *panel = [NSOpenPanel openPanel];
			panel.canChooseFiles = NO;
			panel.canChooseDirectories = YES;
			panel.allowsMultipleSelection = NO;
			NSString *folder = [[keyPath stringByResolvingSymlinksInPath] stringByDeletingLastPathComponent];
			panel.directoryURL = [NSURL fileURLWithPath:folder isDirectory:YES];
			panel.message = [NSString stringWithFormat:NSLocalizedString(@"Sequel Plus needs your permission to read the SSH keys in “%@”. Choose that folder to copy them into Sequel Plus.", @"ssh keys pane: choose folder to allow reading keys"), folder.lastPathComponent];
			panel.prompt = NSLocalizedString(@"Allow", @"ssh keys pane: allow reading the folder");
			(void)me;
			return [panel runModal] == NSModalResponseOK ? panel.URL : nil;
		};
		_sharingProvider = ^BOOL{
			if (SPSequelPlusIsRunningTests()) return NO;
			SPSyncService *service = [SPSyncService sharedService];
			return service.signedIn && service.syncPasswords;
		};
		[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(defaultKeysDidChange:) name:SPSSHDefaultKeysDidChangeNotification object:defaultKeys];
	}
	return self;
}

- (instancetype)initWithNibName:(NSNibName)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
	@throw [NSException exceptionWithName:NSInternalInconsistencyException reason:@"Use -initWithDefaultKeys:" userInfo:nil];
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
	@throw [NSException exceptionWithName:NSInternalInconsistencyException reason:@"Use -initWithDefaultKeys:" userInfo:nil];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	for (NSTableView *table in @[_defaultKeysTable ?: [NSNull null], _otherKeysTable ?: [NSNull null]]) {
		if ([table isKindOfClass:[NSTableView class]]) { table.dataSource = nil; table.delegate = nil; }
	}
}

#pragma mark - View

static NSTextField *SPSSHLabel(NSString *text, NSRect frame)
{
	NSTextField *label = [NSTextField labelWithString:text ?: @""];
	label.frame = frame;
	label.font = [NSFont boldSystemFontOfSize:[NSFont systemFontSize]];
	return label;
}

static NSTextField *SPSSHNote(NSString *text, NSRect frame)
{
	NSTextField *label = [NSTextField wrappingLabelWithString:text ?: @""];
	label.frame = frame;
	label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
	label.textColor = [NSColor secondaryLabelColor];
	label.selectable = NO;
	label.preferredMaxLayoutWidth = frame.size.width;
	return label;
}

- (NSTableView *)tableWithFrame:(NSRect)frame inView:(NSView *)view
{
	NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:frame];
	scroll.hasVerticalScroller = YES;
	scroll.borderType = NSBezelBorder;
	NSTableView *table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
	for (NSArray *column in @[@[@"name", NSLocalizedString(@"Name", @"ssh keys pane: name column"), @170],
	                          @[@"usedBy", NSLocalizedString(@"Used by", @"ssh keys pane: used by column"), @270],
	                          @[@"status", NSLocalizedString(@"Status", @"ssh keys pane: status column"), @90]]) {
		NSTableColumn *tableColumn = [[NSTableColumn alloc] initWithIdentifier:column[0]];
		tableColumn.title = column[1];
		tableColumn.width = [column[2] doubleValue];
		tableColumn.editable = NO;
		[table addTableColumn:tableColumn];
	}
	table.usesAlternatingRowBackgroundColors = YES;
	table.allowsEmptySelection = YES;
	table.allowsMultipleSelection = NO;
	table.dataSource = self;
	table.delegate = self;
	scroll.documentView = table;
	[view addSubview:scroll];
	return table;
}

- (NSButton *)button:(NSString *)title action:(SEL)action frame:(NSRect)frame inView:(NSView *)view
{
	NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
	button.frame = frame;
	[view addSubview:button];
	return button;
}

- (void)loadView
{
	SPSSHKeysPaneView *view = [[SPSSHKeysPaneView alloc] initWithFrame:NSMakeRect(0, 0, SPSSHKeysPaneWidth, SPSSHKeysPaneHeight)];
	const CGFloat left = 20, right = SPSSHKeysPaneWidth - 20, width = right - left, h = 32;
	NSString *passphrase = NSLocalizedString(@"Passphrase…", @"ssh keys pane: passphrase button");
	NSString *passphraseTip = NSLocalizedString(@"Saves the key's passphrase in the Keychain, so connecting doesn't ask for it.", @"ssh keys pane: passphrase tooltip");

	// Default Keys
	[view addSubview:SPSSHLabel(NSLocalizedString(@"Default Keys", @"ssh keys pane: default keys title"), NSMakeRect(left, 16, width, 17))];
	[view addSubview:SPSSHNote(NSLocalizedString(@"Tried in this order for SSH connections set to Default Keys, then ssh's own keys and the ssh-agent.", @"ssh keys pane: default keys description"), NSMakeRect(left, 35, width, 16))];
	self.defaultKeysTable = [self tableWithFrame:NSMakeRect(left, 56, width, 104) inView:view];
	CGFloat y = 165;
	self.addDefaultButton = [self button:NSLocalizedString(@"Add…", @"ssh keys pane: add button") action:@selector(addDefaultKeys:) frame:NSMakeRect(left - 6, y, 84, h) inView:view];
	self.removeDefaultButton = [self button:NSLocalizedString(@"Remove", @"ssh keys pane: remove button") action:@selector(removeDefaultKey:) frame:NSMakeRect(left + 78, y, 90, h) inView:view];
	self.moveUpButton = [self button:NSLocalizedString(@"Move Up", @"ssh keys pane: move up button") action:@selector(moveKeyUp:) frame:NSMakeRect(left + 168, y, 100, h) inView:view];
	self.moveDownButton = [self button:NSLocalizedString(@"Move Down", @"ssh keys pane: move down button") action:@selector(moveKeyDown:) frame:NSMakeRect(left + 268, y, 110, h) inView:view];
	self.defaultPassphraseButton = [self button:passphrase action:@selector(editPassphrase:) frame:NSMakeRect(right - 124, y, 130, h) inView:view];
	self.defaultPassphraseButton.toolTip = passphraseTip;

	NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(left, 206, width, 1)];
	separator.boxType = NSBoxSeparator;
	[view addSubview:separator];

	// Other Keys
	[view addSubview:SPSSHLabel(NSLocalizedString(@"Other Keys", @"ssh keys pane: other keys title"), NSMakeRect(left, 218, width, 17))];
	[view addSubview:SPSSHNote(NSLocalizedString(@"Keys a connection can choose in its SSH Key menu; not tried by default.", @"ssh keys pane: other keys description"), NSMakeRect(left, 237, width, 16))];
	self.otherKeysTable = [self tableWithFrame:NSMakeRect(left, 258, width, 104) inView:view];
	y = 367;
	self.addOtherButton = [self button:NSLocalizedString(@"Add…", @"ssh keys pane: add button") action:@selector(addOtherKeys:) frame:NSMakeRect(left - 6, y, 84, h) inView:view];
	self.removeOtherButton = [self button:NSLocalizedString(@"Remove", @"ssh keys pane: remove button") action:@selector(removeOtherKey:) frame:NSMakeRect(left + 78, y, 90, h) inView:view];
	self.makeDefaultButton = [self button:NSLocalizedString(@"Make Default", @"ssh keys pane: make default button") action:@selector(makeDefault:) frame:NSMakeRect(left + 168, y, 120, h) inView:view];
	self.otherPassphraseButton = [self button:passphrase action:@selector(editPassphrase:) frame:NSMakeRect(right - 124, y, 130, h) inView:view];
	self.otherPassphraseButton.toolTip = passphraseTip;

	// Keys the favorites use from outside the folder
	CGFloat copyW = 140;
	self.outsideLabel = SPSSHNote(@"", NSMakeRect(left, 410, width - copyW - 12, 44));
	self.outsideLabel.textColor = [NSColor labelColor];
	[view addSubview:self.outsideLabel];
	self.keysInButton = [self button:NSLocalizedString(@"Copy Keys In…", @"ssh keys pane: copy the favorites' keys in") action:@selector(copyKeysIn:) frame:NSMakeRect(right - copyW + 6, 410, copyW, h) inView:view];
	self.keysInButton.toolTip = NSLocalizedString(@"Copies these keys into Sequel Plus's folder and sets the favorites to use the copies.", @"ssh keys pane: copy keys in tooltip");

	self.sharingLabel = SPSSHNote(@"", NSMakeRect(left, 462, width, 44));
	[view addSubview:self.sharingLabel];

	self.view = view;
	[self reload];
}

#pragma mark - SPPreferencePaneProtocol

- (NSView *)preferencePaneView { return self.view; }

- (NSImage *)preferencePaneIcon
{
	return [NSImage imageWithSystemSymbolName:@"key" accessibilityDescription:NSLocalizedString(@"SSH Keys", @"ssh keys preference pane name")];
}

- (NSString *)preferencePaneName { return NSLocalizedString(@"SSH Keys", @"ssh keys preference pane name"); }
- (NSString *)preferencePaneIdentifier { return SPPreferenceToolbarSSHKeys; }
- (NSString *)preferencePaneToolTip { return NSLocalizedString(@"SSH Keys Preferences", @"ssh keys preference pane tooltip"); }
- (BOOL)preferencePaneAllowsResizing { return NO; }

- (void)preferencePaneWillBeShown
{
	(void)self.view;
	[self reload];
}

#pragma mark - Contents

- (void)defaultKeysDidChange:(NSNotification *)notification
{
	if (self.isViewLoaded) [self reload];
}

static NSString *SPSSHStandard(NSString *path) { return [[path stringByExpandingTildeInPath] stringByStandardizingPath]; }

- (void)reload
{
	(void)self.view;
	NSString *selectedDefault = [self selectedPathIn:self.defaultKeysTable], *selectedOther = [self selectedPathIn:self.otherKeysTable];

	NSMutableDictionary<NSString *, NSMutableArray *> *usedBy = [NSMutableDictionary dictionary];
	for (NSDictionary *favorite in (self.favoritesProvider ? self.favoritesProvider() : @[])) {
		NSString *path = [SPSyncKeyFiles keyPathForFavorite:favorite];
		if (!path) continue;
		NSString *name = [favorite[@"name"] isKindOfClass:[NSString class]] ? favorite[@"name"] : @"";
		NSString *key = SPSSHStandard(path);
		if (!usedBy[key]) usedBy[key] = [NSMutableArray array];
		if (name.length) [usedBy[key] addObject:name];
	}
	NSMutableDictionary *sorted = [NSMutableDictionary dictionary];
	for (NSString *path in usedBy) sorted[path] = [usedBy[path] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
	_usedBy = sorted;

	_defaultPaths = self.defaultKeys.paths;
	_otherPaths = [self.defaultKeys otherKeyPaths];
	[self.defaultKeysTable reloadData];
	[self.otherKeysTable reloadData];
	[self select:selectedDefault in:self.defaultKeysTable];
	[self select:selectedOther in:self.otherKeysTable];

	NSDictionary *section = self.favoritesSectionProvider ? self.favoritesSectionProvider() : nil;
	self.keyFilesOutsideFolder = [self.defaultKeys favoriteKeyFilesOutsideFolderInSection:section];
	NSUInteger outside = self.keyFilesOutsideFolder.count;
	self.outsideLabel.hidden = self.keysInButton.hidden = (outside == 0);
	if (outside) {
		NSArray *names = [self.keyFilesOutsideFolder valueForKey:@"lastPathComponent"];
		NSString *shown = names.count > 6 ? [[[names subarrayWithRange:NSMakeRange(0, 6)] componentsJoinedByString:@", "] stringByAppendingString:@", …"] : [names componentsJoinedByString:@", "];
		self.outsideLabel.stringValue = [NSString stringWithFormat:(outside == 1
			? NSLocalizedString(@"1 key your favorites use isn't in Sequel Plus's folder yet: %@.", @"ssh keys pane: one favorite key outside the folder")
			: NSLocalizedString(@"%2$lu keys your favorites use aren't in Sequel Plus's folder yet: %1$@.", @"ssh keys pane: favorite keys outside the folder")), shown, (unsigned long)outside];
	}

	BOOL sharing = self.sharingProvider ? self.sharingProvider() : NO;
	self.sharingLabel.stringValue = sharing
		? NSLocalizedString(@"The keys are kept in Sequel Plus's own folder. The Default Keys are shared with your other Macs and Sequel Plus for Android: adding, removing or reordering one here does it on all of them.", @"ssh keys pane: list is shared")
		: NSLocalizedString(@"The keys are kept in Sequel Plus's own folder. With Settings ▸ Sync set to Favorites and passwords, the Default Keys are shared with your other Macs and Sequel Plus for Android.", @"ssh keys pane: list is not shared");
	[self updateButtons];
}

- (NSArray<NSString *> *)pathsOf:(NSTableView *)table
{
	return table == self.defaultKeysTable ? _defaultPaths : _otherPaths;
}

- (NSString *)selectedPathIn:(NSTableView *)table
{
	NSArray *paths = [self pathsOf:table];
	NSInteger row = table.selectedRow;
	return (row >= 0 && (NSUInteger)row < paths.count) ? paths[(NSUInteger)row] : nil;
}

- (void)select:(NSString *)path in:(NSTableView *)table
{
	NSUInteger row = path ? [[self pathsOf:table] indexOfObject:path] : NSNotFound;
	if (row != NSNotFound) [table selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
	else [table deselectAll:nil];
}

- (void)updateButtons
{
	NSInteger row = self.defaultKeysTable.selectedRow;
	BOOL selected = [self selectedPathIn:self.defaultKeysTable] != nil;
	self.removeDefaultButton.enabled = selected;
	self.defaultPassphraseButton.enabled = selected;
	self.moveUpButton.enabled = selected && row > 0;
	self.moveDownButton.enabled = selected && (NSUInteger)row + 1 < _defaultPaths.count;

	BOOL otherSelected = [self selectedPathIn:self.otherKeysTable] != nil;
	self.removeOtherButton.enabled = otherSelected;
	self.makeDefaultButton.enabled = otherSelected;
	self.otherPassphraseButton.enabled = otherSelected;
}

- (NSArray<NSString *> *)favoriteNamesUsingKeyAtPath:(NSString *)path
{
	return _usedBy[SPSSHStandard(path)] ?: @[];
}

#pragma mark - NSTableViewDataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
	return (NSInteger)[self pathsOf:tableView].count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row
{
	NSTextField *cell = [tableView makeViewWithIdentifier:@"SPSSHKeysCell" owner:self];
	if (!cell) {
		cell = [NSTextField labelWithString:@""];
		cell.identifier = @"SPSSHKeysCell";
		cell.lineBreakMode = NSLineBreakByTruncatingTail;
	}
	cell.textColor = [NSColor labelColor];
	NSString *path = [self pathsOf:tableView][(NSUInteger)row];
	NSString *column = tableColumn.identifier;
	if ([column isEqualToString:@"name"]) {
		cell.stringValue = path.lastPathComponent;
	} else if ([column isEqualToString:@"usedBy"]) {
		NSArray *names = [self favoriteNamesUsingKeyAtPath:path];
		cell.stringValue = names.count ? [names componentsJoinedByString:@", "] : @"—";
		cell.textColor = names.count ? [NSColor labelColor] : [NSColor secondaryLabelColor];
	} else if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
		cell.stringValue = NSLocalizedString(@"Missing", @"ssh keys pane: key file not found");
		cell.textColor = [NSColor systemRedColor];
	} else {
		cell.stringValue = [self.keychain passwordExistsForName:SPSSHKeychainName account:path] ? NSLocalizedString(@"Passphrase saved", @"ssh keys pane: passphrase saved") : @"";
	}
	cell.toolTip = path.lastPathComponent;
	return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
	// One key selected at a time, in either section
	NSTableView *table = notification.object;
	NSTableView *other = table == self.defaultKeysTable ? self.otherKeysTable : self.defaultKeysTable;
	if (table.selectedRow >= 0 && other.selectedRow >= 0) [other deselectAll:nil];
	[self updateButtons];
}

#pragma mark - Actions

- (void)chooseFilesAsDefault:(BOOL)asDefault
{
	NSOpenPanel *panel = [NSOpenPanel openPanel];
	panel.canChooseFiles = YES;
	panel.canChooseDirectories = NO;
	panel.allowsMultipleSelection = YES;
	panel.showsHiddenFiles = YES;
	panel.message = asDefault
		? NSLocalizedString(@"Choose private key files to add to the Default Keys. Sequel Plus keeps a copy of each.", @"ssh keys pane: add default panel message")
		: NSLocalizedString(@"Choose private key files to add to the Other Keys. Sequel Plus keeps a copy of each.", @"ssh keys pane: add other panel message");
	panel.prompt = NSLocalizedString(@"Add", @"ssh keys pane: add panel button");
	panel.directoryURL = [NSURL fileURLWithPath:self.defaultKeys.sshDirectory isDirectory:YES];
	void (^handler)(NSModalResponse) = ^(NSModalResponse response) {
		if (response != NSModalResponseOK) return;
		NSMutableArray *paths = [NSMutableArray array];
		for (NSURL *url in panel.URLs) if (url.path) [paths addObject:url.path];
		[self addKeyFilesAtPaths:paths asDefault:asDefault];
	};
	if (self.view.window) [panel beginSheetModalForWindow:self.view.window completionHandler:handler];
	else handler([panel runModal]);
}

- (IBAction)addDefaultKeys:(id)sender { [self chooseFilesAsDefault:YES]; }
- (IBAction)addOtherKeys:(id)sender { [self chooseFilesAsDefault:NO]; }

- (void)addKeyFilesAtPaths:(NSArray<NSString *> *)paths asDefault:(BOOL)asDefault
{
	NSMutableArray<NSString *> *refused = [NSMutableArray array];
	NSString *last = nil;
	for (NSString *path in paths) {
		NSString *copy = [self.defaultKeys importKeyFileAtPath:path error:NULL];
		if (!copy) { [refused addObject:path.lastPathComponent]; continue; }
		if (asDefault) [self.defaultKeys addPath:copy];
		last = copy;
	}
	[self reload];
	if (last) {
		NSTableView *table = [_defaultPaths containsObject:last] ? self.defaultKeysTable : self.otherKeysTable;
		[self select:last in:table];
		[self updateButtons];
	}
	if (refused.count) {
		NSAlert *alert = [[NSAlert alloc] init];
		alert.messageText = refused.count == 1
			? [NSString stringWithFormat:NSLocalizedString(@"“%@” isn't a private key file.", @"ssh keys pane: not a key title"), refused.firstObject]
			: NSLocalizedString(@"Some files aren't private key files.", @"ssh keys pane: not keys title");
		alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"Choose a private key, such as id_ed25519 (not the .pub file next to it). Not added: %@.", @"ssh keys pane: not a key message"), [refused componentsJoinedByString:@", "]];
		[self presentAlert:alert then:nil];
	}
}

- (IBAction)removeDefaultKey:(id)sender
{
	NSString *path = [self selectedPathIn:self.defaultKeysTable];
	if (!path) return;
	NSInteger row = self.defaultKeysTable.selectedRow;
	// Still used by a favorite (or a file outside the folder): it stays, as an Other Key
	if ([self favoriteNamesUsingKeyAtPath:path].count || ![self.defaultKeys isManagedPath:path]) [self.defaultKeys removePath:path];
	else [self.defaultKeys deleteKeyAtPath:path];
	[self reload];
	if (_defaultPaths.count) {
		[self.defaultKeysTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)MIN(row, (NSInteger)_defaultPaths.count - 1)] byExtendingSelection:NO];
		[self updateButtons];
	}
}

- (IBAction)removeOtherKey:(id)sender
{
	NSString *path = [self selectedPathIn:self.otherKeysTable];
	if (!path) return;
	NSArray *names = [self favoriteNamesUsingKeyAtPath:path];
	if (names.count) {
		NSAlert *alert = [[NSAlert alloc] init];
		alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"“%@” is in use.", @"ssh keys pane: key in use title"), path.lastPathComponent];
		alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"These favorites use it: %@. Choose another SSH key for them first.", @"ssh keys pane: key in use message"), [names componentsJoinedByString:@", "]];
		[self presentAlert:alert then:nil];
		return;
	}
	[self.defaultKeys deleteKeyAtPath:path];
	[self reload];
}

- (IBAction)makeDefault:(id)sender
{
	NSString *path = [self selectedPathIn:self.otherKeysTable];
	if (!path) return;
	[self.defaultKeys addPath:path];
	[self reload];
	[self select:path in:self.defaultKeysTable];
	[self updateButtons];
}

- (void)moveSelectedBy:(NSInteger)delta
{
	NSString *path = [self selectedPathIn:self.defaultKeysTable];
	NSInteger row = self.defaultKeysTable.selectedRow;
	if (!path || row + delta < 0 || row + delta >= (NSInteger)_defaultPaths.count) return;
	[self.defaultKeys movePath:path toIndex:(NSUInteger)(row + delta)];
	[self reload]; // keeps the moved key selected
}

- (IBAction)moveKeyUp:(id)sender { [self moveSelectedBy:-1]; }
- (IBAction)moveKeyDown:(id)sender { [self moveSelectedBy:1]; }

- (IBAction)editPassphrase:(id)sender
{
	NSString *path = (sender == self.otherPassphraseButton) ? [self selectedPathIn:self.otherKeysTable] : [self selectedPathIn:self.defaultKeysTable];
	if (!path) path = [self selectedPathIn:self.defaultKeysTable] ?: [self selectedPathIn:self.otherKeysTable];
	if (!path) return;
	BOOL saved = [self.keychain passwordExistsForName:SPSSHKeychainName account:path];

	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Passphrase for “%@”", @"ssh keys pane: passphrase title"), path.lastPathComponent];
	alert.informativeText = NSLocalizedString(@"Saved in the Keychain, so connecting doesn't ask for it. Leave it empty if the key has no passphrase.", @"ssh keys pane: passphrase message");
	NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
	field.placeholderString = saved ? NSLocalizedString(@"Saved (type to replace)", @"ssh keys pane: passphrase saved placeholder") : @"";
	alert.accessoryView = field;
	[alert addButtonWithTitle:NSLocalizedString(@"Save", @"ssh keys pane: save passphrase")];
	[alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"cancel button")];
	if (saved) [alert addButtonWithTitle:NSLocalizedString(@"Remove Passphrase", @"ssh keys pane: remove passphrase")];
	alert.window.initialFirstResponder = field;
	[self presentAlert:alert then:^(NSModalResponse response) {
		if (response == NSAlertFirstButtonReturn && field.stringValue.length) [self setPassphrase:field.stringValue forKeyAtPath:path];
		else if (response == NSAlertThirdButtonReturn) [self setPassphrase:@"" forKeyAtPath:path];
	}];
}

- (void)setPassphrase:(NSString *)passphrase forKeyAtPath:(NSString *)path
{
	NSString *expanded = [path stringByExpandingTildeInPath];
	[self.keychain deletePasswordForName:SPSSHKeychainName account:expanded];
	if (passphrase.length) [self.keychain addPassword:passphrase forName:SPSSHKeychainName account:expanded];
	if ([self.defaultKeys.paths containsObject:expanded]) [self.defaultKeys noteKeysChanged];
	[self.defaultKeysTable reloadData];
	[self.otherKeysTable reloadData];
}

/// Converts the favorites' keys from outside the folder; returns the ones that couldn't be read.
- (NSArray<NSString *> *)_copyFavoriteKeysIn
{
	NSDictionary *section = self.favoritesSectionProvider ? self.favoritesSectionProvider() : nil;
	NSArray *notCopied = nil;
	NSDictionary *converted = [self.defaultKeys convertFavoritesSection:section keychain:self.keychain notCopied:&notCopied];
	if (converted && self.favoritesSectionWriter) self.favoritesSectionWriter(converted, section);
	[self reload];
	return notCopied ?: @[];
}

- (IBAction)copyKeysIn:(id)sender
{
	NSArray<NSString *> *notCopied = [self _copyFavoriteKeysIn];
	// A key that can't be read: its folder chosen gives Sequel Plus access (iCloud Drive), then again, folder by folder
	NSMutableSet *asked = [NSMutableSet set];
	while (notCopied.count && self.folderChooser) {
		NSString *key = nil;
		for (NSString *path in notCopied) {
			NSString *folder = [[path stringByResolvingSymlinksInPath] stringByDeletingLastPathComponent];
			if (![asked containsObject:folder]) { key = path; [asked addObject:folder]; break; }
		}
		if (!key || !self.folderChooser(key)) break;
		notCopied = [self _copyFavoriteKeysIn];
	}
	if (notCopied.count) {
		NSAlert *alert = [[NSAlert alloc] init];
		alert.messageText = NSLocalizedString(@"Some keys couldn't be copied.", @"ssh keys pane: keys not copied title");
		alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"Sequel Plus couldn't read %@. Those favorites keep using the files where they are.", @"ssh keys pane: keys not copied message"), [[notCopied valueForKey:@"lastPathComponent"] componentsJoinedByString:@", "]];
		[self presentAlert:alert then:nil];
	}
}

- (void)presentAlert:(NSAlert *)alert then:(void (^)(NSModalResponse response))then
{
	if (self.alertPresenter) {
		self.alertPresenter(alert);
		return;
	}
	if (self.view.window) {
		[alert beginSheetModalForWindow:self.view.window completionHandler:^(NSModalResponse response) { if (then) then(response); }];
	} else {
		NSModalResponse response = [alert runModal];
		if (then) then(response);
	}
}

@end
