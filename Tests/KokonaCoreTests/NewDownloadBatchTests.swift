import XCTest
@testable import KokonaCore

@MainActor
final class NewDownloadBatchTests: XCTestCase {
    private let first = "https://example.org/a.zip"
    private let second = "https://example.org/b.zip"
    private let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"

    func testInvalidLinePreventsAnySubmissionUntilCorrected() async {
        var added: [String] = []
        for invalid in ["abc", "magnet:?dn=broken"] {
            let failure = await NewDownloadBatch.submit("\(first)\n\(invalid)", confirmMagnet: { _ in
                XCTFail("校验失败不应弹确认窗")
            }, add: { added.append($0) })
            XCTAssertNotNil(failure)
            XCTAssertNil(failure?.retryText)
            XCTAssertTrue(added.isEmpty)
        }
        let result = await NewDownloadBatch.submit("\(first)\r\n\(second)\n \(first) ",
                                                   confirmMagnet: { _ in XCTFail() }, add: { added.append($0) })
        XCTAssertNil(result)
        XCTAssertEqual(added, [first, second])
    }

    func testRetryOnlyResubmitsFailedLines() async throws {
        var added: [String] = []
        let failure = await NewDownloadBatch.submit("\(first)\n\(second)\n\(magnet)",
                                                   confirmMagnet: { _ in XCTFail() }) { url in
            if url == self.second { throw CocoaError(.fileWriteNoPermission) }
            added.append(url)
        }
        XCTAssertEqual(added, [first, magnet])
        let retry = try XCTUnwrap(failure?.retryText)
        XCTAssertEqual(retry, second)
        let result = await NewDownloadBatch.submit(retry, confirmMagnet: { _ in XCTFail() }, add: { added.append($0) })
        XCTAssertNil(result)
        XCTAssertEqual(added, [first, magnet, second])
    }

    func testSingleMagnetStillRequiresConfirmation() async {
        var confirmed: [String] = []
        let result = await NewDownloadBatch.submit(magnet, confirmMagnet: { confirmed.append($0) },
                                                   add: { _ in XCTFail("单条磁力不可直接提交") })
        XCTAssertNil(result)
        XCTAssertEqual(confirmed, [magnet])
    }
}
