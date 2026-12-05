#if DEBUG
import XCTest
@testable import Vesta

/// The Debug-only UAT sign-in prefill (synthetic values only).
final class UATSignInSeamTests: XCTestCase {
    private let path = "/tmp/vesta-uat-example/credentials"

    func testParsesBothKeysAndIgnoresOtherLines() {
        let text = "# synthetic\nOTHER=x\n HESTIA_USER = uat-user \nHESTIA_PASSWORD=a=b c\nnot a pair\n"
        XCTAssertEqual(UATSignInSeam.parse(text), .init(user: "uat-user", password: "a=b c"))
    }

    func testMissingOrEmptyValuesYieldNoPrefill() {
        XCTAssertNil(UATSignInSeam.parse("HESTIA_USER=uat-user\n"))
        XCTAssertNil(UATSignInSeam.parse("HESTIA_USER=\nHESTIA_PASSWORD=example\n"))
        XCTAssertNil(UATSignInSeam.parse("HESTIA_USER=uat-user\nHESTIA_PASSWORD=   \n"))
    }

    func testReadsOnlyThePathFromTheLaunchEnvironment() {
        var requested: [String] = []
        let credentials = UATSignInSeam.credentials(environment: [UATSignInSeam.environmentKey: path]) {
            requested.append($0)
            return "HESTIA_USER=uat-user\r\nHESTIA_PASSWORD=example-password\r\n"
        }
        XCTAssertEqual(requested, [path])
        XCTAssertEqual(credentials, .init(user: "uat-user", password: "example-password"))
    }

    @MainActor
    func testTakeCredentialsHandsThemOutOnlyOnce() {
        let read: (String) -> String? = { _ in "HESTIA_USER=uat-user\nHESTIA_PASSWORD=example-password\n" }
        XCTAssertNil(UATSignInSeam.takeCredentials(environment: [:], read: read), "nothing requested, nothing consumed")
        let environment = [UATSignInSeam.environmentKey: path]
        XCTAssertEqual(UATSignInSeam.takeCredentials(environment: environment, read: read),
                       .init(user: "uat-user", password: "example-password"))
        XCTAssertNil(UATSignInSeam.takeCredentials(environment: environment, read: read))
    }

    func testNoEnvironmentOrUnreadableFileYieldsNoPrefill() {
        var reads = 0
        XCTAssertNil(UATSignInSeam.credentials(environment: [:]) { _ in reads += 1; return "" })
        XCTAssertNil(UATSignInSeam.credentials(environment: [UATSignInSeam.environmentKey: ""]) { _ in reads += 1; return "" })
        XCTAssertEqual(reads, 0)
        XCTAssertNil(UATSignInSeam.credentials(environment: [UATSignInSeam.environmentKey: path]) { _ in nil })
    }
}
#endif
