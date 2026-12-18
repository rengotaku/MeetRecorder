.PHONY: help build test ci app icon signing-cert

# Command Line Tools ships the swift-testing macro plugin outside the default search path.
TESTING_PLUGIN_DIR := /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
TEST_FLAGS := $(if $(wildcard $(TESTING_PLUGIN_DIR)),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGIN_DIR))

help: ## ターゲット一覧
	@grep -E '^[a-z]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-8s %s\n", $$1, $$2}'

build: ## swift build（デバッグ）
	swift build

test: ## テストを実行する
	swift test $(TEST_FLAGS)

ci: build test ## CI で走らせる検証（build と test）。PR の前にも実行する

app: ## dist/MeetRecorder.app を作る
	./scripts/build_app.sh

icon: ## scripts/make_icon.swift から Resources/AppIcon.icns を作り直す
	./scripts/make_icon.sh

signing-cert: ## 署名用の自己署名証明書を作る（ビルドし直しても画面収録の許可が外れなくなる）
	./scripts/make_signing_cert.sh
