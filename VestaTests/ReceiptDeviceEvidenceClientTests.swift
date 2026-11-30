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
        .init(receiptID: receiptID, expectedVersion: 2, targetReceiptID: targetID, targetExpectedVersion: 3)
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

    func testEvidenceDetailUsesNegotiatedHeaderAndAcceptsNullAndOmission() async throws {
        let evidenceTarget: [String: Any] = [
            "receipt_id": targetID, "version": 3, "raw_shop_name": "Shop", "receipt_date": "2026-11-24",
        ]
        let values: [Any?] = [evidenceTarget, NSNull(), nil]
        for value in values {
            var payload: [String: Any] = ["receipt": try receiptObject()]
            payload["evidence_target"] = value
            let transport = try transport(body: payload)
            let api = try await client(transport)
            let detail = try await api.receiptDetailForEvidence(id: receiptID, scope: scope)
            XCTAssertEqual(detail.detail.receipt.summary.receiptId, receiptID)
            XCTAssertEqual(detail.evidenceTarget?.receiptID, value is [String: Any] ? targetID : nil)
            XCTAssertEqual(detail.evidenceTarget?.rawShopName, value is [String: Any] ? "Shop" : nil)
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
        XCTAssertEqual(result.receipt.summary.status, .confirmed)
        XCTAssertEqual(result.evidenceForReceiptID, targetID)
        let sent = try XCTUnwrap(transport.last)
        assertEvidenceRequest(sent.request, method: .post, path: "/api/budget/receipts/attach-evidence")
        XCTAssertEqual(sent.request.headerFields[.contentType], "application/json")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? NSDictionary)
        XCTAssertEqual(body, [
            "receipt_id": receiptID, "expected_version": 2, "target_receipt_id": targetID, "target_expected_version": 3,
        ] as NSDictionary)
    }

    func testOrdinaryMiddlewareCannotSendToTheBrowserAttachmentRoute() async throws {
        let middleware = BearerAuthMiddleware(receiptReviewEnabled: { true })
        let request = ReceiptDeviceEvidenceContract.attachRequest
        for operationID in ["attachBudgetReceiptEvidence", ReceiptDeviceEvidenceContract.Operation.attach.rawValue] {
            await assertReceiptError(try await middleware.intercept(
                request, body: nil, baseURL: origin, operationID: operationID
            ) { _, _, _ in
                XCTFail("Browser attachment must not reach the transport")
                return (.init(status: .ok), nil)
            }, .forbidden)
        }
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
            (429, "device_token_rate_limited", .rateLimited, "Too many receipts, try again in a minute"),
        ]
        for (status, code, expected, message) in cases {
            let transport = CapturingTransport(status: status, body: #"{"ok":false,"error":"\#(code)"}"#)
            let api = try await client(transport)
            await assertReceiptError(try await api.attachReceiptEvidence(request, scope: scope), expected)
            XCTAssertEqual(expected.evidenceReviewMessage.key, message)
        }
    }

    private func client(
        _ transport: CapturingTransport, advertised: Bool? = true,
        missingLive: Set<Permission> = [], missingIssued: Set<Permission> = []
    ) async throws -> APIClient {
        let session = try testCredentialSessionStore(origin: origin, token: "fixture-session")
        let grants = ReceiptReviewGate.requiredPermissions.union([.budgetReceiptsMatch])
        let issued = grants.subtracting(missingIssued).map(\.rawValue)
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore(.init(
            server: origin, provenance: .exchanged, actor: "u", owner: "u", ownerKey: ownerKey,
            issuedPermissions: issued, lastUsableCeiling: issued, deviceScope: .device, credential: fakeDeviceToken
        )), serverURL: { [origin] in origin })
        pairing.bindSessionStore(session)
        var fields: [String: Any] = [
            "auth_contract": 2, "features": ["capabilities", "device_exchange"], "qr_origin": NSNull(),
            "receipt_device_transaction_search": true,
        ]
        fields["receipt_device_evidence"] = advertised
        let featuresData = try JSONSerialization.data(withJSONObject: fields)
        let probe = APIClient(transport: StubTransport { request in
            XCTAssertEqual(request.path, "/api/auth/features")
            XCTAssertEqual(request.method, .get)
            XCTAssertEqual(request.headerFields[Self.contractHeader], "0.75.0")
            XCTAssertNil(request.headerFields[.authorization])
            XCTAssertNil(request.headerFields[.cookie])
            return (200, featuresData)
        }, sessionStore: session)
        let features = try await probe.probeFeatures(on: origin)
        XCTAssertEqual(features.receiptDeviceEvidence, advertised == true)
        XCTAssertTrue(features.receiptDeviceTransactionSearch)
        let capabilities = Capabilities(user: "u", ownBudget: .init(
            permissions: grants.subtracting(missingLive), canView: false, canUseReceipts: true, canManageDevices: true
        ))
        pairing.setServerFeatures(features, capabilities: capabilities)
        return APIClient(transport: transport, receiptPairing: pairing, sessionStore: session, receiptReviewEnabled: { true })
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
        XCTAssertEqual(request.headerFields[Self.contractHeader], "0.75.0", file: file, line: line)
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)", file: file, line: line)
        XCTAssertNil(request.headerFields[.cookie], file: file, line: line)
    }
}
