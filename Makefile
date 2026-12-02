PYTHON ?= python3
PREFIX ?= $(HOME)/.toolbelt/ai-board

.PHONY: check install-local
check:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -v

install-local:
	$(PYTHON) install.py "$(PREFIX)/bin/ai-board"
