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
            assertEvidenceRequest(
                sent.request, method: .get, path: "/api/budget/receipts/detail?receipt_id=\(receiptID)",
                contract: ReceiptDeviceEvidenceContract.candidateTextVersion
            )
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
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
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
        XCTAssertEqual(transport.lastContract, ReceiptDeviceEvidenceContract.candidateTextVersion)
        XCTAssertEqual(transport.contracts, [
            ReceiptDeviceEvidenceContract.candidateTextVersion,
            ReceiptDeviceEvidenceContract.candidateTextVersion,
        ])
    }

    func testLateRateLimitFromASupersededLoginLandsUnderItsOwnKey() async throws {
        let clock = EvidenceTestClock()
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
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
        cooldown: ReceiptDetailCooldown? = nil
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
            let version = request.headerFields[Self.contractHeader]
            if version == "0.76.0" || version == "0.81.0" || version == AlarmContract.memberAccessProbeVersion {
                return (200, unsupportedFeaturesData)
            }
            XCTAssertEqual(version, "0.74.0")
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

    func testUnsupportedEvidenceDetailFallsBackAcrossCandidateTextAndAccountLabelTiers() async throws {
        var candidate = candidateObject()
        candidate["account_label"] = "•• 1234"
        candidate["counterparty"] = "Fixture Bakery"
        candidate["title"] = "Card payment"
        let evidenceBody = try jsonBody([
            "receipt": try receiptObject(),
            "candidates": [candidate],
            "evidence_target": [
                "receipt_id": targetID, "version": 3, "raw_shop_name": "Shop", "receipt_date": "2026-11-24",
            ] as [String: Any],
        ])
        let unsupported = (400, #"{"ok":false,"error":"budget_receipt_contract_version_invalid"}"#)

        // Hestia 0.82.0–0.113.0 rejects 0.114.0 and succeeds on the single 0.82.0 retry.
        let labelFallbackTransport = ScriptedEvidenceTransport([.init(unsupported.0, unsupported.1), .init(200, evidenceBody)])
        let labelDetail = try await client(labelFallbackTransport).receiptDetailForEvidence(id: receiptID, scope: scope)
        XCTAssertEqual(labelFallbackTransport.contracts, ["0.114.0", "0.82.0"])
        XCTAssertEqual(labelDetail.evidenceTarget?.receiptId, targetID)
        XCTAssertEqual(labelDetail.candidates?.first?.accountLabel, "•• 1234")

        // Hestia 0.74.0–0.81.0 rejects 0.114.0 and 0.82.0 and succeeds on the single 0.74.0 retry.
        let fallbackTransport = ScriptedEvidenceTransport([
            .init(unsupported.0, unsupported.1),
            .init(unsupported.0, unsupported.1),
            .init(200, evidenceBody),
        ])
        let fallbackDetail = try await client(fallbackTransport).receiptDetailForEvidence(id: receiptID, scope: scope)
        XCTAssertEqual(fallbackTransport.contracts, ["0.114.0", "0.82.0", "0.74.0"])
        XCTAssertEqual(fallbackDetail.evidenceTarget?.receiptId, targetID)
        XCTAssertEqual(fallbackDetail.candidates?.count, 1)

        // Hestia < 0.74.0 rejects 0.114.0, 0.82.0 and 0.74.0, then propagates unsupportedContractVersion to the store chain.
        let legacyTransport = ScriptedEvidenceTransport([
            .init(unsupported.0, unsupported.1),
            .init(unsupported.0, unsupported.1),
            .init(unsupported.0, unsupported.1),
            .init(200, try jsonBody(["receipt": try receiptObject(), "candidates": [candidateObject()]])),
        ])
        let legacyAPI = try await client(legacyTransport)
        let store = ReceiptReviewStore(api: legacyAPI, scope: scope, allowsEvidence: { true })
        let summary = ReceiptReviewSummary(receiptId: receiptID, version: 2)
        await store.select(summary)
        XCTAssertEqual(legacyTransport.contracts, ["0.114.0", "0.82.0", "0.74.0", "0.70.0"])
        XCTAssertEqual(store.detail?.summary.receiptId, receiptID)
        XCTAssertNil(store.evidenceSuggestion)

        // Once evidence is marked unsupported, a subsequent select skips directly to 0.70.0.
        legacyTransport.enqueue(.init(200, try jsonBody(["receipt": try receiptObject()])))
        await store.select(summary)
        XCTAssertEqual(legacyTransport.contracts, ["0.114.0", "0.82.0", "0.74.0", "0.70.0", "0.70.0"])
    }

    func testRateLimitOn01140NeverFallsBackAndRecordsCooldown() async throws {
        let clock = EvidenceTestClock()
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
        let body = try jsonBody([
            "receipt": try receiptObject(),
            "evidence_target": [
                "receipt_id": targetID, "version": 3, "raw_shop_name": "Shop", "receipt_date": "2026-11-24",
            ] as [String: Any],
        ])
        let transport = HeldRateLimitTransport(retryAfter: "45", body: body)
        let (api, _, session) = try await pairedClient(transport, cooldown: cooldown)
        let commitID = try XCTUnwrap(session.currentSnapshot()?.commitID)
        transport.release()

        await assertReceiptError(
            try await api.receiptDetailForEvidence(id: receiptID, scope: scope),
            .rateLimited(retryAfter: 45)
        )
        XCTAssertEqual(transport.contracts, ["0.114.0"])
        XCTAssertEqual(cooldown.remaining(for: scope, sessionCommitID: commitID), 45)

        let store = ReceiptReviewStore(api: api, scope: scope, allowsEvidence: { true },
                                       evidenceDetailCooldown: cooldown, sessionCommitID: commitID)
        let summary = ReceiptReviewSummary(receiptId: receiptID, version: 2)
        clock.advance(by: .seconds(44))
        await store.select(summary)
        XCTAssertEqual(store.failure, .rateLimited(retryAfter: 1))
        XCTAssertEqual(transport.contracts, ["0.114.0"])

        clock.advance(by: .seconds(1))
        await store.select(summary)
        XCTAssertNil(store.failure)
        XCTAssertEqual(transport.contracts, ["0.114.0", "0.114.0"])

        // When 0.114.0 and 0.82.0 are unsupported and the 0.74.0 retry returns 429, cooldown is still recorded and the next try starts at 0.114.0.
        let olderTransport = ScriptedEvidenceTransport([
            .init(400, #"{"ok":false,"error":"budget_receipt_contract_version_invalid"}"#),
            .init(400, #"{"ok":false,"error":"budget_receipt_contract_version_invalid"}"#),
            .init(429, #"{"ok":false,"error":"device_token_rate_limited"}"#, headers: ["Retry-After": "30"]),
            .init(200, body),
        ])
        let olderCooldown = ReceiptDetailCooldown(now: { clock.now })
        let (olderAPI, _, olderSession) = try await pairedClient(olderTransport, cooldown: olderCooldown)
        let olderCommit = try XCTUnwrap(olderSession.currentSnapshot()?.commitID)
        await assertReceiptError(
            try await olderAPI.receiptDetailForEvidence(id: receiptID, scope: scope),
            .rateLimited(retryAfter: 30)
        )
        XCTAssertEqual(olderTransport.contracts, ["0.114.0", "0.82.0", "0.74.0"])
        XCTAssertEqual(olderCooldown.remaining(for: scope, sessionCommitID: olderCommit), 30)

        let olderStore = ReceiptReviewStore(api: olderAPI, scope: scope, allowsEvidence: { true },
                                            evidenceDetailCooldown: olderCooldown, sessionCommitID: olderCommit)
        clock.advance(by: .seconds(30))
        await olderStore.select(summary)
        XCTAssertNil(olderStore.failure)
        XCTAssertEqual(olderTransport.contracts, ["0.114.0", "0.82.0", "0.74.0", "0.114.0"])
    }

    func testCancelled01140UnsupportedDoesNotSendFallback() async throws {
        let transport = HeldUnsupportedTransport()
        let api = try await client(transport)
        let read = Task { [scope, receiptID] in
            try await api.receiptDetailForEvidence(id: receiptID, scope: scope)
        }
        defer {
            read.cancel()
            transport.release()
        }
        try await waitUntil("the held 0.114.0 unsupported response") { transport.isHolding }
        read.cancel()
        transport.release()
        do {
            _ = try await read.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(transport.contracts, ["0.114.0"])
    }

    func testAttachEvidenceRejectsNewerVersionsAndStaysAt0740() async throws {
        let transport = CapturingTransport(status: 200, body: "{}")
        let (_, pairing, session) = try await pairedClient(transport)
        let client = Client(
            serverURL: origin,
            transport: transport,
            middlewares: [
                BearerAuthMiddleware(
                    session: session.currentSnapshot(),
                    receiptPairing: pairing,
                    receiptScope: scope,
                    receiptReviewEnabled: { true },
                    reviewScoped: true,
                    reviewEvidence: true
                ),
            ]
        )
        for version in [ReceiptDeviceEvidenceContract.accountLabelVersion, ReceiptDeviceEvidenceContract.candidateTextVersion] {
            do {
                _ = try await client.attachBudgetReceiptEvidence(.init(
                    headers: .init(xHestiaContractVersion: version),
                    body: .json(request)
                ))
                XCTFail("Expected \(version) attach to be rejected")
            } catch {
                XCTAssertEqual(ReceiptError.wrap(error), .forbidden)
            }
            XCTAssertNil(transport.last)
        }
    }

    func testEvidenceDetailDecodesCandidateWithAndWithoutAccountLabelAndBankTexts() async throws {
        var labelled = candidateObject()
        labelled["account_label"] = "•• 1234"
        labelled["counterparty"] = "Fixture Bakery"
        labelled["title"] = "Card payment"
        var plain = candidateObject()
        plain["entry_reference"] = String(repeating: "b", count: 64)
        let transport = try transport(body: ["receipt": try receiptObject(), "candidates": [labelled, plain]])
        let detail = try await client(transport).receiptDetailForEvidence(id: receiptID, scope: scope)
        XCTAssertEqual(detail.candidates?.map(\.accountLabel), ["•• 1234", nil])
        XCTAssertEqual(detail.candidates?.map(\.counterparty), ["Fixture Bakery", nil])
        XCTAssertEqual(detail.candidates?.map(\.title), ["Card payment", nil])
        XCTAssertEqual(transport.last?.request.headerFields[Self.contractHeader], "0.114.0")
    }

    private func receiptObject() throws -> [String: Any] {
        let receipt = ReceiptDetail(summary: .init(receiptId: receiptID, version: 2), lines: [])
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt))
        return try XCTUnwrap(object as? [String: Any])
    }

    private func candidateObject() -> [String: Any] {
        [
            "account_id": "test-account", "entry_reference": String(repeating: "a", count: 64), "amount": "12.34",
            "currency": "PLN", "credit_debit_indicator": "DBIT", "transaction_date": NSNull(),
            "booking_date": "2026-11-24", "value_date": NSNull(), "merchant_token_hit": true,
            "match_strength": "id", "date_distance": 0, "candidate_token": "test-token",
        ]
    }

    private func jsonBody(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func transport(body: [String: Any]) throws -> CapturingTransport {
        CapturingTransport(status: 200, body: try jsonBody(body))
    }

    private func assertEvidenceRequest(
        _ request: HTTPRequest, method: HTTPRequest.Method, path: String,
        contract: String = ReceiptDeviceEvidenceContract.version,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(request.method, method, file: file, line: line)
        XCTAssertEqual(request.path, path, file: file, line: line)
        XCTAssertEqual(request.headerFields[Self.contractHeader], contract, file: file, line: line)
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)", file: file, line: line)
        XCTAssertNil(request.headerFields[.cookie], file: file, line: line)
    }
}

@MainActor
final class EvidenceTestClock {
    private(set) var now = ContinuousClock.now
    func advance(by duration: Duration) { now = now.advanced(by: duration) }
}

/// Holds the first receipt request and answers it 429 with `Retry-After`; later requests succeed at once.
final class HeldRateLimitTransport: ClientTransport, @unchecked Sendable {
    private let retryAfter: String
    private let body: String
    private let lock = NSLock()
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private var count = 0
    private var sentContracts: [String?] = []
    var isHolding: Bool { lock.withLock { gate != nil } }
    var requests: Int { lock.withLock { count } }
    var lastContract: String? { lock.withLock { sentContracts.last ?? nil } }
    var contracts: [String?] { lock.withLock { sentContracts } }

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
            sentContracts.append(request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!])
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

private final class ScriptedEvidenceTransport: ClientTransport, @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let body: String
        var headers: [String: String] = [:]

        init(_ status: Int, _ body: String, headers: [String: String] = [:]) {
            self.status = status
            self.body = body
            self.headers = headers
        }
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var sentContracts: [String?] = []
    var contracts: [String?] { lock.withLock { sentContracts } }

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func enqueue(_ reply: Reply) {
        lock.withLock { replies.append(reply) }
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        let next: Reply = lock.withLock {
            sentContracts.append(request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!])
            return replies.removeFirst()
        }
        var response = HTTPResponse(status: .init(code: next.status))
        response.headerFields[.contentType] = "application/json"
        for (name, value) in next.headers { response.headerFields[HTTPField.Name(name)!] = value }
        return (response, HTTPBody(next.body))
    }
}

private final class HeldUnsupportedTransport: ClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private var sentContracts: [String?] = []
    var isHolding: Bool { lock.withLock { gate != nil } }
    var contracts: [String?] { lock.withLock { sentContracts } }

    func release() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { gate = nil }
            return gate
        }
        pending?.resume()
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        lock.withLock { sentContracts.append(request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!]) }
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if released { return true }
                gate = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        var response = HTTPResponse(status: .init(code: 400))
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(#"{"ok":false,"error":"budget_receipt_contract_version_invalid"}"#))
    }
}
