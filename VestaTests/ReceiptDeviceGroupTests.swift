import Foundation
import HTTPTypes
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
        XCTAssertTrue(detail.matches(ReceiptDeviceGroupFixture.reference, selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
        XCTAssertTrue(detail.matches(ReceiptDeviceGroupFixture.reference, selectedReceiptID: ReceiptDeviceGroupFixture.evidence))
        XCTAssertFalse(detail.matches(ReceiptDeviceGroupFixture.reference, selectedReceiptID: "different"))
        let stale = ReceiptDeviceGroupReference(id: ReceiptDeviceGroupFixture.id, version: 2, memberCount: 2)
        XCTAssertFalse(detail.matches(stale, selectedReceiptID: ReceiptDeviceGroupFixture.purchase))
        XCTAssertNil(try ReceiptDeviceGroupFixture.detail(refundCurrency: "EUR").total)
        XCTAssertNil(try ReceiptDeviceGroupFixture.detail(refundKind: "future_kind").total)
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

    private func client(_ transport: CapturingTransport, advertised: Bool) throws -> APIClient {
        let session = try testCredentialSessionStore(origin: origin, token: "fixture-session")
        let grants = ReceiptReviewGate.requiredPermissions
        let issued = grants.map(\.rawValue)
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore(.init(
            server: origin, provenance: .exchanged, actor: "u", owner: "u", ownerKey: ownerKey,
            issuedPermissions: issued, lastUsableCeiling: issued, deviceScope: .device, credential: fakeDeviceToken
        )), serverURL: { [origin] in origin })
        pairing.bindSessionStore(session)
        pairing.setServerFeatures(.init(authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil,
                                        isLegacy: false, receiptDeviceGroupDetail: advertised),
                                  capabilities: .init(user: "u", ownBudget: .init(
                                    permissions: grants, canView: false, canUseReceipts: true, canManageDevices: false
                                  )))
        return APIClient(transport: transport, receiptPairing: pairing, sessionStore: session, receiptReviewEnabled: { true })
    }
}
