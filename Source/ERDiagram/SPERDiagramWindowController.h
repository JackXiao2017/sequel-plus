//
//  SPERDiagramWindowController.h
//  Sequel Plus
//
//  Database ▸ Show ER Diagram…: a window with one database's (MySQL) or schema's (PostgreSQL) ER diagram. Its bar has
//  Find (selects and scrolls to the first table whose name matches: exact, then prefix, then containing; case
//  insensitive), zoom out / in / to fit, Arrange (the automatic layout again), Reload and Export… (PNG or PDF); a line
//  says how many tables and foreign keys there are, that it is reading, or why reading failed.
//
//  One window per owner (a tab's document) and key (its database or schema): showing it again brings it forward and
//  reads again. The owner closes its windows when it goes away (+closeDiagramsOfOwner:).
//

#import <Cocoa/Cocoa.h>

@class SPERDiagram, SPERDiagramView;

NS_ASSUME_NONNULL_BEGIN

typedef void (^SPERDiagramLoadCompletion)(SPERDiagram *_Nullable diagram, NSError *_Nullable error);
/// Reads the diagram and calls done once, on any thread.
typedef void (^SPERDiagramLoader)(SPERDiagramLoadCompletion done);

__attribute__((visibility("default")))
@interface SPERDiagramWindowController : NSWindowController <NSWindowDelegate>

+ (instancetype)showDiagramWithTitle:(NSString *)title owner:(id)owner key:(NSString *)key loader:(SPERDiagramLoader)loader;
+ (void)closeDiagramsOfOwner:(id)owner;
/// The windows open now.
+ (NSArray<SPERDiagramWindowController *> *)openControllers;

@property (nonatomic, readonly) SPERDiagramView *diagramView;
@property (nonatomic, readonly) NSScrollView *scrollView;
@property (nonatomic, readonly) NSSearchField *findField;
@property (nonatomic, readonly) NSTextField *statusLabel;
@property (nonatomic, readonly, getter=isLoading) BOOL loading;
@property (nonatomic, readonly, copy) NSString *key;

- (IBAction)reload:(nullable id)sender;
- (IBAction)zoomIn:(nullable id)sender;
- (IBAction)zoomOut:(nullable id)sender;
- (IBAction)zoomToFit:(nullable id)sender;
- (IBAction)arrange:(nullable id)sender;
/// A save panel (PNG or PDF) on the window.
- (IBAction)export:(nullable id)sender;
- (IBAction)find:(nullable id)sender;

/// Selects and reveals the best match for text; NO (selection unchanged) when no table matches.
- (BOOL)findTable:(NSString *)text;
/// Writes the diagram as url's extension says (pdf, otherwise png).
- (BOOL)writeToURL:(NSURL *)url error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
