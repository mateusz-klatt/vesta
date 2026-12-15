import Foundation
import HTTPTypes
import XCTest
@testable import Vesta

@MainActor
final class ReceiptTransactionPickerClientTests: XCTestCase {
    private let origin = URL(string: "https://hestia.example")!
    private let ownerKey = String(repeating: "b", count: 43)
    private let receiptID = "00000000-0000-0000-0000-000000000001"
    private let transactionID = "1." + String(repeating: "a", count: 64)
    private nonisolated static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!

    private var scope: ReceiptSessionScope {
        .init(origin: origin, actor: "u", ownerKey: ownerKey, credential: fakeDeviceToken)
    }

    private var confirmation: ReceiptConfirmRequest {
        .init(currency: "PLN", expectedVersion: 2, link: .transaction(.init(transactionId: transactionID)),
              paymentMethod: .card, receiptDate: "2026-11-22", receiptId: receiptID,
              receiptKind: .purchase, totalAmount: "12.34")
    }

    private func client(_ transport: CapturingTransport, version: String = "0.71.0", advertised: Bool? = true,
                        matching: Bool = true, tokenMatching: Bool = true) async throws -> APIClient {
        let session = try testCredentialSessionStore(origin: origin, token: "fixture-session")
        var permissions = ReceiptReviewGate.requiredPermissions
        var issuedPermissions = permissions
        if matching { permissions.insert(.budgetReceiptsMatch) }
        if tokenMatching { issuedPermissions.insert(.budgetReceiptsMatch) }
        let grants = permissions.map(\.rawValue)
        let issuedGrants = issuedPermissions.map(\.rawValue)
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore(.init(
            server: origin, provenance: .exchanged, actor: "u", owner: "u", ownerKey: ownerKey,
            issuedPermissions: issuedGrants, lastUsableCeiling: issuedGrants, deviceScope: .device, credential: fakeDeviceToken
        )), serverURL: { [origin] in origin })
        pairing.bindSessionStore(session)

        var featureFields: [String: Any] = [
            "auth_contract": 2, "features": ["capabilities", "device_exchange"], "qr_origin": NSNull(),
        ]
        let unnegotiatedFeaturesData = try JSONSerialization.data(withJSONObject: featureFields)
        featureFields["receipt_device_transaction_search"] = advertised
        if version != "0.71.0" { featureFields["receipt_device_evidence"] = advertised }
        let featuresData = try JSONSerialization.data(withJSONObject: featureFields)
        let unsupportedVersions = Set(["0.76.0", "0.74.0", "0.71.0"].prefix { $0 != version })
        let capabilitiesData = try JSONSerialization.data(withJSONObject: [
            "user": "u", "actor_tag": NSNull(), "installation_permissions": [], "household_available": false,
            "delegated_receipts": NSNull(), "own_budget": [
                "permissions": grants, "can_view": false, "can_use_receipts": true, "can_manage_devices": true,
            ],
        ])
        let capabilityAPI = APIClient(transport: StubTransport { request in
            XCTAssertEqual(request.method, .get)
            XCTAssertNil(request.headerFields[.cookie])
            switch request.path {
            case "/api/auth/features":
                XCTAssertNil(request.headerFields[.authorization])
                let requestedVersion = try XCTUnwrap(request.headerFields[Self.contractHeader])
                if advertised == nil || requestedVersion == "0.81.0" || unsupportedVersions.contains(requestedVersion)
                    || requestedVersion == AlarmContract.memberAccessProbeVersion {
                    return (200, unnegotiatedFeaturesData)
                }
                XCTAssertEqual(requestedVersion, version)
                return (200, featuresData)
            case "/api/me/capabilities":
                XCTAssertEqual(request.headerFields[Self.contractHeader], "0.87.0")
                XCTAssertEqual(request.headerFields[.authorization], "Bearer fixture-session")
                return (200, capabilitiesData)
            default:
                XCTFail("Unexpected authorization request")
                return (404, nil)
            }
        }, sessionStore: session)
        let features = try await capabilityAPI.probeFeatures(on: origin)
        XCTAssertTrue(features.supports(.capabilities))
        XCTAssertTrue(features.supports(.deviceExchange))
        let capabilities = try await capabilityAPI.capabilities(on: origin, features: features)
        pairing.setServerFeatures(features, capabilities: capabilities)
        return APIClient(transport: transport, receiptPairing: pairing, sessionStore: session, receiptReviewEnabled: { true })
    }

    func testUnsupportedAdvertisementOrMissingMatchingSendsNoSearchOrManualConfirm() async throws {
        let cases: [(advertised: Bool?, matching: Bool, tokenMatching: Bool)] = [
            (nil, true, true), (false, true, true), (true, false, true), (true, true, false),
        ]
        for version in ["0.71.0", "0.76.0"] {
            for (advertised, matching, tokenMatching) in cases {
                let transport = CapturingTransport(status: 200, body: #"{"items":[],"next_cursor":null}"#)
                let api = try await client(transport, version: version, advertised: advertised,
                                           matching: matching, tokenMatching: tokenMatching)
                do {
                    _ = try await api.searchReceiptTransactions(.init(receiptId: receiptID, sort: .date), scope: scope)
                    XCTFail("Expected search to be blocked")
                } catch is CancellationError {}
                do {
                    _ = try await api.confirmImportedReceipt(confirmation, scope: scope, contract: .fx)
                    XCTFail("Expected manual confirm to be blocked")
                } catch is CancellationError {}
                XCTAssertNil(transport.last)
            }
        }
    }

    func testOlderServersUseLegacyRequestAndPreserveServerOrder() async throws {
        let body = """
            {"items":[
              {"id":"second","date":null,"amount":"12.35","amount_delta":"0.01","includes_fee":false,
               "currency":"PLN","account_label":"Household","counterparty":null,"title":"Groceries"},
              {"id":"first","date":"2026-11-22","amount":"12.34","amount_delta":null,"includes_fee":true,
               "currency":"PLN","account_label":"Household","counterparty":"Shop","title":null}
            ],"next_cursor":"next"}
            """
        for version in ["0.71.0", "0.74.0"] {
            let transport = CapturingTransport(status: 200, body: body)
            let api = try await client(transport, version: version)
            let result = try await api.searchReceiptTransactions(
                .init(receiptId: receiptID, amountMin: "0", currency: "PLN", includeLinked: true,
                      query: "shop", sort: .date, wide: true), scope: scope
            )
            XCTAssertEqual(result.items.map(\.id), ["second", "first"])
            XCTAssertEqual(result.items.last?.date, "2026-11-22")
            XCTAssertNil(result.items.last?.dateDeltaDays)
            XCTAssertNil(result.items.last?.linkedTo)
            XCTAssertEqual(result.nextCursor, "next")
            let sent = try XCTUnwrap(transport.last)
            assertPickerRequest(sent.request, path: "/api/budget/receipts/device-token/transaction-search")
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? NSDictionary)
            XCTAssertEqual(object, ["receipt_id": receiptID, "amount_min": "0", "currency": "PLN",
                                    "query": "shop", "wide": true] as NSDictionary)
        }
    }

    func testPickerV2SendsSortAndLinkedOptionsWithItsCursor() async throws {
        let transport = CapturingTransport(status: 200, body: #"{"items":[],"next_cursor":"page-two"}"#)
        let api = try await client(transport, version: "0.76.0")
        for (sort, includeLinked) in [(ReceiptTransactionSort.date, false), (.amount, true)] {
            var request = Components.Schemas.BudgetReceiptTransactionSearchRequest(
                receiptId: receiptID, includeLinked: includeLinked, sort: sort
            )
            let firstPage = try await api.searchReceiptTransactions(request, scope: scope)
            let first = try XCTUnwrap(transport.last)
            assertPickerRequest(first.request, path: "/api/budget/receipts/device-token/transaction-search", version: "0.76.0")
            let firstBody = try XCTUnwrap(JSONSerialization.jsonObject(with: first.body) as? NSDictionary)
            XCTAssertEqual(firstBody, ["receipt_id": receiptID, "include_linked": includeLinked, "sort": sort.rawValue] as NSDictionary)

            request.cursor = try XCTUnwrap(firstPage.nextCursor)
            _ = try await api.searchReceiptTransactions(request, scope: scope)
            let next = try XCTUnwrap(transport.last)
            assertPickerRequest(next.request, path: "/api/budget/receipts/device-token/transaction-search", version: "0.76.0")
            let nextBody = try XCTUnwrap(JSONSerialization.jsonObject(with: next.body) as? NSDictionary)
            XCTAssertEqual(nextBody, ["receipt_id": receiptID, "include_linked": includeLinked, "sort": sort.rawValue,
                                      "cursor": "page-two"] as NSDictionary)
        }
    }

    func testPickerV2DecodesSignedDeltasAndOccupiedRowsIncludingUnknownKinds() async throws {
        let metadata: [(String, [String: Any])] = [
            ("receipt", ["kind": "receipt", "raw_shop_name": "Shop", "receipt_date": NSNull(), "evidence": [
                "target_receipt_id": receiptID, "target_expected_version": 2,
            ]]),
            ("transfer", ["kind": "transfer"]),
            ("group", ["kind": "group"]),
            ("future", ["kind": "future"]),
            ("available", [:]),
        ]
        let items: [[String: Any]] = metadata.enumerated().map { index, row in
            let (id, link) = row
            return [
                "id": id, "date": "2026-11-22", "amount": "12.34", "amount_delta": "0.00", "includes_fee": false,
                "currency": "PLN", "account_label": "Household", "counterparty": NSNull(), "title": NSNull(),
                "date_delta_days": index - 2, "linked_to": link.isEmpty ? NSNull() as Any : link,
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: ["items": items, "next_cursor": NSNull()])
        let transport = CapturingTransport(status: 200, body: String(decoding: data, as: UTF8.self))
        let api = try await client(transport, version: "0.76.0")
        let result = try await api.searchReceiptTransactions(
            .init(receiptId: receiptID, includeLinked: true, sort: .amount), scope: scope
        )
        XCTAssertEqual(result.items.map(\.id), metadata.map { $0.0 })
        XCTAssertEqual(result.items.map(\.dateDeltaDays), [-2, -1, 0, 1, 2])
        XCTAssertEqual(result.items.map { $0.linkedTo?.kind }, [.receipt, .transfer, .group, .unknown, nil])
        XCTAssertEqual(result.items.first?.linkedTo?.rawShopName, "Shop")
        XCTAssertEqual(result.items.first?.linkedTo?.evidence?.targetReceiptId, receiptID)
    }

    func testOlderServerDoesNotReceiveCursorWithPickerV2Options() async throws {
        let transport = CapturingTransport(status: 200, body: #"{"items":[],"next_cursor":null}"#)
        let api = try await client(transport, version: "0.74.0")
        do {
            _ = try await api.searchReceiptTransactions(
                .init(receiptId: receiptID, cursor: "page-two", includeLinked: true, sort: .amount), scope: scope
            )
            XCTFail("Expected the newer contract's cursor to be blocked")
        } catch is CancellationError {}
        XCTAssertNil(transport.last)
    }

    func testGeneratedBrowserSearchCannotSendDeviceBearer() async throws {
        let transport = CapturingTransport(status: 200, body: #"{"items":[],"next_cursor":null}"#)
        let api = try await client(transport, version: "0.76.0")
        let browser = await api.requestClient(on: origin)
        do {
            _ = try await browser.searchBudgetReceiptTransactions(.init(
                headers: .init(xHestiaContractVersion: "0.76.0"), body: .json(.init(receiptId: receiptID))
            ))
            XCTFail("Expected browser search to be blocked")
        } catch {
            XCTAssertEqual(ReceiptError.wrap(error), .forbidden)
        }
        XCTAssertNil(transport.last, "The generated browser route must never reach the transport with device credentials")
    }

    func testManualConfirmSendsOnlyReceiptScopedTransactionIDInLink() async throws {
        var receipt = ReceiptDetail(summary: .init(receiptId: receiptID, version: 3), lines: [])
        receipt.summary.linked = true
        let data = try JSONEncoder().encode(Components.Schemas.BudgetReceiptConfirmResult(ok: true, receipt: receipt))
        let transport = CapturingTransport(status: 200, body: String(decoding: data, as: UTF8.self))
        let api = try await client(transport, version: "0.76.0")
        let saved = try await api.confirmImportedReceipt(confirmation, scope: scope, contract: .fx)
        XCTAssertTrue(saved.summary.linked)
        let sent = try XCTUnwrap(transport.last)
        assertPickerRequest(sent.request, path: "/api/budget/receipts/confirm")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        XCTAssertEqual(object["link"] as? [String: String], ["transaction_id": transactionID])
        XCTAssertEqual(object["expected_version"] as? Int, 2)
        XCTAssertTrue(object["receipt_time"] is NSNull)
        XCTAssertNil(object["lines"])
    }

    func testPickerHTTPFailuresMatchReceiptErrors() async throws {
        for (status, code, expected) in [
            (400, "budget_receipt_invalid_request", ReceiptError.rejected("budget_receipt_invalid_request")),
            (403, "budget_forbidden", .forbidden),
            (404, "budget_receipt_not_found", .notFound),
            (409, "budget_requires_sqlite_users", .rejected("budget_requires_sqlite_users")),
            (429, "device_token_rate_limited", .rateLimited(retryAfter: nil)),
        ] {
            let transport = CapturingTransport(status: status, body: #"{"error":{"code":"\#(code)"}}"#)
            let api = try await client(transport)
            await assertReceiptError(
                try await api.searchReceiptTransactions(.init(receiptId: receiptID), scope: scope), expected
            )
        }
        let transport = CapturingTransport(status: 409, body: #"{"error":"budget_receipt_tx_already_linked"}"#)
        let api = try await client(transport)
        await assertReceiptError(try await api.confirmImportedReceipt(confirmation, scope: scope, contract: .fx), .alreadyLinked)
    }

    private func assertPickerRequest(
        _ request: HTTPRequest, path: String, version: String = "0.71.0",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(request.method, .post, file: file, line: line)
        XCTAssertEqual(request.path, path, file: file, line: line)
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)", file: file, line: line)
        XCTAssertNil(request.headerFields[.cookie], file: file, line: line)
        XCTAssertEqual(request.headerFields[Self.contractHeader], version, file: file, line: line)
    }
}
