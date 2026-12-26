import XCTest
@testable import KokonaCore

/// infohash 提取：磁力 xt=urn:btih（40 位 hex / 32 位 base32），.torrent 取 info 的 SHA1。
final class BtHashUtilTests: XCTestCase {
    private static let hex40Lower = "0123456789abcdef0123456789abcdef01234567"
    private static let hex40Upper = "0123456789ABCDEF0123456789ABCDEF01234567"

    func testMagnetStandard40HexRecognized() {
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(BtHashUtilTests.hex40Lower)"), BtHashUtilTests.hex40Lower)
    }

    func testMagnetUppercaseHexNormalizedToLower() {
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(BtHashUtilTests.hex40Upper)"), BtHashUtilTests.hex40Lower)
    }

    func testMagnetParamOrderIndependentAndTruncatedAtAmpersand() {
        let magnet = "magnet:?dn=name&xt=urn:btih:\(BtHashUtilTests.hex40Lower)&tr=http%3A%2F%2Ftracker.invalid"
        XCTAssertEqual(BtHashUtil.fromMagnet(magnet), BtHashUtilTests.hex40Lower)
    }

    func testMagnet32Base32ConvertedToHex() {
        var raw = [UInt8](repeating: 0, count: 20)
        var state = UInt64(5)
        for i in 0..<20 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            raw[i] = UInt8((state >> 33) & 0xFF)
        }
        let expected = raw.map { String(format: "%02x", $0) }.joined()
        let b32 = base32(raw)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(b32)"), expected)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(b32.lowercased())"), expected)
    }

    func testMagnetUnparseableReturnsNil() {
        let cases: [String?] = [
            nil, "", "   ", "magnet:?dn=no-hash-here", "magnet:?xt=urn:btih:tooshort",
            "magnet:?xt=urn:btmh:1220\(BtHashUtilTests.hex40Lower)",
            "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef0123456g",
            "https://example.com/file.zip"
        ]
        for input in cases {
            XCTAssertNil(BtHashUtil.fromMagnet(input), "input=\(input ?? "nil")")
        }
    }

    func testTorrentFromBytesComputesInfoHash() throws {
        // 构造最小合法 bencode，顶层含 announce 和 info
        let name = "test.bin"
        let pieces = [UInt8](repeating: 0xAB, count: 20)
        var info = Array("d".utf8)
        info += bencodeString("length") + bencodeInt(1000)
        info += bencodeString("name") + bencodeString(name)
        info += bencodeString("piece length") + bencodeInt(256)
        info += bencodeString("pieces") + bencodeBytes(pieces)
        info += Array("e".utf8)

        var torrent = Array("d".utf8)
        torrent += bencodeString("announce") + bencodeString("http://tracker.invalid/announce")
        torrent += bencodeString("info") + info
        torrent += Array("e".utf8)

        let hash = BtHashUtil.fromTorrent(Data(torrent))
        XCTAssertNotNil(hash)
        XCTAssertEqual(hash!.count, 40)
        XCTAssertTrue(hash!.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
    }

    func testMalformedTorrentReturnsNil() {
        XCTAssertNil(BtHashUtil.fromTorrent(Data()))
        XCTAssertNil(BtHashUtil.fromTorrent(Data(Array("x".utf8))))
        XCTAssertNil(BtHashUtil.fromTorrent(Data(Array("d".utf8) + Array("e".utf8))))
        // 畸形长度前缀（接近 int max）不应崩溃
        let bad = Data(Array("d".utf8) + Array("9".utf8) + Array("9".utf8) + Array("9".utf8) + Array(":".utf8) + Array("4".utf8) + Array("i".utf8) + Array("n".utf8) + Array("f".utf8) + Array("o".utf8) + Array("e".utf8))
        XCTAssertNil(BtHashUtil.fromTorrent(bad))
    }

    func testMagnetPercentEncodedUrnDecodedOnce() {
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn%3Abtih%3A\(BtHashUtilTests.hex40Lower)"), BtHashUtilTests.hex40Lower)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=URN%3Abtih%3A\(BtHashUtilTests.hex40Upper)"), BtHashUtilTests.hex40Lower)
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn%253Abtih%253A\(BtHashUtilTests.hex40Lower)"))
    }

    func testMagnetOnlyXtParameterIsAuthoritative() {
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?dn=btih:\(BtHashUtilTests.hex40Lower)"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?dn=btih%3A\(BtHashUtilTests.hex40Lower)"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?foox=urn:btih:\(BtHashUtilTests.hex40Lower)"))
        let real = "0123456789abcdef0123456789abcdef01234560"
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?dn=btih:\(BtHashUtilTests.hex40Lower)&xt=urn:btih:\(real)"), real)
    }

    func testMagnetMultipleXtUsesFirstValid() {
        let real = "0123456789abcdef0123456789abcdef01234567"
        let second = "1111111111111111111111111111111111111111"
        let short39 = String(repeating: "0", count: 39)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:short&xt=urn:btih:\(real)"), real)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:sha1:\(real)&xt=urn:btih:\(real)"), real)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(real)&xt=urn:btih:\(second)"), real)
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:short&xt=urn:btih:\(short39)"))
    }

    func testMagnetRejectsInvalidUrnAndHash() {
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:sha1:\(BtHashUtilTests.hex40Lower)"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:sha256:\(BtHashUtilTests.hex40Lower)"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(String(repeating: "0", count: 39))"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(String(repeating: "0", count: 41))"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(BtHashUtilTests.hex40Lower.dropLast())g"))
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(String(repeating: "A", count: 31))1"))
        // 缺少 query 分隔符
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:xt=urn:btih:\(BtHashUtilTests.hex40Lower)"))
    }

    func testMagnetNumberedXtFragmentAndSchemeCase() {
        let real = "0123456789abcdef0123456789abcdef01234567"
        let fake = String(repeating: "f", count: 40)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt.1=urn:btih:\(real)"), real)
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt.2=urn:btih:\(real)&xt.1=urn:sha1:\(fake)"), real)
        // 片段（#）之后的内容不属于 query
        XCTAssertEqual(BtHashUtil.fromMagnet("magnet:?xt=urn:btih:\(real)#fragment&xt=urn:sha1:\(fake)"), real)
        XCTAssertNil(BtHashUtil.fromMagnet("magnet:?dn=x#xt=urn:btih:\(real)"))
        XCTAssertEqual(BtHashUtil.fromMagnet("MAGNET:?XT=urn:btih:\(BtHashUtilTests.hex40Upper)"), real)
    }

    func testTorrentNestedValuesPreserveInfoByteRange() {
        // 期望 SHA1 = 36562060c169d736161acc03fc767d7f27925871
        let infoBytes = Array("d4:listl1:a1:bli1eei2ee3:key5:valuee".utf8)
        var torrent = Array("d".utf8)
        torrent += bencodeString("announce") + bencodeString("http://tracker.invalid/announce")
        torrent += bencodeString("comment") + bencodeString("before info")
        torrent += bencodeString("meta") + Array("l1:ai42el1:b1:cee".utf8)
        torrent += bencodeString("info") + infoBytes
        torrent += Array("e".utf8)
        XCTAssertEqual(BtHashUtil.fromTorrent(Data(torrent)), "36562060c169d736161acc03fc767d7f27925871")
        var torrent2 = Array("d".utf8)
        torrent2 += bencodeString("info") + infoBytes
        torrent2 += bencodeString("tail") + bencodeString("after info")
        torrent2 += Array("e".utf8)
        XCTAssertEqual(BtHashUtil.fromTorrent(Data(torrent2)), "36562060c169d736161acc03fc767d7f27925871")
    }

    func testTorrentDeeplyNestedBencodeFailsFastWithoutStackOverflow() {
        let depth = 100_000
        var bytes = Array("d4:info".utf8)
        bytes += [UInt8](repeating: UInt8(ascii: "l"), count: depth)
        bytes += [UInt8](repeating: UInt8(ascii: "e"), count: depth)
        bytes += [UInt8(ascii: "e")]
        let start = Date()
        XCTAssertNil(BtHashUtil.fromTorrent(Data(bytes)))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0)
    }

    func testTorrentModeratelyNestedValidBencodeAccepted() {
        let infoBytes = Array("d4:deepd1:ad1:bd1:cli1eeee4:name1:xe".utf8)
        var torrent = Array("d".utf8)
        torrent += bencodeString("info") + infoBytes
        torrent += Array("e".utf8)
        let hash = BtHashUtil.fromTorrent(Data(torrent))
        XCTAssertNotNil(hash)
        XCTAssertEqual(hash?.count, 40)
    }

    private func base32(_ raw: [UInt8]) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = ""
        var bits = 0
        var value = 0
        for b in raw {
            value = (value << 8) | Int(b)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[(value >> bits) & 31])
            }
        }
        if bits > 0 { out.append(alphabet[(value << (5 - bits)) & 31]) }
        return out
    }

    private func bencodeString(_ s: String) -> [UInt8] {
        let bytes = Array(s.utf8)
        return Array(String(bytes.count).utf8) + Array(":".utf8) + bytes
    }

    private func bencodeBytes(_ b: [UInt8]) -> [UInt8] {
        Array(String(b.count).utf8) + Array(":".utf8) + b
    }

    private func bencodeInt(_ n: Int) -> [UInt8] {
        Array("i\(n)e".utf8)
    }
}
