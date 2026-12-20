//
//  SPSyncKeyFiles.m
//  Sequel Plus
//

#import "SPSyncKeyFiles.h"
#import <fcntl.h>
#import <unistd.h>

const NSUInteger SPSyncKeyFileMaxBytes = 64 * 1024;

static NSString * const SPKeyFilesEnabledKey = @"sshKeyLocationEnabled";
static NSString * const SPKeyFilesMySQLPathKey = @"sshKeyLocation";
static NSString * const SPKeyFilesPostgresPathKey = @"sshKeyPath";

/// open(O_EXCL, 0600) + write + fsync + close; the file never exists with wider permissions.
static BOOL SPKeyFilesWritePrivate(NSString *path, NSData *data)
{
	int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
	if (fd < 0) return NO;
	const uint8_t *bytes = data.bytes;
	size_t left = data.length;
	BOOL ok = YES;
	while (left > 0) {
		ssize_t n = write(fd, bytes, left);
		if (n <= 0) { ok = NO; break; }
		bytes += n; left -= (size_t)n;
	}
	if (ok && fsync(fd) != 0) ok = NO;
	if (close(fd) != 0) ok = NO;
	if (!ok) unlink(path.fileSystemRepresentation);
	return ok;
}

@implementation SPSyncKeyFiles
{
	NSURL *_directory;
}

- (instancetype)initWithKeysDirectory:(NSURL *)directory
{
	if ((self = [super init])) _directory = [directory copy];
	return self;
}

- (nullable NSDictionary *)payloadForKeyPath:(NSString *)path passphrase:(NSString *)passphrase
{
	NSString *expanded = [path stringByExpandingTildeInPath];
	NSData *data = [self readKeyAtPath:expanded];
	if (!data.length) return nil;
	return @{@"schema": @1, @"name": expanded.lastPathComponent, @"macPath": expanded,
	         @"content": [data base64EncodedStringWithOptions:0], @"passphrase": passphrase ?: @""};
}

- (BOOL)path:(NSString *)path holdsKeyOfPayload:(NSDictionary *)payload
{
	NSData *content = [self contentOfPayload:payload];
	NSString *expanded = [path stringByExpandingTildeInPath];
	if (!content || !expanded.length) return NO;
	NSData *existing = [self readKeyAtPath:expanded];
	return existing && [existing isEqualToData:content];
}

/// The file's bytes (following symlinks) when it is a regular file of at most SPSyncKeyFileMaxBytes (never a directory, device or pipe), else nil.
- (NSData *)readKeyAtPath:(NSString *)path
{
	if (!path.length) return nil;
	path = [path stringByResolvingSymlinksInPath]; // a symlinked key (~/.ssh/id_ed25519 -> dotfiles) is its target
	NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
	if (!attrs || ![attrs.fileType isEqualToString:NSFileTypeRegular] || attrs.fileSize > SPSyncKeyFileMaxBytes) return nil;
	NSData *data = [NSData dataWithContentsOfFile:path options:0 error:NULL];
	return data.length <= SPSyncKeyFileMaxBytes ? data : nil;
}

- (NSData *)contentOfPayload:(NSDictionary *)payload
{
	NSString *b64 = [payload[@"content"] isKindOfClass:[NSString class]] ? payload[@"content"] : nil;
	NSData *data = b64 ? [[NSData alloc] initWithBase64EncodedString:b64 options:0] : nil;
	return (data.length && data.length <= SPSyncKeyFileMaxBytes) ? data : nil;
}

- (nullable NSString *)localPathForPayload:(NSDictionary *)payload
{
	NSData *content = [self contentOfPayload:payload];
	if (!content) return nil;

	NSString *macPath = [payload[@"macPath"] isKindOfClass:[NSString class]] ? [payload[@"macPath"] stringByExpandingTildeInPath] : nil;
	if (macPath.length && [self path:macPath holdsKeyOfPayload:payload]) return macPath;

	NSString *name = [payload[@"name"] isKindOfClass:[NSString class]] ? [payload[@"name"] lastPathComponent] : @"";
	name = [name stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
	if (!name.length || [name isEqualToString:@"."] || [name isEqualToString:@".."]) name = @"key";

	NSFileManager *fm = [NSFileManager defaultManager];
	if (![fm createDirectoryAtURL:_directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @(0700)} error:NULL]) return nil;
	[fm setAttributes:@{NSFilePosixPermissions: @(0700)} ofItemAtPath:_directory.path error:NULL];

	for (NSUInteger n = 1; n < 1000; n++) {
		NSString *candidate = [_directory.path stringByAppendingPathComponent:(n == 1 ? name : [NSString stringWithFormat:@"%@-%lu", name, (unsigned long)n])];
		if ([fm fileExistsAtPath:candidate]) {
			if ([[self readKeyAtPath:candidate] isEqualToData:content]) return candidate; // already written earlier
			continue;
		}
		if (SPKeyFilesWritePrivate(candidate, content)) return candidate;
		if (![fm fileExistsAtPath:candidate]) return nil; // not a name clash: the write itself failed
	}
	return nil;
}

#pragma mark - Favorites

+ (NSArray<NSString *> *)keyPathFieldNames { return @[SPKeyFilesMySQLPathKey, SPKeyFilesPostgresPathKey]; }

+ (BOOL)isPostgres:(NSDictionary *)favorite
{
	id engine = favorite[@"engine"];
	return [engine isKindOfClass:[NSString class]] && [(NSString *)engine caseInsensitiveCompare:@"postgresql"] == NSOrderedSame;
}

+ (nullable NSString *)keyPathForFavorite:(NSDictionary *)favorite
{
	id path;
	if ([self isPostgres:favorite]) {
		path = favorite[SPKeyFilesPostgresPathKey];
	} else {
		id enabled = favorite[SPKeyFilesEnabledKey];
		if (![enabled respondsToSelector:@selector(boolValue)] || ![enabled boolValue]) return nil;
		path = favorite[SPKeyFilesMySQLPathKey];
	}
	if (![path isKindOfClass:[NSString class]] || ![(NSString *)path length]) return nil;
	return [(NSString *)path stringByExpandingTildeInPath];
}

+ (NSDictionary *)favorite:(NSDictionary *)favorite withKeyPath:(NSString *)path
{
	NSMutableDictionary *copy = [favorite mutableCopy];
	if ([self isPostgres:favorite]) {
		copy[SPKeyFilesPostgresPathKey] = path;
	} else {
		copy[SPKeyFilesEnabledKey] = @YES;
		copy[SPKeyFilesMySQLPathKey] = path;
	}
	return copy;
}

@end
