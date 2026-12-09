.PHONY: help build test app icon

# Command Line Tools ships the swift-testing macro plugin outside the default search path.
TESTING_PLUGIN_DIR := /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
TEST_FLAGS := $(if $(wildcard $(TESTING_PLUGIN_DIR)),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGIN_DIR))

help: ## ターゲット一覧
	@grep -E '^[a-z]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-8s %s\n", $$1, $$2}'

build: ## swift build（デバッグ）
	swift build

test: ## テストを実行する
	swift test $(TEST_FLAGS)

app: ## dist/MeetRecorder.app を作る
	./scripts/build_app.sh

icon: ## scripts/make_icon.swift から Resources/AppIcon.icns を作り直す
	./scripts/make_icon.sh
