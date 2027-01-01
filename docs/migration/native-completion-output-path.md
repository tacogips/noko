# Native completion with a physical Raven output root

Design against Noko `cde6007ddd8fcbf49a205cbd4ceca7dae6545bd6`.
The reported `cgprod105.log` refusal is before productivity dispatch. The
log belongs to the coordinator. This diagnosis uses source only and makes
no claim about that log's full path, exit code or subsequent journey results.

## First change and invariant

Change only `tests/native_completion/{launch.py,launch_custody.py,test_launch.py}`.
Keep [the task contract](native-completion-tasks.md) except for how its
logical prepared paths become physical paths and the two read-only placement
queries below. One invocation binds one prepared checkout output. Every
ordinary executable and every owner evidence path must descend from that
same physical directory. A compatibility name can corroborate the choice.
It can never supply the executable used to make the choice. Losing any
binding stops further handoffs and prevents success.

In `main`, mkdir with exist_ok can accept an existing link to a directory.
Then `directory(output)` calls `canonical`, which requires strict resolution
to equal the original spelling. This fails before Owner or receipt creation.
With no entry, mkdir would create competing local storage. Changing just
this call leaves two more failures. `private_temporary` validates the
physical spelling of bin.* below evidence, and `hold_pair` starts again
from ROOT and the logical shell value. Both its parent check and
`HeldFile.open` reject traversal through a link. The directory callback
currently runs only at unwind, too late to stop a delivery handoff.
All four scopes share this code. The recording fixtures use a real local
directory and substitute shells, so a green control run alone misses this.

## Placement authority

Trust the same prepared checkout, mise tools and placement policy as
`builds:prepare` and `build:noko-check`. These dependencies already own
bootstrap, configuration and publication. Keep the current checkout lock
and preparation boundaries. The launcher must work with dependencies
already prepared. It never installs, prepares, migrates, repairs links,
searches caches, parses a volume naming convention or runs a verifier.

1. Before any child, retain Entry.read, cwd, umask, isolated pinned Python,
   captured Odin, alias and Seatbelt checks. Move tool acquisition to the
   enclosing stack and defer recording until evidence exists. Install the
   foreground signal handler before any query. Snapshot the checkout and
   its optional .raven entry with lstat relative to a held ROOT. Only
   FileNotFoundError on that leaf denotes absence.
2. Follow the receipt check in `tests/tracearchive/native.py:prepare`.
   Hold physical ROOT/bin, its regular unaliased executable raven and
   regular unaliased .raven-bootstrap.json with no-follow opens. Require
   trusted ownership and no other writers. Read the complete held receipt
   with strict JSON and duplicate rejection. The approval reader's 16384
   byte cap is specific to approvals. Require checkout equal to str(ROOT),
   pin equal to the reviewed Raven gitlink
   `9fb5bc05a5e8e5299daec843e15e59b1f72c0258` and executable equal to the
   held SHA-256. Check the pin against the setup constant in controls.
   Check identities and digests around use. Preparation authenticates
   build inputs. A local receipt cannot authenticate a hostile replacement
   of both program and receipt by the trusted builder. No PATH Raven,
   .raven/raven, preview override, loose helper or fallback on failure.
3. Use the query interface of `scripts/raven-setup.py:query,placement`.
   Run `[SANDBOX, "-p", OFFLINE, str(ROOT/"bin/raven"), "home", "--project", str(ROOT)]`
   once in ROOT, then repeat once with `"builds", "path"` in place of
   `"home"` for **every** layout. At this pin `active_home` calls
   `find_output`, which follows an existing slot without consulting policy.
   Only the second query always calls `policy_dir`. It validates local
   policy and independently checks external placement even when home
   followed a forged link. Never use it as a fallback destination.
   Neither `home --create` nor `builds prepare` is read-only.
4. Construct the query environment from original absolute HOME,
   PATH=/usr/bin:/bin, LC_ALL=C and only the original XDG_CONFIG_HOME and
   RAVEN_BUILD_ROOT when configured. Preserve runner policy before scope
   HOME changes. `run_checks.py:private_environment` can relocate config
   and its caller can supply the absolute build parent. Do not derive
   that parent from the candidate link here. Treat the builder's HOME,
   config and build policy as trusted inputs, just as in preparation.
   No inherited RAVEN_OUTPUT_DIR, RAVEN_RUN_DIR, credentials, selector,
   loader, compiler or other overrides in either query. An incoming
   RAVEN_OUTPUT_DIR is at most an assertion. If present require the exact
   canonical physical home, including directory identity. Reject empty,
   relative, aliased or different values even if they contain a valid pair.
   No env-only bypass of the prepared resolver. A caller controlling the
   entire trusted build policy and prepared products is outside this
   launcher's authentication boundary.
5. Use closed stdin, separate stdout and stderr, zero exit and exactly one
   absolute path line. Remove only its final LF. Preserve spaces, reject
   empty, undecodable, control-bearing, multiline, dot traversal and
   noncanonical replies. Home must be an existing physical directory.
   Require the configured destination to be physical and disjoint from
   ROOT as in setup's placement checks, including existing ancestor and
   alias checks. Only for implicit local output may that unused destination
   be missing. Never follow a returned link into acceptability or create
   missing components. Apply the following rules to the original slot and
   recheck immediately after opening the result.

| ROOT/.raven at entry | Required relation |
| --- | --- |
| Physical directory | Home is exactly that directory with matching identity. Preserve setup's implicit local exception only after successful policy validation and the absence check below. The default configured destination can legitimately differ. |
| Relative or absolute symlink | Home equals configured physical path outside and disjoint from ROOT. Record link identity and raw readlink bytes. Interpret relative text from ROOT, including legitimate parent steps. Require a direct target with no additional symlink hops, strict physical destination equality and followed stat matching the held root. Reject dangling, looping, chained, obstructed and mismatched entries. |
| Absent | Require the same external home and configured agreement with an existing prepared tree. Keep the slot absent throughout. Never create it or require a paired scratch link to discover output. |
| Anything else | Refuse before creating evidence or launching a scope. |

### Local policy presence

`builds path` prints only `Policy.target`. An explicit setting can name
the default destination, so comparing paths cannot establish that
`Policy.explicit` is false. Leave all path expansion, template handling,
checkout naming and value validation to Raven. For a physical local slot
only, determine presence from the same frozen query mapping and ROOT cwd.
Do not call setup's `explicit_policy()`, reread process environment or
use `Path.home()`.

* A nonempty `RAVEN_BUILD_ROOT` selects explicit policy before config
  lookup. Refuse local output even if the target looks like the default.
  Preserve this precedence for external output without inspecting ignored
  config.
* Otherwise use nonempty `XDG_CONFIG_HOME` or the query's `HOME/.config`,
  then `raven/config.toml`. For local admission require genuine absence
  or a readable regular file decoded as strict UTF-8 and parsed with
  `tomllib`. Only a missing `build` or a table lacking `build-dir` permits
  implicit policy. Refuse a non-table, any present key regardless of
  value, dangling config links, ambiguous lookup, read, decode or parse
  errors and any CLI failure. Do not infer absence from a failed read.
  Snapshot absence or file identity and SHA-256 before the queries.
  Compare after the queries and at binding rechecks. Keep this snapshot
  in memory only. Refuse observable drift without switching roots.

### Prepared directories and private leaves

Raven's `make_parents`, `link_output` and `create_output` use ordinary
mkdir for missing parents and the output leaf. Noko's producers use
`mkdir -p` for `check` and `bin`. With umask 0022 these can all be 0755.
The launcher's later umask 0077 cannot establish their creation mode.

* For either local or external output and its selected prepared directory
  require physical directories with `st_uid == os.geteuid()`,
  `(st_mode & 0o700) == 0o700` and `(st_mode & 0o022) == 0`.
  Apply `protected_path` including its sticky exception only on ancestors,
  and `no_extended_acl` on both held directories. Reapply protections and
  compare original directory identities through unwind. Even a change
  between two admissible modes fails. Never chmod a preexisting input.
* Keep exact effective-user-owned 0700 for fresh `completion-SCOPE.*`,
  `bin.*` and `run.*`. The resolved Odin build parent may also be 0755.
  Its hashed placement child from `scripts/odin_paths.py` and the approvals
  directory still require private 0700. Preserve all approval checks,
  including the owner-only 0600 single-link regular manifest, size limit,
  ACL, digest and identity. Directory admission grants no exception to
  executable, alias, fingerprint or driver checks.

Leave paired-slot enforcement to setup.
The current `placement(prepare=True, local=True)` expects managed links
for external output and rejects an occupied unlinked destination.
The current producers also publish via .raven/check and .raven/bin.
Thus a direct prepared no-link **launcher** case is testable independently.
End-to-end linkless preparation and producer migration remain separate
work. Never create a local placeholder to make those tasks appear ready.

## Internal API and lifetime

Use frozen Python records in launch_custody.py and orchestration in
launch.py. The signatures below are internal. All descriptors borrow from
the supplied ExitStack. Exceptions use Refusal or the existing owner
error mapping. No partial object is returned on failure.

```python
HeldDir(path: Path, fd: int, info: os.stat_result)
Slot(info: os.stat_result | None, target: bytes | None)
LocalConfig(path: Path, snapshot: tuple[os.stat_result, str] | None)
Output(checkout: HeldDir, slot: Slot, root: HeldDir, local_config: LocalConfig | None)
Mode(folder: Literal["check", "bin"], tool: str)
Pair(parent: HeldDir, cli: HeldFile, worker: HeldFile,
     digests: tuple[str, str])

def hold_dir(stack: ExitStack, path: Path, parent: HeldDir | None = None) -> HeldDir: ...
def select_output(stack: ExitStack, owner: Owner, ambient: Mapping[str, str]) -> Output: ...
def new_evidence(stack: ExitStack, output: Output, scope: str) -> HeldDir: ...
def modes(owner: Owner, env: Mapping[str, str], release: bool) -> Mode: ...
def hold_pair(stack: ExitStack, output: Output, mode: Mode) -> Pair: ...
def recheck(output: Output, evidence: HeldDir, pair: Pair | None) -> None: ...
```

* Use O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC, read-only, immediate close
  registration and comparison of directory_identity across initial lstat,
  fstat, current physical name and no-follow stat relative to held parent.
  Walk external components from the filesystem root without following
  links. Check the original slot kind, absence or identity and raw target
  again, including followed identity for links. Compare stable directory
  fields, never timestamps or link counts changed by unrelated children.
  Hold the mode directory even if someone moves the same two files into
  a replacement directory. Never weaken canonical, directory, HeldFile,
  Approval or their other callers.
* Owner starts without a receipt. For the short preflight use its existing
  process-group wait, interrupt and reap logic with separate temporary
  streams in memory via drained pipes and a bounded wait. Drain both
  concurrently, including on termination, without waiting on full pipes.
  Keep exact argv, final status and streams until evidence is bound.
  On failure before binding report the failing action and status to the
  enclosing task log, with no invented receipt or writes to a candidate.
  On success persist both streams and paired command records under
  evidence before ordinary commands. Never combine stderr into path data.
* Allocate a fresh random completion-SCOPE.* leaf with exclusive mkdir
  relative to root.fd, then hold and verify it. Use its physical path for
  Owner, logs, bin.* and the scope's RAVEN_OUTPUT_DIR. Create receipt.jsonl
  exclusively and retain its append handle. Create command logs exclusively
  relative to evidence.fd with no-follow, read captures from the same
  opened file and check names against handles. Recheck before writes by
  path and after child return. On drift never reopen a substituted path.
  Preserve failure information on held storage and stderr. Never announce
  a complete receipt at a lost name.
* Keep the existing isolated shell invocation sourcing scripts/check-modes.sh
  and its exact two-line byte comparison. Cross-check against
  `check_modes.noko().relative_to(ROOT)` and `check_modes.last()` from
  the trusted checkout scripts directory using the unchanged entry mode.
  Require the exact logical .raven component, one selected directory and
  literal noko. Map only that directory onto output.root.path. Never join
  an arbitrary reply, resolve a whole executable path through links, or
  introduce a new optimization table. Unset and empty select check and
  none. Only 1 selects bin and the release tool while retaining both unit
  modes. Preserve verify:check-modes without exemptions.
* Open exactly noko and noko-storage via HeldFile.open with the same held
  parent_fd and executable=True. Require nonempty regular, executable,
  distinct, single-link files. Record physical names, full identities and
  SHA-256 for both and retain the original digests for every comparison.
  Never search, stage, copy, relink or rebuild the pair. Preserve the
  separate prepared-tool alias and approved-driver checks. A digest taken
  at admission detects later change. The ordinary producer remains the
  authority for the initial bytes and absence of fixture defines.
* Recheck the whole binding after acquisition, immediately before ordinary
  dispatch, after reap even on error, before entering delivery, before each
  build and export handoff, and at exit after the HEAD check. Include tool
  fingerprints, physical names, held identities and hashes before reuse.
  Retain unwind checks on exceptions. Use nested stacks so postchecks
  precede descriptor closes, children finish before cleanup, and evidence
  outlives scratch and bin.* cleanup and terminal status recording. Delete
  only owned transient names whose identities still match under held
  parents. Refuse cleanup through a replacement. Any drift, signal, log,
  close or cleanup error prevents a passing result. Keep exact child and
  signal statuses and complete log paths. A missing terminal record or
  nonzero owner invalidates evidence. Path-taking shells still reopen
  files. These checks detect observable drift under trusted preparation
  and protected directories, without promising atomic execution against
  a same-user swap restored between checks.

## Handoffs that stay fixed

Keep the five literal `python -IB tests/native_completion/launch.py SCOPE`
tasks and both dependencies in mise.toml:6964–6993. Each of the four
verify tasks occurs once in test. Rehearsal stays outside test. Keep the
single controls owner, independent completion-journeys/check.sh and
test:release route. The coordinator's --skip-deps execution requires
explicit coverage of shared controls as well as prepared builds.

Use /bin/sh from ROOT with the existing script and these ordered arguments.
C and W denote the two absolute physical names above.

| Script | Arguments | Existing boundary to exercise |
| --- | --- | --- |
| desktop.sh | C W | Physical same parent, prepared hashes, Git revision, six unit selections and offscreen journeys. |
| productivity.sh | C W | Exact adjacent worker and frozen 3a96b600 discovery before builds. Keep short private office scratch, staged consumer and fixture-only drivers separate. |
| social.sh | C W | Nonlink distinct siblings, full unfiltered plan, build snapshot and coverage completion. Preserve private probe cwd .raven directories and TLS cases. |
| services.sh | --ordinary C W | Mandatory absolute private evidence, all unit rows, quota, typed and exporter fixtures. Its two-argument interface still requires full delivery inputs. |

The supplied evidence variable bypasses desktop and productivity home
fallbacks and social and services local defaults. Keep scripts/odin_paths.py
before HOME isolation, original placement and exporter environments,
physical build parent, private HOME/XDG/temp, captured tool PATH, offline
policies and named fixture grants. No resolver config leaks to scopes.
Keep refusal of extra argv, NOKO_SOCIAL_CASES even empty, NOKO_DELIVERY_*
and unknown NOKO_COMPLETION_* variables before children. Ignore and strip
the selector on ordinary nonapproval routes. Default services reports
delivery outstanding. Only release services after ordinary success and
rehearsal without ordinary work require the existing nonzero selector and
full independent approval. Preserve Darwin arm64, HEAD, manifest, ACL,
SDK, driver freeze, Hako/TLS, separate producers, exporter and delivery
return checks. No new release, live, signing or installation authority.

## Acceptance still open

Extend LaunchFixture in test_launch.py. Copy the Python mode helper too.
Stage a physical synthetic bin/raven and matching receipt in the isolated
checkout. Record exact resolver argv, cwd, scrubbed environment and order
in the sandbox double. Adapt CHECK_LAUNCH_ENV for preflight streams and
descriptor-backed logs without relaxing any existing environment equality,
Darwin encoding or poison checks. Preserve zero children on entry and
tool rejection. Extend exact receipt sequences with the required query
prefix. Locate evidence from the expected physical fixture root independently
of the launcher. Retain every existing test, including concurrent owners,
signal reap, export failures and mandatory control suite counts.

* Run all four recording routes with local, relative link, absolute link
  and absent layouts, spaces, matching override and no override. Assert
  exact physical argv, evidence parent, untouched pair and slot, no
  alternate tree, no leaked environment and disjoint concurrent receipts.
  Cover empty/default and release modes, approved release and rehearsal
  via doubles only. Mutate shell replies, tool label, folder and line count.
* Model existing 0755 parents, output leaves and check/bin directories
  alongside 0700 and 0750 variants. Assert unchanged input modes and
  exact 0700 private leaves. Refuse wrong owners, missing owner access,
  group or world writes, unsafe ancestors, extended ACLs and 0755 private
  leaves. Change 0755 to 0700 after admission and require drift refusal.
  Retain approval mode, file alias and executable mutation controls.
* Require home then builds path even for local output. Exercise absent
  config, empty XDG fallback, a relocated XDG overriding conflicting HOME
  config, unrelated build keys and an unused missing default destination.
  Refuse non-table build, invalid UTF-8 or TOML, unreadable or changing
  config, non-string, blank, relative or malformed build-dir, explicit
  default-equivalent policy and failed builds path despite valid home.
  Exercise a nonempty build root overriding invalid config externally
  and conflicting locally. Assert policy refusals precede evidence and
  scope creation. Keep config cases inside isolated fixtures.
* Refuse missing, linked, stale or changed resolver or receipt, decoy PATH
  and output tools, failed or noisy path replies, invalid encoding,
  relative, blank, multiline, NUL, traversal, missing or unsafe root,
  explicit local conflict, wrong checkout and home agreeing with a forged
  link but disagreeing with configured path. Try a forged output containing
  convincing siblings. Assert no scope, delivery or writes to decoys.
* Use deterministic barriers to replace the link even with identical text,
  add an absent slot, rename the root, swap the mode directory while
  preserving both file inodes, redirect evidence, substitute either leaf,
  change bytes or permissions and alias the worker. Cover pre-dispatch,
  ordinary return, pre-export and final unwind. Require failure before
  the next handoff, intact external sentinels and no false success.
  Keep child failure, interrupted lookup, cleanup failure and complete
  terminal log checks.

On the sealed implementation revision the coordinator should run
`verify:completion-controls` and `verify:check-modes`, then the literal
`verify:completion-productivity`, `verify:completion-desktop`,
`verify:completion-social` and `verify:completion-services` through the
existing foreground check runner with prepared dependencies and ordinary
mode. Record revision, finished report, runner and task exits, full log
paths, physical receipts and nested case results. Distinguish reaching
each real shell from passing all its cases. Any later tool, fixture,
sandbox or journey failure remains open under its own gate. Keep safety,
full integration, release and independently approved delivery with their
existing owners. This change adds filesystem admission checks to one
existing foreground owner, with no new state machine, exact algorithm,
Odin interface, model, proof or replay obligation. No checks ran for
this design.
