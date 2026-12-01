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

static const CGFloat SPSSHKeysPaneWidth = 600;
static const CGFloat SPSSHKeysPaneHeight = 452;
static NSString * const SPSSHKeychainName = @"SSH";

/// Top-down coordinates.
@interface SPSSHKeysPaneView : NSView
@end

@implementation SPSSHKeysPaneView
- (BOOL)isFlipped { return YES; }
@end

@interface SPSSHKeysPreferencePane ()
@property (nonatomic, strong, readwrite) NSTableView *keysTable;
@property (nonatomic, strong, readwrite) NSTableView *favoriteKeysTable;
@property (nonatomic, strong, readwrite) NSButton *addButton, *removeButton, *moveUpButton, *moveDownButton, *passphraseButton;
@property (nonatomic, strong, readwrite) NSTextField *sharingLabel;
@property (nonatomic, copy, readwrite) NSArray<NSDictionary *> *favoriteKeyFiles;
@end

@implementation SPSSHKeysPreferencePane
{
	NSArray<NSString *> *_paths;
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
		_paths = @[];
		_favoriteKeyFiles = @[];
		_favoritesProvider = ^NSArray *{
			if (SPSequelPlusIsRunningTests()) return @[]; // never the owner's favorites
			NSDictionary *section = [[[SPSyncFavoritesControllerStore alloc] init] favoritesSection];
			return section ? [SPSyncPayloads favoritesByLocalKeyInSection:section].allValues : @[];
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
	_keysTable.dataSource = nil;
	_keysTable.delegate = nil;
	_favoriteKeysTable.dataSource = nil;
	_favoriteKeysTable.delegate = nil;
}

#pragma mark - View

static NSTextField *SPSSHLabel(NSString *text, NSRect frame, BOOL bold)
{
	NSTextField *label = [NSTextField labelWithString:text ?: @""];
	label.frame = frame;
	if (bold) label.font = [NSFont boldSystemFontOfSize:[NSFont systemFontSize]];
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

- (NSTableView *)tableWithColumns:(NSArray<NSArray *> *)columns frame:(NSRect)frame inView:(NSView *)view
{
	NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:frame];
	scroll.hasVerticalScroller = YES;
	scroll.borderType = NSBezelBorder;
	NSTableView *table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
	for (NSArray *column in columns) {
		NSTableColumn *tableColumn = [[NSTableColumn alloc] initWithIdentifier:column[0]];
		tableColumn.title = column[1];
		tableColumn.width = [column[2] doubleValue];
		tableColumn.editable = NO;
		[table addTableColumn:tableColumn];
	}
	table.usesAlternatingRowBackgroundColors = YES;
	table.allowsEmptySelection = YES;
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
	const CGFloat left = 20, right = SPSSHKeysPaneWidth - 20, width = right - left;

	[view addSubview:SPSSHLabel(NSLocalizedString(@"Default Keys", @"ssh keys pane: default keys title"), NSMakeRect(left, 18, width, 17), YES)];
	[view addSubview:SPSSHNote(NSLocalizedString(@"Tried in this order for SSH connections that don't have their own key file, then ssh's own keys in ~/.ssh and the ssh-agent.", @"ssh keys pane: default keys description"), NSMakeRect(left, 38, width, 30))];

	self.keysTable = [self tableWithColumns:@[@[@"name", NSLocalizedString(@"Key", @"ssh keys pane: key column"), @150],
	                                          @[@"path", NSLocalizedString(@"Location", @"ssh keys pane: location column"), @270],
	                                          @[@"status", NSLocalizedString(@"Status", @"ssh keys pane: status column"), @110]]
	                                  frame:NSMakeRect(left, 72, width, 132) inView:view];
	self.keysTable.allowsMultipleSelection = NO;

	CGFloat y = 210, h = 32;
	self.addButton = [self button:NSLocalizedString(@"Add…", @"ssh keys pane: add button") action:@selector(addKeys:) frame:NSMakeRect(left - 6, y, 90, h) inView:view];
	self.removeButton = [self button:NSLocalizedString(@"Remove", @"ssh keys pane: remove button") action:@selector(removeKey:) frame:NSMakeRect(left + 84, y, 90, h) inView:view];
	self.moveUpButton = [self button:NSLocalizedString(@"Move Up", @"ssh keys pane: move up button") action:@selector(moveKeyUp:) frame:NSMakeRect(left + 184, y, 100, h) inView:view];
	self.moveDownButton = [self button:NSLocalizedString(@"Move Down", @"ssh keys pane: move down button") action:@selector(moveKeyDown:) frame:NSMakeRect(left + 284, y, 110, h) inView:view];
	self.passphraseButton = [self button:NSLocalizedString(@"Passphrase…", @"ssh keys pane: passphrase button") action:@selector(editPassphrase:) frame:NSMakeRect(right - 124, y, 130, h) inView:view];
	self.passphraseButton.toolTip = NSLocalizedString(@"Saves the key's passphrase in the Keychain, so connecting doesn't ask for it.", @"ssh keys pane: passphrase tooltip");

	self.sharingLabel = SPSSHNote(@"", NSMakeRect(left, 248, width, 30));
	[view addSubview:self.sharingLabel];

	NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(left, 286, width, 1)];
	separator.boxType = NSBoxSeparator;
	[view addSubview:separator];

	[view addSubview:SPSSHLabel(NSLocalizedString(@"Key Files Your Favorites Use", @"ssh keys pane: favorites' key files title"), NSMakeRect(left, 298, width, 17), YES)];
	self.favoriteKeysTable = [self tableWithColumns:@[@[@"favorites", NSLocalizedString(@"Favorites", @"ssh keys pane: favorites column"), @170],
	                                                  @[@"path", NSLocalizedString(@"Key File", @"ssh keys pane: key file column"), @270],
	                                                  @[@"status", NSLocalizedString(@"Status", @"ssh keys pane: status column"), @90]]
	                                          frame:NSMakeRect(left, 320, width, 112) inView:view];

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

- (void)reload
{
	(void)self.view;
	NSString *selected = [self selectedPath];
	_paths = self.defaultKeys.paths;
	[self.keysTable reloadData];
	NSUInteger row = selected ? [_paths indexOfObject:selected] : NSNotFound;
	if (row != NSNotFound) [self.keysTable selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
	else [self.keysTable deselectAll:nil];

	// The favorites' key files, one row per file
	NSMutableDictionary<NSString *, NSMutableArray *> *namesByPath = [NSMutableDictionary dictionary];
	for (NSDictionary *favorite in (self.favoritesProvider ? self.favoritesProvider() : @[])) {
		NSString *path = [SPSyncKeyFiles keyPathForFavorite:favorite];
		if (!path) continue;
		NSString *name = [favorite[@"name"] isKindOfClass:[NSString class]] ? favorite[@"name"] : @"";
		if (!namesByPath[path]) namesByPath[path] = [NSMutableArray array];
		if (name.length) [namesByPath[path] addObject:name];
	}
	NSMutableArray *files = [NSMutableArray array];
	for (NSString *path in namesByPath) {
		NSArray *names = [namesByPath[path] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
		[files addObject:@{@"path": path, @"favorites": [names componentsJoinedByString:@", "],
		                   @"found": @([[NSFileManager defaultManager] fileExistsAtPath:path])}];
	}
	[files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
		NSComparisonResult byName = [[a[@"path"] lastPathComponent] localizedStandardCompare:[b[@"path"] lastPathComponent]];
		return byName != NSOrderedSame ? byName : [a[@"path"] compare:b[@"path"]];
	}];
	self.favoriteKeyFiles = files;
	[self.favoriteKeysTable reloadData];

	BOOL sharing = self.sharingProvider ? self.sharingProvider() : NO;
	self.sharingLabel.stringValue = sharing
		? NSLocalizedString(@"Shared with your other Macs and Sequel Plus for Android: adding, removing or reordering a key here does it on all of them.", @"ssh keys pane: list is shared")
		: NSLocalizedString(@"Only on this Mac. With Settings ▸ Sync set to Favorites and passwords, this list is shared with your other Macs and Sequel Plus for Android.", @"ssh keys pane: list is not shared");
	[self updateButtons];
}

- (NSString *)selectedPath
{
	NSInteger row = self.keysTable.selectedRow;
	return (row >= 0 && (NSUInteger)row < _paths.count) ? _paths[(NSUInteger)row] : nil;
}

- (void)updateButtons
{
	NSInteger row = self.keysTable.selectedRow;
	BOOL selected = row >= 0 && (NSUInteger)row < _paths.count;
	self.removeButton.enabled = selected;
	self.passphraseButton.enabled = selected;
	self.moveUpButton.enabled = selected && row > 0;
	self.moveDownButton.enabled = selected && (NSUInteger)row + 1 < _paths.count;
}

static NSString *SPSSHDisplayPath(NSString *path)
{
	return [path stringByAbbreviatingWithTildeInPath];
}

#pragma mark - NSTableViewDataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
	return (NSInteger)(tableView == self.keysTable ? _paths.count : self.favoriteKeyFiles.count);
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row
{
	NSTextField *cell = [tableView makeViewWithIdentifier:@"SPSSHKeysCell" owner:self];
	if (!cell) {
		cell = [NSTextField labelWithString:@""];
		cell.identifier = @"SPSSHKeysCell";
		cell.lineBreakMode = NSLineBreakByTruncatingMiddle;
	}
	cell.textColor = [NSColor labelColor];
	NSString *column = tableColumn.identifier;

	if (tableView == self.keysTable) {
		NSString *path = _paths[(NSUInteger)row];
		BOOL found = [[NSFileManager defaultManager] fileExistsAtPath:path];
		if ([column isEqualToString:@"name"]) cell.stringValue = path.lastPathComponent;
		else if ([column isEqualToString:@"path"]) cell.stringValue = SPSSHDisplayPath(path.stringByDeletingLastPathComponent);
		else if (!found) {
			cell.stringValue = NSLocalizedString(@"Missing", @"ssh keys pane: key file not found");
			cell.textColor = [NSColor systemRedColor];
		} else {
			cell.stringValue = [self.keychain passwordExistsForName:SPSSHKeychainName account:path] ? NSLocalizedString(@"Passphrase saved", @"ssh keys pane: passphrase saved") : @"";
		}
	} else {
		NSDictionary *file = self.favoriteKeyFiles[(NSUInteger)row];
		if ([column isEqualToString:@"favorites"]) cell.stringValue = file[@"favorites"];
		else if ([column isEqualToString:@"path"]) cell.stringValue = SPSSHDisplayPath(file[@"path"]);
		else if (![file[@"found"] boolValue]) {
			cell.stringValue = NSLocalizedString(@"Missing", @"ssh keys pane: key file not found");
			cell.textColor = [NSColor systemRedColor];
		} else cell.stringValue = @"";
	}
	cell.toolTip = (tableView == self.keysTable) ? _paths[(NSUInteger)row] : self.favoriteKeyFiles[(NSUInteger)row][@"path"];
	return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
	if (notification.object == self.keysTable) [self updateButtons];
}

#pragma mark - Actions

- (IBAction)addKeys:(id)sender
{
	NSOpenPanel *panel = [NSOpenPanel openPanel];
	panel.canChooseFiles = YES;
	panel.canChooseDirectories = NO;
	panel.allowsMultipleSelection = YES;
	panel.showsHiddenFiles = YES;
	panel.message = NSLocalizedString(@"Choose the private key files to add to the Default Keys.", @"ssh keys pane: add panel message");
	panel.prompt = NSLocalizedString(@"Add", @"ssh keys pane: add panel button");
	panel.directoryURL = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@".ssh"] isDirectory:YES];
	void (^handler)(NSModalResponse) = ^(NSModalResponse response) {
		if (response != NSModalResponseOK) return;
		NSMutableArray *paths = [NSMutableArray array];
		for (NSURL *url in panel.URLs) if (url.path) [paths addObject:url.path];
		[self addKeyFilesAtPaths:paths];
	};
	if (self.view.window) [panel beginSheetModalForWindow:self.view.window completionHandler:handler];
	else handler([panel runModal]);
}

- (void)addKeyFilesAtPaths:(NSArray<NSString *> *)paths
{
	NSMutableArray<NSString *> *refused = [NSMutableArray array];
	NSString *last = nil;
	for (NSString *path in paths) {
		if (![SPSSHDefaultKeys isPrivateKeyFileAtPath:path]) { [refused addObject:path.lastPathComponent]; continue; }
		[self.defaultKeys addPath:path];
		last = [path stringByExpandingTildeInPath];
	}
	[self reload];
	NSUInteger row = last ? [_paths indexOfObject:last] : NSNotFound;
	if (row != NSNotFound) {
		[self.keysTable selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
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

- (IBAction)removeKey:(id)sender
{
	NSString *path = [self selectedPath];
	if (!path) return;
	NSInteger row = self.keysTable.selectedRow;
	[self.defaultKeys removePath:path];
	[self reload];
	if (_paths.count) {
		[self.keysTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)MIN(row, (NSInteger)_paths.count - 1)] byExtendingSelection:NO];
		[self updateButtons];
	}
}

- (void)moveSelectedBy:(NSInteger)delta
{
	NSString *path = [self selectedPath];
	NSInteger row = self.keysTable.selectedRow;
	if (!path || row + delta < 0 || row + delta >= (NSInteger)_paths.count) return;
	[self.defaultKeys movePath:path toIndex:(NSUInteger)(row + delta)];
	[self reload]; // keeps the moved key selected
}

- (IBAction)moveKeyUp:(id)sender { [self moveSelectedBy:-1]; }
- (IBAction)moveKeyDown:(id)sender { [self moveSelectedBy:1]; }

- (IBAction)editPassphrase:(id)sender
{
	NSString *path = [self selectedPath];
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
	if (passphrase.length) {
		[self.keychain deletePasswordForName:SPSSHKeychainName account:expanded];
		[self.keychain addPassword:passphrase forName:SPSSHKeychainName account:expanded];
	} else {
		[self.keychain deletePasswordForName:SPSSHKeychainName account:expanded];
	}
	if ([self.defaultKeys.paths containsObject:expanded]) [self.defaultKeys noteKeysChanged];
	[self.keysTable reloadData];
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
