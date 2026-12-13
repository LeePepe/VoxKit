import Foundation
import XCTest
@testable import VoxSpeech

final class VolcengineGzipTests: XCTestCase {
    func testGzipProducesRFC1952ForShortAndNormalBuffers() async throws {
        for input in [Data([0x01]), Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]), Data(repeating: 0x2a, count: 4_096)] {
            let compressed = gzip(input)
            XCTAssertEqual(Array(compressed.prefix(3)), [0x1f, 0x8b, 0x08])
            XCTAssertGreaterThanOrEqual(compressed.count, 18)
            XCTAssertEqual(Data(compressed.suffix(8)), Data(crc32Bytes(input) + littleEndianBytes(UInt32(input.count))))
#if os(macOS)
            let uncompressed = try await gunzip(compressed)
            XCTAssertEqual(uncompressed, input)
#endif
        }
    }

#if os(macOS)
    private func gunzip(_ data: Data) async throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-c"]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = pipe
        try process.run()
        let writer = Task {
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
        }
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        _ = await writer.result
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return output
    }
#endif

    private func crc32Bytes(_ data: Data) -> [UInt8] {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb88320 &* (crc & 1)) }
        }
        return littleEndianBytes(crc ^ 0xffffffff)
    }

    private func littleEndianBytes(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
