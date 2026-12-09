APP = AppleMTDeepLX
SCHEME = $(APP)
TEST_SCHEME = AppleMTDeepLXTests
TEST_ARCH ?= $(shell uname -m)
DERIVED = .build-derived
RESOLVED = $(APP).xcodeproj/project.xcworkspace/xcshareddata/swiftpm
XCODE_PROJECT = xcodebuild -project $(APP).xcodeproj -derivedDataPath $(DERIVED) -onlyUsePackageVersionsFromResolvedFile
XCODE_BUILD = $(XCODE_PROJECT) -scheme $(SCHEME)

.PHONY: all generate build test run release clean bump

all: generate build

## 生成 Xcode 工程（需要 xcodegen：brew install xcodegen）
generate:
	xcodegen generate
	mkdir -p $(RESOLVED)
	cp Package.resolved $(RESOLVED)/Package.resolved

## Debug 构建
build: generate
	$(XCODE_BUILD) -configuration Debug build

## API、语言策略和 LLMMT 回归（无须语言包或模型；可用 TEST_ARCH=x86_64）
test: generate
	$(XCODE_PROJECT) -scheme $(TEST_SCHEME) -configuration Debug -destination 'platform=macOS,arch=$(TEST_ARCH)' test

## Release 构建
release: generate
	$(XCODE_BUILD) -configuration Release build

## 构建并直接运行（必须在本机运行，Translation 不支持模拟器）
run: build
	open $(DERIVED)/Build/Products/Debug/$(APP).app

clean:
	rm -rf $(DERIVED) $(APP).xcodeproj

## 版本管理：推荐 ./bump（支持全部参数）；make bump 仅支持无 -- 前缀参数
##   ./bump [patch|minor|major|X.Y.Z] [--beta] [--dump] [--no-commit] [--no-tag] [--help]
bump:
	@bash scripts/bump.sh $(filter-out bump,$(MAKECMDGOALS))

# 兜底规则：吞掉 bump 透传的参数（如 minor / --beta），避免 make 报未知目标
%: ; @:
