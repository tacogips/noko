# Native reconciliation verification

Independent native and CLI checks of `docs/migration/noko-event-reconciliation.md`.
Nothing here is wired into `mise.toml`. The coordinator owns that wiring and the runs.

## Files

| Path | Kind | Covers |
| --- | --- | --- |
| `odin/eventstore/policy/policy_bound_test.odin` | pure Odin tests | binding grammar and limits, queue and quarantine receive rule, shared deliver and ack gate, retry soundness over every fact combination, version 2 frame layout and bindings |
| `odin/eventstore/store_bound_darwin_test.odin` | native Odin tests over private stores | v1 compatibility, v2 binding, revisions and sinks, retry grant and refusal at every interruption cut, idempotent repeats, simultaneous writers, quarantine, corruption, unsafe directories, hot journal, signed limits, lost reply, allocation and descriptor balance |
| `tests/event_reconcile/native/check.py` | Python acceptance harness | real debug, `-o:speed` and fault-enabled executables: usage, help, v1 and v2 cycles, permissions, corruption, a crash at every fault point, arm and loss, races, kill and signal, full disk, lost replies, overflow, inert fault controls |

## Invocations

Native tests, each in both optimization modes, from the checkout root and inside the
Raven shell the other event gates use:

```sh
root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
mkdir -m 700 "$run/store-none" "$run/store-speed"
for mode in none speed; do
  odin test odin/eventstore/policy -vet -o:$mode -define:ODIN_TEST_THREADS=1 \
    -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$run/policy-$mode"
  odin test odin/eventstore -vet -o:$mode -define:ODIN_TEST_THREADS=1 \
    -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
    -define:EVENTSTORE_TEST_ROOT="$run/store-$mode" -out:"$run/store-$mode-bin"
done
```

`ODIN_TEST_NAMES` can select tests; every new test starts with `eventstore_policy.bound_`
or `eventstore.bound_`.

CLI acceptance. With no arguments it builds the three executables into private scratch:

```sh
.raven/raven builds run -- python3 -B tests/event_reconcile/native/check.py
```

or with prebuilt absolute paths (debug, speed, fault in that order):

```sh
python3 -B tests/event_reconcile/native/check.py DEBUG_NOKO SPEED_NOKO FAULT_NOKO
```

The fault executable is `odin build odin/cmd/noko -o:none -define:EVENTSTORE_FAULTS=true`.

## Known limits

* A unit test cannot kill itself, so the native tests build each cut from the durable
  rows and files that cut leaves. The harness kills real processes at the same cuts.
* A failed directory sync followed by a failed cleanup, and a different effective UID,
  cannot be produced without a privileged or injected fault and are not covered.
* The external consumer package and compiler dependency reports are outside these paths.
