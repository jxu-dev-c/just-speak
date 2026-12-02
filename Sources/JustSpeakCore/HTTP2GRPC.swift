import Foundation
import Network
import Security

// MARK: - Stream Interface

public enum GRPCStreamEvent: Equatable, Sendable {
  case message(Data)
  case closed(status: Int, message: String?)
  case failure(String)
}

/// Abstract bidirectional gRPC stream so `GoogleDictation` can be tested without network I/O.
public protocol GRPCStream: AnyObject, Sendable {
  var onEvent: (@Sendable (GRPCStreamEvent) -> Void)? { get set }
  func start(headers: [(String, String)])
  func send(_ payload: Data)
  func finishSending()
  func cancel()
}

// MARK: - gRPC Framing

public enum GRPCFramer {
  /// Wrap a protobuf payload in the 5-byte gRPC length-prefixed frame (uncompressed).
  public static func encode(_ payload: Data) -> Data {
    var out = Data(capacity: 5 + payload.count)
    out.append(0)  // compressed flag = 0
    var len = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  /// Percent-decode a `grpc-message` trailer value per the gRPC over HTTP/2 spec.
  public static func decodeStatusMessage(_ raw: String) -> String {
    raw.removingPercentEncoding ?? raw
  }
}

/// Accumulates HTTP/2 DATA payloads and extracts complete 5-byte length-prefixed gRPC messages.
public struct GRPCMessageBuffer: Sendable {
  private var buffer = Data()

  public init() {}

  public mutating func append(_ data: Data) {
    buffer.append(data)
  }

  public mutating func nextMessage() throws -> Data? {
    guard buffer.count >= 5 else { return nil }
    let start = buffer.startIndex
    let compressed = buffer[start]
    if compressed != 0 {
      throw HTTP2Error.protocolError("unsupported compressed gRPC frame (flag=\(compressed))")
    }
    let length = (Int(buffer[start + 1]) << 24)
      | (Int(buffer[start + 2]) << 16)
      | (Int(buffer[start + 3]) << 8)
      | Int(buffer[start + 4])
    guard buffer.count >= 5 + length else { return nil }
    let payload = Data(buffer[(start + 5)..<(start + 5 + length)])
    buffer.removeSubrange(start..<(start + 5 + length))
    return payload
  }
}

// MARK: - HTTP/2 Errors & Frames

public enum HTTP2Error: Error, CustomStringConvertible, Equatable, Sendable {
  case protocolError(String)
  case hpackError(String)

  public var description: String {
    switch self {
    case .protocolError(let msg): return "HTTP/2: \(msg)"
    case .hpackError(let msg): return "HPACK: \(msg)"
    }
  }
}

public struct HTTP2Frame: Equatable, Sendable {
  public enum FrameType {
    public static let data: UInt8 = 0x00
    public static let headers: UInt8 = 0x01
    public static let priority: UInt8 = 0x02
    public static let rstStream: UInt8 = 0x03
    public static let settings: UInt8 = 0x04
    public static let pushPromise: UInt8 = 0x05
    public static let ping: UInt8 = 0x06
    public static let goaway: UInt8 = 0x07
    public static let windowUpdate: UInt8 = 0x08
    public static let continuation: UInt8 = 0x09
  }

  public enum Flags {
    public static let endStream: UInt8 = 0x01
    public static let ack: UInt8 = 0x01
    public static let endHeaders: UInt8 = 0x04
    public static let padded: UInt8 = 0x08
    public static let priority: UInt8 = 0x20
  }

  public static let clientPreface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)

  public var type: UInt8
  public var flags: UInt8
  public var streamID: UInt32
  public var payload: Data

  public init(type: UInt8, flags: UInt8 = 0, streamID: UInt32 = 0, payload: Data = Data()) {
    self.type = type
    self.flags = flags
    self.streamID = streamID & 0x7FFF_FFFF
    self.payload = payload
  }

  public func serialize() -> Data {
    let len = payload.count
    var out = Data(capacity: 9 + len)
    out.append(UInt8((len >> 16) & 0xFF))
    out.append(UInt8((len >> 8) & 0xFF))
    out.append(UInt8(len & 0xFF))
    out.append(type)
    out.append(flags)
    let sid = streamID & 0x7FFF_FFFF
    out.append(UInt8((sid >> 24) & 0xFF))
    out.append(UInt8((sid >> 16) & 0xFF))
    out.append(UInt8((sid >> 8) & 0xFF))
    out.append(UInt8(sid & 0xFF))
    out.append(payload)
    return out
  }

  public static func settings(_ pairs: [(UInt16, UInt32)] = [], ack: Bool = false) -> HTTP2Frame {
    var payload = Data(capacity: pairs.count * 6)
    for (id, value) in pairs {
      var idBE = id.bigEndian
      var valBE = value.bigEndian
      withUnsafeBytes(of: &idBE) { payload.append(contentsOf: $0) }
      withUnsafeBytes(of: &valBE) { payload.append(contentsOf: $0) }
    }
    return HTTP2Frame(type: FrameType.settings, flags: ack ? Flags.ack : 0, streamID: 0, payload: payload)
  }

  public static func windowUpdate(streamID: UInt32, increment: UInt32) -> HTTP2Frame {
    var val = (increment & 0x7FFF_FFFF).bigEndian
    let payload = withUnsafeBytes(of: &val) { Data($0) }
    return HTTP2Frame(type: FrameType.windowUpdate, flags: 0, streamID: streamID, payload: payload)
  }

  public static func ping(payload: Data, ack: Bool) -> HTTP2Frame {
    HTTP2Frame(type: FrameType.ping, flags: ack ? Flags.ack : 0, streamID: 0, payload: payload)
  }

  public static func rstStream(streamID: UInt32, errorCode: UInt32) -> HTTP2Frame {
    var val = errorCode.bigEndian
    let payload = withUnsafeBytes(of: &val) { Data($0) }
    return HTTP2Frame(type: FrameType.rstStream, flags: 0, streamID: streamID, payload: payload)
  }

  /// Strip optional padding (and optional priority bytes on HEADERS) from payload.
  public func unpaddedPayload() throws -> Data {
    var start = payload.startIndex
    var end = payload.endIndex
    var padLen = 0
    if (flags & Flags.padded) != 0 {
      guard start < end else { throw HTTP2Error.protocolError("padded frame missing pad length") }
      padLen = Int(payload[start])
      start += 1
    }
    if type == FrameType.headers && (flags & Flags.priority) != 0 {
      guard start + 5 <= end else { throw HTTP2Error.protocolError("HEADERS priority fields truncated") }
      start += 5
    }
    guard start + padLen <= end else { throw HTTP2Error.protocolError("frame padding exceeds payload") }
    end -= padLen
    return Data(payload[start..<end])
  }
}

/// Buffers raw TCP/TLS bytes and parses complete HTTP/2 frames.
public struct HTTP2FrameBuffer: Sendable {
  private var buffer = Data()

  public init() {}

  public mutating func append(_ data: Data) {
    buffer.append(data)
  }

  public mutating func nextFrame() -> HTTP2Frame? {
    guard buffer.count >= 9 else { return nil }
    let s = buffer.startIndex
    let len = (Int(buffer[s]) << 16) | (Int(buffer[s + 1]) << 8) | Int(buffer[s + 2])
    guard buffer.count >= 9 + len else { return nil }
    let type = buffer[s + 3]
    let flags = buffer[s + 4]
    let sid = ((UInt32(buffer[s + 5]) << 24)
      | (UInt32(buffer[s + 6]) << 16)
      | (UInt32(buffer[s + 7]) << 8)
      | UInt32(buffer[s + 8])) & 0x7FFF_FFFF
    let payload = Data(buffer[(s + 9)..<(s + 9 + len)])
    buffer.removeSubrange(s..<(s + 9 + len))
    return HTTP2Frame(type: type, flags: flags, streamID: sid, payload: payload)
  }
}

// MARK: - HPACK (RFC 7541)

public enum HPACK {
  /// RFC 7541 Appendix A static table (1-based indexing: index 1 is element 0).
  static let staticTable: [(String, String)] = [
    (":authority", ""),
    (":method", "GET"),
    (":method", "POST"),
    (":path", "/"),
    (":path", "/index.html"),
    (":scheme", "http"),
    (":scheme", "https"),
    (":status", "200"),
    (":status", "204"),
    (":status", "206"),
    (":status", "304"),
    (":status", "400"),
    (":status", "404"),
    (":status", "500"),
    ("accept-charset", ""),
    ("accept-encoding", "gzip, deflate"),
    ("accept-language", ""),
    ("accept-ranges", ""),
    ("accept", ""),
    ("access-control-allow-origin", ""),
    ("age", ""),
    ("allow", ""),
    ("authorization", ""),
    ("cache-control", ""),
    ("content-disposition", ""),
    ("content-encoding", ""),
    ("content-language", ""),
    ("content-length", ""),
    ("content-location", ""),
    ("content-range", ""),
    ("content-type", ""),
    ("cookie", ""),
    ("date", ""),
    ("etag", ""),
    ("expect", ""),
    ("expires", ""),
    ("from", ""),
    ("host", ""),
    ("if-match", ""),
    ("if-modified-since", ""),
    ("if-none-match", ""),
    ("if-range", ""),
    ("if-unmodified-since", ""),
    ("last-modified", ""),
    ("link", ""),
    ("location", ""),
    ("max-forwards", ""),
    ("proxy-authenticate", ""),
    ("proxy-authorization", ""),
    ("range", ""),
    ("referer", ""),
    ("refresh", ""),
    ("retry-after", ""),
    ("server", ""),
    ("set-cookie", ""),
    ("strict-transport-security", ""),
    ("transfer-encoding", ""),
    ("user-agent", ""),
    ("vary", ""),
    ("via", ""),
    ("www-authenticate", ""),
  ]

  /// Encode request headers using RFC 7541 static indexed & literal-without-indexing entries.
  public static func encode(_ headers: [(String, String)]) -> Data {
    var out = Data()
    for (rawName, value) in headers {
      let name = rawName.lowercased()
      if let exact = staticTable.firstIndex(where: { $0.0 == name && $0.1 == value }) {
        encodeInteger(exact + 1, prefixBits: 7, prefixMask: 0x80, into: &out)
      } else if let nameOnly = staticTable.firstIndex(where: { $0.0 == name }) {
        // Never-index sensitive headers like authorization; without-indexing for others.
        let mask: UInt8 = (name == "authorization") ? 0x10 : 0x00
        encodeInteger(nameOnly + 1, prefixBits: 4, prefixMask: mask, into: &out)
        encodeString(value, into: &out)
      } else {
        out.append(0x00)  // literal without indexing, new name
        encodeString(name, into: &out)
        encodeString(value, into: &out)
      }
    }
    return out
  }

  static func encodeInteger(_ value: Int, prefixBits: Int, prefixMask: UInt8, into out: inout Data) {
    let maxPrefix = (1 << prefixBits) - 1
    if value < maxPrefix {
      out.append(prefixMask | UInt8(value))
      return
    }
    out.append(prefixMask | UInt8(maxPrefix))
    var rem = value - maxPrefix
    while rem >= 128 {
      out.append(UInt8((rem & 0x7F) | 0x80))
      rem >>= 7
    }
    out.append(UInt8(rem))
  }

  static func encodeString(_ string: String, into out: inout Data) {
    let bytes = Data(string.utf8)
    encodeInteger(bytes.count, prefixBits: 7, prefixMask: 0x00, into: &out)
    out.append(bytes)
  }
}

/// Stateful RFC 7541 HPACK header block decoder (static + dynamic table + Huffman).
public struct HPACKDecoder: Sendable {
  private var dynamicTable: [(String, String)] = []
  private var currentSize = 0
  private var maxSize: Int

  public init(maxTableSize: Int = 4096) {
    self.maxSize = maxTableSize
  }

  public mutating func setMaxTableSize(_ size: Int) {
    maxSize = max(0, size)
    evict()
  }

  public mutating func decode(_ data: Data) throws -> [(String, String)] {
    let bytes = Array(data)
    var offset = 0
    var headers: [(String, String)] = []

    while offset < bytes.count {
      let b = bytes[offset]
      if (b & 0x80) != 0 {
        // Indexed Header Field (RFC 7541 §6.1)
        let index = try readInteger(bytes, offset: &offset, prefixBits: 7)
        headers.append(try lookup(index))
      } else if (b & 0x40) != 0 {
        // Literal Header Field with Incremental Indexing (RFC 7541 §6.2.1)
        let nameIndex = try readInteger(bytes, offset: &offset, prefixBits: 6)
        let name = nameIndex == 0 ? try readString(bytes, offset: &offset) : try lookup(nameIndex).0
        let value = try readString(bytes, offset: &offset)
        let pair = (name, value)
        insert(pair)
        headers.append(pair)
      } else if (b & 0x20) != 0 {
        // Dynamic Table Size Update (RFC 7541 §6.3)
        let newSize = try readInteger(bytes, offset: &offset, prefixBits: 5)
        setMaxTableSize(newSize)
      } else {
        // Literal Header Field without Indexing (0000) or Never Indexed (0001) (RFC 7541 §6.2.2/3)
        let nameIndex = try readInteger(bytes, offset: &offset, prefixBits: 4)
        let name = nameIndex == 0 ? try readString(bytes, offset: &offset) : try lookup(nameIndex).0
        let value = try readString(bytes, offset: &offset)
        headers.append((name, value))
      }
    }
    return headers
  }

  private func lookup(_ index: Int) throws -> (String, String) {
    guard index > 0 else { throw HTTP2Error.hpackError("invalid index 0") }
    if index <= HPACK.staticTable.count {
      return HPACK.staticTable[index - 1]
    }
    let dynIndex = index - HPACK.staticTable.count - 1
    guard dynIndex >= 0, dynIndex < dynamicTable.count else {
      throw HTTP2Error.hpackError("index \(index) out of range")
    }
    return dynamicTable[dynIndex]
  }

  private mutating func insert(_ entry: (String, String)) {
    let entrySize = entry.0.utf8.count + entry.1.utf8.count + 32
    if entrySize > maxSize {
      dynamicTable.removeAll()
      currentSize = 0
      return
    }
    dynamicTable.insert(entry, at: 0)
    currentSize += entrySize
    evict()
  }

  private mutating func evict() {
    while currentSize > maxSize, let last = dynamicTable.popLast() {
      currentSize -= last.0.utf8.count + last.1.utf8.count + 32
    }
  }

  private func readInteger(_ bytes: [UInt8], offset: inout Int, prefixBits: Int) throws -> Int {
    guard offset < bytes.count else { throw HTTP2Error.hpackError("truncated integer") }
    let maxPrefix = (1 << prefixBits) - 1
    var value = Int(bytes[offset]) & maxPrefix
    offset += 1
    if value < maxPrefix { return value }
    var shift = 0
    while offset < bytes.count {
      let b = bytes[offset]
      offset += 1
      value += Int(b & 0x7F) << shift
      if (b & 0x80) == 0 { return value }
      shift += 7
      if shift > 28 { throw HTTP2Error.hpackError("integer overflow") }
    }
    throw HTTP2Error.hpackError("truncated integer continuation")
  }

  private func readString(_ bytes: [UInt8], offset: inout Int) throws -> String {
    guard offset < bytes.count else { throw HTTP2Error.hpackError("truncated string") }
    let huffman = (bytes[offset] & 0x80) != 0
    let len = try readInteger(bytes, offset: &offset, prefixBits: 7)
    guard offset + len <= bytes.count else { throw HTTP2Error.hpackError("truncated string payload") }
    let slice = bytes[offset..<(offset + len)]
    offset += len
    let decoded = huffman ? try HPACKHuffman.decode(slice) : Data(slice)
    return String(decoding: decoded, as: UTF8.self)
  }
}

/// RFC 7541 Appendix B Huffman decoder.
enum HPACKHuffman {
  private struct Node {
    var left: Int = -1
    var right: Int = -1
    var symbol: Int16 = -1
  }

  /// Authoritative RFC 7541 Appendix B table (symbols 0...255).
  private static let codes: [(UInt32, UInt8)] = [
    (0x1ff8, 13), (0x7fffd8, 23), (0xfffffe2, 28), (0xfffffe3, 28),
    (0xfffffe4, 28), (0xfffffe5, 28), (0xfffffe6, 28), (0xfffffe7, 28),
    (0xfffffe8, 28), (0xffffea, 24), (0x3ffffffc, 30), (0xfffffe9, 28),
    (0xfffffea, 28), (0x3ffffffd, 30), (0xfffffeb, 28), (0xfffffec, 28),
    (0xfffffed, 28), (0xfffffee, 28), (0xfffffef, 28), (0xffffff0, 28),
    (0xffffff1, 28), (0xffffff2, 28), (0x3ffffffe, 30), (0xffffff3, 28),
    (0xffffff4, 28), (0xffffff5, 28), (0xffffff6, 28), (0xffffff7, 28),
    (0xffffff8, 28), (0xffffff9, 28), (0xffffffa, 28), (0xffffffb, 28),
    (0x14, 6), (0x3f8, 10), (0x3f9, 10), (0xffa, 12),
    (0x1ff9, 13), (0x15, 6), (0xf8, 8), (0x7fa, 11),
    (0x3fa, 10), (0x3fb, 10), (0xf9, 8), (0x7fb, 11),
    (0xfa, 8), (0x16, 6), (0x17, 6), (0x18, 6),
    (0x0, 5), (0x1, 5), (0x2, 5), (0x19, 6),
    (0x1a, 6), (0x1b, 6), (0x1c, 6), (0x1d, 6),
    (0x1e, 6), (0x1f, 6), (0x5c, 7), (0xfb, 8),
    (0x7ffc, 15), (0x20, 6), (0xffb, 12), (0x3fc, 10),
    (0x1ffa, 13), (0x21, 6), (0x5d, 7), (0x5e, 7),
    (0x5f, 7), (0x60, 7), (0x61, 7), (0x62, 7),
    (0x63, 7), (0x64, 7), (0x65, 7), (0x66, 7),
    (0x67, 7), (0x68, 7), (0x69, 7), (0x6a, 7),
    (0x6b, 7), (0x6c, 7), (0x6d, 7), (0x6e, 7),
    (0x6f, 7), (0x70, 7), (0x71, 7), (0x72, 7),
    (0xfc, 8), (0x73, 7), (0xfd, 8), (0x1ffb, 13),
    (0x7fff0, 19), (0x1ffc, 13), (0x3ffc, 14), (0x22, 6),
    (0x7ffd, 15), (0x3, 5), (0x23, 6), (0x4, 5),
    (0x24, 6), (0x5, 5), (0x25, 6), (0x26, 6),
    (0x27, 6), (0x6, 5), (0x74, 7), (0x75, 7),
    (0x28, 6), (0x29, 6), (0x2a, 6), (0x7, 5),
    (0x2b, 6), (0x76, 7), (0x2c, 6), (0x8, 5),
    (0x9, 5), (0x2d, 6), (0x77, 7), (0x78, 7),
    (0x79, 7), (0x7a, 7), (0x7b, 7), (0x7ffe, 15),
    (0x7fc, 11), (0x3ffd, 14), (0x1ffd, 13), (0xffffffc, 28),
    (0xfffe6, 20), (0x3fffd2, 22), (0xfffe7, 20), (0xfffe8, 20),
    (0x3fffd3, 22), (0x3fffd4, 22), (0x3fffd5, 22), (0x7fffd9, 23),
    (0x3fffd6, 22), (0x7fffda, 23), (0x7fffdb, 23), (0x7fffdc, 23),
    (0x7fffdd, 23), (0x7fffde, 23), (0xffffeb, 24), (0x7fffdf, 23),
    (0xffffec, 24), (0xffffed, 24), (0x3fffd7, 22), (0x7fffe0, 23),
    (0xffffee, 24), (0x7fffe1, 23), (0x7fffe2, 23), (0x7fffe3, 23),
    (0x7fffe4, 23), (0x1fffdc, 21), (0x3fffd8, 22), (0x7fffe5, 23),
    (0x3fffd9, 22), (0x7fffe6, 23), (0x7fffe7, 23), (0xffffef, 24),
    (0x3fffda, 22), (0x1fffdd, 21), (0xfffe9, 20), (0x3fffdb, 22),
    (0x3fffdc, 22), (0x7fffe8, 23), (0x7fffe9, 23), (0x1fffde, 21),
    (0x7fffea, 23), (0x3fffdd, 22), (0x3fffde, 22), (0xfffff0, 24),
    (0x1fffdf, 21), (0x3fffdf, 22), (0x7fffeb, 23), (0x7fffec, 23),
    (0x1fffe0, 21), (0x1fffe1, 21), (0x3fffe0, 22), (0x1fffe2, 21),
    (0x7fffed, 23), (0x3fffe1, 22), (0x7fffee, 23), (0x7fffef, 23),
    (0xfffea, 20), (0x3fffe2, 22), (0x3fffe3, 22), (0x3fffe4, 22),
    (0x7ffff0, 23), (0x3fffe5, 22), (0x3fffe6, 22), (0x7ffff1, 23),
    (0x3ffffe0, 26), (0x3ffffe1, 26), (0xfffeb, 20), (0x7fff1, 19),
    (0x3fffe7, 22), (0x7ffff2, 23), (0x3fffe8, 22), (0x1ffffec, 25),
    (0x3ffffe2, 26), (0x3ffffe3, 26), (0x3ffffe4, 26), (0x7ffffde, 27),
    (0x7ffffdf, 27), (0x3ffffe5, 26), (0xfffff1, 24), (0x1ffffed, 25),
    (0x7fff2, 19), (0x1fffe3, 21), (0x3ffffe6, 26), (0x7ffffe0, 27),
    (0x7ffffe1, 27), (0x3ffffe7, 26), (0x7ffffe2, 27), (0xfffff2, 24),
    (0x1fffe4, 21), (0x1fffe5, 21), (0x3ffffe8, 26), (0x3ffffe9, 26),
    (0xffffffd, 28), (0x7ffffe3, 27), (0x7ffffe4, 27), (0x7ffffe5, 27),
    (0xfffec, 20), (0xfffff3, 24), (0xfffed, 20), (0x1fffe6, 21),
    (0x3fffe9, 22), (0x1fffe7, 21), (0x1fffe8, 21), (0x7ffff3, 23),
    (0x3fffea, 22), (0x3fffeb, 22), (0x1ffffee, 25), (0x1ffffef, 25),
    (0xfffff4, 24), (0xfffff5, 24), (0x3ffffea, 26), (0x7ffff4, 23),
    (0x3ffffeb, 26), (0x7ffffe6, 27), (0x3ffffec, 26), (0x3ffffed, 26),
    (0x7ffffe7, 27), (0x7ffffe8, 27), (0x7ffffe9, 27), (0x7ffffea, 27),
    (0x7ffffeb, 27), (0xffffffe, 28), (0x7ffffec, 27), (0x7ffffed, 27),
    (0x7ffffee, 27), (0x7ffffef, 27), (0x7fffff0, 27), (0x3ffffee, 26),
  ]

  private static let trie: [Node] = {
    var nodes = [Node()]
    for (sym, entry) in codes.enumerated() {
      var cur = 0
      for shift in stride(from: Int(entry.1) - 1, through: 0, by: -1) {
        let bit = (entry.0 >> shift) & 1
        if bit == 0 {
          if nodes[cur].left == -1 {
            nodes[cur].left = nodes.count
            nodes.append(Node())
          }
          cur = nodes[cur].left
        } else {
          if nodes[cur].right == -1 {
            nodes[cur].right = nodes.count
            nodes.append(Node())
          }
          cur = nodes[cur].right
        }
      }
      nodes[cur].symbol = Int16(sym)
    }
    return nodes
  }()

  static func decode(_ bytes: ArraySlice<UInt8>) throws -> Data {
    var out = Data()
    out.reserveCapacity(bytes.count)
    var node = 0
    var bitsInPath = 0
    var allOnes = true

    for byte in bytes {
      for shift in stride(from: 7, through: 0, by: -1) {
        let bit = (byte >> shift) & 1
        bitsInPath += 1
        if bit == 0 { allOnes = false }
        let next = (bit == 0) ? trie[node].left : trie[node].right
        guard next != -1 else { throw HTTP2Error.hpackError("invalid Huffman code") }
        node = next
        if trie[node].symbol >= 0 {
          out.append(UInt8(trie[node].symbol))
          node = 0
          bitsInPath = 0
          allOnes = true
        }
      }
    }
    // RFC 7541 §5.2: trailing padding must be at most 7 bits and strictly 1s (prefix of EOS).
    if bitsInPath > 0 {
      guard bitsInPath <= 7 && allOnes else {
        throw HTTP2Error.hpackError("invalid Huffman padding")
      }
    }
    return out
  }
}

// MARK: - Native HTTP/2 + gRPC Bidirectional Stream over Network.framework

/// Single-stream HTTP/2 gRPC client over Apple's `Network.framework` (TLS + ALPN `h2`).
/// Zero external dependencies; starts TLS immediately so connection setup overlaps speech.
public final class HTTP2GRPCStream: GRPCStream, @unchecked Sendable {
  private static let streamID: UInt32 = 1
  private static let receiveWindowSize: UInt32 = 4 * 1024 * 1024
  private static let windowReplenishThreshold: UInt32 = 2 * 1024 * 1024

  private let queue = DispatchQueue(label: "just-speak.http2", qos: .userInitiated)
  private let host: String
  private let port: UInt16
  private var connection: NWConnection?

  // All state below is accessed exclusively on `queue`.
  private var _onEvent: (@Sendable (GRPCStreamEvent) -> Void)?
  private var tlsReady = false
  private var headersSent = false
  private var pendingHeaders: [(String, String)]?
  private var pendingData = Data()
  private var endStreamQueued = false
  private var endStreamSent = false
  private var closed = false

  private var peerMaxFrameSize = 16_384
  private var peerInitialWindowSize = 65_535
  private var connectionSendWindow = 65_535
  private var streamSendWindow = 65_535
  private var unackedConnectionBytes: UInt32 = 0
  private var unackedStreamBytes: UInt32 = 0

  private var frameBuffer = HTTP2FrameBuffer()
  private var hpackDecoder = HPACKDecoder()
  private var headerBlock = Data()
  private var headerBlockEndStream = false
  private var collectingHeaders = false
  private var responseHTTPStatus: String?
  private var grpcStatus: Int?
  private var grpcMessage: String?
  private var messageBuffer = GRPCMessageBuffer()

  public var onEvent: (@Sendable (GRPCStreamEvent) -> Void)? {
    get { queue.sync { _onEvent } }
    set { queue.sync { _onEvent = newValue } }
  }

  public init(host: String, port: UInt16 = 443) {
    self.host = host
    self.port = port
  }

  deinit {
    connection?.cancel()
  }

  /// Begin TCP + TLS (ALPN h2) connection immediately, before headers/token are ready.
  public func connect() {
    queue.async { self.connectLocked() }
  }

  public func start(headers: [(String, String)]) {
    queue.async {
      guard !self.closed else { return }
      self.pendingHeaders = headers
      self.connectLocked()
      self.flushLocked()
    }
  }

  public func send(_ payload: Data) {
    queue.async {
      guard !self.closed, !self.endStreamQueued else { return }
      self.pendingData.append(GRPCFramer.encode(payload))
      self.flushLocked()
    }
  }

  public func finishSending() {
    queue.async {
      guard !self.closed, !self.endStreamQueued else { return }
      self.endStreamQueued = true
      self.flushLocked()
    }
  }

  public func cancel() {
    queue.async {
      guard !self.closed else { return }
      if self.headersSent, let conn = self.connection {
        let rst = HTTP2Frame.rstStream(streamID: Self.streamID, errorCode: 0x8).serialize()  // CANCEL
        conn.send(content: rst, completion: .idempotent)
      }
      self.teardownLocked()
    }
  }

  // MARK: - Connection Lifecycle (queue-isolated)

  private func connectLocked() {
    guard connection == nil, !closed else { return }
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "h2")
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let params = NWParameters(tls: tls, tcp: tcp)
    guard let nwPort = NWEndpoint.Port(rawValue: port) else {
      failLocked("invalid port \(port)")
      return
    }
    let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
    connection = conn
    conn.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        self.tlsReady = true
        self.sendPrefaceLocked()
        self.receiveLoopLocked()
        self.flushLocked()
      case .failed(let error):
        self.failLocked(error.localizedDescription)
      case .waiting(let error):
        // Fail fast on non-connectivity network errors (DNS/TLS) rather than hanging.
        if case .dns = error {
          self.failLocked(error.localizedDescription)
        } else if case .tls = error {
          self.failLocked(error.localizedDescription)
        }
      default:
        break
      }
    }
    conn.start(queue: queue)
  }

  private func sendPrefaceLocked() {
    var initial = HTTP2Frame.clientPreface
    initial.append(HTTP2Frame.settings([
      (0x02, 0),                        // SETTINGS_ENABLE_PUSH = 0
      (0x04, Self.receiveWindowSize),   // SETTINGS_INITIAL_WINDOW_SIZE = 4 MB
      (0x05, 16_384),                   // SETTINGS_MAX_FRAME_SIZE = 16 KB
    ]).serialize())
    let connIncrement = Self.receiveWindowSize - 65_535
    initial.append(HTTP2Frame.windowUpdate(streamID: 0, increment: connIncrement).serialize())
    rawSendLocked(initial)
  }

  private func flushLocked() {
    guard !closed, tlsReady else { return }
    if !headersSent, let headers = pendingHeaders {
      pendingHeaders = nil
      headersSent = true
      let block = HPACK.encode(headers)
      sendHeaderBlockLocked(block)
    }
    guard headersSent else { return }
    while !pendingData.isEmpty {
      let available = min(connectionSendWindow, streamSendWindow, peerMaxFrameSize, pendingData.count)
      guard available > 0 else { return }
      let chunk = Data(pendingData.prefix(available))
      pendingData.removeFirst(available)
      connectionSendWindow -= available
      streamSendWindow -= available
      let isFinal = pendingData.isEmpty && endStreamQueued
      if isFinal { endStreamSent = true }
      let frame = HTTP2Frame(type: HTTP2Frame.FrameType.data,
                             flags: isFinal ? HTTP2Frame.Flags.endStream : 0,
                             streamID: Self.streamID,
                             payload: chunk)
      rawSendLocked(frame.serialize())
    }
    if endStreamQueued && !endStreamSent {
      endStreamSent = true
      let frame = HTTP2Frame(type: HTTP2Frame.FrameType.data,
                             flags: HTTP2Frame.Flags.endStream,
                             streamID: Self.streamID,
                             payload: Data())
      rawSendLocked(frame.serialize())
    }
  }

  private func sendHeaderBlockLocked(_ block: Data) {
    let maxSize = max(peerMaxFrameSize, 16_384)
    if block.count <= maxSize {
      let frame = HTTP2Frame(type: HTTP2Frame.FrameType.headers,
                             flags: HTTP2Frame.Flags.endHeaders,
                             streamID: Self.streamID,
                             payload: block)
      rawSendLocked(frame.serialize())
      return
    }
    var offset = 0
    while offset < block.count {
      let end = min(offset + maxSize, block.count)
      let slice = Data(block[offset..<end])
      let isFirst = offset == 0
      let isLast = end == block.count
      let frame = HTTP2Frame(type: isFirst ? HTTP2Frame.FrameType.headers : HTTP2Frame.FrameType.continuation,
                             flags: isLast ? HTTP2Frame.Flags.endHeaders : 0,
                             streamID: Self.streamID,
                             payload: slice)
      rawSendLocked(frame.serialize())
      offset = end
    }
  }

  private func rawSendLocked(_ data: Data) {
    connection?.send(content: data, completion: .contentProcessed { [weak self] error in
      if let error, let self { self.failLocked(error.localizedDescription) }
    })
  }

  private func receiveLoopLocked() {
    guard !closed, let conn = connection else { return }
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
      guard let self, !self.closed else { return }
      if let content, !content.isEmpty {
        self.frameBuffer.append(content)
        do {
          while let frame = self.frameBuffer.nextFrame() {
            try self.handleFrameLocked(frame)
            if self.closed { return }
          }
        } catch {
          self.failLocked("\(error)")
          return
        }
      }
      if let error {
        self.failLocked(error.localizedDescription)
        return
      }
      if isComplete {
        self.failLocked("connection closed before stream completed")
        return
      }
      self.receiveLoopLocked()
    }
  }

  private func handleFrameLocked(_ frame: HTTP2Frame) throws {
    if collectingHeaders && frame.type != HTTP2Frame.FrameType.continuation {
      throw HTTP2Error.protocolError("expected CONTINUATION frame")
    }
    switch frame.type {
    case HTTP2Frame.FrameType.settings:
      if (frame.flags & HTTP2Frame.Flags.ack) == 0 {
        parseSettingsLocked(frame.payload)
        rawSendLocked(HTTP2Frame.settings(ack: true).serialize())
      }

    case HTTP2Frame.FrameType.ping:
      if (frame.flags & HTTP2Frame.Flags.ack) == 0 && frame.payload.count == 8 {
        rawSendLocked(HTTP2Frame.ping(payload: frame.payload, ack: true).serialize())
      }

    case HTTP2Frame.FrameType.windowUpdate:
      guard frame.payload.count == 4 else { return }
      let inc = Int(readUInt32BE(frame.payload, at: 0) & 0x7FFF_FFFF)
      if frame.streamID == 0 {
        connectionSendWindow += inc
      } else if frame.streamID == Self.streamID {
        streamSendWindow += inc
      }
      flushLocked()

    case HTTP2Frame.FrameType.headers:
      guard frame.streamID == Self.streamID else { return }
      headerBlock = try frame.unpaddedPayload()
      headerBlockEndStream = (frame.flags & HTTP2Frame.Flags.endStream) != 0
      if (frame.flags & HTTP2Frame.Flags.endHeaders) != 0 {
        try finishHeaderBlockLocked()
      } else {
        collectingHeaders = true
      }

    case HTTP2Frame.FrameType.continuation:
      guard frame.streamID == Self.streamID else { return }
      headerBlock.append(frame.payload)
      if (frame.flags & HTTP2Frame.Flags.endHeaders) != 0 {
        collectingHeaders = false
        try finishHeaderBlockLocked()
      }

    case HTTP2Frame.FrameType.data:
      guard frame.streamID == Self.streamID else { return }
      let rawLen = UInt32(frame.payload.count)
      if rawLen > 0 {
        unackedConnectionBytes += rawLen
        unackedStreamBytes += rawLen
        if unackedConnectionBytes >= Self.windowReplenishThreshold {
          rawSendLocked(HTTP2Frame.windowUpdate(streamID: 0, increment: unackedConnectionBytes).serialize())
          unackedConnectionBytes = 0
        }
        if unackedStreamBytes >= Self.windowReplenishThreshold {
          rawSendLocked(HTTP2Frame.windowUpdate(streamID: Self.streamID, increment: unackedStreamBytes).serialize())
          unackedStreamBytes = 0
        }
      }
      let body = try frame.unpaddedPayload()
      if !body.isEmpty {
        messageBuffer.append(body)
        while let msg = try messageBuffer.nextMessage() {
          _onEvent?(.message(msg))
        }
      }
      if (frame.flags & HTTP2Frame.Flags.endStream) != 0 {
        finishStreamLocked()
      }

    case HTTP2Frame.FrameType.rstStream:
      guard frame.streamID == Self.streamID else { return }
      let code = frame.payload.count >= 4 ? readUInt32BE(frame.payload, at: 0) : 0
      failLocked("stream reset by peer (HTTP/2 error \(code))")

    case HTTP2Frame.FrameType.goaway:
      let code = frame.payload.count >= 8 ? readUInt32BE(frame.payload, at: 4) : 0
      let debug = frame.payload.count > 8 ? String(decoding: frame.payload.dropFirst(8), as: UTF8.self) : ""
      let suffix = debug.isEmpty ? "" : ": \(debug)"
      failLocked("server sent GOAWAY (code \(code)\(suffix))")

    default:
      break
    }
  }

  private func parseSettingsLocked(_ payload: Data) {
    let base = payload.startIndex
    var i = 0
    while i + 6 <= payload.count {
      let id = (UInt16(payload[base + i]) << 8) | UInt16(payload[base + i + 1])
      let value = readUInt32BE(payload, at: i + 2)
      switch id {
      case 0x04:  // SETTINGS_INITIAL_WINDOW_SIZE
        let newInitial = Int(value)
        streamSendWindow += newInitial - peerInitialWindowSize
        peerInitialWindowSize = newInitial
      case 0x05:  // SETTINGS_MAX_FRAME_SIZE
        peerMaxFrameSize = max(16_384, min(Int(value), 16_777_215))
      default:
        break
      }
      i += 6
    }
  }

  private func finishHeaderBlockLocked() throws {
    let headers = try hpackDecoder.decode(headerBlock)
    headerBlock = Data()
    for (k, v) in headers {
      switch k {
      case ":status": responseHTTPStatus = v
      case "grpc-status": grpcStatus = Int(v)
      case "grpc-message": grpcMessage = GRPCFramer.decodeStatusMessage(v)
      default: break
      }
    }
    if headerBlockEndStream {
      finishStreamLocked()
    }
  }

  private func finishStreamLocked() {
    let event: GRPCStreamEvent
    if let status = grpcStatus {
      event = .closed(status: status, message: grpcMessage)
    } else if let http = responseHTTPStatus, http != "200" {
      event = .failure("HTTP \(http)")
    } else {
      event = .closed(status: 0, message: grpcMessage)
    }
    let callback = _onEvent
    teardownLocked()
    callback?(event)
  }

  private func failLocked(_ message: String) {
    guard !closed else { return }
    let callback = _onEvent
    teardownLocked()
    callback?(.failure(message))
  }

  private func teardownLocked() {
    closed = true
    _onEvent = nil
    pendingHeaders = nil
    pendingData = Data()
    connection?.stateUpdateHandler = nil
    connection?.cancel()
    connection = nil
  }

  private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
    let s = data.startIndex + offset
    return (UInt32(data[s]) << 24)
      | (UInt32(data[s + 1]) << 16)
      | (UInt32(data[s + 2]) << 8)
      | UInt32(data[s + 3])
  }
}
