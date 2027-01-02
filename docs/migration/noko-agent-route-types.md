# Adapter entry and client deadlines

First design. Implementation waits for explicit approval from the read-only design reviewer.

## Contract and ownership

For every existing public call, preserve the first refusal, selected driver,
configuration, effects and receipt. The sole intended outcome change is a
confirmed ACP or Pi client deadline missed by the adapter clock sample.
Keep the existing local Cursor mapping.

Keep one private Entry enum in `odin/adapter`. Use Plain, Antigravity,
Protocol, Cursor and HTTP. The owning wrapper selects one value. Carry it
through `run_step_core`, admission, session configuration and prompt return.
Keep Route as the requested target. Never derive entry authority from Route.
Use exhaustive decisions and reject unknown values. Only HTTP sets the
grant provider and base. Keep driver construction in the existing host files.
Pure decisions need only the shared Miko agent types and scalar inputs.

Keep the public `admission_reason` signature, including positional defaults
and named flags used by `odin/aicli/http_test.odin`. Confine booleans to this
read-only shim. After the common prefix, decode against the requested route.
Plain Claude and Codex ignore flags today. Antigravity requires acp, the five
protocol routes require protocol, local Cursor requires cursor and the five
HTTP routes require http. Explicitly return Unsupported_Route for a missing
required bit or unsupported route, even with other bits set. Extra bits
currently ignored must stay inert. Never select the first set bit or pass
a combination into execution. Test all 16 masks against each route.
Preserve concrete wrapper guards separately. A wrong target with a cleared
driver still yields Invalid_Driver. Keep the empty Launch checks on the
caller-supplied HTTP entry. Preserve `plan_protocol` as a grant planner
with its own scope and an empty dispatch on refusal.

### Ordered admission

1. Preserve duplicate handling and the Fresh to In_Flight reservation before
   any caller clock or cancel callback. A duplicate changes nothing and polls
   neither. Consume a fresh grant once even on refusal. Keep absolute deadline
   reuse and saturating relative computation.
2. Check driver callbacks, identity validity, then identity and route agreement.
   Check entry eligibility before grant contents. Reject foreign grants.
   Check ownership, grant route where present, and HTTP provider and nonempty
   base here. Plain and Antigravity reject home or tmp overrides here.
3. Share the ordered checks for either permission unspecified, either side
   above Deny_All, then tools other than NoTools. Return Permission_Required,
   Permission_Escalation or Tools_Unavailable respectively.
4. Keep explicit route bodies in `plan.odin`. Reject unsupported features
   before prompt and model checks. Preserve all byte bounds and grammars.
5. Share the final limit resolution and then the optional cancel poll.
   Invalid_Limits wins over Cancelled. Never poll on an earlier refusal.
   No refused turn configures a driver, opens, starts or publishes output.

| Body | Ordered distinctions within step 4 |
| --- | --- |
| Claude Code and Codex | Preserve Claude Unset or Medium and Codex trusted profile. Reject scratch. Validate prompt pair then model including Medium grammar. Check executable, workdir, environment names then values. Codex requires exactly equal HOME and CODEX_HOME values in two entries. |
| Antigravity | No effort, system prompt or trusted profile. Validate prompt then strict model then exact model grant. Check clean executable ending in `/agy` with the current minimum length, disjoint clean work and scratch, then empty environment. |
| Pi RPC and Cursor, Kiro, OpenCode and Muse ACP | No effort, system prompt, trust, home or tmp override. Validate prompt and both route models before equality. Match launch tuple exactly. Reject environment before executable placement then disjoint work and scratch checks. |
| Local Cursor | Require trust and forbid scratch, effort and system prompt. Validate prompt and both models before equality. Match executable, work, home and tmp. Reject environment then check three disjoint roots and outside executable. Keep Invalid_Working_Dir for this path check. |
| Cursor API, OpenAI, Anthropic, Gemini and OpenRouter | Reject launch fields, trust, effort and system prompt. Reject environment **before** prompt. Validate both models then equality. Only OpenRouter allows slash segments. |

Keep one attempt and no fallback, tools, search, resume or new authority.
Keep Darwin checks before input and dispatch where currently required.
`adapter/protocol_paths_darwin.odin` checks canonical identity, access,
ownership, modes and empty private directories. `flowrun/standalone_darwin.odin`
allows a nonempty agy workdir. `flowrun/decide.odin` repeats the basename rule.
`runhost/profile_host_darwin.odin` has profile-specific confinement and
identity rules. Leave these helpers in place. No dependency, gitlink,
profile, ledger, CLI policy, transport or network changes.

## Deadline evidence

At Miko pin `7d9eb475`, check the actual prompt error before sanitizing it.
Only a matching concrete adapter-owned entry and route may supply local
expiry through Transport with signed code `-1001`.

| Source under `vendor/miko` | Evidence and decision |
| --- | --- |
| `cursor/stream.odin`, `launch.odin` and `driver.odin` | Local liveness and launch checks return timeout_error. Exit status is Process. Retain local Cursor behavior per `noko-local-cursor.md`. |
| `acp/stream.odin` and `exchange.odin` | Local waits and terminal deadline checks emit the pair. Peer error replies become Protocol without the peer code. Include Antigravity and all four protocol ACP profiles. |
| `pi_rpc/launch.odin`, `driver.odin` and `frames.odin` | Local timeout_error and Timeout fault emit the pair. Provider Transport status is u16 and cannot equal the sentinel. Include Pi RPC. |
| Claude, Codex, injected drivers and all HTTP routes | No trusted pair. Preserve clock, backstop and settlement rules. Codex can carry peer RPC codes. HTTP accepts a caller driver. |

Keep the pin assumption explicit in host tests against each concrete
constant and error path. Never infer expiry from text, code alone, a peer
field, or a public flag. Recheck provenance on pin changes. Leave any
unproven extension open.

Keep the remaining budget clamps and clock reads in place. On failed
prompt return with no prior cause, use sampled expiry OR proven local expiry
as the input to `machine_prompt_done`. Success never acquires expiry.
Cancelled alone supplies no clock evidence. Open, close and stale callbacks
cannot supply this prompt fact. Preserve live clock polling from Admitted
through Prompting and the first latched cause. Keep `classify` D1 through
D10 including violation priority and D4a. Deadline yields Timed_Out.
Keep raw diagnostics, exposure, retry advice, usage, cleanup and evidence
under the existing receipt rules. Never retain error text.

## Acceptance

* Exercise the real wrappers and importing consumer. Check exact reasons,
  callback order, reentrant duplicate refusal, selected vendor, model,
  options and zero calls on refusal. Pair foreign grants with missing
  permissions, escalation with tools, invalid models with unequal grants,
  HTTP environment with bad prompt, nested roots with cancellation and
  invalid limits with cancellation. Cover aliases, sibling prefixes,
  noncanonical paths, wrong basename, private directory and mode failures.
* Use a controlled adapter clock still below deadline while each concrete
  local client exhausts its bounded budget against a stalled offline mock.
  Check the returned pair and Timed_Out. Send an ACP peer error carrying
  `-1001`, Pi provider 429 and Codex RPC error. Inject identical Transport
  codes on plain and HTTP entries. Check ordinary failure before expiry,
  wrong kind, adjacent codes, cancellation and independent clock equality.
  Check success followed by stale clock, open failure and close timeout.
* Drive the real machine in both orders. PermissionDenied then expiry keeps
  Permission_Denied. Live deadline then denial while Prompting keeps Deadline
  and counts a late event. An out-of-phase event records a violation.
  Repeat with host cancellation, sink refusal and exhausted limits.
  Assert exact cause, phase, counters, final reason and receipt.
* Exercise real debug and `-o:speed` CLI binaries through the existing
  protocol, Cursor and HTTP fixtures and affected local launch modes.
  Check argv and stdin refusal before dispatch, exact mock handoff,
  success bytes, empty failure stdout, sanitized diagnostics, timeout 124,
  cancellation 130, no second launch and bounded cleanup.
* Use checked allocators and allocation failure injection. Decisions allocate
  nothing. Borrow grants, options and sinks only for the synchronous call.
  Close held handles once. Release owned grants and outcomes with their
  original allocator on all paths. Check leaks and double release.
  Run `verify:packages`, compare transitive imports before and after and
  compile an external consumer. Require private helper access to fail
  specifically for visibility. Keep parser and provider internals out of
  pure decisions.

## Independent proof and replay

Extend the adapter Lean checks with an executable finite decision and a
theorem for all entries, routes, error kinds, signed codes and prior causes.
For a valid Prompting return with no sampled expiry, a new Deadline occurs
iff the cause was empty and the exact owned pair above failed the prompt.
Prove prior cause stability and success preservation. Check the theorem
and boundary evaluations with pinned Lean. No admits or new axioms.
The theorem assumes driver provenance. Native fixtures check that assumption.

Keep existing proofs and replays. Add an independent Quint transition model
with init and post-state operation inputs. Require deterministic witnesses
for route mismatch, competing refusals, local versus peer errors, both
denial orders and stale clocks. Replay decoded inputs through production
admission, prompt decision, machine and classifier in adapter tests where
private access is needed. Compare every observable from init onward.
Reject malformed traces. Require valid traces to expose targeted mutants
that swap check order, accept a wrong entry, trust any code, omit Pi or ACP,
overwrite denial or expire success. Verify the specific mismatch.
Keep minimized reproducible failures under tests.

## Integration handoff

Wire new pinned commands in `mise.toml` through the scoped tasks and
aggregate `test`. Preserve every existing gate. Fail on missing prerequisites,
witnesses or incomplete logs. Use synthetic fixtures only. Allow isolated
mock processes and fixture loopback only. No shell payloads, live providers,
credentials, user data, external services or interactive activity.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch and TMPDIR, TMP
and TEMP. Clean only that run. Separate binaries, traces and logs under
`.raven`. Keep complete log paths and final exit statuses.

After approval and implementation the verification node runs once in foreground.

```sh
git diff --check HEAD
mise run --jobs 1 test:adapter ::: test:adapter-consumer ::: verify:protocol-routes ::: verify:local-cursor ::: verify:http-turns
```

The coordinator runs `mise run test` on integrated sources. All checks remain pending.
