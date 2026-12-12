import XCTest
import SwiftUI
import UIKit
import OSLog
@testable import Vesta

private actor SlowReviewAPI: ReceiptReviewAPI {
    let delay: Double
    let count: Int
    init(delay: Double, count: Int) { self.delay = delay; self.count = count }
    static func summary(_ i: Int) -> ReceiptReviewSummary {
        .init(receiptId: String(format: "00000000-0000-0000-0000-%012d", i), rawShopName: "Shop \(i % 3)", chainKey: nil, version: 1)
    }
    func listReviewReceipts(cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope) async throws -> ReceiptReviewPage {
        try await Task.sleep(for: .seconds(delay))
        return .init(receipts: (0..<count).map(Self.summary))
    }
    func receiptDetail(id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract) async throws -> ReceiptDetailResult {
        .init(receipt: .init(summary: Self.summary(0), lines: [.init()]), candidates: nil)
    }
    func searchReceiptTransactions(_ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope: ReceiptSessionScope) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult { .init(items: []) }
    func confirmImportedReceipt(_ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract) async throws -> ReceiptDetail { throw ReceiptError.forbidden }
}

private struct Host: View {
    let store: ReceiptReviewStore
    @State var shown = false
    var body: some View {
        NavigationStack {
            Text("home").navigationTitle("Rooms")
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("x") {} } }
                .task { try? await Task.sleep(for: .milliseconds(700)); shown = true }
                .sheet(isPresented: $shown) { ReceiptReviewView(store: store) }
        }
    }
}

@MainActor
final class TmpNavTests: XCTestCase {
    private func bars(_ v: UIView) -> [UINavigationBar] {
        (v as? UINavigationBar).map { [$0] } ?? v.subviews.flatMap(bars)
    }
    func testA0() async throws { try await run([(0, 3)]) }
    func testB01() async throws { try await run([(0.1, 3)]) }
    func testC03() async throws { try await run([(0.3, 3)]) }
    func testD05() async throws { try await run([(0.5, 40)]) }
    func testE1() async throws { try await run([(1, 3)]) }
    func testF1empty() async throws { try await run([(1, 0)]) }
    private func run(_ cases: [(Double, Int)]) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        for (delay, count) in cases {
            let start = Date()
            let scope = ReceiptSessionScope(origin: URL(string: "https://hestia.example")!, actor: "u", ownerKey: String(repeating: "b", count: 43), credential: fakeDeviceToken)
            let store = ReceiptReviewStore(api: SlowReviewAPI(delay: delay, count: count), scope: scope)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: Host(store: store))
            window.makeKeyAndVisible()
            var seen = Set<String>()
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(50))
                for b in bars(window) + scene.windows.flatMap(bars) {
                    let items = (b.items ?? []).map { "\($0.title ?? "nil"):L\($0.leadingItemGroups.count)T\($0.trailingItemGroups.count)" }.joined(separator: ",")
                    seen.insert("\(ObjectIdentifier(b).hashValue % 1000) \(items)")
                }
            }
            print("NAVTEST delay=\(delay) count=\(count) receipts=\(store.receipts.count) bars=\(seen.sorted())")
            let log = try OSLogStore(scope: .currentProcessIdentifier)
            for e in try log.getEntries(at: log.position(date: start)) where e.composedMessage.lowercased().contains("navigation") || e.composedMessage.contains("toolbar") {
                print("NAVLOG \(e.composedMessage.prefix(500))")
            }
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
        }
    }
}
