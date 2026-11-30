import CoreGraphics
import XCTest
@testable import Vesta

@MainActor
final class ReceiptFlowRaceTests: XCTestCase {
    func testPhotoLoadingFailureStaysAtCaptureAndAllowsRetry() async throws {
        let api = MockReceiptsAPI()
        let recognizer = StubRecognizer(fragments: [
            TextFragment(text: "Receipt text", box: CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.02)),
        ])
        let flow = ReceiptFlow(api: api, recognizer: recognizer)

        await flow.recognize { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(flow.step, .capture)
        XCTAssertEqual(flow.error, .photoUnavailable)
        XCTAssertFalse(flow.isBusy)

        await flow.recognize { [] }
        XCTAssertEqual(flow.error, .photoUnavailable)
        XCTAssertFalse(flow.isBusy)

        let page = try image()
        await flow.recognize { [page] }
        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text, "Receipt text")
        XCTAssertNil(flow.error)
        XCTAssertFalse(flow.isBusy)
        let calls = await api.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testPhotoWithoutReadableTextStaysAtCaptureAndAllowsPaste() async throws {
        let flow = ReceiptFlow(api: MockReceiptsAPI(), recognizer: StubRecognizer(fragments: [
            TextFragment(text: " \n ", box: CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.02)),
        ]))
        await flow.recognize([try image()])

        XCTAssertEqual(flow.step, .capture)
        XCTAssertEqual(flow.text, "")
        XCTAssertEqual(flow.error, .noReadableText)
        XCTAssertFalse(flow.isBusy)

        flow.useText("Pasted receipt")
        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text, "Pasted receipt")
        XCTAssertNil(flow.error)
    }

    func testOCRSurfacesLineLimitBeforeSending() async throws {
        let api = MockReceiptsAPI()
        let fragments = (0...ReceiptText.maxLines / 2).map { row in
            TextFragment(text: "Product", box: CGRect(x: 0.1, y: 0.95 - CGFloat(row) * 0.003,
                                                     width: 0.5, height: 0.001))
        }
        let flow = ReceiptFlow(api: api, recognizer: StubRecognizer(fragments: fragments))
        let page = try image()

        await flow.recognize([page, page])

        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text.split(separator: "\n").count, ReceiptText.maxLines + 2)
        XCTAssertEqual(flow.error, .tooLarge)
        await flow.send()
        XCTAssertEqual(flow.error, .tooLarge)
        let calls = await api.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testOCRSurfacesUTF8LimitAndAllowsShortening() async throws {
        let api = MockReceiptsAPI()
        let text = String(repeating: "ą", count: ReceiptText.maxBytes / 2) + "A"
        let fragment = TextFragment(text: text, box: CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.02))
        let flow = ReceiptFlow(api: api, recognizer: StubRecognizer(fragments: [fragment]))

        await flow.recognize([try image()])

        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text, text)
        XCTAssertEqual(flow.error, .tooLarge)
        XCTAssertEqual(String(localized: ReceiptError.tooLarge.title), "Receipt text is too long")
        await flow.send()
        XCTAssertEqual(flow.error, .tooLarge)
        let oversizedCalls = await api.calls
        XCTAssertTrue(oversizedCalls.isEmpty)

        flow.text = "Shortened receipt"
        await flow.send()
        XCTAssertNil(flow.error)
        XCTAssertEqual(flow.step, .review)
        let shortenedCalls = await api.calls
        XCTAssertEqual(shortenedCalls, [.parse("Shortened receipt", .localOcr)])
    }

    func testLocalPhotoErrorsOfferRecoveryWithoutPairing() {
        for (error, code) in [(ReceiptError.photoUnavailable, "photo_unavailable"), (.noReadableText, "no_readable_text")] {
            XCTAssertEqual(String(localized: error.title), "Couldn’t read photo")
            XCTAssertEqual(String(localized: error.message),
                           "Choose another photo, scan again, or paste the receipt text.")
            XCTAssertNil(error.technical)
            XCTAssertFalse(error.requiresPairing)
            XCTAssertFalse(error.isAccessDenial)
            XCTAssertEqual(error.reviewCode, code)
        }
    }

    func testCancelledPhotoLoadingIsSilent() async {
        for cancellation in [CancellationError() as any Error, URLError(.cancelled), CocoaError(.userCancelled)] {
            let flow = ReceiptFlow(api: MockReceiptsAPI())
            await flow.recognize { throw cancellation }
            XCTAssertEqual(flow.step, .capture)
            XCTAssertNil(flow.error)
            XCTAssertFalse(flow.isBusy)
        }
    }

    func testLatePhotoLoadFailureDoesNotReplacePastedText() async {
        let gate = OperationGate()
        let flow = ReceiptFlow(api: MockReceiptsAPI())
        let loading = Task {
            await flow.recognize {
                await gate.pause()
                throw ReceiptError.photoUnavailable
            }
        }
        await gate.waitUntilPaused()
        flow.useText("Pasted receipt")
        await gate.resume()
        await loading.value

        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text, "Pasted receipt")
        XCTAssertNil(flow.error)
        XCTAssertFalse(flow.isBusy)
    }

    func testAbandonedPhotoLoadingDoesNotPublishError() async {
        let gate = OperationGate()
        let flow = ReceiptFlow(api: MockReceiptsAPI())
        let loading = Task {
            await flow.recognize {
                await gate.pause()
                throw ReceiptError.photoUnavailable
            }
        }
        await gate.waitUntilPaused()
        await flow.abandon()
        await gate.resume()
        await loading.value

        XCTAssertNil(flow.error)
        XCTAssertFalse(flow.isBusy)
        XCTAssertEqual(flow.step, .capture)
    }

    func testAbandonStopsRecognitionAfterInFlightStrip() async throws {
        try await assertStopsReaderAfterCancellation { flow, _ in await flow.abandon() }
    }

    func testCallerCancellationStopsRecognitionAfterInFlightStrip() async throws {
        try await assertStopsReaderAfterCancellation { _, recognition in recognition.cancel() }
    }

    func testAbandonStopsBeforeLoadingTheNextPhoto() async {
        await assertStopsBeforeNextPhoto { flow, _ in await flow.abandon() }
    }

    func testCallerCancellationStopsBeforeLoadingTheNextPhoto() async {
        await assertStopsBeforeNextPhoto { _, recognition in recognition.cancel() }
    }

    private func assertStopsBeforeNextPhoto(
        _ cancel: (ReceiptFlow, Task<Void, Never>) async -> Void
    ) async {
        let recognizer = PausedRecognizer()
        let flow = ReceiptFlow(api: MockReceiptsAPI(), recognizer: recognizer)
        var loads: [Int] = []
        let recognition = Task {
            await flow.recognize(pageCount: 3) { index in
                loads.append(index)
                return try self.image()
            }
        }
        await recognizer.gate.waitUntilPaused()
        await cancel(flow, recognition)
        await recognizer.gate.resume()
        await recognition.value

        XCTAssertEqual(loads, [0])
        XCTAssertEqual(flow.step, .capture)
        XCTAssertEqual(flow.text, "")
        XCTAssertNil(flow.overlapReviewMessage)
        XCTAssertNil(flow.error)
        XCTAssertFalse(flow.isBusy)
    }

    func testIndexedLoaderReleasesFullResolutionPhotosBeforeLoadingTheNext() async {
        let recognizer = SequentialPhotoProbe()
        let flow = ReceiptFlow(api: MockReceiptsAPI(), recognizer: recognizer)
        await flow.recognize(pageCount: 3) { index in
            XCTAssertNil(recognizer.loadedPhoto, "The previous full-resolution image is still retained")
            recognizer.events.append("load \(index)")
            let page = try autoreleasepool { try self.image(width: 64 + index, height: 128) }
            recognizer.loadedPhoto = page
            return page
        }

        XCTAssertEqual(recognizer.events, ["load 0", "read 0", "load 1", "read 1", "load 2", "read 2"])
        XCTAssertNil(recognizer.loadedPhoto)
        XCTAssertEqual(flow.text, "Photo 0\nPhoto 1\nPhoto 2")
    }

    func testUncertainOverlapNoteAllowsOneParseAndConfirmationByTotal() async throws {
        var parsed = try JSONDecoder().decode(ReceiptParseResult.self, from: Data(sampleParseJSON.utf8))
        parsed.draft.lines.removeLast()
        let api = MockReceiptsAPI(parseResult: parsed)
        let recognizer = SequentialPhotoProbe()
        let flow = ReceiptFlow(api: api, recognizer: recognizer)

        await flow.recognize(pageCount: 2) { index in try self.image(width: 64 + index, height: 128) }
        XCTAssertEqual(flow.step, .edit)
        let message = try XCTUnwrap(flow.overlapReviewMessage)
        XCTAssertEqual(String(localized: message), "Some photos may overlap. Check the receipt lines before confirming.")
        XCTAssertNil(flow.error)

        await flow.send()
        XCTAssertEqual(flow.step, .review)
        XCTAssertNotNil(flow.overlapReviewMessage)
        XCTAssertEqual(flow.form.totalAdjustment, .remainder(amount: "4.49"))
        await flow.confirm()

        XCTAssertEqual(flow.step, .done)
        XCTAssertNil(flow.error)
        let calls = await api.calls
        XCTAssertEqual(calls, [.parse("Photo 0\nPhoto 1", .localOcr), .confirm("tx1")])
    }

    func testEstimatedOverlapNotePersistsThroughReview() async throws {
        let api = MockReceiptsAPI()
        let flow = ReceiptFlow(api: api, recognizer: OverlappingPagesRecognizer())
        let expected = "SHOP\nAPPLE 1.20\nBREAD 2.30\nMILK 3.40\nTOTAL 6.90"
        let note = "Photo overlap was estimated. Check the receipt lines before confirming."

        await flow.recognize(pageCount: 2) { index in try self.image(width: 64 + index, height: 128) }
        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text, expected)
        XCTAssertEqual(String(localized: try XCTUnwrap(flow.overlapReviewMessage)), note)
        XCTAssertNil(flow.error)

        await flow.send()
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(String(localized: try XCTUnwrap(flow.overlapReviewMessage)), note)
        let calls = await api.calls
        XCTAssertEqual(calls, [.parse(expected, .localOcr)])
    }

    func testUnresolvedPricesAndEstimatedOverlapSurviveConfirmation() async throws {
        let api = MockReceiptsAPI()
        let flow = ReceiptFlow(api: api, recognizer: OverlappingPagesRecognizer(includesUnresolvedPrice: true))
        let expected = "9,99 A\nSHOP\nAPPLE 1.20\nBREAD 2.30\nMILK 3.40\nTOTAL 6.90"
        let note = "Photo overlap was estimated. Some prices could not be matched. Check the receipt lines before confirming."

        await flow.recognize(pageCount: 2) { index in try self.image(width: 64 + index, height: 128) }
        XCTAssertEqual(flow.step, .edit)
        XCTAssertEqual(flow.text, expected)
        XCTAssertEqual(String(localized: try XCTUnwrap(flow.overlapReviewMessage)), note)

        await flow.send()
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(String(localized: try XCTUnwrap(flow.overlapReviewMessage)), note)

        await flow.confirm()
        XCTAssertEqual(flow.step, .done)
        XCTAssertEqual(String(localized: try XCTUnwrap(flow.overlapReviewMessage)), note)
        XCTAssertNil(flow.error)
        let calls = await api.calls
        XCTAssertEqual(calls, [.parse(expected, .localOcr), .confirm("tx1")])
    }

    func testStartingOverClearsTheOverlapNoteBeforeSinglePhotoRecognition() async throws {
        let flow = ReceiptFlow(api: MockReceiptsAPI(), recognizer: SequentialPhotoProbe())
        await flow.recognize(pageCount: 2) { index in try self.image(width: 64 + index, height: 128) }
        XCTAssertNotNil(flow.overlapReviewMessage)
        flow.startOver()
        XCTAssertNil(flow.overlapReviewMessage)

        await flow.recognize([try image(width: 64, height: 128)])
        XCTAssertEqual(flow.text, "Photo 0")
        XCTAssertNil(flow.overlapReviewMessage)
    }

    private func assertStopsReaderAfterCancellation(
        _ cancel: (ReceiptFlow, Task<Void, Never>) async -> Void
    ) async throws {
        let recognizer = PausedStripRecognizer()
        let flow = ReceiptFlow(api: MockReceiptsAPI(), recognizer: recognizer)
        let photo = try image(width: 128, height: 439)
        let recognition = Task { await flow.recognize([photo]) }
        await recognizer.gate.waitUntilPaused()
        await cancel(flow, recognition)
        await recognizer.gate.resume()
        await recognition.value

        let reads = await recognizer.readCount
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(flow.step, .capture)
        XCTAssertEqual(flow.text, "")
        XCTAssertNil(flow.error)
        XCTAssertFalse(flow.isBusy)
    }

    func testAbandonDuringConfirmKeepsTheSavedReceipt() async {
        let api = PausedConfirmAPI()
        let janitor = ReceiptDraftJanitor()
        let flow = ReceiptFlow(api: api, janitor: janitor)
        flow.useText("BIEDRONKA")
        await flow.send()

        let saving = Task { await flow.confirm() }
        await api.gate.waitUntilPaused()
        await flow.abandon()
        await api.gate.resume()
        await saving.value

        let calls = await api.mock.calls
        XCTAssertEqual(calls, [.parse("BIEDRONKA"), .confirm("tx1")])
        XCTAssertEqual(flow.confirmed?.summary.status, .confirmed)
        XCTAssertEqual(flow.confirmed?.summary.version, 2)
        XCTAssertNil(flow.parsed)
        XCTAssertNotEqual(flow.step, .done)
    }

    func testLateOCRDoesNotOverwritePastedText() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let recognizer = PausedRecognizer()
        let flow = ReceiptFlow(api: MockReceiptsAPI(), recognizer: recognizer)

        let recognizing = Task { await flow.recognize([image]) }
        await recognizer.gate.waitUntilPaused()
        flow.useText("Pasted receipt")
        await recognizer.gate.resume()
        await recognizing.value

        XCTAssertEqual(flow.text, "Pasted receipt")
        XCTAssertEqual(flow.step, .edit)
        XCTAssertFalse(flow.isBusy)
    }

    func testSendWaitsForCleanupThatProcessesNewDraftsAndDropsConflicts() async {
        let scope = ReceiptSessionScope.testScope()
        let janitor = ReceiptDraftJanitor()
        let firstAPI = MockReceiptsAPI()
        await firstAPI.holdNextDelete()
        await firstAPI.failDelete(.api(.offline))
        await janitor.enqueue(.init(id: "old", version: 1, scope: scope))
        let cleanup = Task { await janitor.drain(using: firstAPI, scope: scope, isScopeCurrent: { $0 == scope }) }
        while await firstAPI.calls.isEmpty { await Task.yield() }
        await janitor.enqueue(.init(id: "late", version: 2, scope: scope))

        let nextAPI = MockReceiptsAPI()
        await nextAPI.failDelete(.versionConflict)
        let flow = ReceiptFlow(api: nextAPI, janitor: janitor, scope: scope)
        flow.useText("BIEDRONKA")
        let sending = Task { await flow.send() }
        while !flow.isBusy && flow.step == .edit { await Task.yield() }

        await firstAPI.releaseDelete()
        await cleanup.value
        await sending.value

        let firstCalls = await firstAPI.calls
        let nextCalls = await nextAPI.calls
        let pending = await janitor.pendingCount
        XCTAssertEqual(firstCalls, [.delete("old", 1), .delete("late", 2)])
        XCTAssertEqual(nextCalls, [.delete("old", 1), .delete("late", 2), .parse("BIEDRONKA")])
        XCTAssertEqual(pending, 0)
    }

    func testInFlightReceiptOpsUseCapturedScopeAfterAccountSwitch() async {
        let origin = URL(string: "https://hestia.example")!
        let old = ReceiptSessionScope(origin: origin, actor: "old", ownerKey: "old-ledger", credential: fakeDeviceToken)
        let new = ReceiptSessionScope(origin: origin, actor: "new", ownerKey: "new-ledger", credential: nil)
        let session = ActiveReceiptScope(old)
        let isScopeCurrent: ReceiptScopeValidator = { session.scope == $0 }
        let janitor = ReceiptDraftJanitor()
        let api = MockReceiptsAPI()
        await api.holdNextParse()
        let scanning = ReceiptFlow(api: api, janitor: janitor, scope: old, isScopeCurrent: isScopeCurrent,
                                   isCleanupScopeCurrent: isScopeCurrent)
        scanning.useText("Old receipt")
        let parsing = Task { await scanning.send() }
        while await api.calls.isEmpty { await Task.yield() }

        session.scope = new
        await api.releaseParse()
        await parsing.value
        XCTAssertNil(scanning.parsed)
        XCTAssertEqual(scanning.step, .edit)
        let waitingForOldScope = await janitor.pendingCount
        XCTAssertEqual(waitingForOldScope, 1)
        let newFlow = ReceiptFlow(api: api, janitor: janitor, scope: new, isScopeCurrent: isScopeCurrent,
                                   isCleanupScopeCurrent: isScopeCurrent)
        await newFlow.abandon()
        let callsInNewScope = await api.calls
        XCTAssertEqual(callsInNewScope, [.parse("Old receipt")])

        session.scope = old
        await janitor.enqueue(.init(id: "second-old-draft", version: 1, scope: old))
        await api.holdNextDelete()
        let cleaning = Task { await janitor.drain(using: api, scope: old, isScopeCurrent: isScopeCurrent) }
        while await api.calls.count < 2 { await Task.yield() }
        session.scope = new
        await api.releaseDelete()
        await cleaning.value
        let callsAfterOldDelete = await api.calls
        XCTAssertEqual(callsAfterOldDelete, [.parse("Old receipt"), .delete(sampleReceiptID, 1)])
        let stillWaiting = await janitor.pendingCount
        XCTAssertEqual(stillWaiting, 1)
        let scopes = await api.scopes
        XCTAssertTrue(scopes.allSatisfy { $0 == old })

        session.scope = old
        let confirmAPI = PausedConfirmAPI()
        let reviewing = ReceiptFlow(api: confirmAPI, janitor: janitor, scope: old, isScopeCurrent: isScopeCurrent,
                                   isCleanupScopeCurrent: isScopeCurrent)
        reviewing.useText("Old receipt")
        await reviewing.send()
        let saving = Task { await reviewing.confirm() }
        await confirmAPI.gate.waitUntilPaused()
        session.scope = new
        await confirmAPI.gate.resume()
        await saving.value
        await reviewing.abandon()

        XCTAssertNil(reviewing.confirmed)
        XCTAssertNil(reviewing.parsed)
        XCTAssertNotEqual(reviewing.step, .done)
        let confirmCalls = await confirmAPI.mock.calls
        XCTAssertEqual(confirmCalls, [.delete("second-old-draft", 1), .parse("Old receipt"), .confirm("tx1")])
        let confirmScopes = await confirmAPI.mock.scopes
        XCTAssertTrue(confirmScopes.allSatisfy { $0 == old })
    }

    private func image(width: Int = 1, height: Int = 1) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try XCTUnwrap(context.makeImage())
    }
}

@MainActor
private final class ActiveReceiptScope {
    var scope: ReceiptSessionScope
    init(_ scope: ReceiptSessionScope) { self.scope = scope }
}

private actor OperationGate {
    private var operation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            operation = $0
            waiter?.resume()
            waiter = nil
        }
    }

    func waitUntilPaused() async {
        if operation == nil { await withCheckedContinuation { waiter = $0 } }
    }

    func resume() {
        operation?.resume()
        operation = nil
    }
}

private struct PausedConfirmAPI: ReceiptsAPI {
    let mock = MockReceiptsAPI()
    let gate = OperationGate()

    func parseReceiptText(_ text: String, source: ReceiptSourceKind, scope: ReceiptSessionScope?) async throws -> ReceiptParseResult {
        try await mock.parseReceiptText(text, source: source, scope: scope)
    }

    func confirmReceipt(_ request: ReceiptConfirmRequest, scope: ReceiptSessionScope?) async throws -> ReceiptDetail {
        var receipt = try await mock.confirmReceipt(request, scope: scope)
        await gate.pause()
        receipt.summary.status = .confirmed
        receipt.summary.version += 1
        return receipt
    }

    func deleteReceipt(id: String, expectedVersion: Int, scope: ReceiptSessionScope?) async throws {
        try await mock.deleteReceipt(id: id, expectedVersion: expectedVersion, scope: scope)
    }
}

private struct PausedRecognizer: ReceiptTextRecognizing {
    let gate = OperationGate()

    func recognize(_: CGImage) async throws -> [TextFragment] {
        await gate.pause()
        return [TextFragment(text: "Old photo", box: CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.02))]
    }
}

@MainActor
private final class SequentialPhotoProbe: ReceiptTextRecognizing {
    weak var loadedPhoto: CGImage?
    var events: [String] = []

    func recognize(_ image: CGImage) async throws -> [TextFragment] {
        let index = image.width - 64
        events.append("read \(index)")
        return [TextFragment(text: "Photo \(index)", box: CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.02))]
    }
}

private struct OverlappingPagesRecognizer: ReceiptTextRecognizing {
    var includesUnresolvedPrice = false

    func recognize(_ image: CGImage) async throws -> [TextFragment] {
        let shared = ["APPLE 1.20", "BREAD 2.30", "MILK 3.40"]
        let rows = image.width == 64 ? ["SHOP"] + shared : shared + ["TOTAL 6.90"]
        var fragments = rows.enumerated().map { index, row in
            TextFragment(text: row, box: CGRect(x: 0.1, y: 0.9 - CGFloat(index) / 10, width: 0.45, height: 0.03))
        }
        if includesUnresolvedPrice, image.width == 64 {
            fragments.append(TextFragment(text: "9,99 A", box: CGRect(x: 0.7, y: 0.97, width: 0.18, height: 0.02)))
        }
        return fragments
    }
}

private actor PausedStripRecognizer: ReceiptTextRecognizing {
    let gate = OperationGate()
    private(set) var readCount = 0

    func recognize(_ image: CGImage) async throws -> [TextFragment] {
        try await VisionReceiptRecognizer().recognize(image, using: read)
    }

    private func read(_: CGImage) async -> [TextFragment] {
        readCount += 1
        if readCount == 1 { await gate.pause() }
        // Return normally to verify the tiled recognizer itself stops at cancellation.
        return []
    }
}
