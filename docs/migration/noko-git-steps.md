# Noko git steps (audit item N31)

Status: design only. Nothing here has been built, run or proven. Statements about the present code were read at
commit `9b6f091`. The Rust reference is commit `3c7ee38`. Git command behaviour comes from the Git 2.56 manual
pages and has to be confirmed in the build phase (section 17).

## 1. Decision and scope

One new node kind, `git`, with two operations under the Rust ids:

* `noko/git-commit` commits an exact list of files to the checked out branch.
* `noko/git-push` pushes the commit made by the step directly before it.

Both run only in the durable local run (`noko workflow run` and `resume`). A commit needs
`--git-repo DIR --allow-git-commit`. A push needs `--allow-git-push` as well. The commit permission never implies it.

In scope: plan language, admission, permission, the effect, crash reconciliation, reports, tests, one Quint model.

Not in scope: `noko/git-publish-branch`, Linux, creating or switching branches, merges, tags, forced pushes,
`git-finalize`, and the `directrun` options (section 17).

Reasons for the main choices:

* **A new kind instead of data operations.** Data steps are pure and always repeatable. A git step changes things
  outside the store and needs a permission.
* **The step reconciles itself.** The branch reflog records which ticket made a commit. A repeated attempt finds its
  own commit instead of making a second one, so a crash does not have to end the run as ambiguous.
* **`gitfinalize` stays unchanged.** It is closed to `refs/heads/noko-finalize/*` (`odin/gitfinalize/gitfinalize.odin:16`),
  to SHA-1, and to moving one ref to a commit that already exists. Its runner `gf_run`
  (`odin/runhost/gitfinal_proc_darwin.odin:233`) has a fixed 10 s limit and no cancel. Opening it would weaken a
  verified contract.
* **Git runs through `commandrun`.** Its guard already gives an exact environment, its own process group, a timeout,
  cancel, reaping, and termination when noko dies.

## 2. Verified current gap

| Claim | Evidence |
| --- | --- |
| No git kind in the front end | `odin/flowplan/graph.odin:8` stops at `Data = 6`; `node_kind` ends at `case "data"` (`:127`) |
| No spelling for one | `odin/flowplan/kinds.odin:32` lists seven names |
| No git kind in the engine | `odin/flowrun/plan.odin:24` |
| No worker | `step_worker` in `odin/runhost/step_host_darwin.odin` handles `.Command`, `.Sleep`, `.Data` |
| The options exist only to be refused | `odin/directrun/args.odin:105`; push without commit is a conflict at `:353` |
| Only one local ref can be moved | `odin/gitfinalize/gitfinalize.odin:16` and `:63` |

The audit rows for N31 are therefore right. Already usable: version 4 records for every "versioned" kind,
`Command_Worker`, failure evidence, the repeat rule `Declared`, `datastep` templates, `commandrun`.

## 3. User journey

A plan has an agent step that ends with `{"message":"Fix the parser","files":["src/parse.c"]}`, then:

```json
{"id":"save","kind":"git","git":{"op":"noko/git-commit","config":{
  "allowCommit":true,"commitMessageTemplate":"{{message}}","committedFilesTemplate":"{{files}}"}}}
{"id":"send","kind":"git","git":{"op":"noko/git-push","config":{
  "allowPush":true,"expectedCommitHashTemplate":"{{git.commitHash}}"}}}
```

```
noko workflow run --store S --run-id 7 --git-repo /work/app --allow-git-commit --allow-git-push plan.json
```

(The agent's own grant options are added as before.)

1. Before anything durable exists noko checks the permission, the git program, the repository, its configuration and
   the commit identity. A refusal prints one code and leaves no run behind.
2. `save` commits exactly the listed files. Unrelated staged work makes it refuse and stays as it was.
3. `send` pushes that commit, without force, to the branch's configured upstream.
4. If noko is killed, `noko workflow resume` with the same three options continues. The commit is not made twice.
5. Without `--allow-git-push` the run is refused with `push_denied` before the first step, not after the commit.

## 4. Plan language

Only `noko-plan-2`. The node has the member `git` with these closed members:

| Member | Rule |
| --- | --- |
| `op` | required: `noko/git-commit` or `noko/git-push` |
| `config` | required object, source text at most 65,536 bytes |
| `inputAs` | optional: `json` (default) or `text`, as for data steps |

| Operation | `config`, all members required, no others |
| --- | --- |
| commit | `allowCommit`: the literal `true`. `commitMessageTemplate`: string. `committedFilesTemplate`: string or array of strings |
| push | `allowPush`: the literal `true`. `expectedCommitHashTemplate`: string |

Templates follow `odin/datastep/template.odin`: a string that contains `{{` or `}}` is exactly one `{{ path }}`; any
other string is literal. An inserted value is never rendered again.

Graph rules, checked at compile time by `check_git` (`Role_Conflict`, located at the step):

* G1. A git step is never a fan-out worker. Two branches would race for one index and one branch.
* G2. A push step is not the entry step, and every edge into it is `Local` or `Branch` from a commit step.
  It is therefore never a join.
* G3. A commit step may be ordinary or a join.

Rows of the kind tables:

```odin
case .Git: return {input = true, join = true, gated = true, bound = 65536}            // flowplan kind_rules
case .Git: return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_RESULT_BYTES} // flowrun kind_traits
```

`repeat` is `Declared` and the view sets `repeatable = true` for every git node. `Always` is reserved for kinds without
outside effects, and this step is repeatable only because it reconciles.

## 5. Permission

### 5.1 Command line

`run` and `resume` accept `--git-repo DIR --allow-git-commit [--allow-git-push]`, each token at most once, in any
position before the plan. They are taken out **before** `strip_commands` (`odin/runhost/parse.odin:225`), because that
function counts the remaining tokens. `--authorize-launch` is not needed for git alone.

* Any one of the three without both `--git-repo` and `--allow-git-commit` is `usage`.
* DIR must pass `root_spelling_ok`.
* DIR and the store must not contain each other. The test is `gf_within` in both directions on ASCII-lowercased
  copies, because the usual macOS volume ignores case. Failure is `usage`.
* The combinations refused for `--commands` (`parse.odin:229–236`) are refused here too. `--commands` and git may be
  combined.
* Help texts stay as they are; tests pin them.

### 5.2 Request and codes

`Request` (`odin/runhost/types.odin`, beside `commands`) gains one field `git: Git_Request`.

| Situation (run or resume) | Code |
| --- | --- |
| git steps without the commit permission | `denied` |
| push step without the push permission | `push_denied` |
| permission without a git step, or push permission without a push step | `denied` |
| resume with another repository | `denied` |
| preflight | `git_executable`, `git_repository`, `git_config`, `git_identity`, `git_user_config` |

The first matching row decides, and all permission rows come before the preflight. So a resume that leaves out
`--allow-git-push` on a plan with a push step is `push_denied`, the same code as on run, also when the repository
differs. A resume that adds `--allow-git-push` to a plan without a push step is `denied` by the third row. No resume
can change the push permission in another way, because the plan is sealed and the permission has to fit it.

One exception: a resume with none of the three options whose only remaining work is safety recovery is not refused
(section 5.3). Options that are given are always checked, also then.

### 5.3 Sealing and the second check

> **Changed by `noko-step-union.md` section 4.** The separate git fingerprint described here no longer exists: every step
> authority is sealed by the one value of `odin/stepgrant`, and section 7 of that document gives the grants of a
> call tree. The options, refusal codes and step rules of this document stay.

The run's fingerprint seals the permission:

```
git_fingerprint(base, repo, push) =
    SHA-256( "noko-git-grant-1" || base[32] || u32le(len repo) || repo || u8(push) )
```

`base` is today's value: `command_fingerprint` with `--commands`, else `grant_fingerprint`. A plan without git steps
keeps its old bytes. The binding, journal version and magic do not change.

The coordinator checks once more right before an attempt starts (`coordinator.odin`, beside
`if kind == .Command {has_auth = s.command.granted}`): `.Git` needs `s.steps.git.commit`, and a push operation also
needs `s.steps.git.push`. `git_work` checks `slot.push_allowed` again before it calls `push`.

Reopening a run whose only remaining work is safety recovery still needs no permission, as for commands.

## 6. The commit operation

### 6.1 Input rules (pure, `odin/gitstep`)

* Files: 1 to 2048, unique, each 1 to 1023 bytes of valid UTF-8, no NUL, CR or LF, no leading `/` or `:`, no empty,
  `.` or `..` component, no component equal to `.git` ignoring ASCII case. Two names equal after ASCII lowercasing are
  refused. The list is sorted by bytes.
* Message: valid UTF-8 without NUL, trimmed, 1 to 4096 bytes.
* Wrong type, missing template value or broken rule: reason `input`, `message` or `files`.
* Reasons of `ds.evaluate`: `Limit` is `too_large`, `Out_Of_Memory` is `Memory`, `Cancelled` is `Timeout`, every other
  one is `input`. `git_work` looks at `fr.job_cancelled` before it reads the reason, so a cancel is reported as Stopped.

### 6.2 Running git

Working directory is the repository top level. The environment is exact:

```
PATH=/usr/bin:/bin  HOME=/var/empty  LC_ALL=C  GIT_CONFIG_NOSYSTEM=1  GIT_CONFIG_GLOBAL=/dev/null
GIT_ATTR_NOSYSTEM=1  GIT_TERMINAL_PROMPT=0  GIT_OPTIONAL_LOCKS=0  GIT_LITERAL_PATHSPECS=1
GIT_NO_REPLACE_OBJECTS=1  GIT_GRAFT_FILE=/dev/null  GIT_PAGER=cat  GIT_CEILING_DIRECTORIES=<parent of DIR>
```

plus `GIT_INDEX_FILE` for the private index and the six `GIT_AUTHOR_*`/`GIT_COMMITTER_*` values for `commit-tree`
(20 entries, `commandrun` allows 32). Every call starts with these eleven `-c` pairs:

```
core.hooksPath=/dev/null  core.fsmonitor=false  core.splitIndex=false  core.untrackedCache=false
core.attributesFile=/dev/null  core.askPass=  credential.interactive=never  gc.auto=0  maintenance.auto=false
protocol.allow=never  core.logAllRefUpdates=true
```

The last one is as in Rust (`plumbing.rs:83`). It overrides a repository that turned reflogs off, because
reconciliation depends on the reflog.

`commandrun` allows 64 arguments, so path arguments go in batches of 24. Longer lists use standard input. Output is
collected through the new capture sink, at most 1 MiB; more is reason `git`. The whole step shares 300 s.

### 6.3 Algorithm

TOKEN is the first 32 hex digits of SHA-256 over `"noko-git-step-1"`, run id (u64le), definition, policy, then serial,
step, wave and item (u32le each). The attempt number is left out on purpose: every attempt of one ticket has one token.

1. **Admit the repository again** (section 7): the user may have changed it since the preflight.
2. **Head.** `symbolic-ref --no-recurse -q HEAD` must name `refs/heads/…` directly: a branch that is itself symbolic (an
   alias chain) would leave a ref outside the index transaction, so it is `detached`. Only exit 1 of the same query on
   the branch shows a direct ref; any other answer is `git`. A detached HEAD is also
   `detached`. `rev-parse --verify --end-of-options HEAD^{commit}` gives P, else `no_commit`.
3. **Reconcile.** Read the reflogs of **all** branches, since the user may have switched branches after a kill:
   `log --walk-reflogs --fixed-strings --grep-reflog=noko-git-step:TOKEN --format=%H%x00%gD%x00%gs --branches`. Accept
   only rows whose message is exactly `noko-git-step:TOKEN`. A row of another branch than BRANCH sets `elsewhere`.
   An entry of BRANCH counts as contained only if `merge-base --is-ancestor E HEAD`
   succeeds, because git may write the reflog before the ref. `before_commit` decides (section 8).
4. **Size, locks and index.** `before_commit` said Prepare. First render the output of section 6.4 with a placeholder
   hash of the repository's length (40 or 64) and with the longer status `already-committed`. More than 65,536 bytes
   is `too_large`. Nothing has been written yet: no private index, no object. An existing `index.lock` is `locked`; it is never removed. A shared (split) index is `index`.
   Copy the index to `GIT_DIR/noko-index-TOKEN` (0600, exclusive create). The name is claimed first by creating
   `noko-index-TOKEN.lock` exclusively; a lock that exists is `locked`, and both names stay. Under the claim a stale
   copy of this token is replaced when it is a plain single-link file of this user; anything else is `locked` and stays.
   The copy counts, and a partial copy is removed, only while the claim is still ours and the name still shows the file
   that was created. Without both the names stay and no copy is reported. The claim is given up before git runs, so that git can take its own lock. A missing
   index counts as an empty one. The private copy of step 16, `noko-sync-TOKEN`, is claimed the same way and a
   contested one is `index_not_updated`.
5. **Staged work.** `ls-files --unmerged -z` must be empty, else `index`. Every path from
   `diff-index --cached --name-only --no-renames -z P` must be in the list, else `staged`.
6. **Files.** `ls-files -s -v -z -- PATHS` gives tracked modes. A lowercase or `S` tag (assume-unchanged,
   skip-worktree) is `index`. Each file is examined with `lstat` through no-follow directory descriptors: a regular
   file with one link and at most 64 MiB, whose `F_GETPATH` name equals the spelling in the list, else `file`. A
   missing file must be tracked and becomes a deletion.
7. **Attributes.** `check-attr --stdin -z filter` must say `unspecified` or `unset` for every path, else `filter`.
8. **Blobs.** `hash-object -w --no-filters --stdin-paths`, one `./PATH` per line. Then every file is examined again:
   device, inode, size, mode, mtime and ctime must be the same, else `changed`.
9. **Private index.** `update-index -z --index-info`. Mode is 100755 when the owner may execute the file, else 100644.
   With `core.filemode=false` a tracked file keeps its mode and a new one gets 100644.
10. `diff-index --cached --name-only --no-renames -z P` on the private index must equal the list exactly, else
    `unchanged` (a listed file has no change).
11. `write-tree`, then `commit-tree TREE -p P` with the message and one LF on standard input. The result is C.
12. **Render the output now**, before any ref moves. It cannot be longer than in step 4: only the hash and the shorter
    status differ.
13. HEAD must still name the same branch at P, else `moved`. A cancel seen here is the last one that stops the step.
14. **Update.** `update-ref --create-reflog -m noko-git-step:TOKEN --stdin -z` with `start`, `option no-deref`,
    `update BRANCH C P`, `prepare`, `commit`. From here on calls ignore cancel and each has its own 10 s limit.
15. Read branch and reflog again. `after_update` decides.
16. **Sync the real index**, as one transaction. Create `index.lock` exclusively and copy the index to a private
    file. In the attempt that made the commit the listed entries of the copy must still be what step 6 saw, then the
    same `--index-info` goes to the copy. In a later attempt HEAD is already C, so the old tree is C's parent, not P of
    step 2: `read-tree -m -i C^1 C` on the copy. Then take `GIT_DIR/HEAD.lock` and `COMMON_DIR/BRANCH.lock` as git
    does, require HEAD to name BRANCH at C while they are held, and rename the copy over the index. No lock is waited
    for, none of another writer is touched and no ref is written. A failure is `index_not_updated`, and its evidence
    holds the commit hash, because the commit exists.
17. Remove the private index on every path of the attempt that claimed it, under a new claim: a lock that exists then,
    for example the one a killed git child left, keeps both files. A kill skips this, so a later attempt that finds the ticket's commit (steps
    3 and 16) removes `noko-index-TOKEN` before it syncs. It first creates `noko-index-TOKEN.lock` exclusively, without
    waiting, and holds it until the file is gone, so no git writer can replace the file in between. It leaves the file
    when that lock exists (a git writer may still be at work), when the lock is no longer the one it made, and when the
    name is not a regular file of this user with one link. This cleanup needs no memory and never changes the outcome
    of the step. A kill while the lock is held leaves the lock, and every later attempt then leaves both files.

The worktree is never written.

**Why step 4 uses the longer status.** A repeated attempt that finds its commit reports `already-committed`, eight bytes
more than `committed`. If the check used the shorter word, a commit within eight bytes of the limit could be made and
then not be reported after a crash.

**Sizes on standard input.** Step 4 bounds the sum of all path bytes below 65,536. The longest input of steps 7 to 9 is
then the index information: at most 75 bytes per file besides the path, so 2,048 × 75 + 65,536 = 219,136 bytes, far
below `commandrun.MAX_REQUEST` (1 MiB). The review feared that about 2 MiB of paths could reach `commandrun` and come
back as `Not_Launched`. That cannot happen even without step 4: a job input is at most `MAX_JOINED_BYTES` = 196,633
bytes (`odin/flowrun/command.odin:18`), the config at most 65,536, and each of the unique paths comes from its own
bytes in one of the two. The other half of the finding was right: the check came after the objects were written.

### 6.4 Output

Compact JSON, members in byte order:

```json
{"git":{"branch":"refs/heads/main","commitHash":"…","commitMessage":"…","committedFiles":["a","b"],"operation":"commit","status":"committed"}}
```

`status` is `already-committed` when the commit was found by reconciliation.

## 7. Repository, identity and program

All rules of this section are pure functions over bytes; `local` only reads and runs.

* **Program**: the first candidate that passes: `/Library/Developer/CommandLineTools/usr/bin/git`, `git` in the
  absolute entries of PATH, `/usr/bin/git`. The canonical file is regular, executable, without setuid or setgid, and
  it and all its ancestors belong to root or the user and are not writable by group or others. Else `git_executable`.
* **Repository**: `rev-parse --path-format=absolute --show-toplevel --absolute-git-dir --git-common-dir` and
  `--show-object-format`. The top level must equal DIR byte for byte and in `F_GETPATH`. Linked worktrees and SHA-256
  repositories work. Bare ones do not.
* **Configuration**: `COMMON_DIR/config`, and `GIT_DIR/config.worktree` when the extension is on, are regular files of
  at most 64 KiB and parsed by `config_admit` **before the first git call that would read them**. For a linked
  worktree the `.git` file and `commondir` are read by noko itself to find them. ASCII only, no NUL, CR or backslash,
  no `#`, `;` or `"` in a value. Allowed keys, anything else is `git_config`:

| Section | Keys |
| --- | --- |
| `core` | `repositoryformatversion` 0 or 1, `bare` false, `filemode`, `logallrefupdates`, `ignorecase`, `precomposeunicode`, `symlinks`, `autocrlf` |
| `extensions` | `objectformat` sha1 or sha256, `refstorage` files, `worktreeconfig` once |
| `remote "X"` | `url`, `fetch`, `pushurl` |
| `branch "X"` | `remote`, `merge`, `rebase` |
| `user` | `name`, `email` |

  This keeps out includes, filters, hooks, aliases, `sshCommand` and helpers of the repository itself.
* **Identity**: only the repository's own `user.name` (1 to 256 bytes, trimmed, no control character, `<` or `>`, no
  `.,:;"\'` at either edge) and `user.email` (1 to 254 bytes, no control character, space, `<` or `>`). The date is
  `@SECONDS +0000`. The user's global identity is not used, as in Rust. Else `git_identity`.

## 8. Decisions (pure, replayed by Quint)

"Repeated" means `key.attempt != ticket.serial`. Each reservation raises `highest_attempt`
(`odin/runstate/transition.odin:262`), so equality proves that no replacement ever happened. The reverse is only a
cautious guess, which is the safe side.

`before_commit`:

| Seen | Result |
| --- | --- |
| scan failed | Lost if repeated, else Refuse |
| an entry on another branch | Lost: committing here could be a second commit |
| no entry of this token | Prepare |
| entry contained in the branch, at its tip | Sync, then success |
| entry contained, branch moved on | Done: success, index untouched |
| entry not contained, tip is the entry's parent | Prepare (the ref never moved) |
| entry not contained, anything else | Lost |

`after_update`:

| Seen | Result |
| --- | --- |
| branch or reflog could not be read | Lost |
| tip is our candidate | Sync |
| another entry of this token is contained | Sync at the tip, else Done, with that commit |
| update failed, tip is still P | refusal `ref_update` |
| update failed, another tip, no own entry | refusal `moved` |
| otherwise | Lost |

`before_push` and `after_push`, by what the remote branch shows:

| Remote tip | before, first attempt | before, repeated | after the push |
| --- | --- | --- | --- |
| the commit | `already-pushed` | `already-pushed` | `pushed`, whatever git's exit status was |
| the commit's one parent | send | send | git failed: `rejected`. Git succeeded: Lost |
| missing or another commit | refusal `diverged` | Lost | Lost |
| not readable | refusal `remote_unreachable` | Lost | Lost |

`settle`: every refusal in a repeated attempt whose earlier outcome is not yet known becomes Lost. A Lost git guard is
always Lost. Lost ends the run as `ambiguous` or repeats under the existing limits; it is never shown as a failure.

## 9. The push operation

1. `expectedCommitHashTemplate` renders to a lowercase hash of the repository's length, else `expected_commit`.
2. **The predecessor.** The coordinator takes the latest `Success` receipt before this ticket with wave 0 whose step
   leads to this step, and reads its result with `result_reader` (as `join_source` does in `data_host_darwin.odin`).
   Its `commitHash` must equal the expected hash, else `expected_commit`. The step's input text alone is never trusted
   for this.
3. HEAD must name that `branch` and its tip must be the commit, else `moved`.
4. **Upstream.** `branch.X.remote` and `branch.X.merge` (`refs/heads/…`) from the admitted configuration, one value
   each, else `no_upstream`. One `pushurl`, or else one `url`.
5. **User configuration**, read once with the real HOME and XDG_CONFIG_HOME through
   `config --list -z --show-origin --show-scope --includes`, without `GIT_CONFIG_NOSYSTEM` and `GIT_CONFIG_GLOBAL`.
   Only `system` and `global` entries count, and entries from files inside the repository are dropped. One file
   with scope `unknown` counts as well, as in Rust: `PREFIX/share/git-core/gitconfig` of the admitted git,
   where `PREFIX/libexec/git-core` is what `git --exec-path` prints. Apple's git reports that scope for it, and it holds
   the default `credential.helper=osxkeychain`. `local` resolves the path, checks that it is a regular file of root or
   the user that no one else can write, and passes it as `bundled`; an empty `bundled` admits nothing.
   Kept keys: `credential[.URL].helper`, `.username`, `.usehttppath`;
   `http[.URL].sslcainfo`, `.sslcapath`, `.sslbackend`, `.version`, `.postbuffer`, `.lowspeedlimit`, `.lowspeedtime`;
   `url.BASE.insteadof`, `.pushinsteadof`. Other keys are ignored.
6. **URL** after rewriting (longest match; `pushInsteadOf` first): `ssh://`, the scp form `user@host:path`, or
   `https://` without user information, else `remote_url`. No path, `file:`, `http:`, `ext::` or leading `-`.
7. **Credentials.** HTTPS needs one admitted helper: `osxkeychain`, a helper file in git's own exec path, or exactly
   `!/opt/homebrew/bin/gh auth git-credential` or `!/usr/local/bin/gh auth git-credential` for `github.com`. No
   arguments, no other shell text. Else `credentials`. SSH uses
   `/usr/bin/ssh -F /dev/null -oBatchMode=yes -oPermitLocalCommand=no -oProxyCommand=none`.
8. The kept entries go to a private 0600 file `GIT_DIR/noko-config-TOKEN`, used as `GIT_CONFIG_GLOBAL` and removed on
   every path. The environment also gets the real HOME and, when set, `SSH_AUTH_SOCK`, `XDG_CONFIG_HOME` and
   `GH_CONFIG_DIR`. `protocol.https.allow` and `protocol.ssh.allow` are `always`; every other protocol stays `never`.
9. `ls-remote --refs -- URL MERGE` gives the remote tip; `before_push` decides.
10. `push --porcelain --no-verify --no-follow-tags --recurse-submodules=no -- URL COMMIT:MERGE`, never with force. The
    full hash is sent instead of `HEAD`, so a branch that moves in between cannot change what is pushed. A cancel after
    this call has started gives Lost, and the stop then decides the run.
11. A second `ls-remote`; `after_push` decides.

```json
{"git":{"commitHash":"…","operation":"push","pushedBranch":"refs/heads/main","pushedRemote":"origin","status":"pushed"}}
```

The URL is never in an output or a report, since it may hold private names.

**Checks and remotes.** `gitstep.LOCAL_REMOTES :: #config(GITSTEP_LOCAL_REMOTES, false)`. Only with it `url_admit`
accepts `file:///…` and `protocol.file.allow` becomes `always`. Only the check driver is built with it. No connector
base is involved: noko opens no connection and stores no credential itself; git does, with the user's own helpers.

## 10. Failure evidence

At most 192 bytes and only fixed words:

```json
{"status":"failed","op":"noko/git-commit","reason":"staged"}
{"status":"failed","op":"noko/git-commit","reason":"index_not_updated","commitHash":"…"}
```

It never holds a path, message, URL or git's own text. It appears under `stepFailures`, like that of data steps.

## 11. Packages and public API

```
odin/gitstep        pure rules, parsers, decisions, rendering   imports core, odin/datastep
odin/gitstep/local  runs git, examines files, commit and push   imports core, gitstep, commandrun
odin/flowplan       the plan member (no new import)
odin/runhost        permission, slot, worker, preflight         imports gitstep, gitstep/local
```

### 11.1 `odin/gitstep`

```odin
package gitstep

LOCAL_REMOTES :: #config(GITSTEP_LOCAL_REMOTES, false)
MAX_FILES :: 2048; MAX_PATH :: 1023; MAX_MESSAGE :: 4096
MAX_RESULT :: 65536; MAX_EVIDENCE :: 192; MAX_CONFIG :: 65536; MAX_OUTPUT :: 1 << 20
MAX_FILE_BYTES :: 64 << 20; STEP_MS :: 300_000; SETTLE_MS :: 10_000; TOKEN_BYTES :: 32

Op :: enum u8 {Commit, Push}
Reason :: enum u8 {
	None, Git, Repository, Repository_Config, Identity, Input, Message, Files, No_Commit, Detached, Locked,
	Staged, Index, Filter, File, Changed, Unchanged, Ref_Update, Moved, Index_Not_Updated, Too_Large, Timeout,
	Expected_Commit, No_Upstream, Remote_Url, User_Config, Credentials, Remote_Unreachable, Diverged, Rejected,
	Memory, // never rendered: the host reports the attempt as lost
}
op_id       :: proc "contextless" (op: Op) -> string
reason_name :: proc "contextless" (r: Reason) -> string // the lowercase words of this document

Oid :: struct {data: [64]u8, n: u8} // n is 40 or 64
oid_parse :: proc "contextless" (s: string) -> (Oid, bool)
oid_text  :: proc(o: ^Oid) -> string // borrows o

// input.odin. Everything returned borrows `a`. The caller passes an arena it owns.
Commit_Input :: struct {message: string, files: []string}
commit_input :: proc(config, input: string, input_as: ds.Input_As, stop: ds.Stop, a: mem.Allocator) -> (Commit_Input, Reason)
push_input   :: proc(config, input: string, input_as: ds.Input_As, stop: ds.Stop, a: mem.Allocator) -> (Oid, Reason)
path_ok      :: proc(path: string) -> bool
message_trim :: proc(message: string) -> (string, bool)
branch_ok    :: proc(ref: string) -> bool

// repo_config.odin
Repo_Config :: struct {
	sha256, filemode, worktree_config: bool,
	name, email: string,
	remotes:  []Remote, // name, urls, push_urls
	branches: []Branch, // name, remotes, merges
}
config_admit :: proc(text: []u8, worktree: bool, into: ^Repo_Config, a: mem.Allocator) -> Reason
identity_ok  :: proc(name, email: string) -> bool
Upstream     :: struct {remote, merge, url: string}
upstream     :: proc(c: ^Repo_Config, branch: string) -> (Upstream, Reason)

// transport.odin
User_Entry  :: struct {key, value: string}
user_config :: proc(listing: []u8, repo, bundled: string, a: mem.Allocator) -> ([]User_Entry, Reason)
rewrite_url :: proc(entries: []User_Entry, url: string, has_push_url: bool, a: mem.Allocator) -> (string, Reason)
Transport   :: enum u8 {Ssh, Https, Local}
url_admit   :: proc(url: string) -> (Transport, string /* host */, Reason)
helper_admit :: proc(value, host: string) -> bool
config_file :: proc(entries: []User_Entry, a: mem.Allocator) -> ([]u8, Reason) // what git reads as its global file

// decide.odin: the tables of section 8
Seen          :: struct {scan_ok, elsewhere, entry, contained, at_tip, tip_is_parent, repeated: bool}
Before_Commit :: enum u8 {Prepare, Sync, Done, Refuse, Lost}
before_commit :: proc "contextless" (s: Seen) -> Before_Commit
Updated       :: struct {observed, tip_is_candidate, own_contained, own_at_tip, update_failed, tip_is_parent: bool}
After_Update  :: enum u8 {Sync_Candidate, Sync_Own, Done_Own, Ref_Update, Moved, Lost}
after_update  :: proc "contextless" (u: Updated) -> After_Update
Remote_Tip    :: enum u8 {Unreadable, Missing, Parent, Commit, Other}
Before_Push   :: enum u8 {Already, Send, Unreachable, Diverged, Lost}
before_push   :: proc "contextless" (tip: Remote_Tip, repeated: bool) -> Before_Push
After_Push    :: enum u8 {Pushed, Rejected, Lost}
after_push    :: proc "contextless" (tip: Remote_Tip, exit_ok: bool) -> After_Push
push_allowed  :: proc "contextless" (commit, push: bool) -> bool // both

// render.odin. ok is false when dst is too small.
render_commit  :: proc(dst: []u8, branch, hash, message: string, files: []string, already: bool) -> (n: int, ok: bool)
render_push    :: proc(dst: []u8, hash, remote, branch: string, already: bool) -> (n: int, ok: bool)
render_failure :: proc(dst: []u8, op: Op, r: Reason, commit := "") -> (n: int, ok: bool)
commit_result  :: proc(text: string, a: mem.Allocator) -> (branch: string, hash: Oid, ok: bool) // reads render_commit's form
token          :: proc "contextless" (run_id: u64, definition, policy: [32]u8, serial, step, wave, item: u32) -> [TOKEN_BYTES]u8
```

### 11.2 `odin/gitstep/local` (darwin)

```odin
package gitstep_local

Cut      :: enum u8 {Before_Update, After_Update, After_Sync, Before_Send, After_Send}
Cut_Hook :: #type proc "contextless" (at: Cut) // nil in production
Env      :: struct {home, path, ssh_auth_sock, xdg_config_home, gh_config_dir: string}

// Every string is borrowed for one call.
Host :: struct {
	guard, git, repo: string,
	env:       Env,
	cancelled: commandrun.Cancel_Check,
	ctx:       rawptr,
	cut:       Cut_Hook,
	a:         mem.Allocator, // thread safe; all of it is freed before return
}
Attempt :: struct {token: string, repeated: bool, now_s: i64}
Outcome :: enum u8 {Done, Refused, Lost, Not_Launched, Stopped}
// out holds the result for Done and the evidence for Refused.
commit :: proc(h: ^Host, at: Attempt, in_: gs.Commit_Input, out: []u8) -> (n: int, o: Outcome)
push   :: proc(h: ^Host, at: Attempt, branch: string, commit: gs.Oid, out: []u8) -> (n: int, o: Outcome)

find_git  :: proc(path_list: string, buf: ^[1024]u8) -> (string, gs.Reason)
preflight :: proc(h: ^Host, push: bool) -> gs.Reason
```

`Not_Launched` is returned only if no git child of this step ever started and the attempt is not repeated.

### 11.3 `commandrun`: one addition

```odin
Sink    :: #type proc(ctx: rawptr, data: []u8)
Capture :: struct {data: [CAPTURE_BYTES]u8, n: int, total: u64, sink: Sink, sink_ctx: rawptr}
```

`capture_add` calls `c.sink(c.sink_ctx, data)` first when it is set. `run` resets only `n` and `total` already. The
command host zeroes its capture after each use, so its sink stays nil.

### 11.4 `odin/flowplan/git.odin`

```odin
Git_Op   :: enum u8 {Commit, Push}
Git_View :: struct {op: Git_Op, input_as: ds.Input_As, config: string} // config borrows the plan's source until release
git :: proc(p: ^Plan, i: Node_Index) -> (Git_View, bool)

@(private) Git_Record :: struct {op, input_as, start, end: u32}
@(private) schema_git :: proc(s: ^Schema, i: u32) -> bool
@(private) lower_git  :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic
@(private) check_git  :: proc(p: ^Preparation, b: ^Backing) -> Diagnostic
```

`lower_git` checks templates by passing `{"payload":` + config + `}` to `ds.check_config(.Compose, …)`. The file
imports only `../datastep`, which the package already imports.

### 11.5 `odin/runhost`

```odin
// git_grant.odin, pure
GIT_GRANT_TAG :: "noko-git-grant-1"
Git_Request   :: struct {on, push: bool, repo: string} // repo borrows argv
strip_git           :: proc(rest: []string, buf: ^[32]string) -> (out: []string, g: Git_Request, ok: bool)
git_fingerprint     :: proc(base: [32]u8, repo: string, push: bool) -> [32]u8
request_fingerprint :: proc(req: ^Request) -> [32]u8 // the base value, with git around it when on
step_grants_match   :: proc(req: ^Request, plan: ^fr.Plan, fp: [32]u8) -> bool
git_grant_code      :: proc(plan: ^fr.Plan, g: Git_Request) -> string // "", "denied" or "push_denied"
git_paths_apart     :: proc(repo, root: string) -> bool

// git_host_darwin.odin
Git_Host :: struct {commit, push: bool, git: string, env: gl.Env, slots: [fr.MAX_CONCURRENCY]^Git_Slot}
git_preflight :: proc(s: ^Session, out: ^Report) -> bool // finds git, reads Env once, reports a code
git_prepare   :: proc(s: ^Session, slot_idx: int, key: rs.Key) -> bool
git_work      :: proc(ctx: rawptr, job: ^fr.Job)
git_release   :: proc(s: ^Session)
```

`step_worker` receives only the ticket today. Its last parameter becomes `key: rs.Key`; the existing cases pass
`key.ticket`. The one call site is in `coordinator.odin` (`step_worker(s, slot_idx, kind, key.ticket)`).

`fr.Plan` gains `gits` and `pushes` (counts of steps), set in `flowplan/local/view.odin` in the loop that counts
`versioned`.

## 12. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| `Git_Slot`, `Git_Host` strings | the `Session` | `git_release`, called by `step_hosts_release` after the pool is destroyed |
| `Git_View.config` | `s.admitted.handle` | after the pool is destroyed |
| repository text | argv | process end |
| job input | the pool's stable copy | when the job is joined |
| predecessor result | bytes in the slot | overwritten by the next prepare |
| everything in `commit` and `push` | one `mem.Dynamic_Arena` over `h.a` in that call | before return |
| private index and config file | the running attempt | on every return; after a kill by the next attempt of the token |

Each pointer in `Git_Slot` gets a `// lifetime:` comment. `git_work` ends with exactly one call:

| Outcome | Call |
| --- | --- |
| Done | `job_command_done(job, out, false)` |
| Refused | `job_command_done(job, evidence, true)` |
| Lost | `job_command_lost(job, false)` |
| Not_Launched | `job_command_lost(job, true)` |
| Stopped | `job_command_stopped(job)` |

Out of memory is Not_Launched before the first git child, Lost afterwards if repeated or if the update has started, and
otherwise refusal `git`. No cleanup writes a named result inside `defer`; cleanup errors of private files are ignored,
since the next attempt or the next token never reads them.

Timeouts: before step 14 of the commit, `timeout`; during the update or the send the observation decides.

## 13. Invariants, Lean and Quint

* I1. The local branches never hold two commits of one ticket (limits: section 17, items 5 and 9).
* I2. A commit success names a commit that is contained in the branch.
* I3. Nothing is sent without both permissions and without a matching commit success of the direct predecessor.
* I4. After an unknown send or update nothing is reported as a definite failure.
* I5. No forced update: the remote tip is replaced only when it is the commit's parent.
* I6. After a stop no attempt starts.
* I7. A refusal before the update leaves branch, real index and worktree as they were.
* I8. A plan without git steps gives the same bytes and codes as before.

**Lean: none.** The only arithmetic is fixed limits and a sum compared with a constant.

**Quint**: `odin/gitstep/git_step.qnt`, replayed by `odin/gitstep/replay/main.odin`.

* State: `tip` (0 = parent P, 1 = first candidate, 2 = second candidate, 3 = foreign commit on top of the current tip,
  4 = foreign commit on P), `inBranch: Set[int]`, `entries: Set[int]` (reflog entries of the token), `attempt`,
  `phase`, `switched` (HEAD names another branch than the entry), `late` (an update of a killed attempt that may still land), `remote`, `sent`, `mayCommit`, `mayPush`,
  `stopped`, `result`, and `last` (decision name, its inputs and its result) for the replay.
* Actions: `scan`, `prepare`, `update_ok`, `update_fail`, `entry_without_ref`, `observe`, `sync`, `user_commits`, `user_switches`,
  `kill` at any phase, `late_lands`, `resume_run`, `cancel`, `read_remote`, `send_ok`, `send_lost`, `send_refused`,
  `remote_moves`, `read_again`.
* `safe` is the conjunction of `oneCommitPerTicket` (I1), `successIsContained` (I2), `pushNeedsBoth` (I3),
  `unknownNeverDefinite` (I4), `noForce` (I5) and `stopIsFinal` (I6).
* Named runs, each ending in `_run`: `commit_success`, `kill_before_update`, `kill_after_update`,
  `entry_without_ref`, `user_commit_after_kill`, `user_switch_after_kill`, `late_update_lands`, `cancel_before_update`, `push_success`,
  `push_needs_permission`, `killed_push_landed`, `killed_push_not_landed`, `remote_diverged`.
* The replay calls `before_commit`, `after_update`, `before_push`, `after_push` and `push_allowed` with the inputs in
  `last` and compares the result. It fails on an unknown decision name and when a trace holds no decision.

`late_lands` needs one assumption, written in the model: an update lands only while the branch is still at its
expected value (the compare-and-set of `update-ref`). Without it I1 would be false.

## 14. Files

New:

```
odin/gitstep/{types,input,repo_config,transport,decide,render}.odin   odin/gitstep/{input,config,transport,decide,render}_test.odin
odin/gitstep/git_step.qnt                    odin/gitstep/replay/main.odin
odin/gitstep/local/{run,files,repository,commit,push}_darwin.odin     odin/gitstep/local/local_test.odin
odin/flowplan/git.odin                       odin/flowplan/git_test.odin
odin/runhost/git_grant.odin                  odin/runhost/git_host_darwin.odin        odin/runhost/git_test.odin
tests/git_steps/{check.py,mutations.py,names.py}   tests/git_steps/consumer/main.odin
```

Changed, a few lines each:

| File | Change |
| --- | --- |
| `odin/flowplan/graph.odin` | `Git = 11,` with the comment `// 7 to 10 are reserved`; `case "git": return .Git` |
| `odin/flowplan/kinds.odin` | rows in `kind_rules`, `KIND_NAMES`, `schema_kind_member`, `lower_kind` |
| `odin/flowplan/plan.odin` | `gits: [128]Git_Record`; the final `return check_data(p,b)` becomes two checks |
| `odin/flowplan/diagnostic.odin` | the six new member names in `safe_field` |
| `odin/flowplan/local/view.odin` | `case .Git:` with `repeatable = true`; the counts `gits` and `pushes` |
| `odin/flowrun/plan.odin`, `kinds.odin` | `Git = 11`; `gits, pushes: int`; the traits row |
| `odin/planhost/planhost.odin` | `caps.kinds += {.Git}` in `run_caps` only |
| `odin/planhost/cli/kind_views.odin` | `case .Git:` gives kind `git` and the operation id |
| `odin/commandrun/command.odin` | the sink of section 11.3 |
| `odin/runhost/types.odin`, `parse.odin`, `execute.odin`, `coordinator.odin`, `step_host_darwin.odin` | section 15, steps 8 to 11 |
| `odin/nodecatalog/catalog.odin:82`, `odin/cmd/noko/web_console_darwin.odin:32` | one name each |
| `odin/noderun/plan.odin` | the name in `kind_name` (`:130`), **and** `&& k != .Git` in the loop of `builtin_of` (`:149`). That loop admits every kind it does not exclude, so the name alone would make `node run git` a supported builtin without a permission |
| `odin/noderun/noderun_test.odin` | `"git"`, `"noko/git-commit"` and `"noko/git-push"` in the list of refused ids of `sleep_and_data_operations_become_a_two_step_plan` (`:303`) |
| `mise.toml` | the new task; its name at the end of `[tasks.test]` depends |

Before editing, search for arrays indexed by either `Node_Kind`. The enum now has a gap, so each needs `#sparse`.

## 15. Implementation instructions

Work in this order. After each numbered step run `odin check` on the packages it touched. Nothing may be built or run in
this phase. Read `shared/odin-safety/SKILL.md` first.

1. **`commandrun`**: add `Sink` and the two fields; extend `capture_add`; add the unit test
   `the_sink_sees_every_byte` (feeds 9,000 bytes in three parts, expects 9,000 in the sink and `CAPTURE_BYTES` in `data`).
2. **`odin/gitstep`**: write `types`, `decide`, `render`, `input`, `repo_config`, `transport` to section 11.1. In
   `commit_input` and `push_input` call `ds.evaluate` with `.Compose` and the wrapped config, output buffer `MAX_OUTPUT`
   from `a`, then parse with `json.parse(…, .JSON, true, a)`. Escape JSON strings as `datastep` does: `\"`, `\\`,
   `\b \f \n \r \t`, and `\u00XX` lowercase for other control characters; everything else as it is.
3. **`gitstep/local/run_darwin.odin`**: one function
   `git_run(r: ^Run, args: []string, stdin: []u8, extra: []cr.Env_Entry, mode: Mode) -> Git_End`. `Run` holds the host,
   the arena, a deadline and `started: bool`. `Mode` is `{Normal, Settle}`: Normal passes the cancel check and the time
   left of 300 s, Settle passes no cancel check and 10 s. `Git_End` is
   `{status: {Ok, Exit, Cancelled, Timeout, Lost, Not_Launched, Overflow}, code: int, out: []u8}`. The sink appends to
   an arena buffer and sets `overflow` past 1 MiB. Heap-allocate the `cr.Capture`.
4. **`files_darwin.odin`**: open directories component by component with `O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC` and
   `openat`, then `fstatat` with `AT_SYMLINK_NOFOLLOW`. Close each descriptor on every path. Reuse the constant 50 for
   `F_GETPATH` (`odin/runhost/fs_darwin.odin:156`).
5. **`repository_darwin.odin`**: `find_git`, reading the configuration, admission, head, `preflight`. Reading comes
   before the first git call. Compare the paths that noko derived with the ones git prints; a difference is `repository`.
6. **`commit_darwin.odin`** and **`push_darwin.odin`**: sections 6.3 and 9, using only the functions of `decide.odin` for
   every row of section 8. Call `h.cut` at the five points when it is set.
7. **`flowplan`** and **`flowplan/local`**, **`flowrun`**, **`planhost`**, the three name tables, and `builtin_of` of
   `noderun` in the same edit as its name: section 14. In
   `schema_git` use `fields(s, i, {"op","config","inputAs"}, 2, &f)`, then `fields` on the config with the exact member
   list of the operation. `allowCommit` and `allowPush` need `s.tape[v].kind == .True`; `.False` is
   `reject(s, v, .Invalid_Value)`, any other kind `.Wrong_Type`. In a files array every element must be `.Text`.
8. **`runhost/git_grant.odin`**, then `parse.odin`: insert `strip_git` before `strip_commands` and set `req.git`.
   Repeat the refused combinations. In `validate_request` (`execute.odin:139`) add the same block for `req.git`,
   including `git_paths_apart(req.git.repo, req.root)`, and refuse `push` or `repo` when `on` is false.
9. **`execute.odin`, run path**: after the commands gate (`:550`) report `git_grant_code(plan, req.git)` when it is not
   empty. After `command_secrets` (`:635`) call `git_preflight` when `req.git.on`; it sets `s.steps.git.commit` and
   `.push` only on success. At `:728` wrap: `if req.git.on {fp = git_fingerprint(fp, req.git.repo, req.git.push)}`.
10. **`execute.odin`, resume path** (`:1404` onward):
    * beside the check of `req.commands`, and only when git options were given:
      `if req.git.on {if code := git_grant_code(plan, req.git); code != "" {report_error(out, code); return}}`.
      Without the guard a resume without options would be refused although only safety recovery is left. A git plan
      resumed without options and with other work left is `denied` by the existing test
      `launches && !safety && !grant_matches`;
    * the branch `if plan.commands > 0` becomes `if plan.commands > 0 || plan.gits > 0 {grant_matches = step_grants_match(req, plan, fp)}`;
      the function keeps every condition of the present expression, with `req.commands == (plan.commands > 0)` in place
      of `req.commands`, and adds `req.git.on == (plan.gits > 0)`. It compares `fp` with `request_fingerprint(req)`;
    * both conditions `supplied || req.commands` gain `|| req.git.on`; `launches` gains `|| plan.gits > 0`;
    * after `command_secrets` call `git_preflight` when `plan.gits > 0 && !safety`.
    `plan.agents == 0 && supplied` stays as it is.
11. **`step_host_darwin.odin`** and **`coordinator.odin`**: the field `git: Git_Host`, the worker case, the release call,
    `case .Data, .Git:` in `step_failure_text`, the changed parameter, and the authority check beside `:1145`. Under
    `when RUNHOST_DRIVER` the host's hook calls `st.probe_cut` with `git_before_update`, `git_after_update`,
    `git_after_sync`, `git_before_send` and `git_after_send`; otherwise it is nil.
    The driver also sets `write`, which with `RH_GIT_SHORT` stops at
    `git_index_write` and halves one write of an index copy.
12. **`git_prepare`**: allocate or zero the slot, resolve the view, copy the token, `repeated`, the host strings, and for
    a push the predecessor's result. A predecessor that cannot be read is not a prepare failure: the worker refuses with
    `expected_commit`.
13. **Model and replay** (section 13).
14. **Tests, controls, task** (section 16). Give `tests/git_steps/check.py` the harness of
    `tests/command_steps/check.py`, as `tests/data_steps/check.py` does.
15. Run the type check script and `check.py` of the safety rules against `9b6f091`. Write `notes/implementation.md` with
    every test, model and control as NOT RUN, and append an "Implementation status" section here.

Keep every file under 1,000 lines. Do not add git code to `execute.odin` beyond the calls above; it already has 1,801.

## 16. Acceptance tests

Every repository, bare remote, HOME and store is made below the private scratch directory. The harness runs git with its
own exact environment and `GIT_CONFIG_NOSYSTEM=1`. No test contacts a network address or a key chain.

### 16.1 Expected hashes

`check.py` computes them without git and without the product: blob, tree and commit objects are built as bytes
(`b"blob %d\0"`; tree entries sorted with a `/` after directory names; commit text with tree, parent, author, committer,
blank line, message, LF) and hashed with `hashlib.sha1` or `sha256`. Only the commit time is taken from the product's
commit, and it must lie between the start and the end of the call.

### 16.2 Unit tests

| Package | Tests |
| --- | --- |
| `gitstep` | `paths_and_messages`, `templates_give_message_files_and_hash`, `repository_config_is_a_closed_list` (one refused line per key class: include, filter, hooksPath, sshCommand, credential, alias, backslash, comment in a value), `identity_rules`, `urls_and_helpers` (accepted and refused rows), `user_config_drops_repository_files` (also: scope `unknown` counts only for `bundled`), `decision_tables` (every row of section 8, written out as literals), `rendered_results_and_limits`, `evidence_holds_fixed_words_only`, `the_token_ignores_the_attempt` |
| `flowplan` | `git_nodes_compile`, `git_config_is_exact`, `git_graph_rules` (G1 to G3) |
| `flowrun` | `git_traits_and_limit` |
| `noderun` | the extended list of refused ids (section 14) |
| `runhost` | `git_options_parse`, `git_fingerprint_covers_every_field`, `old_fingerprints_are_unchanged`, `git_grant_codes`, `git_refuses_other_run_modes` |

`git_fingerprint_covers_every_field` compares with a digest computed beforehand by Python and written as a literal.

### 16.3 Process cases (`check.py process DRIVER SCRATCH`)

| Case | Expectation |
| --- | --- |
| `commit` | new, changed, executable and deleted file in one commit; hash equal to 16.1; index equals the new tree; other changed files still changed; one reflog entry |
| `commit_sha256`, `commit_worktree` | the same in a SHA-256 repository and in a linked worktree |
| `commit_refusals` | one row each for `staged`, `unchanged`, `file` (symlink, hard link, missing untracked, wrong case), `filter`, `locked`, `detached`, `no_commit`, `index` (skip-worktree), `files`, `message`, `too_large`: exact evidence, and branch, index bytes and worktree unchanged. For `too_large` (about 65,000 bytes of paths in the config and a message of 4,000 bytes) the object directory also has the same files as before |
| `planted` | hooks of every name, a filter driver, fsmonitor and `core.sshCommand` that would each write a marker: a refusal or a commit, never a marker |
| `preflight` | each code of 5.2; the store directory stays empty |
| `grants` | every row of 5.2 on run and resume; after `push_denied` branch and remote are unchanged. A resume of a push plan with another repository and without `--allow-git-push` is `push_denied` |
| `grants_safety` | a push run killed before the send and past its deadline: resume with only `--git-repo` and `--allow-git-commit` is `push_denied` and leaves the journal bytes unchanged; then resume without options ends the run by its deadline, starts no git child and leaves the remote unchanged |
| `crash_before_update`, `crash_after_update`, `crash_after_sync` | `RH_CUT_EXIT`, exit 42, then resume: exactly one commit with this token, success, index in step. The last two say `already-committed` |
| `crash_at_limit` | output with `already-committed` exactly 65,536 bytes long, killed after the update, resume: success with that output. One more message byte in a fresh repository: `too_large` |
| `crash_then_user_commit` | killed after the update, a user commit on top, resume: success, no second commit, index untouched |
| `crash_then_switch` | killed after the update, another branch checked out, resume: `ambiguous`, no commit on either branch |
| `race` | `RH_CUT_PAUSE=git_before_update`, a foreign commit, SIGCONT: `moved`, and the foreign commit stays |
| `cancel` | cancel while paused before the update: `cancelled`, no commit |
| `push` | bare remote over `file://`: the tip is the commit; output exact |
| `push_already`, `push_diverged`, `push_rejected` | remote already there; remote with another commit; remote with `receive.denyNonFastForwards` and a refusing `pre-receive` hook of the test's own |
| `push_wrong_hash` | an expected hash that is not the predecessor's: `expected_commit`, remote unchanged |
| `crash_before_send`, `crash_after_send` | resume pushes once, or says `already-pushed` |
| `crash_push_diverged` | killed after the send, remote replaced, resume: `ambiguous`, not a failure |
| `private_text` | a marker in message, file name and URL never appears in a failure report or in stderr |

`check.py process NOKO SCRATCH` runs the commit, refusal, preflight and grant cases that need no cut with the product
binary, and expects `remote_url` for a `file://` remote. That shows the test switch is off in noko.
`check.py noko NOKO SCRATCH` checks `workflow validate` (its `stepKinds` row) and the refusal by `node run`, serve and
profile, catalog, prompt, progress and typed runs. A plan with an old kind gives the same store bytes with the
binaries before and after this change, apart from times; the base driver is built as `tests/data_steps/check.py` does.

### 16.4 Mutation controls (`mutations.py`)

Each edits one line of a staged copy, after the unedited copy passed. All ten must be caught for the named reason.

| # | Edit | Caught by |
| --- | --- | --- |
| M1 | `push_allowed` returns `commit` alone | `decision_tables` |
| M2 | `git_grant_code` never says `push_denied` | process `grants` |
| M3 | the push byte left out of `git_fingerprint` | `git_fingerprint_covers_every_field` |
| M4 | the reflog scan reports "no entry" | process `crash_then_user_commit` |
| M5 | the predecessor hash is not compared | process `push_wrong_hash` |
| M6 | the test for foreign staged paths removed | process `commit_refusals`, row `staged` |
| M7 | `--force` added and `Other` treated as `Parent` | process `push_diverged` |
| M8 | `noForce` holds, but the model's send ignores `mayPush` | Quint run `push_needs_permission_run` |
| M9 | `&& k != .Git` removed from `builtin_of` | `sleep_and_data_operations_become_a_two_step_plan` |
| M10 | the size check of step 4 renders with `already = false` | process `crash_at_limit` |

### 16.5 The mise task

Add after `verify:data-steps`, and add `"verify:git-steps"` to `[tasks.test]` depends:

```toml
[tasks."verify:git-steps"]
description = "Git steps: plan grammar, commit and push permissions, exact commits against independently computed hashes, local remotes only, Quint decisions with production replay, crash reconciliation and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product and git child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/gitstep --require odin/datastep --forbid odin/commandrun --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd --forbid vendor
python -B "$deps" odin/gitstep/local --require odin/gitstep --require odin/commandrun --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/flowplan --forbid odin/gitstep --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/gitstep/local --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in gitstep gitstep/local commandrun flowplan flowplan/local noderun; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:1 runhost:5; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/git_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build tests/git_steps/consumer -vet -vet-packages:main,gitstep -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,gitstep,gitstep_local -o:"$mode" -define:RUNHOST_DRIVER=true -define:GITSTEP_LOCAL_REMOTES=true -out:"$work/$mode/driver"
done
model=odin/gitstep/git_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/gitstep/replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/git_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/git_steps/check.py records "$work/none/driver" "$scratch"
python -B tests/git_steps/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/git_steps/check.py pure "$work/speed/consumer" "$scratch"
fi
python -B tests/git_steps/check.py process "$check_noko" "$scratch"
python -B tests/git_steps/check.py noko "$check_noko" "$scratch"
python -B tests/git_steps/mutations.py "$scratch/mutations"
'''
```

The consumer has two modes: `config FILE` prints the admitted fields or the reason of a repository configuration, and
`url URL` prints transport and host or the reason. `pure` compares both with a second implementation in Python over the
rows of section 7 and 9 and 300 seeded random variations. `records` compares the store bytes of old plans.

## 17. Differences from Rust, and what stays open

| Rust | Here | Why |
| --- | --- | --- |
| `allowCommit`/`allowPush` checked when the step runs | literal `true` at compile time | the mistake shows before any step ran |
| transaction journal in a private state directory | token in the branch reflog | one source of truth, moved together with the ref by git |
| `.git` refused as first component | in every component, ignoring case | nested repositories, and volumes that ignore case |
| – | names that differ only in case are refused | they are one file on the usual macOS volume |
| result limited by the store | 65,536 bytes, checked before anything is written | the engine's result limit |
| pushes `HEAD:MERGE` | pushes the hash | `HEAD` could move in between |
| nonzero push exit is unknown | success when the remote shows the commit | the remote is the evidence |
| helper and git text in some errors | fixed words | such text can hold private data |
| protocol checked on the URL | also git's own protocol allow list | second barrier |
| a commit receipt kept by the server | output member `branch` | the push needs it, and the result is already durable |
| approval from the server route | the options of section 5 | noko's local run has no such route |

Left open on purpose:

1. `noko/git-publish-branch`: needs a catalog transport permission that does not exist here.
2. `--allow-git-commit` and `--allow-git-push` of `directrun` stay refused.
3. Linux. `gitstep/local` is darwin only, like `commandrun`.
4. After SIGKILL git may leave its own `index.lock` or ref lock, and a kill inside step 16 leaves the `index.lock`,
   `HEAD.lock` or branch lock of noko. The step reports `locked`, `ref_update` (Lost when repeated) or
   `index_not_updated` and never removes them. The same holds for the `.lock` of a `noko-index-TOKEN` or
   `noko-sync-TOKEN` scratch name, left by a killed git child or by a kill during a claim. The user must.
5. Git syncs refs, not reflogs. After a power loss the entry can be missing although the ref moved. The repeated attempt
   then finds the files unchanged and ends `ambiguous`; if the user changed the same files meanwhile, it makes a second
   commit.
6. Only the last of several commit steps can be pushed, and only if its parent is already on the remote, as in Rust.
7. HTTPS and SSH pushes are never exercised by a check. Their rules are tested as text only.
8. Line-ending conversion is not applied: file bytes are committed as they are, as in Rust.
9. If the user deletes the branch, or lets its reflog expire, between a kill and the resume, the earlier commit cannot
   be found and a new one may be made. The commit is then no longer known to any reflog noko could read.

To confirm first in the build phase, because it was taken from documentation:

* the line form of `ls-files -s -v -z` (expected: tag, space, mode, space, hash, space, stage, TAB, path, NUL);
* `log --walk-reflogs --grep-reflog` with `--fixed-strings`, `%gD` and `%gs`, and with `--branches` when some
  branches have no reflog (if this fails, list the branches with `for-each-ref` and scan them in batches of 24);
* that `update-ref --stdin` accepts `-m` and `--create-reflog` together with `option no-deref`;
* that Apple's git shows its bundled gitconfig with scope `unknown`, as the Rust source says;
* whether `check-attr` and `read-tree -m -i` behave the same in Apple's git;
* that `native_ignore_sigpipe` runs before the preflight on the run and resume paths of noko and of the driver.

## Review corrections

| Finding | Result |
| --- | --- |
| 1. `builtin_of` would admit `git` | right; sections 14, 15 step 7, 16.2, control M9 |
| 2. Two codes for a resume without the push permission, and an unguarded check | right; it is `push_denied`, and the check runs only when git options were given: sections 5.2, 15 step 10, 16.3 |
| 3. `too_large` checked too late | right that objects were written first: now step 4 of section 6.3. Wrong that `commandrun.MAX_REQUEST` could be exceeded; the evidence is in section 6.3 |
| Notes on `logAllRefUpdates`, `C^1` and Apple's bundled configuration | taken over: sections 6.2, 6.3 step 16, 9 step 5 |

## Gekko gaps

None. This slice has no user interface, and no Metal or other low-level interface code was found or needed.

## Checks of this document

The type check script was run on the unchanged tree plus this document, again after the review corrections. That says nothing about the design. No build,
test, model, proof, git command or program was run.

## Implementation status

Written on 2026-12-26 in the build-free phase. The line at the top of this document still holds: nothing has been
built, run or proven. Only `odin check`, the whole type check and the safety rules ran.

Written: everything in section 14, plus `tests/git_steps/rules.py` (the second implementation used by
`check.py pure`, split off to keep files under 1,000 lines). Every unit test, the Quint model and its replay, every
process, record and surface case, the ten mutation controls and `verify:git-steps` are **NOT RUN**.

Differences from the text above:

* `gitstep` also has `MAX_URL` (2,048 bytes) and `has_push_url`.
* The private global file of a push holds the `credential` and `http` entries only. The URL is rewritten by noko, so
  `url.*` entries are left out and git cannot rewrite it a second time.
* A path with a staged removal counts as tracked, so committing it is a deletion.
* `push_rejected` hides the ref on the receiving side (`receive.hideRefs`) instead of using a hook: git hands the
  `-c core.hooksPath=/dev/null` of section 6.2 on to the receiving side of a local push, so the hook would not run.
* Mutation control M7 needs two edits.

Not covered by any case: `git_executable` (the Command Line Tools git cannot be hidden from the search), the typed
HTTP and `serve` surfaces, HTTPS and SSH transport (section 17, item 7).

N31 stays open until the build phase passes. The items of section 17 stay open after that.
