import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
@testable import Vesta

@MainActor
final class ReceiptDeviceEvidenceClientTests: XCTestCase {
    private let origin = URL(string: "https://hestia.example")!
    private let ownerKey = String(repeating: "b", count: 43)
    private let receiptID = "00000000-0000-0000-0000-000000000001"
    private let targetID = "00000000-0000-0000-0000-000000000002"
    private nonisolated static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!

    private var scope: ReceiptSessionScope {
        .init(origin: origin, actor: "u", ownerKey: ownerKey, credential: fakeDeviceToken)
    }

    private var request: ReceiptEvidenceRequest {
        .init(expectedVersion: 2, receiptId: receiptID, targetExpectedVersion: 3, targetReceiptId: targetID)
    }

    func testMissingOrFalseAdvertisementOrMissingGrantSendsNoEvidenceRequests() async throws {
        let cases: [(Bool?, Set<Permission>, Set<Permission>)] = [
            (nil, [], []),
            (false, [], []),
            (true, [.budgetReceiptsMatch], []),
            (true, [], [.budgetReceiptsMatch]),
            (true, [.budgetReceiptsEdit], []),
            (true, [], [.budgetReceiptsEdit]),
        ]
        for (advertised, missingLive, missingIssued) in cases {
            let transport = CapturingTransport(status: 200, body: "{}")
            let api = try await client(transport, advertised: advertised, missingLive: missingLive, missingIssued: missingIssued)
            do {
                _ = try await api.receiptDetailForEvidence(id: receiptID, scope: scope)
                XCTFail("Evidence detail should be blocked")
            } catch is CancellationError {}
            do {
                _ = try await api.attachReceiptEvidence(request, scope: scope)
                XCTFail("Evidence attachment should be blocked")
            } catch is CancellationError {}
            XCTAssertNil(transport.last)
        }
    }

    func testEvidenceDetailUsesNegotiatedHeaderAndPreservesNullableMerchant() async throws {
        var target: [String: Any] = [
            "receipt_id": targetID, "version": 3, "raw_shop_name": "Shop", "receipt_date": "2026-11-24",
        ]
        var targets: [(value: Any?, receiptId: String?, merchant: String?)] = [(target, targetID, "Shop")]
        target["raw_shop_name"] = "[usunięto]"
        targets.append((target, targetID, "[usunięto]"))
        target["raw_shop_name"] = NSNull()
        targets.append((target, targetID, nil))
        targets.append((NSNull(), nil, nil))
        targets.append((nil, nil, nil))
        for (value, receiptId, merchant) in targets {
            var payload: [String: Any] = ["receipt": try receiptObject()]
            payload["evidence_target"] = value
            let transport = try transport(body: payload)
            let api = try await client(transport)
            let detail = try await api.receiptDetailForEvidence(id: receiptID, scope: scope)
            XCTAssertEqual(detail.receipt.summary.receiptId, receiptID)
            XCTAssertEqual(detail.evidenceTarget?.receiptId, receiptId)
            XCTAssertEqual(detail.evidenceTarget?.rawShopName, merchant)
            if receiptId != nil {
                XCTAssertEqual(detail.evidenceTarget?.receiptDate, "2026-11-24")
                XCTAssertEqual(detail.evidenceTarget?.version, 3)
            }
            let sent = try XCTUnwrap(transport.last)
            assertEvidenceRequest(sent.request, method: .get, path: "/api/budget/receipts/detail?receipt_id=\(receiptID)")
            XCTAssertTrue(sent.body.isEmpty)
        }
    }

    func testAttachUsesOnlyTwoReceiptIDsAndVersionsAndDecodesAttachedReceipt() async throws {
        var receipt = try receiptObject()
        receipt["evidence_for_receipt_id"] = targetID
        receipt["status"] = "confirmed"
        receipt["version"] = 3
        let transport = try transport(body: ["ok": true, "receipt": receipt])
        let api = try await client(transport)
        let result = try await api.attachReceiptEvidence(request, scope: scope)
        XCTAssertEqual(result.summary.status, .confirmed)
        XCTAssertEqual(result.summary.evidenceForReceiptId, targetID)
        let sent = try XCTUnwrap(transport.last)
        assertEvidenceRequest(sent.request, method: .post, path: "/api/budget/receipts/attach-evidence")
        XCTAssertEqual(sent.request.headerFields[.contentType], "application/json; charset=utf-8")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? NSDictionary)
        XCTAssertEqual(body, [
            "receipt_id": receiptID, "expected_version": 2, "target_receipt_id": targetID, "target_expected_version": 3,
        ] as NSDictionary)
    }

    func testUnscopedGeneratedClientCannotAttachEvidence() async throws {
        let transport = CapturingTransport(status: 200, body: "{}")
        let api = try await client(transport)
        let unscoped = await api.requestClient(on: origin)
        do {
            _ = try await unscoped.attachBudgetReceiptEvidence(.init(
                headers: .init(xHestiaContractVersion: "0.74.0"), body: .json(request)
            ))
            XCTFail("Expected unscoped attachment to be denied")
        } catch {
            XCTAssertEqual(ReceiptError.wrap(error), .forbidden)
        }
        XCTAssertNil(transport.last)
    }

    func testAttachRejectsFalseSuccessFlag() async throws {
        var receipt = try receiptObject()
        receipt["evidence_for_receipt_id"] = targetID
        receipt["status"] = "confirmed"
        receipt["version"] = 3
        let transport = try transport(body: ["ok": false, "receipt": receipt])
        let api = try await client(transport)
        do {
            _ = try await api.attachReceiptEvidence(request, scope: scope)
            XCTFail("Expected a false success flag to fail")
        } catch {
            guard case .api(.unexpected) = ReceiptError.wrap(error) else {
                return XCTFail("Expected an unexpected attachment response, got \(error)")
            }
        }
        XCTAssertNotNil(transport.last)
    }

    func testAttachHTTPFailuresUseReviewMessages() async throws {
        let cases: [(Int, String, ReceiptError, String)] = [
            (400, "budget_receipt_invalid_request", .rejected("budget_receipt_invalid_request"),
             "This receipt could not be attached as payment evidence."),
            (403, "budget_forbidden", .forbidden, "You don’t have permission to attach payment evidence."),
            (404, "budget_receipt_not_found", .notFound, "This receipt or suggested target is no longer available."),
            (409, "budget_receipt_conflict", .versionConflict, "This evidence suggestion changed or the receipt was already attached."),
            (409, "budget_receipt_stale_source", .staleCandidate, "This evidence suggestion changed or the receipt was already attached."),
            (409, "budget_requires_sqlite_users", .rejected("budget_requires_sqlite_users"),
             "This receipt could not be attached as payment evidence."),
            (409, "future_attachment_conflict", .api(.http(409)), "This receipt could not be attached as payment evidence."),
            (429, "device_token_rate_limited", .rateLimited(retryAfter: nil), "Too many receipts, try again in a minute"),
        ]
        for (status, code, expected, message) in cases {
            let transport = CapturingTransport(status: status, body: #"{"ok":false,"error":"\#(code)"}"#)
            let api = try await client(transport)
            await assertReceiptError(try await api.attachReceiptEvidence(request, scope: scope), expected)
            XCTAssertEqual(expected.evidenceReviewMessage.key, message)
        }
    }

    func testEvidenceDetailRateLimitKeepsBoundedRetryAfter() async throws {
        let cases: [(String?, TimeInterval?)] = [
            ("30", 30), ("0", 0), ("500", ReceiptRateLimit.maximumRetryAfter),
            ("Thu, 01 Jan 1970 00:00:00 GMT", 0), ("soon", nil), (nil, nil),
        ]
        for (header, expected) in cases {
            let transport = CapturingTransport(
                status: 429, body: #"{"ok":false,"error":"device_token_rate_limited"}"#,
                headers: header.map { ["Retry-After": $0] } ?? [:]
            )
            let api = try await client(transport)
            await assertReceiptError(try await api.receiptDetailForEvidence(id: receiptID, scope: scope),
                                     .rateLimited(retryAfter: expected))
        }
    }

    func testRateLimitIsRecordedAtTheDeviceBoundaryEvenWhenTheScreenIsGone() async throws {
        let clock = EvidenceTestClock()
        let cooldown = ReceiptEvidenceDetailCooldown(now: { clock.now })
        let detail = String(decoding: try JSONSerialization.data(withJSONObject: ["receipt": try receiptObject()]),
                            as: UTF8.self)
        let transport = HeldRateLimitTransport(retryAfter: "30", body: detail)
        let (api, pairing, session) = try await pairedClient(transport, cooldown: cooldown)
        XCTAssertTrue(pairing.evidenceDetailCooldown === cooldown)
        let commitID = try XCTUnwrap(session.currentSnapshot()?.commitID)

        // The screen's read is cancelled after hestia already answered 429.
        let read = Task { [scope, receiptID] in _ = try await api.receiptDetailForEvidence(id: receiptID, scope: scope) }
        // A timeout must not leave the request or its held response behind.
        defer {
            read.cancel()
            transport.release()
        }
        try await waitUntil("the held 0.74 response") { transport.isHolding }
        read.cancel()
        transport.release()
        _ = await read.result
        XCTAssertEqual(cooldown.remaining(for: scope, sessionCommitID: commitID), 30)

        // A new store for the same device session is still gated until the deadline.
        let store = ReceiptReviewStore(api: api, scope: scope, allowsEvidence: { true }, evidenceDetailCooldown: cooldown,
                                       sessionCommitID: commitID)
        let summary = ReceiptReviewSummary(receiptId: receiptID, version: 2)
        clock.advance(by: .seconds(29))
        await store.select(summary)
        XCTAssertEqual(store.failure, .rateLimited(retryAfter: 1))
        XCTAssertEqual(transport.requests, 1)

        clock.advance(by: .seconds(1))
        await store.select(summary)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.detail?.summary.receiptId, receiptID)
        XCTAssertEqual(transport.requests, 2)
        XCTAssertEqual(transport.lastContract, ReceiptDeviceEvidenceContract.version)
    }

    func testLateRateLimitFromASupersededLoginLandsUnderItsOwnKey() async throws {
        let clock = EvidenceTestClock()
        let cooldown = ReceiptEvidenceDetailCooldown(now: { clock.now })
        let transport = HeldRateLimitTransport(retryAfter: "120", body: "{}")
        let (api, _, session) = try await pairedClient(transport, cooldown: cooldown)
        let oldCommit = try XCTUnwrap(session.currentSnapshot()?.commitID)

        let read = Task { [scope, receiptID] in _ = try await api.receiptDetailForEvidence(id: receiptID, scope: scope) }
        defer {
            read.cancel()
            transport.release()
        }
        try await waitUntil("the old login's held 0.74 response") { transport.isHolding }

        // The same actor signs in again and keeps the device credential; the replacement records its own deadline.
        try session.commitAuthoritative(origin: origin, actor: "u", token: "replacement-session")
        let newCommit = try XCTUnwrap(session.currentSnapshot()?.commitID)
        XCTAssertNotEqual(newCommit, oldCommit)
        XCTAssertNil(cooldown.remaining(for: scope, sessionCommitID: newCommit))
        cooldown.record(30, for: scope, sessionCommitID: newCommit)

        // The superseded login's 429 arrives afterwards.
        transport.release()
        _ = await read.result
        XCTAssertEqual(cooldown.remaining(for: scope, sessionCommitID: newCommit), 30)
        XCTAssertEqual(cooldown.remaining(for: scope, sessionCommitID: oldCommit), 120)

        // Once the replacement's own deadline passes it is not gated by the old one.
        clock.advance(by: .seconds(30))
        XCTAssertNil(cooldown.remaining(for: scope, sessionCommitID: newCommit))
        XCTAssertEqual(cooldown.remaining(for: scope, sessionCommitID: oldCommit), 90)
    }

    private func client(
        _ transport: any ClientTransport, advertised: Bool? = true,
        missingLive: Set<Permission> = [], missingIssued: Set<Permission> = []
    ) async throws -> APIClient {
        try await pairedClient(transport, advertised: advertised, missingLive: missingLive,
                               missingIssued: missingIssued).api
    }

    private func pairedClient(
        _ transport: any ClientTransport, advertised: Bool? = true,
        missingLive: Set<Permission> = [], missingIssued: Set<Permission> = [],
        cooldown: ReceiptEvidenceDetailCooldown? = nil
    ) async throws -> (api: APIClient, pairing: ReceiptPairing, session: CredentialSessionStore) {
        let session = try testCredentialSessionStore(origin: origin, token: "fixture-session")
        let grants = ReceiptReviewGate.requiredPermissions.union([.budgetReceiptsMatch])
        let issued = grants.subtracting(missingIssued).map(\.rawValue)
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore(.init(
            server: origin, provenance: .exchanged, actor: "u", owner: "u", ownerKey: ownerKey,
            issuedPermissions: issued, lastUsableCeiling: issued, deviceScope: .device, credential: fakeDeviceToken
        )), serverURL: { [origin] in origin }, evidenceDetailCooldown: cooldown)
        pairing.bindSessionStore(session)
        var fields: [String: Any] = [
            "auth_contract": 2, "features": ["capabilities", "device_exchange"], "qr_origin": NSNull(),
            "receipt_device_transaction_search": true,
        ]
        let unsupportedFeaturesData = try JSONSerialization.data(withJSONObject: [
            "auth_contract": 2, "features": ["capabilities", "device_exchange"], "qr_origin": NSNull(),
        ])
        fields["receipt_device_evidence"] = advertised
        let featuresData = try JSONSerialization.data(withJSONObject: fields)
        let probe = APIClient(transport: StubTransport { request in
            XCTAssertEqual(request.path, "/api/auth/features")
            XCTAssertEqual(request.method, .get)
            XCTAssertNil(request.headerFields[.authorization])
            XCTAssertNil(request.headerFields[.cookie])
            if request.headerFields[Self.contractHeader] == "0.76.0" { return (200, unsupportedFeaturesData) }
            if request.headerFields[Self.contractHeader] == "0.81.0" { return (200, unsupportedFeaturesData) }
            XCTAssertEqual(request.headerFields[Self.contractHeader], "0.74.0")
            return (200, featuresData)
        }, sessionStore: session)
        let features = try await probe.probeFeatures(on: origin)
        XCTAssertEqual(features.receiptDeviceEvidence, advertised == true)
        XCTAssertTrue(features.receiptDeviceTransactionSearch)
        let capabilities = Capabilities(user: "u", ownBudget: .init(
            permissions: grants.subtracting(missingLive), canView: false, canUseReceipts: true, canManageDevices: true
        ))
        pairing.setServerFeatures(features, capabilities: capabilities)
        let api = APIClient(transport: transport, receiptPairing: pairing, sessionStore: session,
                            receiptReviewEnabled: { true })
        return (api, pairing, session)
    }

    private func receiptObject() throws -> [String: Any] {
        let receipt = ReceiptDetail(summary: .init(receiptId: receiptID, version: 2), lines: [])
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt))
        return try XCTUnwrap(object as? [String: Any])
    }

    private func transport(body: [String: Any]) throws -> CapturingTransport {
        CapturingTransport(status: 200, body: String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
    }

    private func assertEvidenceRequest(
        _ request: HTTPRequest, method: HTTPRequest.Method, path: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(request.method, method, file: file, line: line)
        XCTAssertEqual(request.path, path, file: file, line: line)
        XCTAssertEqual(request.headerFields[Self.contractHeader], "0.74.0", file: file, line: line)
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)", file: file, line: line)
        XCTAssertNil(request.headerFields[.cookie], file: file, line: line)
    }
}

@MainActor
private final class EvidenceTestClock {
    private(set) var now = ContinuousClock.now
    func advance(by duration: Duration) { now = now.advanced(by: duration) }
}

/// Holds the first receipt request and answers it 429 with `Retry-After`; later requests succeed at once.
private final class HeldRateLimitTransport: ClientTransport, @unchecked Sendable {
    private let retryAfter: String
    private let body: String
    private let lock = NSLock()
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private var count = 0
    private var contract: String?
    var isHolding: Bool { lock.withLock { gate != nil } }
    var requests: Int { lock.withLock { count } }
    var lastContract: String? { lock.withLock { contract } }

    init(retryAfter: String, body: String) { (self.retryAfter, self.body) = (retryAfter, body) }

    func release() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { gate = nil }
            return gate
        }
        pending?.resume()
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        let first: Bool = lock.withLock {
            count += 1
            contract = request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!]
            return count == 1
        }
        if first {
            await withCheckedContinuation { continuation in
                let resumeNow: Bool = lock.withLock {
                    if released { return true }
                    gate = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            var response = HTTPResponse(status: .init(code: 429))
            response.headerFields[.contentType] = "application/json"
            response.headerFields[HTTPField.Name("Retry-After")!] = retryAfter
            return (response, HTTPBody(#"{"ok":false,"error":"device_token_rate_limited"}"#))
        }
        var response = HTTPResponse(status: .ok)
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(self.body))
    }
}
