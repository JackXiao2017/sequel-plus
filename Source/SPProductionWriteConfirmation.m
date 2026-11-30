//
//  SPProductionWriteConfirmation.m
//  Sequel Plus
//

#import "SPProductionWriteConfirmation.h"

static BOOL (^SPProductionWriteAnswerer)(NSAlert *) = nil;
static const NSUInteger SPProductionWriteMaxLines = 12;
static const NSUInteger SPProductionWriteMaxValueLength = 60;

@implementation SPProductionWriteConfirmation

+ (void)setAnswerer:(BOOL (^)(NSAlert *))answerer
{
	if (answerer == SPProductionWriteAnswerer) return;
	[SPProductionWriteAnswerer release];
	SPProductionWriteAnswerer = [answerer copy];
}

+ (NSString *)_valueText:(id)value
{
	if (!value || [value isKindOfClass:[NSNull class]]) return @"NULL";
	if ([value isKindOfClass:[NSData class]]) {
		return [NSString stringWithFormat:NSLocalizedString(@"(%lu bytes)", @"production write confirmation: a binary value's size"), (unsigned long)[(NSData *)value length]];
	}

	NSString *text = [value isKindOfClass:[NSString class]] ? value : [value description];
	NSArray *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
	BOOL cut = [lines count] > 1;
	text = [lines firstObject] ?: @"";
	if ([text length] > SPProductionWriteMaxValueLength) {
		text = [text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:SPProductionWriteMaxValueLength].location];
		cut = YES;
	}
	return [NSString stringWithFormat:@"“%@%@”", text, cut ? @"…" : @""];
}

+ (NSString *)changeLineForColumn:(NSString *)column from:(id)oldValue to:(id)newValue
{
	if (!oldValue) return [NSString stringWithFormat:@"%@: %@", column, [self _valueText:newValue]];
	return [NSString stringWithFormat:@"%@: %@ → %@", column, [self _valueText:oldValue], [self _valueText:newValue]];
}

+ (BOOL)confirmWriteToConnection:(NSString *)connectionName table:(NSString *)table changes:(NSArray<NSString *> *)changes
{
	if (!connectionName) return YES;

	NSMutableArray *lines = [NSMutableArray array];
	for (NSString *change in changes) {
		if ([lines count] == SPProductionWriteMaxLines) {
			[lines addObject:[NSString stringWithFormat:NSLocalizedString(@"…and %lu more", @"production write confirmation: changes not listed"), (unsigned long)([changes count] - SPProductionWriteMaxLines)]];
			break;
		}
		[lines addObject:change];
	}

	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setAlertStyle:NSAlertStyleCritical];
	[alert setMessageText:NSLocalizedString(@"Save to the production database?", @"production write confirmation title")];
	NSString *intro = [NSString stringWithFormat:NSLocalizedString(@"“%1$@” is marked Production. This changes the table “%2$@”:", @"production write confirmation: connection name, table name"), connectionName, table ?: @""];
	[alert setInformativeText:[lines count] ? [NSString stringWithFormat:@"%@\n\n%@", intro, [lines componentsJoinedByString:@"\n"]] : intro];

	// Cancel first: Return (and Esc, by its title) never writes
	[[alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"cancel button")] setKeyEquivalent:@"\r"];
	NSButton *save = [alert addButtonWithTitle:NSLocalizedString(@"Save", @"save button")];
	[save setKeyEquivalent:@"s"];
	[save setKeyEquivalentModifierMask:NSEventModifierFlagCommand];

	if (SPProductionWriteAnswerer) return SPProductionWriteAnswerer(alert);
	return [alert runModal] == NSAlertSecondButtonReturn;
}

@end
