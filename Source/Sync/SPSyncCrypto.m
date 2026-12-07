//
//  SPSyncCrypto.m
//  Sequel Plus
//
//  Compiled with -fobjc-arc.
//

#import "SPSyncCrypto.h"
#if TARGET_OS_IPHONE
#import "SequelPlus-Swift.h" // Sequel Plus for iPad: SPSyncCryptoKit.swift is compiled into the app target
#else
#import "Sequel_Plus-Swift.h"
#endif
#import <CommonCrypto/CommonCrypto.h>
#import <Security/SecRandom.h>

NSErrorDomain const SPSyncErrorDomain = @"SPSyncErrorDomain";

static NSString * const SPSyncSealedPrefix = @"v1";
static NSString * const SPSyncVaultKeyAAD = @"vault-key";
static const NSUInteger SPSyncNonceLength = 12;
static const NSUInteger SPSyncKeyLength = 32;
static const NSUInteger SPSyncMinIterations = 100000;
static const NSUInteger SPSyncMaxIterations = 10000000;

@implementation SPSyncCrypto

+ (NSUInteger)defaultIterations
{
	return 600000;
}

+ (NSString *)normalizedEmail:(NSString *)email
{
	return [[email stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
}

+ (NSData *)masterKeyForPassword:(NSString *)password email:(NSString *)email iterations:(NSUInteger)iterations
{
	// The count comes from the server: refuse a value that is too cheap to protect anything or too dear to finish
	if (iterations < SPSyncMinIterations || iterations > SPSyncMaxIterations) return nil;
	NSData *pw = [password dataUsingEncoding:NSUTF8StringEncoding];
	NSData *salt = [[self normalizedEmail:email] dataUsingEncoding:NSUTF8StringEncoding];
	NSMutableData *key = [NSMutableData dataWithLength:SPSyncKeyLength];
	int status = CCKeyDerivationPBKDF(kCCPBKDF2, pw.bytes, pw.length, salt.bytes, salt.length, kCCPRFHmacAlgSHA256,
	                                  (uint)iterations, key.mutableBytes, key.length);
	if (status != kCCSuccess) return nil;
	return key;
}

+ (NSData *)authKeyFromMasterKey:(NSData *)masterKey
{
	return [SPSyncCryptoKit hkdfWithIKM:masterKey info:[@"sequelplus-auth" dataUsingEncoding:NSUTF8StringEncoding]];
}

+ (NSData *)wrapKeyFromMasterKey:(NSData *)masterKey
{
	return [SPSyncCryptoKit hkdfWithIKM:masterKey info:[@"sequelplus-wrap" dataUsingEncoding:NSUTF8StringEncoding]];
}

#pragma mark - base64url

+ (NSString *)base64URLStringFromData:(NSData *)data
{
	NSString *s = [data base64EncodedStringWithOptions:0];
	s = [s stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
	s = [s stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
	return [s stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

+ (NSData *)dataFromBase64URLString:(NSString *)string
{
	if ([string rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"+/"]].location != NSNotFound) return nil;
	NSMutableString *s = [[string stringByReplacingOccurrencesOfString:@"=" withString:@""] mutableCopy];
	if (s.length % 4 == 1) return nil;
	[s replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, s.length)];
	[s replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, s.length)];
	while (s.length % 4) [s appendString:@"="];
	return [[NSData alloc] initWithBase64EncodedString:s options:0];
}

#pragma mark - Keys and items

+ (NSData *)newVaultKey
{
	return [self randomBytes:SPSyncKeyLength];
}

+ (NSData *)randomBytes:(NSUInteger)length
{
	NSMutableData *data = [NSMutableData dataWithLength:length];
	int status = SecRandomCopyBytes(kSecRandomDefault, length, data.mutableBytes);
	if (status != errSecSuccess) return nil;
	return data;
}

+ (NSString *)wrapVaultKey:(NSData *)vaultKey wrapKey:(NSData *)wrapKey
{
	return [self sealData:vaultKey key:wrapKey aad:SPSyncVaultKeyAAD nonce:nil];
}

+ (NSData *)unwrapVaultKey:(NSString *)wrapped wrapKey:(NSData *)wrapKey error:(NSError **)error
{
	return [self openSealed:wrapped key:wrapKey aad:SPSyncVaultKeyAAD error:error];
}

+ (NSString *)itemAADForID:(NSString *)itemID kind:(NSString *)kind
{
	return [NSString stringWithFormat:@"%@|%@", itemID, kind];
}

+ (NSString *)encryptPayload:(NSData *)plaintext vaultKey:(NSData *)vaultKey itemID:(NSString *)itemID kind:(NSString *)kind
{
	return [self sealData:plaintext key:vaultKey aad:[self itemAADForID:itemID kind:kind] nonce:nil];
}

+ (NSData *)decryptPayload:(NSString *)sealed vaultKey:(NSData *)vaultKey itemID:(NSString *)itemID kind:(NSString *)kind error:(NSError **)error
{
	return [self openSealed:sealed key:vaultKey aad:[self itemAADForID:itemID kind:kind] error:error];
}

#pragma mark - Sealing

+ (NSString *)sealData:(NSData *)data key:(NSData *)key aad:(NSString *)aad nonce:(NSData *)nonce
{
	if (!nonce) nonce = [self randomBytes:SPSyncNonceLength];
	if (!nonce) return nil;
	NSError *sealError = nil;
	NSData *combined = [SPSyncCryptoKit sealWithKey:key nonce:nonce plaintext:data aad:[aad dataUsingEncoding:NSUTF8StringEncoding] error:&sealError];
	if (!combined) return nil; // a key that isn't 32 bytes or a nonce that isn't 12
	NSData *body = [combined subdataWithRange:NSMakeRange(nonce.length, combined.length - nonce.length)];
	return [NSString stringWithFormat:@"%@.%@.%@", SPSyncSealedPrefix, [self base64URLStringFromData:nonce], [self base64URLStringFromData:body]];
}

+ (NSData *)openSealed:(NSString *)sealed key:(NSData *)key aad:(NSString *)aad error:(NSError **)error
{
	NSArray<NSString *> *parts = [sealed componentsSeparatedByString:@"."];
	NSData *nonce = parts.count == 3 ? [self dataFromBase64URLString:parts[1]] : nil;
	NSData *body = parts.count == 3 ? [self dataFromBase64URLString:parts[2]] : nil;
	if (parts.count != 3 || ![parts[0] isEqualToString:SPSyncSealedPrefix] || nonce.length != SPSyncNonceLength || body.length < 16) {
		if (error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorMalformedSealedValue
		                                    userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"The synced data is damaged (not a v1 sealed value).", @"sync: malformed ciphertext")}];
		return nil;
	}
	NSMutableData *combined = [nonce mutableCopy];
	[combined appendData:body];
	NSError *openError = nil;
	NSData *plaintext = [SPSyncCryptoKit openWithKey:key combined:combined aad:[aad dataUsingEncoding:NSUTF8StringEncoding] error:&openError];
	if (!plaintext) {
		NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:NSLocalizedString(@"The synced data couldn't be decrypted: wrong key, or it was changed.", @"sync: decryption failed") forKey:NSLocalizedDescriptionKey];
		if (openError) info[NSUnderlyingErrorKey] = openError;
		if (error) *error = [NSError errorWithDomain:SPSyncErrorDomain code:SPSyncErrorDecryptionFailed userInfo:info];
		return nil;
	}
	return plaintext;
}

@end
