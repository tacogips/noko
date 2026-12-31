# Native X offline acceptance

The driver imports the production X parser, credential policy, executor,
stream reader, private digest storage, and saved-workflow compiler and
dispatcher. The Python peer supplies independently authored responses and
captures the method, authority, path, ordered request sequence, framing and
body. The shipping CLI probe exercises help, private credential import and
the registered catalog lifecycle with networking disabled.

Use macOS, the pinned Odin compiler and OpenSSL 3 for the combined run.
The coordinator supplies private paths under its verification root.

```sh
odin check tests/socialnative/x/driver -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin check tests/socialnative/x/saved -no-entry-point -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin check tests/socialnative/x/writer -no-entry-point -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access

odin build tests/socialnative/x/driver -o:none -out:"$X_DRIVER"
python3 -B tests/socialnative/x/probe.py --driver "$X_DRIVER" --noko "$NOKO" \
  --openssl "$OPENSSL" --work-root "$X_WORK_ROOT"
```

The existing `probe.py --driver "$X_DRIVER"` entry runs the driver suite.
Run the CLI and registered catalog assertions separately when collecting
distinct evidence.

```sh
python3 -B tests/socialnative/x/cli_probe.py --noko "$NOKO" --driver "$X_DRIVER" \
  --openssl "$OPENSSL" --work-root "$X_WORK_ROOT"
odin test tests/socialnative/x/saved -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$X_WORK_ROOT/x-saved-tests"
odin test tests/socialnative/x/writer -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$X_WORK_ROOT/x-writer-tests"
```

The fixture owns a private temporary directory, the ephemeral TLS certificates,
the loopback listener, and all subprocesses. The driver uses the existing
`transport.Test_Setup` with the three exact X audiences and a resolver that
returns no fallback addresses. The child sandbox permits only the peer port
on loopback for driver transactions and denies all network access for the
shipping CLI. It also denies access to the user's real Noko directory and
Keychains. The fixture closes requests, waits for each child, joins its peer
thread and deletes its own temporary directory. The CLI's auth probe generates
an independent Ed25519 verifier for synthetic tokens and checks the protected
store's nonsecret login observations between commands.

## Driver interfaces

The peer owns the CA and port. The caller creates a mode-0700 fixture directory
and supplies its absolute path as the first argument. Run provision and
operation invocations in the same private directory so process restarts reopen
the same approval and receipt.

```sh
"$X_DRIVER" "$SESSION" "$CA" "$PORT" provision xw writer '' '' 18:create_post
"$X_DRIVER" "$SESSION" "$CA" "$PORT" create_post --account xw --grant create_post \
  --arguments '{"text":"Hi"}' --select id --plan
```

Provision accepts one account, a fixture role, comma-separated exact targets,
comma-separated exact roots, and one or more `ID:canonical-right` entries.
An empty target or root is the explicit empty coordinate. Role values are
`reader`, `writer`, `writer-twitter`, `writer-x-oauth1`, `legacy-upload`,
`legacy-status` and `application`. The fixture supplies credentials and scope
sets appropriate to the selected role. Rights and target digests come from
the reviewed case inputs. The driver calls the real account policy and login
checks before provisioning.

An ordinary driver operation emits a line containing exit class, category,
confirmed phase count and durability, followed by any production output.
The process itself exits nonzero for a fixture setup error. The peer checks
both layers. Streams emit selected records followed by exit class, event count,
and end reason. The runner supplies the driver clock and fault coordinates
through fixture-only environment variables when needed. Local and SDK inputs use the bounded stdin paths described below. The driver owns no
configuration outside its fixture directory.

The writer GraphQL consumer takes `writer-graphql DOCUMENT CANONICAL_FLAGS`.
The flags supply the canonical account and grant envelope and the production
GraphQL decoder supplies the frozen arguments and projection. Use identical
flags and the same document for preview and apply.

The saved consumer takes `saved MODE FILE SEQUENCE RUN ACCOUNT RIGHT
[INTENT CONFIRM] [--selectors ORIGIN CREDENTIAL]`. Use a private definition
basename in the session, `preview` to seal a stored effect, `fresh` to
check and dispatch a new ticket, and `resume` to reopen. A dash omits one
selector. The public compiler owns the view and the driver borrows it through
the synchronous call. The library fixture uses an explicit catalog coordinate.
The shipping CLI test separately registers and reloads the actual catalog
snapshot, and checks the durable host result on terminal resume.

The local storage consumer takes `digest-fixture ACTION BACKEND digest FLAGS`
and reads the historical digest packet from stdin. Its fixed synthetic
capability is scoped to the selected fixture file or SQLite image. All
backing state and receipt evidence goes through the production digest APIs.
It never creates a provider account. The runner uses the normal execution
entry with a fault callback to interrupt the post-replacement sync and uses
the public status entry to reopen.

## Evidence boundaries

Expected operation names come from the frozen inventory. Writer fixtures
use the B/P method, wire paths, typed arguments and select results, including
the historical attachment chunk sizes and filenames. The acceptance cases
record negative controls for grant substitution, missing required fields,
forged confirmation, selector and snapshot changes, replay, lost delivery,
stale prior state, durable partial outcomes, and stream frame boundaries.

In this checkout the final CLI and saved integration is owned separately.
The probes exercise the reviewed interfaces and may fail before that join.
The independent suite still needs coordinator execution against the integrated
commit. The shipping CLI leg exercises local transactions and preflight,
while provider-facing TLS runs through the driver and saved dispatch seams.
The protected chat unit test checks private input lowering and selected
payload matching. A full protected chat TLS transaction needs the integration
owner's private input and output binding.
