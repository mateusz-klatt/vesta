# Vesta

A native **SwiftUI** iOS client for [**hestia**](https://github.com/mateusz-klatt/hestia) — control your Keemple smart‑home from your phone, instead of a browser tab. Vesta talks to **your own** hestia server (you enter its URL), with a strongly‑typed API layer generated directly from hestia's OpenAPI contract.

> Status: 2.2.x goes to TestFlight; the first App Store release is tracked in [docs/RELEASE_2.1.md](docs/RELEASE_2.1.md). App Store name **Vesta** (`ie.klatt.vesta`) is reserved.

| Rooms | Polski | العربية (RTL) | Connect |
| --- | --- | --- | --- |
| ![Rooms](docs/screenshots/rooms.png) | ![Polish](docs/screenshots/rooms-pl.png) | ![Arabic, right‑to‑left](docs/screenshots/rooms-ar.png) | ![Connect to your own server](docs/screenshots/connect.png) |

<sub>One‑tap room‑grouped control — lights (incl. multi‑gang), blinds, thermostats and A/C — with live updates over SSE, **45 languages** with full right‑to‑left layout, and bring‑your‑own‑server onboarding (no hard‑coded host).</sub>

## Why a separate app

hestia already ships a web dashboard, but a browser tab is a poor home‑control surface: no app icon, no Face ID gate, no widgets, no offline shell. Vesta is a small, fast, native SwiftUI app whose only job is to be a great phone client for a hestia server.

Like [Snapper iOS](https://github.com/mateusz-klatt/snapper-ios), **every user points Vesta at their own backend** — there is no hard‑coded server. Enter `https://hestia.example` (or a LAN address at home) on first launch; the URL is validated, persisted, and can be changed any time.

## Architecture

| Layer | Choice |
|-------|--------|
| UI | SwiftUI, Swift 6 (strict concurrency), iOS 26 |
| Project | [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`project.yml` → `Vesta.xcodeproj`) |
| Backend URL | user‑entered, validated + persisted (`Config/BackendURLStore`) |
| API types | **generated** from `Vesta/openapi.json` by [apple/swift-openapi-generator](https://github.com/apple/swift-openapi-generator) at build time |
| Transport | `OpenAPIURLSession` (REST) + `URLSession.bytes` (the `/api/events` SSE stream) |

### Typed API pipeline

```
hestia (aiohttp + pydantic v2)  ──emit──▶  openapi.json  ──pin──▶  Vesta/openapi.json
                                                                        │
                                          swift-openapi-generator (build plugin)
                                                                        ▼
                                              Components.Schemas.* + Client  (generated, never committed)
```

`Vesta/openapi.json` is a **hand‑pinned subset** of hestia's OpenAPI spec: only **new** entries are copied verbatim from the deployed spec while existing entries stay untouched (additions only). Swift types regenerate and validate against that local pin on the next build, not directly against the deployed server. Do not use `make pull-spec` for the hand‑pinned subset (`pull-spec` overwrites the file from a sibling checkout).

> hestia's `/api/events` is a Server‑Sent‑Events stream. OpenAPI has no streaming model, so the spec documents only the per‑event payload union (`HestiaEvent`); the stream itself is consumed with `URLSession.bytes` and decoded against the generated type.

## Build

```sh
brew install xcodegen      # one-time
make setup                 # generate project and install committed package pins
make build                 # xcodebuild (simulator)
open Vesta.xcodeproj       # or work in Xcode
```

Use Xcode 26 or newer (Swift 6.2 is required by the pinned Swift Collections).
The first build downloads the pinned packages and runs the generator plugin.
`make setup` copies `ci_scripts/Package.resolved` into the generated workspace;
`make build`, `make test`, and `make coverage` forbid automatic package resolution
and require those committed versions. GitHub CI uses these same Make targets;
Xcode Cloud also installs this pin file before its managed build.

For a deliberate dependency refresh, generate the project, update packages in
Xcode, then copy
`Vesta.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` back to
`ci_scripts/Package.resolved` before running a Make target (setup restores the
committed pins). Review the versions and revisions and commit the pin file.
Changes to package declarations in `project.yml` require regenerating the lockfile,
including its origin hash. Validate updates with `make test` and `make coverage`
on macOS; the GitHub build/test and SonarCloud workflows perform these checks.

## Licensing

Vesta is **Apache‑2.0** (see `LICENSE` / `NOTICE`). It is an independent network client of hestia and contains none of hestia's source, so hestia's AGPL‑3.0 does not reach it. Apache‑2.0 (over GPL/AGPL) also keeps App Store distribution clean and adds an explicit patent grant.

## Related

- [hestia](https://github.com/mateusz-klatt/hestia) — the server this app controls (Python, AGPL‑3.0)
- [snapper-ios](https://github.com/mateusz-klatt/snapper-ios) — sibling native SwiftUI client (trading), the production reference for this app's shape
