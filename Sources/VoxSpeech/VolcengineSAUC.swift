import Foundation
import Compression

func gzip(_ data: Data) -> Data {
    let source = [UInt8](data)
    let destinationCapacity = max(64, source.count + source.count / 4 + 128)
    var destination = [UInt8](repeating: 0, count: destinationCapacity)
    let size = destination.withUnsafeMutableBytes { destinationBuffer in
        source.withUnsafeBytes { sourceBuffer in
            compression_encode_buffer(destinationBuffer.bindMemory(to: UInt8.self).baseAddress!, destinationCapacity,
                                      sourceBuffer.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                      nil, COMPRESSION_ZLIB)
        }
    }
    guard size > 0 else { return Data() }
    var result = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
    result.append(contentsOf: destination.prefix(size))
    var checksum = crc32(source).littleEndian
    result.append(contentsOf: withUnsafeBytes(of: &checksum) { Array($0) })
    var length = UInt32(truncatingIfNeeded: source.count).littleEndian
    result.append(contentsOf: withUnsafeBytes(of: &length) { Array($0) })
    return result
}

func gunzip(_ data: Data) -> Data? {
    let bytes = [UInt8](data)
    guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 0x08 else { return nil }
    let flags = bytes[3]
    var offset = 10
    if (flags & 0x04) != 0 {
        guard offset + 2 <= bytes.count - 8 else { return nil }
        let extraLen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        offset += 2 + extraLen
    }
    if (flags & 0x08) != 0 {
        while offset < bytes.count - 8 && bytes[offset] != 0 { offset += 1 }
        offset += 1
    }
    if (flags & 0x10) != 0 {
        while offset < bytes.count - 8 && bytes[offset] != 0 { offset += 1 }
        offset += 1
    }
    if (flags & 0x02) != 0 { offset += 2 }
    guard offset <= bytes.count - 8 else { return nil }
    let compressed = Array(bytes[offset..<(bytes.count - 8)])
    let trailerStart = bytes.count - 8
    let expectedCRC = UInt32(bytes[trailerStart])
        | (UInt32(bytes[trailerStart + 1]) << 8)
        | (UInt32(bytes[trailerStart + 2]) << 16)
        | (UInt32(bytes[trailerStart + 3]) << 24)
    let expectedSize = UInt32(bytes[trailerStart + 4])
        | (UInt32(bytes[trailerStart + 5]) << 8)
        | (UInt32(bytes[trailerStart + 6]) << 16)
        | (UInt32(bytes[trailerStart + 7]) << 24)
    let maxAllowed = 2 * 1_048_576
    guard Int(expectedSize) <= maxAllowed else { return nil }
    let capacity = max(64, Int(expectedSize) + 64)
    var destination = [UInt8](repeating: 0, count: capacity)
    let decodedSize = destination.withUnsafeMutableBytes { dst in
        compressed.withUnsafeBytes { src in
            compression_decode_buffer(
                dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                src.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                nil, COMPRESSION_ZLIB
            )
        }
    }
    guard decodedSize > 0 || expectedSize == 0 else { return nil }
    let output = Array(destination.prefix(decodedSize))
    guard UInt32(truncatingIfNeeded: output.count) == expectedSize, crc32(output) == expectedCRC else { return nil }
    return Data(output)
}

private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xffffffff
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb88320 &* (crc & 1)) }
    }
    return crc ^ 0xffffffff
}
