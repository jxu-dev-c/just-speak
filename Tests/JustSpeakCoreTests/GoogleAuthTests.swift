import Foundation
import Security
import Testing
@testable import JustSpeakCore

@Suite struct GoogleAuthTests {
  private func makeEphemeralRSAKeyPair() throws -> (privateKey: SecKey, publicKey: SecKey, pkcs1DER: Data) {
    let attrs: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA,
      kSecAttrKeySizeInBits: 2048,
    ]
    var error: Unmanaged<CFError>?
    guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &error),
          let pub = SecKeyCopyPublicKey(priv),
          let pkcs1 = SecKeyCopyExternalRepresentation(priv, &error) as Data?
    else {
      throw GoogleAuthError.signingFailed("failed to generate test RSA key")
    }
    return (priv, pub, pkcs1)
  }

  /// Wrap PKCS#1 RSAPrivateKey DER inside a standard PKCS#8 PrivateKeyInfo DER envelope.
  private func wrapPKCS1InPKCS8(_ pkcs1: Data) -> Data {
    func asn1TLV(_ tag: UInt8, _ content: Data) -> Data {
      var out = Data([tag])
      let len = content.count
      if len < 0x80 {
        out.append(UInt8(len))
      } else if len < 0x100 {
        out.append(contentsOf: [0x81, UInt8(len)])
      } else {
        out.append(contentsOf: [0x82, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
      }
      out.append(content)
      return out
    }
    let version = asn1TLV(0x02, Data([0x00]))
    let rsaOID = asn1TLV(0x06, Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]))
    let nullParam = Data([0x05, 0x00])
    let algID = asn1TLV(0x30, rsaOID + nullParam)
    let octets = asn1TLV(0x04, pkcs1)
    return asn1TLV(0x30, version + algID + octets)
  }

  private func toPEM(_ der: Data, label: String) -> String {
    let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    return "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----\n"
  }

  private func base64URLDecode(_ s: String) -> Data? {
    var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let rem = b64.count % 4
    if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
    return Data(base64Encoded: b64)
  }

  @Test func decodesValidServiceAccountAndRejectsBadInputs() throws {
    let json = Data(#"""
      {
        "type": "service_account",
        "project_id": "my-proj-123",
        "private_key_id": "kid-1",
        "private_key": "-----BEGIN PRIVATE KEY-----\nABC\n-----END PRIVATE KEY-----\n",
        "client_email": "stt@my-proj-123.iam.gserviceaccount.com"
      }
      """#.utf8)
    let account = try GoogleServiceAccount.decode(json)
    #expect(account.projectID == "my-proj-123")
    #expect(account.privateKeyID == "kid-1")
    #expect(account.clientEmail == "stt@my-proj-123.iam.gserviceaccount.com")
    #expect(account.tokenURI == GoogleServiceAccount.defaultTokenURI)

    #expect(throws: GoogleAuthError.self) {
      try GoogleServiceAccount.decode(Data(#"{"type":"authorized_user","project_id":"p","client_email":"e","private_key":"k"}"#.utf8))
    }
    #expect(throws: GoogleAuthError.self) {
      try GoogleServiceAccount.decode(Data(#"{"type":"service_account","project_id":"p"}"#.utf8))
    }
  }

  @Test func unwrapsPKCS8AndSignsVerifiableRS256JWT() throws {
    let (_, pub, pkcs1) = try makeEphemeralRSAKeyPair()
    let pkcs8 = wrapPKCS1InPKCS8(pkcs1)
    let unwrapped = try GoogleJWT.unwrapPKCS8ToPKCS1(pkcs8)
    #expect(unwrapped == pkcs1)

    let pem = toPEM(pkcs8, label: "PRIVATE KEY")
    let account = GoogleServiceAccount(
      projectID: "demo-proj",
      privateKeyID: "key-42",
      privateKey: pem,
      clientEmail: "bot@demo-proj.iam.gserviceaccount.com"
    )
    let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
    let jwt = try GoogleJWT.makeAssertion(account: account, now: fixedNow, lifetimeSeconds: 3600)
    let parts = jwt.split(separator: ".").map(String.init)
    #expect(parts.count == 3)

    let header = try JSONSerialization.jsonObject(with: try #require(base64URLDecode(parts[0]))) as! [String: Any]
    #expect(header["alg"] as? String == "RS256")
    #expect(header["typ"] as? String == "JWT")
    #expect(header["kid"] as? String == "key-42")

    let claims = try JSONSerialization.jsonObject(with: try #require(base64URLDecode(parts[1]))) as! [String: Any]
    #expect(claims["iss"] as? String == account.clientEmail)
    #expect(claims["aud"] as? String == GoogleServiceAccount.defaultTokenURI)
    #expect(claims["scope"] as? String == GoogleServiceAccount.cloudPlatformScope)
    #expect(claims["iat"] as? Int == 1_700_000_000)
    #expect(claims["exp"] as? Int == 1_700_003_600)

    let sig = try #require(base64URLDecode(parts[2]))
    let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
    var verifyError: Unmanaged<CFError>?
    let ok = SecKeyVerifySignature(pub, .rsaSignatureMessagePKCS1v15SHA256,
                                   signingInput as CFData, sig as CFData, &verifyError)
    #expect(ok)
  }

  @Test func loadsPKCS1PEMDirectly() throws {
    let (_, _, pkcs1) = try makeEphemeralRSAKeyPair()
    let pem = toPEM(pkcs1, label: "RSA PRIVATE KEY")
    _ = try GoogleJWT.loadRSAPrivateKey(pem: pem)
  }

  @Test func tokenProviderCachesRefreshesNearExpiryAndInvalidates() async throws {
    final class Counter: @unchecked Sendable {
      private let lock = NSLock()
      private var count = 0
      func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
      }
      var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
      }
    }

    let counter = Counter()
    let account = GoogleServiceAccount(projectID: "p", privateKey: "k", clientEmail: "e@p.iam.gserviceaccount.com")
    let provider = GoogleTokenProvider(account: account, refreshMarginSeconds: 300) { _, now in
      let n = counter.next()
      return GoogleAccessToken(token: "tok-\(n)", expiresAt: now.addingTimeInterval(3600))
    }

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    #expect(try await provider.accessToken(now: t0) == "tok-1")
    // Within cache window (only 1000s elapsed, 2600s left > 300s margin)
    #expect(try await provider.accessToken(now: t0.addingTimeInterval(1000)) == "tok-1")
    #expect(counter.value == 1)

    // Near expiry (3400s elapsed, 200s left <= 300s margin) -> refreshes
    #expect(try await provider.accessToken(now: t0.addingTimeInterval(3400)) == "tok-2")
    #expect(counter.value == 2)

    // Explicit invalidation forces refresh even while unexpired
    await provider.invalidate()
    #expect(try await provider.accessToken(now: t0.addingTimeInterval(3450)) == "tok-3")
    #expect(counter.value == 3)
  }
}
