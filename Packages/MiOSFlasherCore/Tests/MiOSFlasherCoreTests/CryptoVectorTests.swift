import XCTest
@testable import MiOSFlasherCore

final class CryptoVectorTests: XCTestCase {
    func testDigests() {
        XCTAssertEqual(Hex.encode(MD5Hash.hash(Array("abc".utf8))), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(Hex.encode(MD5Hash.hash([])), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(Hex.encode(SHA1Hash.hash(Array("abc".utf8))), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(Hex.encode(SHA1Hash.hash(Array("ninebot".utf8))), "1a86b87ae74e226daef6c5cc110274c7dfb3596d")
        XCTAssertEqual(Hex.encode(SHA256Hash.hash(Array("abc".utf8))), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(Hex.encode(SHA256Hash.hash([])), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testCRC32() {
        XCTAssertEqual(CRC32.checksum(Array("abc".utf8)), 0x3524_41C2)
        XCTAssertEqual(CRC32.checksum(Array("ninebot".utf8)), 0xBDBA_A54A)
    }

    /// FIPS-197 Appendix C.1
    func testAES128() {
        let key = Hex.decode("000102030405060708090a0b0c0d0e0f")
        let plain = Hex.decode("00112233445566778899aabbccddeeff")
        XCTAssertEqual(Hex.encode(AES128(key: key).encrypt(plain)), "69c4e0d86a7b0430d8cdb78070b4c55a")
    }

    /// Vectors generated with the original Android `NinebotEncryption2` class.
    func testEncryption2MatchesAndroid() throws {
        let encryption = NinebotEncryption2(bluetoothName: "NBC1234567890AB")
        XCTAssertEqual(Hex.encode(try encryption.encryptInitial(Hex.decode("5AA5003E045B00"))),
                       "5aa5007148b726000062ff0000")
        XCTAssertEqual(Hex.encode(try encryption.decryptInitial(Hex.decode("5AA5003E045B0000000000000000"))),
                       "5aa5007148b7261b")

        let auth = Hex.decode("00112233445566778899aabbccddeeff")
        let password = Hex.decode("0f0e0d0c0b0a09080706050403020100")
        try encryption.establish(password16: password, auth16: auth)

        let serialAuth = Hex.decode("5AA50E3E045D004E4243313233343536373839304142")
        XCTAssertEqual(Hex.encode(try encryption.encryptFrame(counter: 2, plainFrame: serialAuth)),
                       "5aa50e76ae7ab527bf1a9edce352e82357332cf9f136aef6bc340002")
        XCTAssertEqual(Hex.encode(try encryption.encryptFrame(counter: 300, plainFrame: serialAuth)),
                       "5aa50eb3785ea221d536df20bce46c7b628e45686a39d6e0802d012c")

        let pairPlain = Hex.decode("5AA5103E045C0000112233445566778899AABBCCDDEEFF00112233445566778899AABBCCDDEEFF")
        XCTAssertEqual(Hex.encode(try encryption.encryptFrame(counter: 7, plainFrame: pairPlain)),
                       "5aa5107854bb4bba1850627f6728da487f21d2aad6dd804d3946f703615368db9a4d3b1ed71bb378d77e8f0007")

        let fallback = NinebotEncryption2(bluetoothName: "NBC1234567890AB")
        try fallback.establishPairing(auth16: auth)
        XCTAssertEqual(Hex.encode(try fallback.encryptFrame(counter: 5, plainFrame: serialAuth)),
                       "5aa50e438c0ba8ee32c4e15b2fe4af58a537ff862729e3c693840005")

        let wire = try encryption.encryptFrame(counter: 2, plainFrame: serialAuth)
        let decoded = try encryption.decryptFrame(wire)
        XCTAssertTrue(decoded.valid)
        XCTAssertEqual(decoded.counter, 2)
        XCTAssertEqual(decoded.plain, serialAuth)
    }

    func testWireFrameSplit() throws {
        let frame = try NinebotFrame.buildPlain(dst: NinebotFrame.boardTft, cmd: 4, index: 0x5B, payload: [])
        XCTAssertEqual(Hex.encode(frame), "5aa5003e23045b")
        let wire = Hex.decode("5aa5007148b726000062ff0000") + Hex.decode("5aa5007148b726000062ff0001")[0..<5]
        let popped = NinebotFrame.popWireFrame(wire)
        XCTAssertNotNil(popped)
        XCTAssertEqual(popped?.consumed, 13)
        XCTAssertEqual(Hex.encode(popped!.frame), "5aa5007148b726000062ff0000")
    }

    func testIapFrameRoundTrip() throws {
        let payload = Array(0..<64).map { UInt8($0) }
        let frame = try NinebotFrame.buildIap(dst: NinebotFrame.boardTft, cmd: 8, index: 3, payload: payload)
        XCTAssertEqual(frame.count, 64 + 9)
        let popped = NinebotFrame.popIapFrame([0x00, 0x11] + frame)
        XCTAssertEqual(popped?.frame.cmd, 8)
        XCTAssertEqual(popped?.frame.dst, NinebotFrame.boardTft)
        XCTAssertEqual(popped?.frame.index, 3)
        XCTAssertEqual(popped?.frame.payload, payload)
        XCTAssertEqual(popped?.consumed, frame.count + 2)
    }
}
