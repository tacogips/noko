# Model discovery and defaults without hardcoded names

Implemented on base a4aa147. Results and open items are in section 16.
User decision 2026-12-24: production Noko contains no model name. Default
names come from the network into a private config file, every agent accepts a
custom model, and a failed fetch falls back to the last stored value.

This supersedes the "Fixed choices deliberately limit authority" policy and
the leaf contents in `noko-fixed-profile-catalog.md`, and the fixed defaults
in `noko-model-list-and-show.md` and `noko-public-configuration-and-models.md`.
Other rules in those documents stay.

## 1. Verified gap

A scan of string literals in `odin/**/*.odin`, without tests, replays and
consumers, gives this complete list.

| Location | Current state |
| --- | --- |
| `odin/profilemodels/models.odin:7-9` | Three visible names. Source of all aliases below |
| `odin/modelswitch/profile.odin:53-55,70-72` | Aliases, used as `Profile_Spec.model` of claude, codex, agy |
| `odin/flowrun/standalone.odin:14-15,83-86` | Standalone Codex and Antigravity accept only that one name |
| `odin/providers/catalog.odin:73-80,231` | `driver_default` feeds every "built-in" row of `model list`, `provider list`, GraphQL `modelCatalog` and the web console |
| `odin/modelcatalog/runtime.odin:98` | The absent assistant pair selects the Claude name |
| `odin/configadmin/configadmin.odin:14,202` | `DEFAULT_MODEL` |
| `odin/research/types.odin:10`, `odin/researchcli/agent_darwin.odin:108` | `MODEL_ID` of the research agent |
| `odin/cmd/noko/direct_run_darwin.odin:30,486` | `DIRECT_MODEL` of `workflow-call` |
| `odin/cmd/noko/call_step_darwin.odin:23,214` | `CALL_STEP_MODEL` of `call-step` |
| `odin/runhost/prompt_parse.odin:160-166` | An omitted prompt-mode model becomes the Claude name |
| `odin/runhost/profile.odin:158`, `model_host_darwin.odin:482` | `PROFILE_HISTORICAL_CLAUDE_MODEL`, compared and displayed |
| `odin/runhost/types.odin:47-48,53-54` | Names in help text, including `opus-5.5` examples |

`odin/agentquota/decode_gemini.odin:14` and `probe.odin:55-56` contain
`gemini-5h` and `gemini-weekly`. They are quota window keys on a wire format
and stay. Harness files under `replay`, `acpreplay` and `consumer` are fixtures.

Model syntax is spelled seven times and is stricter than the drivers need:

| Rule | Refuses today | Limit of pinned Miko (`feda833`) |
| --- | --- | --- |
| `adapter/plan.odin:97` Claude, Codex, Antigravity | `/ @ [ ]` | Claude and Codex the same (`claude/options.odin:102`, `codex/options.odin:134`). Antigravity (ACP) accepts any text |
| `adapter/plan.odin:128` protocol routes | `@ [ ]`, a second slash | ACP accepts any text. Pi needs one slash (`pi_rpc/options.odin:55`) |
| `adapter/plan.odin:168` Cursor CLI | `: / @ [ ]` | The same (`cursor/options.odin:22`) |
| `adapter/plan.odin:377` HTTP | `:` everywhere, so OpenRouter `vendor/name:free` fails | Only Gemini is restricted (`httpturn/requests.odin:79`) |
| `turnprofile/turnprofile.odin:71` | as above | as above |
| `flowrun/decide.odin:62`, `flowplan/local/preflight.odin:26`, `agentpolicy/admission.odin:71` | `/ @ [ ]` | Claude launch |

No code fetches models. `modelcatalog.Source.Reported` exists and has no producer.

## 2. Sources

Read on 2026-12-24. "Confirmed" means that the public page or schema was read
and states the fields used here. No provider or CLI was called for this design.

| Source token | Used by routes | Request | Default declared | Status |
| --- | --- | --- | --- | --- |
| `codex-app-server` | codex | JSON-RPC over stdio: `initialize`, `initialized`, `model/list` | Yes, `isDefault: boolean` per model | Confirmed. Handshake in the [app-server page](https://learn.chatgpt.com/docs/app-server), fields in the generated schemas [Model.ts](https://raw.githubusercontent.com/openai/codex/main/codex-rs/app-server-protocol/schema/typescript/v2/Model.ts), [ModelListResponse.ts](https://raw.githubusercontent.com/openai/codex/main/codex-rs/app-server-protocol/schema/typescript/v2/ModelListResponse.ts) and [ModelListParams.ts](https://raw.githubusercontent.com/openai/codex/main/codex-rs/app-server-protocol/schema/typescript/v2/ModelListParams.ts). Whether it needs a login is not documented |
| `anthropic-models-api` | anthropic, claude-code | `GET https://api.anthropic.com/v1/models?limit=1000`, `Authorization: Bearer KEY`, `anthropic-version: 2026-10-21` | No | Confirmed, [reference](https://platform.claude.com/docs/en/api/models/list). `data[].id`, `has_more` |
| `openai-models-api` | openai | `GET https://api.openai.com/v1/models`, `Authorization: Bearer KEY` | No | Confirmed, [reference](https://developers.openai.com/api/reference/resources/models/methods/list). `data[].id`, `has_more` |
| `gemini-models-api` | gemini | `GET https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000`, `x-goog-api-key: KEY` | No | Fields confirmed, [reference](https://aistudio.google.com/api-reference/models/list-models): `models[].name`, `nextPageToken`. That page shows the key as a query parameter. The header is documented on the same host in the [key guide](https://aistudio.google.com/docs/api-key) for another path. Use the header, because a URL is logged more often. Report this as partly confirmed |
| `openrouter-models-api` | openrouter | `GET https://openrouter.ai/api/v1/models`, no key | No | Confirmed keyless, [reference](https://openrouter.ai/docs/api/api-reference/models/get-models). `data[].id`. Two pages describe different paging fields, so both `has_more: true` and a non-null `links.next` count as partial |
| `models-dev` | claude-code, anthropic, openai, gemini | `GET https://models.dev/api.json`, no key | No | Shape confirmed from the [README](https://github.com/sst/models.dev) and the first part of the document: provider ID, `models`, model ID. About 7.4 MB |

Not used, because no documented machine-readable answer was confirmed:

* Claude Code has no command that lists models ([CLI reference](https://code.claude.com/docs/en/cli-reference)). The documentation describes an account default, not a value a client can read.
* Cursor CLI and Cursor API. The documentation redirected to other hosts and
  was not read. Search excerpts mention `agent models` without an output format.
* `agy models` and `kiro-cli chat --list-models --format json` exist, with no
  documented output. The Pi `get_available_models` RPC is documented without
  a default. Muse has no official listing page that we found.
* OpenCode documents `GET /api/model/default`, but types the answer only as
  `object`, and it needs a running server.

For these routes refresh answers `no_confirmed_source` and starts nothing.
The user sets a default by hand. Section 13 lists them as open.

`isDefault` is the only declared default. All other sources leave the fetched
default unset, whatever the order, dates, aliases or names suggest.

## 3. User journey

```
noko model refresh --route codex --authorize-launch --codex /abs/codex
noko model refresh --route openrouter
noko model refresh --route anthropic --credential-fd 3  3< key
noko model refresh --route claude-code                  # keyless catalogue
noko model list --provider openrouter
noko model default set --route openrouter vendor/name:free
noko model default show [--route R] [--output text|json]
noko model default clear --route openrouter
```

* One route per refresh. `--source TOKEN` is optional. Without it codex uses
  the app server and openrouter its API. claude-code, anthropic, openai and
  gemini use the provider API with `--credential-fd`, otherwise `models-dev`.
  A source and route pair outside the table is usage. A keyless source with
  `--credential-fd` is usage, so a key can never reach it.
* `--credential-fd` follows the existing `ai run` rule: decimal 3 to 65535,
  a private pipe or file, read once, at most 4096 bytes, one trailing LF
  removed, visible ASCII only, wiped after use. No key from argv or config.
* `--test-loopback PORT` replaces scheme, host and port with
  `http://127.0.0.1:PORT` and keeps path and query. It refuses a credential,
  sends the fixed text `loopback-fixture-token` where a key is required and
  stores the source token `test-loopback`.
* Success prints route, source, count, default or `none`, the previous
  default and the new revision, exit 0. If the source declared no default it
  adds the `noko model default set` command. Failure prints one line,
  `noko: error: model: refresh ROUTE: REASON`, nothing on stdout, exit 1.
  Usage is exit 2.
* `default show` prints one row per route: effective model, origin
  (`user`, `fetched` or `none`), user value, fetched value, previous value,
  source, fetch time, list length and file revision.
* There is no automatic refresh. A run never waits for the network, never
  depends on it and never contacts a host the user did not ask for. The stored
  time in `default show` makes an old list visible. A scheduler can call the
  explicit command. This is also the simplest way to have it turned off.

## 4. Config file

`$HOME/.noko/nokoapp/models.conf`, area `approot.Area.App`, mode 0600, one
link, owned by the user, no ACL. Canonical text, one trailing LF:

```
format=noko-models-1
revision=7
route=codex
user=my-model
default=fake-default-1
previous=fake-default-0
source=codex-app-server
fetched=1798070400
model=fake-default-1
model=fake-small-1
```

Routes appear once, in enum order, and only when they hold something. `user`,
`default` and `previous` are optional. `source`, `fetched` and at least one
`model` come together. `default` requires a source and must be one of the
`model` lines. `previous` is the fetched default that was replaced. It changes
only when the fetched default changes. Models keep source order without duplicates.

Bounds: 1024 models per route, 256 bytes per model, 4 MiB per file (raised by
`noko-custom-models.md`), revision
from 1 to 2^63-1. The parser accepts only the bytes that the renderer
produces. Unknown keys, versions, order or trailing data are `corrupt`. A
corrupt file is never repaired, replaced or treated as empty.

An absent file or directory reads as the empty config at revision 0. Reads
create nothing. The first successful write creates the directories through
`approot.open(home, .App, true)`.

## 5. Resolution

One procedure, `modelconfig.resolve`:

1. the explicit model of the call, node or profile
2. the user default of the route
3. the fetched default of the route
4. none

The result carries its origin. An explicit model never reads the config, so a
corrupt file cannot stop such a call. A saved model in a sealed manifest or
record is explicit.

Launch commands get the value at the composition root. Before dispatch
`cmd/noko` calls `modelargs.plan` and `modelargs.fill`, which insert the
resolved value as ordinary options. Parsers, grants, manifests and drivers
then see one explicit model and keep all their agreement checks. The config
file is private to the operator who types the launch command, so inserting
`--grant-model` from it does not widen authority.

| Command form (only with `--authorize-launch`) | Selector and route | Inserted when absent | None allowed |
| --- | --- | --- | --- |
| `ai run` | `--claude` claude-code | `--model` | yes |
| `ai run` | `--codex` codex | `--model` | yes |
| `ai run` | `--cursor`, `--protocol P`, `--http P` | `--model` and `--grant-model`, only if both are absent | no |
| `workflow run`, `run`, `package run`, `package temp-run` and the `workflow package` spelling | `--claude` | `--model` | yes, unless a prompt option is present |
| the same `workflow run` and `run` | `--codex`, `--antigravity` | `--model` | no |
| the same | `--protocol P` | both | no |
| `workflow run` | each `--profile ID EXE ROOT` | `--grant-model` after the triple | no |

* Use the exact verb spelling that `package_store_darwin.odin` parses for the
  temporary run. The prompt options are those that `prompt_any_flag` in
  `odin/runhost/prompt_parse.odin:50` recognizes.
* Insertion is directly after the selector and its value. Scanning stops at
  `--`. If a selector is repeated, or more than one selector is present, or
  only one of `--model` and `--grant-model` is present, insert nothing. The
  owning parser then reports its usual error.
* The scan compares whole tokens. Every parser above refuses a value that
  starts with `-`, so an option word in value position is an error anyway.
  `ai run` also accepts `--name=value`. Use `cliargs.classify` there.
* `workflow-call`, `call-step` and `research` have no model option. They call
  the same resolver for claude-code. They use medium effort and need a model.
* `workflow resume`, `continue`, `reconcile` and `rerun` never get an inserted
  model. Section 6 gives their rule.
* None is refused before any launch with
  `noko: error: model: ROUTE needs a model: pass one, or run noko model refresh --route ROUTE or noko model default set --route ROUTE MODEL`,
  exit 2. For a route without a source name only the second command.

"None allowed" reflects verified driver limits. Claude medium effort needs a
model (`vendor/miko/claude/request.odin:249`). Antigravity needs a grant
(`acp/options.odin:127`). Noko's grants for Cursor, the protocol routes and
HTTP name one exact model. Plain Claude and Codex omit the argument.

## 6. Existing records

* `Profile_Manifest` gets `version: u8`. New manifests are version 2, magic
  `NOKOPRF2`. The layout is unchanged. Version 1 bytes still decode, encode
  back to the same bytes and are never rewritten.
* In both versions every slot, fixed or explicit, takes its model from the
  record. `profile_manifest_model` returns those bytes. The decoder checks
  digest, tuple tags, length and the route's model rule.
* The version rule replaces the visible historical name. A version 1 Claude
  slot whose model has SHA-256
  `c13e66682022f86247ee30b2336ba8d28a498e2b2f683b85dd5290315ceb7949` is a
  read-only historical slot, as today: strict decode refuses it and inspection
  shows the recorded bytes. Version 2 has no historical slots, so the user can
  launch any model, including that one.
* A version 1 run with another recorded model stays resumable.
* On resume `--grant-model` may be absent for claude, codex and agy. The
  sealed model is used and the unchanged fingerprint check decides. A supplied
  model must equal the sealed one. Protocol profiles still require it. A later
  refresh or default change therefore cannot alter an existing run.
* A legacy (non-profile) durable grant keeps "repeat the entire grant". When
  `workflow run --store` with `--claude` got its model from the config, print
  `noko: model: claude-code uses MODEL (ORIGIN default); repeat --model on resume`
  on stderr. A run sealed without a model resumes without one. A prompt-mode
  run sealed by an older binary with an omitted model needs `--model` with the
  recorded name. Its status output is unchanged.
* Configuration records keep their stored vendor and model byte for byte.

## 7. Model syntax

`odin/profilemodels` keeps its file and changes its content. It becomes the
one owner of model syntax. It has no imports and no names.

**Superseded.** The rules, the limit and the route table below describe the
earlier pin. `noko-custom-models.md` sections 4 and 5 are current.

```odin
package profilemodels

MAX_BYTES :: 128

Rule :: enum u8 {
	Open,       // visible ASCII, no leading '-'
	Restricted, // pinned Claude and Codex drivers: [A-Za-z0-9][A-Za-z0-9._:-]*
	Cursor,     // pinned Cursor driver: [A-Za-z0-9][A-Za-z0-9._-]*
	Pi,         // pinned Pi driver: provider/model, one slash, [A-Za-z0-9._:-], no leading '-'
	Segment,    // Gemini request path: [A-Za-z0-9._-]+, not "." or ".."
}

valid :: proc "contextless" (s: string, rule: Rule) -> bool
```

Every rule requires 1 to 128 bytes in 0x21 to 0x7e. This protects argv (NUL,
controls, option injection) and the wire. JSON encoders already escape quotes
and backslashes. No rule normalizes or trims.

| Route | Rule | Extra refusal |
| --- | --- | --- |
| claude-code, codex | Restricted | empty is accepted where section 5 allows none |
| cursor | Cursor | |
| pi-rpc | Pi | |
| antigravity, cursor-acp, kiro-acp | Open | |
| opencode-acp, muse-acp | Open | `opencode` and `muse` on their own route: Miko treats them as "no model" (`acp/options.odin:82`) |
| openai, anthropic, openrouter, cursor-api | Open | |
| gemini | Segment | |

Keep every existing procedure name and make its body call `valid`. The strings
that Restricted, Cursor, Pi and Segment refuse are real for some users, for
example `[1m]` suffixes, Bedrock ARNs and Vertex `@` versions. They stay open
because the pinned driver refuses them. Exact Miko changes for a later pin:

1. `claude/options.odin:103` and `codex/options.odin:135`: punctuation
   `"._:-"` becomes `"._:-/@[]"`.
2. `cursor/options.odin:22`: `NAME_PUNCT` becomes `"._-:/@[]=,"` for models
   only. Session IDs keep the old set. `resolve_effort` must return a model
   with `[` unchanged. Its `gpt-5.5` and `composer-` cases (lines 196 and 179)
   are model names inside the vendor tree and should go in the same change.
3. `pi_rpc/options.odin:55`: split at the first slash and accept `/ @ [ ]` in
   the model part.
4. `httpturn/requests.odin:79`: percent-encode the model as one path segment
   instead of refusing it. `providertransport/policy.odin:55` follows then.

After the pin moves, those routes change to Open in one table.

## 8. Packages and API

```
odin/profilemodels        leaf: syntax
odin/modelconfig          pure: routes, file format, resolve, transitions
odin/modelconfig/store    Darwin: private file, lock, atomic publish
odin/modelargs            pure: argv planning and filling
odin/modelfetch           request table, bounded decoders, HTTPS, Codex child
odin/cmd/noko             composition
```

`modelconfig` imports only `profilemodels` and core. `modelargs` imports
`modelconfig` and `cliargs`. `store` imports `modelconfig` and `approot`.
`modelfetch` imports `modelconfig`, `vendor/odin-http-client/odin/http` and
`vendor/miko/process`. `flowrun`, `runhost`, `adapter`, `providers` and
`modelcatalog` import none of the four new packages.

```odin
package modelconfig

Route :: enum u8 {Claude_Code, Codex, Cursor, Cursor_Acp, Kiro_Acp, Muse_Acp,
	OpenCode_Acp, Pi_Rpc, Antigravity, OpenAI, Anthropic, Gemini, OpenRouter, Cursor_Api}
Source :: enum u8 {None, Codex_App_Server, Anthropic_Api, OpenAI_Api, Gemini_Api,
	OpenRouter_Api, Models_Dev, Test_Loopback}
Origin :: enum u8 {None, Explicit, User, Fetched}
Reason :: enum u8 {None, Corrupt, Too_Large, Bad_Model, Empty, Too_Many,
	Bad_Default, Exhausted, Memory}

Entry :: struct {
	user, fetched, previous: string, // "" is absent
	source:  Source,
	at:      i64,
	models:  []string,
}
Config :: struct {revision: u64, routes: [Route]Entry}
Listing :: struct {source: Source, at: i64, declared: string, models: []string}
Resolution :: struct {model: string, origin: Origin, revision: u64}

route_name   :: proc "contextless" (r: Route) -> string
route_parse  :: proc "contextless" (s: string) -> (Route, bool)
source_name  :: proc "contextless" (s: Source) -> string
source_for   :: proc "contextless" (r: Route, keyed: bool) -> (Source, bool)
source_allowed :: proc "contextless" (r: Route, s: Source) -> bool
model_ok     :: proc "contextless" (r: Route, s: string) -> bool
parse        :: proc(data: []u8, a: mem.Allocator) -> (Config, Reason)
render       :: proc(c: ^Config, a: mem.Allocator) -> ([]u8, Reason)
resolve      :: proc "contextless" (c: ^Config, r: Route, explicit: string) -> Resolution
apply_listing :: proc(c: ^Config, r: Route, l: Listing) -> (Config, Reason)
apply_user   :: proc "contextless" (c: ^Config, r: Route, model: string) -> (Config, Reason) // "" clears
```

`parse` results borrow nothing. They live in the allocator, which callers make
an arena. `apply_*` return a value that borrows the old config and the input.
They change one route, add one to the revision and on refusal return the old
value. Fetched IDs use `model_ok` for syntax `Open` when they enter the list,
because a list may hold names the pinned driver cannot take yet. A declared
default that the route rule refuses gives `Bad_Default`. `apply_user` uses the
route rule.

```odin
package modelconfig_store

Status :: enum u8 {Ready, Absent, No_Home, Unsafe, Busy, Corrupt, IO, Uncertain, Refused, Memory}
load   :: proc(home: string, a: mem.Allocator) -> (mc.Config, Status)
Change :: #type proc(ctx: rawptr, current: ^mc.Config) -> (mc.Config, mc.Reason)
update :: proc(home: string, change: Change, ctx: rawptr, a: mem.Allocator) -> (mc.Config, Status, mc.Reason)
```

`update` opens the App area, takes an exclusive `flock` on `.models.lock`
(0600, up to 2 seconds in 20 ms steps, then `Busy`), reads the current file,
applies the change, renders, parses the rendered bytes again, writes a private
sibling, calls `fsync` and `F_FULLFSYNC`, closes it, checks directory identity,
opens the stage again read-only without following a link and admits it only as
the written file (identity, mode, owner, one link, no ACL, size), then checks
what its name shows once more, renames and syncs the directory. An ACL can be
read only from a descriptor, so this second open is the last look at it. The
config, stage, reopened directory and inspected stage must close cleanly before
the rename, else `IO`. A read releases its directory too: a `Ready` read that
cannot is `IO` with no config. The lock and the directory are released once
after the directory sync; a failed release after publication is `Uncertain`,
and a refusal keeps its own status. An ACL lookup admits a file or directory
only when it reports `ENOENT`. Follow `localconfig/fs_darwin.odin:408`.
Only a lock file that the call itself creates has its mode set; an existing one
is admitted unchanged or refused. After `flock` and again just before the rename
the held lock must still be the file its name holds, otherwise the update is
`Unsafe` and is not retried. A failure before the rename removes the stage, but
only while its name still holds that file as its single link, and leaves the
old bytes. A write
that makes no progress is `IO`. These name checks cover substitutions visible
when they run; they do not make a later rename or unlink conditional. A
failed directory sync after the rename is `Uncertain`. The network fetch happens before
the lock. A user value set during the fetch is therefore read again and kept.
A `when #config(MODELCONFIG_FAULTS, false)` hook covers create, write, file
sync, rename and directory sync.

```odin
package modelfetch

Reason :: enum u8 {None, Usage, No_Source, Credential, Resolve, Connect, Tls,
	Timeout, Status, Redirect, Too_Large, Truncated, Content_Type, Malformed,
	Partial, Empty, Too_Many, Bad_Model, Bad_Default, Launch, Child, Cancelled, Memory}
reason_text :: proc "contextless" (r: Reason) -> string

Request :: struct {
	route: mc.Route, source: mc.Source,
	credential: string,       // borrowed, "" when keyless
	loopback_port: u16,       // 0 in production
	executable, home, codex_home: string, // Codex only
	now: i64,
	cancel: proc() -> bool,
}
fetch      :: proc(r: Request, a: mem.Allocator) -> (mc.Listing, Reason)
fetch_with :: proc(r: Request, base: string, d: http.Dialer, a: mem.Allocator) -> (mc.Listing, Reason)
decode     :: proc(route: mc.Route, source: mc.Source, body: []u8, a: mem.Allocator) -> (mc.Listing, Reason)
```

`fetch_with` exists for the TLS fixture. The CLI calls only `fetch`, which
takes the base from the fixed table or the loopback port.

```odin
package modelargs

MAX_NEEDS :: 3
Need :: struct {at: int, route: mc.Route, pair, required, note: bool, grant_only: bool}
Plan :: struct {count: int, needs: [MAX_NEEDS]Need}
plan :: proc(args: []string) -> Plan
fill :: proc(args: []string, p: ^Plan, c: ^mc.Config, a: mem.Allocator) -> (out: []string, missing: mc.Route, ok: bool)
```

`args` includes argv[0]. `plan` with count 0 means that nothing is loaded and
argv is passed on unchanged.

### Changes to existing APIs

* `modelswitch.Profile_Spec` loses `model`. `explicit_model` stays and now
  means "the profile requires `--grant-model` on every verb". Remove the three
  `*_PROFILE_MODEL` aliases and the import of `profilemodels`.
* `providers.Snapshot` gets `defaults: [Driver]Text`, supplied by the host. It
  is not stored, not part of the revision and not compared by the store.
  `driver_default(s: ^Snapshot, d: Driver) -> (model, effort: string)` reads it.
  The effort stays `medium` for claude-code and codex. `Instance` gets
  `default_model: string` and `default_effort: string`, set by `view_at`.
  `instance_models` keeps its signature.
* `modelcatalog.snapshot_candidates` and `catalog` take a trailing parameter
  `reported: []Candidate = nil` with layer `.Reported`. `MAX_CANDIDATES` grows
  by 14 * 1024. `runtime_select` returns
  `(vendor, model: string, index: int, state: Selection)` with
  `Selection :: enum {Missing, Unset, Selected}`. An absent pair with no
  configured Claude default is `Unset`, index -1, model "".
* `configadmin.Choice` gets `is_default: bool`. Remove `DEFAULT_MODEL`.
  `effective_model(rec, choices)` returns the saved pair, else the default
  choice of `DEFAULT_VENDOR`, else that vendor with "". A vendor-only change
  still needs a member pair, so it is `.Invalid` when no model is known.
* The configuration view shows model "" for `Unset`. The GraphQL field stays
  `String!`. `Missing` stays `.Unavailable`.
* `research.MODEL_ID` goes away. `researchcli` resolves claude-code once before
  it starts the agent and passes the string.

## 9. Fetch rules

* One GET, no redirect (any 3xx is `Redirect`), no retry, no proxy, no cookies.
  Headers are `Accept: application/json`, `User-Agent: noko` and the provider
  headers of section 2. Nothing else leaves the machine: no path, user, host,
  project, profile or stored model.
* TLS uses `http.perform` with the OS roots and the host name. There is no
  option to weaken it. `Tls_Validation` and `Tls_Protocol` map to `Tls`.
* Limits: 10 s connect, 20 s to the final head, 10 s idle, 60 s in total. Use
  the stream sink. The callback appends to a bounded buffer and returns `.Stop`
  after the absolute end or on cancel. Body cap 4 MiB, 16 MiB for `models-dev`.
  Error bodies are capped at 64 KiB and discarded. Status must be 200.
  `Content-Type` must be `application/json`, parameters allowed. Any
  `Content-Encoding` except `identity` is `Malformed`.
* Do not use Miko's JSON tree: it stops at 65536 nodes. Write one forward
  scanner that validates JSON, depth at most 32, UTF-8 and escapes, skips
  unwanted values without allocation and copies only wanted strings. Duplicate
  wanted keys, a missing list, a wrong type or trailing data are `Malformed`.
* `has_more: true`, a nonempty `nextPageToken` or a non-null `links.next` is
  `Partial`. Zero models is `Empty`. One ID that fails syntax or length
  refuses the whole answer. Gemini IDs drop the documented `models/` prefix. A
  name without it is `Malformed`.
* Codex child: absolute regular executable, argv `[codex, app-server]`,
  environment only `HOME`, `CODEX_HOME` if set, `TMPDIR`, `LANG` and
  `PATH=/usr/bin:/bin`, working directory a new private empty directory that is
  removed afterwards. Client name `noko`, title `Noko`, version `1`. Send
  `model/list` with `limit: 200, includeHidden: false` and follow `nextCursor`
  for at most 8 pages, then `Partial`. Ignore notifications. Refuse server
  requests by failing the fetch. Use field `model` as the name. More than one
  `isDefault: true` is `Malformed`, zero is no default. Line cap 1 MiB, total
  4 MiB, 30 s, then `process.shutdown` with grace and reap of 2 s each. A lost
  child is `Child` even when the list was complete. What Codex itself sends to
  its provider is outside this contract, which is why it needs
  `--authorize-launch`.
* A credential buffer and every header buffer that held it are wiped on all exits.

## 10. Invariants

1. Any refused fetch or change leaves `models.conf` byte-identical, or absent.
2. Refresh never changes `user`, another route or an existing record.
3. `resolve` is explicit, then user, then fetched, then none, with its origin.
4. A fetched default is a string the source marked as default and listed.
5. Revision grows by exactly one per accepted change and never wraps.
6. Production Odin has no model name.
7. The model a driver receives equals the resolved bytes.

Lean, `odin/modelconfig/proofs/ModelConfig.lean`: over an abstract config
prove 2, 3 and 5, that refusal returns the same config, that an accepted
default is a member of the list, and that `previous` changes only with the
default. Quint, `odin/modelconfig/model.qnt`: two routes, a refresh split into
fetch and commit with a concurrent user set or clear between them, failure,
restart and revision exhaustion. The replay runner drives the public
`apply_listing`, `apply_user`, `resolve`, `render` and `parse`. Network,
filesystem and driver behavior are native test evidence, not proof.

## 11. Acceptance tests

Expectations are written by hand or computed in Python from the fixtures.
Python has its own `models.conf` parser and renderer. Names are fake, such as
`fake-default-1` and `vend/fake@1:free[x]`.

Native (`odin test`, both modes, bad memory fatal):

* `modelconfig`, 8 tests: literal golden bytes round trip; every single-line
  deletion, duplication, swap and appended byte refused; bounds at limit and
  limit plus one; resolution table of all 16 presence combinations; apply
  keeps `user` and siblings; `previous` rule; exhaustion; declared default
  absent from the list refused.
* `modelconfig/store`, 6 tests: absent reads create nothing; mode, symlink,
  hard link and foreign directory refused; each fault keeps old bytes;
  `Uncertain` after rename; lock contention; a change between fetch and commit.
* `modelargs`, 6 tests: each table row; explicit value unchanged; half pair,
  two selectors, `--` and attached spelling; required and missing; resume
  untouched; three profiles with mixed presence.
* `modelfetch`, 7 tests: literal body for each source; no default from list
  order, dates or a `~latest` alias; partial forms; malformed, duplicate, deep
  and truncated JSON; bad IDs; too many; Gemini prefix.
* `profilemodels`, 2 tests: a literal accept and refuse table per rule, and all
  256 byte values in first and later position.

`tests/model_discovery/check.py` with the real debug and speed CLI, a
synthetic private HOME and a loopback server:

1. Success for each HTTP source. Compare the captured request line and headers
   with literals, then the file bytes with the Python renderer.
2. After a good refresh and a user default, run error status 401, 429 and 500,
   a stalled head, a trickled body, a short body with a longer declared length,
   an oversized body, 302 to a second listener, a wrong content type, an empty
   list, malformed JSON, `has_more: true` and a closed port. Each gives its
   exact reason and exit 1. Inode, mtime and bytes of the file are unchanged,
   the second listener sees no connection, and `default show` still answers.
   The stall and trickle cases may use `-define:MODELFETCH_TIME_DIVISOR=20` in
   a separate test binary. The production binary must not contain the define.
3. A canary user name, host, working directory, `OPENAI_API_KEY`,
   `ANTHROPIC_API_KEY` and stored model never appear in captured requests or
   output. Proxy variables point at a trap that is never contacted. A key with
   a keyless source is refused before any connection.
4. Codex fake executable: default, no default, two defaults, two pages,
   endless pages, garbage line, early exit, hang, missing file. Check argv,
   environment, removed directory and that no process remains.
5. A user default survives refresh. Set, clear and refresh run in parallel for
   20 rounds end with a valid file, a revision equal to the number of accepted
   changes and no lost user value.
6. Pass-through: fake executables or loopback servers for every route in the
   section 7 table record the exact model bytes, first explicit, then from the
   user default, then from the fetched default. Open routes use
   `vend/fake@1:free[x]`, restricted routes `Fake.model_1:x-2`, Cursor
   `Fake.model_1-2`, Pi `vend/fake:x`, Gemini `fake-1.0_x`. The names are in
   no list.
7. None: plain Claude has no `--model` in argv and Codex no `model` member.
   Every required route fails before launch, with the command text, no child,
   no connection and no store. A corrupt config refuses defaulted launches and
   does not affect explicit ones.
8. Durable: seal a profile run with a fetched default, refresh to another
   default, resume without `--grant-model` and see the sealed model. A
   different explicit model is refused. Literal version 1 manifests with a
   current, a historical and a fake model keep their bytes and their documented
   behavior.
9. Without a config `model list` prints no rows and exits 0. With one it shows
   `Default` and `Reported`. The assistant view returns "" and stays available.

`tests/model_discovery/tls_check.py` reuses
`tests/provider_transport/loopback_tls/pki.py` with domain `localhost` and a
consumer that calls `fetch_with` with `http.net_dialer(store)`. The good leaf
with the fixture CA must succeed. Unknown CA, wrong SAN and an expired leaf
must give `Tls` with zero HTTP bytes at the server. OS roots with the good leaf
must fail too. Nothing is installed in a trust store.

`tests/model_discovery/names_check.py` tokenizes comments and string literals
in `odin/**/*.odin`. It skips `*_test.odin` and directories named `tests`,
`consumer`, `integration`, `acpreplay` or starting with `replay` or ending in
`_replay`. It joins constant strings connected by `+`. These Python patterns,
applied to each string and comment, the second to strings only, are failures:

```python
FAMILY = re.compile(r"(?<![a-z])(claude|opus|sonnet|haiku|fable|gpt|gemini|composer|grok|llama|qwen|deepseek|mistral|muse)((?:[-_][a-z]+){0,3})[-_]?[0-9]", re.I)
SHORT  = re.compile(r"\bo[0-9](-[a-z]+)?\b")
```

A trial at the base commit, without the `+` joining, reported only the names
in section 1 and the `gemini-5h` keys. The only allowed strings are
`gemini-5h` in the two agentquota files. An unused allowance also fails.
Comments are reported too, so `runhost/profile.odin` must not spell an old name.
The same check runs `strings` output of the speed binary against the six names
removed by this change.

Mutation controls, each on a scratch copy that must compile where noted:

* names check: insert a name as a normal string, as a raw string, as a split
  constant and in a new package. All four must be reported at the right file.
* `refresh_drops_user`: `apply_listing` clears `user`. Must fail a named Quint witness.
* `fetched_before_user`: swap the resolution order. Must fail a named witness.
* `first_model_is_default`: `decode` uses the first model when none is
  declared. Must compile and fail the no-default native test.
* `write_before_check`: the store publishes before the reason check. Must
  compile and fail the byte-identity test.

## 12. Task

Add `"verify:model-discovery"` at the end of `[tasks.test] depends`, and:

```toml
[tasks."verify:model-discovery"]
description = "Verify model discovery: package boundaries, no model names in production, native tests, Lean proof, Quint replay and mutants, loopback HTTP and TLS failures, Codex listing fakes and model pass-through in the real debug and speed CLIs"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
d="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/profilemodels --forbid odin/modelconfig --forbid odin/adapter --forbid odin/flowrun --forbid odin/modelswitch --forbid odin/cmd --forbid vendor
python -B "$deps" odin/modelconfig --require odin/profilemodels --forbid odin/modelconfig/store --forbid odin/modelfetch --forbid odin/approot --forbid odin/cmd --forbid vendor
python -B "$deps" odin/modelconfig/store --require odin/modelconfig --require odin/approot --forbid odin/modelfetch --forbid odin/cmd --forbid vendor
python -B "$deps" odin/modelargs --require odin/modelconfig --forbid odin/modelconfig/store --forbid odin/modelfetch --forbid odin/cmd --forbid vendor
python -B "$deps" odin/modelfetch --require odin/modelconfig --require vendor/odin-http-client --require vendor/miko/process --forbid odin/modelconfig/store --forbid odin/adapter --forbid odin/runhost --forbid odin/cmd
for host in odin/flowrun odin/runhost odin/adapter odin/providers odin/modelcatalog; do
  python -B "$deps" "$host" --forbid odin/modelconfig --forbid odin/modelargs --forbid odin/modelfetch
done
python -B "$deps" odin/cmd/noko --require odin/modelconfig/store --require odin/modelargs --require odin/modelfetch
python -B tests/model_discovery/names_check.py
python -B tests/model_discovery/names_check.py --mutants "$d/names"
root="$(pwd -P)"
for mode in none speed; do
  for row in profilemodels:2 modelconfig:8 modelconfig/store:6 modelargs:6 modelfetch:7; do
    package="${row%:*}"; count="${row#*:}"; name=$(echo "$package" | tr / -)
    fixture=$(mktemp -d "$d/$name-fixture.XXXXXXXX")
    out=$(cd "$fixture" && odin test "$root/odin/$package" -vet -o:"$mode" -define:MODELCONFIG_FAULTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$name-$mode" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
done
.raven/raven lean prove odin/modelconfig/proofs/ModelConfig.lean
.raven/raven quint check odin/modelconfig/model.qnt
odin build odin/modelconfig/replay -vet -out:"$d/replay"
python -B tests/model_discovery/replay_check.py "$d/replay" odin/modelconfig/model.qnt "$d/replay-run"
python -B tests/model_discovery/mutants.py "$d/mutants"
odin build tests/model_discovery/tls_client -vet -out:"$d/tls-client"
python -B tests/model_discovery/tls_check.py "$d/tls-client" "$d/tls"
odin build odin/cmd/noko -vet -vet-packages:main,modelconfig,modelconfig_store,modelargs,modelfetch -debug -out:"$d/noko-debug"
python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,modelconfig,modelconfig_store,modelargs,modelfetch -o:speed -out:"$d/noko-speed"
odin build odin/cmd/noko -vet -define:MODELFETCH_TIME_DIVISOR=20 -out:"$d/noko-timing"
python -B tests/model_discovery/names_check.py --binary "$d/noko-speed"
python -B tests/model_discovery/check.py "$d/cli" "$d/noko-debug" "$d/noko-speed" "$d/noko-timing"
'''
```

The flowrun, runhost and adapter checks refer to `odin/modelconfig` as a whole
subtree. If the pinned Raven, `quint` or `openssl` is missing the task fails.

## 13. Left open

* `/ @ [ ]` on claude-code and codex, `: / @ [ ]` on cursor, extra slashes on
  pi-rpc and non-segment names on gemini, until Miko has the section 7 changes.
* Confirmed sources for cursor, cursor-api, antigravity, kiro-acp, muse-acp,
  opencode-acp and pi-rpc. Users set these defaults by hand.
* None on Cursor and the protocol routes. Miko can omit the model, but Noko's
  grants name one. That is a change for the access-level slice.
* `workflow review-run`, the `workflow serve` launch modes, task runs, reruns
  and specialist launches keep their current rule: they pass a supplied model
  and otherwise omit it or refuse. They do not read the config yet.
* The assistant model setting still accepts only configured defaults and
  registered custom models of the selected provider.
* Live provider behavior, real CLI versions and the Gemini header on the list
  path are not verified. No real provider call is allowed in this slice.

Gekko gaps: none. This slice has no UI or Metal code and does not touch Emaki or Bukko.

## 14. Edits in the access-level slice's packages

List these for the merge. Change nothing else there.

* `odin/adapter/plan.odin`: bodies of `model_valid`, `protocol_model_valid`,
  `cursor_model_valid`, `http_model_valid`; a new `antigravity_model_valid`
  used by the Antigravity branch near line 664; Codex may have an empty model,
  and medium effort requires one for Claude only.
* `odin/flowrun/standalone.odin`: remove two constants, use the route rule in
  `offer_static_ok`. `odin/flowrun/decide.odin:62` `model_ok` calls the leaf.
  `odin/flowrun/run.odin:437` uses the Antigravity rule for that route.
* `odin/flowplan/local/preflight.odin:26`: `model_valid` accepts Open. The
  grant was already checked by the route rule in `fr.grant_valid`.
* `odin/agentpolicy/admission.odin:71`: `valid_model` calls Restricted.
* `odin/runhost`: `profile.odin`, `profile_route.odin`, `profile_host_darwin.odin`,
  `parse_profile.odin`, `prompt_parse.odin`, `model_host_darwin.odin` and help
  text in `types.odin`, as described in section 6.

## 15. Implementation instructions

Work in this order. Build after each step.

1. Rewrite `odin/profilemodels/models.odin` as in section 7 and add its two
   tests. Do not delete the file: the gate refuses deleted tracked files.
2. Point the syntax procedures in section 14 and `turnprofile.model_valid` at
   the leaf, with the route table of section 7. Leave `providertransport`
   alone, it is already the Gemini rule. Update literal accept and refuse
   tables in the adapter, agentpolicy, turnprofile, flowrun, aicli and
   httpturns tests to the new table. Do not weaken unrelated cases.
3. In `aicli/decide.odin` allow Codex without `--model`. A present empty value
   stays an error. Check that `codex_darwin.odin` passes "" to Miko and that
   the wire has no `model` member.
4. Remove `Profile_Spec.model` and the aliases. In `profile_model_resolve`
   require a nonempty supplied model for all profiles and check it: claude and
   codex Restricted, agy Open, protocol routes as now. In `parse_profile.odin`
   read an optional `--grant-model VALUE` after a fixed triple. On `Run` its
   absence is usage. On other verbs it is allowed for fixed profiles.
5. Add `Profile_Manifest.version`. `profile_manifest_make_models` sets 2 and
   stores the model of every slot. `encode` writes the magic of the version.
   `parse` accepts both, stores the model of every slot and applies the
   historical digest rule to version 1 Claude slots only. Replace the constant
   by `HISTORICAL_CLAUDE_MODEL_SHA256`. `profile_view_model` returns the stored
   bytes. In `profile_manifest_authorizes` compare the model for all slots.
6. In `profile_resume_authorizes` copy the request and fill each empty fixed
   model from `profile_manifest_model(m, slot)` before `profile_preflight`.
   Check the call at `launch_darwin.odin:153`. It starts new runs and must not
   fill anything.
7. `prompt_resolved_grant` returns its input. An empty model is then refused by
   `launch_inputs_ok`. Replace names in the runhost help: the profile line reads
   `claude (Claude Code, medium), codex (Codex, medium) and agy (Antigravity)`,
   examples use `"$MODEL"` and `"$OTHER_MODEL"`. State that `--grant-model` is
   optional for these three. Edit the two help golden files by hand.
8. Write `odin/modelconfig` with tests, then the Lean file, the Quint model and
   `odin/modelconfig/replay`. Follow `odin/configadmin` for layout.
9. Write `odin/modelconfig/store` (package `modelconfig_store`).
10. Write `odin/modelfetch`: `sources.odin` (fixed table), `scan.odin`,
    `decode.odin`, `https.odin`, `codex_darwin.odin`. Then `odin/modelargs`.
11. Change `providers`, `modelcatalog` and `configadmin` as in section 8.
    In `cmd/noko` add `model_defaults_darwin.odin` with
    `model_config_load`, `snapshot_defaults(snap, config)` and
    `model_args_apply(args) -> (args, exit)`. Call `snapshot_defaults` after
    every successful provider load: `model_cli_darwin.odin:131-133`,
    `providers_cli_darwin.odin:424`, `providers_serve_darwin.odin:452` and
    `graphql_model_catalog_darwin.odin:322,332`. Absent and no HOME mean no
    defaults. Unsafe or corrupt makes `model list` fail with
    `models_config_unsafe` or `models_config_corrupt`, and the GraphQL load
    return `.Unavailable`.
12. In `main` call `model_args_apply` once, before the first dispatch that can
    launch and after the providertransport helper entry. Use the returned slice
    from there on. Keep it alive until exit.
13. Extend `model_parse` with `refresh` and `default set|show|clear`. Keep
    `list` and `show` as they are. Put the new verbs in
    `model_refresh_darwin.odin`. Use the credential pipe reader of `ai run` if
    it can be called unchanged, otherwise the same checks.
14. Replace the constants in `direct_run_darwin.odin`, `call_step_darwin.odin`
    and `research` with the resolver. Resolve after argument checks and before
    a store or receipt is opened.
15. Update harnesses that relied on fixed names. Each gets a private
    `models.conf` with `user=` values in its synthetic HOME, or passes explicit
    models: `tests/launch_profiles` (check, sources, history fixtures, golden),
    `tests/durable_routes`, `tests/standalone_profiles`, `tests/prompt_turns`,
    `tests/prompt_stress`, `tests/research`, `tests/catalog_durable`,
    `tests/model_list` (including its consumer), `tests/providers`,
    `tests/graphql_models`, `tests/graphql_admin_configuration`,
    `tests/graphql_runtime_catalog`, `tests/graphql_public_config`,
    `tests/turnprofile_consumer`, and the single-step, direct-run and
    `configadmin` replay fixtures. In `tests/launch_profiles/sources.py` the
    writer of earlier records changes the written version to 1, turns off the
    digest rule in the scratch copy and passes the earlier name with
    `--grant-model`. Replace `case_single_model_authority` by a call of
    `names_check.py`. Keep all historical-read refusals.
    In `tests/cli_verification/launch_profiles.sh` drop only
    `--require odin/profilemodels` for modelswitch. In `verify:model-list`
    keep the literal grep and update counts only if tests were added.
16. Write `tests/model_discovery` and the task from section 12.
17. Run in the foreground and keep complete logs: `build:noko`,
    `verify:model-discovery`, `verify:model-list`, `verify:providers`,
    `verify:configuration-profiles`, `test:model-switch`, `verify:packages`.
    Then the tasks whose harnesses changed: `test:launch-profiles`,
    `verify:durable-routes`, `verify:standalone-profiles`, `verify:prompt-turns`,
    `verify:prompt-stress`, `verify:research-threads`, `verify:catalog-durable`,
    `verify:graphql-models`, `verify:graphql-runtime-catalog`,
    `verify:graphql-public-config`, `verify:configuration-admin`,
    `verify:configuration-owner`, `verify:http-turns`, `verify:workflow-http`,
    `verify:single-step`, `verify:direct-run`, `test:adapter`, `test:aicli`,
    `test:agentpolicy`, `test:flowrun`, `test:flowplan`, `test:planhost`.
    Report any task that was not run or failed.

## 16. Implementation status, 2026-12-24

Implemented as designed. `verify:model-discovery`, `build:noko`,
`verify:model-list`, `verify:providers`, `verify:configuration-profiles`,
`test:model-switch` and `verify:packages` passed.

Differences from the text above:

* Where no entry exists at the path of `models.conf`, a load reads it as absent
  even under an unsafe HOME, so a command with an explicit location is
  unaffected. A file that exists there is still refused, and so is a write.
* The protocol-route Quint model states the open ACP syntax: more than one
  slash is accepted and each route refuses only its own default sentinel.

Still open, in addition to section 13:

* `test:flowplan` (the consumer links CoreFoundation), the `test:planhost`
  mutant stage (its scratch copy omits imports of `flowrun`),
  `verify:standalone-profiles` (its replay does not handle `Http_Turn`) and
  parts of the durable-route CLI checks fail the same way without this change.
* The `verify:direct-run` and `verify:single-step` CLI acceptances stop at a
  receipt-store refusal, also without this change, before their agent cases.
  The configured model of `workflow-call` and `call-step` is therefore only
  compiled, not exercised.
* `verify:research-threads` cannot host its binding on a volume writable by
  others, so its real-executable acceptance did not run.
* The GraphQL configuration view with no configured model has no end-to-end
  case.
