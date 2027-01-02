# Custom model names on every route

Slice `noko-custom-models`, base commit `44a58a0`, Miko `8eaa64a`.

Status: implemented. `verify:custom-models` passed, with fakes only; no live
provider was called. Independent review is still open. Results, older failures
and unrun checks are in section 15. Sections 2 to 14 are the reviewed design.

## 1. Result

Every Noko route accepts any model name its driver can carry, up to 256 bytes,
from the command line, `--grant-model`, profiles, the config file, fetched
lists and workflow descriptions. Noko checks only that the name is safe to
transport. It does not judge what a model name should look like, does not ask
whether the model exists and derives no capability from the name.

"Can carry" is fixed by the pinned Miko drivers. `agent.valid_model`
(`vendor/miko/agent/model.odin`) takes 1 to 256 bytes, each 0x21 to 0x7e, the
first not `-`. **No Miko driver carries a space**, so a name with a space is
refused on every route. Non-ASCII names are refused for the same reason.

## 2. Verified gap

All lines are at the base commit.

| Where | Today | Effect |
| --- | --- | --- |
| `odin/profilemodels/models.odin:7` | `MAX_BYTES :: 128` | longer names refused |
| `odin/profilemodels/models.odin:9` | `Restricted`, `Cursor`, `Segment` character lists | `/ @ [ ]` and others refused |
| `odin/adapter/plan.odin:98`, `:109` | Claude and Codex use `Restricted` | ARNs and `x/y[1m]` refused |
| `odin/adapter/plan.odin:115-122` | `opencode` and `muse` refused, Pi takes one slash only | `a/b/c` refused on Pi |
| `odin/adapter/plan.odin:126` | Cursor grammar | `:` and `/` refused |
| `odin/adapter/plan.odin:325-329` | Gemini `Segment` | names Miko now encodes are refused |
| `odin/adapter/types.odin:415` | 128 | |
| `odin/adapter/cursor_darwin.odin:47-55` | no `effort_form` | Miko's zero value is `.Suffix` |
| `odin/adapter/protocol_darwin.odin:70-82`, `antigravity_darwin.odin:38-48` | no `literal_model` | Miko reads a route's own word as "default" |
| `odin/flowrun/types.odin:24`, `decide.odin:62-78` | 128, `Restricted` | workflow Claude and Codex grants |
| `odin/agentpolicy/admission.odin:74`, `:127` | `Restricted`, literal 128 | admission |
| `odin/turnprofile/turnprofile.odin:11`, `:72-77` | follows `profilemodels` | HTTP turns |
| `odin/modelconfig/modelconfig.odin:16`, `:186-205` | 2 MiB file, rule per route | defaults and fetched lists |
| `odin/providers/types.odin:8`, `:19-29` | 128, `Text.n: u8` | **at 256 bytes the length wraps to 0** |
| `odin/configadmin/choice.odin:15` | 128 | assistant choice |
| `odin/runhost/profile.odin:30` | `model_lens: [..]u8` | **at 256 bytes the length wraps to 0** |
| `odin/providertransport/policy.odin:21`, `:55`, `:78-89` | 128, `[A-Za-z0-9._-]`, raw compare | would refuse the encoded Gemini path |
| `odin/aicli/types.odin:290,315,321,327` | "the same valid concrete model" | names neither route nor rule |
| `workflow run` | prints `noko: workflow run: usage` for a bad model | same |
| `odin/cmd/noko/model_refresh_darwin.odin:195` | `default set ROUTE: bad_model` | names no rule |

The brief asked about three more points:

* **Decisions family.** Noko does not use `httpturn.Decisions_Request`.
  `odin/httpturns/run.odin:99` uses operation `.Turn` and `agentpolicy.resolve`
  refuses `.Decision` as `Unsupported_Decision`. There is nothing to state.
* **The window.** There is no native window code in this repository. "Window"
  means the durable window (`--durable-window`, a Claude grant) and the
  loopback web and GraphQL configuration console.
* **Workflow files.** An agent node of `noko-local-v1` refuses a `model`
  member. The model comes from the grant, profile or config. Only the
  `nodePatch` of a workflow description takes one
  (`odin/workflowdescription/patch.odin:64,126-135`), and it already accepts
  any nonblank string. Neither changes here.

What already fits: manifests `NOKOMDL1`, `NOKOPRF1` and `NOKOPRF2` store u32
lengths, HTTP manifest fields allow 256 bytes, fingerprints are length-framed
SHA-256, the SQLite `models` table has no length check, and the Codex list
scanner has a 1024-byte string buffer.

## 3. User journey

1. The user types
   `noko ai run --claude … --model 'vendor/model@2025[1m]' -- hello`. The
   provider process receives exactly those bytes as one argument.
2. The user saves it:
   `noko model default set --route claude-code 'vendor/model@2025[1m]'`. Later
   launches without `--model` deliver the same bytes.
3. The same name works in `workflow run … --profile claude EXE ROOT
   --grant-model NAME FILE`. The run records it, and `workflow model inspect`
   shows it after a restart.
4. On Gemini the name goes into the URL as one percent-encoded path segment.
5. A name the route cannot carry is refused before anything starts:

   ```
   noko: error: model: gemini: the model must be 1 to 256 visible ASCII bytes without spaces, not starting with '-', and not . or ..
   ```

   Exit code 2. The refused value is never printed, because it may hold
   control bytes.

## 4. Invariants

1. **One rule.** For every route, Noko accepts a name exactly when the driver
   does. The two route-specific additions are Pi and Gemini:

   | Rule | Routes | Condition |
   | --- | --- | --- |
   | `Open` | all others | 1..256 bytes, each 0x21..0x7e, first not `-` |
   | `Pi` | `pi-rpc` | `Open`, with text on both sides of the **first** `/` |
   | `Segment` | `gemini` | `Open`, not `.` and not `..` |

2. **Exact bytes.** The provider process or request receives the accepted name
   unchanged. In a URL path it is percent-encoded; decoding once gives the name.
3. **No other meaning.** A name is never an option (no leading `-`), never a
   path step (encoded; `.` and `..` refused), never a header, and never a
   control sequence (no byte below 0x21 or above 0x7e).
4. **No truncation.** A stored or fingerprinted length is never narrower than
   the limit. Two names that differ in one byte have different records and
   fingerprints.
5. **Old records read.** Each rule accepts every name that could be stored
   before. No record format or version changes.
6. **Refuse before effects.** A refused typed model causes no config read,
   store, process or connection.
7. **Default means empty.** Only an unnamed model means the provider's default.
   `opencode` and `muse` are ordinary names.
8. **Grant equality is unchanged.** `--model` and `--grant-model` must still be
   the same bytes. This slice widens names, not authority.

## 5. Packages and public API

No new production package. Imports stay as they are, except that `flowrun` and
`adapter` read the limit from `profilemodels`, which they already import.

```odin
package profilemodels            // no imports

MAX_BYTES :: 256
Rule :: enum u8 {Open, Pi, Segment}
valid     :: proc "contextless" (s: string, rule: Rule) -> bool
rule_text :: proc "contextless" (rule: Rule) -> string
```

`rule_text` returns these exact strings:

| Rule | Text |
| --- | --- |
| `Open` | `1 to 256 visible ASCII bytes without spaces, not starting with '-'` |
| `Pi` | the `Open` text, then `, as PROVIDER/MODEL` |
| `Segment` | the `Open` text, then `, and not . or ..` |

```odin
package modelconfig
MAX_FILE_BYTES :: 4 * 1024 * 1024
model_rule      :: proc "contextless" (r: Route) -> pm.Rule
model_ok        :: proc "contextless" (r: Route, s: string) -> bool  // unchanged signature
model_rule_text :: proc "contextless" (r: Route) -> string

package modelargs
refused :: proc(args: []string) -> (route: mc.Route, bad: bool)      // pure

package providers
MAX_MODEL :: 256
MAX_LABEL :: 128
Text :: struct {buf: [MAX_MODEL]u8, n: u16}

package providertransport
MAX_MODEL_BYTES :: 256
model_valid :: proc "contextless" (model: string) -> bool            // unchanged signature
segment_is  :: proc "contextless" (path, model: string) -> bool
```

`Rule.Restricted` and `Rule.Cursor` are removed.

The file limit follows from the sizes. The largest canonical `models.conf`
(14 routes, 1024 names of 256 bytes each) has 3,782,520 bytes, so 2 MiB is too
small and 4 MiB is enough.

`providertransport` keeps its own copy of the `Segment` rule. Three existing
checks build that package alone from a copied tree
(`tests/provider_transport/replay.py:655-663`, `gate/run.py:150` and the
loopback TLS staging), so it must not import `profilemodels`. The new consumer
proves that the two rules agree.

### What `modelargs.refused` decides

It exists only to give a good message. The owning parser and the grant rules
still judge every command.

* Forms: those of `plan` (`ai run`, `workflow run`, `run`, `package run`,
  `package temp-run`), plus `workflow resume` and `workflow continue`. The last
  two are judged but **not** added to `plan`, so no default is ever inserted
  there.
* It looks at `--model`, `--grant-model` and `--allow-model`. With `--profile`
  it looks at the `--grant-model` that follows each profile.
* It returns the first route whose value breaks that route's rule.
* It stays silent, and leaves the report to the parser, when the value is empty
  or missing, when a separate value looks like an option, when no route or more
  than one route is selected, or when the route name is unknown.
* An attached value is the text after `=`, even when that text is empty. So
  `--model= NEXT` is an empty value and `NEXT` is never read as the model.

So `ai run --model -x` keeps its present message, `option value looks like an
option: --model`. `ai run --model=-x` gets the new one.

## 6. Ownership and failure

* No new allocation, handle, file or process. `refused` borrows `args`;
  `rule_text` returns static strings.
* `flowrun`, `runhost` and `providers` hold models in fixed buffers sized by
  their limit constants. Those buffers double. Large structs are already heap
  or arena values; keep it that way.
* Failure codes do not change. GraphQL and provider errors stay closed codes.

| Situation | Result |
| --- | --- |
| typed model breaks the rule | route and rule on stderr, exit 2, no effect |
| `model default set` with a bad model | present `bad_model` line, then route and rule, exit 1, file unchanged |
| `model default set` with a leading `-` | usage, as today |
| `--model` differs from `--grant-model` | refused by the parser as today |
| config or fetched list holds a bad name | refused as today (`models_config_corrupt`, bad listing) |
| resume names a different model | `denied`, as today |
| an old binary meets a record with a name over 128 bytes | refuses it and does not truncate |

## 7. Files

Production, all covered by `draft.diff` (its `refuse.odin` hunk was corrected
after the first review for the attached empty value):

| File | Change |
| --- | --- |
| `odin/profilemodels/models.odin` | rules, limit, `rule_text` |
| `odin/adapter/plan.odin`, `types.odin` | use `Open`; limit from `profilemodels`; `#assert(MAX_MODEL_BYTES == agent.MODEL_LIMIT)` |
| `odin/adapter/cursor_darwin.odin` | `effort_form = .Exact` |
| `odin/adapter/protocol_darwin.odin`, `antigravity_darwin.odin` | `literal_model = true` |
| `odin/agentpolicy/admission.odin` | `Open`, `pm.MAX_BYTES` |
| `odin/flowrun/types.odin`, `decide.odin` | limit, `Open` |
| `odin/modelconfig/modelconfig.odin` | rules and file limit |
| `odin/modelargs/refuse.odin` (new) | `refused` |
| `odin/cmd/noko/model_defaults_darwin.odin`, `model_refresh_darwin.odin` | print route and rule |
| `odin/configadmin/choice.odin` | 256 |
| `odin/providers/types.odin`, `catalog.odin` | 256, `u16`, separate label limit |
| `odin/providertransport/policy.odin` | rule and encoded compare |
| `odin/runhost/profile.odin` | `u16` lengths |

Production, **not** in `draft.diff`: `odin/aicli/types.odin` (messages) and an
equality `#assert` in `odin/cmd/noko`.

New tests: `tests/custom_models/check.py`, `tests/custom_models/consumer/main.odin`,
`tests/custom_models/mutations.py`. Changed tests are listed in section 11,
step 9, and the changed models and their replay driver in section 8. `mise.toml` gets one new task, one dependency and one test count.

## 8. Lean and Quint

No new model or proof. The change adds no state and no transition. The rule is
a finite check over 256 byte values and a length, which the consumer covers
completely, and the two width faults are pinned by round trips at the limit.

Existing models restate the old grammar and must be corrected, otherwise their
replays disagree with the code:

* `tests/protocol_routes/Route.qnt:49-62`: remove "a route's own default
  sentinel never qualifies". `pi-rpc` also accepts `a/b/c` and `a//b`; the ACP
  routes also accept `opencode` and `muse`. For the invalid case use an empty
  model or one with a space. `Route.lean` changes only if it repeats this.
* `tests/standalone_profiles/Select.qnt:50-80`: codex accepts `fake/codex` and
  `openai/gpt-4o`; `muse` and `opencode` are valid. `other_model("codex")`
  becomes a name with a space, and `default_sentinel` for muse and opencode
  becomes `bad model`.
* `tests/local_cursor/Route.qnt:53,70,72`: `a:b` is valid. `model_colon` and
  `grant_model_bad` use names with a space.
* `odin/modelconfig/model.qnt` and `odin/modelconfig/replay/main.odin`: see
  below. Both must change together.
* `odin/agentpolicy/proofs/Agentpolicy.lean:808`: the comment says a 128-byte
  model. The theorem has no model length. A 256-byte model escapes to at most
  512 bytes in JSON, and with the 115-byte schema stays inside the 1,024-byte
  envelope. Correct the comment only.

The replay drivers of the first three models pass the model text from the trace
to production, so they need no edit.

**`modelconfig`.** The model needs a name that is valid in a fetched list but
refused as a default on route 1. Today that is `vend/fake` on Codex. Codex will
accept it, so the replay would report `ok` where the model expects
`bad_default`, and the gate task `verify:model-discovery` would fail. The rules
that still differ from the list rule `Open` are `Segment` and `Pi`, and only
Gemini of those two routes has a source. So route 1 becomes Gemini and model 3
becomes `..`:

| `odin/modelconfig/replay/main.odin` | Now | Change to |
| --- | --- | --- |
| `route_of` (`:147`) | `.Codex if r == 1 else .OpenAI` | `.Gemini if r == 1 else .OpenAI` |
| `model_name` (`:154`) | `"vend/fake"` | `".."` |
| commit source (`:205`) | `Codex_App_Server` for route 1, else `Models_Dev` | `mc.Source.Models_Dev` for both |
| `compare` (`:258`) | `routes[.Codex]` | `routes[.Gemini]` |

In `model.qnt` change only the comment at lines 2 to 9: route 1 is gemini
(`Segment`), route 2 is openai (`Open`), and code 3 is `".."`, which the gemini
rule refuses. `syntaxOk`, the actions, the invariant and all 11 witnesses stay
as they are. Section 12 has the trial of this change.

Widening a model's accepted set must not remove a refusal case. Keep at least
one refused model per route in every model.

## 9. Acceptance tests

Expected values are literals written in the test, or come from Python's own
`urllib.parse.quote`. They are never read from the code under test.

Literal names:

* `ALL`, 96 bytes: `v/` followed by every byte 0x21 to 0x7e.
* `ARN`: `arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.x-v1:0[1m]`
* `MIX`: `a/b@2025[1m]`
* `MAX`: `v/` and 254 times `m`, 256 bytes. `OVER` has one `m` more.
* `ALL` as a URL segment:
  ``v%2F%21%22%23%24%25%26%27%28%29%2A%2B%2C-.%2F0123456789%3A%3B%3C%3D%3E%3F%40ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~``

These names are invented or live in tests only. `names_check.py` scans
production code and must stay green.

| ID | Test | Expectation |
| --- | --- | --- |
| T1 | consumer: each of 256 byte values first and later, rule `Open` | 93 accepted first, 94 later |
| T2 | consumer: lengths 0, 1, 256, 257 for each rule; Pi and Segment tables | Pi: `a/b`, `a/b/c`, `a//b` yes; `a`, `/a`, `a/` no. Segment: `.`, `..` no; `...`, `a/..` yes |
| T3 | check: 14 routes × `ALL`, `ARN`, `MIX`, `MAX` × typed and user default | exact bytes at the fake; for Gemini the literal segment |
| T4 | check: `opencode` on `opencode-acp`, `muse` on `muse-acp`, typed and default | delivered as named models; an `opencode` config without a `model` member counts as no model |
| T5 | check: fetched default on every fetchable route, name `MIX` | exact bytes |
| T6 | check: every `workflow run --profile` route with `--grant-model MIX` | exact bytes |
| T7 | check: 14 routes × `a/b c`, `a/` + DEL, `a/é`, `a/b` + TAB, `OVER` | exit 2; stderr equals the literal line of section 3 for the route; no launch, connection or store |
| T8 | check: `pi-rpc` with `noslash`; `gemini` with `..`; `--model=-x`; `workflow resume` with a bad `--grant-model` | the same, and the value is not in the output |
| T9 | check: durable run with 256-byte `X`, resumed with `Y`; both share the first 255 bytes | `Y` is `denied`; `inspect` shows `X`; resume without a model does not launch again |
| T10 | check: `model default set` with `MAX`, then `model list`; then `OVER` | listed exactly; refused with route and rule, file bytes and inode unchanged |
| T11 | check: `provider add --custom-model` with 256 and 257 bytes | first is read back exactly in a new process; second refused, database unchanged |
| T12 | consumer: `providertransport.model_valid` against `profilemodels.valid(…, .Segment)` over T1 and T2 inputs | equal everywhere |
| T13 | consumer: `origin_allowed` for Gemini and `ALL` | only the literal segment passes; raw, lower-case hex, double-encoded, one byte short and one byte long are refused |
| T14 | runhost unit test `profile_model_of_256_bytes_round_trips` | encode, decode and `profile_manifest_model` give 256 equal bytes; changing the last byte changes the fingerprint |
| T15 | existing literal records of `NOKOMDL1`, `NOKOPRF1`, `NOKOPRF2` and `models.conf` | still read; the tests already exist and must stay |
| T16 | modelargs unit test `refused_names_the_route_or_stays_silent` | table over every form and every silent case of section 5 |

`Cursor.effort_form` has no observable effect today: `cursor_reason` refuses
every effort, and with no effort Miko sends the plain name for each form. The
task therefore checks the source line. State this in the test and do not claim
a behaviour test.

### Mutation controls

`tests/custom_models/mutations.py` follows `tests/full_access/mutations.py`: it
copies the tree, requires the clean copy to pass, requires each anchor to occur
once, and requires each mutant to compile and fail with its label.

| ID | File and anchor | Replacement | Killed by |
| --- | --- | --- | --- |
| M1 | `profilemodels/models.odin`: `MAX_BYTES :: 256` | `MAX_BYTES :: 128` | profilemodels unit test |
| M2 | `profilemodels/models.odin`: the leading `-` condition | condition removed | profilemodels unit test |
| M3 | `providers/types.odin`: `t.n = u16(len(s))` | `t.n = u16(u8(len(s)))` | providers unit test, 256 bytes |
| M4 | `runhost/profile.odin`: `m.model_lens[i] = u16(len(model))` | `u16(u8(len(model)))` | T14 |
| M5 | `providertransport/policy.odin`: the unreserved test in `segment_is`, `c == '~' {` | `c == '~' \|\| c == '/' {` | T13 |
| M6 | `adapter/protocol_darwin.odin`: `literal_model = true,` | `literal_model = false,` | T4 |
| M7 | `cmd/noko/model_defaults_darwin.odin`: `modelargs.refused(args); bad {` | `modelargs.refused(args); bad && false {` | T7 |

M1 must use the `profilemodels` package test alone, because the `#assert` in
`adapter` would stop any larger build. M6 must fail T4 on **both** routes,
typed and as user default, so the runner requires `FAIL: T4 opencode-acp` and
`FAIL: T4 muse-acp`. `check.py` therefore reports every failure of a test before
it exits. One route is not enough: with the observer as it is today, M6 passes
the typed `opencode` case (step 9, `tests/model_discovery/check.py`).

## 10. The mise task

Add this after `verify:model-discovery`:

```toml
[tasks."verify:custom-models"]
description = "Verify custom model names: one transport rule, exact delivery on every route in the real debug and speed CLIs, encoded Gemini paths, 256-byte records, refusals that name route and rule, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-storage"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/profilemodels --forbid odin/modelconfig --forbid odin/adapter --forbid odin/flowrun --forbid odin/cmd --forbid vendor
python -B "$deps" odin/modelargs --require odin/modelconfig --forbid odin/modelconfig/store --forbid odin/cmd --forbid vendor
python -B "$deps" odin/providertransport --forbid odin/profilemodels --forbid odin/adapter --forbid odin/cmd
python -B tests/model_discovery/names_check.py
# No effort reaches Cursor today, so this option has no observable effect to test.
grep -Eq 'effort_form[[:space:]]*= \.Exact,' odin/adapter/cursor_darwin.odin
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in none speed; do
  mkdir "$d/$mode"
  for row in profilemodels:2 modelargs:7 providers:7; do
    package="${row%:*}"; count="${row#*:}"
    out=$(cd "$d/$mode" && odin test "$root/odin/$package" $opts -o:"$mode" -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  out=$(cd "$d/$mode" && odin test "$root/odin/runhost" $opts -o:"$mode" -define:ODIN_TEST_NAMES=runhost.profile_model_of_256_bytes_round_trips -out:"$d/$mode/runhost-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 1 tests?"
  odin build tests/custom_models/consumer -vet -vet-packages:main -o:"$mode" -out:"$d/$mode/consumer"
  "$d/$mode/consumer"
done
odin build odin/cmd/noko -vet -vet-packages:main,modelargs,modelconfig,profilemodels -debug -out:"$d/noko-debug"
python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,modelargs,modelconfig,profilemodels -o:speed -out:"$d/noko-speed"
python -B tests/custom_models/check.py "$d/cli" "$d/noko-debug" "$d/noko-speed"
python -B tests/custom_models/mutations.py "$d/mutations"
'''
```

Two more edits in `mise.toml`:

* Append `"verify:custom-models"` to the end of `[tasks.test] depends`, after
  `"verify:model-discovery"`.
* In `verify:model-discovery`, change `modelargs:6` to `modelargs:7`.

The three `deps.py` lines pass at the base commit and the shell text parses. The
task itself has not been run, because its tests do not exist yet. If `deps.py` reports an existing import that a
`--forbid` above excludes, fix the flag and report it; do not change packages.

## 11. Implementation instructions

1. Read `AGENTS.md` and the `odin-coding` skill. Run
   `git apply --check NOTES/draft.diff`, then apply it, leaving out its
   `odin/profilemodels/models_test.odin` hunk (that file is only a stub in the
   draft). Read every hunk against sections 4 and 5. If the diff is not
   available, make the changes of section 7 by hand; sections 4 and 5 define
   them.
2. In `odin/providers/catalog.odin` confirm that `valid_model` uses
   `MAX_MODEL` and `valid_label` uses `MAX_LABEL`.
   `tests/providers/check.py:528` requires a 129-byte label to be refused.
3. In `odin/cmd/noko/web_config_darwin.odin`, which imports both packages, add
   `#assert(configadmin.MAX_CHOICE_MODEL == providers.MAX_MODEL)` with that
   file's import names.
4. In `odin/aicli/types.odin` replace the four messages. Keep the enum names.
   * `Model_Invalid`: `--model must be 1 to 256 visible ASCII bytes without spaces, not starting with '-'`
   * `Protocol_Model_Invalid`, `Cursor_Model_Invalid` and
     `Http_Model_Invalid`: `--model and --grant-model must be the same model, 1 to 256 visible ASCII bytes without spaces, not starting with '-'`
5. Rewrite `odin/profilemodels/models_test.odin`. Keep two test procedures,
   because `verify:model-discovery` counts them. Use the T1 and T2 literals and
   compare `rule_text` with the three strings of section 5.
6. Add `refused_names_the_route_or_stays_silent` (T16) to
   `odin/modelargs/modelargs_test.odin`. Extend `input_bounds_are_enforced` in
   the providers tests with a 256-byte `text_make` round trip, a refusal at 257
   and the label limit of 128; do not add a procedure there.
7. Add `profile_model_of_256_bytes_round_trips` (T14) to
   `odin/runhost/profile_test.odin`.
8. Write `tests/custom_models/consumer/main.odin` (T1, T2, T12, T13). Print
   `FAIL: <ID> …` for each failure and exit 1 if there was any.
9. Update the old expectations. Change only the grammar or limit in each case,
   and replace a name that became valid with one that is still invalid (a space,
   a control byte or 257 bytes), so the refusal stays tested.
   * `odin/adapter`: `admission_test.odin:181,201`, `protocol_test.odin:44-60`,
     `cursor_test.odin:70-79,117`, `antigravity_darwin_test.odin:417`
   * `odin/agentpolicy`: `admission_test.odin:12,26-27` and the 128-byte limit
     below them; `admission_http_test.odin:51` (Gemini now accepts slashes;
     rename the test), `:168` (fields 7, 11 and 12 for Gemini)
   * `odin/turnprofile/turnprofile_test.odin:31,34-39,113-121`
   * `odin/modelconfig/modelconfig_test.odin:90,111-131`, and `:215`, where the
     `Bad_Default` row for `vend/a` on Codex becomes `..` on `.Gemini` with
     source `.Models_Dev`;
     `odin/modelfetch/modelfetch_test.odin:109-118`
   * `odin/providertransport/policy_test.odin:85-92`;
     `odin/httpturns/policy_test.odin:65`
   * `odin/aicli/cursor_test.odin:73-76`, `http_test.odin:167`
   * `odin/flowrun/flowrun_test.odin` near `:992`,
     `turns_darwin_test.odin:125` (a `[128]u8` buffer) and `:455-470`
   * `odin/runhost`: `prompt_turns_test.odin:283`,
     `profile_route_test.odin:53,56,66,87,256`, `profile_test.odin:328`
   * Python: `odin/runhost/tests/model_check.py:606-625`,
     `tests/local_cursor/check.py:304,435-439`,
     `tests/local_cursor/consumer/main.odin:137` (`a:b` becomes `a b`, so that
     `check.py:471` still sees `Invalid_Model`),
     `tests/protocol_routes/check.py:39,284-286`,
     `tests/standalone_profiles/check.py:397-409`,
     `tests/durable_routes/check.py:306-308`, and any matching literal in
     `tests/turnprofile_consumer` and `tests/durable_routes/consumer`
   * Observer: `tests/model_discovery/check.py:585` becomes
     `seen.add(json.loads(row["config"]).get("model", ""))`. Miko always writes
     `OPENCODE_CONFIG_CONTENT` for `opencode-acp` and only leaves out `model`
     (`vendor/miko/acp/launch.odin:74-84`). The present fallback to `explicit`
     reports the typed name as delivered when it was not.
   * Text: `odin/adapter/design.md:76,265,284`, `odin/aicli/design.md:195`
10. Correct the Quint models, the `modelconfig` replay driver and the comments
    of section 8. Run the replay task of each edited model.
11. Write `tests/custom_models/check.py WORK DEBUG SPEED` (T3 to T11). Import
    `Route`, `Home`, `Server`, `render`, `run` and `ROUTES` from
    `tests/model_discovery/check.py`; do not copy them. Before an Antigravity
    launch set that module's `NAMES["antigravity"]` to the name, because the
    fake `agy` offers it. Base T9 on `case_durable`. Print `FAIL: <ID> <route>`
    on failure. Accept `--only ID` for one binary, for use by the mutants. A
    draft run of the T3, T4 and T7 matrix took 73 seconds for one binary, so
    run routes in a thread pool of at most four. Two pieces of the imported
    module are shared and unlocked: `Home.count` (`check.py:62-66`) names the
    home directories, and `NAMES` is a global. So build every `Route` and `Home`
    on the main thread before the pool starts, give one route to one worker that
    runs its names in order, and run all Antigravity launches, including T6, in
    a single worker.
12. Write `tests/custom_models/mutations.py` (section 9). Put only M6 and M7
    through a CLI build.
13. Add the mise edits of section 10.
14. Run, in this order: `mise run verify:custom-models`; then `build:noko`,
    `test:adapter`, `test:agentpolicy`, `test:launch-profiles`,
    `verify:model-discovery`, `verify:model-list`, `verify:full-access` and
    `verify:packages`; then the tasks that own the other edited tests. Run them
    in the foreground and keep complete logs. `build:noko` took more than 600
    seconds here.
15. Compare each failure with section 12. Repair what this change caused.
    Record the rest without repairing it: `noko-suite-repair` owns older
    failures.

Do not edit `vendor/`, submodule pins or the gate. Do not delete tracked files
or remove tasks.

## 12. Evidence so far

Run on 2026-12-24 and 2026-12-25 on macOS, with fakes only. **No live provider
was called.**

* Base: `mise run build:noko` exit 0.
* Draft: the CLI builds with `-o:none`.
* Draft CLI trial, 200 of 200 checks as expected. The 14 routes delivered
  `ALL`, `ARN`, `MIX` and `MAX` exactly, both typed and as user default, and
  `opencode` and `muse` on their own routes. They refused `-x/y`, a space, DEL,
  a non-ASCII letter, TAB and 257 bytes with exit 2 and no delivery. Every
  refusal had the exact route and rule text, except the separate value `-x/y`
  on 13 routes, which keeps the parser's own message (section 5).
* Draft T9: a sealed run kept its 256-byte name, and a name differing only in
  byte 256 was denied.
* Draft unit tests: the failures seen were old-grammar expectations (step 9),
  the older failures below, and adapter tests that need fixtures from
  `test:adapter`.
* After the first review, on scratch copies with the draft applied:
  * `replay_check.py` with the unchanged `modelconfig` replay fails at
    `bad_default_run` (`expected bad_default actual ok`). With the four edits of
    section 8 it replays all 51 traces and still rejects its three mutants.
    `names_check.py` passes with them.
  * T4 against a CLI built with M6: today's observer passes typed `opencode`.
    The corrected observer fails `opencode` and `muse`, typed and as user
    default. With the unmutated draft both observers pass all four.
  * `refused` took the next argument after an empty `--model=`. The corrected
    hunk does not, and the `modelargs` tests pass with it.
* Not run: any mise test or verify task with the draft, a speed build of the
  draft, T5, T6, T8 in full, T10 to T14, T16, and mutants other than M6.

Failures at the base commit, unrelated and not repaired:

* `configadmin.record_round_trip_is_canonical`
* `main.config_unified_administration_uses_the_same_counter`
* `main.runtime_catalog_registration_composes_for_a_second_caller`

`noko-model-discovery.md` section 16 records more open failures
(`test:flowplan` consumer link, `test:planhost` mutant stage,
`verify:standalone-profiles` replay, parts of the durable-route CLI checks).
They were not rerun here.

### Review findings

The first design review had two blockers and two notes. All four were checked
against the code and are correct: B1 (`modelconfig` replay, section 8), B2 (T4
observer, step 9), the attached empty value (section 5) and the unlocked home
counter (step 11). The same search found three more places that step 9 had
missed: `tests/local_cursor/consumer/main.odin:137`,
`odin/adapter/antigravity_darwin_test.odin:417` and
`odin/modelconfig/modelconfig_test.odin:215`.

## 13. Gekko gaps

None. This slice has no Metal, window or rendering code, and the repository
contains neither Gekko, Emaki nor Bukko. No code duplicated between Emaki and
Bukko was seen, because neither is visible from this checkout.

## 14. Left open on purpose

* Names with spaces, non-ASCII names and names over 256 bytes. Miko refuses
  them, so this needs a Miko change first.
* Pi always uses OpenRouter and needs `PROVIDER/MODEL`.
* Gemini sends the whole name as one segment under `models/`. Tuned models
  under another collection are not reachable.
* The provider registry and the config assistant keep their wider metadata rule
  (UTF-8, inner spaces) and the reserved ID `default`
  (`noko-providers-graphql.md:108`). Old rows must still read. Launch checks the
  name again. Launch routes treat `default` as an ordinary name.
* `workflow call`, single-step and research commands have no model option. They
  take the config default.
* Public HTTPS transport stays disabled (`httpturns.PUBLIC_TRANSPORT_READY`).
  Its Gemini path rule is updated so that it is correct when enabled.
  Later change (N07, built but not yet verified): entry programs install a public
  transport while this constant stays false, see
  [noko-http-models.md](noko-http-models.md).
* Whether a provider knows a name is not checked. The provider's own error is
  the answer.

## 15. Implementation results (2026-12-25)

Passed: `verify:custom-models` (T1 to T16, mutants M1 to M7 killed),
`build:noko`, `test:adapter`, `test:agentpolicy`, `test:launch-profiles`,
`verify:model-discovery`, `verify:model-list`, `verify:full-access`,
`verify:packages`, `test:aicli`, `test:flowrun`, `test:runhost`,
`test:adapter-consumer`, `verify:protocol-routes`, `verify:durable-routes`,
`verify:http-turns`, `verify:providers`.

Changed beyond the design's file list:

* `odin/flowrun/tests/check.py`, `odin/aicli/tests/check.py`,
  `tests/standalone_profiles/check.py`: expected the old message for a refused
  typed name. They now expect the route and rule.
* `tests/provider_transport/loopback_tls/adapter-manifest.json`: the pinned
  SHA-256 of `providertransport/policy.odin` follows the reviewed change. The
  loopback check then passed 48 of 48 cells.
* `tests/model_discovery/check.py`: the observer is now `peer_model`, so the new
  check can share it.

Still failing, in parts this slice did not change and did not repair:

| Task | Failure |
| --- | --- |
| `verify:local-cursor` | pins Miko `7d9eb47`, the checkout has `8eaa64a`. The later steps (quint check, replay with mutants, CLI and consumer check, debug binary only) passed by hand |
| `verify:standalone-profiles` | the replay driver does not handle `Http_Turn`, so the changed `Select.qnt` is not replayed. Quint tests and check, and the CLI check with a debug binary, passed |
| `verify:provider-transport` | `deps/host-cmd` names the missing `odin/cmd`; the replay consumer uses removed `Trace` names; launch acceptance finds `mise.toml` untrusted under its HOME |
| `verify:durable-window` | `runstate` package boundary: forbidden `vendor/raven` |
| `test:codex-route` | `missing-model` expects a refusal, but Codex `ai run` may launch without a model. All other cases passed with that one skipped |

Not run: the rest of `mise run test`, including `verify:cli-matrix`. The speed
binary was not used in the two hand runs above.
