//
//  SPSyncState.m
//  Sequel Plus
//

#import "SPSyncState.h"
#import "SPSyncCrypto.h"
#if TARGET_OS_IPHONE
#import "SPSequelPlusMigration.h"
#else
#import "SPFileManagerAdditions.h"
#endif
#import "SPConstants.h"
#import <fcntl.h>
#import <unistd.h>

static NSString *const SPSyncStateFileName = @"state.sps";
static NSString *const SPSyncStateAAD = @"state";
static NSString *const SPSyncJournalFileName = @"secrets-journal.sps";
static NSString *const SPSyncJournalAAD = @"secrets-journal";

static NSMutableDictionary *SPSyncMutableDictionary(id value)
{
	return [value isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)value mutableCopy] : [NSMutableDictionary dictionary];
}

static NSString *SPSyncString(id value)
{
	return [value isKindOfClass:[NSString class]] ? value : nil;
}

static BOOL SPSyncMakePrivateDirectory(NSURL *dir, NSError **error)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @(0700)} error:error]) return NO;
	// An already existing directory keeps its mode; force it private.
	return [fm setAttributes:@{NSFilePosixPermissions: @(0700)} ofItemAtPath:dir.path error:error];
}

/// open(O_EXCL, 0600) + write + fsync + close; the file never exists with wider permissions.
static BOOL SPSyncWritePrivateFile(NSString *path, NSData *data, NSError **error)
{
	int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
	if (fd < 0) {
		if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
		return NO;
	}
	const uint8_t *bytes = data.bytes;
	size_t left = data.length;
	BOOL ok = YES;
	while (left > 0) {
		ssize_t n = write(fd, bytes, left);
		if (n < 0) { if (errno == EINTR) continue; ok = NO; break; }
		bytes += n; left -= (size_t)n;
	}
	if (ok && fsync(fd) != 0) ok = NO;
	int savedErrno = errno;
	if (close(fd) != 0 && ok) { ok = NO; savedErrno = errno; }
	if (!ok) {
		if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:savedErrno userInfo:nil];
		unlink(path.fileSystemRepresentation);
	}
	return ok;
}

@implementation SPSyncState {
	NSURL *_directory;
	NSData *_vaultKey;
	NSUInteger _journalGeneration; // journal writes so far (under secretsLock)
}

+ (NSURL *)defaultDirectory:(NSError **)error
{
#if TARGET_OS_IPHONE
	// Sequel Plus for iPad: …/Application Support/Sequel Plus/Data/Sync (SPFileManagerAdditions is the Mac's)
	NSFileManager *fm = [NSFileManager defaultManager];
	NSURL *support = [fm URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:error];
	if (!support) return nil;
	NSURL *data = [[support URLByAppendingPathComponent:SPSequelPlusSupportFolderName isDirectory:YES] URLByAppendingPathComponent:SPDataSupportFolder isDirectory:YES];
	if (![fm createDirectoryAtURL:data withIntermediateDirectories:YES attributes:nil error:error]) return nil;
	NSURL *dir = [data URLByAppendingPathComponent:@"Sync" isDirectory:YES];
	return SPSyncMakePrivateDirectory(dir, error) ? dir : nil;
#else
	NSString *base = [[NSFileManager defaultManager] applicationSupportDirectoryForSubDirectory:SPDataSupportFolder createIfNotExists:YES error:error];
	if (!base) return nil;
	NSURL *dir = [NSURL fileURLWithPath:[base stringByAppendingPathComponent:@"Sync"] isDirectory:YES];
	return SPSyncMakePrivateDirectory(dir, error) ? dir : nil;
#endif
}

- (instancetype)initWithDirectory:(NSURL *)directory vaultKey:(NSData *)vaultKey
{
	if ((self = [super init])) {
		_directory = directory;
		_vaultKey = [vaultKey copy];
		_items = [NSMutableDictionary dictionary];
		_itemIDByLocalKey = [NSMutableDictionary dictionary];
		_itemIDByScriptKey = [NSMutableDictionary dictionary];
		_itemIDByKeyPath = [NSMutableDictionary dictionary];
		_keyPathsStripped = @{};
		_defaultKeyItemIDs = @[];
		_secrets = [NSMutableDictionary dictionary];
		_unreadableKeychainFavorites = @[];
		_secretsLock = [NSObject new];
	}
	return self;
}

- (NSURL *)fileURL
{
	return [_directory URLByAppendingPathComponent:SPSyncStateFileName];
}

- (NSURL *)journalURL
{
	return [_directory URLByAppendingPathComponent:SPSyncJournalFileName];
}

/// Sealed JSON written to a 0600 temp file, fsynced and renamed over url.
- (BOOL)writeSealed:(NSDictionary *)d aad:(NSString *)aad to:(NSURL *)url prefix:(NSString *)prefix error:(NSError **)error
{
	if (![NSJSONSerialization isValidJSONObject:d]) {
		if (error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorMalformedSealedValue userInfo:@{NSLocalizedDescriptionKey: @"The sync state can't be stored as JSON."}];
		return NO;
	}
	NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:error];
	if (!json) return NO;
	NSString *sealed = [SPSyncCrypto sealData:json key:_vaultKey aad:aad nonce:nil];
	if (!sealed) {
		if (error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorDecryptionFailed userInfo:@{NSLocalizedDescriptionKey: @"The sync state couldn't be encrypted."}];
		return NO;
	}
	if (!SPSyncMakePrivateDirectory(_directory, error)) return NO;

	// Temp file created O_EXCL 0600, fsynced, then renamed over the target (atomic).
	NSString *tmp = [[_directory path] stringByAppendingPathComponent:[NSString stringWithFormat:@".%@-%@.tmp", prefix, [[NSUUID UUID] UUIDString]]];
	if (!SPSyncWritePrivateFile(tmp, [sealed dataUsingEncoding:NSUTF8StringEncoding], error)) return NO;
	if (rename([tmp fileSystemRepresentation], [url.path fileSystemRepresentation]) != 0) {
		if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
		[[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
		return NO;
	}
	return YES;
}

- (NSDictionary *)openSealedFileAt:(NSURL *)url aad:(NSString *)aad error:(NSError **)error
{
	NSData *raw = [NSData dataWithContentsOfURL:url options:0 error:error];
	if (!raw) return nil;
	NSString *sealed = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
	NSData *json = sealed ? [SPSyncCrypto openSealed:[sealed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
	                                              key:_vaultKey aad:aad error:error] : nil;
	id obj = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
	return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

- (void)journalSecretsLocked
{
	_journalGeneration++;
	NSError *error = nil;
	if (![self writeSealed:@{@"secrets": [_secrets copy] ?: @{}} aad:SPSyncJournalAAD to:[self journalURL] prefix:@"journal" error:&error]) {
		NSLog(@"Sync couldn't record a password change on disk: %@", error.localizedDescription);
	}
}

/// A journal left by a run that ended before its state save: its secrets are newer than the state file's.
- (void)applyJournal
{
	NSDictionary *journal = [self openSealedFileAt:[self journalURL] aad:SPSyncJournalAAD error:NULL];
	if (![journal[@"secrets"] isKindOfClass:[NSDictionary class]]) return;
	NSMutableDictionary *secrets = [NSMutableDictionary dictionary];
	[(NSDictionary *)journal[@"secrets"] enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
		if ([key isKindOfClass:[NSString class]] && [obj isKindOfClass:[NSString class]]) secrets[key] = obj;
	}];
	@synchronized (_secretsLock) { _secrets = secrets; }
}

+ (instancetype)stateInDirectory:(NSURL *)directory vaultKey:(NSData *)vaultKey error:(NSError **)error
{
	SPSyncState *state = [[self alloc] initWithDirectory:directory vaultKey:vaultKey];
	NSError *readError = nil;
	NSData *raw = [NSData dataWithContentsOfURL:[state fileURL] options:0 error:&readError];
	if (!raw) {
		// Only a missing file is a fresh state; any other failure must not lead to overwriting the real file.
		BOOL missing = ([readError.domain isEqualToString:NSCocoaErrorDomain] && (readError.code == NSFileReadNoSuchFileError || readError.code == NSFileNoSuchFileError))
			|| ([readError.domain isEqualToString:NSPOSIXErrorDomain] && readError.code == ENOENT);
		if (missing) { [state applyJournal]; return state; }
		if (error) *error = readError ?: [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
		return nil;
	}
	SPSyncMakePrivateDirectory(directory, NULL);

	NSString *sealed = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
	NSData *json = sealed ? [SPSyncCrypto openSealed:[sealed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
	                                              key:vaultKey aad:SPSyncStateAAD error:error] : nil;
	if (!json) {
		if (error && !*error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorMalformedSealedValue userInfo:@{NSLocalizedDescriptionKey: @"The sync state file is not valid."}];
		return nil;
	}
	id obj = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
	if (![obj isKindOfClass:[NSDictionary class]]) {
		if (error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorMalformedSealedValue userInfo:@{NSLocalizedDescriptionKey: @"The sync state file is not valid."}];
		return nil;
	}
	NSDictionary *d = obj;
	state.serverURL = SPSyncString(d[@"serverURL"]);
	state.email = SPSyncString(d[@"email"]);
	state.accountID = SPSyncString(d[@"accountID"]);
	state.deviceID = SPSyncString(d[@"deviceID"]);
	state.vaultGeneration = [d[@"vaultGeneration"] longLongValue];
	state.accountVersion = [d[@"accountVersion"] longLongValue];
	state.syncPasswords = [d[@"syncPasswords"] boolValue];
	state.syncQueryScripts = [d[@"syncQueryScripts"] boolValue];
	state.syncQueryFavorites = [d[@"syncQueryFavorites"] boolValue];
	state.scriptsEpoch = SPSyncString(d[@"scriptsEpoch"]);
	state.favoritesEpoch = SPSyncString(d[@"favoritesEpoch"]);
	state.firstSyncDone = [d[@"firstSyncDone"] boolValue];
	state.lastSyncAt = [d[@"lastSyncAt"] longLongValue];
	state.lastError = SPSyncString(d[@"lastError"]);
	state.paused = [d[@"paused"] boolValue];
	state.needsSignIn = [d[@"needsSignIn"] boolValue];
	state.keychainCleanupPending = [d[@"keychainCleanupPending"] boolValue];
	state.localChangesPending = [d[@"localChangesPending"] boolValue];
	state.items = SPSyncMutableDictionary(d[@"items"]);
	state.itemIDByLocalKey = SPSyncMutableDictionary(d[@"itemIDByLocalKey"]);
	state.itemIDByScriptKey = SPSyncMutableDictionary(d[@"itemIDByScriptKey"]);
	state.itemIDByKeyPath = SPSyncMutableDictionary(d[@"itemIDByKeyPath"]);
	state.keyPathsStripped = [d[@"keyPathsStripped"] isKindOfClass:[NSDictionary class]] ? d[@"keyPathsStripped"] : @{};
	state.defaultKeyItemIDs = [d[@"defaultKeyItemIDs"] isKindOfClass:[NSArray class]] ? d[@"defaultKeyItemIDs"] : @[];
	state.secrets = SPSyncMutableDictionary(d[@"secrets"]);
	state.unreadableKeychainFavorites = [d[@"unreadableKeychainFavorites"] isKindOfClass:[NSArray class]] ? d[@"unreadableKeychainFavorites"] : @[];
	state.pendingChoice = [d[@"pendingChoice"] isKindOfClass:[NSDictionary class]] ? d[@"pendingChoice"] : nil;
	if (!d[@"syncQueryFavorites"]) {
		// Saved by a build without query favorites sync: the account's choice as last synced (its settings item's base)
		for (NSDictionary *entry in state.items.allValues) {
			if (![entry isKindOfClass:[NSDictionary class]] || ![entry[@"kind"] isEqual:@"settings"]) continue;
			NSDictionary *base = [entry[@"base"] isKindOfClass:[NSDictionary class]] ? entry[@"base"] : nil;
			state.syncQueryFavorites = [base[@"syncQueryFavorites"] boolValue];
		}
	}
	[state applyJournal];
	return state;
}

- (BOOL)save:(NSError **)error
{
	NSMutableDictionary *d = [NSMutableDictionary dictionary];
	if (_serverURL) d[@"serverURL"] = _serverURL;
	if (_email) d[@"email"] = _email;
	if (_accountID) d[@"accountID"] = _accountID;
	if (_deviceID) d[@"deviceID"] = _deviceID;
	if (_lastError) d[@"lastError"] = _lastError;
	d[@"vaultGeneration"] = @(_vaultGeneration);
	d[@"accountVersion"] = @(_accountVersion);
	d[@"syncPasswords"] = @(_syncPasswords);
	d[@"syncQueryScripts"] = @(_syncQueryScripts);
	d[@"syncQueryFavorites"] = @(_syncQueryFavorites);
	if (_scriptsEpoch) d[@"scriptsEpoch"] = _scriptsEpoch;
	if (_favoritesEpoch) d[@"favoritesEpoch"] = _favoritesEpoch;
	d[@"firstSyncDone"] = @(_firstSyncDone);
	d[@"lastSyncAt"] = @(_lastSyncAt);
	d[@"paused"] = @(_paused);
	d[@"needsSignIn"] = @(_needsSignIn);
	d[@"keychainCleanupPending"] = @(_keychainCleanupPending);
	d[@"localChangesPending"] = @(_localChangesPending);
	d[@"items"] = _items;
	d[@"itemIDByLocalKey"] = _itemIDByLocalKey;
	d[@"itemIDByScriptKey"] = _itemIDByScriptKey;
	d[@"itemIDByKeyPath"] = _itemIDByKeyPath;
	d[@"keyPathsStripped"] = _keyPathsStripped ?: @{};
	d[@"defaultKeyItemIDs"] = _defaultKeyItemIDs ?: @[];
	if (_pendingChoice) d[@"pendingChoice"] = _pendingChoice;
	// SPSyncPasswordRouter changes these from other threads under @synchronized(secretsLock)
	NSUInteger generation;
	@synchronized (_secretsLock) {
		d[@"secrets"] = [_secrets copy];
		d[@"unreadableKeychainFavorites"] = [_unreadableKeychainFavorites copy] ?: @[];
		generation = _journalGeneration;
	}
	if (![self writeSealed:d aad:SPSyncStateAAD to:[self fileURL] prefix:@"state" error:error]) return NO;
	// The state file now holds every journaled change made before the snapshot: the journal goes, unless a change was
	// journaled since (then it stays, and holds the newer secrets)
	@synchronized (_secretsLock) {
		if (_journalGeneration == generation) unlink([[self journalURL].path fileSystemRepresentation]);
	}
	return YES;
}

- (void)deleteFromDisk
{
	[[NSFileManager defaultManager] removeItemAtURL:[self fileURL] error:nil];
	[[NSFileManager defaultManager] removeItemAtURL:[self journalURL] error:nil];
}

@end

#pragma mark -

@implementation SPSyncBackups {
	NSURL *_directory;
	long long _lastStamp;
}

static const NSUInteger SPSyncBackupsKept = 10;

- (instancetype)initWithDirectory:(NSURL *)directory
{
	if ((self = [super init])) _directory = directory;
	return self;
}

static NSString *SPSyncSafeName(NSString *name)
{
	NSString *s = [[name componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/:\\\0"]] componentsJoinedByString:@"_"];
	return s.length ? s : @"backup";
}

/// "<name>-<13+ digit ms stamp, strictly increasing>" so names sort by time.
- (NSString *)nextBaseNameForPrefix:(NSString *)prefix
{
	long long now = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
	if (now <= _lastStamp) now = _lastStamp + 1;
	_lastStamp = now;
	return [NSString stringWithFormat:@"%@-%016lld", SPSyncSafeName(prefix), now];
}

- (void)pruneForPrefix:(NSString *)prefix
{
	NSString *head = [SPSyncSafeName(prefix) stringByAppendingString:@"-"];
	NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:_directory.path error:nil];
	NSMutableArray *mine = [NSMutableArray array];
	for (NSString *n in names) {
		if (![n hasPrefix:head]) continue;
		NSString *rest = [[n substringFromIndex:head.length] stringByDeletingPathExtension];
		if (rest.length < 13 || [rest rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound) continue;
		[mine addObject:n];
	}
	[mine sortUsingSelector:@selector(compare:)];
	while (mine.count > SPSyncBackupsKept) {
		[[NSFileManager defaultManager] removeItemAtPath:[_directory.path stringByAppendingPathComponent:mine[0]] error:nil];
		[mine removeObjectAtIndex:0];
	}
}

- (BOOL)ensureDirectory
{
	return SPSyncMakePrivateDirectory(_directory, NULL);
}

// Called from the engine's queue and the main thread (the Query editor's autosaver): one backup at a time, so the
// strictly increasing stamps and the pruning never race.
- (BOOL)backupFile:(NSURL *)file prefix:(NSString *)prefix
{
	@synchronized (self) { return [self locked_backupFile:file prefix:prefix]; }
}

- (BOOL)backupText:(NSString *)text name:(NSString *)name
{
	@synchronized (self) { return [self locked_backupText:text name:name]; }
}

- (BOOL)locked_backupFile:(NSURL *)file prefix:(NSString *)prefix
{
	if (![self ensureDirectory]) return NO;
	NSString *ext = file.pathExtension;
	NSString *name = [self nextBaseNameForPrefix:prefix];
	if (ext.length) name = [name stringByAppendingPathExtension:ext];
	NSURL *dest = [_directory URLByAppendingPathComponent:name];
	NSData *content = [NSData dataWithContentsOfURL:file];
	if (!content || !SPSyncWritePrivateFile(dest.path, content, NULL)) return NO;
	[self pruneForPrefix:prefix];
	return YES;
}

- (BOOL)locked_backupText:(NSString *)text name:(NSString *)name
{
	if (![self ensureDirectory]) return NO;
	NSString *file = [[self nextBaseNameForPrefix:name] stringByAppendingPathExtension:@"txt"];
	NSString *path = [_directory.path stringByAppendingPathComponent:file];
	if (!SPSyncWritePrivateFile(path, [text dataUsingEncoding:NSUTF8StringEncoding], NULL)) return NO;
	[self pruneForPrefix:name];
	return YES;
}

@end
