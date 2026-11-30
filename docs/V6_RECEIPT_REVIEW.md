# V6 receipt review

## Scope and default

V6 adds a phone flow for receipts that need action. It is on in Debug and in Release. It pages through the results and groups rows by merchant. Unlinked imports can be confirmed individually with a bank candidate, a booked bank transaction found by searching, or without linking. Eligible merchant groups can bulk-confirm unlinked imports with `link: null`. When Hestia suggests a related confirmed receipt, the app can attach the import to that receipt as payment evidence.

The scan → parse → confirm flow retains its existing request format. Gmail import controls, receipt images, and editing imported receipt fields are out of scope.

V6 is **on in every build**, including Release and TestFlight. `AppConfig.receiptReviewEnabled` and `AppConfig.receiptReviewEnabledForBuild` are `true`. There is no Settings toggle. The launch argument `-vesta.receiptReview` is ignored. The entry point is on Home.

## Gates and transport

Device exchange and opening the feature are separate checks.

Exchange may run when the build flag is on and current capabilities contain `budget.receipts.add`, `budget.receipts.view` and `budget.receipts.edit` on an own or delegated receipt scope. Hestia requires add on every confirmation and includes it as a dependency of edit. That eligibility does not open receipt review and does not send a review request.

Opening the feature and sending list, detail, or review-confirm requests also require a current exchanged device token for this session, origin, and ledger. The token needs a non-empty owner and owner key, a known device scope, and those same permissions in `issued_permissions`.

A 403 refreshes capabilities and may rotate only the denied token. That upgrade is offered only when the same bearer is still active and the denied token's own ledger grants a device scope that is not already in that token's ceiling. A pending rotation stays on the normal exchange path. Grants from another ledger do not count and do not make this token eligible for an upgrade. Choosing a candidate additionally requires `budget.receipts.match` both for that budget and on the issued token. Without match, candidates and selection are cleared and only `link: null` can be sent.

List, detail, and review-confirm requests authenticate with the exchanged device bearer. The list negotiates `X-Hestia-Contract-Version: 0.65.0` with `statuses`. If the first page returns HTTP 400 with `budget_receipt_contract_version_invalid`, the store retries once at `0.60.0` with `status: imported`.

Detail, candidate confirmation, and unlinked confirmation request `0.70.0` for FX support. HTTP 400 with `budget_receipt_contract_version_invalid` downgrades detail and ordinary confirmation to `0.60.0`. A selected FX token requires `0.70.0`, so that choice must be refreshed after a downgrade. The list and FX negotiations are independent and persist until the store is cleared. The add-receipt scan path leaves the header unset for compatibility with older Hestia servers.

The manual picker requires Hestia 0.71.0 or newer and `budget.receipts.match` for the ledger and on the issued token. It looks for the top-level `receipt_device_transaction_search: true` advertisement from the public `GET /api/auth/features` probe. If the field is absent or false, the picker stays hidden and sends no search or manual confirmation requests. The `receipt_transaction_search` flag on budget connections describes browser-owner search.

The public features probe requests `X-Hestia-Contract-Version: 0.76.0` first. Hestia #363 (`472decf`) retains the existing advertisements. Older servers omit both receipt flags when a probe requests a contract they do not support. If both flags are omitted and native device exchange is advertised, Vesta tries `0.74.0` and then `0.71.0` under the same condition. An explicit `false` is an advertisement and stops the fallback.

The generated client sends `POST /api/budget/receipts/device-token/transaction-search` at `0.76.0` only when `receipt_device_transaction_search: true` was returned at that version and the existing picker permission checks pass. An older installation with the same flag uses `0.71.0` search without `sort` or `include_linked`. When a new probe detects a rollback, Vesta discards the `0.76.0` results and cursors before refreshing permissions. Manual confirmation uses `POST /api/budget/receipts/confirm` at `0.71.0` with `link.transaction_id` regardless of the search version. Both operations use the exchanged device bearer. The browser search route never receives that bearer.

Evidence attachment uses Hestia 0.74.0 from PR #359, merged at `50a7f69`. Evidence requires `receipt_device_evidence: true` and an owner-scoped review token with `budget.receipts.match` and `budget.receipts.edit` in both current grants and `issued_permissions`. Missing or false evidence advertisements leave ordinary review and picker discovery available under their existing gates.

With evidence enabled, the generated client sends `GET /api/budget/receipts/detail` at `0.74.0` so Hestia can return `evidence_target`. The generated `POST /api/budget/receipts/attach-evidence` operation sends the same version with `receipt_id`, `expected_version`, `target_receipt_id`, and `target_expected_version`. Hestia returns `ok` and the updated `receipt`. An unsupported evidence contract falls back to ordinary detail negotiation for that review session. A rate-limited preview falls back for the current open and can be retried on a later open.

Turning off V6, losing access to receipt review, changing account or origin, or signing out clears cached receipt and detail data and terminates the store. Withdrawing a picker or evidence advertisement disables that action as soon as the probe returns. A picker or evidence operation error can be shown while the device session is still valid. Session-bound APIs revalidate after every awaited operation, so late responses and late denials cannot republish into a newer session.

## Review rules

- The default list request sends `statuses: [imported, needs_review, draft]` and omits `status`. Both list versions send `evidence: exclude` and `limit: 200`, then follow distinct cursors with the filter that issued them.
- Drafts and needs-review receipts show status badges and open read-only with a hint to finish them on the web.
- Merchant groups use a non-empty `chain_key`, a valid NIP, or a normalized case-insensitive raw shop name, in that order. Display prefers a nonblank canonical issuer name when available. Known groups can bulk-confirm unlinked imports. When only part of a group is eligible, the button reads “Confirm imported without linking”.
- Exactly one candidate with `match_strength` `id`, `nip`, or `distinctive` is preselected when receipt metadata is recognized. FX candidates can also be preselected with `strong`. A medium, weak or unknown strength, an unrecognized FX source, or multiple candidates require a choice before confirming. Saving always requires a tap. A candidate with conflicting FX data cannot be linked.
- An FX candidate shows the receipt amount and booked bank amount with their currency codes. Where Hestia supplies an NBP quote, Vesta shows the published rate and its publication date. A quoted `medium` match requires explicit selection.
- A row with linked transaction metadata shows its booking date and amount with a bank indicator. Linked receipts open read-only and can carry the list transaction into detail. Receipts with an unknown status have no confirm action.
- A single confirm uses the chosen signed candidate link, the picker result's receipt-scoped `link.transaction_id`, or explicit `link: null`. The review flow only submits unlinked imports. If a receipt was confirmed since listing, it is removed from the pending list without another write.
- FX confirmation sends the same signed `link.candidate_token` format. A stale-source conflict prompts the user to reload candidates and choose again. On success, the review list displays the server-confirmed `receipt.fx_link` breakdown. Saved detail also shows the breakdown when the device retains match access.
- “Find another transaction…” opens a search of stored booked outflows for eligible purchase receipts. Search starts after a short delay as the user enters an amount or text. Empty input clears the results. Pages follow the server's order, and a response for an old query or receipt is discarded. A result in a different currency cannot be selected. Search failures display a localized receipt error message.
- At 0.76.0, the picker defaults to closest date and offers closest amount. Hestia compares absolute differences, uses the other difference to break ties, then sorts by row ID. Rows show the signed `date_delta_days` relative to the receipt date or the search end date when the receipt is undated. Changing the sort or the “Show linked” toggle starts a fresh search without a cursor.
- “Show linked” starts off. It includes receipt links, receipt group reservations and transfer legs when enabled. Occupied rows are informational, including rows with an unrecognized link kind. The evidence action that Hestia may advertise on a linked row is separate from picker confirmation. Vesta continues to offer evidence attachment through the receipt detail suggestion.
- Tapping a result confirms the receipt with its current `expected_version`. The review list shows the linked transaction in the saved outcome. If the server reports that the transaction is already linked, the user can choose a different result.
- When an import has an evidence target and no ordinary candidate, the suggestion shows the confirmed receipt's date and merchant from `evidence_target`. Hestia may redact `raw_shop_name` as `[usunięto]`. Vesta shows a date-based receipt label in that case. Vesta reads that receipt's total through the existing device detail route and includes it when the version still matches. The evidence contract exposes receipt metadata. Transaction booking date, bank counterparty and booked amount are unavailable to this flow.
- “Attach as evidence” opens a confirmation prompt. Once confirmed, Vesta sends one write using the source and target versions from the suggestion. It shows the attachment outcome and refreshes the review list. HTTP 400, 403, 404 and 409 show review-specific messages for invalid requests, permission denials, missing receipts and stale or already-attached receipts. After a 409, Vesta reloads the selected receipt through ordinary detail negotiation so Save uses the current version. Retrying the attachment requires a fresh suggestion.
- Bulk confirm fetches each receipt's current detail and checks that its version still matches the listed summary. Changed receipts report a conflict. Every confirm uses that receipt's own `version` as `expected_version` and always sends `link: null`.
- Confirmation preserves existing shop, NIP and lines by omitting those fields. An imported invoice with no stored lines gets one summary line for the invoice total.
- Non-auth failures do not stop the rest of a merchant batch. Outcomes remain visible per receipt with codes such as `budget_receipt_conflict` and `already_submitted`. Confirmed and already-submitted rows leave the pending list; failed rows remain.
- `gateway_status`, `payee_host`, and `has_document` remain optional. They are rendered only when supplied; a false `has_document` plus `payee_host` produces the download hint. No default `has_document: true` is inferred for display.

## OpenAPI pin

`Vesta/openapi.json` remains a hand-pinned subset with `info.version: 0.9.0`. Do not run `make pull-spec`.

V6 appends these operations verbatim from hestia **0.55.0, commit `1b269c8`**:

- `POST /api/budget/receipts/list`
- `GET /api/budget/receipts/detail`

It also appends the verbatim `BudgetReceiptListRequest`, `BudgetReceiptListResult`, `BudgetReceiptSummary`, `BudgetReceiptDetailResult`, and `BudgetReceiptPaymentEvidence` schemas. The shared `BudgetReceiptCandidate`, `BudgetReceiptDetail`, and `BudgetReceiptLine` schemas are replaced with their deployed `1b269c8` versions. This adds required candidate strength/dates, imported status and email/attachment source values, optional imported-payment metadata, and strict required-null line fields. Existing draft/confirmed/needs-review and live_text/local_ocr/cloud_ai values remain valid.

The confirm operation keeps its path and operation ID. `BudgetReceiptConfirmRequest` now matches `1b269c8`, which supports omitting unchanged metadata and lines. `ExplicitNullsMiddleware` still fills the legacy scan flow's exact key set and adds explicit nulls for review's required `link` and `receipt_time` fields.

The generator drops nullable `anyOf` properties. Wire overrides preserve them. Shared scan/review response types accept omitted legacy keys and default a missing candidate strength to `none`. Both legacy contract targets retain their own unchanged specs.

The receipt schema additions from Hestia 0.60.0 at `ca152ff` include ID-match candidates, linked transaction and group metadata, and required nullable confirm-line fields. Both existing confirm transports already supply these fields.

The additions from Hestia 0.65.0 at `335711a` are `BudgetReceiptListRequest.statuses` and the optional `display_shop_name` field on receipt summary and detail.

The manual picker reuses the transaction-search schemas and confirm link's `transaction_id` field from Hestia 0.69.0 at `0e4f925`. The deployed 0.71.0 spec at `6871ce3` supplies the device search operation, the feature probe's contract header parameter, and `receipt_device_transaction_search`. The probe uses the generated `AuthFeatures` type and reads the required nullable `qr_origin` separately because the generator omits it.

From Hestia's deployed 0.72.0 spec at `4c48100`, Vesta pins the 0.70.0 FX additions for `BudgetReceiptCandidate.fx`, `BudgetReceiptDetail.fx_link`, and their schema dependencies. The pre-existing signed candidate link request works for FX. The wire decoder maps unknown FX sources, candidate rules and strengths to `unknown`. The review filters out non-FX candidates with a `match_rule`, including round-ups that Hestia can supply at this header version.

Vesta pins the evidence operations and relevant schemas verbatim from Hestia 0.74.0 at `50a7f69`. The generated feature probe reads `receipt_device_evidence`, the receipt detail carries `evidence_target`, and the generated attachment operation returns `BudgetReceiptConfirmResult`. Receipt wire overrides preserve nullable properties from the verbatim schemas.

Hestia 0.76.0 at `472decf` supplies the transaction-search paths, request, item and linked-row schemas. The item wire override preserves optional date deltas and nullable link metadata. Unknown link kinds remain visible as occupied rows.

## UAT checklist

- [ ] In a Release build, with no launch argument, use an exchanged token with view/edit. Home shows receipt review. Verify that all list pages load and that drafts and needs-review receipts open read-only.
- [ ] Verify a single `id`, `nip`, or `distinctive` candidate is preselected. Verify zero, two, and single weak or medium candidates produce no selection.
- [ ] Open a EUR or USD receipt with an NBP quote. Check that the receipt and booked PLN amounts, published rate and publication date are visible. Choose the `medium` candidate and save. Verify a double tap sends one request and the saved outcome displays the confirmed FX link.
- [ ] Return `budget_receipt_stale_source` on FX confirmation and verify the receipt stays open. Reload and select a fresh candidate before saving again.
- [ ] On Hestia 0.69.0, return `budget_receipt_contract_version_invalid` for detail or confirm at `0.70.0`. Verify ordinary review continues at `0.60.0` and remembers that version through refreshes.
- [ ] Open a linked row and verify the booking date and amount appear on the list and in its read-only detail.
- [ ] Confirm one receipt with a chosen candidate; confirm another with “Don’t link”. Inspect the server ledger and links.
- [ ] On Hestia 0.69.0, verify the picker is hidden and review sends no transaction search requests. Repeat with a missing or false native advertisement on a newer contract.
- [ ] With device search advertised from 0.71.0, search by amount and text, scroll through server-ordered pages, and pick a transaction. Verify search uses the device route, the confirmation sends its receipt-scoped ID, and the saved outcome shows the link.
- [ ] On Hestia 0.74.0, verify that search still uses `0.71.0` and shows the previous picker controls. On `472decf`, verify the picker sends `0.76.0` and defaults to closest date. Switch to closest amount and verify order across pages. Check date deltas before, on and after the reference date.
- [ ] Toggle “Show linked” on and off after loading results. Verify each change starts at the first page. With the toggle on, check that occupied rows are labeled and cannot be selected, including rows with an evidence offer. Turn it off and verify only available rows remain.
- [ ] Return HTTP 429 from device search and verify the picker shows the localized rate-limit message.
- [ ] Cancel a search in flight, change its query, and switch receipts during a held response. Verify old results never appear. Verify a double tap sends a single confirm and a currency mismatch or an already-linked transaction leaves the receipt unconfirmed.
- [ ] Remove match from either capabilities or the issued token. Verify candidates disappear and only no-link confirmation is possible.
- [ ] Omit `receipt_device_evidence`, set it false, or remove either owner grant from the live grants or issued permissions. Verify evidence stays hidden and sends no evidence requests. Verify ordinary FX and picker flows under their existing gates.
- [ ] With evidence advertised and the owner grants present, open an eligible import, verify the target receipt details, and cancel the prompt. Open it again and confirm. Verify a double tap sends one attach request with both versions and the pending list refreshes.
- [ ] Change the target or attach the source elsewhere before confirming. Verify the localized stale message appears and any new suggestion uses refreshed versions.
- [ ] Bulk-confirm a merchant. Verify requests are sequential, every receipt uses its own current version, and no bank link is applied.
- [ ] Mix success, `budget_receipt_conflict`, and `already_submitted` in one batch. Verify all items are attempted, each outcome is shown, and only failures remain pending.
- [ ] Verify present `gateway_status`/`payee_host`/`has_document` hints, including the no-document download hint, and their absence on older payloads.
- [ ] Return 401 and 403, revoke/rotate the token, and switch account/origin during a held response. Verify the sheet clears and late data does not return.
- [ ] Exercise V1 scan/parse/confirm and V4 rotation/recovery; verify the journal is unchanged and the existing flow still works.
- [ ] Build Release and verify receipt review is available for an eligible token without a launch argument.

## Open questions / hestia gaps

- Imported receipts need a valid date, total and currency. V6 reports `incomplete_receipt` when these are missing or when an import other than an invoice has no lines. Hestia validates totals against stored lines at confirmation.
- Hestia has no bulk endpoint, so the phone intentionally performs detail/confirm pairs sequentially. An access denial tears down the session and prevents further sends rather than continuing under invalid authorization.
- Receipt images remain outside this review flow.
