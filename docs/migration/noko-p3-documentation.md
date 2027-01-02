# Reconcile the connector and package guides

Base `503e836c64f3af8b79ccd5bc0e5e6bb51b6b9d24`, after app recovery.
I reused the round 1 `noko-p3-guides` design and inspected its implementation patch and result (prepared, unaccepted). The path supplied in the slice resolves to the coordinator’s parallel directory. The four documents are unchanged from `471104f963ab6a441abf29dcee32dec512e83dd5`. The patch passes `git apply --check` here and all 11 added relative link occurrences resolve. Use its four file diffs as the starting point with the corrections below. No local review reports were present.

The merged connector host and proof changes do not change the listed service routes. The sandbox signal change moves the call to line 181. The runhost execution and catalog recovery changes do not alter the trace mapping, screen registration or shutdown order. Retain the app recovery gates and make no claim about cancellation or concurrent log writes based on the screen list.

The four files below are the entire implementation scope from the handover, lines 129–131. Paths beginning with a package name in the evidence below are relative to `odin/`.

## Evidence rule

A route establishes which handler receives an argument. The handler and its callees establish the authority, effects and limits. A check name identifies what to run. Only a completed check at the reviewed revision establishes a result. Apply this rule separately to each entry point. In particular, a CLI route says nothing about workflow parity, a direct import says nothing about the linked closure, and a size check after delivery cannot bound delivery.

I reproduced the discrepancies by reading the current files against the dispatch and consumer sites below. These are documentation defects or omissions. No failing product test is implied, and no product, dependency, proof, fixture, check or expectation changes are proposed. Use the following comparisons as before and after tests. A row passes only when all its facts agree with source and the conflicting text is gone.

## docs/migration/noko-connector-guide.md

1. Lines 161–181 interleave three incompatible progress reports. Replace the entire tail from “Not there yet” with one short section on current routes. Keep the initial lease example. Correct lines 156–159 as well. The preliminary patch leaves renewal advice incomplete. When renewing after rejection, pass the rejected generation and bind to the original login, retaining any required literal scope. A replacement sign-in must give `.Replaced` without using the new token. Compare `connectors/google/google.odin:739–754`, `connectors/gmailcli/gmailcli.odin:118–128` and `connectors/calendar/run.odin:298`. Check that the guide cannot be read as recommending a generation-only retry or unconditional replay of a write. Describe the Darwin routes for `noko gmail` (reads with reader access, drafts with `gmail:draft`, send with `gmail:sender` and `--allow-send`), `noko gdocs` (Docs, Sheets and Drive, with product-specific reader or writer access), and `noko calendar` (Calendar reads and changes). Link the existing read and write guides and Calendar guide. Remove claims of missing routes, universal refusal, exclusive Google account management, platform results and historical gate status. Compare `cmd/noko/main.odin:697–702`, `cmd/noko/gmail_darwin.odin:106–111,188`, `connectors/gmailcli/gmailcli.odin:37–44,128`, `connectors/googledocs/commands.odin:129–139,344–375`, `connectors/googledocs/run.odin:57`, `connectors/calendar/run.odin:169–179,445` and `cmd/noko/calendar_darwin.odin:105–131`. Check for one consistent account description and no “still refuses every read”.
2. Lines 184–188 incorrectly require all families to have fixed hosts, contradicting lines 98–101 and `connectors/registry/registry.odin:28,110–129`. State that S3 uses the saved account host directly. Specify key JSON on stdin, read by default, write permission for put and delete permission for delete, and account prefix enforcement for objects and listings. Require HTTPS, a lowercase dotted DNS host without a port and an optional validated base path (see `connectors/s3/account.odin:36–71`). Identify the direct single-host list separately from registry families and link `noko-s3-live.md`. Check that S3 is distinguished from both the registry's configured-host option and the trace endpoint.
3. Lines 191–192 blur the GitHub source with all package operations. Describe only the public GitHub URL path and its two allowed hosts, using the fetch evidence below. Link `noko-package-github.md`. Check that the guide also allows for local package sources.
4. Lines 122–131 describe generic transport only. Add the collector selection, base path and HTTP exception below as an example of endpoint use. Keep the user-input restriction. Check that a user can tell which variable wins, what path is appended and why a remote plain HTTP collector fails.
5. Label lines 16–42 as an abbreviated illustration and link to the real family. The example collapses host and credential lists. `connectors/registry/family_notion.odin:19–23` includes two file hosts but restricts credentials to the API host. Check that no reader is told to authorize every file host.

## docs/migration/connectors.md

Lines 61 and 64 repeat the historical S3 journey and attach a stale test status to one copy. Merge in place, keeping the historical bin, all acceptance cases and the separate optional SMB and upstream work. Preserve the filesystem-only server scope and the evidence rule at line 89. Describe the Odin client in the same row and link the S3 guide. Keep atomic overwrite, interrupted transfer, key isolation and restart as requirements pending evidence. In line 21 distinguish the existing Soko imports from future dependency plans. Leave other historical inventories alone. Test with `rg -n '^\| s3 \|' docs/migration/connectors.md` and require exactly one row instead of two, then compare the retained requirements with both original rows.

**Shared S3 evidence.** `cmd/noko/main.odin:683–690` routes `storage s3` before local storage. `connectors/s3/cli.odin:11–29,185,235–237` defines login from standard input, accounts, logout, check, put, get, head, list with cursor and delete. Read is the default. The saved account sets endpoint, region, bucket, prefix, rights and object limit. `connectors/s3/account.odin:144–150,303`, `connectors/s3/s3.odin:15,228–235` and `connectors/s3/ops.odin:55,88–89,295–305` show service `s3`, rights and prefix checks and one host. `cmd/noko/storage_s3_darwin.odin:213,236–244` opens transport and auth. `connectors/s3/wire.odin:34–39,127,213` uses the bucket in the URL and Soko SigV4 and XML helpers. Do not attribute network IO to Soko's S3 client.

## docs/migration/noko-apple-read.md

At lines 97, 172, 501 and 674–689 distinguish accepted content from bytes delivered to the automation child. Replace “What is bounded is the second read” and “no note is read” in the relevant search examples at line 935. Say “no note is reread by ID” when the bulk result already proves refusal. Preserve the reply size calculation, historical limits, tests and the open CONNECT-A1-016 part B. Remove unsupported generalizations about the platform dictionary.

Use this wording for the core warning. Notes returns whole bodies to the script. Search reads identifiers first. A positive offset at or beyond their count returns changed before fetching bodies. Otherwise search gets the bulk body array before selecting a page. It checks selected hits against 25,165,824 UTF-8 bytes and checks them again after receiving each whole body by ID, before matching it again. A note can grow between reads. Neither delivery has a byte ceiling imposed by this code. Page size, timeout and parent output limits do not cap the child's memory. Get also receives the whole body before its length check.

Compare `connectors/apple/scripts.odin:154–160,187–255`, `input.odin:68–69,446–452`, `apple.odin:18–20` and `read.odin:352–355` in that package. Get first checks JavaScript length, then Odin checks bytes. Test the description against the oversized selected hit, skipped hit, lookahead hit and growth cases. Only selected hits undergo the search body limit. A growth refusal has already incurred the reread.

## ODIN-PACKAGES.md

Use one entry per owner. Keep the existing guide and gate references. Each comparison below covers a missing or misleading part of the package map.

- **Notion and Apple, lines 79–102.** Keep the command names `noko notion` and `noko apple` alongside the package names. Delete the superseded read-only summaries and consolidate each pair (CONNECT-A3-007). Notion login records write consent with `--allow-write` and the client checks permission before writes (`connectors/notion/cli.odin:11,138,356`, `client.odin:385,424` in that package). Apple uses local automation with a host-supplied decoder (`cmd/noko/apple.odin:10–20`). Describe reads and changes per operation. For example, Notes supports create and delete, Mail supports flag changes, notifications support posting. Compare `connectors/apple/input.odin:60–94`. Check for one entry each and no implication of a read operation for every writable resource.
- **Sandbox, lines 104–107.** Replace “only core” with the actual standard library and `base:intrinsics` dependency (`sandbox/policy.odin:18`). Separate `sandbox run` from `sandbox container` (`cmd/noko/main.odin:742–748`). The run CLI imports approot and sandbox, invokes sandbox.run on Darwin and uses the sandbox-exec backend (`sandbox/cli/run_darwin.odin:6–7,181`, `sandbox/admit_darwin.odin:11`). Other platforms parse and handle help but refuse execution (`sandbox/cli/run_other.odin:6–24`). Check that the two routes have distinct owners.
- **Storage, lines 109–113.** Use the shared S3 evidence above. Replace the unversioned “unchanged” claim with the explicit local dispatch boundary. Check for separate signing, parsing and network owners.
- **Package fetch, lines 115–119.** Describe the injection point instead of claiming a verified absence of TLS linkage. `cmd/noko/main.odin:352–369` separates store and local CLI verbs. `pkgregistry/github.odin:14–55` parses public GitHub repository and tree URLs. `cmd/noko/package_store_darwin.odin:239–259,314–315` injects the download. `connectors/registry/family_github.odin:6–16` and `connectors/github/github.odin:48–56,107–147` show anonymous archive transport restricted to github.com and codeload.github.com. `pkgstore/local/source_darwin.odin:473–486,514–545` consumes publication status and uses pkgarchive for ZIP reading and extraction. Check that fetch, publication and extraction are distinct.
- **Help and commands, lines 3–8 and 126–132.** Describe the current composition root separately from pure parsing. `cmd/noko/main.odin:3–20,272–287` joins handlers and routes guides early. `cmd/noko/help_main.odin:14–44` owns output. `guides/guides.odin:21–28,110–128,166–175` embeds the index and texts and handles `help [COMMAND]`, `--skill` and `COMMAND --skill`. Keep the inventory maintenance rule (`tests/help_guides/check.py:24–37,122–136`). Add a separate workflow command paragraph. `runhost/command_host_darwin.odin:10,223` invokes commandrun, which uses Miko process for the guard (`commandrun/run_darwin.odin:3–9,62–81`). The private guard entry at `cmd/noko/main.odin:272` is distinct from sandbox run. Check for both command owners and all guide forms.
- **Traces, lines 145–150.** Replace one span per record and unconditional single send. `runhost/trace_darwin.odin:15–27,47–85,90–100` selects run, resume and continue. `telemetry/config.odin:39–54` checks OTEL_SDK_DISABLED first, then NOKO_OTEL_ENDPOINT before OTEL_EXPORTER_OTLP_ENDPOINT. An explicitly empty `NOKO_OTEL_ENDPOINT` disables export. `telemetry/export/export.odin:23,71–108,144–181` trims trailing slashes, appends `/v1/traces`, maps HTTP localhost to loopback and uses endpoint transport with one attempt per batch. Plain HTTP requires loopback (`connectors/transport/endpoint.odin:1–30`). `runhost/trace.odin:25–47` maps selected events to step starts and ends. `runhost/main_darwin.odin:120–145` renders before closing. Check that one best-effort flush may send multiple batches and preserves the report exit code.
- **App shell, lines 154–197.** Add the missing Runs package to the tree. Follow `cmd/noko-app/screens.odin:4–23` for sidebar order (runs, timeline, operations, instances, settings, flows, topics). Use the visible title **Workflows** for the sixth registration. The preliminary patch calls it Flows, confusing the package with its title. Check `appscreens/{runs,timeline,operations,instances,settings,flows,topics}` in their like-named Odin files at lines 56, 21, 17, 129, 94, 153 and 130 respectively. Replace “composition only” shorthand with the actual lifecycle. `cmd/noko-app/main_darwin.odin:48–72,96–106` joins screen sources, appmodel hub, appshell native desk and appservice supervisor. If shutdown cannot confirm the join it retains worker data. Check all seven registrations and the join-before-free rule. Keep screen conventions as requirements, including the requirement that drawing cost scale with visible rows. Avoid claiming measured performance.

## Verification and outstanding evidence

On the clean base, the following assigned check finished with runner exit 0 and task exit 0. The report records finished=true. The complete log is `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-documentation-6b5a0e4a73e76075/checks.mclmnmjr/verify-check-modes.log`. It covers mode policy only. Repeat on the implementation commit with a fresh report.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/documentation-modes.json verify:check-modes
```

Before editing, the residual search below matched connector lines 161, 169, 171–172, 177, 180 and 185, Apple line 501 and package lines 81 and 147. The S3 row search returned 61 and 64. The source comparisons above are the positive tests for missing coverage. After editing, review the complete four-file diff, run `git diff --check` against the base and resolve all added relative links from their containing files. Repeat the row count and residual search.

```sh
git diff --check 503e836c64f3af8b79ccd5bc0e5e6bb51b6b9d24
python3 -B - <<'LINKS'
from pathlib import Path
import re, subprocess
base = "503e836c64f3af8b79ccd5bc0e5e6bb51b6b9d24"
for name in ["ODIN-PACKAGES.md", "docs/migration/connectors.md",
             "docs/migration/noko-connector-guide.md", "docs/migration/noko-apple-read.md"]:
    diff = subprocess.check_output(["git", "diff", base, "--", name], text=True)
    for line in diff.splitlines():
        if line.startswith("+"):
            for target in re.findall(r"\]\(([^)]+)\)", line):
                assert (Path(name).parent / target).is_file(), (name, target)
LINKS
```

```sh
rg -n 'Not there yet|still refuses every read|no Docs|no Calendar|needs fixed hosts|What is bounded is the second read|never writes to Notion|maps each committed' docs/migration/{noko-connector-guide,noko-apple-read}.md ODIN-PACKAGES.md
```

Expect no matches after editing. Read the surrounding sections too. Absence of a phrase cannot establish a positive claim.

**Final integration.** Repeat the comparisons at the final commit. The following offline gates from the preliminary plan belong to the later migration rounds. They require builds outside this documentation slice. Keep them in the final verification plan.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:connector-base verify:google-auth verify:gmail-read verify:gmail-write verify:gdocs-read verify:gdocs-write verify:calendar verify:s3-live verify:storage-soko verify:package-github verify:notion-read verify:notion-write verify:apple-read verify:apple-write verify:sandbox-run verify:help-guides verify:command-steps verify:otlp-traces verify:app-shell verify:app-runs verify:app-instances verify:app-workflows verify:app-topics
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --all
```

Keep the full integration workflow, failed-task reruns, independent design and implementation reviews, exact commit, final statuses and complete logs. No acceptance follows from this design.

**Unverified details.** No live account, provider, collector, real Notes bridge, child memory measurement, GUI behavior, linked dependency closure, non-Darwin execution, crash recovery or end-to-end parity was tested. Do not infer them from source or examples. Embedded help omissions, including the storage text tracked by REQ-connect-09, remain outside the four files. No finding is closed here. No migration acceptance is claimed.
