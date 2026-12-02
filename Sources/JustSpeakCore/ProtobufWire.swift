import Foundation

public enum ProtoError: Error, CustomStringConvertible, Equatable, Sendable {
  case truncated
  case malformedVarint
  case invalidWireType(UInt8)

  public var description: String {
    switch self {
    case .truncated: return "truncated protobuf payload"
    case .malformedVarint: return "malformed protobuf varint"
    case .invalidWireType(let t): return "unsupported protobuf wire type \(t)"
    }
  }
}

/// Minimal zero-dependency Protobuf v3 wire format encoder.
public struct ProtoWriter: Sendable {
  public private(set) var data = Data()

  public init() {}

  public mutating func writeVarint(_ value: UInt64) {
    var v = value
    while true {
      if v < 0x80 {
        data.append(UInt8(v))
        return
      }
      data.append(UInt8((v & 0x7F) | 0x80))
      v >>= 7
    }
  }

  public mutating func writeTag(field: Int, wireType: UInt8) {
    writeVarint((UInt64(field) << 3) | UInt64(wireType))
  }

  public mutating func writeInt32(field: Int, value: Int32, omitIfDefault: Bool = true) {
    if omitIfDefault && value == 0 { return }
    writeTag(field: field, wireType: 0)
    writeVarint(UInt64(bitPattern: Int64(value)))
  }

  public mutating func writeBool(field: Int, value: Bool, omitIfDefault: Bool = true) {
    if omitIfDefault && !value { return }
    writeTag(field: field, wireType: 0)
    data.append(value ? 1 : 0)
  }

  public mutating func writeFloat(field: Int, value: Float, omitIfDefault: Bool = true) {
    if omitIfDefault && value == 0 { return }
    writeTag(field: field, wireType: 5)
    var bits = value.bitPattern.littleEndian
    withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
  }

  public mutating func writeBytes(field: Int, value: Data, omitIfEmpty: Bool = true) {
    if omitIfEmpty && value.isEmpty { return }
    writeTag(field: field, wireType: 2)
    writeVarint(UInt64(value.count))
    data.append(value)
  }

  public mutating func writeString(field: Int, value: String, omitIfEmpty: Bool = true) {
    if omitIfEmpty && value.isEmpty { return }
    writeBytes(field: field, value: Data(value.utf8), omitIfEmpty: omitIfEmpty)
  }

  public mutating func writeMessage(field: Int, omitIfEmpty: Bool = true, _ build: (inout ProtoWriter) -> Void) {
    var sub = ProtoWriter()
    build(&sub)
    if omitIfEmpty && sub.data.isEmpty { return }
    writeBytes(field: field, value: sub.data, omitIfEmpty: false)
  }
}

/// Minimal zero-dependency Protobuf v3 wire format decoder.
public struct ProtoReader: Sendable {
  private let bytes: [UInt8]
  private var offset = 0

  public init(_ data: Data) {
    self.bytes = Array(data)
  }

  public var isAtEnd: Bool { offset >= bytes.count }

  public mutating func readTag() throws -> (field: Int, wireType: UInt8)? {
    guard !isAtEnd else { return nil }
    let raw = try readVarint()
    let wireType = UInt8(raw & 0x07)
    let field = Int(raw >> 3)
    guard field > 0 else { throw ProtoError.malformedVarint }
    return (field, wireType)
  }

  public mutating func readVarint() throws -> UInt64 {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while offset < bytes.count {
      let b = bytes[offset]
      offset += 1
      result |= UInt64(b & 0x7F) << shift
      if (b & 0x80) == 0 {
        return result
      }
      shift += 7
      if shift >= 64 { throw ProtoError.malformedVarint }
    }
    throw ProtoError.truncated
  }

  public mutating func readBool() throws -> Bool {
    try readVarint() != 0
  }

  public mutating func readInt32() throws -> Int32 {
    Int32(truncatingIfNeeded: try readVarint())
  }

  public mutating func readFloat() throws -> Float {
    guard offset + 4 <= bytes.count else { throw ProtoError.truncated }
    let bits = UInt32(bytes[offset])
      | (UInt32(bytes[offset + 1]) << 8)
      | (UInt32(bytes[offset + 2]) << 16)
      | (UInt32(bytes[offset + 3]) << 24)
    offset += 4
    return Float(bitPattern: bits)
  }

  public mutating func readBytes() throws -> Data {
    let length = Int(try readVarint())
    guard length >= 0, offset + length <= bytes.count else { throw ProtoError.truncated }
    let slice = Data(bytes[offset..<(offset + length)])
    offset += length
    return slice
  }

  public mutating func readString() throws -> String {
    String(decoding: try readBytes(), as: UTF8.self)
  }

  public mutating func skip(wireType: UInt8) throws {
    switch wireType {
    case 0:
      _ = try readVarint()
    case 1:
      guard offset + 8 <= bytes.count else { throw ProtoError.truncated }
      offset += 8
    case 2:
      _ = try readBytes()
    case 5:
      guard offset + 4 <= bytes.count else { throw ProtoError.truncated }
      offset += 4
    default:
      throw ProtoError.invalidWireType(wireType)
    }
  }
}
