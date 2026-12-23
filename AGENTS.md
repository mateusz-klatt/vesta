# AGENTS.md — Vesta

If `AGENTS.local.md` exists in the repository root, read it before anything else.

## Stack & Project Layout

- **Stack:** Swift 6 (`SWIFT_VERSION: "6.0"`, strict concurrency), SwiftUI, iOS 26 (`project.yml`), `swift-openapi-generator` (build-tool plugin), and `XcodeGen` (`project.yml` -> gitignored `Vesta.xcodeproj`).
- **API generation:** `Vesta/openapi.json` and `Vesta/openapi-generator-config.yaml` generate Swift types and client code into `**/GeneratedSources/` (gitignored, never committed) at build time (`Vesta/Models/Generated/**` is only a Sonar exclusion).
- **Coverage scope:** Keep business logic out of `Vesta/Views/**` and `Vesta/VestaApp.swift` (excluded in `sonar-project.properties`) and unit-test it in `VestaTests`.

## Build & Test Gate

- `make test` must be green (`make setup` + `xcodebuild test` across `VestaTests`, `Legacy110ContractTests`, and `LegacyReceipts090ContractTests`). Use `make coverage` for coverage reports via `scripts/xccov-to-sonarqube-generic.sh`.
- Run **one `xcodebuild` at a time** (never parallel invocations) and shut down only the simulator UDID your task booted (`xcrun simctl shutdown <udid>`), because the host is shared.
- Simulator errors listing only placeholder destinations (`Unable to find a device...`) mean no eligible device was found (not necessarily a missing runtime) rather than a code defect; CI provisions an eligible device via `scripts/ci-simulator.sh`.

## Git, Worktrees & PR Discipline

- **`master` is PR-only** (protected by ruleset). By agent policy, always squash-merge and do not enable auto-merge (even though GitHub allows merge/squash/rebase and auto-merge). Work in separate git worktrees/branches (one PR per topic) and remove worktrees and branches only after confirming `gh pr view <N> --json state` is `MERGED`.
- **Handover:** Another agent or model family must be able to continue from GitHub alone. Push unfinished work, with a draft PR or an issue that says what it is for, what is done and what is left. Keep the list in the issue "Handover: open branches and what is left" (#141) current. Delete a branch or stash only when its work is merged or was done another way, and name what replaced it. Local notes, patches and agent memory are not a handover.
- **File modes:** Verify tracked and changed files have mode `100644` (only executable scripts under `scripts/` and `ci_scripts/` use `100755`), never `0600`.
- **Merge gates:**
  - Required CI checks: `build-test` and `SonarCloud scan` (`.github/workflows/ci.yml`). The scan takes its coverage from `build-test`, so the tests run once.
  - Quality Gate: SonarCloud Quality Gate passing (`0` new issues).
  - Cross-family review: an `APPROVE` verdict from a reviewer whose model family differs from the implementer's.
- **Merge command:** Squash merge pinned to the reviewed head SHA: `gh pr merge <N> --squash --match-head-commit <sha>`.
- **Commit trailers & PR footers:** Follow recent `git log` and merged PR conventions: end commit messages with `Co-Authored-By:` (and `Claude-Session:` when applicable), and end PR bodies (concise summary, hestia contract dependencies, verification) with the session generator footer when created from a session.

## Hestia API Contract & Pinning

- `Vesta/openapi.json` is a **hand-pinned subset** (`VestaContractTests/Legacy110` and `VestaContractTests/LegacyReceipts090` guard legacy server compatibility): only **new** entries are copied **verbatim** from the **deployed** hestia OpenAPI spec, while existing entries stay untouched (additions only).
- Keep `info.version` at `"0.9.0"`. **Never run `make pull-spec`** (it overwrites the curated subset from a sibling checkout).
- Format `Vesta/openapi.json` with Python's `json.dumps(doc, indent=2, separators=(',', ': '), ensure_ascii=True) + '\n'`.
- **Never pin undeployed shapes:** use a hand-written client seam while server changes are undeployed, then re-pin verbatim only after deployment and explicit instruction.
- **Explicit authorization:** A server deployment alone does not authorize a pin update; pin updates and `X-Hestia-Contract-Version` bumps happen **only on explicit instruction**.
- **Negotiation & fallback:** Probe `GET /api/auth/features` and `GET /api/me/capabilities`, send `X-Hestia-Contract-Version` per endpoint (`Vesta/Services/BearerAuthMiddleware.swift`, leaving legacy receipt scan unversioned), and fall back cleanly on unsupported contracts without reusing newer cursors.
- **Strict additive client:** Tolerate omitted optional fields, preserve nullable `anyOf` properties dropped by the generator using `typeOverrides` (`*Wire` wrappers in `Vesta/openapi-generator-config.yaml`) and `Vesta/Services/ExplicitNullsMiddleware.swift`, and never assume unnegotiated fields exist.

## Concurrency, Decoding & UI Invariants

- **Lenient enums:** Unknown future server enum values must decode to `.unknown` (or degrade safely) rather than failing decoding — see `testUnknownFutureEnumValuesDegradeInsteadOfFailing` in `VestaTests/ReceiptContract060Tests.swift`.
- **Async race guard:** Capture the session/access/feature generation (and relevant revision/scope) **before the first `await`**, and recheck it after every suspension point (`Vesta/Models/AppState.swift`, `Vesta/Receipts/ReceiptFlow.swift`, `Vesta/Receipts/ReceiptReviewStore.swift`) so stale responses or deferred cleanups cannot overwrite newer state.
- **Double-tap guard:** Gate async submit/confirm/attach actions (e.g. `isBusy` / reservation guards) so a double tap sends once. Test interleavings with held continuations and bounded waits, not unbounded `Task.yield` loops.

## Localization (i18n)

- Maintain `Vesta/Localizable.xcstrings` and `Vesta/InfoPlist.xcstrings` across **all 45 locales** in `SettingsView.languages` (`Vesta/Views/SettingsView.swift`) and `CFBundleLocalizations` (`project.yml`), verified by `CatalogCompletenessTests` and `PrivacyLocalizationTests` (`VestaTests/InfraTests.swift`).
- Keep existing key order, append new keys formatted with `json.dumps(doc, indent=2, ensure_ascii=False, separators=(',', ': ')) + '\n'`, and keep every translation `translated` and non-empty, with placeholders matching the corresponding English branch or `other` (locale plural branch sets may differ).
- **`sr-Latn`** must use Latin script (never Cyrillic).
- **Polish (`pl`)** copy must read naturally and idiomatically.

## Privacy, Test Data & Secrets

- **Synthetic test data only:** Never include real personal/household data, tokens, pairing codes, passwords, or real hostnames in code, tests, logs, or PR text. Use `https://hestia.example` (or `hestia.example`) as the placeholder origin.
- **No secrets anywhere:** Never commit or log credentials, pairing codes, or tokens. Keep `PRIVACY.md` accurate to on-device Vision OCR, PAN redaction, and device-only Keychain storage.

## Releases

- Xcode Cloud builds `master` and distributes to TestFlight (`ci_scripts/ci_post_clone.sh` runs `xcodegen generate`, injects `$CI_BUILD_NUMBER`, and installs `ci_scripts/Package.resolved`).
- `MARKETING_VERSION` (`project.yml`) is set manually and may be bumped before UAT (e.g. `2.0.0`) so TestFlight supplies the build under test; the git version tag (`vX.Y.Z`) and GitHub Release wait until all applicable release gates in `docs/RELEASE_2.0.0.md` pass (such as CI/coverage, compatibility/rollback checks, and owner/delegate UAT).
