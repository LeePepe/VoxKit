import Foundation
import Compression

func gzip(_ data: Data) -> Data {
    guard !data.isEmpty else { return data }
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
    guard size > 6 else { return data }
    let deflate = destination.dropFirst(2).dropLast(4)
    var result = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
    result.append(contentsOf: deflate)
    var checksum = crc32(source)
    result.append(contentsOf: withUnsafeBytes(of: &checksum) { Array($0) })
    var length = UInt32(truncatingIfNeeded: source.count)
    result.append(contentsOf: withUnsafeBytes(of: &length) { Array($0) })
    return result
}

private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xffffffff
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb88320 &* (crc & 1)) }
    }
    return crc ^ 0xffffffff
}
