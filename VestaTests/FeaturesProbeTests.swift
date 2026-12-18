import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import XCTest
@testable import Vesta

private let probeOrigin = URL(string: "https://hestia.example")!
private let featuresPath = "/api/auth/features"
private let capabilitiesPath = "/api/me/capabilities"
private let whoamiPath = "/api/whoami"
private let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!

private actor AuthContractTransport: ClientTransport {
    struct Reply: Sendable {
        let status: Int
        let body: String?

        init(_ status: Int, _ body: String? = nil) {
            self.status = status
            self.body = body
        }
    }

    struct Call: Equatable, Sendable {
        let path: String?
        let origin: URL
        let authorization: String?
    }

    private let replies: [String: Reply]
    private let featureReplies: [String: Reply]
    private(set) var calls: [Call] = []
    private(set) var probedVersions: [String?] = []

    init(_ replies: [String: Reply], featureReplies: [String: Reply] = [:]) {
        self.replies = replies
        self.featureReplies = featureReplies
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL,
              operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        calls.append(.init(path: request.path, origin: baseURL,
                           authorization: request.headerFields[.authorization]))
        let version = request.headerFields[contractHeader]
        if request.path == featuresPath { probedVersions.append(version) }
        let versionedReply = request.path == featuresPath ? version.flatMap { featureReplies[$0] } : nil
        let reply = versionedReply ?? request.path.flatMap { replies[$0] } ?? Reply(404)
        var response = HTTPResponse(status: .init(code: reply.status))
        guard let json = reply.body else { return (response, nil) }
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(json))
    }
}

private final class LegacyFeaturesURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url, probeOrigin.appending(path: featuresPath))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 401, httpVersion: nil,
                headerFields: ["Set-Cookie": "hestia_session=fake-cookie; Path=/; Secure"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class FeaturesProbeTests: XCTestCase {
    private static let baseAuthFeatures = #"{"auth_contract":2,"features":["capabilities"],"qr_origin":null}"#
    private static let alarmContractFlags = [
        "receipt_device_transaction_search", "receipt_device_evidence", "receipt_device_group_detail",
        "budget_delegated_read", "budget_native_edit",
    ]

    private func featureReply(flags: [String: String], nativeFeatures: Bool = false) -> AuthContractTransport.Reply {
        let names = nativeFeatures ? #"["capabilities","device_exchange","budget_native_read"]"# : #"["capabilities"]"#
        let fields = flags.map { ",\"\($0.key)\":\($0.value)" }.joined()
        return .init(200, """
        {"auth_contract":2,"features":\(names),"qr_origin":null\(fields)}
        """)
    }

    func testAlarmProbeConfirmsMemberAccessWithDisabledVersionedFlags() async throws {
        let transport = AuthContractTransport([:], featureReplies: [
            "0.76.0": featureReply(flags: ["receipt_device_transaction_search": "true", "receipt_device_evidence": "true"],
                                   nativeFeatures: true),
            "0.81.0": featureReply(flags: ["receipt_device_group_detail": "true"], nativeFeatures: true),
            "0.87.0": featureReply(flags: ["budget_delegated_read": "true"], nativeFeatures: true),
            "0.103.0": featureReply(flags: Dictionary(uniqueKeysWithValues: Self.alarmContractFlags.map { ($0, "false") })),
        ])
        let session = try await testCredentialSessionStore(origin: probeOrigin, token: "fake-session-token")
        let api = APIClient(transport: transport, sessionStore: session, budgetEnabled: { true }, receiptReviewEnabled: { true })
        let features = try await api.probeFeatures(on: probeOrigin)

        XCTAssertEqual(features.supportsAlarmMemberAccess, true)
        XCTAssertTrue(Capabilities(user: "member", installation: [.alarmView]).canViewAlarm(on: features))
        XCTAssertTrue(features.receiptDeviceTransactionSearch)
        XCTAssertTrue(features.receiptDeviceEvidence)
        XCTAssertTrue(features.receiptDeviceTransactionPickerV2)
        XCTAssertTrue(features.receiptDeviceGroupDetail)
        XCTAssertTrue(features.supportsDelegatedBudget)
        let requested = await transport.probedVersions
        XCTAssertEqual(requested, ["0.76.0", "0.81.0", "0.87.0", "0.103.0"])
        let calls = await transport.calls
        XCTAssertEqual(calls, Array(repeating: .init(path: featuresPath, origin: probeOrigin, authorization: nil), count: 4))
    }

    func testOlderServerReturnsBaseFeaturesToAlarmProbe() async throws {
        let transport = AuthContractTransport([featuresPath: .init(200, Self.baseAuthFeatures)])
        let features = try await APIClient(transport: transport).probeFeatures(on: probeOrigin)

        XCTAssertTrue(features.supports(.capabilities))
        XCTAssertEqual(features.supportsAlarmMemberAccess, false)
        XCTAssertFalse(Capabilities(user: "member", installation: [.alarmView]).canViewAlarm(on: features))
        let requested = await transport.probedVersions
        XCTAssertEqual(requested, ["0.76.0", "0.103.0"])
    }

    func testAlarmProbeRejectsMissingOrMalformedVersionedFlags() async throws {
        let valid = Dictionary(uniqueKeysWithValues: Self.alarmContractFlags.map { ($0, "true") })
        var replies: [AuthContractTransport.Reply] = [
            .init(200, #"{"auth_contract":2,"features":false,"qr_origin":null}"#),
        ]
        for key in Self.alarmContractFlags {
            replies.append(featureReply(flags: valid.filter { $0.key != key }))
            replies.append(featureReply(flags: valid.merging([key: #""true""#]) { _, malformed in malformed }))
        }
        for reply in replies {
            let transport = AuthContractTransport([featuresPath: .init(200, Self.baseAuthFeatures)],
                                                  featureReplies: ["0.103.0": reply])
            let features = try await APIClient(transport: transport).probeFeatures(on: probeOrigin)
            XCTAssertTrue(features.supports(.capabilities))
            XCTAssertNil(features.supportsAlarmMemberAccess, reply.body ?? "empty response")
        }
    }

    func testUnknownAlarmContractUsesLegacyPermissionRule() async throws {
        let failures: [(status: Int, error: URLError?)] = [(502, nil), (503, nil), (503, URLError(.timedOut))]
        for (status, error) in failures {
            let api = APIClient(transport: StubTransport { request in
                if request.headerFields[contractHeader] == "0.103.0" {
                    if let error { throw error }
                    return (status, nil)
                }
                return (200, Data(Self.baseAuthFeatures.utf8))
            })
            let features = try await api.probeFeatures(on: probeOrigin)
            XCTAssertTrue(features.supports(.capabilities))
            XCTAssertNil(features.supportsAlarmMemberAccess)
            XCTAssertFalse(Capabilities(user: "member", installation: [.alarmView]).canViewAlarm(on: features))
            XCTAssertTrue(Capabilities(user: "admin", installation: [.alarmView, .systemManageUsers]).canViewAlarm(on: features))
        }
    }

    func testReceiptPickerNegotiatesNewestSupportedVersionOnlyWhenFlagsAreOmitted() async throws {
        let unadvertised = AuthContractTransport.Reply(
            200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null}"#
        )
        for version in ["0.76.0", "0.74.0", "0.71.0"] {
            for enabled in [true, false] {
                let evidence = version == "0.71.0" ? "" : #","receipt_device_evidence":\#(enabled)"#
                let transport = AuthContractTransport([featuresPath: unadvertised], featureReplies: [
                    version: .init(200, """
                    {"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,
                     "receipt_device_transaction_search":\(enabled)\(evidence)}
                    """),
                ])
                let features = try await APIClient(transport: transport).probeFeatures(on: probeOrigin)
                XCTAssertEqual(features.receiptDeviceTransactionSearch, enabled)
                XCTAssertEqual(features.receiptDeviceEvidence, enabled && version != "0.71.0")
                XCTAssertEqual(features.receiptDeviceTransactionPickerV2, enabled && version == "0.76.0")
                XCTAssertEqual(features.supportsAlarmMemberAccess, false)
                let requested = await transport.probedVersions
                let orderedVersions = ["0.76.0", "0.74.0", "0.71.0"]
                let lastIndex = try XCTUnwrap(orderedVersions.firstIndex(of: version))
                let expected = Array(orderedVersions[...lastIndex]) + (enabled ? ["0.81.0"] : []) + ["0.103.0"]
                XCTAssertEqual(requested, expected.map(Optional.some))
            }
        }
    }

    func testReceiptGroupRequiresExplicitAdvertisementOnItsOwnContract() async throws {
        let ordinary = AuthContractTransport.Reply(200, """
        {"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,
         "receipt_device_transaction_search":true,"receipt_device_group_detail":true}
        """)
        for (groupField, expected) in [(nil, false), ("false", false), ("\"true\"", false), ("true", true)] {
            let optionalField = groupField.map { ",\"receipt_device_group_detail\":\($0)" } ?? ""
            let reply = AuthContractTransport.Reply(200, """
            {"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null\(optionalField)}
            """)
            let transport = AuthContractTransport([:], featureReplies: ["0.76.0": ordinary, "0.81.0": reply])
            let api = APIClient(transport: transport)
            let features = try await api.probeFeatures(on: probeOrigin)
            XCTAssertEqual(features.receiptDeviceGroupDetail, expected)
            XCTAssertTrue(features.receiptDeviceTransactionPickerV2)
            let calls = await transport.calls
            XCTAssertEqual(calls.map(\.authorization), [nil, nil, nil])
        }
    }

    func testFeaturesProbeUnauthenticatedOnLegacy0460Middleware() async throws {
        let configuration = HTTPSession.featuresProbeConfiguration
        configuration.protocolClasses = [LegacyFeaturesURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let transport = URLSessionTransport(configuration: .init(session: session, httpBodyProcessingMode: .buffered))
        let api = APIClient(transport: transport, sessionStore: try await testCredentialSessionStore(origin: probeOrigin, token: "fake-session-token"))

        let first = try await api.probeFeatures(on: probeOrigin)
        let second = try await api.probeFeatures(on: probeOrigin)

        XCTAssertEqual(first, .legacy)
        XCTAssertEqual(second, .legacy)
        XCTAssertNil(session.configuration.httpCookieStorage)
        XCTAssertFalse(session.configuration.httpShouldSetCookies)
        XCTAssertEqual(session.configuration.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(session.configuration.httpAdditionalHeaders?["Cache-Control"] as? String, "no-store")
    }

    func testLegacyFeaturesStatusesUseWhoamiOnly() async throws {
        for status in [401, 403, 404, 405] {
            let transport = AuthContractTransport([
                featuresPath: .init(status),
                whoamiPath: .init(200, #"{"user":"viewer","role":"viewer"}"#),
            ])
            let api = APIClient(transport: transport, sessionStore: try await testCredentialSessionStore(origin: probeOrigin, token: "fake-session-token"))

            let probe = try await api.probeFeatures(on: probeOrigin)
            XCTAssertEqual(probe, .legacy)
            let capabilities = try await api.capabilities(on: probeOrigin, features: probe)
            XCTAssertEqual(capabilities, .fromLegacyRole(role: "viewer", user: "viewer"))
            let calls = await transport.calls
            XCTAssertEqual(calls, [
                .init(path: featuresPath, origin: probeOrigin, authorization: nil),
                .init(path: whoamiPath, origin: probeOrigin, authorization: "Bearer fake-session-token"),
            ])
        }
    }

    func testAdvertisedCapabilities403And404NeverFallBackToWhoami() async throws {
        let statuses: [(Int, APIError)] = [(403, .forbidden), (404, .http(404))]
        for (status, error) in statuses {
            let transport = AuthContractTransport([
                featuresPath: .init(200, #"{"auth_contract":2,"features":["capabilities"],"qr_origin":null}"#),
                capabilitiesPath: .init(status),
                whoamiPath: .init(200, #"{"user":"viewer","role":"viewer"}"#),
            ])
            let api = APIClient(transport: transport, sessionStore: try await testCredentialSessionStore(origin: probeOrigin, token: "fake-session-token"))

            let probe = try await api.probeFeatures(on: probeOrigin)
            XCTAssertTrue(probe.supports(.capabilities))
            await XCTAssertThrowsErrorEqual(try await api.capabilities(on: probeOrigin, features: probe), error)
            let calls = await transport.calls
            XCTAssertEqual(calls, [
                .init(path: featuresPath, origin: probeOrigin, authorization: nil),
                .init(path: featuresPath, origin: probeOrigin, authorization: nil),
                .init(path: capabilitiesPath, origin: probeOrigin, authorization: "Bearer fake-session-token"),
            ])
        }
    }

    func testFeaturesDecodeNullableQROriginAndIgnoreUnknownFeatures() async throws {
        let fixtureWithNull = #"{"auth_contract":2,"features":["capabilities","future_feature"],"qr_origin":null}"#
        let fixtureWithOrigin = """
        {
          "auth_contract": 3,
          "features": ["capabilities", "qr_login", "device_exchange", "calendar_instances",
                       "budget_native_read", "future_feature"],
          "qr_origin": "https://hestia.example"
        }
        """

        let withoutOrigin = try await decodeFeatures(fixtureWithNull)
        XCTAssertEqual(withoutOrigin, ServerFeatures(
            authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false, supportsAlarmMemberAccess: false
        ))
        let withOrigin = try await decodeFeatures(fixtureWithOrigin)
        XCTAssertEqual(withOrigin, ServerFeatures(
            authContract: 3, features: [.capabilities, .qrLogin, .deviceExchange, .calendarInstances, .budgetNativeRead],
            qrOrigin: probeOrigin, isLegacy: false, supportsAlarmMemberAccess: false
        ))
    }

    func testAnUnsupportedAuthContractIsLegacy() async throws {
        let unsupported = try await decodeFeatures(#"{"auth_contract":1,"features":["capabilities"],"qr_origin":null}"#)
        XCTAssertEqual(unsupported, .legacy)
    }

    func testATemporaryOrUnreadableAnswerIsNotAnOldServer() async throws {
        for status in [429, 500, 502, 503, 504] {
            await XCTAssertThrowsErrorEqual(try await decodeFeatures("{}", status: status), APIError.http(status))
        }
        for body in [#"{"auth_contract":2,"features":false,"qr_origin":null}"#, "<html>Back soon</html>"] {
            do {
                _ = try await decodeFeatures(body)
                XCTFail("Expected an error for \(body)")
            } catch {
                XCTAssertTrue(error is APIError, "\(error)")
            }
        }
    }

    func testAFailedSecondVersionKeepsTheFirstAnswer() async throws {
        let transport = AuthContractTransport([featuresPath: .init(503)], featureReplies: [
            "0.76.0": featureReply(flags: [:], nativeFeatures: true),
        ])
        let features = try await APIClient(transport: transport).probeFeatures(on: probeOrigin)
        XCTAssertTrue(features.supports(.deviceExchange))
        XCTAssertNil(features.supportsAlarmMemberAccess)
        let requested = await transport.probedVersions
        // 0.87.0 is the separate budget probe, which the first answer allows.
        XCTAssertEqual(requested, ["0.76.0", "0.74.0", "0.87.0", "0.103.0"])
    }

    func testQROriginMatchesCanonicalScanAndRejectsMalformedOrigins() async throws {
        let dummyCode = String(repeating: "A", count: 19)
        let rawScan = "hestia-login:\(probeOrigin.absoluteString)#\(dummyCode)"
        let target = try XCTUnwrap(QRLoginPayload(rawValue: rawScan)).origin
        let fixtures: [(origin: String, expected: URL?)] = [
            ("https://HESTIA.EXAMPLE:443", target),
            ("https://hestia.example/path", nil),
            ("https://hestia.example/", nil),
            ("https://hestia.example?next=home", nil),
            ("https://viewer@hestia.example", nil),
            ("http://hestia.example", nil),
            ("https://hestia.example#fragment", nil),
            ("https://hestia.example:", nil),
        ]
        for (origin, expected) in fixtures {
            let probe = try await decodeFeatures(
                #"{"auth_contract":2,"features":["capabilities","qr_login"],"qr_origin":"\#(origin)"}"#
            )
            XCTAssertTrue(probe.supports(.capabilities))
            XCTAssertTrue(probe.supports(.qrLogin))
            XCTAssertEqual(probe.qrOrigin, expected, origin)
        }
    }

    func testProbeRethrowsURLError() async throws {
        let api = APIClient(transport: StubTransport { _ in throw URLError(.timedOut) })
        do {
            _ = try await api.probeFeatures(on: probeOrigin)
            XCTFail("Expected the network error to escape the probe")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    private func decodeFeatures(_ json: String, status: Int = 200) async throws -> ServerFeatures {
        let transport = AuthContractTransport([featuresPath: .init(status, json)])
        return try await APIClient(transport: transport).probeFeatures(on: probeOrigin)
    }
}

final class MeCapabilitiesContractTests: XCTestCase {
    func testOwnerDecodesWithIndependentBudgetFlagsAndUnknownPermissions() async throws {
        let capabilities = try await decodeCapabilities("""
        {
          "user": "owner",
          "actor_tag": "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG",
          "installation_permissions": ["ioc.view", "ioc.control", "calendar.view", "future.permission"],
          "own_budget": {
            "permissions": ["budget.view", "budget.receipts.add", "budget.receipts.view", "budget.receipts.edit",
                            "budget.receipts.match", "budget.future"],
            "can_view": true,
            "can_use_receipts": true,
            "can_manage_devices": false
          },
          "delegated_receipts": null,
          "household_available": false
        }
        """)

        XCTAssertEqual(capabilities.user, "owner")
        XCTAssertNil(capabilities.legacyRole)
        XCTAssertFalse(capabilities.isAuthOff)
        XCTAssertEqual(capabilities.installation, [.iocView, .iocControl, .calendarView])
        XCTAssertEqual(capabilities.ownBudget, .init(permissions: Permission.deviceEligibleIDs, canView: true,
                                                    canUseReceipts: true, canManageDevices: false))
        XCTAssertTrue(capabilities.canControlIOC)
        XCTAssertTrue(capabilities.canViewCalendar)
        XCTAssertTrue(capabilities.canUseReceipts)
        XCTAssertNil(capabilities.delegatedReceipts)
    }

    func testViewerDecodesWithNullBudgetScopes() async throws {
        let capabilities = try await decodeCapabilities("""
        {
          "user": "viewer",
          "actor_tag": "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG",
          "installation_permissions": ["ioc.view"],
          "own_budget": null,
          "delegated_receipts": null,
          "household_available": false
        }
        """)

        XCTAssertEqual(capabilities, Capabilities(user: "viewer", installation: [.iocView]))
        XCTAssertTrue(capabilities.canViewIOC)
        XCTAssertFalse(capabilities.canControlIOC)
        XCTAssertFalse(capabilities.canViewCalendar)
        XCTAssertFalse(capabilities.canUseReceipts)
    }

    func testAuthOffDecodesExplicitNullsAndUsesListedPermissions() async throws {
        let capabilities = try await decodeCapabilities("""
        {
          "user": null,
          "actor_tag": null,
          "installation_permissions": ["ioc.view", "ioc.control", "ioc.configure", "calendar.view",
                                       "calendar.edit", "system.audit.view", "household.view"],
          "own_budget": null,
          "delegated_receipts": null,
          "household_available": true
        }
        """)

        XCTAssertTrue(capabilities.isAuthOff)
        XCTAssertTrue(capabilities.householdAvailable)
        XCTAssertEqual(capabilities.installation, [
            .iocView, .iocControl, .iocConfigure, .calendarView, .calendarEdit, .systemAuditView, .householdView,
        ])
        XCTAssertNil(capabilities.user)
        XCTAssertNil(capabilities.legacyRole)
        XCTAssertNil(capabilities.ownBudget)
        XCTAssertNil(capabilities.delegatedReceipts)
    }

    func testDelegatedScopeIgnoresUnknownPermissions() async throws {
        let capabilities = try await decodeCapabilities("""
        {
          "user": "delegate",
          "actor_tag": "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG",
          "installation_permissions": [],
          "own_budget": null,
          "delegated_receipts": {"permissions": ["budget.receipts.add", "budget.future"], "can_use": true},
          "household_available": false
        }
        """)

        XCTAssertEqual(capabilities.delegatedReceipts, .init(permissions: [.budgetReceiptsAdd], canUse: true))
        XCTAssertTrue(capabilities.canUseReceipts)
        XCTAssertFalse(capabilities.canMatchReceipts)
        XCTAssertNil(capabilities.ownBudget)
    }

    private func decodeCapabilities(_ json: String) async throws -> Capabilities {
        let transport = AuthContractTransport([capabilitiesPath: .init(200, json)])
        let api = APIClient(transport: transport, sessionStore: try await testCredentialSessionStore(origin: probeOrigin, token: "fake-session-token"))
        let features = ServerFeatures(authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false)
        return try await api.capabilities(on: probeOrigin, features: features)
    }
}
