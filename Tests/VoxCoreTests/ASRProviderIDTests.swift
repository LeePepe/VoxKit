import XCTest
@testable import VoxCore

final class ASRProviderIDTests: XCTestCase {
    func testProviderIDsAreExtensibleAndMapLegacyValues() {
        XCTAssertEqual(ASRProviderID(ASRProviderType.apple), .apple)
        XCTAssertEqual(ASRProviderID(ASRProviderType.whisper), .whisper)
        XCTAssertEqual(ASRProviderID("vendor.new").legacyType, .custom)
        XCTAssertEqual(ASRProviderID.openAIRealtime.legacyType, .whisper)
    }
}
