#import "SPQueryScriptStore.h"
#import "SPSequelPlusMigration.h"
#import "SPConstants.h"
#import <CommonCrypto/CommonDigest.h>

NSString * const SPQueryScriptEngineMySQL = @"mysql";
NSString * const SPQueryScriptEnginePostgreSQL = @"postgresql";

static NSString *SPQueryScriptPart(NSString *value)
{
	NSString *trimmed = [value isKindOfClass:[NSString class]] ? [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
	// "|" separates the parts: escaped so two different detail sets can't make the same key
	return [[trimmed stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"|" withString:@"\\|"];
}

@implementation SPQueryScriptStore

@synthesize directoryURL;

+ (instancetype)sharedStore
{
	static SPQueryScriptStore *shared = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSURL *support = SPSequelPlusApplicationSupportURL(); // a temporary folder while the app hosts tests
		NSURL *directory = [[[support URLByAppendingPathComponent:SPSequelPlusSupportFolderName isDirectory:YES]
			URLByAppendingPathComponent:@"Data" isDirectory:YES] URLByAppendingPathComponent:@"Query Scripts" isDirectory:YES];
		shared = [[SPQueryScriptStore alloc] initWithDirectoryURL:directory];
	});
	return shared;
}

- (instancetype)initWithDirectoryURL:(NSURL *)url
{
	if ((self = [super init])) {
		directoryURL = [url copy];
	}
	return self;
}

- (void)dealloc
{
	[directoryURL release];
	[super dealloc];
}

- (NSURL *)fileURLForKey:(NSString *)key
{
	NSData *data = [key dataUsingEncoding:NSUTF8StringEncoding];
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256([data bytes], (CC_LONG)[data length], digest);
	NSMutableString *name = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2 + 4];
	for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [name appendFormat:@"%02x", digest[i]];
	[name appendString:@".sql"];
	return [directoryURL URLByAppendingPathComponent:name isDirectory:NO];
}

- (NSString *)scriptForKey:(NSString *)key
{
	if (![key length]) return nil;
	NSData *data = [NSData dataWithContentsOfURL:[self fileURLForKey:key]];
	if (!data) return nil;
	NSString *script = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
	return [script length] ? script : nil;
}

- (BOOL)saveScript:(NSString *)script forKey:(NSString *)key error:(NSError **)error
{
	if (![key length]) return NO;
	NSURL *fileURL = [self fileURLForKey:key];
	NSFileManager *manager = [NSFileManager defaultManager];

	if (![script length]) {
		if (![manager fileExistsAtPath:[fileURL path]]) return YES;
		return [manager removeItemAtURL:fileURL error:error];
	}

	if (![manager createDirectoryAtURL:directoryURL withIntermediateDirectories:YES attributes:nil error:error]) return NO;
	return [[script dataUsingEncoding:NSUTF8StringEncoding] writeToURL:fileURL options:NSDataWritingAtomic error:error];
}

- (long long)editedAtForKey:(NSString *)key
{
	if (![key length]) return 0;
	NSDate *date = [[[NSFileManager defaultManager] attributesOfItemAtPath:[[self fileURLForKey:key] path] error:NULL] fileModificationDate];
	return date ? (long long)llround([date timeIntervalSince1970] * 1000.0) : 0;
}

+ (NSString *)keyForEngine:(NSString *)engine favoriteID:(NSString *)favoriteID
{
	if (![favoriteID length]) return nil;
	return [NSString stringWithFormat:@"%@|favorite|%@", SPQueryScriptPart(engine), SPQueryScriptPart(favoriteID)];
}

+ (NSString *)keyForEngine:(NSString *)engine type:(NSInteger)type host:(NSString *)host port:(NSString *)port user:(NSString *)user socket:(NSString *)socket sshHost:(NSString *)sshHost sshUser:(NSString *)sshUser
{
	return [@[SPQueryScriptPart(engine), @"server", [NSString stringWithFormat:@"%ld", (long)type],
	          [SPQueryScriptPart(host) lowercaseString], SPQueryScriptPart(port), SPQueryScriptPart(user),
	          SPQueryScriptPart(socket), [SPQueryScriptPart(sshHost) lowercaseString], SPQueryScriptPart(sshUser)]
	        componentsJoinedByString:@"|"];
}

@end

#if TARGET_OS_IPHONE
// SPQueryScriptAutosaver is Mac-only (see the header)
#else
@implementation SPQueryScriptAutosaver {
	SPQueryScriptStore *store;
	BOOL edited;
	BOOL loading;
	NSString *shownScript; // what the editor showed when it was last loaded, saved or replaced by sync
	void (^replaceText)(NSString *script);
	void (^backupText)(NSString *text, NSString *key);
}

@synthesize key, textView, delay, replaceText, backupText;

static void (^SPQueryScriptDefaultBackupText)(NSString *, NSString *) = nil;

+ (void (^)(NSString *, NSString *))defaultBackupText
{
	@synchronized ([SPQueryScriptAutosaver class]) {
		return [[SPQueryScriptDefaultBackupText retain] autorelease];
	}
}

+ (void)setDefaultBackupText:(void (^)(NSString *, NSString *))handler
{
	@synchronized ([SPQueryScriptAutosaver class]) {
		void (^copy)(NSString *, NSString *) = [handler copy];
		[SPQueryScriptDefaultBackupText release];
		SPQueryScriptDefaultBackupText = copy;
	}
}

- (instancetype)initWithTextView:(NSTextView *)theTextView store:(SPQueryScriptStore *)theStore key:(NSString *)theKey
{
	if ((self = [super init])) {
		textView = theTextView; // not retained: the owner invalidates this before the editor goes
		store = [theStore retain];
		key = [theKey copy];
		delay = 1.0;
		if (textView && [key length]) {
			[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_textDidChange:) name:NSTextDidChangeNotification object:textView];
			[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_applicationWillTerminate:) name:NSApplicationWillTerminateNotification object:nil];
			[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_scriptDidChangeExternally:) name:SPQueryScriptDidChangeExternallyNotification object:nil];
		}
	}
	return self;
}

- (void)dealloc
{
	[self invalidate];
	[store release];
	[key release];
	[shownScript release];
	[replaceText release];
	[backupText release];
	[super dealloc];
}

- (void)_textDidChange:(NSNotification *)notification
{
	if (loading) return;
	edited = YES;
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(saveIfEdited) object:nil];
	[self performSelector:@selector(saveIfEdited) withObject:nil afterDelay:delay inModes:@[NSRunLoopCommonModes]];
}

- (void)_applicationWillTerminate:(NSNotification *)notification
{
	[self saveIfEdited];
}

- (BOOL)loadIntoEmptyEditorUsing:(void (^)(NSString *script))insert
{
	if (!textView || [[textView string] length]) return NO;
	NSString *script = [store scriptForKey:key];
	if (![script length]) return NO;

	loading = YES;
	if (insert) insert(script);
	else [textView setString:script];
	loading = NO;
	[self _setShownScript:[textView string]];
	return YES;
}

- (void)_setShownScript:(NSString *)script
{
	NSString *copy = [script copy];
	[shownScript release];
	shownScript = copy;
}

/// Sync wrote this key's script: shown when the editor has no unsaved edit and still shows what was loaded, saved or
/// last replaced (or nothing); otherwise the editor's text is kept and its next save makes it the later edit.
- (void)_scriptDidChangeExternally:(NSNotification *)notification
{
	if (!textView || edited || loading) return;
	id changedKey = [[notification userInfo] objectForKey:@"key"];
	if (![changedKey isKindOfClass:[NSString class]] || ![changedKey isEqualToString:key]) return;

	NSString *current = [textView string];
	if ([current length] && ![current isEqualToString:shownScript]) return; // text set by code, never saved: kept
	NSString *script = [store scriptForKey:key] ?: @"";
	if ([script isEqualToString:current]) { [self _setShownScript:current]; return; }

	loading = YES;
	if (replaceText) {
		replaceText(script);
	} else {
		NSRange all = NSMakeRange(0, [current length]);
		if ([textView shouldChangeTextInRange:all replacementString:script]) { // undoable, and the editor redraws/highlights
			[[textView textStorage] replaceCharactersInRange:all withString:script];
			[textView didChangeText];
		} else {
			[textView setString:script];
		}
		[textView setSelectedRange:NSMakeRange(0, 0)];
	}
	loading = NO;
	[self _setShownScript:[textView string]];
}

- (void)saveIfEdited
{
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(saveIfEdited) object:nil];
	if (!edited || !textView) return;
	edited = NO;

	NSError *error = nil;
	NSString *text = [[[textView string] copy] autorelease];
	// A script this editor never showed (sync wrote it while the editor had an unsaved edit or text of its own) is
	// backed up before this save replaces it, so the later edit wins without losing the other one
	NSString *onDisk = [store scriptForKey:key];
	// This editor's own handler, else the one installed now (sync may have been switched on or off since it opened)
	void (^backup)(NSString *, NSString *) = backupText ?: [SPQueryScriptAutosaver defaultBackupText];
	if (backup && [onDisk length] && ![onDisk isEqualToString:(shownScript ?: @"")] && ![onDisk isEqualToString:text]) {
		backup(onDisk, key);
	}
	if (![store saveScript:text forKey:key error:&error]) {
		NSLog(@"The Query editor's text could not be saved: %@", error ? [error localizedDescription] : @"no key");
	} else {
		[[NSNotificationCenter defaultCenter] postNotificationName:SPQueryScriptDidSaveNotification object:store userInfo:@{@"key": key}];
	}
	[self _setShownScript:text];
}

- (void)invalidate
{
	if (!textView) return;
	[self saveIfEdited];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	textView = nil;
	[self setReplaceText:nil]; // the owner's block may refer to the owner
	[self setBackupText:nil];
}

@end
#endif
