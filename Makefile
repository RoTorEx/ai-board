PYTHON ?= python3

.PHONY: check install-local
check:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -v

install-local:
	$(PYTHON) install.py $(if $(PREFIX),--dir "$(PREFIX)")
