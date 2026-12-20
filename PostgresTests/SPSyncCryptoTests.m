#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncCrypto.h"

/// SPSyncCrypto against the sync service's reference vectors (PostgresTests/Fixtures/sync-crypto-vectors.json, a copy of
/// sequel-plus-sync/testing/crypto-vectors.json): every client must reproduce them byte for byte.
@interface SPSyncCryptoTests : XCTestCase
@end

@implementation SPSyncCryptoTests

static NSDictionary *SPSyncCryptoVectors(void)
{
	NSString *path = [[@__FILE__ stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Fixtures/sync-crypto-vectors.json"];
	NSData *data = [NSData dataWithContentsOfFile:path];
	if (!data) return nil;
	return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

static NSData *SPDataFromHex(NSString *hex)
{
	NSMutableData *data = [NSMutableData dataWithCapacity:hex.length / 2];
	for (NSUInteger i = 0; i + 1 < hex.length; i += 2) {
		unsigned int byte = 0;
		[[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&byte];
		uint8_t b = (uint8_t)byte;
		[data appendBytes:&b length:1];
	}
	return data;
}

static NSString *SPHexFromData(NSData *data)
{
	NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
	const uint8_t *bytes = data.bytes;
	for (NSUInteger i = 0; i < data.length; i++) [hex appendFormat:@"%02x", bytes[i]];
	return hex;
}

- (NSDictionary *)vectors
{
	NSDictionary *vectors = SPSyncCryptoVectors();
	XCTAssertNotNil(vectors, @"the vectors fixture must load");
	return vectors;
}

- (void)testKdfVectors
{
	NSArray *entries = self.vectors[@"kdf"];
	XCTAssertEqual(entries.count, 3u);
	for (NSDictionary *v in entries) {
		NSData *master = [SPSyncCrypto masterKeyForPassword:v[@"password"] email:v[@"email"] iterations:[v[@"iterations"] unsignedIntegerValue]];
		XCTAssertEqualObjects(SPHexFromData(master), v[@"masterKey"], @"%@", v[@"email"]);
		NSData *auth = [SPSyncCrypto authKeyFromMasterKey:master];
		XCTAssertEqualObjects(SPHexFromData(auth), v[@"authKey"], @"%@", v[@"email"]);
		XCTAssertEqualObjects([SPSyncCrypto base64URLStringFromData:auth], v[@"authKeyBase64"], @"%@", v[@"email"]);
		XCTAssertEqualObjects(SPHexFromData([SPSyncCrypto wrapKeyFromMasterKey:master]), v[@"wrapKey"], @"%@", v[@"email"]);
	}
	XCTAssertEqualObjects([SPSyncCrypto normalizedEmail:@"  Mixed.Case@Example.COM "], @"mixed.case@example.com");
}

- (void)testIterationsOutOfRangeReturnsNil
{
	// kdf.iterations comes from the server: out-of-range values must fail softly, never assert or hang
	XCTAssertNil([SPSyncCrypto masterKeyForPassword:@"pw" email:@"a@b.c" iterations:0]);
	XCTAssertNil([SPSyncCrypto masterKeyForPassword:@"pw" email:@"a@b.c" iterations:99999]);
	XCTAssertNil([SPSyncCrypto masterKeyForPassword:@"pw" email:@"a@b.c" iterations:20000000]);
	XCTAssertNotNil([SPSyncCrypto masterKeyForPassword:@"pw" email:@"a@b.c" iterations:100000]);
}

- (void)testVaultKeyWrapVectors
{
	NSArray *entries = self.vectors[@"vaultKeyWraps"];
	XCTAssertEqual(entries.count, 2u);
	for (NSDictionary *v in entries) {
		NSData *wrapKey = SPDataFromHex(v[@"wrapKey"]);
		NSData *vaultKey = SPDataFromHex(v[@"vaultKey"]);
		NSString *sealed = [SPSyncCrypto sealData:vaultKey key:wrapKey aad:@"vault-key" nonce:SPDataFromHex(v[@"nonce"])];
		XCTAssertEqualObjects(sealed, v[@"wrapped"]);
		NSError *error = nil;
		NSData *unwrapped = [SPSyncCrypto unwrapVaultKey:v[@"wrapped"] wrapKey:wrapKey error:&error];
		XCTAssertEqualObjects(unwrapped, vaultKey);
		XCTAssertNil(error);
	}
}

- (void)testItemVectors
{
	NSArray *entries = self.vectors[@"items"];
	XCTAssertEqual(entries.count, 3u);
	BOOL sawEmpty = NO;
	for (NSDictionary *v in entries) {
		NSData *vaultKey = SPDataFromHex(v[@"vaultKey"]);
		NSData *plaintext = SPDataFromHex(v[@"plaintextHex"]);
		if (plaintext.length == 0) sawEmpty = YES;
		NSString *aad = [NSString stringWithFormat:@"%@|%@", v[@"id"], v[@"kind"]];
		XCTAssertEqualObjects([SPSyncCrypto sealData:plaintext key:vaultKey aad:aad nonce:SPDataFromHex(v[@"nonce"])], v[@"ciphertext"]);
		NSError *error = nil;
		NSData *opened = [SPSyncCrypto decryptPayload:v[@"ciphertext"] vaultKey:vaultKey itemID:v[@"id"] kind:v[@"kind"] error:&error];
		XCTAssertNotNil(opened, @"%@", error);
		XCTAssertEqualObjects(SPHexFromData(opened), v[@"plaintextHex"]);
	}
	XCTAssertTrue(sawEmpty, @"the vectors include an empty plaintext");
}

- (void)testTamperedCiphertextFails
{
	NSDictionary *v = [self.vectors[@"items"] lastObject];
	NSString *ciphertext = v[@"ciphertext"];
	NSArray *parts = [ciphertext componentsSeparatedByString:@"."];
	NSString *body = parts[2];
	NSUInteger middle = body.length / 2;
	NSString *c = [body substringWithRange:NSMakeRange(middle, 1)];
	NSString *flipped = [c isEqualToString:@"A"] ? @"B" : @"A";
	NSString *tamperedBody = [body stringByReplacingCharactersInRange:NSMakeRange(middle, 1) withString:flipped];
	NSString *tampered = [NSString stringWithFormat:@"%@.%@.%@", parts[0], parts[1], tamperedBody];
	XCTAssertNotEqualObjects(tampered, ciphertext);

	NSError *error = nil;
	NSData *opened = [SPSyncCrypto decryptPayload:tampered vaultKey:SPDataFromHex(v[@"vaultKey"]) itemID:v[@"id"] kind:v[@"kind"] error:&error];
	XCTAssertNil(opened);
	XCTAssertNotNil(error);
	XCTAssertEqualObjects(error.domain, SPSyncErrorDomain);

	error = nil;
	XCTAssertNil([SPSyncCrypto decryptPayload:@"v2.garbage" vaultKey:SPDataFromHex(v[@"vaultKey"]) itemID:v[@"id"] kind:v[@"kind"] error:&error]);
	XCTAssertNotNil(error);
}

- (void)testWrongItemIDFails
{
	NSDictionary *v = [self.vectors[@"items"] lastObject];
	NSError *error = nil;
	NSData *opened = [SPSyncCrypto decryptPayload:v[@"ciphertext"] vaultKey:SPDataFromHex(v[@"vaultKey"]) itemID:@"00000000-0000-4000-8000-000000000099" kind:v[@"kind"] error:&error];
	XCTAssertNil(opened);
	XCTAssertNotNil(error);
}

- (void)testRandomNoncesDiffer
{
	NSData *vaultKey = [SPSyncCrypto newVaultKey];
	XCTAssertEqual(vaultKey.length, 32u);
	XCTAssertNotEqualObjects(vaultKey, [SPSyncCrypto newVaultKey]);

	NSData *plaintext = [@"{\"schema\":1}" dataUsingEncoding:NSUTF8StringEncoding];
	NSString *a = [SPSyncCrypto encryptPayload:plaintext vaultKey:vaultKey itemID:@"abc" kind:@"settings"];
	NSString *b = [SPSyncCrypto encryptPayload:plaintext vaultKey:vaultKey itemID:@"abc" kind:@"settings"];
	XCTAssertTrue([a hasPrefix:@"v1."]);
	XCTAssertNotEqualObjects(a, b);
	XCTAssertEqualObjects([SPSyncCrypto decryptPayload:a vaultKey:vaultKey itemID:@"abc" kind:@"settings" error:NULL], plaintext);
	XCTAssertEqualObjects([SPSyncCrypto decryptPayload:b vaultKey:vaultKey itemID:@"abc" kind:@"settings" error:NULL], plaintext);

	NSData *wrapKey = [SPSyncCrypto newVaultKey];
	NSString *wrapped = [SPSyncCrypto wrapVaultKey:vaultKey wrapKey:wrapKey];
	XCTAssertNotEqualObjects(wrapped, [SPSyncCrypto wrapVaultKey:vaultKey wrapKey:wrapKey]);
	XCTAssertEqualObjects([SPSyncCrypto unwrapVaultKey:wrapped wrapKey:wrapKey error:NULL], vaultKey);

	// base64url round trip, with and without padding
	NSData *bytes = SPDataFromHex(@"fbff00");
	XCTAssertEqualObjects([SPSyncCrypto base64URLStringFromData:bytes], @"-_8A");
	XCTAssertEqualObjects([SPSyncCrypto dataFromBase64URLString:@"-_8"], SPDataFromHex(@"fbff"));
	XCTAssertEqualObjects([SPSyncCrypto dataFromBase64URLString:@"-_8="], SPDataFromHex(@"fbff"));
	XCTAssertNil([SPSyncCrypto dataFromBase64URLString:@"*not base64*"]);
}

@end
