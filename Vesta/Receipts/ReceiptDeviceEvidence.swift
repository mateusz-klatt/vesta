import Foundation
import HTTPTypes
import OpenAPIRuntime

// Provisional device evidence contract from hestia #359. Replace this seam with
// generated operations and schemas when 0.75.0 is deployed and Vesta re-pins.
enum ReceiptDeviceEvidenceContract {
    static let version = "0.75.0"
    static let header = HTTPField.Name("X-Hestia-Contract-Version")!
    static let attachPath = "/api/budget/receipts/attach-evidence"

    struct Advertisement: Decodable {
        let enabled: Bool?

        private enum CodingKeys: String, CodingKey { case enabled = "receipt_device_evidence" }
    }

    enum Operation: String {
        case detail = "receiptDetailForDeviceEvidence"
        case attach = "attachReceiptDeviceEvidence"

        var method: HTTPRequest.Method { self == .detail ? .get : .post }
        var path: String {
            switch self {
            case .detail: "/api/budget/receipts/detail"
            case .attach: ReceiptDeviceEvidenceContract.attachPath
            }
        }

        func matches(_ request: HTTPRequest) -> Bool {
            let pathOnly = request.path?.split(separator: "?", maxSplits: 1).first
            return request.method == method && pathOnly == path[...]
                && (self != .attach || request.path == path)
                && request.headerFields[ReceiptDeviceEvidenceContract.header] == ReceiptDeviceEvidenceContract.version
        }
    }

    static func detailRequest(id: String) -> HTTPRequest {
        var url = URLComponents()
        url.path = Operation.detail.path
        url.queryItems = [.init(name: "receipt_id", value: id)]
        return HTTPRequest(method: .get, scheme: nil, authority: nil, path: url.string,
                           headerFields: [header: version, .accept: "application/json"])
    }

    static var attachRequest: HTTPRequest {
        HTTPRequest(method: .post, scheme: nil, authority: nil, path: attachPath,
                    headerFields: [header: version, .accept: "application/json", .contentType: "application/json"])
    }

    static func decode<Result: Decodable>(_ type: Result.Type, body: HTTPBody?) async throws -> Result {
        guard let body else { throw ReceiptError.api(.unexpected("Missing receipt evidence response")) }
        let data = try await Data(collecting: body, upTo: .max)
        return try JSONDecoder().decode(type, from: data)
    }
}

struct ReceiptEvidenceTarget: Decodable, Equatable, Sendable {
    let receiptID: String
    let version: Int
    let rawShopName: String?
    let receiptDate: String

    private enum CodingKeys: String, CodingKey {
        case receiptID = "receipt_id", version, rawShopName = "raw_shop_name", receiptDate = "receipt_date"
    }
}

struct ReceiptEvidenceDetail: Decodable, Sendable {
    let detail: ReceiptDetailResult
    let evidenceTarget: ReceiptEvidenceTarget?

    init(detail: ReceiptDetailResult, evidenceTarget: ReceiptEvidenceTarget?) {
        self.detail = detail
        self.evidenceTarget = evidenceTarget
    }

    private enum CodingKeys: String, CodingKey { case evidenceTarget = "evidence_target" }

    init(from decoder: any Decoder) throws {
        detail = try ReceiptDetailResult(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        evidenceTarget = try values.decodeIfPresent(ReceiptEvidenceTarget.self, forKey: .evidenceTarget)
    }
}

struct ReceiptEvidenceRequest: Codable, Equatable, Sendable {
    let receiptID: String
    let expectedVersion: Int
    let targetReceiptID: String
    let targetExpectedVersion: Int

    private enum CodingKeys: String, CodingKey {
        case receiptID = "receipt_id", expectedVersion = "expected_version"
        case targetReceiptID = "target_receipt_id", targetExpectedVersion = "target_expected_version"
    }
}

struct ReceiptEvidenceResult: Decodable, Sendable {
    let receipt: ReceiptDetail
    let evidenceForReceiptID: String?

    init(receipt: ReceiptDetail, evidenceForReceiptID: String?) {
        self.receipt = receipt
        self.evidenceForReceiptID = evidenceForReceiptID
    }

    private enum CodingKeys: String, CodingKey { case ok, receipt, evidenceForReceiptID = "evidence_for_receipt_id" }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Bool.self, forKey: .ok) else {
            throw DecodingError.dataCorruptedError(forKey: .ok, in: values, debugDescription: "Expected an attached receipt")
        }
        let receiptDecoder = try values.superDecoder(forKey: .receipt)
        receipt = try ReceiptDetail(from: receiptDecoder)
        let receiptValues = try receiptDecoder.container(keyedBy: CodingKeys.self)
        evidenceForReceiptID = try receiptValues.decodeIfPresent(String.self, forKey: .evidenceForReceiptID)
    }
}
