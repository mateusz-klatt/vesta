import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
@testable import Vesta

enum ReceiptDeviceGroupFixture {
    static let id = "00000000-0000-0000-0000-000000000010"
    static let purchase = "00000000-0000-0000-0000-000000000001"
    static let refund = "00000000-0000-0000-0000-000000000002"
    static let evidence = "00000000-0000-0000-0000-000000000003"
    static let reference = ReceiptDeviceGroupReference(id: id, version: 3, memberCount: 2)

    static func json(refundCurrency: String = "PLN", refundKind: String = "refund") -> String {
        """
        {"group":{"group_id":"\(id)","group_version":3,"member_count":2,"group_status":"confirmed"},
         "members":[
           {"receipt_id":"\(purchase)","display_shop_name":"Fixture shop","raw_shop_name":"Raw fixture",
            "receipt_date":"2026-01-15","total_amount":"12.50","currency":"PLN","receipt_kind":"purchase"},
           {"receipt_id":"\(refund)","raw_shop_name":"Fixture refund","due_date":"2026-02-01",
            "total_amount":"2.25","currency":"\(refundCurrency)","receipt_kind":"\(refundKind)"}
         ],
         "evidence":{"receipt_id":"\(evidence)","total_amount":"10.25","currency":"PLN","receipt_kind":"purchase"},
         "linked_transaction":{"account_label":"Masked fixture account","booking_date":"2026-01-16",
            "amount":"-10.25","currency":"PLN","account_id":"ignored","entry_reference":"ignored"}}
        """
    }

    static func detail(refundCurrency: String = "PLN", refundKind: String = "refund") throws -> ReceiptDeviceGroupDetail {
        try JSONDecoder().decode(
            ReceiptDeviceGroupDetail.self, from: Data(json(refundCurrency: refundCurrency, refundKind: refundKind).utf8)
        )
    }

    static func detail(visibleMemberIndices: [Int], memberCount: Int) throws -> ReceiptDeviceGroupDetail {
        let object = try JSONSerialization.jsonObject(with: Data(json().utf8))
        var payload = try XCTUnwrap(object as? [String: Any])
        var group = try XCTUnwrap(payload["group"] as? [String: Any])
        let members = try XCTUnwrap(payload["members"] as? [[String: Any]])
        group["member_count"] = memberCount
        payload["group"] = group
        payload["members"] = visibleMemberIndices.map { members[$0] }
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(ReceiptDeviceGroupDetail.self, from: data)
    }
}

@MainActor
final class ReceiptDeviceGroupTests: XCTestCase {
    private let origin = URL(string: "https://hestia.example")!
    private let ownerKey = String(repeating: "b", count: 43)

    private var scope: ReceiptSessionScope {
        .init(origin: origin, actor: "u", ownerKey: ownerKey, credential: fakeDeviceToken)
    }

    func testGroupTotalUsesSignedMembersAndExcludesEvidence() throws {
        let detail = try ReceiptDeviceGroupFixture.detail()
        XCTAssertEqual(detail.total?.amount, Decimal(string: "10.25"))
        XCTAssertEqual(detail.total?.currency, "PLN")
        XCTAssertEqual(detail.members.first?.shopName, "Fixture shop")
        XCTAssertEqual(detail.members.last?.date, "2026-02-01")
        XCTAssertEqual(detail.evidence?.id, ReceiptDeviceGroupFixture.evidence)
        XCTAssertEqual(detail.linkedTransaction?.accountLabel, "Masked fixture account")
        XCTAssertNotNil(detail.validated(for: ReceiptDeviceGroupFixture.reference,
                                         selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
        XCTAssertNotNil(detail.validated(for: ReceiptDeviceGroupFixture.reference,
                                         selectedReceiptID: ReceiptDeviceGroupFixture.evidence))
        XCTAssertNil(try ReceiptDeviceGroupFixture.detail(refundCurrency: "EUR").total)
        XCTAssertNil(try ReceiptDeviceGroupFixture.detail(refundKind: "future_kind").total)
    }

    func testMissingNullOrMalformedPaymentKeepsTheGroupReadable() throws {
        for payment in [nil, NSNull(), ["account_label": 7]] as [Any?] {
            let object = try JSONSerialization.jsonObject(with: Data(ReceiptDeviceGroupFixture.json().utf8))
            var payload = try XCTUnwrap(object as? [String: Any])
            payload["linked_transaction"] = payment
            let data = try JSONSerialization.data(withJSONObject: payload)
            let detail = try JSONDecoder().decode(ReceiptDeviceGroupDetail.self, from: data)
            XCTAssertNil(detail.linkedTransaction)
            XCTAssertEqual(detail.members.count, 2)
            XCTAssertNotNil(detail.total)
        }
    }

    func testGroupFailuresExplainThemselvesAndRetryOnlyRequestFailures() {
        let cases: [(ReceiptError, ReceiptGroupFailure, Bool)] = [
            (.forbidden, .noAccess, false), (.notFound, .empty, false), (.disabled, .disabled, false),
            (.rateLimited(retryAfter: nil), .rateLimited, true), (.unavailable, .unavailable, true),
        ]
        for (error, failure, canRetry) in cases {
            XCTAssertEqual(ReceiptGroupFailure(error), failure)
            XCTAssertEqual(failure.canRetry, canRetry)
            XCTAssertEqual(failure.message == nil, failure == .unavailable)
        }
        XCTAssertFalse(ReceiptGroupFailure.changed.canRetry)
        XCTAssertNotNil(ReceiptGroupFailure.changed.message)
    }

    func testPartialGroupValidatesAgainstMarkerAndHidesTotalAndPayment() throws {
        let detail = try ReceiptDeviceGroupFixture.detail(visibleMemberIndices: [0], memberCount: 1)
        let marker = ReceiptDeviceGroupFixture.reference
        let view = try XCTUnwrap(detail.validated(for: marker, selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
        XCTAssertEqual(view.members.map(\.id), [ReceiptDeviceGroupFixture.purchase])
        XCTAssertNil(view.total)
        XCTAssertNil(view.linkedTransaction)

        let stale = ReceiptDeviceGroupReference(id: marker.id, version: marker.version - 1, memberCount: marker.memberCount)
        let foreign = ReceiptDeviceGroupReference(id: ReceiptDeviceGroupFixture.evidence,
                                                  version: marker.version, memberCount: marker.memberCount)
        for invalid in [stale, foreign] {
            XCTAssertNil(detail.validated(for: invalid, selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
        }
        XCTAssertNil(detail.validated(for: marker, selectedReceiptID: ReceiptDeviceGroupFixture.refund))

        for (indices, count) in [([0], 2), ([0, 0], 2), ([], 0)] {
            let invalid = try ReceiptDeviceGroupFixture.detail(visibleMemberIndices: indices, memberCount: count)
            XCTAssertNil(invalid.validated(for: marker, selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
        }
        let full = try ReceiptDeviceGroupFixture.detail()
        XCTAssertNil(full.validated(for: detail.group, selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
    }

    func testGroupReadUsesOnlyTheBoundDeviceBearerAndContract() async throws {
        let transport = CapturingTransport(status: 200, body: ReceiptDeviceGroupFixture.json())
        let api = try client(transport, advertised: true)
        let detail = try await api.receiptGroupDetail(id: ReceiptDeviceGroupFixture.id, scope: scope)
        XCTAssertEqual(detail.group, ReceiptDeviceGroupFixture.reference)
        let request = try XCTUnwrap(transport.last)
        XCTAssertEqual(request.request.method, .get)
        XCTAssertEqual(request.request.path, "/api/budget/receipts/device-token/group-detail?group_id=\(detail.group.id)")
        XCTAssertEqual(request.request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.81.0")
        XCTAssertEqual(request.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(request.request.headerFields[.cookie])
        XCTAssertTrue(request.body.isEmpty)
    }

    func testGroupRateLimitIsRecordedEvenWhenTheSheetClosedMeanwhile() async throws {
        let clock = EvidenceTestClock()
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
        let transport = HeldRateLimitTransport(retryAfter: "30", body: ReceiptDeviceGroupFixture.json())
        let session = try testCredentialSessionStore(origin: origin, token: "fixture-session")
        let commitID = try XCTUnwrap(session.currentSnapshot()?.commitID)
        let api = try client(transport, advertised: true, session: session, cooldown: cooldown)

        let read = Task { [scope] in _ = try await api.receiptGroupDetail(id: ReceiptDeviceGroupFixture.id, scope: scope) }
        defer {
            read.cancel()
            transport.release()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !transport.isHolding, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(transport.isHolding)
        read.cancel()
        transport.release()
        _ = await read.result
        XCTAssertEqual(cooldown.remaining(for: scope, sessionCommitID: commitID), 30)
        XCTAssertNil(cooldown.remaining(for: scope, sessionCommitID: UUID()), "Another login is not limited")
    }

    func testUnadvertisedOrUnboundGroupReadSendsNoRequest() async throws {
        let transport = CapturingTransport(status: 200, body: ReceiptDeviceGroupFixture.json())
        let unadvertised = try client(transport, advertised: false)
        do {
            _ = try await unadvertised.receiptGroupDetail(id: ReceiptDeviceGroupFixture.id, scope: scope)
            XCTFail("Expected the optional feature to be required")
        } catch is CancellationError {}
        let wrongScope = ReceiptSessionScope(origin: origin, actor: "other", ownerKey: ownerKey, credential: fakeDeviceToken)
        let advertised = try client(transport, advertised: true)
        do {
            _ = try await advertised.receiptGroupDetail(id: ReceiptDeviceGroupFixture.id, scope: wrongScope)
            XCTFail("Expected the issued device scope to be required")
        } catch is CancellationError {}
        XCTAssertNil(transport.last)
    }

    func testConfirmedGroupDiscoveryUsesAnAdvertisedScopedListAndItsOwnCursor() async throws {
        let transport = CapturingTransport(status: 200, body: #"{"receipts":[],"next_cursor":"next-group-page"}"#)
        let unadvertised = try client(transport, advertised: false)
        do {
            _ = try await unadvertised.listReviewReceipts(cursor: nil, firstPageFilter: .confirmedGroups, scope: scope)
            XCTFail("Expected group advertisement to be required")
        } catch is CancellationError {}

        let advertised = try client(transport, advertised: true)
        let ordinaryCursor = ReceiptReviewCursor(value: "ordinary-page", filter: .needsAction)
        do {
            _ = try await advertised.listReviewReceipts(cursor: ordinaryCursor, firstPageFilter: .confirmedGroups, scope: scope)
            XCTFail("Expected the ordinary cursor to be rejected")
        } catch is CancellationError {}
        XCTAssertNil(transport.last)

        let cursor = ReceiptReviewCursor(value: "group-page", filter: .confirmedGroups)
        let page = try await advertised.listReviewReceipts(cursor: cursor, firstPageFilter: .confirmedGroups, scope: scope)
        XCTAssertEqual(page.nextCursor?.filter, .confirmedGroups)
        XCTAssertEqual(page.nextCursor?.value, "next-group-page")
        let captured = try XCTUnwrap(transport.last)
        XCTAssertEqual(captured.request.method, .post)
        XCTAssertEqual(captured.request.path, "/api/budget/receipts/list")
        XCTAssertEqual(captured.request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.65.0")
        XCTAssertEqual(captured.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(captured.request.headerFields[.cookie])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.body) as? [String: Any])
        XCTAssertEqual(body["status"] as? String, "confirmed")
        XCTAssertEqual(body["linked"] as? Bool, true)
        XCTAssertEqual(body["evidence"] as? String, "exclude")
        XCTAssertEqual(body["cursor"] as? String, "group-page")
        XCTAssertEqual(body["limit"] as? Int, 200)
        XCTAssertNil(body["statuses"])
    }

    private func client(_ transport: any ClientTransport, advertised: Bool, session: CredentialSessionStore? = nil,
                        cooldown: ReceiptDetailCooldown? = nil) throws -> APIClient {
        let session = try session ?? testCredentialSessionStore(origin: origin, token: "fixture-session")
        let grants = ReceiptReviewGate.requiredPermissions
        let issued = grants.map(\.rawValue)
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore(.init(
            server: origin, provenance: .exchanged, actor: "u", owner: "u", ownerKey: ownerKey,
            issuedPermissions: issued, lastUsableCeiling: issued, deviceScope: .device, credential: fakeDeviceToken
        )), serverURL: { [origin] in origin }, groupDetailCooldown: cooldown)
        pairing.bindSessionStore(session)
        pairing.setServerFeatures(.init(authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil,
                                        isLegacy: false, receiptDeviceGroupDetail: advertised),
                                  capabilities: .init(user: "u", ownBudget: .init(
                                    permissions: grants, canView: false, canUseReceipts: true, canManageDevices: false
                                  )))
        return APIClient(transport: transport, receiptPairing: pairing, sessionStore: session, receiptReviewEnabled: { true })
    }
}
