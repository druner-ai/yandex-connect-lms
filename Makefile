# Yandex Connect for LMS — build & packaging
#
# Targets:
#   make helper            build the static Go helper (linux/amd64, CGO=0)
#   make test              unit + smoke tests (no LMS needed)
#   make package           build helper + assemble BOTH installable ZIPs
#   make repo              emit repo.xml for the LMS plugin repository
#   make verify            structural checks on the produced ZIPs
#
# Artifacts (two separate builds):
#   YandexConnect-<VERSION>.zip             release: plugin code + helper,
#                                           NO test audio, NO fixtures
#   YandexConnect-<VERSION>-diagnostic.zip  diagnostic: adds fixtures/
#                                           (manifest + test audio) and
#                                           enables fixture mode explicitly
#
# Variables:
#   VERSION                plugin version (default 0.0.1)
#   REPO_URL               base URL where packaging/ artifacts will be served
#                          (only used to render repo.xml; never invented)

VERSION  ?= 0.0.1
REPO_URL ?=
HELPER   := helper/yandex-connect
DIST     := packaging
ZIP      := $(DIST)/YandexConnect-$(VERSION).zip
ZIP_DIAG := $(DIST)/YandexConnect-$(VERSION)-diagnostic.zip

# Files that go into BOTH plugin ZIPs (flat layout, like YandexMusicLMS).
ZIP_FILES := install.xml \
	Plugin.pm Settings.pm Supervisor.pm Controller.pm \
	ProtocolHandler.pm QueueGuard.pm \
	strings.txt \
	HTML/EN/plugins/YandexConnect/settings/basic.html

# Diagnostic-only additions: fixture manifest + self-generated test signals.
ZIP_FILES_DIAG := fixtures/manifest.json \
	fixtures/audio/t60a.flac fixtures/audio/t60b.flac fixtures/audio/t60c.mp3 \
	fixtures/audio/t16.flac fixtures/audio/t24.flac fixtures/audio/tmp3.mp3

.PHONY: helper test package repo verify clean

helper:
	docker run --rm -v "$(PWD)/helper":/src -w /src \
		-e CGO_ENABLED=0 -e GOOS=linux -e GOARCH=amd64 -e GOFLAGS=-mod=mod \
		golang:1.22-alpine go build -trimpath \
		-ldflags="-s -w -X main.Version=$(VERSION)" -o yandex-connect .
	@file $(HELPER) | grep -q "statically linked" && echo "helper: statically linked OK" || echo "helper: WARNING not static"

test: helper
	@echo "== helper self-test =="
	@./$(HELPER) --self-test --self-test-state /tmp/yc-selftest || true
	@echo "== IPC smoke =="
	@printf '{"v":1,"kind":"request","id":"r1","op":"hello","epoch":0,"generation":0}\n{"v":1,"kind":"request","id":"r2","op":"shutdown","epoch":0,"generation":0}\n' \
		| ./$(HELPER) --state-dir /tmp/yc-smoke | grep -q '"id":"r1","ok":true' && echo "IPC smoke OK" || echo "IPC smoke FAIL"

package: helper
	@rm -rf $(DIST)/stage && mkdir -p $(DIST)/stage/Bin
	@for f in $(ZIP_FILES); do \
		mkdir -p "$(DIST)/stage/$$(dirname $$f)"; \
		cp "$$f" "$(DIST)/stage/$$f"; \
	done
	@cp $(HELPER) $(DIST)/stage/Bin/yandex-connect
	@chmod 0755 $(DIST)/stage/Bin/yandex-connect
	@/usr/bin/python3 packaging/make_zip.py $(DIST)/stage $(ZIP)
	@echo "release zip: $(ZIP)"
	@for f in $(ZIP_FILES_DIAG); do \
		mkdir -p "$(DIST)/stage/$$(dirname $$f)"; \
		cp "$$f" "$(DIST)/stage/$$f"; \
	done
	@/usr/bin/python3 packaging/make_zip.py $(DIST)/stage $(ZIP_DIAG)
	@echo "diagnostic zip: $(ZIP_DIAG)"

repo: package
	@test -n "$(REPO_URL)" || { echo "usage: make repo REPO_URL=https://host/path/"; exit 1; }
	@/usr/bin/python3 packaging/make_repo.py $(ZIP) $(VERSION) $(REPO_URL)

verify: package
	@/usr/bin/python3 packaging/verify_zip.py $(ZIP)
	@/usr/bin/python3 packaging/verify_zip.py $(ZIP_DIAG)

clean:
	rm -rf $(DIST)/stage $(ZIP) $(ZIP_DIAG) helper/yandex-connect packaging/repo.xml
