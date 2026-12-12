ODIN ?= odin
WASMZ_ROOT ?= $(abspath ../wasmz)
export WASMZ_ROOT
REF := $(CURDIR)/bin/ref
FLAGS := -vet

.PHONY: build release test check test-spec test-diff test-integration bench reference example

bin:
	mkdir -p bin

build: | bin
	$(ODIN) build cmd/wasmo $(FLAGS) -debug -out:bin/wasmo

release: | bin
	$(ODIN) build cmd/wasmo $(FLAGS) -o:speed -out:bin/wasmo

check:
	$(ODIN) check cmd/wasmo $(FLAGS)
	$(ODIN) check tests/spec $(FLAGS)
	$(ODIN) check tests/sqlite $(FLAGS)
	$(ODIN) check examples $(FLAGS)
	$(ODIN) check bench/phases $(FLAGS)

test: | bin
	$(ODIN) test wasmo $(FLAGS) -out:bin/unit
	$(ODIN) test wasmo $(FLAGS) -define:THREADED=false -out:bin/unit-switch
	$(ODIN) test wasi $(FLAGS) -out:bin/wasi-unit

example: | bin
	$(ODIN) run examples $(FLAGS) -out:bin/example

test-spec: | bin
	$(ODIN) build tests/spec -o:speed $(FLAGS) -out:bin/spec-run
	python3 tests/spec.py $(SUITES)

reference: | bin
	cd "$(WASMZ_ROOT)" && zig build -Doptimize=fast -Dprofiling=false --prefix "$(REF)" --cache-dir "$(CURDIR)/bin/zig-cache"

test-diff: release reference
	python3 tests/integration.py --diff

test-integration: release reference
	python3 tests/integration.py
	$(ODIN) run tests/sqlite $(FLAGS) -o:speed -out:bin/sqlite -- "$(WASMZ_ROOT)/tests/sqlite/fixtures/sqlite_wasm/sqlite3.wasm"

bench: release reference
	python3 bench/run.py

.PHONY: phases
phases: | bin
	$(ODIN) run bench/phases $(FLAGS) -o:speed -out:bin/phases -- "$(WASMZ_ROOT)/src/wasmz/tests/fixtures/reactor_add.wasm"
