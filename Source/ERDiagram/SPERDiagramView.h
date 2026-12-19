//
//  SPERDiagramView.h
//  Sequel Plus
//
//  Draws an SPERDiagram: each table a box (its name, then its columns with their types; PK / FK in the left gutter,
//  foreign key columns in blue), each foreign key a line from its first column's row to the referenced column's row
//  (crow's foot at the referencing end, a bar at the referenced end). Click a table to select it (its lines are
//  highlighted), drag it to move it. Flipped; its size follows the tables. Read-only.
//

#import <Cocoa/Cocoa.h>

@class SPERDiagram, SPERTable;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SPERDiagramExportFormat) {
	SPERDiagramExportPNG = 0,
	SPERDiagramExportPDF
};

__attribute__((visibility("default")))
@interface SPERDiagramView : NSView

/// Setting it lays the tables out (SPERDiagramLayout) and clears the selection.
@property (nonatomic, strong, nullable) SPERDiagram *diagram;
@property (nonatomic, copy, nullable) NSString *selectedTable;
/// Called on a click that changes the selection.
@property (nonatomic, copy, nullable) void (^selectionDidChange)(NSString *_Nullable table);

/// A table's box (its size from +sizeOfTable:); NSZeroRect for a table not in the diagram.
- (NSRect)frameOfTable:(NSString *)name;
/// The topmost table under point (view coordinates), nil when none.
- (nullable NSString *)tableAtPoint:(NSPoint)point;
/// Moves a table's box (never above or left of 0, 0); the view grows to keep every box inside.
- (void)moveTable:(NSString *)name toOrigin:(NSPoint)origin;
/// The automatic layout again (undoes every move).
- (void)arrange;
/// Selects the table and scrolls it into view.
- (void)revealTable:(NSString *)name;

/// The whole diagram, in the light appearance and without the selection, as a PNG (2x) or PDF.
- (nullable NSData *)exportDataOfFormat:(SPERDiagramExportFormat)format;

+ (NSSize)sizeOfTable:(SPERTable *)table;

@end

NS_ASSUME_NONNULL_END
