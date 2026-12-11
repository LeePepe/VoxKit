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
    guard size > 0 else { return data }
    return Data(destination.prefix(size))
}
