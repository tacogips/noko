# Browser account launch model

[Slice A](browser-account-session.md#a-isolate-the-launch-and-origin) defines the launch boundary. The standalone model is `odin/localweb/account.qnt`, module `account`. Its initial state is a fresh candidate process. The production step covers entry selection, parsing, mount exclusion, private read-only preflight, bind, election, publication, readiness, closed admission, framing, sends, observation, drain and ordered cleanup.

## Input projections

| Model input | Concrete boundary |
| --- | --- |
| `parse` | Serve entry precedence followed by the first grammar or environment refusal. `nonleading` hands off to the existing grammar. A mixed quota or client form still has its existing usage refusal. `valid` means an explicit canonical decimal port in 1…65535 except 80 and the literal matching localhost HTTP origin. |
| `mount`, `preflight` | Independently check direct host mount exclusions and the root walk, private attributes, disjointness, origin round trip and pins around load. `absent` means the image is absent inside an existing private root. `home_initially_absent` supports the intended-path check and the recheck after state setup. Refusal classes can represent the first failing check in a multiply invalid input. |
| `bind`, `elect`, `publish`, `announce` | Observe listener endpoint and nonblocking setup, independent private control ownership, absent record under the publication lock, fresh ownership and successful numeric readiness output. The model records port equality directly. The separate port theorem and native tests must exercise concrete arithmetic, bounds and aliases. |
| `compete`, `withdraw`, `replace`, `restore`, `pins`, `poll`, `control` | Model the current name-to-pin and authority observations independently from the loss latch. `replaced` includes equal bytes under a different file identity. `restore` returns the original pinned record and does not clear the latch. `pins("match")` restores the entire observed conjunction. When several checks fail, the cleanup-path mismatch class takes precedence in the projection. Other pin and authority failures are equivalent for serving and leave exact-record teardown eligible. A busy attempt can refuse without observing the record. |
| `route`, `frame`, `send` | Supply the shared head-admission result or a route class, with the candidate Host spelling. `health` is the admitted public health GET. Numeric root navigation retains the admitted raw GET, Origin and fetch-metadata refinements of the existing selector. Model the accepted zero-body frame, including a complete empty chunked frame, and the rejected frame classes. Framing inputs are classifications from the relevant transport branch. A send distinguishes first delivery and continuation, as well as failure. |
| `stop`, `drain`, `close_control`, `unpublish`, `release` | Close admission and suppress queued sends, drain while holding ownership, close owned control, remove only the exact record under current cleanup pins, then release the bound listener. A competitor or substituted path is preserved. |

One incumbent is represented by conflicting bind/control outcomes or a foreign publication. The one modeled candidate never acquires another incarnation. Concrete ports and identities collapse to the equality tests used at each boundary, with neither successful rebinding nor identity reuse inside a run. One arbitrarily selected public reply slot suffices to express suppression because authority loss is global and each slot makes the same independent check. A separate control observation can clear that slot. Other requests are irrelevant to its state, except that any observation of authority loss takes the common drain transition. Environment observations may change between any two operational cuts. No unobserved interval implies a successful authority check. No fairness or finite-time recovery is claimed.

The exhaustive step has no search-depth cutoff. Directed runs cover public launch and shutdown, ordinary handoffs and help, launch refusals, closed dispatch on both Host spellings, framing, a busy attempt, unobserved replacement and restoration, observed loss and restoration, first and continued send suppression, and preservation at cleanup. The model records the projected operand on every event and the event result and effect in its successor. The effect alphabet permits read-only preflight and public reply bytes. Native checks still need to show zero session database creation, zero protected handler dispatch and live incumbent usability. All lifecycle and account URLs enter the closed refusal branch.

## Coordinator commands

Run in the coordinator-owned verification environment from the checkout root. Set `trace_dir` to an existing private directory under this checkout’s `.raven`. Apply the two-heavy-job limit, retain complete logs and final exit statuses, and keep model and replay evidence separate.

```sh
model=odin/localweb/account.qnt
raven veil install --check
python3 -B scripts/migration/formal.py raven quint check "$model"
python3 -B scripts/migration/formal.py quint run "$model" --backend rust --invariant safe --max-samples 1000 --max-steps 40 --seed 12345
python3 -B scripts/migration/formal.py quint test "$model" --backend rust --match '_run$' --seed 12345 --out-itf "$trace_dir/{test}.itf.json"
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$model" --invariant safe
```

For each row run the following with its `property` and `mutant`. These steps drive the ordinary initialization to exactly one changed guard. The directed mutation runs pin the same violation without depending on the Rust search distribution.

```sh
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" "$property" --step "$mutant" --seed 42 --sim-samples 20000 --sim-steps 20
```

| Property | Mutant step | Directed counterexample | First violating observation |
| --- | --- | --- | --- |
| `canonicalOrigin` | `numericOriginStep` | `numericOrigin_counterexample_run` | Ready despite a numeric configured origin. |
| `exactBind` | `wrongPortStep` | `wrongPort_counterexample_run` | Ready after a mismatched bound port. |
| `isolatedMount` | `mixedGrantStep` | `mixedGrant_counterexample_run` | Ready with an ordinary grant co-mounted. |
| `publishedBeforeReady` | `prematureReadyStep` | `prematureReady_counterexample_run` | Ready before publishing the record. |
| `noOverwrite` | `overwriteRecordStep` | `overwriteRecord_counterexample_run` | Existing foreign record overwritten. |
| `currentAtReadiness` | `stalePublicationStep` | `stalePublication_counterexample_run` | Ready after the record was replaced. |
| `numericDocumentOnly` | `localhostDocumentStep` | `localhostDocument_counterexample_run` | Localhost navigation selects a document. |
| `publicOnly` | `protectedFallbackStep` | `protectedFallback_counterexample_run` | Protected handler dispatch on the request that should be refused. |
| `lossAbsorbing` | `restoreLostStep` | `restoreLost_counterexample_run` | Restored record reactivates a lost owner. |
| `currentAtSend` | `staleSendStep` | `staleSend_counterexample_run` | Public reply resumes after replacement. |

The required Veil result is exhaustive. A missing engine or a 180-second timeout leaves the gate open. Rust simulations and expected mutant violations are separate obligations. Apply the reviewed native-first policy before any single-model fallback. Record the source digest, import closure, Raven revision, tool versions, engine, options, seeds, reached states, verdict, exit status and complete log path. The first concrete replay should resolve only projected operands into synthetic fixtures and compare actual launch and selector outputs. Keep the native port proof, current replay, native mutations, installed launch and unchanged applicable gates open until each has its own evidence.
