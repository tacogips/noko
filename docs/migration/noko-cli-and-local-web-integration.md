# CLI lifecycle, direct execution and local web integration

Integration design for the `nkjoined60` multi-feature merge on base `87cbcbecb68fb2b2d8bfdde80cfe48f0178a1534`, combining `nkjoined58` with `nkconsent55`, `nkdirect48`, `nkregister48`, `nkcontainer48`, `nkaccounts48`, `nksettings48`, and `nkdevice48`. Implementation and test reconciliation wait for explicit approval from an independent Neon design review.

## Anchors and scope

* Conflict handoff index and preserved source diffs: `ODIN-HANDOFF-conflicts-index.md`, `ODIN-HANDOFF-conflicts-1.md`, and `ODIN-HANDOFF-conflicts-2.md` (including branches skipped by the merge harness after the first conflict on a file: `nksettings48` and `nkdevice48` in `odin/webcli/webcli_darwin.odin`, `nkdevice48` in `odin/webhost/serve_darwin.odin`, and `nkdirect48` in `odin/cmd/noko/main_test.odin`).
* Existing migration and package rules: `AGENTS.md`, `.agents/skills/odin-package-design/SKILL.md`, `docs/migration/noko-legacy-web-auth-accounts.md`, `docs/migration/noko-legacy-web-settings.md`, and `docs/migration/noko-legacy-web-auth-device.md`.
* Package and vendor boundaries: keep `odin/localweb`, `odin/webauth`, `odin/webauth/local`, `odin/websettings`, `odin/websettings/local`, `odin/webdevice`, `odin/webdevice/local`, `odin/webcli/paths_darwin.odin`, `odin/cmd/noko/main.odin`, `vendor/soko`, `vendor/miko`, `vendor/hako`, `vendor/odin-graphql`, and all Lean/Quint proof artifacts untouched.

After independent Neon design approval, implementation may edit **only** these files (plus this design document):

1. `odin/cmd/noko/service_serve.odin` (reserve the three newly integrated top-level CLI entry points `"run"`, `"setup"`, and `"workflow-call"`)
2. `odin/cmd/noko/service_serve_test.odin` (regression checks for `"run"`, `"setup"`, and `"workflow-call"` dispatch ownership and actual `servicemanifest` refusal behavior)
3. Earlier reconciled multi-feature merge files — keep as-is unless tests show a defect:
   * `odin/cmd/noko/lifecycle_darwin.odin` (conflict reconciliation: `nkjoined58` + `nkregister48`)
   * `odin/cmd/noko/main_test.odin` (conflict reconciliation: `nkjoined58` + `nkdirect48`)
   * `odin/webcli/webcli_darwin.odin` (conflict reconciliation: `nkjoined58` + `nkaccounts48` + skipped `nksettings48` + skipped `nkdevice48`)
   * `odin/webhost/serve_darwin.odin` (conflict reconciliation: `nkjoined58` + `nkaccounts48` + `nksettings48` + skipped `nkdevice48`)
   * Regression test files:
     * `odin/cmd/noko/lifecycle_darwin_test.odin`
     * `odin/webcli/webcli_test.odin`
     * `odin/webhost/wire_test.odin`
     * `odin/webhost/bootstrap_test.odin` (leave unchanged unless a concrete bootstrap regression is needed; none of `auth`, `settings`, or `device` alter `lw.Mounts` or `reported_mounts`)

No other files, repository operations, real user data, credentials, network calls, or outside activities are permitted.

## Automatically merged CLI routes in `odin/cmd/noko/main.odin`

`odin/cmd/noko/main.odin` merged cleanly without conflict markers (`ODIN-HANDOFF-conflicts-1.md` lines 209–939) and stays untouched:

1. **Direct workflow execution (`nkdirect48`, lines 888–909):** exact `args[1] == "run"` (`direct_run_main(args[2:])`) and `args[1] == "workflow-call"` (`workflow_call_main(args[2:])`) each appear once after `call-step` and ahead of `aicli.process_main(args)`. Neither falls through to agent routing.
2. **Container storage and setup (`nkcontainer48`, lines 910–939):** exact `storage container` (`container_storage_main(args[3:])`) precedes `storage` (`storagecli.run`), and exact `setup container` (`container_setup_main(args[3:])`) precedes `aicli.process_main(args)`, both with `flowrun.native_ignore_sigpipe()`.
3. **Workflow lifecycle hook:** `len(args) >= 3 && args[1] == "workflow" && lifecycle_selected(args[2:])` dispatches to `lifecycle_main(args[2:])` after `workflow run`, `workflow review-run`, `workflow validate`, and `workflow catalog`, and ahead of `workflow_definition_unsupported`, `workflow manifest validate`, `workflow checkout|create`, and `flowgraph.process_main`.

## Collision 1: `odin/cmd/noko/lifecycle_darwin.odin`

Sources: `nkjoined58` (`ODIN-HANDOFF-conflicts-1.md` lines 1–183) and `nkregister48` (lines 184–208).

### Reconciliation

1. **`lifecycle_selected(args: []string) -> bool`:** preserve all exact words from both branches without mutual shadowing:
   * `case "activate", "deactivate", "consolidate", "versions", "register", "self-improve": return true`
   * `case "version": return len(args) >= 2` (retains `nkjoined58`'s rule that bare `version` is not claimed while `version <subcommand>` delegates to `definition_cli_main`)
   * `case "definition":` retain `if len(args) < 2 { return false }`, `if _, history := dc.definition_action(args[1]); history { return true }`, and `return args[1] == "serve" || args[1] == "update-prompt" || args[1] == "undo" || args[1] == "redo" || args[1] == "prune" || args[1] == "purge-history"`.
2. **`lifecycle_main(args: []string) -> int`:** preserve every dispatch branch:
   * `case "activate", "deactivate": return activation_main(args)`
   * `case "consolidate": return consolidate_main(args[1:])`
   * `case "versions", "version": return definition_cli_main(args)`
   * `case "register": return workflow_register_main(args[1:])`
   * `case "self-improve": return workflow_self_improve_main(args[1:])`
   * Followed by `dc.definition_action(args[1])` -> `definition_cli_main(args)`, `args[1] == "serve"` -> `definition_serve_main(args[2:])`, `args[1] == "prune" || args[1] == "purge-history"` -> `retention_main(args[1:])`, and `definition_main(args[1:])`.
3. **Unchanged lifecycle serve host:** keep `LIFECYCLE_SERVE_USAGE`, `lifecycle_serve_parse`, `Lifecycle_Server`, `lifecycle_execute_proc`, and `lifecycle_serve_main` verbatim from `nkjoined58`.

### Regression coverage (`odin/cmd/noko/lifecycle_darwin_test.odin`)

Keep `lifecycle_dispatch_takes_register_and_self_improve_exactly` and its exact `@(test)` identity intact (note `tests/workflow_register/gate.py` selects `HOST_TESTS` by name). Inside it (or via a `@(private = "file")` helper called from it so test counts stay exact), verify that `nkjoined58`'s `versions`, `version list` (and `!lifecycle_selected({"version"})`), and `definition` history actions remain selected alongside `register` and `self-improve`.

## Collision 2: `odin/cmd/noko/main_test.odin`

Sources: `nkjoined58` (`ODIN-HANDOFF-conflicts-1.md` lines 940–970) and `nkdirect48` (lines 971–996). Both branches created `odin/cmd/noko/main_test.odin` independently from `HEAD` where it did not exist, so the merge harness preserved `nkjoined58` and skipped `nkdirect48`.

### Reconciliation

Keep all three `@(test)` procedures verbatim in `package main` with imports `"core:strings"`, `"core:testing"`, and `loopcli "../../loopcli"`:

1. `loop_ops_words_stay_outside_loop_reads` (`nkjoined58`)
2. `plugin_exec_words_route_only_acquisition_verbs` (`nkjoined58`)
3. `direct_routes_precede_the_agent_fallback` (`nkdirect48`): verifies via `#load("main.odin", string)` that `len(args) >= 2 && args[1] == "run" {` and `len(args) >= 2 && args[1] == "workflow-call" {` each occur exactly once and precede `aicli.process_main(args)`.

Do not rename any test or weaken any assertion.

## Collision 3: `odin/webcli/webcli_darwin.odin`

Sources: `nkjoined58` (`ODIN-HANDOFF-conflicts-1.md` lines 997–1494), `nkaccounts48` (`ODIN-HANDOFF-conflicts-2.md` lines 1–85), and the two skipped branches `nksettings48` (lines 86–135) and `nkdevice48` (lines 136–179).

### Reconciliation

1. **Imports:** keep all `nkjoined58` imports plus `import au "../authusers"` (`nkaccounts48`).
2. **`HELP` text:** keep both `nkjoined58`'s `--graphql-public` continuation lines (`--graphql-catalog`, `--graphql-catalog-config`, `--profile-dir ROOT [--graphql-config ...] [--graphql-provider ...]`) and `nkaccounts48`'s `noko serve --auth-root ROOT --auth-origin ORIGIN [--port PORT]` line and passkey availability note (`Passkey sign-in stays unavailable unless --auth-root and --auth-origin are both given.`).
3. **`Request` struct:** retain all `nkjoined58` fields (`graphql_catalog`, `graphql_catalog_config`, `graphql_config`, `graphql_config_count`, `graphql_provider`, `graphql_provider_count`) and add `auth: webhost.Auth_Config` (`nkaccounts48`, borrowing `argv`, zero when not opted in).
4. **`parse(tail: []string)`:**
   * Retain `--before-snapshot` refusal, `config_operand` (`--directory`, `--storage`, `--instance`, `--workflow`, `--source-identity`, `--workdir`), `provider_operand` (`--actor`, `--expected-revision`), and `--graphql-config`, `--graphql-provider`, `--graphql-catalog`, `--graphql-catalog-config`.
   * Add `case "--auth-root", "--auth-origin":` to value-taking flags.
   * Handle `--auth-root` (refuse duplicate, require `ins.path_ok(value)`) and `--auth-origin` (refuse duplicate, require `au.parse_origin(value)`).
   * Keep the pairing check `(request.auth.root != "") != (request.auth.origin != "")` -> `"--auth-root and --auth-origin are used together"` alongside all existing store, editor, console, and GraphQL validation checks.
   * Standalone and combined uses: `--auth-root`/`--auth-origin` compose independently with `--graphql-public`, `--graphql-catalog`/`--graphql-catalog-config`, `--profile-dir`/`--graphql-config`/`--graphql-provider`, `--store`/`--scope`, `--editor-root`, and `--console-source`; each feature retains its own exact refusal messages and defaults when omitted.
5. **Environment opt-in helpers (skipped branches):**
   * Add `settings_config :: proc(profile: string) -> (settings: webhost.Settings, ok: bool)` (`nksettings48`) reading `NOKO_SETTINGS_PROFILE` and `NOKO_SETTINGS_WRITE_PROFILE` (must equal `profile`; write requires read enabled).
   * Add `device_config :: proc() -> (root: string, ok: bool)` (`nkdevice48`) reading `NOKO_DEVICE_AUTH_ROOT` (absent -> `"", true`; present -> `ins.path_ok(root)`).
6. **`run_host(home: string, request: Request) -> int`:**
   * Validate all pure env opt-ins before any file I/O (`open_writes`, `session_root_ok`, `catalog_roots_ok`, `adapter.open`):
     1. `settings, chosen := settings_config(request.profile)` -> exit `2` `"key settings must name the selected profile"`
     2. `device_root, rooted := device_config()` -> exit `2` `"NOKO_DEVICE_AUTH_ROOT must be an absolute directory"`
     3. `workers, selected := workers_config(request.profile)` -> exit `2` `"worker settings must name the selected profile"`
   * Preserve all `nkjoined58` writer, console, session-root, catalog-root, and GraphQL adapter setup unchanged.
   * Call `webhost.serve` passing all three new optional parameters in exact signature order: `request.auth`, `settings`, `device_root` (this is the sole caller of `webhost.serve` in the repository).
   * Map all three new `webhost.Serve_Error` variants to exit `1` with their exact messages:
     * `.Auth`: `"cannot open the passkey store"`
     * `.Settings`: `"cannot open the private settings store"`
     * `.Device`: `"cannot open the device authorization store"`

### Regression coverage (`odin/webcli/webcli_test.odin`)

Because downstream gates list `webcli` `@(test)` names explicitly (see `webcli_test.odin` lines 90–91), preserve every existing `@(test)` name and count. Call a `@(private = "file")` helper from `configuration_grant_needs_one_absolute_root` verifying:

* Combined parsing of `--auth-root` + `--auth-origin` together with `--graphql-public`, `--graphql-catalog`, `--graphql-catalog-config`, `--profile-dir`, `--graphql-config`, and `--graphql-provider` preserves every field.
* Refusals stay enforced in combined invocations (e.g., `--graphql-public` with unpaired `--auth-root`, or valid `--auth-root`/`--auth-origin` with unpaired `--graphql-catalog`).
* `HELP` documents both `--graphql-catalog` / `--graphql-config` / `--graphql-provider` and `--auth-root` / `--auth-origin`.

## Collision 4: `odin/webhost/serve_darwin.odin`

Sources: `nkjoined58` (`ODIN-HANDOFF-conflicts-2.md` lines 180–996), `nkaccounts48` (lines 997–1154), `nksettings48` (lines 1155–1264), and skipped `nkdevice48` (lines 1265–1418).

### Reconciliation of types and error mapping

1. **`Serve_Error`:** retain all `nkjoined58` variants and include all three new variants:
   * `Auth` (passkey store or session database cannot be opened)
   * `Settings` (private settings store cannot be opened)
   * `Device` (device authorization store cannot be opened)
2. **`Connection`:** retain all existing fields and include:
   * `auth_route: lw.Auth_Route`, `session: [lw.AUTH_TOKEN_BYTES]u8`, `has_session: bool` (`nkaccounts48`)
   * `settings_route: lw.Settings_Route` (`nksettings48`)
   * `device: lw.Device_Route` (`nkdevice48`)
   At most one of `syntax`, `write`, `editor_route`, `worker_route`, `settings_route`, `auth_route`, `graphql`, and `device` is selected per connection.
3. **`Host`:** retain all existing fields and include:
   * `auth: ^wl.Service` (`nil` without opt-in)
   * `settings: Settings_Host`
   * `device: ^Device_Host` (`nil` without opt-in)
4. **`stage_reply`:** preserve `set_cookie := ""` (`nkaccounts48`) forwarded to `render_response(out, reply, false, set_cookie)`. All existing callers (console, editor, settings) omit `set_cookie` and get `""`.

### Reconciliation of admission, body framing, and dispatch

1. **Critical combined-mount interaction in `admit_head` (`auth` + `device`):**
   * In `odin/localweb/auth_routes.odin`, `lw.auth_admit` claims the entire `/api/v1/auth/...` subtree and maps the four `/api/v1/auth/device/{start,info,poll,cancel}` paths to `Auth_Route.None` -> `503 service_unavailable`.
   * In `odin/localweb/device_routes.odin`, `lw.admit` classifies those paths as `Auth_Unavailable`, and `serve_darwin.odin` refines exact raw targets via `device_gate` -> `lw.device_route` + `lw.device_admit`.
   * If `host.auth != nil` called `lw.auth_admit` unconditionally when `host.device != nil`, `auth_admit` would intercept and return `503 service_unavailable` for all four device routes, shadowing `host.device`!
   * **Design rule:** introduce a small pure helper:
     ```odin
     @(private)
     auth_path_claimed :: proc(host: ^Host, target: string) -> bool {
         return host.auth != nil && (host.device == nil || lw.device_route(target) == .None)
     }
     ```
     Use `if auth_path_claimed(host, head.target)` before calling `lw.auth_admit` / `admit_auth`.
   * **Exact behavior matrix across all four mount combinations:**
     * `auth == nil, device == nil`: baseline `lw.admit` -> `503 service_unavailable` for all known auth/device paths.
     * `auth != nil, device == nil`: `auth_path_claimed` is `true` -> `lw.auth_admit` handles the 6 account routes and returns `503` for device paths and `404` for unknown `/api/v1/auth/*` (identical to `nkaccounts48`).
     * `auth == nil, device != nil`: `auth_path_claimed` is `false` -> `lw.admit` settles peer/Host/size/browser headers and returns `Auth_Unavailable` -> `device_gate` handles the 4 exact device routes and leaves the 6 account routes and non-exact device paths at `503` (identical to `nkdevice48`).
     * `auth != nil, device != nil`: the 6 account routes and unknown/non-exact `/api/v1/auth/*` paths have `lw.device_route(head.target) == .None`, so `auth_path_claimed` is `true` and `lw.auth_admit` handles them; the 4 exact device targets (`/api/v1/auth/device/{start,info,poll,cancel}`) have `lw.device_route(head.target) != .None`, so `auth_path_claimed` is `false`, letting `lw.admit` run and then `if admitted.action == .Auth_Unavailable && host.device != nil && device_gate(host, c, &head, gate) {return true}` handle them with full device admission and error envelopes.
   * Keep `send_continue(c, &head, end)` (`nkaccounts48`) after `device_gate` and before `consume_body`.
2. **`select_operation` (`nksettings48`):**
   * After console reads, instance writes, editor, and workers, if `host.settings.config.enabled`, match `c.settings_route = lw.settings_route(head.method, head.target)` and call `settings_gate(host, c, head, gate)`. Settings paths (`/api/v1/settings/...`) are disjoint from all other API route families.
3. **`consume_body`, `refuse_body`, and `advance`:**
   * Combine all branch flags:
     ```odin
     strict := c.editor_route.op != .None || c.graphql || c.auth_route != .None || c.device != .None
     retain := c.write || strict || c.worker_route != .None || c.settings_route != .None
     ```
   * Add `refuse_body(c: ^Connection)` (`nkdevice48`): when `c.device != .None`, calls `device_refuse(c, .Invalid_Request)` (producing the legacy auth error envelope `{"error":{"code":"invalid_request","message":"invalid_request"}}`); otherwise calls `respond(c, gate_reply(400, INVALID_BODY))` (preserving `nkjoined58`, `nkaccounts48`, and `nksettings48`).
   * Use `refuse_body(c)` on chunked `.Done` with `strict && c.chunk.surplus`, chunked `.Invalid`, non-chunked `strict && u64(len(data)) > c.remaining`, and `.Body` socket read error/EOF in `advance`. Keep `.Too_Large` -> `refuse(c, .Body_Too_Large)`.
4. **`dispatch`:**
   * Route in mutually exclusive order: `c.auth_route != .None` (`auth_reply`), `c.device != .None` (`device_handle`), `c.graphql` (`graphql_answer`), `c.syntax != .Other` (`console_reply`), `c.write` (`dispatch_write`), `c.editor_route.op != .None` (`editor_reply`), `c.settings_route != .None` (`settings_answer`), `c.worker_route != .None` (`workers_reply`), then overview/bootstrap/static replies.

### Reconciliation of `serve` signature, ownership, and teardown order

1. **Signature:** keep all existing defaults and append in order:
   ```odin
   auth := Auth_Config{},
   settings := Settings{},
   device_root := "", // borrowed for the whole call, empty without a mount
   ```
2. **Entry validation (before signals/bind):**
   * Retain `mounted_graphql` ownership (`defer graphql_close(&mounted_graphql, allocator)`).
   * Retain `announce`, `profile`, `graphql.limit`, and `store.root` checks (`return .State`).
   * Add `if device_root != "" && !ins.path_ok(device_root) {return .Device}` (`nkdevice48`).
3. **Pre-bind mounts (independent of bound port):**
   * `console_load` -> `.Console`
   * `wc.open` -> `.Configuration`
   * `accounts: ^wl.Service; defer wl.close(accounts)` -> if `auth.root != ""`, `wl.open(auth.root, auth.origin, allocator = allocator)` -> `.Auth`
4. **Bind and state directory:**
   * `transport.listen(int(requested))`, loopback/port verification, `open_scope`, `open_state_dir`, `mint_token` for CSRF and probe bearer.
   * Initialize `host` with `auth = accounts`.
5. **Control socket and owner-scoped mounts:**
   * Require `control_open(&control, state, profile)` whenever `store.root != "" || workers.enabled || settings.enabled` (`return .Control`, `defer control_close(&control)`).
   * Mount `editor` (`defer editor_close(host.editor)`), `workers` (`defer ww.destroy(&host.workers.pool)`), and `settings` (`host.settings = {config = settings, port = host.port, control = &control}`; `if settings.enabled && !settings_mount(&host.settings, state, profile) {return .Settings}`).
   * Mount `device` after bind so `host.port` pins its origin:
     ```odin
     if device_root != "" {
         mounted: bool
         host.device, mounted = device_open(device_root, host.port, allocator)
         if !mounted {return .Device}
     }
     defer device_close(host.device)
     ```
6. **Ordered teardown before `unpublish` (and leak-free on early returns):**
   * After `serve_loop` returns: cancel/join `writes.stop`, `editor_close(host.editor); host.editor = nil`, `ww.destroy(&host.workers.pool)`, `control_close(&control)`, `graphql_close(&mounted_graphql, allocator); host.graphql.ctx = nil`, `device_close(host.device); host.device = nil`, and `wl.close(accounts); accounts = nil; host.auth = nil` (both `device_close(nil)` and `wl.close(nil)` are no-ops, so their `defer`s remain safe on every early return and never double-free).
   * Then `unpublish(state, transmute([]u8)record)` while the listener socket is still bound; remaining `defer`s wipe tokens/buffers, close `state`, and close `listener`.

### Regression coverage (`odin/webhost/wire_test.odin`)

Preserve all existing `@(test)` names and assertions in `odin/webhost/wire_test.odin` (including `410 Gone`, `Set-Cookie`, and `429 Too Many Requests` in `responses_carry_exact_hardening_headers`). Call a `@(private = "file")` helper from `responses_carry_exact_hardening_headers` testing `auth_path_claimed(&host, target)` across all four mount combinations (`auth`/`device` nil vs non-nil, using local stack sentinel structs without I/O or allocation) for account routes (`/api/v1/auth/status`, `/api/v1/auth/login/options`, `/api/v1/auth/logout`), exact device routes (`/api/v1/auth/device/{start,info,poll,cancel}`), non-exact device paths (`/api/v1/auth/device/start?x=1`, `/api/v1/auth/device/start/`), and unknown auth paths (`/api/v1/auth/unknown`).

## Service reservation blocker: `odin/cmd/noko/service_serve.odin` and `odin/cmd/noko/service_serve_test.odin`

The previous merged snapshot guard and 42 of 43 preflight checks passed. The single remaining preflight (`SERVICE_RESERVED` coverage against `odin/cmd/noko/main.odin`) identified three newly integrated public CLI entry points missing from `SERVICE_RESERVED` in `odin/cmd/noko/service_serve.odin`:

* `"run"` (`nkdirect48`, `args[1] == "run"` -> `direct_run_main(args[2:])`)
* `"setup"` (`nkcontainer48`, `args[1] == "setup" && args[2] == "container"` -> `container_setup_main(args[3:])`)
* `"workflow-call"` (`nkdirect48`, `args[1] == "workflow-call"` -> `workflow_call_main(args[2:])`)

Without reserving these three words, a local or package plugin manifest could declare a workflow, command, or alias colliding with a shipped public CLI entry point.

### Reconciliation (`odin/cmd/noko/service_serve.odin`)

1. Insert `"run"`, `"setup"`, and `"workflow-call"` into `@(rodata) SERVICE_RESERVED` in strict lexicographical order:
   * `"run"` between `"rrun"` and `"sandbox"`
   * `"setup"` between `"session"` and `"specialist"`
   * `"workflow-call"` after `"workflow"`
2. Preserve all 49 existing reserved words verbatim (including `"gc"`, `"quota"`, and every reserved word from `nkcentral35`, `nkgcplan`, `nkadmit35`, and `nkjoined58`), yielding 52 strictly ascending, unique entries (covering all 51 top-level `args[1] == "..."` dispatch words in `odin/cmd/noko/main.odin` plus legacy `"quota"`), within the existing `sm.MAX_LIST` (`64`) budget.
3. Leave `SERVICE_SERVE_USAGE`, `SERVICE_ROOT_MAX`, `SERVICE_SERVE_RUN_NS`, `SERVICE_SERVE_BACKSTOP_SECONDS`, `Service_Serve_Options`, `service_serve_parse`, and `service_serve_main` unchanged.

### Regression coverage (`odin/cmd/noko/service_serve_test.odin`)

1. Keep all 7 existing `@(test)` procedures, names, and assertions verbatim (including `expect_reserved_words`, `add_dispatch_words`, `add_registry_words`, `sm.MAX_LIST` limit check, strict ordering and uniqueness checks, and the Darwin `expect_reservation_refusals` hook).
2. Add a portable `@(test)` procedure `service_reserved_blocks_integrated_cli_entry_points` (zero disk I/O, zero platform-specific imports, leak-free under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`) that:
   * Verifies `"run"`, `"setup"`, and `"workflow-call"` are genuine routed top-level commands extracted from `MAIN_SOURCE` by `add_dispatch_words` and each appears exactly once in `SERVICE_RESERVED`.
   * Exercises actual `servicemanifest` service loading and compilation (`sm.load` and `sm.open_service`) over an offline in-memory `sm.Fs` passing `SERVICE_RESERVED[:]`:
     * Positive control (`command = "collect"`, `alias = "gather"`, `workflow = "tidy"`): `sm.load` returns `.None`, host pin digest is derived via `sm.source_digest_of`, and `sm.open_service` succeeds with `err == .None` and `detail == .None` (released with `sm.close_service`).
     * For each of `"run"`, `"setup"`, and `"workflow-call"`:
       * Plugin command name collision: `sm.open_service` refuses with `err == .Compile` and `detail == .Reserved_Alias`.
       * Plugin alias collision: `sm.open_service` refuses with `err == .Compile` and `detail == .Reserved_Alias`.
       * Plugin workflow name collision: `sm.open_service` refuses at load with `err == .Duplicate` and `detail == .None`.

## Verification ownership

The verify step owns all expensive gates:

* Combination receipt, 2638-path inventory, conflict-marker, Python AST, Odin `@(test)` preservation, and CLI command-word verification for `nkjoined60` with allowlist `["odin/webcli/webcli_test.odin","odin/webhost/bootstrap_test.odin","odin/webhost/wire_test.odin","odin/cmd/noko/lifecycle_darwin_test.odin","odin/cmd/noko/service_serve.odin","odin/cmd/noko/service_serve_test.odin"]` and design doc `docs/migration/noko-cli-and-local-web-integration.md`.
* Signed-off loopback TLS transport manifest receipt (`tests/provider_transport/loopback_tls/adapter-manifest.json`).
* All 43 preflight checks (including `git diff --check`, `Operation`/`Group` enum union, `SERVICE_RESERVED` coverage, `mise.toml` task closure, and Odin/Quint/Lean verification for `directrun`, `workflowregister`, `containerops`, `authcli`/`authusers`/`webauth`, `websettings`, and `webdevice`).
* Counted unfiltered `odin/cmd/noko`, `odin/webcli`, and `odin/webhost` test runs with `-vet` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, plus `odin/runhost` session report tests.
* Full process gates follow separately.

Independent Neon review approves this design before implementation and verifies the reconciled implementation and tests against `ODIN-HANDOFF-conflicts-index.md`, `ODIN-HANDOFF-conflicts-1.md`, `ODIN-HANDOFF-conflicts-2.md`, and live combined/standalone behavior.
