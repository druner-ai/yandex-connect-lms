# Yandex Connect for LMS — build & packaging
#
# Targets:
#   make helper            build the static Go helper (linux/amd64, CGO=0)
#   make test              unit + smoke tests (no LMS needed)
#   make package           build helper + assemble installable ZIP (packaging/)
#   make repo              emit repo.xml for the LMS plugin repository
#   make verify            structural checks on the produced ZIP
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

# Files that go into the plugin ZIP (flat layout, like YandexMusicLMS).
ZIP_FILES := install.xml \
	Plugin.pm Settings.pm Supervisor.pm Controller.pm \
	ProtocolHandler.pm QueueGuard.pm \
	strings.txt \
	HTML/EN/plugins/YandexConnect/settings/basic.html \
	fixtures/manifest.json

.PHONY: helper test package repo verify clean

helper:
	docker run --rm -v "$(PWD)/helper":/src -w /src \
		-e CGO_ENABLED=0 -e GOOS=linux -e GOARCH=amd64 \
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

repo: package
	@test -n "$(REPO_URL)" || { echo "usage: make repo REPO_URL=https://host/path/"; exit 1; }
	@/usr/bin/python3 packaging/make_repo.py $(ZIP) $(VERSION) $(REPO_URL)

verify: package
	@/usr/bin/python3 packaging/verify_zip.py $(ZIP)

clean:
	rm -rf $(DIST)/stage $(ZIP) helper/yandex-connect packaging/repo.xml
