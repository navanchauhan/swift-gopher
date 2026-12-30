import Foundation
import Logging
import XCTest

@testable import swift_gopher

final class TextEncodingTests: XCTestCase {
    func testServesTextThatIsNotUTF8AsItsExactBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let art = Data([0xDB, 0xDB, 0xB1, 0x0D, 0x0A])
        try art.write(to: directory.appendingPathComponent("logo.nfo"))
        try "Café".write(to: directory.appendingPathComponent("menu.md"), atomically: true, encoding: .utf8)
        let processor = GopherRequestProcessor(
            logger: Logger(label: "test"), gopherdataDir: directory.path, gopherdataHost: "example.test",
            gopherdataPort: 70, enableSearch: false, disableGophermap: false)

        guard case .data(let data) = processor.process("/logo.nfo\r\n") else { return XCTFail("Expected data") }
        XCTAssertEqual(data, art)
        guard case .text(let text) = processor.process("/menu.md\r\n") else { return XCTFail("Expected text") }
        XCTAssertEqual(text, "Café")
    }
}
