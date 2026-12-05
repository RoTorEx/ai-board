PYTHON ?= python3
DIST_DIR ?= $(HOME)/construction_side/ai-board/dist
DESKTOP_APP ?= .build/AI Board.app
MACOS_TARGET ?= $(shell uname -m)-apple-macos13.0

.PHONY: check desktop install-local package release release-push
check:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -v

desktop:
	mkdir -p "$(DESKTOP_APP)/Contents/MacOS" "$(DESKTOP_APP)/Contents/Resources"
	swiftc -O -target "$(MACOS_TARGET)" desktop/*.swift -o "$(DESKTOP_APP)/Contents/MacOS/AI Board"
	cp desktop/Info.plist "$(DESKTOP_APP)/Contents/Info.plist"
	$(PYTHON) install.py "$(DESKTOP_APP)/Contents/Resources/ai-board.pyz"
	codesign --force --sign - "$(DESKTOP_APP)"

install-local:
	$(PYTHON) install.py $(if $(PREFIX),--dir "$(PREFIX)")

package:
	$(PYTHON) install.py "$(DIST_DIR)/ai-board.pyz"
	cd "$(DIST_DIR)" && shasum -a 256 ai-board.pyz > ai-board.pyz.sha256

release:
	$(PYTHON) tools/release.py

release-push:
	@set -eu; \
	test "$$(git branch --show-current)" = main; \
	test -z "$$(git status --porcelain)"; \
	version="$$($(PYTHON) -B -c 'from aiboard import __version__; print(__version__)')"; \
	$(PYTHON) tools/release.py --verify-tag "v$$version"; \
	tag="refs/tags/v$$version"; \
	test "$$(git cat-file -t "$$tag")" = tag; \
	test "$$(git rev-parse "$$tag^{commit}")" = "$$(git rev-parse HEAD)"; \
	git push --atomic --no-follow-tags origin refs/heads/main:refs/heads/main "$$tag:$$tag"
