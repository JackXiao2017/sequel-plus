//
//  SPSyncCrypto.h
//  Sequel Plus
//
//  The sync service's client-side cryptography, byte for byte as the reference (sequel-plus-sync SyncCrypto.java and
//  testing/crypto-vectors.json):
//    masterKey = PBKDF2-HMAC-SHA256(password, lowercase(trim(email)) UTF-8, iterations, 32 bytes)
//    authKey / wrapKey = HKDF-SHA256(masterKey, empty salt, info "sequelplus-auth" / "sequelplus-wrap", 32 bytes)
//    sealed values: AES-256-GCM, 96-bit nonce, 128-bit tag, "v1.<b64url nonce>.<b64url ciphertext‖tag>" (no padding);
//    items use AAD "<id>|<kind>", the wrapped vault key AAD "vault-key".
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Errors of the sync client (crypto, API, engine).
extern __attribute__((visibility("default"))) NSErrorDomain const SPSyncErrorDomain;

/// SPSyncErrorDomain codes raised here.
typedef NS_ENUM(NSInteger, SPSyncCryptoErrorCode) {
	SPSyncErrorMalformedSealedValue = 100, // not "v1.<nonce>.<body>", bad base64url or a wrong-size nonce
	SPSyncErrorDecryptionFailed = 101,     // wrong key, wrong id/kind, or the value was changed
};

__attribute__((visibility("default")))
@interface SPSyncCrypto : NSObject

/// The default PBKDF2 iteration count (the server hands out the account's own in kdf.iterations).
+ (NSUInteger)defaultIterations;

/// lowercase(trim(email)).
+ (NSString *)normalizedEmail:(NSString *)email;

/// PBKDF2-HMAC-SHA256(password UTF-8, normalizedEmail UTF-8, iterations) → 32 bytes; nil when iterations is outside
/// 100000…10000000 (the count comes from the server) or PBKDF2 fails.
+ (nullable NSData *)masterKeyForPassword:(NSString *)password email:(NSString *)email iterations:(NSUInteger)iterations;
+ (NSData *)authKeyFromMasterKey:(NSData *)masterKey;
+ (NSData *)wrapKeyFromMasterKey:(NSData *)masterKey;

/// base64url without padding.
+ (NSString *)base64URLStringFromData:(NSData *)data;
/// Accepts base64url with or without padding; nil when malformed.
+ (nullable NSData *)dataFromBase64URLString:(NSString *)string;

/// 32 random bytes (SecRandomCopyBytes); nil if the RNG fails.
+ (nullable NSData *)newVaultKey NS_RETURNS_NOT_RETAINED;

+ (nullable NSString *)wrapVaultKey:(NSData *)vaultKey wrapKey:(NSData *)wrapKey;
+ (nullable NSData *)unwrapVaultKey:(NSString *)wrapped wrapKey:(NSData *)wrapKey error:(NSError **)error;

/// Seals with AAD "<itemID>|<kind>" and a fresh random nonce.
+ (nullable NSString *)encryptPayload:(NSData *)plaintext vaultKey:(NSData *)vaultKey itemID:(NSString *)itemID kind:(NSString *)kind;
+ (nullable NSData *)decryptPayload:(NSString *)sealed vaultKey:(NSData *)vaultKey itemID:(NSString *)itemID kind:(NSString *)kind error:(NSError **)error;

/// The "v1.…" form of AES-256-GCM over data; nil nonce = 12 random bytes (tests pass the vector nonce).
+ (nullable NSString *)sealData:(NSData *)data key:(NSData *)key aad:(NSString *)aad nonce:(nullable NSData *)nonce;
/// Opens a "v1.…" value; nil with an SPSyncErrorDomain error when it is malformed or doesn't authenticate.
+ (nullable NSData *)openSealed:(NSString *)sealed key:(NSData *)key aad:(NSString *)aad error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
