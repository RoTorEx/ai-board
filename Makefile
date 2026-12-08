PYTHON ?= python3
SWIFTC ?= swiftc
DIST_DIR ?= $(HOME)/construction_side/ai-board/dist
DESKTOP_APP ?= .build/AI Board.app
DESKTOP_INSTALL_DIR ?= /Applications
MACOS_TARGET ?= $(shell uname -m)-apple-macos13.0
APP_VERSION = $(shell $(PYTHON) -B -c 'from aiboard import __version__; print(__version__)')
DESKTOP_ARCHIVE = AI-Board-v$(APP_VERSION)-macos-aarch64.zip

.PHONY: check desktop reinstall install-local package package-desktop release release-push
check:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -v

desktop:
	mkdir -p "$(DESKTOP_APP)/Contents/MacOS" "$(DESKTOP_APP)/Contents/Resources"
	$(SWIFTC) -O -target "$(MACOS_TARGET)" desktop/*.swift -lsqlite3 -o "$(DESKTOP_APP)/Contents/MacOS/AI Board"
	cp desktop/Info.plist "$(DESKTOP_APP)/Contents/Info.plist"
	@version="$(APP_VERSION)"; short_version="$${version%%+*}"; short_version="$${short_version%%-*}"; \
	/usr/bin/plutil -replace CFBundleShortVersionString -string "$$short_version" "$(DESKTOP_APP)/Contents/Info.plist"
	/usr/bin/plutil -replace AIBoardReleaseVersion -string "$(APP_VERSION)" "$(DESKTOP_APP)/Contents/Info.plist"
	cp desktop/install.py "$(DESKTOP_APP)/Contents/Resources/install.py"
	cp desktop/AppIcon.icns "$(DESKTOP_APP)/Contents/Resources/AppIcon.icns"
	$(PYTHON) install.py "$(DESKTOP_APP)/Contents/Resources/ai-board.pyz"
	codesign --force --sign - "$(DESKTOP_APP)"

reinstall: check desktop
	$(PYTHON) desktop/install.py --from-bundle "$(DESKTOP_APP)" --install-dir "$(DESKTOP_INSTALL_DIR)"

install-local:
	$(PYTHON) install.py $(if $(PREFIX),--dir "$(PREFIX)")

package:
	$(PYTHON) install.py "$(DIST_DIR)/ai-board.pyz"
	cd "$(DIST_DIR)" && shasum -a 256 ai-board.pyz > ai-board.pyz.sha256

package-desktop: desktop
	test "$$(uname -m)" = arm64
	mkdir -p "$(DIST_DIR)"
	/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$(DESKTOP_APP)" "$(DIST_DIR)/$(DESKTOP_ARCHIVE)"
	cd "$(DIST_DIR)" && shasum -a 256 "$(DESKTOP_ARCHIVE)" > "$(DESKTOP_ARCHIVE).sha256"
	cp desktop/install.py "$(DIST_DIR)/ai-board-install.py"

release:
	$(PYTHON) tools/release.py

release-push:
	@set -eu; \
	test "$$(git branch --show-current)" = main; \
	test -z "$$(git status --porcelain --untracked-files=no)"; \
	version="$$($(PYTHON) -B -c 'from aiboard import __version__; print(__version__)')"; \
	$(PYTHON) tools/release.py --verify-tag "v$$version"; \
	tag="refs/tags/v$$version"; \
	test "$$(git cat-file -t "$$tag")" = tag; \
	test "$$(git rev-parse "$$tag^{commit}")" = "$$(git rev-parse HEAD)"; \
	git push --atomic --no-follow-tags origin refs/heads/main:refs/heads/main "$$tag:$$tag"
