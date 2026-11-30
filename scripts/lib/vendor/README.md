# Vendored code

- `tomli/` is [tomli](https://github.com/hukkin/tomli) 2.3.0 (MIT licence, see `tomli/LICENSE`), copied unmodified from the copy pip 25.3 vendors (`pip/_vendor/tomli`). `scripts/install-mcp-with-headers.sh` uses it to parse `~/.codex/config.toml` when python3 is older than 3.11 and so has no `tomllib` (stock macOS ships 3.9). On 3.11 and later the standard library's `tomllib`, which is tomli, is used instead.
