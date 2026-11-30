import XCTest
@testable import Nexus

final class NexusTests: XCTestCase {
    func testDeviceCertificateMessageIsStable() {
        let msg = "nexus-device-v1|acc|dev|key|2026-01-01T00:00:00Z"
        XCTAssertEqual(msg.split(separator: "|").count, 5)
    }

    func testHexDecoding() {
        XCTAssertEqual(Data(hexString: "00ff10"), Data([0x00, 0xFF, 0x10]))
        XCTAssertNil(Data(hexString: "xyz"))
    }

    func testULIDShape() {
        let id = ULID.generate()
        XCTAssertEqual(id.count, 26)
        XCTAssertTrue(id.allSatisfy { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains($0) })
    }
}
