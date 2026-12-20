//
//  SPSyncCredentials.m
//  Sequel Plus
//

#import "SPSyncCredentials.h"
#import "SPSyncCrypto.h"
#import <Security/Security.h>

static NSString *const SPSyncKeychainAccount = @"credentials";

static NSData *SPSyncEncodeCredentials(NSDictionary *c)
{
	NSMutableDictionary *j = [NSMutableDictionary dictionary];
	NSData *vk = c[@"vaultKey"];
	if ([vk isKindOfClass:[NSData class]]) j[@"vaultKey"] = [SPSyncCrypto base64URLStringFromData:vk];
	if ([c[@"refreshToken"] isKindOfClass:[NSString class]]) j[@"refreshToken"] = c[@"refreshToken"];
	if ([c[@"email"] isKindOfClass:[NSString class]]) j[@"email"] = c[@"email"];
	return [NSJSONSerialization dataWithJSONObject:j options:0 error:nil];
}

/// nil data → nil, nil error (no item). An item that isn't valid JSON or has no vault key → nil + SPSyncErrorDomain error.
static NSDictionary *SPSyncDecodeCredentials(NSData *data, NSError **error)
{
	if (!data) return nil;
	id j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
	NSData *vk = ([j isKindOfClass:[NSDictionary class]] && [j[@"vaultKey"] isKindOfClass:[NSString class]]) ? [SPSyncCrypto dataFromBase64URLString:j[@"vaultKey"]] : nil;
	if (!vk.length) {
		if (error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorMalformedSealedValue userInfo:@{NSLocalizedDescriptionKey: @"The stored sync credentials are unreadable."}];
		return nil;
	}
	NSMutableDictionary *c = [NSMutableDictionary dictionary];
	c[@"vaultKey"] = vk;
	if ([j[@"refreshToken"] isKindOfClass:[NSString class]]) c[@"refreshToken"] = j[@"refreshToken"];
	if ([j[@"email"] isKindOfClass:[NSString class]]) c[@"email"] = j[@"email"];
	return c;
}

static NSError *SPSyncKeychainError(OSStatus status)
{
	return [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
}

@implementation SPSyncKeychainCredentialStore

- (NSMutableDictionary *)queryForService:(NSString *)service
{
	return [@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
	          (__bridge id)kSecAttrService: service,
	          (__bridge id)kSecAttrAccount: SPSyncKeychainAccount} mutableCopy];
}

- (NSDictionary *)loadForService:(NSString *)service error:(NSError **)error
{
	NSMutableDictionary *q = [self queryForService:service];
	q[(__bridge id)kSecReturnData] = @YES;
	q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
	CFTypeRef result = NULL;
	OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &result);
	if (status == errSecItemNotFound) return nil;
	if (status != errSecSuccess) {
		if (error) *error = SPSyncKeychainError(status);
		return nil;
	}
	return SPSyncDecodeCredentials(CFBridgingRelease(result), error);
}

- (BOOL)save:(NSDictionary *)credentials forService:(NSString *)service error:(NSError **)error
{
	NSData *data = SPSyncEncodeCredentials(credentials);
	if (!data) {
		if (error) *error = SPSyncKeychainError(errSecParam);
		return NO;
	}
	NSDictionary *update = @{(__bridge id)kSecValueData: data};
	OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)[self queryForService:service], (__bridge CFDictionaryRef)update);
	if (status == errSecItemNotFound) {
		NSMutableDictionary *add = [self queryForService:service];
		add[(__bridge id)kSecValueData] = data;
		status = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
	}
	if (status != errSecSuccess) {
		if (error) *error = SPSyncKeychainError(status);
		return NO;
	}
	return YES;
}

- (BOOL)removeForService:(NSString *)service error:(NSError **)error
{
	OSStatus status = SecItemDelete((__bridge CFDictionaryRef)[self queryForService:service]);
	if (status != errSecSuccess && status != errSecItemNotFound) {
		if (error) *error = SPSyncKeychainError(status);
		return NO;
	}
	return YES;
}

@end

@implementation SPSyncInMemoryCredentialStore {
	NSMutableDictionary *_stored;
}

- (instancetype)init
{
	if ((self = [super init])) _stored = [NSMutableDictionary dictionary];
	return self;
}

- (NSDictionary *)loadForService:(NSString *)service error:(NSError **)error
{
	@synchronized (self) { return SPSyncDecodeCredentials(_stored[service], error); }
}

- (void)setRawData:(NSData *)data forService:(NSString *)service
{
	@synchronized (self) { _stored[service] = data; }
}

- (BOOL)save:(NSDictionary *)credentials forService:(NSString *)service error:(NSError **)error
{
	NSData *data = SPSyncEncodeCredentials(credentials);
	if (!data) return NO;
	@synchronized (self) { _stored[service] = data; }
	return YES;
}

- (BOOL)removeForService:(NSString *)service error:(NSError **)error
{
	@synchronized (self) { [_stored removeObjectForKey:service]; }
	return YES;
}

@end
