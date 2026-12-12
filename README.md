# Wasmo

A WebAssembly interpreter and embeddable runtime written in pure Odin.

[Download Wasmo](https://github.com/Ray-D-Song/wasmo/releases/latest) for Linux and Windows (x64, ARM64) or macOS (ARM64).

```sh
make release
bin/wasmo tests/fixtures/core.wasm add 19 23  # prints 42
bin/wasmo --help
```

Run `make test` for unit tests or `make example` for the Odin embedding example.

Use trusted modules only. Validation and isolation are incomplete.

[CLI and testing](docs/usage.md) · [Embedding](docs/architecture.md) · [Compatibility](docs/compatibility.md) · [Performance](docs/performance.md)
