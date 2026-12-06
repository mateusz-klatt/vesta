.PHONY: setup build test coverage uat e2e-receipts clean pull-spec

SIMULATOR ?= iPhone 17 Pro
# CI sets SIMULATOR_ID (from scripts/ci-simulator.sh) to a device it verified exists.
ifdef SIMULATOR_ID
DESTINATION = platform=iOS Simulator,id=$(SIMULATOR_ID)
else
DESTINATION = platform=iOS Simulator,name=$(SIMULATOR)
endif
XCB = xcodebuild -project Vesta.xcodeproj -scheme Vesta -destination '$(DESTINATION)' -skipPackagePluginValidation -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile

RESOLVED_PACKAGES = Vesta.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved

COVERAGE_RESULT_BUNDLE = build/test-results.xcresult
COVERAGE_REPORT = build/sonarqube-generic-coverage.xml

# hestia's emitted OpenAPI document (its repo checked out alongside this one).
HESTIA_SPEC ?= ../hestia/docs/api/openapi.json

setup:
	@command -v xcodegen >/dev/null 2>&1 || (echo "xcodegen not installed; run: brew install xcodegen" && exit 1)
	xcodegen generate
	mkdir -p $(dir $(RESOLVED_PACKAGES))
	cp ci_scripts/Package.resolved $(RESOLVED_PACKAGES)

build: setup
	$(XCB) build

test: setup
	$(XCB) test

coverage: setup
	rm -rf $(COVERAGE_RESULT_BUNDLE)
	mkdir -p build
	$(XCB) -resultBundlePath $(COVERAGE_RESULT_BUNDLE) -enableCodeCoverage YES test
	scripts/xccov-to-sonarqube-generic.sh $(COVERAGE_RESULT_BUNDLE) > $(COVERAGE_REPORT)

# Opt-in UAT flow against a LOCAL dev hestia (not part of `test` or CI).
# Needs UAT_DEVICE_UDID, UAT_CREDENTIALS_FILE and UAT_OUT_DIR; see docs/UAT.md.
uat: setup
	scripts/uat.sh

# Opt-in live receipts E2E against a LOCAL dev hestia (not part of `test` or CI).
# Needs E2E_DEVICE_UDID, E2E_CREDENTIALS_FILE and E2E_CA_CERT; see docs/UAT.md.
e2e-receipts: setup
	scripts/e2e-receipts.sh

# Re-pin the API contract from hestia and normalise it for swift-openapi-generator
# (pydantic emits Optional as anyOf-null, which the generator drops). The Swift
# types regenerate from this on the next build (it is a build plugin).
pull-spec:
	python3 scripts/normalize_openapi.py $(HESTIA_SPEC) Vesta/openapi.json
	@echo "Pinned + normalised $(HESTIA_SPEC) -> Vesta/openapi.json. Commit the diff."

clean:
	rm -rf build/ Vesta.xcodeproj/
