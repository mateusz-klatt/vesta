import XCTest
@testable import Vesta

/// Issue #59: Settings confirms before unpairing, as Vesta Android's `HestiaUnpairConfirmation` does.
final class UnpairConfirmationTests: XCTestCase {
    func testRequestIsPresentedOnlyWhilePairedInItsGeneration() throws {
        var confirmation = UnpairConfirmation()
        XCTAssertNil(confirmation.presented(accessGeneration: 1, isPaired: true))

        confirmation.request(accessGeneration: 1, isPaired: true, isBusy: false)
        XCTAssertNotNil(confirmation.presented(accessGeneration: 1, isPaired: true))
        // A newer account or permission set, or a status change, discards the question.
        XCTAssertNil(confirmation.presented(accessGeneration: 2, isPaired: true))
        XCTAssertNil(confirmation.presented(accessGeneration: 1, isPaired: false))

        confirmation.dismiss()
        XCTAssertNil(confirmation.presented(accessGeneration: 1, isPaired: true))
    }

    func testNoRequestWhileNotPairedOrBusy() {
        var confirmation = UnpairConfirmation()
        confirmation.request(accessGeneration: 1, isPaired: false, isBusy: false)
        XCTAssertNil(confirmation.presented(accessGeneration: 1, isPaired: true))
        confirmation.request(accessGeneration: 1, isPaired: true, isBusy: true)
        XCTAssertNil(confirmation.presented(accessGeneration: 1, isPaired: true))
    }

    func testDoubleTapConfirmsOnce() throws {
        var confirmation = UnpairConfirmation()
        confirmation.request(accessGeneration: 3, isPaired: true, isBusy: false)
        let request = try XCTUnwrap(confirmation.presented(accessGeneration: 3, isPaired: true))

        XCTAssertTrue(confirmation.confirm(request, accessGeneration: 3, isPaired: true, isBusy: false))
        XCTAssertFalse(confirmation.confirm(request, accessGeneration: 3, isPaired: true, isBusy: false))
        XCTAssertNil(confirmation.presented(accessGeneration: 3, isPaired: true))
    }

    func testConfirmWorksWhetherTheAlertDismissesBeforeOrAfterItsAction() throws {
        var confirmation = UnpairConfirmation()
        confirmation.request(accessGeneration: 1, isPaired: true, isBusy: false)
        let request = try XCTUnwrap(confirmation.presented(accessGeneration: 1, isPaired: true))
        confirmation.dismiss()
        XCTAssertTrue(confirmation.confirm(request, accessGeneration: 1, isPaired: true, isBusy: false))
        confirmation.dismiss()
        XCTAssertFalse(confirmation.confirm(request, accessGeneration: 1, isPaired: true, isBusy: false))
    }

    func testStaleOrBusyConfirmationDoesNotUnpair() throws {
        var confirmation = UnpairConfirmation()
        confirmation.request(accessGeneration: 1, isPaired: true, isBusy: false)
        let request = try XCTUnwrap(confirmation.presented(accessGeneration: 1, isPaired: true))
        // A stale generation refuses and dismisses the question.
        XCTAssertFalse(confirmation.confirm(request, accessGeneration: 2, isPaired: true, isBusy: false))
        XCTAssertNil(confirmation.presented(accessGeneration: 1, isPaired: true))

        // Busy refuses but keeps the question open, as Android disables its confirm button meanwhile;
        // the same request confirms once the work is done.
        confirmation.request(accessGeneration: 2, isPaired: true, isBusy: false)
        let busy = try XCTUnwrap(confirmation.presented(accessGeneration: 2, isPaired: true))
        XCTAssertFalse(confirmation.confirm(busy, accessGeneration: 2, isPaired: true, isBusy: true))
        XCTAssertEqual(confirmation.presented(accessGeneration: 2, isPaired: true), busy)
        XCTAssertTrue(confirmation.confirm(busy, accessGeneration: 2, isPaired: true, isBusy: false))
        XCTAssertNil(confirmation.presented(accessGeneration: 2, isPaired: true))

        // No longer paired refuses and dismisses the question.
        confirmation.request(accessGeneration: 2, isPaired: true, isBusy: false)
        let unpaired = try XCTUnwrap(confirmation.presented(accessGeneration: 2, isPaired: true))
        XCTAssertFalse(confirmation.confirm(unpaired, accessGeneration: 2, isPaired: false, isBusy: false))
        XCTAssertNil(confirmation.presented(accessGeneration: 2, isPaired: true))

        // A fresh request after a refused one still confirms.
        confirmation.request(accessGeneration: 2, isPaired: true, isBusy: false)
        let fresh = try XCTUnwrap(confirmation.presented(accessGeneration: 2, isPaired: true))
        XCTAssertNotEqual(fresh, unpaired)
        XCTAssertTrue(confirmation.confirm(fresh, accessGeneration: 2, isPaired: true, isBusy: false))
    }

    func testConsequenceIsShownUnlessTheCredentialOpensTheBudget() {
        XCTAssertEqual(UnpairConfirmation.message(includesBudget: false)?.key, "This phone will lose access to receipts.")
        XCTAssertNil(UnpairConfirmation.message(includesBudget: true))
    }

    func testUnpairPhoneStringsInPolish() {
        let polish = Locale(identifier: "pl")
        XCTAssertEqual(String(localized: LocalizedStringResource("Unpair phone", locale: polish)), "Rozparuj telefon")
        var consequence = UnpairConfirmation.consequence
        consequence.locale = polish
        XCTAssertEqual(String(localized: consequence), "Ten telefon straci dostęp do paragonów.")
    }

    @MainActor
    func testWithdrawnReceiptsDiscardAPendingConfirmation() async {
        let api = MockHestiaAPI()
        let app = AppState(api: api)
        await api.setCapabilities(Capabilities(delegatedReceipts: .init(permissions: [.budgetReceiptsAdd], canUse: true)))
        await app.connect()

        var confirmation = UnpairConfirmation()
        confirmation.request(accessGeneration: app.receiptAccessGeneration, isPaired: true, isBusy: false)
        XCTAssertNotNil(confirmation.presented(accessGeneration: app.receiptAccessGeneration, isPaired: true))

        await api.setCapabilities(.init())
        await app.refresh()

        XCTAssertNil(confirmation.presented(accessGeneration: app.receiptAccessGeneration, isPaired: true))
    }
}
