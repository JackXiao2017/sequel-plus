//
//  SPSSHDefaultKeys.m
//  Sequel Plus
//

#import "SPSSHDefaultKeys.h"
#import "SPSequelPlusMigration.h"

NSString * const SPSSHDefaultKeysDidChangeNotification = @"SPSSHDefaultKeysDidChange";

static NSString * const SPSSHDefaultKeyPathsKey = @"SPSSHDefaultKeyPaths";

@implementation SPSSHDefaultKeys
{
	NSUserDefaults *_defaults;           // nil: kept in _memory (the app under tests)
	NSMutableDictionary *_memory;
	NSString *_sshDirectory;
}

+ (instancetype)sharedKeys
{
	static SPSSHDefaultKeys *shared = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		if (SPSequelPlusIsRunningTests()) {
			// Tests never read or write the owner's list or look in ~/.ssh: an empty list kept in memory
			shared = [[self alloc] initWithDefaults:nil sshDirectory:[NSTemporaryDirectory() stringByAppendingPathComponent:@"SPSSHDefaultKeys-no-ssh"]];
		} else {
			shared = [[self alloc] initWithDefaults:[NSUserDefaults standardUserDefaults] sshDirectory:[NSHomeDirectory() stringByAppendingPathComponent:@".ssh"]];
		}
	});
	return shared;
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults sshDirectory:(NSString *)sshDirectory
{
	if ((self = [super init])) {
		_defaults = defaults;
		_memory = defaults ? nil : [NSMutableDictionary dictionary];
		_sshDirectory = [sshDirectory copy];
		@synchronized (self) {
			// The first time: ~/.ssh/id_rsa, when there is one. Written, so a list emptied later stays empty
			if (![[self _savedObject] isKindOfClass:[NSArray class]]) {
				NSString *rsa = [_sshDirectory stringByAppendingPathComponent:@"id_rsa"];
				[self _saveObject:([[NSFileManager defaultManager] fileExistsAtPath:rsa] ? @[rsa] : @[])];
			}
		}
	}
	return self;
}

- (id)_savedObject
{
	return _defaults ? [_defaults objectForKey:SPSSHDefaultKeyPathsKey] : _memory[SPSSHDefaultKeyPathsKey];
}

- (void)_saveObject:(id)object
{
	if (_defaults) [_defaults setObject:object forKey:SPSSHDefaultKeyPathsKey];
	else _memory[SPSSHDefaultKeyPathsKey] = object;
}

- (NSArray<NSString *> *)paths
{
	@synchronized (self) {
		NSMutableArray *paths = [NSMutableArray array];
		id saved = [self _savedObject];
		if ([saved isKindOfClass:[NSArray class]]) {
			for (id path in saved) {
				if (![path isKindOfClass:[NSString class]] || ![(NSString *)path length]) continue;
				NSString *expanded = [(NSString *)path stringByExpandingTildeInPath];
				if (![paths containsObject:expanded]) [paths addObject:expanded];
			}
		}
		return paths;
	}
}

static NSArray *SPSSHNormalized(NSArray *paths)
{
	NSMutableArray *out = [NSMutableArray array];
	for (NSString *path in paths) {
		if (![path isKindOfClass:[NSString class]] || !path.length) continue;
		NSString *expanded = [path stringByExpandingTildeInPath];
		if (![out containsObject:expanded]) [out addObject:expanded];
	}
	return out;
}

- (void)noteKeysChanged
{
	dispatch_block_t post = ^{ [[NSNotificationCenter defaultCenter] postNotificationName:SPSSHDefaultKeysDidChangeNotification object:self]; };
	if ([NSThread isMainThread]) post(); else dispatch_async(dispatch_get_main_queue(), post);
}

- (void)_store:(NSArray *)paths
{
	[self _saveObject:paths];
	dispatch_block_t post = ^{ [[NSNotificationCenter defaultCenter] postNotificationName:SPSSHDefaultKeysDidChangeNotification object:self]; };
	if ([NSThread isMainThread]) post(); else dispatch_async(dispatch_get_main_queue(), post);
}

- (void)setPaths:(NSArray<NSString *> *)paths
{
	@synchronized (self) {
		NSArray *normalized = SPSSHNormalized(paths);
		if (![normalized isEqualToArray:self.paths]) [self _store:normalized];
	}
}

- (BOOL)setPaths:(NSArray<NSString *> *)paths ifUnchangedSince:(NSArray<NSString *> *)readPaths
{
	@synchronized (self) {
		if (![self.paths isEqualToArray:SPSSHNormalized(readPaths)]) return NO;
		[self setPaths:paths];
		return YES;
	}
}

- (BOOL)addPath:(NSString *)path
{
	@synchronized (self) {
		NSString *expanded = [path stringByExpandingTildeInPath];
		NSArray *paths = self.paths;
		if (!expanded.length || [paths containsObject:expanded]) return NO;
		[self _store:[paths arrayByAddingObject:expanded]];
		return YES;
	}
}

- (void)removePath:(NSString *)path
{
	@synchronized (self) {
		NSMutableArray *paths = [self.paths mutableCopy];
		NSString *expanded = [path stringByExpandingTildeInPath];
		if (![paths containsObject:expanded]) return;
		[paths removeObject:expanded];
		[self _store:paths];
	}
}

- (void)movePath:(NSString *)path toIndex:(NSUInteger)index
{
	@synchronized (self) {
		NSMutableArray *paths = [self.paths mutableCopy];
		NSString *expanded = [path stringByExpandingTildeInPath];
		NSUInteger from = [paths indexOfObject:expanded];
		if (from == NSNotFound) return;
		[paths removeObjectAtIndex:from];
		[paths insertObject:expanded atIndex:MIN(index, paths.count)];
		if (![paths isEqualToArray:self.paths]) [self _store:paths];
	}
}

+ (NSArray<NSString *> *)standardIdentityPathsInDirectory:(NSString *)directory
{
	NSMutableArray *paths = [NSMutableArray array];
	for (NSString *name in @[@"id_rsa", @"id_ecdsa", @"id_ecdsa_sk", @"id_ed25519", @"id_ed25519_sk", @"id_xmss", @"id_dsa"]) {
		[paths addObject:[directory stringByAppendingPathComponent:name]];
	}
	return paths;
}

+ (NSArray<NSString *> *)identityFilesForKeyFile:(NSString *)keyFile defaultKeys:(NSArray<NSString *> *)defaultKeys standardIdentities:(NSArray<NSString *> *)standardIdentities
{
	if (keyFile.length) return @[[keyFile stringByExpandingTildeInPath]];

	NSFileManager *fm = [NSFileManager defaultManager];
	NSMutableArray *files = [NSMutableArray array];
	for (NSString *path in defaultKeys) {
		NSString *expanded = [path stringByExpandingTildeInPath];
		if ([fm fileExistsAtPath:expanded] && ![files containsObject:expanded]) [files addObject:expanded];
	}
	if (!files.count) return @[];
	for (NSString *path in standardIdentities) {
		if ([fm fileExistsAtPath:path] && ![files containsObject:path]) [files addObject:path];
	}
	return files;
}

- (NSArray<NSString *> *)identityFilesForKeyFile:(NSString *)keyFile
{
	return [[self class] identityFilesForKeyFile:keyFile defaultKeys:self.paths standardIdentities:[[self class] standardIdentityPathsInDirectory:_sshDirectory]];
}

+ (BOOL)isPrivateKeyFileAtPath:(NSString *)path
{
	NSString *resolved = [[path stringByExpandingTildeInPath] stringByResolvingSymlinksInPath];
	NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:resolved error:NULL];
	if (![attrs.fileType isEqualToString:NSFileTypeRegular] || attrs.fileSize == 0 || attrs.fileSize > 64 * 1024) return NO;
	NSData *data = [NSData dataWithContentsOfFile:resolved];
	return data && [data rangeOfData:[@"PRIVATE KEY" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

@end
