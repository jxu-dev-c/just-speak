import Foundation
import Security

public enum GoogleAuthError: Error, CustomStringConvertible, Equatable, Sendable {
  case missingCredentials
  case invalidCredentials(String)
  case signingFailed(String)
  case tokenExchangeFailed(String)

  public var description: String {
    switch self {
    case .missingCredentials:
      return "no Google credentials JSON (set asr.google.credentialsFile, GOOGLE_APPLICATION_CREDENTIALS, or place ~/.config/just-speak/google-credentials.json)"
    case .invalidCredentials(let msg):
      return "invalid Google credentials: \(msg)"
    case .signingFailed(let msg):
      return "Google JWT signing failed: \(msg)"
    case .tokenExchangeFailed(let msg):
      return "Google OAuth token exchange failed: \(msg)"
    }
  }
}

/// Parsed Google Cloud service account key JSON.
public struct GoogleServiceAccount: Equatable, Sendable {
  public static let defaultTokenURI = "https://oauth2.googleapis.com/token"
  public static let cloudPlatformScope = "https://www.googleapis.com/auth/cloud-platform"

  public var projectID: String
  public var privateKeyID: String?
  public var privateKey: String
  public var clientEmail: String
  public var tokenURI: String

  public init(projectID: String, privateKeyID: String? = nil, privateKey: String,
              clientEmail: String, tokenURI: String = defaultTokenURI) {
    self.projectID = projectID
    self.privateKeyID = privateKeyID
    self.privateKey = privateKey
    self.clientEmail = clientEmail
    self.tokenURI = tokenURI
  }

  private struct RawJSON: Decodable {
    var type: String?
    var project_id: String?
    var private_key_id: String?
    var private_key: String?
    var client_email: String?
    var token_uri: String?
  }

  public static func load(fromPath path: String) throws -> GoogleServiceAccount {
    let data: Data
    do {
      data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
      throw GoogleAuthError.invalidCredentials("cannot read \(path): \(error.localizedDescription)")
    }
    return try decode(data)
  }

  public static func decode(_ data: Data) throws -> GoogleServiceAccount {
    let raw: RawJSON
    do {
      raw = try JSONDecoder().decode(RawJSON.self, from: data)
    } catch {
      throw GoogleAuthError.invalidCredentials("not valid JSON (\(error.localizedDescription))")
    }
    if let type = raw.type, type != "service_account" {
      throw GoogleAuthError.invalidCredentials("expected type 'service_account', got '\(type)'")
    }
    guard let projectID = raw.project_id, !projectID.isEmpty else {
      throw GoogleAuthError.invalidCredentials("missing project_id")
    }
    guard let clientEmail = raw.client_email, !clientEmail.isEmpty else {
      throw GoogleAuthError.invalidCredentials("missing client_email")
    }
    guard let privateKey = raw.private_key, !privateKey.isEmpty else {
      throw GoogleAuthError.invalidCredentials("missing private_key")
    }
    let tokenURI = (raw.token_uri?.isEmpty == false) ? raw.token_uri! : defaultTokenURI
    return GoogleServiceAccount(
      projectID: projectID,
      privateKeyID: raw.private_key_id,
      privateKey: privateKey,
      clientEmail: clientEmail,
      tokenURI: tokenURI
    )
  }
}

/// Pure-Swift + Security.framework RS256 JWT signer for Google service account OAuth2.
public enum GoogleJWT {
  public static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// Decode PEM-armored private key (PKCS#8 `PRIVATE KEY` or PKCS#1 `RSA PRIVATE KEY`) to DER.
  public static func decodePEM(_ pem: String) throws -> (der: Data, isPKCS8: Bool) {
    let normalized = pem.replacingOccurrences(of: "\r\n", with: "\n")
    let isPKCS8: Bool
    let beginMarker: String
    let endMarker: String
    if normalized.contains("-----BEGIN PRIVATE KEY-----") {
      isPKCS8 = true
      beginMarker = "-----BEGIN PRIVATE KEY-----"
      endMarker = "-----END PRIVATE KEY-----"
    } else if normalized.contains("-----BEGIN RSA PRIVATE KEY-----") {
      isPKCS8 = false
      beginMarker = "-----BEGIN RSA PRIVATE KEY-----"
      endMarker = "-----END RSA PRIVATE KEY-----"
    } else {
      throw GoogleAuthError.invalidCredentials("unsupported PEM private key header")
    }
    guard let start = normalized.range(of: beginMarker)?.upperBound,
          let end = normalized.range(of: endMarker)?.lowerBound,
          start < end
    else {
      throw GoogleAuthError.invalidCredentials("malformed PEM private key")
    }
    let base64 = normalized[start..<end].filter { !$0.isWhitespace }
    guard let der = Data(base64Encoded: base64), !der.isEmpty else {
      throw GoogleAuthError.invalidCredentials("invalid base64 in PEM private key")
    }
    return (der, isPKCS8)
  }

  /// Unwrap ASN.1 DER PKCS#8 PrivateKeyInfo into its inner PKCS#1 RSAPrivateKey DER bytes
  /// (what macOS `SecKeyCreateWithData` expects for `kSecAttrKeyTypeRSA`).
  public static func unwrapPKCS8ToPKCS1(_ der: Data) throws -> Data {
    var cursor = ASN1Cursor(der)
    let seq = try cursor.readTLV(expectedTag: 0x30)
    var inner = ASN1Cursor(seq)
    _ = try inner.readTLV(expectedTag: 0x02)  // version (INTEGER 0)
    let algID = try inner.readTLV(expectedTag: 0x30)  // AlgorithmIdentifier SEQUENCE
    // Verify OID 1.2.840.113549.1.1.1 (rsaEncryption)
    var algCursor = ASN1Cursor(algID)
    let oid = try algCursor.readTLV(expectedTag: 0x06)
    let rsaOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
    guard Array(oid) == rsaOID else {
      throw GoogleAuthError.invalidCredentials("PKCS#8 key is not RSA")
    }
    return try inner.readTLV(expectedTag: 0x04)  // privateKey OCTET STRING -> PKCS#1 RSAPrivateKey
  }

  public static func loadRSAPrivateKey(pem: String) throws -> SecKey {
    let (der, isPKCS8) = try decodePEM(pem)
    let pkcs1 = isPKCS8 ? try unwrapPKCS8ToPKCS1(der) : der
    let attrs: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA,
      kSecAttrKeyClass: kSecAttrKeyClassPrivate,
    ]
    var cfError: Unmanaged<CFError>?
    guard let key = SecKeyCreateWithData(pkcs1 as CFData, attrs as CFDictionary, &cfError) else {
      let msg = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "SecKeyCreateWithData failed"
      throw GoogleAuthError.invalidCredentials(msg)
    }
    return key
  }

  public static func makeAssertion(account: GoogleServiceAccount,
                                   scope: String = GoogleServiceAccount.cloudPlatformScope,
                                   now: Date = Date(),
                                   lifetimeSeconds: Int = 3600) throws -> String {
    let key = try loadRSAPrivateKey(pem: account.privateKey)
    var header: [String: String] = ["alg": "RS256", "typ": "JWT"]
    if let kid = account.privateKeyID, !kid.isEmpty {
      header["kid"] = kid
    }
    let iat = Int(now.timeIntervalSince1970)
    let claims: [String: Any] = [
      "iss": account.clientEmail,
      "scope": scope,
      "aud": account.tokenURI,
      "iat": iat,
      "exp": iat + lifetimeSeconds,
    ]
    let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    let claimsData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    let signingInput = "\(base64URLEncode(headerData)).\(base64URLEncode(claimsData))"

    var cfError: Unmanaged<CFError>?
    guard let sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                          Data(signingInput.utf8) as CFData, &cfError) as Data? else {
      let msg = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "SecKeyCreateSignature failed"
      throw GoogleAuthError.signingFailed(msg)
    }
    return "\(signingInput).\(base64URLEncode(sig))"
  }
}

/// Minimal ASN.1 DER TLV cursor used to unwrap PKCS#8 RSA keys.
struct ASN1Cursor {
  private let bytes: [UInt8]
  private var offset = 0

  init(_ data: Data) {
    self.bytes = Array(data)
  }

  mutating func readTLV(expectedTag: UInt8) throws -> Data {
    guard offset < bytes.count else {
      throw GoogleAuthError.invalidCredentials("unexpected end of ASN.1 key data")
    }
    let tag = bytes[offset]
    offset += 1
    guard tag == expectedTag else {
      throw GoogleAuthError.invalidCredentials("unexpected ASN.1 tag 0x\(String(tag, radix: 16))")
    }
    let length = try readLength()
    guard offset + length <= bytes.count else {
      throw GoogleAuthError.invalidCredentials("ASN.1 length exceeds key buffer")
    }
    let value = Data(bytes[offset..<(offset + length)])
    offset += length
    return value
  }

  private mutating func readLength() throws -> Int {
    guard offset < bytes.count else {
      throw GoogleAuthError.invalidCredentials("truncated ASN.1 length")
    }
    let first = bytes[offset]
    offset += 1
    if first & 0x80 == 0 {
      return Int(first)
    }
    let count = Int(first & 0x7F)
    guard count > 0, count <= 4, offset + count <= bytes.count else {
      throw GoogleAuthError.invalidCredentials("invalid ASN.1 length encoding")
    }
    var len = 0
    for _ in 0..<count {
      len = (len << 8) | Int(bytes[offset])
      offset += 1
    }
    return len
  }
}

public struct GoogleAccessToken: Equatable, Sendable {
  public var token: String
  public var expiresAt: Date

  public init(token: String, expiresAt: Date) {
    self.token = token
    self.expiresAt = expiresAt
  }
}

/// Exchanges a service account JWT for OAuth2 Bearer tokens and caches them until near expiry.
public actor GoogleTokenProvider {
  public typealias Fetcher = @Sendable (GoogleServiceAccount, Date) async throws -> GoogleAccessToken

  private let account: GoogleServiceAccount
  private let fetcher: Fetcher
  private let refreshMarginSeconds: TimeInterval
  private var cached: GoogleAccessToken?
  private var inFlight: Task<GoogleAccessToken, Error>?

  public init(account: GoogleServiceAccount,
              session: URLSession,
              refreshMarginSeconds: TimeInterval = 300) {
    self.account = account
    self.refreshMarginSeconds = refreshMarginSeconds
    self.fetcher = { account, now in
      try await Self.exchangeJWT(account: account, session: session, now: now)
    }
  }

  /// Testing initializer with an injectable token fetcher.
  init(account: GoogleServiceAccount,
       refreshMarginSeconds: TimeInterval = 300,
       fetcher: @escaping Fetcher) {
    self.account = account
    self.refreshMarginSeconds = refreshMarginSeconds
    self.fetcher = fetcher
  }

  public func accessToken(now: Date = Date()) async throws -> String {
    if let cached, cached.expiresAt.timeIntervalSince(now) > refreshMarginSeconds {
      return cached.token
    }
    if let inFlight {
      return try await inFlight.value.token
    }
    let account = self.account
    let fetcher = self.fetcher
    let task = Task { try await fetcher(account, now) }
    inFlight = task
    do {
      let result = try await task.value
      cached = result
      inFlight = nil
      return result.token
    } catch {
      inFlight = nil
      throw error
    }
  }

  public func invalidate() {
    cached = nil
  }

  private static func exchangeJWT(account: GoogleServiceAccount,
                                  session: URLSession,
                                  now: Date) async throws -> GoogleAccessToken {
    let jwt = try GoogleJWT.makeAssertion(account: account, now: now)
    guard let url = URL(string: account.tokenURI) else {
      throw GoogleAuthError.invalidCredentials("invalid token_uri: \(account.tokenURI)")
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let grantType = "urn:ietf:params:oauth:grant-type:jwt-bearer"
    let body = "grant_type=\(formEncode(grantType))&assertion=\(formEncode(jwt))"
    req.httpBody = Data(body.utf8)

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: req)
    } catch {
      throw GoogleAuthError.tokenExchangeFailed(error.localizedDescription)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      let detail = parseOAuthError(data) ?? "HTTP \(status)"
      throw GoogleAuthError.tokenExchangeFailed(detail)
    }
    struct TokenResponse: Decodable {
      var access_token: String
      var expires_in: Int?
    }
    do {
      let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
      guard !decoded.access_token.isEmpty else {
        throw GoogleAuthError.tokenExchangeFailed("empty access_token in response")
      }
      let lifetime = TimeInterval(decoded.expires_in ?? 3600)
      return GoogleAccessToken(token: decoded.access_token, expiresAt: now.addingTimeInterval(lifetime))
    } catch let error as GoogleAuthError {
      throw error
    } catch {
      throw GoogleAuthError.tokenExchangeFailed("cannot parse token response: \(error.localizedDescription)")
    }
  }

  private static func formEncode(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
  }

  private static func parseOAuthError(_ data: Data) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let desc = json["error_description"] as? String
    let code = json["error"] as? String
    switch (code, desc) {
    case (let c?, let d?): return "\(c): \(d)"
    case (_, let d?): return d
    case (let c?, nil): return c
    default: return nil
    }
  }
}
