# noko specialist

Delegate tasks of a private work board to specialists and run specialist jobs.

## Commands

```text
noko specialist preview --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME --worker HEX --reviewer HEX --ttl S --input TEXT
noko specialist delegate|renew|run|handover|release|resume|retry --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME EDIT [--json]
noko specialist submit ID --workflow W --specialist-config FILE [--variables JSON] [--state-root PATH] [--catalog-root PATH]
noko specialist status|cancel ID [--state-root PATH]
noko specialist smoke [--state-root PATH]
noko specialist reconcile [--state-root PATH] [--working-dir PATH]
noko specialist reconcile --event-id ID --expected-generation N --remote-receipt-id ID
noko specialist reconcile --task-id T --request-id R --expected-version V --outcome O --evidence E
noko specialist execute ID [OPTIONS]
noko specialist serve [OPTIONS]
noko specialist tracker enroll --task ID --expected-version V --tracker-policy FILE [--state-root DIR]
noko specialist tracker status --task ID --tracker-policy FILE [--state-root DIR]
noko specialist catalog [--working-dir PATH] [--state-root PATH]
noko specialist catalog-refresh [--working-dir PATH] [--state-root PATH]
```

## Examples

```sh
noko specialist catalog
noko specialist --help
```

## Notes

EDIT is `--profile local --target local --operation noko.specialist.ACTION --write
--expected VERSION --request HEX --signature HEX`, signed offline; no private key is read.
`run` and `execute` may start an agent and need `--authorize-launch`. The designated reviewer
accepts or rejects with `noko work`. See `noko specialist --help`.
Each job leaf prints its options with `--help`: see `noko specialist execute --help` and
`noko specialist serve --help`.
Exit 0 success, 1 failure, 2 usage. See `noko help drone`.

## Classify inbound Matrix work

Use a published classifier workflow and a private policy for one Matrix account
and room. The policy file belongs to the service user, has mode `0600` or `0400`,
and sits in an owner-only directory. Use the same launch grant options as
`specialist execute`. Add `--once` for one intake, classification, dispatch and
delivery pass. Without it the service watches for new work.

```sh
noko specialist serve --transport-config "$MATRIX" --classifier "$POLICY" \
  --state-root "$JOBS" --catalog-root "$CAT" \
  --authorize-launch --claude "$BIN" --home "$PRIVATE"
noko specialist status "$TASK" --state-root "$JOBS"
noko specialist cancel "$TASK" --state-root "$JOBS"
```

A policy names the published classifier and up to 64 eligible specialist IDs and
their distinct published workflows. List the IDs that should win first in
`priority`. The account and room must match the Matrix configuration.

```json
{"account":"desk","room":"!desk:example","classifier":"triage","eligible":[{"id":"billing","workflow":"invoice"},{"id":"support","workflow":"help"}],"priority":["support"]}
```

Publish the classifier as a `noko-local-v1` workflow with two steps. Its entry
literal contains fixed instructions and the eligible IDs, followed by a newline
and a final line containing exactly `{{message}}`. The next step is one terminal
agent. The runner inserts the original message as a JSON string and restricts
the classifier agent to no tools. The launch route must support that
restriction. A workflow may omit `agentSandbox` or state one of its normal
authored levels. The destination keeps its published access and receives the
original message through normal literal filling.

The classifier returns a single JSON array of votes, with up to one vote per
eligible ID. Each vote has exactly `specialistId`, `kind` and `reason`. The allowed
kinds are `claim`, `clarify` and `status`. Priority resolves competing claims,
then lexical ID resolves unranked ties. A status vote with a claim requests
routing clarification. A status vote on its own shows tasks visible to the
sender and thread. Explicit Matrix status and cancel commands use their existing
scoped control path.

Serve refuses mixed fixed routing, variables, mock and tracker routes in
classifier mode. Policy, catalog or launch grant refusal prevents a classifier
call. A malformed answer, failed call or changed authority holds the task.
`specialist status` shows the classification phase and a bounded reason code for
marked work. Results and logs carry no model reason text. One-shot serve reports
a classifier refusal after processing the other eligible jobs. Continuous serve
can keep processing other work.

The reservation takes effect before the provider call. A restarted service holds
a stranded reservation as indeterminate because an earlier call may have run.
Cancel the task and submit a fresh Matrix event to request another attempt.
A committed selection can resume under a matching classifier policy, catalog
revision and launch grant. Running dispatches and delivery receipts use the
existing reconciliation commands.

## Enroll Wrike deliveries

For enrolled Wrike deliveries, pass `--transport-config FILE --tracker-policy FILE`
to `specialist serve`. Find the unresolved event in `specialist tracker status`,
then preview and approve it with the Wrike connector. See
[Wrike tracker](../../../docs/connectors/wrike-tracker.md) for setup and recovery.
