# license-token-retired - no X-License-Token on the wire

**Asserts:** an install upgraded from an older plugin, which still has `AXONFLOW_LICENSE_TOKEN` exported, a `license_token` line in `~/.codex/axonflow.toml`, and the `"X-License-Token" = "AXONFLOW_LICENSE_TOKEN"` mapping in `~/.codex/config.toml`, never sends `X-License-Token`. Licence tokens are retired: Hosted Starter, the paid Hosted plan, is bought in the AxonFlow customer portal and applies to the linked account.

**Runtime paths under test:**

1. The real `codex` CLI. `scripts/install-mcp-with-headers.sh` runs against an old `config.toml`; `codex mcp get axonflow --json` must show no licence-token mapping and the user's own header kept; then `codex exec` opens its MCP session (the `initialize` POST happens before any model call) and the recorded request must carry `X-Axonflow-Client` and the user's header, and no `X-License-Token`. The model provider points at a closed local port, so no model credential is needed and nothing leaves the machine.
2. `scripts/pre-tool-check.sh` and `scripts/post-tool-audit.sh`, driven the way Codex drives them (JSON on stdin), with the token in env and in toml.

A local recorder stands in for the agent so the test asserts what was put on the wire. Each leg first asserts that requests were recorded.

**Prereqs:** `bash`, `curl`, `jq`, `python3`; `codex` on `PATH` for leg 1 (skipped without it).

**Run:**

```bash
DO_NOT_TRACK=1 bash runtime-e2e/license-token-retired/test.sh
```
