.PHONY: check lint swift-test check-comments apple-test

check: lint
	python3 -B -m unittest discover -s scripts -p 'test_*.py'
	docker run --rm --network none -v "$(CURDIR):/src:ro" swift:6.0-bookworm \
		bash -ec 'cp -R /src /tmp/repo; cd /tmp/repo; bash scripts/swift-test.sh'

lint:
	python3 scripts/lint_comments.py
	python3 scripts/check_app_sanity.py --parse
	python3 scripts/check_duplicate_types.py --check-xcstrings
	python3 scripts/validate_xcstrings.py

check-comments: lint
	python3 scripts/verify_swift_token_invariance.py

swift-test:
	bash scripts/swift-test.sh

# The iOS 18.5 simulator lacks libswiftWebKit.dylib at the path that builds for iOS 18.3 or earlier use:
# https://bugs.webkit.org/show_bug.cgi?id=293831. Drop the 18.4 test target once CI runs a newer simulator.
apple-test:
	xcodegen generate
	xcrun --sdk watchsimulator swiftc -swift-version 5 -parse-as-library -typecheck \
		-sdk "$$(xcrun --sdk watchsimulator --show-sdk-path)" -target "$$(uname -m)-apple-watchos10.0-simulator" \
		Packages/ReaderCore/Sources/ReaderCore/JSONDecoder+UTF8.swift \
		Packages/ReaderCore/Sources/ReaderCore/ReaderRemoteCommand.swift \
		Packages/ReaderCore/Sources/ReaderCore/WatchCompanionMessage.swift \
		Packages/ReaderCore/Sources/ReaderCore/WatchSnapshotArbiter.swift WatchApp/*.swift
	@set -e; device=$$(xcrun simctl list devices available -j | python3 -c \
		'import json,sys; print(next(d["udid"] for runtime,ds in json.load(sys.stdin)["devices"].items() if ".iOS-" in runtime for d in ds if d["name"].startswith("iPhone")))'); \
		xcodebuild test -project TextView.xcodeproj -scheme TextView -destination "platform=iOS Simulator,id=$$device" \
			IPHONEOS_DEPLOYMENT_TARGET=18.4
