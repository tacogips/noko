# Frozen standalone companion fixture oracle

The [standalone companion contract](../../docs/migration/standalone-companions.md#execution-slices-and-proof-boundaries)
defines the expectations here. The three `oracle-*.manifest.v1` files
are literal ASCII with LF endings, including the final LF. The set-specific
host contents and build IDs differ. All contents, digests and signer
identifiers describe synthetic fixtures. The literal payload bytes are
inert samples for byte and parser tests.

`fixture_oracle.py` exposes the clean manifest bytes, exact path/kind/mode
inventories for the kit and prefix, and named malformed manifests. Paths
are relative to the observed tree, with `.` denoting its root. The kit
fixture uses a private root and payload directory, with private metadata
files. In the fixture receiver, enumerate actual entries independently and
compare them with these tables. The manifest lists payload entries only.
The ordinary release and desktop inventory controls retain their existing
artifact checks.

Each malformed manifest changes a single field, record, framing boundary
or record order starting from the clean manifest for its set. Use the
literal bytes for pure decoder inputs. In a receiver test targeting a later
gate, arrange valid fixture trust and an external pin for the supplied
bytes so an earlier unrelated refusal cannot satisfy the case. For
authentication controls keep the baseline bytes and observations intact
apart from the named change. The offline controls describe fault inputs
and required boundaries for later acceptance. They carry no keys or
signatures.

`launch_oracle.py` gives exact ordered projections for deterministic
launch fixture schedules. The observer supplies its own case identity,
events, outcome and reap confirmation. It must compare the entire result
with `assert_observed`. Keep the original spawn flags and PID/group
ownership, syscall arguments and results, descriptor identities, transfer
byte counts, child entry marker and returned wait status in the recorder.
Project the actual leader to 41, its group to -41 and a foreign returned
PID to 42. A denied path's close batch includes every remaining owner.
Projection must preserve attempted signals even if they failed, and
preserve each interrupted wait. A repeated stop adds no syscall. Missing
or extra operations are mismatches, including a cleanup SIGCONT with
zero entry markers or requests.

Use the separate pre-launch, live guest and post-spawn rebind cases at
their own barriers. Preserve the existing Apple before-launch
APP_UNAVAILABLE exit 5 expectation. The complete voice listen schedule
uses a fixture peer that completes and allows the recorder to drain.
Retain existing resumed-child escalation and native protocol checks in
their own fixtures. For Apple post the valid schedules expect a single
script dispatch and unchanged center under each helper condition. The
invalid schedule expects no dispatch.

`LAUNCH_CONTROLS` are one-site changes to a clean expected transcript.
The lightweight tests require each changed transcript to fail exact
comparison. For a native control, perturb the native fixture at the
corresponding call site and compare its actual record against the original
expectation. The controls supplement the existing directed model
inventory, replay, Apple, voice, installer and publication gates.

The coordinator can run the oracle self-tests from the checkout root
with `python3 -B -m unittest discover -s tests/standalone_companions -p test_fixture_oracle.py`.
The self-tests read the frozen manifest files and use synthetic in-memory
transcripts. Native recorder, trust doubles and integration execution
belong to later slices.
