# Connector terminology and Google Service examples

Design for `connector-terminology` at `76fc0a7999a64b412362b17bcce27ce14c235484`. Documentation only.

## Evidence and invariant

A user should be able to trace each current command to a production dispatcher and handler. A family registration describes operations. It neither grants permission nor proves a command or stored workflow can execute. Describe a proposed operation only under an explicit availability warning. Preserve exact CLI, protocol, configuration and resource names. This follows the discovery rule in `docs/migration/connectors.md:18` and the registry rule in `docs/migration/noko-connector-guide.md:46`.

All three baseline failures belong to product documentation. No defect in a check, dependency or executable is implicated.

| Failure and cause | Change and regression criterion |
| --- | --- |
| `README.md:14–19` goes straight from setup to workflow review. There is no route to connector guidance. | Insert a short paragraph before Workflow review with `[Connectors](docs/connectors.md)` as the literal Markdown link in the README. Name the available account guidance and flag Google Service as in progress. Follow that link from the repository root. |
| `docs/connectors.md` is absent from line 1 onward. The similarly named `docs/migration/connectors.md:5,20,37–48` is a historical migration inventory with older availability statements and a target journey, not user instructions. | Create the user page specified below. Verify the five definitions, current directory map, setup and four proposed examples independently against the sources below. Keep the inventory intact. |
| `docs/migration/noko-connector-guide.md:5–12` suggests a family file and a command word suffice. Lines 152–187 describe shared Google accounts and productivity commands without distinguishing the proposed Cloud package. | Link to `[Connectors](../connectors.md)` near the introduction. Qualify line 12 with the need for actual routing, handler, authorization and consumer evidence on each advertised surface. Add a short Google subsection naming `google` and `googleservice`, marking the latter in progress and referring to the user page for examples. Retain the lease, replay and permission rules. Check the backlink and distinction from this directory. |

## User page

1. Define **Connector** as the connection to an external service and the operations Noko offers through it. A **Provider** supplies capabilities or credentials. An **Adapter** translates service data or calls to an internal interface. An **Integration** is the overall feature. A **Driver** is the low-level service-specific implementation. Use Connector for the Noko feature previously called Gateway. No global substitution. Keep historical references, unrelated network gateways, wire names and existing identifiers verbatim. No current feature heading in the two existing target files needs a mechanical rename.
2. Map directories under `odin/connectors/` to actual consumers. `google/` provides shared OAuth, account selection and leases through `noko google auth`. `gmail/` reads mail with `gmailcli/` and `gmailwrite/` supporting the `noko gmail` command. `calendar/` serves `noko calendar`, `googledocs/` serves Docs, Sheets and Drive via `noko gdocs`, and `notion/` serves `noko notion`. `github/` fetches public repository archives anonymously for `noko package` (`registry/family_github.odin:1–17`, contributor guide lines 202–206). Avoid inventing a GitHub verb. Separate the proposed Cloud directory `googleservice/` and family `google-service` from all current paths. Do not link to an absent directory.
3. Show current macOS setup using an externally obtained Desktop OAuth client file. Use an absolute, private, user-owned regular file (mode 0600), selected by `--client-file`, then `NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH`, then `$HOME/.noko/nokoapp/google-client.json` in precedence order (`odin/cmd/noko/google_darwin.odin:57–96,149–153`). Show `noko google auth login --account demo-mail --service gmail:reader --no-browser`, manual consent, `noko google auth accounts` and `noko google auth status --account demo-mail` as illustrative text only. The flag suppresses automatic browser launch. It does not make consent offline. Never include credentials or authorization URLs. Noko does not create OAuth clients here. Do not suggest Application Default Credentials (ADC) or service-account login.
4. Put the entire Cloud walkthrough, including its setup, under **Google Service (in progress)**. State before any example that this base cannot execute it. `odin/pluginregistry/search.odin:30–31` lists read/write metadata. `odin/cmd/noko/main.odin:698–704,714–717` routes separate service commands and sends `connector` to the local host, whose closed verbs in `odin/connectors/host/cli.odin:7–19,228–239` exclude this family. `odin/connectors/google/services.odin:8–23` and `cli.odin:32–41` lack Cloud selection. Do not advertise installed plugins, stored workflows or GraphQL as alternate execution paths.

## Proposed Cloud walkthrough

Use only the parallel slice's `docs/migration/google-service.md` (Account and authority, Typed wire operations, One confirmed effect and recovery) and `odin/connectors/googleservice/spec/{spec,cli}.odin` as preliminary references. Do not link across checkouts. Recheck syntax and availability against merged sources if they change before publication. Keep the preview label until both routing and consumer evidence support a change.

Show future `noko google auth login --account demo-read --service google-service:reader --no-browser` and its separate `demo-write` / `google-service:writer` counterpart. One explicit Service role per dedicated profile. Reader requests `https://www.googleapis.com/auth/cloud-platform.read-only`. Writer, deleter (delete/restore) and admin (billing) request `https://www.googleapis.com/auth/cloud-platform` but remain distinct. Shared OAuth scope gives no role escalation. Require matching login, live policy, operation grant, target and provider permissions. A writer cannot manage billing. A reader cannot enable services. A requested grant on the command line cannot authorize itself.

Expand the following into complete, non-executed text examples. Each starts with `noko connector google-service OP --account NAME --grant OP`, substituting the exact suffix twice. Use the same fictional project and service throughout. See `spec.odin:58,61,67,71,151–158,185–189` and `cli.odin:16–87`.

| OP | NAME and role | Operands and expected meaning |
| --- | --- | --- |
| `projects.list` | demo-read, reader | No target or mode flags. Discover accessible projects. |
| `services.get` | demo-read, reader | `--project demo-cloud-123 --service maps.example.invalid`. Distinguish ENABLED and DISABLED from errors. |
| `services.enable` | demo-write, writer | Same project and service. Preview and confirm enablement. |
| `keys.create` | demo-write, writer | Same project and service. Restrict the new key to that service. Show only sanitized operation or resource metadata, never a key string. |

For **each** mutation print three separate forms with the same account and exact grant. Use distinct fictional intent IDs and corresponding illustrative 64-character lowercase hex digests. Explain that real values must come from that operation's reviewed plan.

- Append both target flags and `--plan`. Inspect account, operation, target, restrictions and expiry before proceeding. Planning can read state without performing the mutation.
- Repeat both target flags with `--apply ID --confirm DIGEST` in place of plan. The proposed plan expires after 300 seconds. Changed state, wrong confirmation, stale authority or a consumed intent prevents dispatch.
- Use `--status ID` alone after the common prefix, omitting target and confirmation. Reconcile an uncertain outcome without resending. Missing evidence can leave `outcome_unknown`. Never advise automatic reapplication.

## Focused reproduction and acceptance

Complete baseline log at `docs/migration/connector-terminology.md#focused-reproduction-and-acceptance`. The following offline probe ran at the stated base. Repeat after documentation edits. Expected new exit 0 with no output.

```sh
mise exec -- python -B - <<'PY'
from pathlib import Path
checks = {
    'README.md': ['[Connectors](docs/connectors.md)'],
    'docs/connectors.md': ['Connector', 'Provider', 'Adapter', 'Integration', 'Driver', 'in progress', 'projects.list', 'services.get', 'services.enable', 'keys.create', '--plan', '--apply', '--confirm', '--status'],
    'docs/migration/noko-connector-guide.md': ['(../connectors.md)', 'googleservice', 'in progress'],
}
failed = False
for name, terms in checks.items():
    path = Path(name)
    missing = [s for s in terms if s not in path.read_text()] if path.is_file() else ['missing file']
    if missing:
        print(name, ', '.join(missing))
        failed = True
raise SystemExit(int(failed))
PY
```

```text
README.md [Connectors](docs/connectors.md)
docs/connectors.md missing file
docs/migration/noko-connector-guide.md (../connectors.md), googleservice, in progress
exit 1
```

The probe checks presence only. Independently follow both links, compare all eight Cloud invocations to the table and mode rules, and inspect the rendered warning before setup. Reject any claim of current Cloud execution, implied authority, leaked secret or change to historical or protocol spelling. Review `git diff --check` and the changed file list against the three documentation targets plus this design. No source, test, gate or dependency edits. No program execution or builds for exploration.

The sealed verifier runs `mise exec -- python -B scripts/migration/run_checks.py verify:check-modes` once with ODIN_CHECK_RELEASE unset. Record its terminal exit and complete log path with the sealed commit. This gate checks compile modes only. Independent documentation review remains required. The coordinator owns `--all` at integration. No acceptance result is claimed here.
