//
//  SPERDiagramView.m
//  Sequel Plus
//

#import "SPERDiagramView.h"
#import "SPERDiagram.h"

static const CGFloat SPERHeaderHeight = 26;
static const CGFloat SPERRowHeight = 19;
static const CGFloat SPERBottomPadding = 6;
static const CGFloat SPERGutter = 28;       // PK / FK
static const CGFloat SPERNameTypeGap = 18;
static const CGFloat SPERRightPadding = 10;
static const CGFloat SPERMinWidth = 140;
static const CGFloat SPERMaxWidth = 460;
static const CGFloat SPERCornerRadius = 6;

static NSFont *SPERNameFont(void) { return [NSFont systemFontOfSize:12]; }
static NSFont *SPERTitleFont(void) { return [NSFont boldSystemFontOfSize:12]; }
static NSFont *SPERTypeFont(void) { return [NSFont systemFontOfSize:11]; }
static NSFont *SPERMarkerFont(void) { return [NSFont boldSystemFontOfSize:9]; }

static CGFloat SPERTextWidth(NSString *text, NSFont *font)
{
	return ceil([text ?: @"" sizeWithAttributes:@{NSFontAttributeName: font}].width);
}

@implementation SPERDiagramView
{
	NSMutableDictionary<NSString *, NSValue *> *_frames;
	NSString *_dragTable;
	NSPoint _dragOffset;
	BOOL _exporting;
}

- (instancetype)initWithFrame:(NSRect)frameRect
{
	if ((self = [super initWithFrame:frameRect])) _frames = [NSMutableDictionary dictionary];
	return self;
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (BOOL)isFlipped { return YES; }

/// In a scroll view: at least as big as what it shows, whatever the window's size or the zoom
- (void)viewDidMoveToSuperview
{
	[super viewDidMoveToSuperview];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	NSView *clip = self.superview;
	if (![clip isKindOfClass:[NSClipView class]]) return;
	clip.postsFrameChangedNotifications = YES;
	clip.postsBoundsChangedNotifications = YES;
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(clipDidChange:) name:NSViewFrameDidChangeNotification object:clip];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(clipDidChange:) name:NSViewBoundsDidChangeNotification object:clip];
	[self fitSize];
}

- (void)clipDidChange:(NSNotification *)notification
{
	[self fitSize];
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

#pragma mark - Sizes and frames

+ (NSSize)sizeOfTable:(SPERTable *)table
{
	CGFloat names = 0, types = 0;
	for (SPERColumn *column in table.columns) {
		names = MAX(names, SPERTextWidth(column.name, SPERNameFont()));
		types = MAX(types, SPERTextWidth(column.type, SPERTypeFont()));
	}
	CGFloat width = SPERGutter + names + SPERNameTypeGap + types + SPERRightPadding;
	width = MAX(width, SPERTextWidth(table.name, SPERTitleFont()) + 24);
	width = MIN(MAX(width, SPERMinWidth), SPERMaxWidth);
	return NSMakeSize(width, SPERHeaderHeight + SPERRowHeight * table.columns.count + SPERBottomPadding);
}

- (void)setDiagram:(SPERDiagram *)diagram
{
	_diagram = diagram;
	_selectedTable = nil;
	_dragTable = nil;
	[self arrange];
}

- (void)arrange
{
	[_frames removeAllObjects];
	if (_diagram) {
		[_frames addEntriesFromDictionary:[SPERDiagramLayout framesForDiagram:_diagram sizer:^NSSize(SPERTable *table) { return [SPERDiagramView sizeOfTable:table]; }]];
	}
	[self fitSize];
	[self setNeedsDisplay:YES];
}

/// Big enough for every table and the margin, and at least as big as what shows it.
- (void)fitSize
{
	NSSize size = NSMakeSize(0, 0);
	for (NSValue *value in _frames.allValues) {
		NSRect frame = [value rectValue];
		size.width = MAX(size.width, NSMaxX(frame) + SPERDiagramMargin);
		size.height = MAX(size.height, NSMaxY(frame) + SPERDiagramMargin);
	}
	NSClipView *clip = [self.superview isKindOfClass:[NSClipView class]] ? (NSClipView *)self.superview : nil;
	if (clip) {
		NSSize visible = clip.bounds.size;
		size.width = MAX(size.width, visible.width);
		size.height = MAX(size.height, visible.height);
	}
	if (!NSEqualSizes(size, self.frame.size)) [self setFrameSize:size];
}

- (NSRect)frameOfTable:(NSString *)name
{
	NSValue *value = name ? _frames[name] : nil;
	return value ? [value rectValue] : NSZeroRect;
}

/// The tables in drawing order: the selected one last (on top).
- (NSArray<SPERTable *> *)tablesInDrawingOrder
{
	NSMutableArray *tables = [NSMutableArray arrayWithArray:_diagram.tables ?: @[]];
	SPERTable *selected = (_selectedTable && !_exporting) ? [_diagram tableNamed:_selectedTable] : nil;
	if (selected) {
		[tables removeObject:selected];
		[tables addObject:selected];
	}
	return tables;
}

- (NSString *)tableAtPoint:(NSPoint)point
{
	for (SPERTable *table in [[self tablesInDrawingOrder] reverseObjectEnumerator]) {
		if (NSPointInRect(point, [self frameOfTable:table.name])) return table.name;
	}
	return nil;
}

- (void)moveTable:(NSString *)name toOrigin:(NSPoint)origin
{
	NSValue *value = name ? _frames[name] : nil;
	if (!value) return;
	NSRect frame = [value rectValue];
	frame.origin = NSMakePoint(MAX(0, round(origin.x)), MAX(0, round(origin.y)));
	_frames[name] = [NSValue valueWithRect:frame];
	[self fitSize];
	[self setNeedsDisplay:YES];
}

- (void)setSelectedTable:(NSString *)selectedTable
{
	if ((selectedTable == _selectedTable) || [selectedTable isEqualToString:_selectedTable]) return;
	_selectedTable = [selectedTable copy];
	[self setNeedsDisplay:YES];
}

- (void)revealTable:(NSString *)name
{
	if (![_diagram tableNamed:name]) return;
	self.selectedTable = name;
	[self scrollRectToVisible:NSInsetRect([self frameOfTable:name], -30, -30)];
}

#pragma mark - Mouse

- (void)mouseDown:(NSEvent *)event
{
	NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
	NSString *table = [self tableAtPoint:point];
	_dragTable = table;
	if (table) {
		NSRect frame = [self frameOfTable:table];
		_dragOffset = NSMakePoint(point.x - NSMinX(frame), point.y - NSMinY(frame));
	}
	if (!(table == _selectedTable || [table isEqualToString:_selectedTable])) {
		self.selectedTable = table;
		if (self.selectionDidChange) self.selectionDidChange(table);
	}
}

- (void)mouseDragged:(NSEvent *)event
{
	if (!_dragTable) return;
	NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
	[self moveTable:_dragTable toOrigin:NSMakePoint(point.x - _dragOffset.x, point.y - _dragOffset.y)];
	[self autoscroll:event];
}

- (void)mouseUp:(NSEvent *)event
{
	_dragTable = nil;
}

#pragma mark - Drawing

/// The middle of a column's row, on the box's left or right edge.
- (NSPoint)anchorOfColumn:(NSString *)column inTable:(SPERTable *)table right:(BOOL)right
{
	NSRect frame = [self frameOfTable:table.name];
	NSUInteger index = [table indexOfColumn:column];
	CGFloat y = index == NSNotFound ? NSMinY(frame) + SPERHeaderHeight / 2 : NSMinY(frame) + SPERHeaderHeight + SPERRowHeight * (index + 0.5);
	return NSMakePoint(right ? NSMaxX(frame) : NSMinX(frame), y);
}

- (void)drawRelation:(SPERRelation *)relation highlighted:(BOOL)highlighted
{
	SPERTable *from = [_diagram tableNamed:relation.fromTable], *to = [_diagram tableNamed:relation.toTable];
	if (!from || !to) return;
	NSRect fromFrame = [self frameOfTable:from.name], toFrame = [self frameOfTable:to.name];

	// Sides: towards each other when apart, both on the right when they overlap across (or the same table)
	BOOL fromRight, toRight;
	if (from != to && NSMinX(toFrame) > NSMaxX(fromFrame) + 10) { fromRight = YES; toRight = NO; }
	else if (from != to && NSMaxX(toFrame) < NSMinX(fromFrame) - 10) { fromRight = NO; toRight = YES; }
	else { fromRight = YES; toRight = YES; }

	NSPoint start = [self anchorOfColumn:relation.fromColumns.firstObject inTable:from right:fromRight];
	NSPoint end = [self anchorOfColumn:relation.toColumns.firstObject inTable:to right:toRight];
	CGFloat fromDirection = fromRight ? 1 : -1, toDirection = toRight ? 1 : -1;
	// Leave room for the crow's foot and the bar
	NSPoint lineStart = NSMakePoint(start.x + fromDirection * 12, start.y);
	NSPoint lineEnd = NSMakePoint(end.x + toDirection * 12, end.y);
	CGFloat startReach = MAX(40, fabs(lineEnd.x - lineStart.x) / 2), endReach = startReach;
	if (fromRight && toRight) {
		// Out to the right of both boxes and back
		CGFloat out = MAX(NSMaxX(fromFrame), NSMaxX(toFrame)) + 36;
		startReach = out - lineStart.x;
		endReach = out - lineEnd.x;
	}
	NSBezierPath *path = [NSBezierPath bezierPath];
	[path moveToPoint:start];
	[path lineToPoint:lineStart];
	[path curveToPoint:lineEnd
		 controlPoint1:NSMakePoint(lineStart.x + fromDirection * startReach, lineStart.y)
		 controlPoint2:NSMakePoint(lineEnd.x + toDirection * endReach, lineEnd.y)];
	[path lineToPoint:end];

	// Crow's foot (many) at the referencing column, a bar (one) at the referenced one
	[path moveToPoint:NSMakePoint(start.x, start.y - 5)];
	[path lineToPoint:lineStart];
	[path lineToPoint:NSMakePoint(start.x, start.y + 5)];
	[path moveToPoint:NSMakePoint(end.x + toDirection * 7, end.y - 5)];
	[path lineToPoint:NSMakePoint(end.x + toDirection * 7, end.y + 5)];

	NSColor *color = highlighted ? [NSColor controlAccentColor] : [NSColor tertiaryLabelColor];
	if (!highlighted && _exporting) color = [NSColor secondaryLabelColor];
	[color setStroke];
	path.lineWidth = highlighted ? 2 : 1.2;
	path.lineCapStyle = NSLineCapStyleRound;
	path.lineJoinStyle = NSLineJoinStyleRound;
	[path stroke];
}

- (void)drawTable:(SPERTable *)table selected:(BOOL)selected
{
	NSRect frame = [self frameOfTable:table.name];
	NSBezierPath *box = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(frame, 0.5, 0.5) xRadius:SPERCornerRadius yRadius:SPERCornerRadius];

	// Body, a shadow under it on screen
	[NSGraphicsContext saveGraphicsState];
	if (!_exporting) {
		NSShadow *shadow = [[NSShadow alloc] init];
		shadow.shadowColor = [[NSColor shadowColor] colorWithAlphaComponent:0.18];
		shadow.shadowBlurRadius = 4;
		shadow.shadowOffset = NSMakeSize(0, -1);
		[shadow set];
	}
	[[NSColor controlBackgroundColor] setFill];
	[box fill];
	[NSGraphicsContext restoreGraphicsState];

	// Header
	[NSGraphicsContext saveGraphicsState];
	[box addClip];
	NSRect header = NSMakeRect(NSMinX(frame), NSMinY(frame), NSWidth(frame), SPERHeaderHeight);
	[(selected ? [NSColor controlAccentColor] : [[NSColor controlAccentColor] colorWithAlphaComponent:0.72]) setFill];
	NSRectFill(header);
	// Every other row tinted
	for (NSUInteger i = 1; i < table.columns.count; i += 2) {
		[[[NSColor labelColor] colorWithAlphaComponent:0.035] setFill];
		NSRectFillUsingOperation(NSMakeRect(NSMinX(frame), NSMinY(frame) + SPERHeaderHeight + SPERRowHeight * i, NSWidth(frame), SPERRowHeight), NSCompositingOperationSourceOver);
	}
	[NSGraphicsContext restoreGraphicsState];

	NSMutableParagraphStyle *truncating = [[NSMutableParagraphStyle alloc] init];
	truncating.lineBreakMode = NSLineBreakByTruncatingTail;
	NSMutableParagraphStyle *truncatingRight = [truncating mutableCopy];
	truncatingRight.alignment = NSTextAlignmentRight;

	NSDictionary *titleAttributes = @{NSFontAttributeName: SPERTitleFont(), NSForegroundColorAttributeName: [NSColor whiteColor], NSParagraphStyleAttributeName: truncating};
	[table.name drawInRect:NSMakeRect(NSMinX(frame) + 10, NSMinY(frame) + 5, NSWidth(frame) - 20, SPERHeaderHeight - 8) withAttributes:titleAttributes];

	// Columns: marker, name, type (right aligned; the type gives way first)
	CGFloat nameWidth = 0;
	for (SPERColumn *column in table.columns) nameWidth = MAX(nameWidth, SPERTextWidth(column.name, SPERNameFont()));
	CGFloat inner = NSWidth(frame) - SPERGutter - SPERRightPadding;
	nameWidth = MIN(nameWidth, inner * 0.6);
	if (nameWidth + SPERNameTypeGap > inner) nameWidth = inner - SPERNameTypeGap;
	CGFloat typeX = NSMinX(frame) + SPERGutter + nameWidth + SPERNameTypeGap;
	CGFloat typeWidth = MAX(0, NSMaxX(frame) - SPERRightPadding - typeX);
	for (NSUInteger i = 0; i < table.columns.count; i++) {
		SPERColumn *column = table.columns[i];
		CGFloat top = NSMinY(frame) + SPERHeaderHeight + SPERRowHeight * i;
		NSString *marker = column.primaryKey ? @"PK" : column.foreignKey ? @"FK" : nil;
		if (marker) {
			NSColor *markerColor = column.primaryKey ? [NSColor systemOrangeColor] : [NSColor systemBlueColor];
			[marker drawAtPoint:NSMakePoint(NSMinX(frame) + 8, top + 4) withAttributes:@{NSFontAttributeName: SPERMarkerFont(), NSForegroundColorAttributeName: markerColor}];
		}
		NSFont *nameFont = column.primaryKey ? [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold] : SPERNameFont();
		NSColor *nameColor = column.foreignKey ? [NSColor systemBlueColor] : [NSColor labelColor];
		[column.name drawInRect:NSMakeRect(NSMinX(frame) + SPERGutter, top + 2, nameWidth, SPERRowHeight - 2)
				 withAttributes:@{NSFontAttributeName: nameFont, NSForegroundColorAttributeName: nameColor, NSParagraphStyleAttributeName: truncating}];
		if (typeWidth > 8) {
			[column.type drawInRect:NSMakeRect(typeX, top + 3, typeWidth, SPERRowHeight - 3)
					 withAttributes:@{NSFontAttributeName: SPERTypeFont(), NSForegroundColorAttributeName: [NSColor secondaryLabelColor], NSParagraphStyleAttributeName: truncatingRight}];
		}
	}

	[(selected ? [NSColor controlAccentColor] : [NSColor separatorColor]) setStroke];
	box.lineWidth = selected ? 2 : 1;
	[box stroke];
}

- (void)drawRect:(NSRect)dirtyRect
{
	[(_exporting ? [NSColor whiteColor] : [NSColor textBackgroundColor]) setFill];
	NSRectFill(dirtyRect);
	if (!_diagram) return;

	NSString *selected = _exporting ? nil : _selectedTable;
	NSMutableArray<SPERRelation *> *highlighted = [NSMutableArray array];
	for (SPERRelation *relation in _diagram.relations) {
		BOOL mine = selected && ([relation.fromTable isEqualToString:selected] || [relation.toTable isEqualToString:selected]);
		if (mine) [highlighted addObject:relation];
		else [self drawRelation:relation highlighted:NO];
	}
	for (SPERTable *table in [self tablesInDrawingOrder]) {
		if (!NSIntersectsRect(NSInsetRect([self frameOfTable:table.name], -8, -8), dirtyRect)) continue;
		[self drawTable:table selected:[table.name isEqualToString:selected]];
	}
	// The selected table's lines over the boxes, so they can be followed
	for (SPERRelation *relation in highlighted) [self drawRelation:relation highlighted:YES];
}

#pragma mark - Export

- (NSData *)exportDataOfFormat:(SPERDiagramExportFormat)format
{
	// The tables and the margin (not the rest of what shows the view)
	NSRect bounds = NSZeroRect;
	for (NSValue *value in _frames.allValues) {
		NSRect frame = [value rectValue];
		bounds.size = NSMakeSize(MAX(NSWidth(bounds), NSMaxX(frame) + SPERDiagramMargin), MAX(NSHeight(bounds), NSMaxY(frame) + SPERDiagramMargin));
	}
	if (NSIsEmptyRect(bounds)) return nil;
	NSAppearance *appearance = self.appearance;
	self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
	_exporting = YES;
	NSData *data = nil;
	@try {
		if (format == SPERDiagramExportPDF) {
			data = [self dataWithPDFInsideRect:bounds];
		} else {
			NSInteger width = (NSInteger)ceil(NSWidth(bounds) * 2), height = (NSInteger)ceil(NSHeight(bounds) * 2);
			NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4
																			  hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
			rep.size = bounds.size;
			NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
			[NSGraphicsContext saveGraphicsState];
			[NSGraphicsContext setCurrentContext:context];
			[self.appearance performAsCurrentDrawingAppearance:^{
				// The rep's context is y up: flip it for this view
				NSAffineTransform *flip = [NSAffineTransform transform];
				[flip translateXBy:0 yBy:NSHeight(bounds)];
				[flip scaleXBy:1 yBy:-1];
				[flip concat];
				NSGraphicsContext *flipped = [NSGraphicsContext graphicsContextWithCGContext:context.CGContext flipped:YES];
				[NSGraphicsContext setCurrentContext:flipped];
				[self drawRect:bounds];
			}];
			[NSGraphicsContext restoreGraphicsState];
			data = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
		}
	}
	@finally {
		_exporting = NO;
		self.appearance = appearance;
		[self setNeedsDisplay:YES];
	}
	return data;
}

@end
