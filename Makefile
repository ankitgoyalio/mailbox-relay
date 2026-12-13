# Keep SwiftPM scratch directories separate from configured release builds.
checks := .build/checks
dev := $(checks)/development
prod := $(checks)/production
lint_env := $(checks)/lint
site_env := $(checks)/site
export PYTHONDONTWRITEBYTECODE := 1

.PHONY: check build test test-deployment lint lint-swift lint-tools format website clean

check: lint test test-deployment website

build:
	swift build --scratch-path $(dev)

test:
	swift build --scratch-path $(prod) -Xswiftc -DMBRELAY_PRODUCTION
	test -x $(prod)/debug/mbrelay
	MBRELAY_PRODUCTION_BIN="$(CURDIR)/$(prod)/debug/mbrelay" swift test --scratch-path $(dev)

test-deployment:
	python3 -m unittest discover -v -s Tests/Deployment
	bash brand/check.sh

lint: lint-swift lint-tools

lint-swift:
	bash scripts/swiftformat.sh --lint

format:
	bash scripts/swiftformat.sh

$(lint_env)/.ready: Makefile
	python3 -m venv $(lint_env)
	$(lint_env)/bin/python -m pip install --only-binary=:all: ruff==0.14.10 shellcheck-py==0.11.0.1
	touch $@

lint-tools: $(lint_env)/.ready
	$(lint_env)/bin/ruff check --no-cache Deployment Tests/Deployment website
	$(lint_env)/bin/shellcheck Deployment/*.sh brand/*.sh scripts/*.sh
	PATH="$(CURDIR)/$(lint_env)/bin:$$PATH" bash scripts/actionlint.sh

$(site_env)/.ready: Makefile
	python3 -m venv $(site_env)
	$(site_env)/bin/python -m pip install playwright==1.66.0
	touch $@

website: $(site_env)/.ready
	python3 website/build.py
	python3 website/check.py
	$(site_env)/bin/python website/test_site.py

clean:
	rm -rf .build/checks .build/pages
