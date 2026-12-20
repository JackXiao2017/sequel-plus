//
//  SPSyncCryptoKit.swift
//  Sequel Plus
//
//  The CryptoKit half of SPSyncCrypto: AES-256-GCM and HKDF-SHA256, which CommonCrypto doesn't offer.
//  Objective-C callers reach it through the generated "Sequel_Plus-Swift.h"; only SPSyncCrypto.m imports that header.
//

import CryptoKit
import Foundation

@objc(SPSyncCryptoKit)
public final class SPSyncCryptoKit: NSObject {

	/// AES-256-GCM: returns nonce (12 bytes) ‖ ciphertext ‖ tag (16 bytes).
	@objc(sealWithKey:nonce:plaintext:aad:error:)
	public static func seal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws -> Data {
		let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
		guard let combined = box.combined else { throw CryptoKitError.incorrectParameterSize }
		return combined
	}

	/// Opens nonce ‖ ciphertext ‖ tag; throws when the key, the AAD or any byte is wrong.
	@objc(openWithKey:combined:aad:error:)
	public static func open(key: Data, combined: Data, aad: Data) throws -> Data {
		let box = try AES.GCM.SealedBox(combined: combined)
		return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
	}

	/// HKDF-SHA256 (RFC 5869) with an empty salt (equivalent to 32 zero bytes), 32 bytes of output.
	@objc(hkdfWithIKM:info:)
	public static func hkdf(ikm: Data, info: Data) -> Data {
		let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: Data(), info: info, outputByteCount: 32)
		return key.withUnsafeBytes { Data($0) }
	}
}
