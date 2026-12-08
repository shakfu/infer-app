BUILD_DIR := build
# Combined ggml-stack: one Ggml.xcframework shipping libggml*.dylib +
# thin LlamaCpp / Whisper / StableDiffusion frameworks layered on top.
# Replaces the prior separate llama.xcframework + whisper.xcframework
# from upstream releases (parked under thirdparty/_old/ for reference).
# Fetched together from one GitHub release; bump $(STACK_VERSION) and
# rerun `make fetch-stack` to upgrade.
STACK_VERSION := 1.0.0
GGML_XCFRAMEWORK := thirdparty/Ggml.xcframework
GGML_FRAMEWORK := $(GGML_XCFRAMEWORK)/macos-arm64/Ggml.framework
LLAMACPP_XCFRAMEWORK := thirdparty/LlamaCpp.xcframework
LLAMACPP_FRAMEWORK := $(LLAMACPP_XCFRAMEWORK)/macos-arm64/LlamaCpp.framework
WHISPER_XCFRAMEWORK := thirdparty/Whisper.xcframework
WHISPER_FRAMEWORK := $(WHISPER_XCFRAMEWORK)/macos-arm64/Whisper.framework
SD_XCFRAMEWORK := thirdparty/StableDiffusion.xcframework
SD_FRAMEWORK := $(SD_XCFRAMEWORK)/macos-arm64/StableDiffusion.framework
WEBASSETS_DIR := thirdparty/webassets
WEBASSETS_MARKER := $(WEBASSETS_DIR)/katex/katex.min.js
SQLITEVEC_DIR := thirdparty/SQLiteVec
SQLITEVEC_MARKER := $(SQLITEVEC_DIR)/Package.swift
SQLITEVEC_TAG := 0.0.16
TSQMD_DIR := thirdparty/tree-sitter-qmd
TSQMD_MARKER := $(TSQMD_DIR)/Package.swift
TSQMD_COMMIT := c925e444df03c1f7b7b4cccb5f0a2e72fc130885
TSPY_DIR := thirdparty/tree-sitter-python
TSPY_MARKER := $(TSPY_DIR)/Package.swift
TSPY_TAG := v0.25.0
INFER_DIR := projects/infer
INFER_BUILD_DIR := $(BUILD_DIR)/infer-xcode

# Xcode build configuration. Override via `make build INFER_CONFIG=Release`
# or use the dedicated *-release convenience targets below. Debug is the
# default because it's what active development wants; Release is for
# distribution-shaped local builds (optimized, stripped).
INFER_CONFIG := Debug

# Bundles are grouped by config: `build/Debug/Infer.app` vs
# `build/Release/Infer.app`. Same .app filename in both so Finder /
# Spotlight / Dock behave identically for either; switching configs
# doesn't force the other's bundle to be rebuilt.
INFER_APP_BUNDLE := $(BUILD_DIR)/$(INFER_CONFIG)/Infer.app

INFER_XCODE_FLAGS := -workspace $(INFER_DIR) -scheme Infer \
	-destination 'platform=macOS,arch=arm64' \
	-configuration $(INFER_CONFIG) \
	-derivedDataPath $(CURDIR)/$(INFER_BUILD_DIR) \
	-skipMacroValidation \
	-skipPackagePluginValidation
INFER_PRODUCT_DIR := $(INFER_BUILD_DIR)/Build/Products/$(INFER_CONFIG)
INFER_BIN := $(INFER_PRODUCT_DIR)/Infer

.PHONY: all build bundle run clean clean-infer clean-mlx-cache clean-stack reset test
.PHONY: fetch-stack build-stack fetch-webassets fetch-sqlitevec fetch-tree-sitter-qmd fetch-tree-sitter-python fetch-python generate-icon
.PHONY: build-release bundle-release run-release release dmg
.PHONY: plugins-gen plugins-gen-check

all: build

clean:
	@rm -rf $(BUILD_DIR)

# Remove only the xcodebuild derived-data for the Infer scheme. Faster
# than `clean` when you want a fresh build without also blowing away the
# bundled .app.
clean-infer:
	@rm -rf $(INFER_BUILD_DIR)

# Return the project to fresh-clone state (plus any code changes).
# Wipes `build/` and every fetched artifact under `thirdparty/` so
# the next `make` runs every fetch + build from scratch.
#
# Removes:
#   build/                              (xcodebuild derived data + bundles)
#   thirdparty/Ggml.xcframework         + LlamaCpp + Whisper + StableDiffusion
#   thirdparty/SQLiteVec/               (vendored + patched)
#   thirdparty/tree-sitter-qmd/         (vendored)
#   thirdparty/tree-sitter-python/      (vendored)
#   thirdparty/webassets/               (KaTeX + highlight.js)
#   thirdparty/Python.framework/        (~5 min to rebuild via fetch-python)
#   thirdparty/.stack-*                 (stack-version markers)
#   thirdparty/.cache/                  (manage.py hash-based markers)
#
# Preserves:
#   thirdparty/python-apis/             (manually curated; not part of the
#                                        fetcher pipeline, so reset has no
#                                        recipe to recreate it)
#   ~/.cache/huggingface/hub/           (MLX models — use clean-mlx-cache;
#                                        intentionally separate because that
#                                        cache can be 20 GB+ and removal is
#                                        a stronger commitment than reset)
#
# Confirms first — the next `make` redownloads ~150 MB of xcframeworks,
# re-clones three git repos, and (if you re-run `fetch-python`) rebuilds
# CPython from source.
reset:
	@printf "This wipes build/ and every fetched artifact under thirdparty/\n"
	@printf "(except python-apis and the HF model cache).\n"
	@printf "Next 'make' will refetch from scratch. Continue? [y/N] "
	@read ans; \
	case "$$ans" in \
		[yY]|[yY][eE][sS]) \
			rm -rf $(BUILD_DIR); \
			rm -rf $(GGML_XCFRAMEWORK) $(LLAMACPP_XCFRAMEWORK) $(WHISPER_XCFRAMEWORK) $(SD_XCFRAMEWORK); \
			rm -rf $(SQLITEVEC_DIR) $(TSQMD_DIR) $(TSPY_DIR) $(WEBASSETS_DIR); \
			rm -rf thirdparty/Python.framework; \
			rm -f thirdparty/.stack-*; \
			rm -rf thirdparty/.cache; \
			echo "reset complete";; \
		*) echo "Aborted.";; \
	esac

# Delete the Hugging Face cache (MLX model downloads). Grows unbounded —
# 20 GB+ after heavy experimentation. Requires explicit confirmation since
# re-downloading can be slow and bandwidth-costly.
clean-mlx-cache:
	@dir="$${HF_HOME:-$$HOME/.cache/huggingface}/hub"; \
	if [ ! -d "$$dir" ]; then \
		echo "No HF cache found at $$dir"; \
		exit 0; \
	fi; \
	size=$$(du -sh "$$dir" 2>/dev/null | awk '{print $$1}'); \
	printf "This will delete %s (%s). Continue? [y/N] " "$$dir" "$$size"; \
	read ans; \
	case "$$ans" in \
		[yY]|[yY][eE][sS]) rm -rf "$$dir"; echo "Removed $$dir";; \
		*) echo "Aborted.";; \
	esac

# Remove the four ggml-stack xcframeworks AND every cache marker that
# would tell a subsequent run "you've already done this." Three files
# need clearing for `make clean-stack && make {fetch,build}-stack` to
# actually rebuild the frameworks:
#   1. `thirdparty/.stack-<version>` — Make's marker file. Without
#      removing it, Make's dependency on $(STACK_MARKER) short-circuits
#      the rule and prints "Nothing to be done."
#   2. `thirdparty/.cache/fetch-stack.json` — manage.py's content-hash
#      marker. Without removing it, the recipe fires but manage.py
#      reports "hit, skipping" because its hash is computed from inputs
#      (version string) rather than from the on-disk artifacts.
#   3. `thirdparty/.cache/build-stack.json` — the same marker for the
#      build path. It is a separate file (see manage.py's marker_path),
#      so clearing only the fetch one left `clean-stack && build-stack`
#      deleting the frameworks and then skipping the build that would
#      replace them.
clean-stack:
	@rm -rf ${GGML_XCFRAMEWORK} ${LLAMACPP_XCFRAMEWORK} ${WHISPER_XCFRAMEWORK} ${SD_XCFRAMEWORK}
	@rm -f thirdparty/.stack-*
	@rm -f thirdparty/.cache/fetch-stack.json thirdparty/.cache/build-stack.json

# Fast test path. Skips suites whose name ends in `ExternalTests` —
# those hit real binaries / network / models and are run via
# `make test-integration` instead. Does not require the Metal Toolchain
# or the fetched llama/whisper xcframeworks — the Infer executable
# target is not built here, only the library targets and their tests.
# Regenerate plugin glue (Package.swift marker sections + GeneratedPlugins.swift)
# from `projects/plugins/plugins.json`. Idempotent — re-running is a no-op when
# nothing changed. `build` depends on this so a stale Package.swift never reaches
# xcodebuild.
plugins-gen:
	@./scripts/gen_plugins.py

# CI guard: regenerate, then assert the working tree is clean. Catches the
# "edited plugins.json, forgot to regenerate" case in review rather than at
# someone else's build.
plugins-gen-check: plugins-gen
	@if ! git diff --quiet -- projects/infer/Package.swift projects/infer/Sources/Infer/GeneratedPlugins.swift; then \
		echo "error: generated plugin files are stale; run 'make plugins-gen' and commit the result" >&2; \
		git --no-pager diff -- projects/infer/Package.swift projects/infer/Sources/Infer/GeneratedPlugins.swift >&2; \
		exit 1; \
	fi

test: plugins-gen
	@cd $(INFER_DIR) && swift test --skip ExternalTests
	@cd projects/plugin-api && swift test --skip ExternalTests
	@for plugin_pkg in projects/plugins/plugin_*; do \
		if [ -f "$$plugin_pkg/Package.swift" ]; then \
			echo "==> swift test --skip ExternalTests in $$plugin_pkg"; \
			(cd "$$plugin_pkg" && swift test --skip ExternalTests) || exit 1; \
		fi; \
	done

# External-system tests. Runs only suites whose name ends in
# `ExternalTests` — `QuartoExternalTests` today, more as they're added
# (real LLM / model-loading tests, real-network http tests, etc.).
# These auto-skip per-test when the external dependency is missing
# (e.g. Quarto not on PATH), so this target is safe to run on CI
# machines that don't install every external dep.
test-integration:
	@cd $(INFER_DIR) && swift test --filter ExternalTests
	@for plugin_pkg in projects/plugins/plugin_*; do \
		if [ -f "$$plugin_pkg/Package.swift" ]; then \
			echo "==> swift test --filter ExternalTests in $$plugin_pkg"; \
			(cd "$$plugin_pkg" && swift test --filter ExternalTests) || exit 1; \
		fi; \
	done

# Run everything — fast suites + external suites in one pass. Useful
# pre-commit / pre-release. Slower than `make test` by however long
# the external suites take.
test-all:
	@cd $(INFER_DIR) && swift test

# --- Infer app (SwiftPM + ggml-stack frameworks + MLX) ---

# All four xcframeworks are produced and released together. The fetch
# script downloads a single release zip and lays them out in thirdparty/.
# A version-stamped marker file gates the script so bumping
# $(STACK_VERSION) invalidates the install and triggers a re-fetch.
# (Make 3.81 — what ships with macOS — predates grouped targets, so the
# common idiom of "one rule with multiple outputs" is encoded as a
# marker file the per-framework targets depend on.)
#
# The four directories also carry the recipe themselves, so a framework
# deleted by hand is re-fetched even though the marker still stands. The
# marker is an ORDER-ONLY prerequisite (`|`): it must exist, but its
# timestamp is ignored. A normal prerequisite would rebuild all four on
# every run, since `touch $@` always leaves the marker newer than the
# directories it just produced. manage.py's own cache makes the second
# and later invocations no-ops, so the repeated call is cheap.
STACK_MARKER := thirdparty/.stack-$(STACK_VERSION)

$(STACK_MARKER):
	@./scripts/manage.py fetch stack --set version=$(STACK_VERSION)
	@touch $@

$(GGML_XCFRAMEWORK) $(LLAMACPP_XCFRAMEWORK) $(WHISPER_XCFRAMEWORK) $(SD_XCFRAMEWORK): | $(STACK_MARKER)
	@./scripts/manage.py fetch stack --set version=$(STACK_VERSION)

fetch-stack: $(STACK_MARKER) $(GGML_XCFRAMEWORK) $(LLAMACPP_XCFRAMEWORK) $(WHISPER_XCFRAMEWORK) $(SD_XCFRAMEWORK)

# Local build counterpart to fetch-stack. Clones llama.cpp / whisper.cpp /
# stable-diffusion.cpp at their pinned tags into build/, builds shared dylibs,
# stages the four .frameworks, runs xcodebuild -create-xcframework, then
# overwrites the four thirdparty/*.xcframework dirs with the freshly built
# copies. Touches $(STACK_MARKER) so a subsequent `make fetch-stack` does
# not re-download. Override versions: `make build-stack LLAMA_VER=bXXXX`.
LLAMA_VER ?=
WHISPER_VER ?=
SD_VER ?=
BUILD_STACK_SETS :=
ifneq ($(LLAMA_VER),)
BUILD_STACK_SETS += --set llama_version=$(LLAMA_VER)
endif
ifneq ($(WHISPER_VER),)
BUILD_STACK_SETS += --set whisper_version=$(WHISPER_VER)
endif
ifneq ($(SD_VER),)
BUILD_STACK_SETS += --set sd_version=$(SD_VER)
endif

build-stack:
	@./scripts/manage.py build stack $(BUILD_STACK_SETS)
	@touch $(STACK_MARKER)

$(WEBASSETS_MARKER):
	@./scripts/manage.py fetch webassets

fetch-webassets: $(WEBASSETS_MARKER)

# Vendored SwiftPM dependency with local patches. Unlike the llama and
# whisper xcframeworks (prebuilt binaries), SQLiteVec is source we
# clone from upstream and patch — see docs/patches/sqlitevec.md for
# the full rationale on why each patch exists. Bump $(SQLITEVEC_TAG)
# to upgrade; rerun this target to re-clone and re-apply.
# Patch files declared as prereqs so editing any patch under
# scripts/patches/sqlitevec/ updates its mtime past Package.swift's and
# triggers a re-fetch+re-patch. The bash fetch path predated this and
# silently skipped patch edits.
$(SQLITEVEC_MARKER): $(wildcard scripts/patches/sqlitevec/*)
	@./scripts/manage.py fetch sqlitevec --set tag=$(SQLITEVEC_TAG)

fetch-sqlitevec: $(SQLITEVEC_MARKER)

# Vendored tree-sitter-qmd (Quarto markdown grammar). Upstream is a
# Rust-monorepo with the SwiftPM package at crates/tree-sitter-qmd/;
# we extract that subdirectory to thirdparty/ so SPM can reference
# it as a local path package. Bump $(TSQMD_COMMIT) to upgrade.
$(TSQMD_MARKER):
	@./scripts/manage.py fetch tree-sitter-qmd --set commit=$(TSQMD_COMMIT)

fetch-tree-sitter-qmd: $(TSQMD_MARKER)

# Vendored tree-sitter-python grammar. Stripped Package.swift (no test
# target, no SwiftTreeSitter dep) so it composes cleanly with our
# ChimeHQ/SwiftTreeSitter pin. Also stages queries/highlights.scm into
# projects/infer/Sources/Infer/Resources/python_highlights.scm so the
# wiki editor can load it via Bundle.module.
$(TSPY_MARKER):
	@./scripts/manage.py fetch tree-sitter-python --set tag=$(TSPY_TAG)

fetch-tree-sitter-python: $(TSPY_MARKER)

# Optional plugin. Builds CPython + a curated set of pip packages (default:
# openai, anthropic) into thirdparty/Python.framework via scripts/buildpy.py.
# The bundle rule copies the framework if present and skips otherwise, so
# Infer.app builds and runs without ever invoking this target. Override the
# package set with PY_PKGS, e.g.:
#   make fetch-python PY_PKGS="openai anthropic pandas matplotlib"
fetch-python:
	@./scripts/manage.py fetch python$(if $(PY_PKGS), --set py_pkgs="$(PY_PKGS)")

build: $(GGML_XCFRAMEWORK) $(LLAMACPP_XCFRAMEWORK) $(WHISPER_XCFRAMEWORK) $(SD_XCFRAMEWORK) $(SQLITEVEC_MARKER) $(TSQMD_MARKER) $(TSPY_MARKER) plugins-gen
	@xcodebuild $(INFER_XCODE_FLAGS) build

bundle: build $(INFER_DIR)/Resources/AppIcon.icns $(WEBASSETS_MARKER)
	@rm -rf $(INFER_APP_BUNDLE)
	@mkdir -p $(INFER_APP_BUNDLE)/Contents/MacOS
	@mkdir -p $(INFER_APP_BUNDLE)/Contents/Resources
	@mkdir -p $(INFER_APP_BUNDLE)/Contents/Frameworks
	@cp $(INFER_BIN) $(INFER_APP_BUNDLE)/Contents/MacOS/Infer
	@cp $(INFER_DIR)/Sources/Infer/Info.plist $(INFER_APP_BUNDLE)/Contents/Info.plist
	@cp $(INFER_DIR)/Resources/AppIcon.icns $(INFER_APP_BUNDLE)/Contents/Resources/AppIcon.icns
	@cp -R $(GGML_FRAMEWORK) $(INFER_APP_BUNDLE)/Contents/Frameworks/Ggml.framework
	@cp -R $(LLAMACPP_FRAMEWORK) $(INFER_APP_BUNDLE)/Contents/Frameworks/LlamaCpp.framework
	@cp -R $(WHISPER_FRAMEWORK) $(INFER_APP_BUNDLE)/Contents/Frameworks/Whisper.framework
	@cp -R $(SD_FRAMEWORK) $(INFER_APP_BUNDLE)/Contents/Frameworks/StableDiffusion.framework
	@cp -R $(WEBASSETS_DIR) $(INFER_APP_BUNDLE)/Contents/Resources/WebAssets
	@if [ -d "thirdparty/Python.framework" ]; then \
		echo "  bundling Python.framework"; \
		rm -rf "$(INFER_APP_BUNDLE)/Contents/Frameworks/Python.framework"; \
		cp -R "thirdparty/Python.framework" "$(INFER_APP_BUNDLE)/Contents/Frameworks/Python.framework"; \
	else \
		echo "  Python.framework not present (run 'make fetch-python' to opt in to plugin_python_tools)"; \
	fi
	@for bundle in $(INFER_PRODUCT_DIR)/*.bundle; do \
		[ -e "$$bundle" ] || continue; \
		cp -R "$$bundle" $(INFER_APP_BUNDLE)/Contents/Resources/; \
	done
	@echo "Built $(INFER_APP_BUNDLE)"

run: bundle
	@open $(INFER_APP_BUNDLE)

# --- Release-configuration shortcuts ---
#
# These recursively invoke the corresponding Debug target with
# `INFER_CONFIG=Release` so the same build logic drives both configs —
# one set of rules, two configurations. The Release bundle lives at
# `build/Release/Infer.app` (distinct from the Debug `build/Debug/Infer.app`)
# so both coexist; switching configs doesn't force a full rebuild of
# the other side.
#
# Use these when you want an optimized local build for perf testing,
# distribution dry-runs, or "feels slower in Debug than it should"
# diagnosis. The xcodebuild Release config enables -O optimizations
# and strips debug symbols by default; no extra flags here are needed.

build-release:
	$(MAKE) build INFER_CONFIG=Release

bundle-release:
	$(MAKE) bundle INFER_CONFIG=Release

run-release:
	$(MAKE) run INFER_CONFIG=Release

release: bundle-release

# Release bundle as build/Infer-<version>.dmg. Ad-hoc signed: `bundle` copies
# frameworks in after the linker signs the binary, which breaks the seal. No
# Developer ID or notarization, so Gatekeeper asks on first open.
INFER_VERSION = $(shell /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" $(INFER_DIR)/Sources/Infer/Info.plist)
RELEASE_APP := $(BUILD_DIR)/Release/Infer.app
DMG_STAGING := $(BUILD_DIR)/dmg-staging

# The stack release zip carries AppleDouble `._*` entries, which `unzip` writes
# out as files; codesign rejects them inside a framework.
dmg: bundle-release
	@find $(RELEASE_APP) -name '._*' -delete
	@xattr -cr $(RELEASE_APP)
	@codesign --force --deep --sign - $(RELEASE_APP)
	@rm -rf $(DMG_STAGING) && mkdir -p $(DMG_STAGING)
	@ditto $(RELEASE_APP) $(DMG_STAGING)/Infer.app
	@ln -s /Applications $(DMG_STAGING)/Applications
	@hdiutil create -quiet -volname "Infer $(INFER_VERSION)" -srcfolder $(DMG_STAGING) \
		-format UDZO -ov $(BUILD_DIR)/Infer-$(INFER_VERSION).dmg
	@rm -rf $(DMG_STAGING)
	@echo "Built $(BUILD_DIR)/Infer-$(INFER_VERSION).dmg"

# Regenerate the placeholder app icon. The .icns is committed, so this only
# needs to run when the design changes. Requires /usr/bin/iconutil (ships
# with macOS).
$(INFER_DIR)/Resources/AppIcon.icns: scripts/generate_app_icon.swift
	@swift scripts/generate_app_icon.swift

generate-icon: $(INFER_DIR)/Resources/AppIcon.icns
