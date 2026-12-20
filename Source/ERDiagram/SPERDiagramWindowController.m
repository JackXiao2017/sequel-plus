//
//  SPERDiagramWindowController.m
//  Sequel Plus
//

#import "SPERDiagramWindowController.h"
#import "SPERDiagram.h"
#import "SPERDiagramView.h"

static NSMutableArray<SPERDiagramWindowController *> *SPERDiagramOpenControllers(void)
{
	static NSMutableArray *controllers;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ controllers = [NSMutableArray array]; });
	return controllers;
}

static const CGFloat SPERZoomStep = 1.25;

/// By extension (allowedContentTypes would need UniformTypeIdentifiers linked)
static void SPERSetAllowedExtension(NSSavePanel *panel, NSString *extension)
{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	panel.allowedFileTypes = @[extension];
#pragma clang diagnostic pop
}

@interface SPERDiagramWindowController ()
@property (nonatomic, weak) id diagramOwner;
@property (nonatomic, copy) SPERDiagramLoader loader;
@end

@implementation SPERDiagramWindowController
{
	NSProgressIndicator *_spinner;
	NSUInteger _generation;
	BOOL _closed;
	BOOL _everLoaded;
	NSPopUpButton *_exportFormat;
}

#pragma mark - Showing

+ (instancetype)showDiagramWithTitle:(NSString *)title owner:(id)owner key:(NSString *)key loader:(SPERDiagramLoader)loader
{
	SPERDiagramWindowController *controller = nil;
	for (SPERDiagramWindowController *open in SPERDiagramOpenControllers()) {
		if (open.diagramOwner == owner && [open.key isEqualToString:key]) { controller = open; break; }
	}
	if (!controller) {
		controller = [[self alloc] initWithKey:key];
		controller.diagramOwner = owner;
		[SPERDiagramOpenControllers() addObject:controller];
	}
	controller.loader = loader;
	controller.window.title = title ?: @"";
	[controller showWindow:nil];
	[controller reload:nil];
	return controller;
}

+ (void)closeDiagramsOfOwner:(id)owner
{
	for (SPERDiagramWindowController *controller in [SPERDiagramOpenControllers() copy]) {
		if (controller.diagramOwner == owner || !controller.diagramOwner) [controller.window close];
	}
}

+ (NSArray<SPERDiagramWindowController *> *)openControllers
{
	return [SPERDiagramOpenControllers() copy];
}

- (instancetype)initWithKey:(NSString *)key
{
	NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1000, 700)
												   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
													 backing:NSBackingStoreBuffered defer:YES];
	window.releasedWhenClosed = NO;
	window.minSize = NSMakeSize(520, 320);
	window.tabbingMode = NSWindowTabbingModeDisallowed;
	if ((self = [super initWithWindow:window])) {
		_key = [key copy];
		window.delegate = self;
		[self buildContent];
		[window center];
		NSWindowController *front = [SPERDiagramOpenControllers() lastObject];
		if (front.window) [window setFrameTopLeftPoint:[window cascadeTopLeftFromPoint:NSMakePoint(NSMinX(front.window.frame), NSMaxY(front.window.frame))]];
	}
	return self;
}

- (NSButton *)barButtonWithSymbol:(NSString *)symbol title:(NSString *)title action:(SEL)action
{
	NSImage *image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:title];
	NSButton *button = image ? [NSButton buttonWithImage:image target:self action:action] : [NSButton buttonWithTitle:title target:self action:action];
	button.bezelStyle = NSBezelStyleTexturedRounded;
	button.toolTip = title;
	return button;
}

- (void)buildContent
{
	NSView *content = self.window.contentView;

	_findField = [[NSSearchField alloc] init];
	_findField.placeholderString = NSLocalizedString(@"Find Table", @"ER diagram: find field placeholder");
	_findField.sendsWholeSearchString = YES;
	_findField.target = self;
	_findField.action = @selector(find:);
	[_findField.widthAnchor constraintEqualToConstant:200].active = YES;

	_spinner = [[NSProgressIndicator alloc] init];
	_spinner.style = NSProgressIndicatorStyleSpinning;
	_spinner.controlSize = NSControlSizeSmall;
	_spinner.displayedWhenStopped = NO;

	_statusLabel = [NSTextField labelWithString:@""];
	_statusLabel.textColor = [NSColor secondaryLabelColor];
	_statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
	[_statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
	[_statusLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

	NSArray *buttons = @[[self barButtonWithSymbol:@"minus.magnifyingglass" title:NSLocalizedString(@"Zoom Out", @"ER diagram: zoom out button") action:@selector(zoomOut:)],
						 [self barButtonWithSymbol:@"plus.magnifyingglass" title:NSLocalizedString(@"Zoom In", @"ER diagram: zoom in button") action:@selector(zoomIn:)],
						 [self barButtonWithSymbol:@"arrow.up.left.and.down.right.magnifyingglass" title:NSLocalizedString(@"Zoom to Fit", @"ER diagram: zoom to fit button") action:@selector(zoomToFit:)],
						 [self barButtonWithSymbol:@"square.grid.3x3" title:NSLocalizedString(@"Arrange", @"ER diagram: arrange button (the automatic layout again)") action:@selector(arrange:)],
						 [self barButtonWithSymbol:@"arrow.clockwise" title:NSLocalizedString(@"Reload", @"ER diagram: reload button") action:@selector(reload:)],
						 [NSButton buttonWithTitle:NSLocalizedString(@"Export…", @"ER diagram: export button") target:self action:@selector(export:)]];
	[buttons.lastObject setBezelStyle:NSBezelStyleTexturedRounded];

	NSStackView *bar = [NSStackView stackViewWithViews:[@[_findField, _spinner, _statusLabel] arrayByAddingObjectsFromArray:buttons]];
	bar.orientation = NSUserInterfaceLayoutOrientationHorizontal;
	bar.spacing = 8;
	bar.edgeInsets = NSEdgeInsetsMake(8, 10, 8, 10);
	[bar setCustomSpacing:16 afterView:_statusLabel];
	bar.translatesAutoresizingMaskIntoConstraints = NO;

	NSBox *line = [[NSBox alloc] init];
	line.boxType = NSBoxSeparator;
	line.translatesAutoresizingMaskIntoConstraints = NO;

	_diagramView = [[SPERDiagramView alloc] initWithFrame:NSMakeRect(0, 0, 1000, 650)];
	_scrollView = [[NSScrollView alloc] init];
	_scrollView.translatesAutoresizingMaskIntoConstraints = NO;
	_scrollView.hasVerticalScroller = YES;
	_scrollView.hasHorizontalScroller = YES;
	_scrollView.autohidesScrollers = YES;
	_scrollView.allowsMagnification = YES;
	_scrollView.minMagnification = 0.1;
	_scrollView.maxMagnification = 3;
	_scrollView.backgroundColor = [NSColor textBackgroundColor];
	_scrollView.documentView = _diagramView;

	[content addSubview:bar];
	[content addSubview:line];
	[content addSubview:_scrollView];
	[NSLayoutConstraint activateConstraints:@[
		[bar.topAnchor constraintEqualToAnchor:content.topAnchor],
		[bar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
		[bar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
		[line.topAnchor constraintEqualToAnchor:bar.bottomAnchor],
		[line.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
		[line.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
		[_scrollView.topAnchor constraintEqualToAnchor:line.bottomAnchor],
		[_scrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
		[_scrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
		[_scrollView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
	]];
	[content layoutSubtreeIfNeeded];
}

- (void)windowWillClose:(NSNotification *)notification
{
	_closed = YES;
	_generation++;
	[SPERDiagramOpenControllers() removeObject:self];
}

#pragma mark - Reading

- (void)reload:(id)sender
{
	if (_closed || !self.loader) return;
	NSUInteger generation = ++_generation;
	_loading = YES;
	_statusLabel.stringValue = NSLocalizedString(@"Reading tables…", @"ER diagram: reading status");
	_statusLabel.textColor = [NSColor secondaryLabelColor];
	[_spinner startAnimation:nil];

	__weak SPERDiagramWindowController *weakSelf = self;
	self.loader(^(SPERDiagram *diagram, NSError *error) {
		void (^apply)(void) = ^{ [weakSelf loadDidFinish:generation diagram:diagram error:error]; };
		if ([NSThread isMainThread]) apply();
		else dispatch_async(dispatch_get_main_queue(), apply);
	});
}

- (void)loadDidFinish:(NSUInteger)generation diagram:(SPERDiagram *)diagram error:(NSError *)error
{
	if (_closed || generation != _generation) return;
	_loading = NO;
	[_spinner stopAnimation:nil];
	if (!diagram) {
		NSString *reason = error.localizedDescription.length ? error.localizedDescription : NSLocalizedString(@"Unknown error", @"ER diagram: read failed without a message");
		_statusLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"The tables couldn't be read: %@", @"ER diagram: read failed status"), reason];
		_statusLabel.textColor = [NSColor systemRedColor];
		return;
	}
	NSString *previousSelection = _diagramView.selectedTable;
	_diagramView.diagram = diagram;
	if (previousSelection && [diagram tableNamed:previousSelection]) _diagramView.selectedTable = previousSelection;
	_statusLabel.stringValue = [self summaryOf:diagram];
	if (!_everLoaded) {
		_everLoaded = YES;
		[self zoomToFit:nil];
	}
}

- (NSString *)summaryOf:(SPERDiagram *)diagram
{
	NSUInteger tables = diagram.tables.count, keys = diagram.relations.count;
	if (!tables) return NSLocalizedString(@"No tables", @"ER diagram: status for a database without tables");
	NSString *tablesText = tables == 1 ? NSLocalizedString(@"1 table", @"ER diagram: one table")
									   : [NSString stringWithFormat:NSLocalizedString(@"%lu tables", @"ER diagram: number of tables"), (unsigned long)tables];
	NSString *keysText = keys == 1 ? NSLocalizedString(@"1 foreign key", @"ER diagram: one foreign key")
								   : [NSString stringWithFormat:NSLocalizedString(@"%lu foreign keys", @"ER diagram: number of foreign keys"), (unsigned long)keys];
	return [NSString stringWithFormat:NSLocalizedString(@"%@, %@", @"ER diagram: status, tables then foreign keys"), tablesText, keysText];
}

#pragma mark - Zoom and arrange

- (NSPoint)visibleCenter
{
	NSRect visible = _scrollView.contentView.documentVisibleRect;
	return NSMakePoint(NSMidX(visible), NSMidY(visible));
}

- (void)zoomTo:(CGFloat)magnification centeredAt:(NSPoint)point
{
	magnification = MIN(MAX(magnification, _scrollView.minMagnification), _scrollView.maxMagnification);
	[_scrollView setMagnification:magnification centeredAtPoint:point];
}

- (void)zoomIn:(id)sender { [self zoomTo:_scrollView.magnification * SPERZoomStep centeredAt:[self visibleCenter]]; }
- (void)zoomOut:(id)sender { [self zoomTo:_scrollView.magnification / SPERZoomStep centeredAt:[self visibleCenter]]; }

/// The whole diagram in view, never larger than actual size.
- (void)zoomToFit:(id)sender
{
	NSRect used = NSZeroRect;
	for (SPERTable *table in _diagramView.diagram.tables) used = NSUnionRect(used, [_diagramView frameOfTable:table.name]);
	if (NSIsEmptyRect(used)) {
		[self zoomTo:1 centeredAt:NSZeroPoint];
		return;
	}
	used = NSInsetRect(used, -SPERDiagramMargin, -SPERDiagramMargin);
	NSSize available = _scrollView.contentSize;
	CGFloat magnification = MIN(1, MIN(available.width / NSWidth(used), available.height / NSHeight(used)));
	[self zoomTo:magnification centeredAt:NSMakePoint(NSMidX(used), NSMidY(used))];
}

- (void)arrange:(id)sender
{
	[_diagramView arrange];
}

#pragma mark - Find

- (void)find:(id)sender
{
	NSString *text = [_findField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
	if (text.length && ![self findTable:text]) NSBeep();
}

- (BOOL)findTable:(NSString *)text
{
	text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if (!text.length) return NO;
	NSArray<SPERTable *> *tables = _diagramView.diagram.tables;
	NSString *found = nil;
	for (SPERTable *table in tables) if ([table.name caseInsensitiveCompare:text] == NSOrderedSame) { found = table.name; break; }
	if (!found) {
		for (SPERTable *table in tables) {
			if ([table.name rangeOfString:text options:NSCaseInsensitiveSearch | NSAnchoredSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) { found = table.name; break; }
		}
	}
	if (!found) {
		for (SPERTable *table in tables) {
			if ([table.name rangeOfString:text options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) { found = table.name; break; }
		}
	}
	if (!found) return NO;
	[_diagramView revealTable:found];
	return YES;
}

#pragma mark - Export

- (BOOL)writeToURL:(NSURL *)url error:(NSError **)error
{
	BOOL pdf = [url.pathExtension.lowercaseString isEqualToString:@"pdf"];
	NSData *data = [_diagramView exportDataOfFormat:pdf ? SPERDiagramExportPDF : SPERDiagramExportPNG];
	if (!data) {
		if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError
											userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"There is no diagram to export.", @"ER diagram: export without a diagram")}];
		return NO;
	}
	return [data writeToURL:url options:NSDataWritingAtomic error:error];
}

- (void)export:(id)sender
{
	if (!_diagramView.diagram.tables.count || self.window.attachedSheet) {
		NSBeep();
		return;
	}
	NSSavePanel *panel = [NSSavePanel savePanel];
	panel.title = NSLocalizedString(@"Export ER Diagram", @"ER diagram: export panel title");
	panel.nameFieldStringValue = [self.key stringByAppendingPathExtension:@"png"];
	SPERSetAllowedExtension(panel, @"png");

	_exportFormat = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
	[_exportFormat addItemsWithTitles:@[@"PNG", @"PDF"]];
	_exportFormat.target = self;
	_exportFormat.action = @selector(exportFormatChanged:);
	NSTextField *label = [NSTextField labelWithString:NSLocalizedString(@"Format:", @"ER diagram: export format label")];
	NSStackView *accessory = [NSStackView stackViewWithViews:@[label, _exportFormat]];
	accessory.edgeInsets = NSEdgeInsetsMake(8, 8, 8, 8);
	panel.accessoryView = accessory;

	__weak SPERDiagramWindowController *weakSelf = self;
	[panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
		SPERDiagramWindowController *strongSelf = weakSelf;
		if (!strongSelf) return;
		strongSelf->_exportFormat = nil;
		if (result != NSModalResponseOK || !panel.URL) return;
		NSError *error = nil;
		if (![strongSelf writeToURL:panel.URL error:&error]) {
			dispatch_async(dispatch_get_main_queue(), ^{
				NSAlert *alert = [[NSAlert alloc] init];
				alert.alertStyle = NSAlertStyleWarning;
				alert.messageText = NSLocalizedString(@"The diagram couldn't be exported", @"ER diagram: export failed title");
				alert.informativeText = error.localizedDescription ?: @"";
				[alert beginSheetModalForWindow:strongSelf.window completionHandler:nil];
			});
		}
	}];
}

- (void)exportFormatChanged:(NSPopUpButton *)sender
{
	NSSavePanel *panel = (NSSavePanel *)sender.window;
	if (![panel isKindOfClass:[NSSavePanel class]]) return;
	BOOL pdf = sender.indexOfSelectedItem == 1;
	SPERSetAllowedExtension(panel, pdf ? @"pdf" : @"png");
	NSString *base = [panel.nameFieldStringValue stringByDeletingPathExtension];
	panel.nameFieldStringValue = [base stringByAppendingPathExtension:pdf ? @"pdf" : @"png"];
}

@end
