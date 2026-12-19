//
//  SPToolbarTransferItem.m
//  sequel-pro
//

#import "SPToolbarTransferItem.h"
#import "SPConstants.h"

NSImage *SPTransferToolbarImage(void)
{
	NSImage *symbol = [NSImage imageWithSystemSymbolName:@"arrow.left.arrow.right" accessibilityDescription:NSLocalizedString(@"Transfer", @"PostgreSQL toolbar: Transfer")];
	symbol = [symbol imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:17 weight:NSFontWeightRegular]];
	if (!symbol) return nil;

	NSSize symbolSize = [symbol size];
	NSImage *image = [NSImage imageWithSize:NSMakeSize(24, 24) flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
		NSRect target = NSMakeRect(round((24 - symbolSize.width) / 2), round((24 - symbolSize.height) / 2), symbolSize.width, symbolSize.height);
		[symbol drawInRect:target];
		return YES;
	}];
	[image setTemplate:YES];
	return image;
}

void SPConfigureTransferToolbarItem(NSToolbarItem *item)
{
	[item setLabel:NSLocalizedString(@"Transfer", @"PostgreSQL toolbar: Transfer")];
	[item setPaletteLabel:[item label]];
	[item setToolTip:NSLocalizedString(@"Copy this database, or some of its tables, to another connection", @"tooltip for the Transfer toolbar item")];
	[item setImage:SPTransferToolbarImage()];
}

BOOL SPInsertTransferToolbarItemIfNeeded(NSToolbar *toolbar, NSUserDefaults *defaults)
{
	if (!toolbar || [defaults boolForKey:SPToolbarTransferItemAdded]) return NO;

	NSArray *identifiers = [[toolbar items] valueForKey:@"itemIdentifier"];

	// No items yet: the layout isn't loaded (a toolbar loads it once it is in a window)
	if (![identifiers count]) return NO;

	BOOL inserted = NO;

	if (![identifiers containsObject:SPMainToolbarTransfer]) {
		NSUInteger index = [identifiers indexOfObject:SPMainToolbarCustomQuery];
		if (index == NSNotFound) index = [identifiers indexOfObject:SPMainToolbarUserManager];

		if (index != NSNotFound) {
			index++;
		}
		else {
			index = [identifiers indexOfObject:SPMainToolbarShowConsole];
			if (index == NSNotFound) index = [identifiers count];
		}

		[toolbar insertItemWithItemIdentifier:SPMainToolbarTransfer atIndex:(NSInteger)index];
		inserted = YES;
	}

	[defaults setBool:YES forKey:SPToolbarTransferItemAdded];

	return inserted;
}

BOOL SPMoveTransferToolbarItemAfterQueryIfNeeded(NSToolbar *toolbar, NSUserDefaults *defaults)
{
	if (!toolbar || [defaults boolForKey:SPToolbarTransferItemMovedAfterQuery]) return NO;

	NSArray *identifiers = [[toolbar items] valueForKey:@"itemIdentifier"];

	// No items yet: the layout isn't loaded (a toolbar loads it once it is in a window)
	if (![identifiers count]) return NO;

	BOOL moved = NO;
	NSUInteger transfer = [identifiers indexOfObject:SPMainToolbarTransfer];
	NSUInteger query = [identifiers indexOfObject:SPMainToolbarCustomQuery];

	if (transfer != NSNotFound && query != NSNotFound && transfer != query + 1) {
		[toolbar removeItemAtIndex:(NSInteger)transfer];
		if (transfer < query) query--;
		[toolbar insertItemWithItemIdentifier:SPMainToolbarTransfer atIndex:(NSInteger)(query + 1)];
		moved = YES;
	}

	[defaults setBool:YES forKey:SPToolbarTransferItemMovedAfterQuery];

	return moved;
}

BOOL SPPlaceUsersToolbarItemAfterTransferIfNeeded(NSToolbar *toolbar, NSUserDefaults *defaults)
{
	if (!toolbar || [defaults boolForKey:SPToolbarUsersItemPlacedAfterTransfer]) return NO;

	NSArray *identifiers = [[toolbar items] valueForKey:@"itemIdentifier"];

	// No items yet: the layout isn't loaded (a toolbar loads it once it is in a window)
	if (![identifiers count]) return NO;

	BOOL changed = NO;
	NSUInteger users = [identifiers indexOfObject:SPMainToolbarUserManager];
	NSUInteger anchor = [identifiers indexOfObject:SPMainToolbarTransfer];
	if (anchor == NSNotFound) anchor = [identifiers indexOfObject:SPMainToolbarCustomQuery];

	if (anchor != NSNotFound) {
		if (users != anchor + 1) {
			if (users != NSNotFound) {
				[toolbar removeItemAtIndex:(NSInteger)users];
				if (users < anchor) anchor--;
			}
			[toolbar insertItemWithItemIdentifier:SPMainToolbarUserManager atIndex:(NSInteger)(anchor + 1)];
			changed = YES;
		}
	}
	else if (users == NSNotFound) {
		NSUInteger index = [identifiers indexOfObject:SPMainToolbarShowConsole];
		if (index == NSNotFound) index = [identifiers count];
		[toolbar insertItemWithItemIdentifier:SPMainToolbarUserManager atIndex:(NSInteger)index];
		changed = YES;
	}

	[defaults setBool:YES forKey:SPToolbarUsersItemPlacedAfterTransfer];

	return changed;
}

/// One table for the ER Diagram image: a box, a filled header and one row line.
static void SPDrawERDiagramTable(NSRect r)
{
	NSBezierPath *box = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.65, 0.65) xRadius:1.5 yRadius:1.5];
	[box setLineWidth:1.3];
	[box stroke];
	NSRectFill(NSMakeRect(NSMinX(r) + 0.65, NSMaxY(r) - 3.3, NSWidth(r) - 1.3, 2.65));
	NSBezierPath *row = [NSBezierPath bezierPath];
	[row moveToPoint:NSMakePoint(NSMinX(r) + 2.5, NSMinY(r) + 3)];
	[row lineToPoint:NSMakePoint(NSMaxX(r) - 2.5, NSMinY(r) + 3)];
	[row setLineWidth:1];
	[row stroke];
}

NSImage *SPERDiagramToolbarImage(void)
{
	// Drawn (no SF Symbol before macOS 13 looks like it): a table top left, one bottom right, joined by a key line
	NSImage *image = [NSImage imageWithSize:NSMakeSize(24, 24) flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
		[[NSColor blackColor] set];
		SPDrawERDiagramTable(NSMakeRect(1.5, 12, 10, 10));
		SPDrawERDiagramTable(NSMakeRect(12.5, 2, 10, 10));
		NSBezierPath *line = [NSBezierPath bezierPath];
		[line moveToPoint:NSMakePoint(11.5, 17)];
		[line lineToPoint:NSMakePoint(17.5, 17)];
		[line lineToPoint:NSMakePoint(17.5, 12)];
		[line setLineWidth:1.3];
		[line stroke];
		return YES;
	}];
	[image setTemplate:YES];
	return image;
}

BOOL SPInsertERDiagramToolbarItemIfNeeded(NSToolbar *toolbar, NSUserDefaults *defaults)
{
	if (!toolbar || [defaults boolForKey:SPToolbarERDiagramItemAdded]) return NO;

	NSArray *identifiers = [[toolbar items] valueForKey:@"itemIdentifier"];

	// No items yet: the layout isn't loaded (a toolbar loads it once it is in a window)
	if (![identifiers count]) return NO;

	BOOL inserted = NO;

	if (![identifiers containsObject:SPMainToolbarERDiagram]) {
		NSUInteger index = NSNotFound;
		for (NSString *anchor in @[SPMainToolbarUserManager, SPMainToolbarTransfer, SPMainToolbarCustomQuery]) {
			index = [identifiers indexOfObject:anchor];
			if (index != NSNotFound) break;
		}
		if (index != NSNotFound) {
			index++;
		}
		else {
			index = [identifiers indexOfObject:SPMainToolbarShowConsole];
			if (index == NSNotFound) index = [identifiers count];
		}
		[toolbar insertItemWithItemIdentifier:SPMainToolbarERDiagram atIndex:(NSInteger)index];
		inserted = YES;
	}

	[defaults setBool:YES forKey:SPToolbarERDiagramItemAdded];

	return inserted;
}

@implementation SPDisabledToolbarItem

- (void)setEnabled:(BOOL)enabled
{
	[super setEnabled:NO];
}

- (BOOL)isEnabled
{
	return NO;
}

- (void)validate
{
	[super setEnabled:NO];
}

@end
