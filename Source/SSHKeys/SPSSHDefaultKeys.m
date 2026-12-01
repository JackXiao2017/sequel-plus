//
//  SPSSHDefaultKeys.m
//  Sequel Plus
//

#import "SPSSHDefaultKeys.h"
#import "SPSequelPlusMigration.h"
#import "SPSyncKeyFiles.h"
#import "SPKeychain.h"
#import <sys/stat.h>

NSString * const SPSSHDefaultKeysDidChangeNotification = @"SPSSHDefaultKeysDidChange";

static NSString * const SPSSHDefaultKeyPathsKey = @"SPSSHDefaultKeyPaths";
static NSString * const SPSSHKeysMigratedKey = @"SPSSHKeysMigrated";

@implementation SPSSHDefaultKeys
{
	NSUserDefaults *_defaults;           // nil: kept in _memory (the app under tests)
	NSMutableDictionary *_memory;
	NSString *_sshDirectory;
	NSString *_keysDirectory;
}

@synthesize keysDirectory = _keysDirectory;
@synthesize sshDirectory = _sshDirectory;

+ (instancetype)sharedKeys
{
	static SPSSHDefaultKeys *shared = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		if (SPSequelPlusIsRunningTests()) {
			// Tests never read or write the owner's keys, list or ~/.ssh: an empty list kept in memory, a temp folder
			NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"SPSSHDefaultKeys-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
			shared = [[self alloc] initWithDefaults:nil sshDirectory:[temp stringByAppendingPathComponent:@"no-ssh"] keysDirectory:[temp stringByAppendingPathComponent:@"SSH Keys"]];
		} else {
			NSURL *support = [[SPSequelPlusApplicationSupportURL() URLByAppendingPathComponent:SPSequelPlusSupportFolderName isDirectory:YES] URLByAppendingPathComponent:@"Data" isDirectory:YES];
			shared = [[self alloc] initWithDefaults:[NSUserDefaults standardUserDefaults] sshDirectory:[NSHomeDirectory() stringByAppendingPathComponent:@".ssh"]
			                          keysDirectory:[[support URLByAppendingPathComponent:@"SSH Keys" isDirectory:YES] path]];
		}
	});
	return shared;
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults sshDirectory:(NSString *)sshDirectory keysDirectory:(NSString *)keysDirectory
{
	if ((self = [super init])) {
		_defaults = defaults;
		_memory = defaults ? nil : [NSMutableDictionary dictionary];
		_sshDirectory = [sshDirectory copy];
		_keysDirectory = [[keysDirectory stringByStandardizingPath] copy];
	}
	return self;
}

- (BOOL)hasSavedList
{
	@synchronized (self) { return [[self _savedObject] isKindOfClass:[NSArray class]]; }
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

- (id)_object:(NSString *)key
{
	return _defaults ? [_defaults objectForKey:key] : _memory[key];
}

- (void)_setObject:(id)object forKey:(NSString *)key
{
	if (_defaults) [_defaults setObject:object forKey:key];
	else _memory[key] = object;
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
		if (![self hasSavedList] || ![normalized isEqualToArray:self.paths]) [self _store:normalized]; // an emptied list is a list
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

#pragma mark - The keys in the folder

- (BOOL)isManagedPath:(NSString *)path
{
	NSString *standard = [[path stringByExpandingTildeInPath] stringByStandardizingPath];
	return [[standard stringByDeletingLastPathComponent] isEqualToString:_keysDirectory];
}

- (NSArray<NSString *> *)allKeyPaths
{
	NSMutableArray *paths = [NSMutableArray array];
	NSFileManager *fm = [NSFileManager defaultManager];
	for (NSString *name in [fm contentsOfDirectoryAtPath:_keysDirectory error:NULL] ?: @[]) {
		if ([name hasPrefix:@"."] || [name.pathExtension isEqualToString:@"pub"]) continue;
		NSString *path = [_keysDirectory stringByAppendingPathComponent:name];
		BOOL directory = NO;
		if ([fm fileExistsAtPath:path isDirectory:&directory] && !directory) [paths addObject:path];
	}
	return paths;
}

- (NSArray<NSString *> *)otherKeyPaths
{
	NSArray *defaults = self.paths;
	NSMutableArray *others = [NSMutableArray array];
	for (NSString *path in [self allKeyPaths]) if (![defaults containsObject:path]) [others addObject:path];
	[others sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) { return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent]; }];
	return others;
}

- (NSString *)importKeyFileAtPath:(NSString *)sourcePath error:(NSError **)error
{
	NSString *source = [[sourcePath stringByExpandingTildeInPath] stringByStandardizingPath];
	if ([self isManagedPath:source] && [[NSFileManager defaultManager] fileExistsAtPath:source]) return source;
	if (![[self class] isPrivateKeyFileAtPath:source]) {
		if (error) *error = [NSError errorWithDomain:@"SPSSHKeys" code:1 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:NSLocalizedString(@"“%@” isn't a private key file.", @"ssh keys: not a key"), source.lastPathComponent]}];
		return nil;
	}
	NSData *content = [NSData dataWithContentsOfFile:[source stringByResolvingSymlinksInPath]];
	NSFileManager *fm = [NSFileManager defaultManager];

	@synchronized (self) {
		// The same key already in the folder is that key
		for (NSString *path in [self allKeyPaths]) {
			if ([[NSData dataWithContentsOfFile:path] isEqualToData:content]) return path;
		}
		if (![fm createDirectoryAtPath:_keysDirectory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @(0700)} error:error]) return nil;
		[fm setAttributes:@{NSFilePosixPermissions: @(0700)} ofItemAtPath:_keysDirectory error:NULL];
		NSString *name = source.lastPathComponent.length ? source.lastPathComponent : @"key";
		for (NSUInteger n = 1; n < 1000; n++) {
			NSString *candidate = [_keysDirectory stringByAppendingPathComponent:(n == 1 ? name : [NSString stringWithFormat:@"%@-%lu", name, (unsigned long)n])];
			if ([fm fileExistsAtPath:candidate]) continue;
			if (![content writeToFile:candidate options:NSDataWritingAtomic error:error]) return nil;
			chmod(candidate.fileSystemRepresentation, 0600);
			[self noteKeysChanged];
			return candidate;
		}
	}
	if (error) *error = [NSError errorWithDomain:@"SPSSHKeys" code:2 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"The key couldn't be copied.", @"ssh keys: copy failed")}];
	return nil;
}

- (BOOL)deleteKeyAtPath:(NSString *)path
{
	NSString *expanded = [[path stringByExpandingTildeInPath] stringByStandardizingPath];
	[self removePath:expanded];
	if (![self isManagedPath:expanded]) return NO; // never a file outside the folder
	BOOL removed = [[NSFileManager defaultManager] removeItemAtPath:expanded error:NULL];
	[self noteKeysChanged];
	return removed;
}

#pragma mark - Moving keys into the folder (once)

/// The key at original copied into the folder (its saved passphrase with it), once per call (copies); nil when it
/// can't be read or copied. A key in the folder is itself.
- (NSString *)_copyIn:(NSString *)original copies:(NSMutableDictionary<NSString *, NSString *> *)copies keychain:(SPKeychain *)keychain
{
	NSString *standard = [[original stringByExpandingTildeInPath] stringByStandardizingPath];
	if ([self isManagedPath:standard]) return standard;
	if (copies[standard]) return copies[standard];
	NSString *copy = [self importKeyFileAtPath:standard error:NULL];
	if (!copy) return nil;
	copies[standard] = copy;
	NSString *passphrase = [keychain passwordExistsForName:@"SSH" account:standard] ? [keychain getPasswordForName:@"SSH" account:standard] : nil;
	if (passphrase.length && ![keychain passwordExistsForName:@"SSH" account:copy]) [keychain addPassword:passphrase forName:@"SSH" account:copy];
	return copy;
}

- (NSString *)_defaultRSAPath
{
	return [[_sshDirectory stringByAppendingPathComponent:@"id_rsa"] stringByStandardizingPath];
}

/// Calls block with each favorite (a leaf of the section's tree) and puts back what it returns.
static id SPSSHMapFavorites(id node, NSDictionary *(^block)(NSDictionary *favorite))
{
	if (![node isKindOfClass:[NSDictionary class]]) return node;
	if ([node[@"Children"] isKindOfClass:[NSArray class]]) {
		NSMutableDictionary *folder = [node mutableCopy];
		NSMutableArray *children = [NSMutableArray array];
		for (id child in node[@"Children"]) [children addObject:SPSSHMapFavorites(child, block)];
		folder[@"Children"] = children;
		return folder;
	}
	return block(node);
}

- (NSArray<NSString *> *)favoriteKeyFilesOutsideFolderInSection:(NSDictionary *)section
{
	NSMutableArray *paths = [NSMutableArray array];
	if (!section) return paths;
	SPSSHMapFavorites(section, ^NSDictionary *(NSDictionary *favorite) {
		NSString *path = [SPSyncKeyFiles keyPathForFavorite:favorite];
		NSString *standard = path ? [path stringByStandardizingPath] : nil;
		if (standard && ![self isManagedPath:standard] && [[NSFileManager defaultManager] fileExistsAtPath:standard] && ![paths containsObject:standard]) [paths addObject:standard];
		return favorite;
	});
	[paths sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) { return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent]; }];
	return paths;
}

- (NSDictionary *)convertFavoritesSection:(NSDictionary *)section keychain:(SPKeychain *)keychain notCopied:(NSArray<NSString *> **)notCopied
{
	return [self _convertFavoritesSection:section keychain:keychain copies:[NSMutableDictionary dictionary] notCopied:notCopied];
}

- (NSDictionary *)_convertFavoritesSection:(NSDictionary *)section keychain:(SPKeychain *)keychain copies:(NSMutableDictionary *)copies notCopied:(NSArray<NSString *> **)notCopied
{
	NSString *rsa = [self _defaultRSAPath];
	NSMutableArray *failed = [NSMutableArray array];
	__block BOOL usesDefaultRSA = NO;
	NSDictionary *converted = section ? SPSSHMapFavorites(section, ^NSDictionary *(NSDictionary *favorite) {
		NSString *path = [SPSyncKeyFiles keyPathForFavorite:favorite];
		if (!path) return favorite;
		NSString *standard = [path stringByStandardizingPath];
		if ([standard isEqualToString:rsa]) { // ~/.ssh/id_rsa: Default Keys, with id_rsa a Default Key
			usesDefaultRSA = YES;
			return [SPSSHDefaultKeys favoriteWithoutKeyFile:favorite];
		}
		if ([self isManagedPath:standard]) return favorite;
		NSString *copy = [self _copyIn:standard copies:copies keychain:keychain];
		if (!copy) {
			if ([[NSFileManager defaultManager] fileExistsAtPath:standard] && ![failed containsObject:standard]) [failed addObject:standard];
			return favorite; // gone, or can't be read now: left as it is
		}
		return [SPSyncKeyFiles favorite:favorite withKeyPath:copy];
	}) : nil;
	if (usesDefaultRSA) {
		NSString *copy = [self _copyIn:rsa copies:copies keychain:keychain];
		if (copy) [self addPath:copy];
		else if ([[NSFileManager defaultManager] fileExistsAtPath:rsa]) [failed addObject:rsa];
	}
	if (notCopied) *notCopied = failed;
	return [converted isEqual:section] ? nil : converted;
}

- (NSDictionary *)migrateOnceWithFavoritesSection:(NSDictionary *)section keychain:(SPKeychain *)keychain
{
	if ([[self _object:SPSSHKeysMigratedKey] boolValue]) return nil;
	NSMutableDictionary<NSString *, NSString *> *copies = [NSMutableDictionary dictionary]; // original path → copy
	NSString *rsa = [self _defaultRSAPath];

	// The Default Keys: ~/.ssh/id_rsa to start with (a list never set), every listed key copied into the folder
	NSMutableArray *defaults = [NSMutableArray array];
	NSArray *listed = [self hasSavedList] ? self.paths : ([[NSFileManager defaultManager] fileExistsAtPath:rsa] ? @[rsa] : @[]);
	for (NSString *path in listed) {
		NSString *copy = [self _copyIn:path copies:copies keychain:keychain];
		NSString *kept = copy ?: path; // a file that's gone stays listed (Missing)
		if (![defaults containsObject:kept]) [defaults addObject:kept];
	}
	[self setPaths:defaults];

	// The favorites (see -convertFavoritesSection:…)
	NSDictionary *migrated = [self _convertFavoritesSection:section keychain:keychain copies:copies notCopied:NULL];
	[self _setObject:@YES forKey:SPSSHKeysMigratedKey];
	return migrated;
}

+ (NSDictionary *)favoriteWithoutKeyFile:(NSDictionary *)favorite
{
	NSMutableDictionary *copy = [favorite mutableCopy];
	id engine = favorite[@"engine"];
	if ([engine isKindOfClass:[NSString class]] && [(NSString *)engine caseInsensitiveCompare:@"postgresql"] == NSOrderedSame) {
		[copy removeObjectForKey:@"sshKeyPath"];
	} else {
		copy[@"sshKeyLocationEnabled"] = @0;
	}
	return copy;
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
