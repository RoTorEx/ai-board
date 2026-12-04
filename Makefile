PYTHON ?= python3
DIST_DIR ?= $(HOME)/construction_side/ai-board/dist

.PHONY: check install-local package release release-push
check:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -v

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
