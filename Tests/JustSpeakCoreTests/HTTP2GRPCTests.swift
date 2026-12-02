import Foundation
import Testing
@testable import JustSpeakCore

@Suite struct HTTP2GRPCTests {
  private func hex(_ s: String) -> Data {
    let cleaned = s.filter { !$0.isWhitespace }
    var data = Data()
    var i = cleaned.startIndex
    while i < cleaned.endIndex {
      let next = cleaned.index(i, offsetBy: 2)
      data.append(UInt8(cleaned[i..<next], radix: 16)!)
      i = next
    }
    return data
  }

  @Test func hpackRoundTripsRequestHeaders() throws {
    let headers = [
      (":method", "POST"),
      (":scheme", "https"),
      (":path", "/google.cloud.speech.v2.Speech/StreamingRecognize"),
      (":authority", "us-speech.googleapis.com"),
      ("content-type", "application/grpc"),
      ("te", "trailers"),
      ("authorization", "Bearer ya29.secret-token"),
      ("x-goog-request-params", "recognizer=projects%2Fdemo%2Flocations%2Fus%2Frecognizers%2F_"),
    ]
    let encoded = HPACK.encode(headers)
    var decoder = HPACKDecoder()
    let decoded = try decoder.decode(encoded)
    #expect(decoded.count == headers.count)
    for (a, b) in zip(headers, decoded) {
      #expect(a.0 == b.0 && a.1 == b.1)
    }
  }

  @Test func hpackDecodesRFC7541HuffmanAndDynamicTableVectors() throws {
    // RFC 7541 Appendix C.4.1 -> C.4.2 (Requests with Huffman Coding + Dynamic Table Reuse)
    var decoder = HPACKDecoder()

    // C.4.1: :method GET, :scheme http, :path /, :authority www.example.com (Huffman)
    let first = hex("8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff")
    let h1 = try decoder.decode(first)
    #expect(h1.map { "\($0.0)=\($0.1)" } == [
      ":method=GET",
      ":scheme=http",
      ":path=/",
      ":authority=www.example.com",
    ])

    // C.4.2: reuses dynamic table index 62 (:authority=www.example.com) + adds cache-control: no-cache (Huffman)
    let second = hex("8286 84be 5886 a8eb 1064 9cbf")
    let h2 = try decoder.decode(second)
    #expect(h2.map { "\($0.0)=\($0.1)" } == [
      ":method=GET",
      ":scheme=http",
      ":path=/",
      ":authority=www.example.com",
      "cache-control=no-cache",
    ])
  }

  @Test func http2FrameSerializationAndUnpadding() throws {
    let f1 = HTTP2Frame.settings([(0x02, 0), (0x04, 4_194_304)])
    let f2 = HTTP2Frame(type: HTTP2Frame.FrameType.data,
                        flags: HTTP2Frame.Flags.endStream | HTTP2Frame.Flags.padded,
                        streamID: 1,
                        payload: Data([0x02]) + Data("hello".utf8) + Data([0x00, 0x00]))
    let combined = f1.serialize() + f2.serialize()

    var buf = HTTP2FrameBuffer()
    // Feed byte-by-byte to verify arbitrary chunking
    var frames: [HTTP2Frame] = []
    for byte in combined {
      buf.append(Data([byte]))
      while let frame = buf.nextFrame() {
        frames.append(frame)
      }
    }
    #expect(frames.count == 2)
    #expect(frames[0] == f1)
    #expect(frames[1].streamID == 1)
    #expect(try frames[1].unpaddedPayload() == Data("hello".utf8))
  }

  @Test func grpcFramerSplitsAndReassemblesAcrossBoundaries() throws {
    let m1 = Data("first-message".utf8)
    let m2 = Data([0x01, 0x02, 0x03, 0x04])
    let wire = GRPCFramer.encode(m1) + GRPCFramer.encode(m2)

    var buffer = GRPCMessageBuffer()
    var out: [Data] = []
    for start in stride(from: 0, to: wire.count, by: 3) {
      let end = min(start + 3, wire.count)
      buffer.append(wire.subdata(in: start..<end))
      while let msg = try buffer.nextMessage() {
        out.append(msg)
      }
    }
    #expect(out == [m1, m2])
    #expect(GRPCFramer.decodeStatusMessage("Invalid%20argument%3A%20bad%20model") == "Invalid argument: bad model")
  }
}
