import XCTest
@testable import Vesta

/// The UAT seam's pure checks (synthetic values only). The hook that uses them is
/// compiled only in the UAT build configuration (`VESTA_UAT`).
final class UATSeamTests: XCTestCase {
    private let path = "/tmp/vesta-uat-example/credentials"
    private let origin = "https://127.0.0.1:8443"
    private var environment: [String: String] {
        [UATSeam.credentialsFileKey: path, UATSeam.originKey: origin]
    }

    func testParsesBothKeysAndIgnoresOtherLines() {
        let text = "# synthetic\nOTHER=x\n HESTIA_USER = uat-user \nHESTIA_PASSWORD=a=b c\nnot a pair\n"
        XCTAssertEqual(UATSeam.parse(text), .init(user: "uat-user", password: "a=b c"))
        XCTAssertEqual(UATSeam.parse("HESTIA_USER=uat-user\r\nHESTIA_PASSWORD=example\r\n"),
                       .init(user: "uat-user", password: "example"))
    }

    func testMissingOrEmptyValuesYieldNoCredentials() {
        XCTAssertNil(UATSeam.parse("HESTIA_USER=uat-user\n"))
        XCTAssertNil(UATSeam.parse("HESTIA_USER=\nHESTIA_PASSWORD=example\n"))
        XCTAssertNil(UATSeam.parse("HESTIA_USER=uat-user\nHESTIA_PASSWORD=   \n"))
    }

    func testPinnedLoopbackOrigins() {
        for accepted in ["https://127.0.0.1:8443", "https://127.1.2.3", "https://[::1]:8443", "HTTPS://127.0.0.1/"] {
            XCTAssertTrue(UATSeam.isPinnedLoopbackOrigin(URL(string: accepted)!), accepted)
        }
        for rejected in ["https://localhost:8443", "http://127.0.0.1:8927", "http://[::1]", "https://hestia.example",
                         "https://127.evil.example", "https://127.0.0.1.example", "https://10.0.0.5",
                         "https://192.168.1.2", "https://128.0.0.1", "https://127.0.0.256", "https://127.0.0",
                         "https://0127.0.0.1", "https://user@127.0.0.1", "https://127.0.0.1/api",
                         "https://127.0.0.1?x=1", "ftp://127.0.0.1", "https://[::2]"] {
            XCTAssertFalse(UATSeam.isPinnedLoopbackOrigin(URL(string: rejected)!), rejected)
        }
        XCTAssertTrue(UATSeam.isLoopbackIPLiteral("[::1]"))
        XCTAssertFalse(UATSeam.isLoopbackIPLiteral("localhost"))
        XCTAssertFalse(UATSeam.isLoopbackIPLiteral("１２７.0.0.1"), "non-ASCII digits")
    }

    func testCredentialsOnlyForTheRequestedLoopbackOrigin() {
        var requested: [String] = []
        let read: (String) -> String? = {
            requested.append($0)
            return "HESTIA_USER=uat-user\nHESTIA_PASSWORD=example-password\n"
        }
        XCTAssertEqual(UATSeam.credentials(environment: environment, activeOrigin: origin,
                                           fixtureDigest: UATSeam.sha256Hex("uat-user"), read: read),
                       .init(user: "uat-user", password: "example-password"))
        // Read, but refused: "uat-user" is not the devstack's fixture account.
        XCTAssertNil(UATSeam.credentials(environment: environment, activeOrigin: origin, read: read))
        XCTAssertEqual(requested, [path, path])

        requested = []
        // Another active origin, a non-loopback requested origin, or no request: nothing is read.
        XCTAssertNil(UATSeam.credentials(environment: environment, activeOrigin: "https://127.0.0.1:9443", read: read))
        var named = environment
        named[UATSeam.originKey] = "https://localhost:8443"
        XCTAssertNil(UATSeam.credentials(environment: named, activeOrigin: "https://localhost:8443", read: read))
        XCTAssertNil(UATSeam.credentials(environment: environment, activeOrigin: "https://hestia.example", read: read))
        var remote = environment
        remote[UATSeam.originKey] = "https://hestia.example"
        XCTAssertNil(UATSeam.credentials(environment: remote, activeOrigin: "https://hestia.example", read: read))
        XCTAssertNil(UATSeam.credentials(environment: [UATSeam.credentialsFileKey: path],
                                         activeOrigin: origin, read: read))
        XCTAssertNil(UATSeam.credentials(environment: [:], activeOrigin: origin, read: read))
        XCTAssertEqual(requested, [])

        XCTAssertNil(UATSeam.credentials(environment: environment, activeOrigin: origin) { _ in nil })
    }

    func testFixtureAccountIsMatchedByDigest() {
        // FIPS 180-2 test vector.
        XCTAssertEqual(UATSeam.sha256Hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(UATSeam.fixtureUserSHA256.count, 64)
        XCTAssertTrue(UATSeam.isFixtureUser("uat-user", fixtureDigest: UATSeam.sha256Hex("uat-user")))
        XCTAssertFalse(UATSeam.isFixtureUser("uat-user"))
        XCTAssertFalse(UATSeam.isFixtureUser(""))
    }

    func testHandshakeNeedsTheSameWellFormedTokenInEnvironmentAndFile() {
        let token = String(repeating: "ab", count: 32)
        let file = "/tmp/vesta-uat-example/handshake"
        let environment = [UATSeam.runTokenKey: token, UATSeam.handshakeFileKey: file]
        let good: (String) -> String? = { $0 == file ? "stage=/tmp/x\ntoken=\(token)\n" : nil }
        XCTAssertTrue(UATSeam.handshakeIsValid(environment: environment, read: good))
        XCTAssertFalse(UATSeam.handshakeIsValid(environment: environment) { _ in "token=\(String(repeating: "cd", count: 32))" })
        XCTAssertFalse(UATSeam.handshakeIsValid(environment: environment) { _ in nil })
        XCTAssertFalse(UATSeam.handshakeIsValid(environment: [UATSeam.handshakeFileKey: file], read: good))
        var short = environment
        short[UATSeam.runTokenKey] = "abcd"
        XCTAssertFalse(UATSeam.handshakeIsValid(environment: short) { _ in "token=abcd" })
        var notHex = environment
        notHex[UATSeam.runTokenKey] = String(repeating: "zz", count: 32)
        XCTAssertFalse(UATSeam.handshakeIsValid(environment: notHex) { _ in "token=\(String(repeating: "zz", count: 32))" })
        XCTAssertEqual(UATSeam.handshakeValue("stage", in: "token=1\nstage=/a=b\n"), "/a=b")
        XCTAssertNil(UATSeam.handshakeValue("ca", in: "token=1\n"))
    }

    func testDeviceTokenRecordFormatsIDAndBearerAndRejectsWhitespace() {
        let id = "11111111-1111-4111-8111-111111111111"
        let token = "hdt1.example-token"
        XCTAssertEqual(UATSeam.deviceTokenRecord(tokenID: id, token: token), "\(id)\t\(token)\n")
        XCTAssertNil(UATSeam.deviceTokenRecord(tokenID: "", token: token))
        XCTAssertNil(UATSeam.deviceTokenRecord(tokenID: id, token: ""))
        XCTAssertNil(UATSeam.deviceTokenRecord(tokenID: "\(id)\n", token: token))
        XCTAssertNil(UATSeam.deviceTokenRecord(tokenID: id, token: "\(token)\t"))
        XCTAssertNil(UATSeam.deviceTokenRecord(tokenID: id, token: "bad token"))
    }
}
