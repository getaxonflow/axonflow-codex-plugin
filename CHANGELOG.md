# Changelog

## Unreleased

## [1.12.1] - 2026-12-09

The local seatbelt now catches more catastrophic commands: relative targets in the directory each command runs in, a glob that matches every dotfile in the home directory, deeply nested shells and fork bombs under any name. A Hosted limit warning names the plan.

### Fixed

- **Relative targets are read from the directory the command runs in (claude-plugin #166).** That is `tool_input.workdir` when it is set (a relative one is joined to the hook's `cwd`), else the hook's `cwd`. With a command running in `~`, `rm -rf .`, `rm -rf *`, `rm -rf $PWD`, `find . -not -name '*.pyc' -delete`, `ls | xargs rm -rf` and `rsync -a --delete empty/ .` ran. They are now denied, and so are `rm -rf ..` in `~/x` and `chmod -R 777 .` in `/`. A `cd` in the command is followed from that directory. Only a plain absolute directory of printable ASCII is used; anything else leaves the directory unknown, as before.
- **A glob made only of wildcards, classes and dots counts as a directory's contents (claude-plugin #172).** In `~`, `rm -rf .[!.]*` deletes every dotfile and dot-directory (`.ssh`, `.config`, `.gnupg`), and it ran. It is now denied, the same as `rm -rf *`, and so are `.??*`, `..?*`, `?*`, `[a-z]*` and `[[:alpha:]]*`, wherever `*` is already checked (`rm`, recursive `chmod` and `chown`, `xargs rm`, `find -delete`, `rsync --delete`). A pattern with a literal part, such as `*.pyc` or `.[!.]*.log`, is not affected.
- **More seatbelt gaps are closed (claude-plugin #165):**
  - a shell nested more than three levels deep (`sh -c sh -c sh -c sh -c ...`) is left for you to run (denied), never allowed;
  - a trailing backslash (`rm -rf ~\`) no longer hides the target;
  - `${HOME}` with an operator, a substring or a zsh modifier (`${HOME%/}`, `${HOME:0}`, `${HOME:h}`) reads as the home directory, in the seatbelt and the config check;
  - a fork bomb under any function name is denied;
  - `dd` or a redirect to `/dev/mapper/*` or `/dev/dm-*` is denied;
  - relative targets after a `cd` (`cd ~/x && rm -rf ..`, `cd ~; rm -rf $PWD`) are read from that directory.
- **Telemetry on Windows Git Bash sends a real instance id (#116).** Every Windows install reported the one id `unknown`; a new id is now always a random UUID, and a stored `unknown` is replaced.

### Changed

- **A Hosted limit warning names the plan.** When the server names the plan, the limit line and the degraded-mode warning say which plan reached its limit, when governance resumes and where to upgrade. Server values are never printed as sent: the plan name keeps only letters, digits and single spaces (at most 40 characters), the resume time is printed only as an RFC 3339 timestamp (the fallback line also no longer echoes an invalid `resets_at`), and the upgrade link only when it is an `https` link on `getaxonflow.com` (otherwise the pricing page). Over a Hosted request limit the call still runs, with the warning and the local seatbelt; a self-hosted agent keeps its deny.

## [1.12.0] - 2026-12-08

### Changed

- **Degrade with a warning, never block a Hosted session (#111).** An unlinked Hosted install, or one over a Hosted limit or without an active plan, used to deny every governed shell command, which locked the session. Those calls now run, each with a warning and a local log line (`<config dir>/degraded-audit.jsonl`), and the local safety floor below stays on. An installation that ran linked and then lost its credential is still denied until the person re-links or unlinks. Self-hosted limit and payment answers are unchanged.
- **A local seatbelt blocks catastrophic commands in every mode, with no network.** A recursive `rm` of `/` or the home directory, a disk format, `dd` to a disk and similar commands are denied however they are written: through a wrapper or shell, `$'..'` quoting, brace lists, `..` paths, here-documents fed to a shell, or an argument list such as `["bash","-lc","..."]`. The seatbelt reads `bash -c` and its relatives as the script alone, so a quoted here-document note that only mentions such a command still runs. The person can turn it off with `~/.config/axonflow/seatbelt-off`; the agent cannot.
- **Turning governance off, or changing AxonFlow's or Codex's own configuration, needs the person.** Codex cannot ask from a hook, so these are denied with a message that names the command for the person to run in their own terminal:
  - `scripts/axonflow-off.sh off`, `uninstall.sh`, and removing AxonFlow with `codex plugin` or `codex mcp`;
  - a re-link that would replace the credential or change the endpoint;
  - writes to AxonFlow's config and cache directories, and to the plugin's files;
  - writes to anything under `~/.codex`, which now includes `~/.codex/axonflow.toml` (the self-hosted credential, not protected before) and `~/.codex/rules/`;
  - writes to a project's `.codex/config.toml` and `.codex/hooks.json` (reading them is not affected).

  **`~/.codex/rules` is deliberately included:** rules there can pre-approve commands (execpolicy), so `mkdir -p ~/.codex/rules`, which an earlier draft allowed, is now the person's to run.
- **A project cannot redirect AxonFlow.** A trusted project's `.codex/config.toml` that sets an `AXONFLOW_*`, `HOME`, `XDG_*`, `TMPDIR`, proxy or curl CA/config variable the person has not set the same way denies every call, and names the line to add to `~/.config/axonflow/trusted-env` to approve it.
- **Every check answers inside the hook's 15-second timeout.** A command over 64 KB (here-document data not counted), a single word over 16 KB, a path with more than 48 `..` parts, more than 128 brace lists, or a command the checks cannot read in 6 seconds is the person's to run, never allowed.
- **Hook input that is not exactly one JSON object is denied.**

### Fixed

- **Without `jq`, the local safety floor still checks shell commands (it used to allow everything silently); a command it cannot read exactly, including one with a line break it cannot decode, is left for you to run (#110).** The hook reads the command from the hook's JSON itself, as a string or an argument list. Self-hosted without `jq` or `curl`, a call that passes the floor runs, and Codex shows `AxonFlow: jq/curl missing, governance degraded to the local safety floor; install them` once per session. Without `jq`, only the seatbelt runs; the protected-path and project-environment checks need `jq` (#112). Hosted still requires both.

### Tests

- `tests/test-degraded-mode.sh` (1305 checks) covers the seatbelt, the protected paths, the reader that runs without `jq` (including hostile values that must never run), and timed cases run under `/bin/bash -p` as Codex runs the hook (bash 3.2 on macOS). The seatbelt gives the same verdict and reason as axonflow-claude-plugin #136 (`237510a`) on a 985-command corpus.

## [1.11.0] - 2026-12-01

### Removed

- **The plugin no longer sends a licence token.** The paid plugin tier that issued `AXON-` licence tokens is retired; Hosted Starter, a monthly subscription bought in the AxonFlow customer portal, is the paid Hosted plan and applies to the linked Hosted account. The hooks, `scripts/mcp-auth-headers.sh`, `.mcp.json` and the `config.toml` that `scripts/install-mcp-with-headers.sh` writes no longer carry `X-License-Token`, even when `AXONFLOW_LICENSE_TOKEN` is still exported or `~/.codex/axonflow.toml` still has a `license_token` line. The platform serves a request that still carries the header exactly as one without it, so older plugin versions keep working.
- **`scripts/recover.sh apply-token` is retired.** It now explains the change, exits non-zero and writes nothing. `scripts/recover.sh verify` no longer carries a `license_token` line into the rewritten `~/.codex/axonflow.toml`. `scripts/lib/license-token.sh` is replaced by `scripts/lib/codex-config.sh`, which keeps only the `axonflow.toml` reader and the credential writer.

### Changed

- **Re-running `scripts/install-mcp-with-headers.sh` removes the `"X-License-Token" = "AXONFLOW_LICENSE_TOKEN"` mapping an older version wrote, and only that line.** The installer now edits `~/.codex/config.toml` in place and rewrites only the keys it owns (`url` in `[mcp_servers.axonflow]` and the AxonFlow headers in its two header tables). Every other line keeps its bytes (line endings included), so a header you added to those tables and every other table stay as they are, and a second run changes nothing. Inline-table and dotted-key spellings of the server and its header tables are edited in place too; a line the installer owns is rewritten whole, so a trailing comment on it is dropped, and an inline table that holds owned keys is re-rendered in a normalised form. An `X-License-Token` in the static `http_headers` table is removed too. The result is parsed and checked before anything is written; it is then written atomically (temp file, fsync, rename), keeping the file's mode and a symlink's target, with a one-time `config.toml.axonflow-backup` of the previous content. It is refused, with a non-zero exit, a message and the file left untouched, in each of these cases:
  - a file with a UTF-8 byte-order mark, invalid UTF-8, invalid TOML or no write permission;
  - an existing stdio server named `axonflow`;
  - forms it does not edit safely: a top-level `mcp_servers = { axonflow = ... }`, or a multi-line string containing a line that looks like a table header or one of its keys;
  - a machine without python3 3.8+.

  On python3 older than 3.11, which has no `tomllib`, the installer uses a vendored copy of tomli 2.3.0 (MIT licence, `scripts/lib/vendor/`). It no longer calls `codex mcp remove` and `codex mcp add`, which rewrite the whole file, so the codex CLI no longer has to be on `PATH`. The endpoint is escaped into TOML. Re-run it once after upgrading.
- **Upgrade prompts and status name Hosted Starter.** Over a Free-tier limit the hooks print the plugin's own neutral notice (with the reset time when the envelope has one) and never repeat the server's upsell wording, which on older servers sells the retired plan. Only an envelope whose `upgrade.tier` is `"HostedStarter"` also gets an `[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)` line; the envelope's `buy_url` and `compare_url` are never printed. MCP tool results come straight from the AxonFlow server and the hooks never see them; the bundled skills tell the agent to state only the limit facts there and point at the pricing page. The Free-tier block and alert reasons and `scripts/recover.sh status` name Hosted Starter; status no longer reports a tier from a local token, notes a leftover licence token without printing it, and points at `axonflow_get_tenant_id` for the plan the server resolved.
- **The `pro-tier-status` skill is renamed `tier-status`**, and the skills and README describe Hosted Starter instead of the retired tier, including the renamed `axonflow_list_hosted_starter_features` MCP tool.

### Tests

- `tests/test-no-license-token-header.sh` (new, in CI) drives both hooks, the header helper, `.mcp.json` and the installer with a retired token in env and in `axonflow.toml`, and fails if `X-License-Token` appears anywhere. `tests/test-install-mcp-headers.sh` adds upgrade legs that pin the line-only removal and byte-identical rest. `runtime-e2e/license-token-retired/` replaces `runtime-e2e/v1-paid-tier/` and checks the real `codex` CLI's MCP session after an upgrade install.

## [1.10.0] - 2026-11-04

- Hosted first run now directs the user to verified Portal signup and an explicit device link. `scripts/hosted-link.mjs` generates and stores a per-installation credential locally after browser approval; `scripts/hosted-env.sh` exports it for Codex's static MCP headers without printing the secret. Hooks no longer call anonymous `/api/v1/register` and block unlinked governed calls. Existing protected credentials and explicit self-hosted configuration retain precedence.
- The pre-tool hook now blocks a governed call when its linked credential is revoked or otherwise returns HTTP 401, including during the five-minute retry cooldown. Hosted also blocks on transport failures, payment and quota refusals, server errors, and responses without a valid policy decision. Self-hosted transport and server-fault behavior retains its existing fail-open setting.

## [1.9.0] - 2026-09-14: a policy answer without a decision now blocks the tool call, and the MCP session sends its credential with the Basic scheme

### Fixed

- **A policy answer without a decision now blocks the tool call instead of allowing it.** When the AxonFlow agent answers `check_policy` with a result that carries no boolean `allowed`, or a result flagged `isError`, the pre-tool hook now blocks the call with the reason, and the post-tool hook tells the agent not to use output it could not check. Before this, both hooks read such an answer as allowed; on Community SaaS the Free-tier limit answers exactly that way, so tool calls over the limit ran ungoverned with nothing shown.
- **Over the Community SaaS Free-tier limit, tool calls are blocked with the upgrade prompt instead of running ungoverned.** The upgrade prompt still prints at most once a day, and the back-off still stops network traffic until the limit resets; while it holds, the pre-tool hook blocks and the post-tool hook raises a governance alert. The 401 credential pause is unchanged.
- **An unknown JSON-RPC error code from the agent now fails closed.** Parse errors (`-32700`) and internal errors (`-32603`) still fail open as transient.
- **The MCP session now sends its credential with the `Basic` scheme, so a platform that checks credentials accepts it.** Codex sends an MCP header's variable exactly as it is set: it adds no scheme and expands nothing. The plugin mapped `Authorization` to `AXONFLOW_AUTH`, which holds the bare base64 the hooks prefix themselves, so on Community SaaS and Enterprise every MCP tool call (explain, overrides, audit search, policies) was refused with 401; plain Community admitted it. `.mcp.json` and `scripts/install-mcp-with-headers.sh` now map `Authorization` to a new variable, set as `export AXONFLOW_MCP_AUTHORIZATION="Basic $AXONFLOW_AUTH"`, and the installer prints that line when `AXONFLOW_AUTH` is set and the new variable is not. **Behaviour change:** with only `AXONFLOW_AUTH` set, the MCP session now sends no `Authorization` header instead of the bare one. Plain Community admits either; a platform that checks credentials refused the bare header and refuses the absent one until you export the new variable, and a credential without its scheme is never sent. The hooks are unchanged. Re-run the installer after upgrading.

## [1.8.0] - 2026-09-05

### Added


- **The plugin now declares what it can enforce** (ADR-065 capability handshake; getaxonflow/axonflow-enterprise#3763). Set `AXONFLOW_PEP_AUDIENCE` to the audience your AxonFlow decision proofs are bound to, and every governed call carries `X-Axonflow-PEP-Handshake`: a short document naming this enforcement point and the obligation types it can discharge. A platform running v10.4.0 or later that would attach a mandatory obligation this plugin has declared it cannot carry out refuses the request instead of handing the content over and assuming the plugin will cope.
- **Off by default, and absent rather than empty when off.** Leave `AXONFLOW_PEP_AUDIENCE` unset and no header is sent at all, so the plugin behaves byte for byte as 1.7.0 against every platform version. The distinction is load bearing: a header present with an empty value is malformed to the platform and would refuse the call, which an absent header does not. The per-call hooks append the flag only when non-empty, and the MCP installer does not write the key at all when there is no declaration.
- **Re-run `scripts/install-mcp-with-headers.sh` after changing `AXONFLOW_PEP_AUDIENCE`.** The declaration is written into `~/.codex/config.toml` at install time, because it is derived from the audience rather than being the audience itself and nothing in the shell would compute it for the long-lived MCP process.
- **The plugin declares no capabilities, and that is the honest answer.** A redaction obligation is discharged by substituting the platform's engine-masked text for the original, and AxonFlow does not permit a client to redact for itself. This plugin's hooks submit a statement and act on the verdict; they perform no substitution, so the plugin cannot establish that such an obligation would be discharged and does not claim it can.
- **A malformed `AXONFLOW_PEP_AUDIENCE` builds no handshake and says so on stderr**, rather than silently disabling itself and leaving an operator believing a control is in force.

- **The usage heartbeat now reports the licence tier the platform states about itself, as `license_tier`** (axonflow-enterprise#3619). Telemetry could not previously attribute a ping to an edition or licence state: `sdk`, `sdk_version` and `platform_version` say which client and which build, and `deployment_mode` says which topology, but nothing said whether the platform behind it was running Community, Evaluation, Professional, Enterprise or Plus. The receiver has accepted `license_tier` since the v8 train (`omitempty`, normalised server-side) — only the clients never populated it.
- **Read from the `/health` probe that already runs, so no new request is made.** `scripts/telemetry-ping.sh` already fetched `/health` once per heartbeat to detect `platform_version`; the response body is now captured once and both fields are read from it. The probe is unchanged in count, timeout and headers, and a test pins it at exactly one `GET /health` per heartbeat.
- **Relayed verbatim, never interpreted.** The plugin does not normalise, case-fold, or map the value. The receiver owns the canonical mapping, so a tier issued after this plugin shipped still buckets correctly server-side instead of being flattened by a client that predates it. The lowercase `community` a community-mode build defaults to, and the transient `starting` an agent reports before initialisation completes, are both real answers and are relayed as such.
- **Three dimensions that sound alike are kept apart.** `license_tier` is what the platform says its licence is; `deployment_mode` is where this plugin is pointed, classified locally from the endpoint host; `endpoint_type` is that endpoint's network reachability. A `self_hosted` endpoint is routinely Enterprise-licensed and `community_saas` is a hosting topology rather than the Community tier, so none of the three may be derived from another. A test pins all three to different values in one payload.

### Security

- **Fails open in every direction, and the field is omitted rather than guessed.** An unreachable endpoint, a 4xx or 5xx, a malformed or non-object body, an answer slower than the 2s probe budget, or a `tier` that is absent, blank or not a string all leave the heartbeat delivered, the exit code 0, both streams silent, and the key **absent** — not `"unknown"`, not `null`, not `""`. Omission is the wire's existing "this client did not report" signal; sending `"unknown"` would instead assert that the platform answered and said it did not know.
- The `/health` probe now uses `curl --fail`, so a non-2xx response contributes neither `license_tier` nor `platform_version` instead of having its error body parsed for one. This matches the openclaw plugin's existing `if (!resp.ok) return null`.
- An endpoint-supplied `tier` longer than 64 characters is dropped whole rather than truncated — the longest canonical value is 14 characters, and a truncated value would be a tier the platform never reported.
- Tests: `tests/telemetry-license-tier/` (30 assertions over the round-trip and fail-open matrix, driving the real `telemetry-ping.sh`), its mutation gate (eight planted defects that must each turn the matrix red, one of which restores the `platform_version` JSON splice and so pins the silent-heartbeat bug fixed below against returning, plus two behaviour-preserving controls that must survive), `runtime-e2e/license_tier_telemetry/` (adds a verbatim round-trip against a live agent's own reported tier), and a new leg in `tests/heartbeat-real-stack/` so the pre-existing hook-entry-point E2E covers the field too.

### Fixed

- **A `/health` response whose `version` contained a double quote or backslash silently suppressed the entire heartbeat.** Pre-existing, found while building the fail-open matrix for the change above. `platform_version` was spliced into the payload by hand-building a JSON string around the value and passing it through `jq --argjson`; an embedded quote made that argument invalid JSON, `jq -n` failed, `PAYLOAD` came back empty, and the script hit its `[ -z "$PAYLOAD" ] && exit 0` guard having sent **no ping at all**, with exit code 0 and no diagnostic. A probe that *answered* was more dangerous than one that did not — the exact inverse of the property this heartbeat is supposed to have. It is now passed as a plain `--arg` and turned into null-or-string inside the jq filter, so jq owns the escaping. **The wire shape is unchanged**: JSON `null` when unknown, a JSON string otherwise. Pinned by three matrix cases (embedded quote, embedded backslash, and the unknown case still serialising as JSON `null` under a present key) and by a mutation-gate mutant that restores the splice and must turn the matrix red.

### Changed

- Telemetry disclosure in `README.md` now names the licence tier and states explicitly that no licence key, expiry, seat count, or customer name is read or sent. The same section's stale `deployment_mode` values (`self-hosted production` / `self-hosted development`, retired in the v1 telemetry schema) were corrected to the values actually sent, and the source-tree comment claiming the heartbeat "fires once per install" now states the real 7-day cadence.

## [1.7.0] - 2026-07-18 — caller_name audit attribution (dual-send with legacy tool_type)

### Changed

- **Audit payload now sends `caller_name` to identify the calling
  plugin, dual-sent with the legacy `tool_type` for the deprecation
  window** (#82; axonflow-enterprise#2912, sub-issue of epic #2905).
  `tool_type` was being (ab)used to carry the caller's identity
  (`"codex"`) rather than describing a tool's type. The platform side
  (axonflow-enterprise#2953, shipped in platform 9.11.0) adds the correctly-named `caller_name`
  field and resolves `caller_name → tool_type → default`, writing only
  `caller_name` on new rows; `tool_type` remains a deprecated legacy
  fallback that pre-#2953 platforms still honor. Both send sites —
  `scripts/post-tool-audit.sh` and `scripts/pre-tool-check.sh`'s
  blocked-attempt audit entry — now send **both** `caller_name: "codex"`
  and `tool_type: "codex"`. Dual-send is exact on a 9.11.0+ platform
  (`caller_name` wins) **and** status-quo on any pre-#2953 platform (the
  legacy `tool_type` still attributes the row), so the plugin can ship
  on the marketplace ahead of a customer's platform upgrade without a
  silent audit-attribution regression — critical here because a
  pre-#2953 agent drops the unknown `caller_name` and defaults an absent
  `tool_type` to `"claude_code"`, misattributing every codex row.
  `tool_type` will be dropped once the platform floor includes #2953.
  This matches the transition pattern across the claude/cursor/openclaw
  siblings. The host-CLI shim (`tests/host-cli-shim/run.sh`, CI-gated)
  now asserts the on-the-wire `audit_tool_call` payload carries both
  keys, so a silent revert fails CI rather than passing on
  request-count alone.

## [1.6.0] - 2026-07-17 — per-user authorization token (X-User-Token) on every governed request

> Version note: 1.5.3 was never cut — this release jumps 1.5.2 → 1.6.0
> (MINOR: additive capability), matching the claude plugin's 1.10.0 port
> of the same feature.

### Added

- **The plugin now sends the admin-minted per-user token as `X-User-Token` on every governed request** (axonflow-enterprise#2944, epic #2919; port of the claude plugin's #2935). The platform's fleet plane authenticates the *tenant* with the shared Basic credential; the per-user token additionally yields a **validated, non-forgeable `{identity, role}`** for the developer behind the session (`authenticateMCPServerRequest` → `extractPerUserToken` on the platform, shipped in enterprise#2929), which per-user read scoping (enterprise#2922) and audit attribution key on. Covered send surfaces — all four header-assembly paths:
  - `scripts/pre-tool-check.sh` (hook `check_policy` + the blocked `audit_tool_call` POST),
  - `scripts/post-tool-audit.sh` (hook `audit_tool_call` + `check_output`),
  - `scripts/install-mcp-with-headers.sh` → `~/.codex/config.toml` `[mcp_servers.axonflow.env_http_headers]` mapping `"X-User-Token" = "AXONFLOW_USER_TOKEN"` (the LIVE MCP tools/call plane; Codex resolves the env var at session time and omits the header entirely when it is unset — **re-run the script after upgrading** to pick up the new mapping),
  - `scripts/mcp-auth-headers.sh` (the readable reference impl, kept in sync) and the `.mcp.json` manifest mirror.
- **Resolution order** (new `scripts/user-token.sh`): `AXONFLOW_USER_TOKEN` env var (managed settings / MDM env block — wins) → `~/.config/axonflow/user-token.json` (`{"token": "<minted token>"}`). The file is the **cross-plugin provisioning artifact** — the same path the claude plugin reads, so fleet tooling writes ONE file per developer machine — and is **0600-guarded**: non-0600 permissions are rejected with a stderr warning, never loaded silently. Tokens are minted by an org admin via `POST /api/v1/admin/organizations/{org_id}/user-tokens` (enterprise#2930). On the MCP plane the env var is the ONLY source (Codex resolves `env_http_headers` itself; the JSON-file fallback applies to the hook surfaces).
- **Strictly additive and conditional**: when no token is configured, the header is omitted entirely (never empty) and every request is byte-identical to a 1.5.x plugin — the platform keeps its existing least-privilege attribution path.
- **Wire-safety guard, never logged**: a hook-path candidate token containing whitespace, control bytes, quotes, or backslashes is dropped locally with a diagnostic that never prints the value — the platform fails closed on a presented-but-invalid token, so sending a mangled credential would turn every governed call into an auth denial. (Codex sends the MCP-plane env value raw — remove/fix a malformed `AXONFLOW_USER_TOKEN` to recover from the resulting 401s.)
- **Fail-closed on auth denial when a per-user token was sent**: with a token configured, an HTTP 401 / JSON-RPC `-32001` from the agent now BLOCKS the tool call (exit 2) with a diagnostic naming the per-user token as a likely cause (expired / revoked / wrong org) — the pre-existing 401 cooldown fall-open (#2275) would otherwise let a garbage token switch governance off for the whole cooldown window. During the cooldown the hook keeps denying locally (no retry storm). Unconfigured 401 behavior is unchanged (cooldown + fall open).
- Tests: `tests/test-user-token.sh` (resolver unit + reference-impl wire shape), `tests/test-user-token-header-wire.sh` (drives the ACTUAL hooks against a header-capturing agent: present-when-configured on every governed request, absent + byte-identical header set when not, 0644 refusal, fail-closed deny, no value leak), `tests/test-install-mcp-headers.sh` (install script produces valid TOML with the X-User-Token env mapping), and `runtime-e2e/user-token/` (live stack, no mocks: validated attribution on both planes, tampered-token fail-closed, MCP-plane env contract).

### Fixed

- **`.mcp.json` manifest carried a stale `X-Axonflow-Client: codex-plugin/1.1.0`** while the plugin was at 1.5.2 — now `codex-plugin/1.6.0`, and `tests/test-hooks.sh` gained a version-alignment gate (`.mcp.json` client header must equal `codex-plugin/<plugin.json version>`, and `marketplace.json`'s per-plugin `version` must match too) so this class of drift fails CI instead of shipping.
- **`install-mcp-with-headers.sh` re-runs no longer corrupt `~/.codex/config.toml`.** The cleanup regex required a leading newline on every prior `[mcp_servers.axonflow.*]` block, but the two blocks it writes are adjacent — the first match consumed the second block's leading newline, so the old `env_http_headers` table survived every re-run and the duplicate table made the file invalid TOML. The newline is now optional; re-run idempotency is regression-pinned by `tests/test-install-mcp-headers.sh`.

## [1.5.2] - 2026-05-22 — Cross-plugin cooldown env override + Cache-layout doc fix + `org_id` in telemetry heartbeat

### Added

- **`org_id` field in the telemetry heartbeat body.** Brings the Codex
  plugin's telemetry up to parity with the platform — every heartbeat
  now identifies which deployment-organization emitted it. Three
  sources in precedence order:
  1. The `ORG_ID` env var when set.
  2. The `tenant_id` from `~/.config/axonflow/try-registration.json`
     (the `cs_<uuid>` Community SaaS tenant identifier).
  3. The `local-dev-org` sentinel.

  Always emitted on the wire; older receivers ignore the field cleanly
  for backward compat. Honors `AXONFLOW_TELEMETRY=off` like every other
  heartbeat field. See
  [getaxonflow.com/privacy/](https://getaxonflow.com/privacy/) for the
  customer-facing commitment that covers this field.

### Changed

- **401 auth-failure cooldown is now overridable via
  `AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS`** (canonical name shared
  with the cursor and claude plugins). Default behavior is unchanged
  — unset = 300s. Malformed values (non-integer, zero, negative) fall
  back to 300s so a typo in the env var can't silently disable the
  back-off. Useful for testing and tuning; production deployments
  continue to use the default.
- **`scripts/telemetry-ping.sh` header comment** softened from "Anonymous
  telemetry heartbeat" to "Telemetry heartbeat" alongside the `org_id`
  addition — the operator-supplied `ORG_ID` is not anonymized.

### Fixed

- **`scripts/upgrade-prompt.sh` Cache layout header now lists
  `auth-failure-prompt-last-shown`.** The header block at the top of
  the file previously documented only `throttle-until` and
  `upgrade-prompt-last-shown`; the third cache file added in v1.5.1
  (the once-per-UTC-day stamp for the auth-failure nudge) was created
  on disk but missing from the doc-header table. Documentation-only
  fix; no behavior change.

## [1.5.1] - 2026-05-20 — Throttle on HTTP 401 to prevent auth-storm retry loops

### Fixed

- **HTTP 401 from the AxonFlow agent no longer triggers a tight retry
  loop.** The hook scripts' envelope handler previously only detected
  HTTP 429 (daily-quota) and HTTP 403 (graduated / Pro-only) — a 401
  fell through to the JSON-RPC parser, exited 0 (fail-open), and the
  next tool call immediately re-fired the same 401. One customer
  observed 716 × 401 in 24h against the audit endpoint from a single
  source IP. A new helper in `scripts/upgrade-prompt.sh` stamps a
  5-minute throttle on any HTTP 401 with `limit_type=auth_failure`,
  wired into both pre- and post-tool hooks. Subsequent hook fires
  short-circuit on the throttle-until file until the deadline passes,
  breaking the loop. On the first 401 of each UTC day the user sees a
  stderr nudge naming the failure and pointing at
  https://getaxonflow.com/dashboard for credential refresh.

## [1.5.0] - 2026-05-19 — Terminology: `tenant_id` → `client_id` in user-facing output

### Changed

- **`scripts/recover.sh status` (and `verify`) output: `tenant_id`
  label is now `client_id`.** Same value, new user-facing term. Aligns
  Codex plugin output with the rest of AxonFlow's v9 terminology
  (the `org_id` ↔ `client_id` ↔ deployment-license-identity
  three-identifier model). For this release, the output carries a
  parenthetical bridge note (`(formerly tenant_id)`) so existing users
  connect the old and new terms without surprise. The bridge note
  will be removed in v1.6.0.

  **Cosmetic only — no config change is required.** The on-disk
  registration file at `~/.config/axonflow/try-registration.json`
  continues to use the `tenant_id` JSON key, and
  `~/.codex/axonflow.toml` continues to use `tenant_id = "..."`
  (file-format compat with installed base); only the human-readable
  status output reads `client_id`. Wire-level `X-Axonflow-Client`
  header is unchanged. The agent-side MCP tool `axonflow_get_tenant_id`
  keeps its name (callable both as muscle-memory "what's my tenant ID?"
  and the new "what's my client ID?" — both return the same
  identifier).

  **Action required for users who scripted around the old output:** if
  your tooling greps for `tenant_id` in `scripts/recover.sh status`
  stdout, update to grep for `client_id` (or use the underlying
  `~/.config/axonflow/try-registration.json` file which still carries
  the legacy key).

- **README install-flow examples** updated to use `client_id`
  terminology consistently. The "Activate Pro tier" walkthrough notes
  that Stripe Checkout's custom field is still labeled "AxonFlow
  tenant ID" until that form is updated separately.

## [1.4.0] - 2026-05-09 — Decision History API + policy_version recorded on every decision + telemetry simplification

### Added

- **`list-recent-decisions` skill** — surfaces the caller's recent governance decisions via the new `list_recent_decisions` MCP tool from Codex. Tier-throttled per the platform's Free/Pro window+limit; Free callers hitting the cap see the upgrade envelope rendered to the host.

### Telemetry

- **`AXONFLOW_TELEMETRY=off` is the sole opt-out** for the plugin heartbeat — same single-lever model as the SDKs.
- **Heartbeat payload v1 schema additions**: `telemetry_type: "plugin"`, `endpoint_type` (`localhost | private_network | remote | unknown`), `deployment_mode` (`self_hosted | community_saas | unknown`). Set `AXONFLOW_TRY=1` if your stack proxies a custom hostname into try.getaxonflow.com so heartbeats classify as `community_saas` correctly.

## [1.3.0] - 2026-05-07 — V1 Plugin Pro upgrade-prompt envelope + 5 new MCP tools surfaced

Companion plugin release to AxonFlow agent v7.7.0. Surfaces the V1
Plugin Pro structured upgrade envelope to the operator on Community
SaaS rate-limit hits and documents 5 new agent-callable MCP tools.

### Added

- **V1 Plugin Pro upgrade-prompt envelope handling** in both
 `pre-tool-check.sh` (PreToolUse-equivalent) and `post-tool-audit.sh`
 (PostToolUse-equivalent) hooks. When the agent returns a 429
 (daily-quota) or 403 (graduated / Pro-only) with the structured
 envelope shape, the plugin:
 - Parses `upgrade.wording` + `upgrade.buy_url` and prints a single-line
 nudge to stderr (e.g. `[AxonFlow] Daily limit reached on Free tier
 (200 events). Pro raises this to 2,000/day. Resets at midnight UTC.`).
 Surfaced at most once per UTC day so it doesn't spam every hook.
 - Honours `Retry-After` / `resets_at` by stamping a back-off file at
 `${XDG_CACHE_HOME:-~/.cache}/axonflow/throttle-until`. Subsequent hook
 fires fall open locally without re-hammering the agent until the
 deadline passes. Prevents the silent-retry pattern (581 retries in
 18h pre-envelope) that motivated this work.
- **References to the 5 new agent-callable MCP tools** in the README.
 The agent can answer `"what's my tenant ID?"`, `"what would I get on
 Pro?"`, and related questions directly via:
 - `axonflow_get_tenant_id` — Free + Pro, no gate.
 - `axonflow_list_pro_features` — Free + Pro, locked feature list.
 - `axonflow_request_approval` — Free 1/7d rolling, Pro unlimited.
 - `axonflow_create_tenant_policy` — Free 2 active max, Pro unlimited.
 - `axonflow_get_cost_estimate` — Pro-only, hidden from Free `tools/list`.

 Auto-discovered via the existing MCP HTTP transport — no client-side
 registration needed.

### Changed

- **README "Pro tier license token" section** corrected to the locked V1
 numbers: 2,000 events/day (was 1,000), unlimited custom policies,
 unlimited HITL approvals, and the LLM cost pre-flight feature added.
- **README MCP-tools section** renumbered from "10 MCP tools" to "15 MCP
 tools" to include the new V1 Pro tier-identity / tier-capability tools.
- **`pro-tier-status` skill — prefer the local
 `scripts/recover.sh status` over the MCP tool** for tenant_id / tier
 queries. The local script reads state directly and answers without
 an agent round-trip. Faster, works offline, and works exactly when
 the user typically asks ("the agent isn't reachable, what's my
 tenant ID for Stripe Checkout?"). The MCP tool stays as a
 documented fallback for the rare cases where server-truth matters
 (revocation, clock skew, server-side overrides). Same flip applied
 to claude / cursor sister plugins.

### Internal

- the runtime test bundle — drives a fresh Free-tier
 tenant past the 200/day cap on `try.getaxonflow.com`, asserts the
 plugin's envelope helper prints the locked V1 wording to stderr
 and stamps a throttle deadline.
- Added `tests/test-upgrade-prompt.sh` — 21 unit assertions across 8
 scenarios for every branch of the envelope handler.
- Added `tests/test-skill-status-prefers-local.sh` — 4 content assertions
 locking the local-first SKILL.md ordering in; wired into
 `.github/workflows/test.yml`. The sister `axonflow-claude-plugin`
 ships the runtime proof that the wording flip changes downstream
 LLM behaviour (structurally identical wording across the three
 plugins).

## [1.2.0] - 2026-05-06 — V1 paid Pro tier wire-up + X-Axonflow-Client header

Companion plugin release to platform v7.7.0. Surfaces the V1 SaaS Plugin
Pro tier — license token paste activates Pro features immediately, plus
the agent-side scope-validation header on every governed request via
`.mcp.json`'s `http_headers` block.

### Added

- **`X-Axonflow-Client: codex/<version>` header** on every governed
 agent request. Declared via `.mcp.json`'s `http_headers` block (set up
 by `scripts/install-mcp-with-headers.sh` at install time) and exported
 as `${AXONFLOW_CLIENT_HEADER}` by `pre-tool-check.sh` on every
 hook-invoke. Agents at v7.7.0+ derive request scope from this header
 and reject cross-quadrant token misuse (e.g. a SaaS Plugin Pro token
 paired with an SDK request) at the validator boundary. Older agents
 (pre-v7.7.0) ignore the header and continue to work unchanged.

### Changed

- **`scripts/recover.sh status` tier line now surfaces Pro license expiry date.** The status output's `tier` line parses the JWT `exp` claim from the configured Pro license token and renders one of three shapes: `Pro tier active (expires YYYY-MM-DD, N days remaining)` when active, `Free tier (Pro expired YYYY-MM-DD — visit https://getaxonflow.com/pricing/ to renew)` when the token is on disk but its `exp` has passed (plugin will not forward an expired token), or `Free tier (no AXON- license token configured)` when no token is loaded. Lets users see their renewal date without hitting the agent and catches the lapsed-token state before their next governed call. Display only — JWT signature validation remains the platform's job. Pre-existing `Pro tier active` and `Free tier` substring assertions still hold.
- **`scripts/recover.sh status` now surfaces tenant_id + upgrade URL.** Free-tier users need to find their `tenant_id` (`cs_<uuid>`) to paste into the Stripe Checkout custom field at `getaxonflow.com/pricing/`. The status output now reads `~/.config/axonflow/try-registration.json` (the auto-bootstrap registration file) and prints the tenant_id alongside endpoint + license-token state. Adds an `upgrade` line (default `https://getaxonflow.com/pricing/`, override via `AXONFLOW_UPGRADE_URL`) and copy-paste-ready upgrade instructions. Token still redacted to last 4 chars (no full bearer credential in stdout — see this release).

### Added

- **V1 paid Pro tier — `X-License-Token` wire-up.** When `AXONFLOW_LICENSE_TOKEN` is set in the environment, or `license_token = "AXON-..."` is present in `~/.codex/axonflow.toml`, the plugin forwards the token as the `X-License-Token` HTTP header on every governed request (pre-tool policy check, post-tool audit + scan, and the long-lived MCP session). The agent's plugin-claim middleware validates the token's Ed25519 signature and database row, then enriches the request context with Pro-tier capabilities (longer audit retention, larger payload caps, higher daily quotas). Token absence is the free tier — no header is sent. Tokens that don't carry the canonical `AXON-` prefix are filtered out before the request leaves the plugin so the agent never sees garbage.
- **Credential & license-token recovery surface — `scripts/recover.sh`.** Four sub-flows for users who need to manage credentials without leaving Codex:
 - `request` — POSTs `/api/v1/recover` with the user's email so the agent emails a magic link with a one-time token.
 - `verify` — POSTs `/api/v1/recover/verify` with the pasted token, then atomically persists the returned `tenant_id`, `secret`, `endpoint`, and `email` into `~/.codex/axonflow.toml` (mode `0600`, inside a `0700` parent). An existing `license_token` line is preserved so credential recovery never silently downgrades a Pro-tier user to the free tier.
 - `apply-token` — persists a freshly-issued `AXON-...` Pro-tier license token into the same TOML file.
 - `status` — reports the active endpoint, config file presence, license token presence, and current tier.
 The same script powers two new agent-callable skills (`recover-credentials`, `pro-tier-status`) so Codex can guide a user through the flow when they say "I lost my credentials" or "am I on Pro?". For automation and runtime tests the script also reads `AXONFLOW_RECOVER_EMAIL`, `AXONFLOW_RECOVER_TOKEN`, and `AXONFLOW_LICENSE_TOKEN` from the environment instead of prompting.
- **Runtime E2E coverage** for both surfaces:
 - the runtime test bundle — drives the pre-tool hook against a local capture server and asserts the `X-License-Token` header is sent (env, TOML, env-overrides-TOML, absence, malformed) plus the live agent middleware path when `/health` advertises `plugin_claim_license`.
 - the runtime test bundle — drives `recover.sh` against a local fake recovery agent and asserts the full request → verify → persist → status path, including replay rejection and `license_token` preservation across credential re-recovery.

### Fixed

- **Upgrade-pointer URL aligned with the canonical pricing page.** `AXONFLOW_UPGRADE_URL` default (the URL surfaced by `scripts/recover.sh status` and the `pro-tier-status` skill to free-tier users, plus embedded in the `tier Free tier (Pro expired ... — visit ... to renew)` line) is now `https://getaxonflow.com/pricing/`. The previous default `https://getaxonflow.com/pro` returned 404 — that page was referenced in PRDs but never built. The pricing page already resolves and carries the Plugin Pro $9.99 tier card with the Stripe buy button, so plugin status output now points free-tier users at a working URL. Override via `AXONFLOW_UPGRADE_URL` env var if needed. Same fix landed in companion plugin releases (openclaw-plugin v2.2.0, claude-plugin v1.2.0, cursor-plugin v1.2.0).

## [1.1.0] - 2026-05-04 — 4 read-side governance skills

### Added

- **4 new agent-callable governance skills.** Codex agents can use the
 AxonFlow read-side governance surface directly in conversation:
 `explain-decision`, `list-overrides`, `create-override`, and
 `revoke-override`. Joins the existing `audit-search` skill for full
 read-side parity.

## [1.0.0] - 2026-04-29 — Production, quality, and security hardening — upgrade encouraged

**Upgrade strongly recommended.** Over the past month we've shipped substantial production, quality, and security hardening across the AxonFlow plugin and platform — upgrade to the latest version for a more secure, reliable, and bug-free experience.

**Security highlights from this release cycle:**
- **Plugin cache and credential-file permission hardening** (this release). `~/.config/axonflow/` and `~/.cache/axonflow/` are tightened to mode `0700` on every invocation (was: only set on creation, leaving pre-existing world-readable directories unchanged); `try-registration.json` is written with mode `0600`. Pre-existing world-readable credential files are detected and refused on first load. Documented in [`GHSA-8wrg-fpx5-87f7`](https://github.com/getaxonflow/axonflow-codex-plugin/security/advisories/GHSA-8wrg-fpx5-87f7).
- **Cross-platform bootstrap reliability** (this release). macOS Community-SaaS bootstrap was silently no-op'ing because `flock(1)` is Linux-only; now uses a portable `mkdir`-based atomic lock with stale-lock reclamation, so first-install registration runs on macOS too.
- **Telemetry opt-out reliability** (this release). `DO_NOT_TRACK` was unreliable because Codex CLI itself injects `DO_NOT_TRACK=1` into hook subprocesses regardless of user intent; the canonical opt-out is now `AXONFLOW_TELEMETRY=off`, an AxonFlow-scoped signal hosts can't unilaterally set.

The full set of platform-side security fixes shipped alongside this release — including multi-tenant isolation in MAP execution, cross-tenant audit-log isolation, and SQLi enforcement on the Community SaaS endpoint — is documented in the consolidated platform advisory [`GHSA-9h64-2846-7x7f`](https://github.com/getaxonflow/axonflow/security/advisories/GHSA-9h64-2846-7x7f).

**Reliability and bug-fix highlights:**
- **7-day delivered-heartbeat with stamp-on-success** (this release). Telemetry stamp advances only after the POST returns 2xx, so a transient network failure no longer silences telemetry until the next 7-day window. Concurrent invocations are de-duplicated by an in-flight gate.
- **Mode-clarity canary log line** on every hook init (this release). Stderr emits `[AxonFlow] Connected to AxonFlow at <URL> (mode=...)` and a PR-blocking CI gate asserts the canary matches the actual outbound destination, guarding against silent endpoint drift.
- **PR-blocking install-to-use smoke against the live community stack** (this release). Catches plugin-side regressions against `try.getaxonflow.com` before they reach a user's terminal.

### BREAKING

- **`DO_NOT_TRACK` is no longer honored as an AxonFlow telemetry opt-out.** Use `AXONFLOW_TELEMETRY=off` instead. Host tools and CLIs commonly inject `DO_NOT_TRACK=1` regardless of user intent, which makes it unreliable as a signal.

### Added

- **First-run Community-SaaS bootstrap** — plugin connects to AxonFlow Community SaaS at `https://try.getaxonflow.com` when neither `AXONFLOW_ENDPOINT` nor `AXONFLOW_AUTH` is set. Registers via `/api/v1/register` on first run and persists `{tenant_id, secret, expires_at, endpoint}` to `~/.config/axonflow/try-registration.json` (mode 0600 inside a 0700 directory). Refuses to load a registration file with non-0600 permissions. HTTP 429 → 1-hour backoff. Existing self-hosted installs (`AXONFLOW_ENDPOINT` or `AXONFLOW_AUTH` set) are honoured untouched.
- **Mode-clarity canary** on every hook init: `[AxonFlow] Connected to AxonFlow at <URL> (mode=community-saas|self-hosted)` on stderr. A CI gate parses this canary and asserts it matches the actual outbound destination.
- **One-time setup disclosure** on first Community-SaaS connection. Stamped at `~/.cache/axonflow/codex-plugin-disclosure-shown` so it fires exactly once per install.
- **Plugin/platform version compatibility check** (`scripts/version-check.sh`). Queries the agent's `/health` endpoint and warns if the plugin runtime is below the platform's expected floor. Skippable via `AXONFLOW_PLUGIN_VERSION_CHECK=off`.

### Changed

- **Telemetry switched to a 7-day delivered-heartbeat.** At most one anonymous ping per environment every 7 days, with the stamp advanced only after the POST returns 2xx — a transient network failure doesn't silence telemetry until the next window. Concurrent invocations are de-duplicated by an in-flight gate.

### Fixed

- The `DO_NOT_TRACK=1 is deprecated.` warning is no longer emitted on every hook invocation when `DO_NOT_TRACK=1` is set.
- Telemetry heartbeat now correctly classifies Community-SaaS sessions (was tagged `production` because the bootstrap-injected `AXONFLOW_AUTH` shadowed the resolver, sending `/health` probes to localhost and `platform_version=null` with the wrong `deployment_mode`).
- Bootstrap and heartbeat now run on macOS — `flock(1)` isn't on stock macOS, so the in-flight lock falls back to a `mkdir`-based atomic lock with stale-lock reclamation when `flock` is unavailable.

### Security

- `~/.config/axonflow/` and `~/.cache/axonflow/` permissions tightened to `0700` on every invocation (was: only set on creation via `mkdir -m 0700`, which left existing 0755 dirs unchanged).

## [0.4.2] - 2026-04-22

### Deprecated

- `DO_NOT_TRACK=1` as an AxonFlow telemetry opt-out — scheduled for removal after 2026-05-05 in the next major release. Use `AXONFLOW_TELEMETRY=off` instead. The plugin's `telemetry-ping.sh` emits a one-time stderr warning when `DO_NOT_TRACK=1` is the active control and `AXONFLOW_TELEMETRY=off` is not also set.

## [0.4.1] - 2026-04-19

### Added

- **Smoke E2E scenario** at the e2e test suite — runs
 `pre-tool-check.sh` against a reachable AxonFlow stack and asserts the
 hook exits 2 with `AxonFlow policy violation` + Plugin Batch 1
 richer-context markers on stderr. Exits 0 (`SKIP:`) when no stack is
 reachable.
- **`.github/workflows/smoke-e2e.yml`** — `workflow_dispatch` triggered job running the smoke scenario.
 Requires an operator-supplied endpoint (GitHub-hosted runners have no
 local stack), so not wired to PR events — PR smoke gating needs a
 self-hosted runner with a live stack.

Install-and-use matrix is exercised in the platform integration tests.

## [0.4.0] - 2026-04-18

### Added

- **Richer block reason surfaced to Codex on exec_command blocks.** When
 the AxonFlow platform is v7.1.0+, the stderr message accompanying the
 `exit 2` block now includes `[decision: <id>, risk: <level>, active
 override: <ov>]` or a pointer to the `explain_decision` MCP tool. Older
 platforms see the prior v0.3.0 message — fields are omitted when not
 returned.
- **Access to platform MCP tools** `explain_decision`, `create_override`,
 `delete_override`, `list_overrides` — available via the agent's MCP
 server when connected to a v7.1.0+ platform. Codex's existing `audit-search`
 skill pattern applies analogously for these new tools.

### Compatibility

Companion to platform v7.1.0 and SDKs v5.4.0 / v6.4.0. Back-compatible.

## [0.3.0] - 2026-04-16

### Added

- **Anonymous telemetry ping** on first hook invocation. Sends plugin version, OS, architecture, bash version, and AxonFlow platform version to `checkpoint.getaxonflow.com`. No PII, no tool arguments, no policy data. Fires once per install (stamp file guard at `$HOME/.cache/axonflow/codex-plugin-telemetry-sent`). Opt out with `DO_NOT_TRACK=1` or `AXONFLOW_TELEMETRY=off`.
- **`marketplace.json`** — marketplace metadata file for plugin distribution readiness.

### Fixed

- **UTF-8 safe content truncation.** Write and Edit content extraction now uses character-level `cut -c1-2000` instead of byte-level `head -c 2000`. Prevents splitting multi-byte UTF-8 sequences at the truncation boundary.
- **Consistent curl error reporting.** `post-tool-audit.sh` now uses `-sS` (silent + show errors) matching `pre-tool-check.sh`.
- **Corrected "Cursor" references in comments** — 5 copy-paste errors from the Cursor plugin that referenced "Cursor" instead of "Codex" in pre-tool-check.sh, post-tool-audit.sh, and mcp-auth-headers.sh.

### Changed

- **Hook timeout increased from 10s to 15s.** Provides sufficient buffer above the 8s default curl timeout for bash overhead and telemetry.

### Security

- Updated SECURITY.md timestamp to April 2026.

## [0.2.1] - 2026-04-10

### Added

- **Decision-matrix regression tests** for the v0.2.0 hook fail-open/fail-closed behavior. The v0.2.0 release only added a single stderr-string assertion update; the 5 new branches introduced (curl timeout, empty body, -32603, -32700, -32601, -32602, unknown code) were completely untested. This release adds mock-server cases for every branch so the decision matrix is now covered end-to-end.

## [0.2.0] - 2026-04-08

### Changed

- **Hook fail-open/fail-closed hardening.** `scripts/pre-tool-check.sh` now distinguishes curl exit code (network failure) from HTTP success with an error body. Fail-closed (exit 2, block tool) only on operator-fixable JSON-RPC errors: auth failures (-32001), method-not-found (-32601), and invalid-params (-32602). Fail-open (exit 0, allow) on everything else: curl timeouts/DNS failures/connection refused, empty response, server-internal errors (-32603), parse errors (-32700), and unknown error codes. Prevents transient governance infrastructure issues from blocking legitimate dev workflows while still catching broken configurations.

### Added

- **`scripts/uninstall.sh` cleanup helper.** Codex CLI's built-in `/plugins` uninstall only removes the registration from `~/.codex/config.toml` and leaves the local-source plugin cache directory on disk. The new helper cleans up `~/.codex/plugins/cache/axonflow-local/`, `~/.codex/plugins/cache/axonflow-codex-plugin/`, and `~/.codex/plugins/installed/axonflow-codex-plugin/`. Supports `--dry-run`. Surfaces but does not modify `~/.codex/config.toml` or `~/.codex/hooks.json` (user-owned configuration).

### Security

- Pinned all GitHub Actions to immutable commit SHAs to prevent supply chain attacks.
- Added Dependabot configuration for weekly GitHub Actions updates.

## [0.1.0] - 2026-04-06

### Added

- `AXONFLOW_TIMEOUT_SECONDS` environment variable to tune Codex hook HTTP timeouts for remote or high-latency AxonFlow deployments.
- Plugin logo for marketplace and directory listings.
- `SECURITY.md` with plugin-specific vulnerability reporting guidance.
- Hybrid governance model: enforcement via hooks for terminal tool calls (`Bash`, `exec_command`, `shell`), advisory via skills for other tools
- PreToolUse hook: evaluates terminal tool calls (`Bash`, `exec_command`, `shell`) against AxonFlow policies before execution (exit code 2 = block)
- PostToolUse hook: records terminal tool executions in the audit trail and scans output for PII/secrets
- MCP server integration with 6 governance tools: `check_policy`, `check_output`, `audit_tool_call`, `list_policies`, `get_policy_stats`, `search_audit_events`
- 6 governance skills for advisory governance: pre-execute-check, post-execute-audit, pii-scan, governance-status, audit-search, policy-list
- Skills support implicit activation when task matches skill description
- PII write detection via improved skill descriptions — skills instruct agent to call `check_output` before file writes
- Fail-open on network failure, fail-closed on auth/config errors
- Regression tests with mock MCP server (`tests/test-hooks.sh`, 22 tests)
- CI workflow: shellcheck, syntax check, regression tests, plugin structure validation
- E2E testing playbook with 10 verified tests

### Changed

- README now removes the old `CODEX_PLUGIN_ROOT` setup step and clarifies that the Codex plugin itself does not send direct telemetry pings.

### Configuration

- `AXONFLOW_ENDPOINT` — AxonFlow Agent URL (default: `http://localhost:8080`)
- `AXONFLOW_AUTH` — Base64-encoded `clientId:clientSecret` for Basic auth
- `AXONFLOW_TIMEOUT_SECONDS` — optional override for hook HTTP timeouts
- MCP server configured in `~/.codex/config.toml` (TOML format, not `.mcp.json`)
- Hooks placed at `~/.codex/hooks.json` (not inside the plugin directory)
- Hooks feature must be enabled: `[features] codex_hooks = true` in `config.toml`
- Plugin discovered via `$CWD/.agents/plugins/marketplace.json`, installed via `/plugins`

### Architecture

| Governance Type | Tool | Mechanism |
|---|---|---|
| Enforcement | `Bash`, `exec_command`, `shell` | PreToolUse hook (exit code 2 = block) |
| Advisory | Write, Edit, MCP tools | Skills instruct agent to call `check_policy` |
| Audit | All governed tools | PostToolUse hook for terminal tools + skills for others |
