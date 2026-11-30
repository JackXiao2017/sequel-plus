//
//  SPProductionWriteConfirmation.h
//  Sequel Plus
//
//  On a connection marked Production, a data grid write (MySQL's and Postgres's Content and Query results: a row or
//  cell saved, a row inserted or duplicated) asks first. The alert waits for the answer (app-modal), as the grids'
//  saves return whether they wrote. Cancel is the default (Return and Esc); Save takes a click or ⌘S.
//

#import <Cocoa/Cocoa.h>

@interface SPProductionWriteConfirmation : NSObject

/// YES to write: at once when connectionName is nil (not a production connection), else the user's answer to an
/// alert naming the connection and table and listing the changes (at most 12 lines, then "…and N more").
+ (BOOL)confirmWriteToConnection:(NSString *)connectionName table:(NSString *)table changes:(NSArray<NSString *> *)changes;

/// A change as the alert lists it: column: old → new, or column: value for a new row's (oldValue nil). NULL for
/// NSNull, a byte count for data, long or multi-line text cut to one line of 60 characters.
+ (NSString *)changeLineForColumn:(NSString *)column from:(id)oldValue to:(id)newValue;

/// Tests: answers in place of the alert (given the alert, unshown). Nil shows the alert again.
+ (void)setAnswerer:(BOOL (^)(NSAlert *alert))answerer;

@end
