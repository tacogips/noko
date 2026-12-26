# Noko sandbox run

Design for slice `noko-sandbox` (audit item N13), base commit `a7b0d28`. Rust reference: `3c7ee38`, read with `git show`.

Status: written, not yet built or run. `odin check` passes for the new packages and their tests. Every test, model trace, replay, real run and mutant is still NOT RUN, so no behaviour below is verified. The open items of section 13 stay open.

## 1. Outcome

`noko sandbox run [options] -- CMD [ARG...]` runs one command on macOS under a Seatbelt profile that denies by default. The command reads system files, its working directory and the paths it was given. It writes only to a private temporary home and to `--write-path` grants. It has no network unless `--allow-network` is set. If the sandbox cannot be set up, the command does not run.

The package `odin/sandbox` offers the same confinement to other callers, such as the plugin launcher.

### User journeys

- **Untrusted script.** `noko sandbox run --write-path "$PWD/out" -- /bin/sh build.sh` runs in a checkout. Files outside `out` stay unchanged and no connection leaves the machine.
- **Network on request.** `noko sandbox run --allow-network -- /usr/bin/curl https://example.com` works. Without the option, curl fails.
- **Runaway command.** After the time limit the command and its background children are stopped, and Noko exits 125.
- **Mistake.** `--read-path "$HOME"` is refused with 125, because `$HOME` holds Noko's credentials. Nothing was started.
- **Plugin.** The plugin launcher grants the plugin root for reading and the project for writing, passes its own `NOKO_PLUGIN_*` values and an input file, and gets the exit code back.

## 2. The gap, checked in the code

| Claim | Evidence |
| --- | --- |
| Only `sandbox container` has a route | `odin/cmd/noko/main.odin:711`; `sandbox run` reaches `aicli.process_main` at line 720 |
| The word is already reserved | `odin/cmd/noko/service_serve.odin:29` contains `"sandbox"`: no change there |
| No code uses Seatbelt | The only uses of `sandbox-exec` are presence checks in `odin/localconfig/localconfig.odin:248` and `odin/doctorstorage/local/report.odin:31` |
| Plugins run unconfined | `odin/pluginexec/local/launch_darwin.odin:4`, "no kernel sandbox profile is claimed" |
| There is no plugin API socket | No Odin source names `plugin-api.sock` |
| `docs/migration/capabilities.tsv:156` calls `sandbox run` ported | That row describes the Rust program, not Odin |

Rust evidence: `crates/services/noko-sandbox/src/{seatbelt,policy}.rs`, `policy/paths.rs`, `src/commands/sandbox/run.rs`, `crates/foundation/noko-procrun/src/{runner_unix,proctree}.rs`, `tests/integration/cli_sandbox_run.rs`.

## 3. Command contract

### Options

The words before `--` are scanned as in Rust: `--name value` or `--name=value`.

| Option | Rule |
| --- | --- |
| `--backend auto\|seatbelt\|bubblewrap\|container` | Default `auto`, which is Seatbelt. The last two parse, then are refused with 125 |
| `--working-dir PATH` | Default: the current directory. May be relative or a link; it is resolved |
| `--read-path`, `--write-path`, `--credential-path PATH` | Repeatable, absolute, existing, without links (section 5) |
| `--env NAME` | Repeatable. Copies one variable. An unset variable is skipped. `NAME=VALUE` is a usage error |
| `--allow-network` | Takes no value |
| `--timeout-ms N` | Decimal `u64` above 0, default 120000 |
| `--container-image IMAGE` | Parses, then is refused with 125 |
| `--options TEXT` | Only an empty JSON object is accepted |
| `--help`, `-h` | Before `--`: prints the usage on stdout, exit 0, no effect |

- A value given as the next word must exist and must not start with `-`. An attached value must not be empty.
- Repeating an option other than the four repeatable ones is a usage error.
- `--allow-network=x` and `--help=x` are unknown options, as in Rust.
- Everything after the first `--` belongs to the command, unread.

Usage errors print the message and then `usage: noko <command> [options] (run `noko --help` for commands)` on stderr, exit 2. Messages:

| Problem | Message |
| --- | --- |
| Word that is not an option, or another short option | `sandbox run requires -- before the executable` |
| Unknown option | `unknown sandbox option: --NAME` |
| Repeated option | `duplicate option` |
| `--name=` | `empty option value` |
| No next word | `missing value` |
| Next word starts with `-` | `value begins with a dash: WORD` |
| Bad backend | `invalid sandbox backend` |
| `--env A=B` | `--env requires a variable name` |
| Bad time limit | `invalid timeout` |
| No command | `sandbox run requires an executable after --` |

The usage text is the Rust `USAGE` constant, byte for byte, plus a newline.

### Output and exit codes

The command's stdout and stderr are passed on as they arrive. Its standard input is empty.

| Case | Exit | stderr |
| --- | --- | --- |
| The command ended | its code, or 128 + signal | only its own output |
| Refused before start | 125 | `sandbox error: sandbox policy blocked: REASON`, then `: PATH` when one path is the cause |
| Time limit | 125 | `sandbox error: the command passed its N ms limit` |
| Backend did not start | 125 | `sandbox error: could not launch the Seatbelt backend` |
| Processes could not be confirmed gone | 125 | `sandbox error: the command could not be stopped completely; FOLDER was kept` |
| SIGINT, SIGTERM or SIGHUP | 1 | `sandbox error: cancelled` |
| HOME unset or empty | 2 | `HOME is not set` |

Two warnings leave the exit code unchanged: `sandbox warning: some output was lost` and `sandbox warning: FOLDER could not be removed`.

`Refusal.path` is set only for a path that passed the text rule of section 5, so a printed path holds no control characters. This includes the program in a `Changed` refusal: its spelling can fail the rule although its resolved path passes. `Bad_Path` comes without a path.

### Differences from Rust

| Difference | Reason |
| --- | --- |
| Backend, image and options are refused before any file is touched | Rust created folders first |
| A refusal names the path | The Rust text did not say which grant was wrong |
| Time limit and cancel have their own text | Rust printed `confined subprocess failed` for both |
| SIGHUP also cancels, unless Noko was started with SIGHUP ignored | A closed terminal would otherwise leave the command running; `nohup` keeps its meaning |
| `PATH` search takes absolute entries and executable files only | A relative entry would run a file from the current directory |
| `credentials` and `google-client.json` in the app root are reserved | These Odin stores did not exist in Rust |
| Grants must exist and be readable by the user | Rust failed later for a missing grant. A file the user cannot read cannot be pinned |
| After a normal end, output is delivered in full to a slow reader | Rust dropped what was not delivered within 500 ms |
| `HOME` must be canonical and `~/.noko` private (0700) | The rule of `odin/approot`, shared by all commands |
| `--options` is at most 4096 bytes and is checked for `{}` directly | No other value is accepted, so no JSON parser is needed |
| Folders left by a failed removal are reported | Rust was silent |
| No `--skill` | The Odin CLI has no skill texts |

Unchanged on purpose: empty standard input, no `PATH` in the child unless `--env PATH`, ignored write errors on stdout, no limit on output size, and a private home that is removed at the end.

## 4. Packages

| Package | Content | May import |
| --- | --- | --- |
| `odin/sandbox` (`sandbox`) | Policy, profile, admission, private folder, process | `core:` only |
| `odin/sandbox/cli` (`sandbox_cli`) | Options, environment, PATH search, messages, signals | `odin/sandbox`, `odin/approot`, `core:` |
| `odin/cmd/noko` | One route | `odin/sandbox/cli` |

The split keeps `approot`, HOME, argv and signal handlers out of the library that plugins import. `odin/containercli` stays the owner of `sandbox container`.

### Public API of `odin/sandbox`

```odin
Env_Entry :: struct { name, value: string }

Host :: struct {
	app_root:   string, // HOME/.noko/nokoapp, existing and private
	owner_home: string,
}

// Borrowed by prepare and by every Refusal made from it.
Request :: struct {
	program:     string,      // absolute; links are resolved
	args:        []string,    // without the program
	working_dir: string,      // readable, not writable
	reads, writes, credentials: []string,
	env:         []Env_Entry, // asked for by a user: names are checked
	host_env:    []Env_Entry, // set by Noko itself: may use NOKO_ names
	network:     bool,
	timeout_ms:  u64,         // 0 is refused
}

Reason :: enum u8 {
	None, Out_Of_Memory, Bad_Path, Unavailable, Wrong_Type, Reserved, Reserved_Unresolved,
	Credential_Writable, Program_Unavailable, Program_Outside, Program_Writable,
	Bad_Environment, Bad_Argument, Bad_Timeout, Backend_Missing, Backend_Untrusted,
	App_Root_Unsafe, State_Failed, Changed,
}
Refusal :: struct { reason: Reason, path: string } // path borrows Request or is ""
reason_text :: proc "contextless" (r: Reason) -> string

Cancel :: struct { flag: u32 } // atomic
cancel :: proc "contextless" (c: ^Cancel) // safe in a signal handler

Streams :: struct { input, output, errors: i32 } // input < 0 means /dev/null

Outcome :: enum u8 { Not_Run, Exited, Timed_Out, Cancelled, Launch_Failed, Not_Stopped }
Result :: struct {
	outcome:     Outcome,
	refusal:     Refusal, // Changed, found just before the start
	code:        int,     // Exited: 0..255, or 128 + signal
	signal:      int,     // 0 unless a signal ended it
	output_lost: bool,
}

// Darwin only.
Plan :: struct { /* private fields; must not be copied or moved */ }
prepare :: proc(plan: ^Plan, request: ^Request, host: Host, allocator := context.allocator) -> Refusal
run :: proc(plan: ^Plan, streams: Streams, cancel: ^Cancel) -> Result
state_path :: proc(plan: ^Plan) -> string // borrows plan
destroy :: proc(plan: ^Plan) -> (removed: bool)

// Pure; used by prepare and by tests.
Grants :: struct { reads, credentials, writes, reserved: []string, egress: bool }
render :: proc(g: Grants, allocator: mem.Allocator) -> (profile: string, reason: Reason)
clean_path :: proc(path: string, buf: []u8) -> (clean: string, ok: bool)
inside :: proc "contextless" (path, root: string) -> bool // equal or below, by component
user_env_name, host_env_name :: proc "contextless" (name: string) -> bool
Machine, Phase, Cause, Group, Facts, Act, step // section 7
```

`cli` exports `USAGE`, `Options`, `parse` and `process_main :: proc(args: []string) -> int`, where `args` are the words after `sandbox run`.

`Result` zero is `Not_Run`, never success. `run` works once per plan; a second call returns `Not_Run`.

### Ownership

- `Plan` owns one `mem.Dynamic_Arena` whose block and array allocators are the caller's, the pinned working directory descriptor and the private folder. `prepare` zeroes it first. After a refusal the plan is already released and `destroy` is still safe.
- Everything stored in a plan is copied into its arena. Only `Refusal.path` borrows the request; for `Changed`, found by `run`, it borrows the plan.
- The arena is addressed by pointer, so a plan is never copied: comment it on the type.
- `run` owns the child and four pipe ends. It returns with the child reaped, or with `Not_Stopped`.
- `destroy` closes the descriptor, removes the private folder and frees the arena. After `Not_Stopped` it keeps the folder and returns false.
- The caller of `run` must ignore SIGPIPE, because `run` writes to the caller's descriptors and does not change signal handling. State this on `run`. `sandbox_cli` does it in step 12.
- The caller must also not ignore SIGCHLD, and nothing else in the process may reap the child. An ignored SIGCHLD survives `exec`; the kernel then discards the child's status, `waitid` fails with `ECHILD` and every run ends as `Not_Stopped`. State this on `run` too. `sandbox_cli` sets SIGCHLD to its default.
- No threads. `cancel` is the only state shared with a signal handler and is always accessed atomically.

## 5. Admission

### Path text

`clean_path` accepts valid UTF-8 up to 1023 bytes that starts with `/`, has no byte below 32 or equal to 127 and no `..` component. It drops empty and `.` components. `/` itself is refused. A first component `var`, `tmp` or `etc` gets the prefix `/private`.

### Opening a grant

1. `lstat` must show a directory or a regular file, otherwise `Wrong_Type`. A missing path is `Unavailable`.
2. Open with `O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY` (`0x20000000`; no `O_NOFOLLOW` beside it, the kernel refuses the pair). Use `posix.open` with a transmuted flag set. This refuses links in every component.
3. `fstat` must match the `lstat` device, inode and type, otherwise `Changed`.
4. `F_GETPATH` gives the physical path with the case that is on disk. It goes through `clean_path` again.
5. Keep the physical path, the caller's spelling, device, inode and type, and close the descriptor. Only the working directory stays open.

Step 1 comes first so that no device or FIFO is opened.

### Reserved places

`control.sock`, `operator`, `api-auth`, `credentials`, `google-client.json` and `plugin/plugin-api.sock` below `app_root`, and `.noko/web-auth` below `owner_home`.

For each: walk its components with `lstat`. A missing one ends the walk without an identity. A link must resolve with `realpath`, otherwise `Reserved_Unresolved`. Keep the plain path, the resolved path if different, and the identity if it exists. The resolved path of an existing directory is its `F_GETPATH` spelling, because the profile matches the name on disk.

### Order and conflicts

`prepare` checks in this order. Everything before step 7 changes nothing on disk.

1. `timeout_ms > 0`; no NUL in arguments; environment names and values.
2. The backend `/usr/bin/sandbox-exec`: regular, owned by root, executable, not writable by group or others.
3. `app_root` and `owner_home` open as directories; `app_root` belongs to this user and is not writable by group or others.
4. Reserved places, working directory, reads, writes, credentials.
5. A grant or working directory that overlaps a reserved place is `Reserved`. Overlap means one is `inside` the other in either direction, or equal device and inode.
6. A credential that overlaps a write grant is `Credential_Writable`. Then the program: `realpath`, regular, executable by `access(X_OK)`, not inside a write grant, inside a system read folder, a read grant or the working directory, and not inside a reserved place.
7. Create the private folder: `mkdirat` of `sandbox-run-` plus 16 random hexadecimal digits, mode 0700, up to 4 tries on `EEXIST`; open it, `fchmod` 0700, then `home` and `tmp` in the same way.
8. Render the profile and build argv and environment.

The private folder cannot overlap a grant: any existing grant that contains it also contains `app_root`, which is refused in step 5.

`run` repeats the identity check with `lstat` for each grant, the program and the backend, and returns `Changed` on a difference. A change between that check and the kernel's use of the path remains possible for a process of the same user; the comment in the code says so.

### Environment

The child gets, in this order with later values replacing earlier ones: `env`, `host_env`, then `HOME`, `TMPDIR`, `TMP`, `TEMP` in the private folder. Nothing is inherited.

- `user_env_name`: `[A-Za-z_][A-Za-z0-9_]*`, none of `HOME TMPDIR TMP TEMP NOKO_SOCKET_PATH NOKO_API_URL NOKO_BIN_PATH NOKO_STATE_DIR NOKO_WORKFLOW_WORKING_DIR NOKO_ARTIFACT_DIR RIELA_ADDON_STATE_DIR VEMNA_ADDON_STATE_DIR`, and no prefix `LD_ DYLD_ NOKO_PLUGIN_ NOKO_SANDBOX_ NOKO_CONTAINER_ NOKO_DEFAULT_CONTAINER_ RIELA_SANDBOX_ RIELA_CONTAINER_`.
- `host_env_name`: the same characters, not `HOME TMPDIR TMP TEMP`, no prefix `LD_` or `DYLD_`.

## 6. The profile

The last matching rule wins, so the order below matters. Within a group, paths are sorted bytewise and unique.

1. The fixed head.
2. `file-read-data` with `literal` for every ancestor of every read, credential and write path.
3. `file-read*` for reads, credentials and the seven system folders.
4. Per write path: `file-read*`, `file-write*`, then `deny process-exec`. The private folder is a write path and covers its `home` and `tmp`.
5. The seven system files, and writing to `/dev/null`.
6. `deny file-write*` for each credential.
7. With egress, four network rules.
8. For each reserved path: `deny file*` and `deny network-outbound`.

`render` fails with `Bad_Path` for a path that is not absolute or holds a control byte. It escapes `\` and `"`.

Golden text for reads `/r`, credentials `/c/k`, writes `/w` and `/s/x`, reserved `/a/op`, no egress:

```
(version 1)
(deny default)
(allow process-fork)
(allow process-exec)
(allow signal (target same-sandbox))
(allow sysctl-read)
(allow file-read-metadata)
(allow file-read-data (literal "/"))
(allow file-read-data (literal "/System"))
(allow file-read-data (literal "/c"))
(allow file-read-data (literal "/private"))
(allow file-read-data (literal "/private/var"))
(allow file-read-data (literal "/private/var/db"))
(allow file-read-data (literal "/s"))
(allow file-read-data (literal "/usr"))
(allow file-read* (subpath "/System/Library"))
(allow file-read* (subpath "/bin"))
(allow file-read* (subpath "/c/k"))
(allow file-read* (subpath "/private/var/db/timezone"))
(allow file-read* (subpath "/r"))
(allow file-read* (subpath "/sbin"))
(allow file-read* (subpath "/usr/bin"))
(allow file-read* (subpath "/usr/lib"))
(allow file-read* (subpath "/usr/share"))
(allow file-read* (subpath "/s/x"))
(allow file-write* (subpath "/s/x"))
(deny process-exec (subpath "/s/x"))
(allow file-read* (subpath "/w"))
(allow file-write* (subpath "/w"))
(deny process-exec (subpath "/w"))
(allow file-read* (literal "/dev/null"))
(allow file-read* (literal "/private/etc/hosts"))
(allow file-read* (literal "/private/etc/protocols"))
(allow file-read* (literal "/private/etc/services"))
(allow file-read* (literal "/private/etc/ssl/cert.pem"))
(allow file-read* (literal "/private/etc/ssl/openssl.cnf"))
(allow file-read* (literal "/private/var/run/resolv.conf"))
(allow file-write-data (literal "/dev/null"))
(deny file-write* (subpath "/c/k"))
(deny file* (subpath "/a/op"))
(deny network-outbound (local unix-socket (subpath "/a/op")))
```

Egress inserts these lines before the first reserved rule:

```
(allow network-outbound (remote ip))
(allow mach-lookup (global-name "com.apple.trustd.agent"))
(allow mach-lookup (global-name "com.apple.SystemConfiguration.configd"))
(allow network-outbound (local unix-socket (literal "/private/var/run/mDNSResponder")))
```

## 7. Running and stopping

### Start

`posix_spawn` of `/usr/bin/sandbox-exec -p PROFILE PROGRAM ARGS...` with:

- file actions: input or `/dev/null` on 0, the two pipe writers on 1 and 2, then `addfchdir_np` on the pinned working directory;
- flags `SETPGROUP` (group 0, so the child leads its own group), `SETSIGDEF`, `SETSIGMASK` and `CLOEXEC_DEFAULT`; the signal sets as in `odin/providertransport/launch_image_darwin.odin:383`.

`CLOEXEC_DEFAULT` closes every other descriptor. Create the pipes, set `FD_CLOEXEC` on all four ends, and lift every pipe end or input whose number is below 3 with `F_DUPFD_CLOEXEC` first, because a `dup2` onto itself or onto a source would break the actions.

If the profile cannot be applied, `sandbox-exec` prints its own message and exits without starting the command. That exit code is passed on, as in Rust. This also happens when Noko itself runs in a sandbox.

### Passing output on

One loop, no threads. Each stream has a 64 KiB buffer. Poll the reader while the buffer is empty, and the caller's descriptor for `OUT` while it is not.

- The caller's descriptor stays blocking, because changing it would change the user's terminal. Write at most 512 bytes (`PIPE_BUF`) after a successful poll, which cannot block. A regular file gets the whole buffer without a poll.
- On the caller's descriptor any of `OUT`, `HUP`, `ERR` or `NVAL` counts as ready and leads to `write`. `HUP` must be in this set: when the reader of a pipe is gone, macOS reports `HUP` without `OUT` (`poll(2)`: the two are mutually exclusive), and only the `EPIPE` from `write` marks the sink dead. `NVAL` and `ERR` are in it because some devices cannot be polled; a real error then shows in `write`.
- On the child's pipes any of `IN`, `HUP`, `ERR` or `NVAL` counts as ready and leads to `read`. `HUP` alone is not the end, because data may remain. Only a `read` of 0 bytes, or an error other than `EINTR` and `EAGAIN`, ends the reader.
- `EINTR` and `EAGAIN` retry through the next poll. Any other write error marks that sink dead: later output is read and dropped, so the command does not block. This is the Rust behaviour. A write error other than `EPIPE`, and a read error of a command stream, also set `output_lost`, whether or not the drain completes.
- The poll waits at most 50 ms. With no open pipe, wait 2 ms and double up to 50 ms. In Killing and Confirming, wait 2 ms.

### State machine

`step(m: Machine, f: Facts) -> (Machine, Act)` is pure. The loop collects the facts, calls it once per turn and performs the act.

```odin
Phase :: enum u8 { Running, Stopping, Killing, Confirming, Draining, Done, Lost }
Cause :: enum u8 { None, Exited, Timeout, Cancelled }
Act   :: enum u8 { Wait, Term_Group, Kill_Group, Reap }
Group :: enum u8 { Live, Ending, Gone } // zero is Live, the careful answer
Machine :: struct { phase: Phase, cause: Cause }
Facts :: struct {
	group: Group,
	exited, cancel, deadline, grace_over, kill_over, drained, drain_over: bool,
}
```

| Phase | First true condition | Next phase, cause | Act |
| --- | --- | --- | --- |
| Running | `exited` | Killing, Exited | Kill_Group |
| Running | `cancel` | Stopping, Cancelled | Term_Group |
| Running | `deadline` | Stopping, Timeout | Term_Group |
| Stopping | `exited && group != Live`, or `grace_over` | Killing | Kill_Group |
| Killing | `exited && group != Live` | Confirming | Reap |
| Killing | `kill_over` | Lost | Wait |
| Killing | otherwise | Killing | Kill_Group |
| Confirming | `group == Gone` | Draining | Wait |
| Confirming | `kill_over` | Lost | Wait |
| Draining | `drained` or `drain_over` | Done | Wait |
| any other case | | unchanged | Wait |

How the loop finds the facts:

- `exited`: `waitid(.P_PID, pid, &info, {.EXITED, .NOHANG, .NOWAIT})` returned 0 and `si_pid == pid`. Zero `info` first. `NOWAIT` leaves the child unreaped. If `waitid` or `waitpid` fails with anything but `EINTR`, someone else has the status: signal nothing and return `Not_Stopped`.
- `group`: from `kill(-pid, .NONE)`, by the pure `group_state(ok: bool, errno: posix.Errno) -> Group` in `run_darwin.odin`. `EPERM` is `Ending`, `ESRCH` is `Gone`, success and every other error are `Live`. Read `errno` directly after the failed call.
- `deadline`: elapsed whole milliseconds since the spawn, as `u64`, at least `timeout_ms`. There is no addition, so no overflow.
- `grace_over`: 200 ms in Stopping. `kill_over`: 2 s since Killing began; Confirming shares this limit.
- `drained`: both readers are at their end and both buffers are empty.
- `drain_over`: for `Timeout` and `Cancelled`, 500 ms in Draining. For `Exited`, `cancel` or `deadline`. Whatever the cause, set `output_lost` if Done is reached without `drained`.
- After `Exited`, a reader that is open but silent for 500 ms is closed and counts as ended. A process that left the group can hold it open forever.

`Reap` is a blocking `waitpid` with `EINTR` retry. It cannot wait long, because the child has already ended.

### Why the reap comes before the last check

Only `ESRCH` proves that the group is gone. `EPERM` does not: macOS also returns it while members are still exiting, or when a member may not be signalled (`proctree.rs`, `wait_for_absence` and its two Darwin tests).

But `ESRCH` cannot be awaited before the reap. The ended leader is itself a member until `waitpid`, so its group still exists and macOS answers `EPERM` (`tests/worker_placement/check.py:250` handles the same case). A machine that treats `EPERM` as alive and reaps only on `ESRCH` would end every run, even `exit 0`, as `Not_Stopped` after 2 s. Rust has the same order as this design: `runner_unix.rs` first awaits `child.wait()`, which reaps, then `proctree::barrier` waits for `ESRCH`.

So:

1. Killing signals until the leader has ended and no member accepts a signal. The unreaped leader keeps the number reserved, so no stranger is hit.
2. The reap releases the leader. The exit status is stored now.
3. Confirming only probes, with signal 0, which delivers nothing. `ESRCH` leads to Draining. A lasting `EPERM` or success leads to Lost, `Not_Stopped`. If the number was reused in between, the worst result is a false `Not_Stopped`.

### Invariants

- **I1.** No grant that the caller names gives access to a reserved place.
- **I2.** A path the command can write is never one it can execute directly. An interpreter can still read a script there, as in Rust.
- **I3.** A credential is readable and never writable.
- **I4.** A setup failure never starts the command, and there is no unconfined fallback.
- **I5.** The group gets no signal after the child was reaped, so a reused process number is never hit. The probe with signal 0 in Confirming is not a signal.
- **I6.** `Exited`, `Timed_Out` and `Cancelled` are reported only after `ESRCH` confirmed that the group is gone.
- **I7.** The cause is set once and never changes.
- **I8.** The private folder is removed on every path except `Not_Stopped`, without following links.

### Limits of the confinement

State these in the package comment. File names, sizes and dates of the whole disk stay visible (`file-read-metadata`), except below reserved places. A command that calls `setsid` leaves the group: it is not stopped, but it stays confined. A hard link made before the run gives a second name to a file. Seatbelt on macOS is a deprecated but present interface.

## 8. Removing the private folder

The command controls the content, so removal is written for hostile trees.

- Work with descriptors, `fstatat(NOFOLLOW)`, `openat(DIRECTORY|NOFOLLOW)` and `unlinkat`. Never build a path.
- If a directory cannot be opened, `fchmodat(NOFOLLOW)` to 0700 and try once more. Do the same for a directory whose entries cannot be removed.
- Recursion stops at depth 32. A deeper directory is renamed into the top of the private folder under a new number and handled in the next pass. This bounds stack, descriptors and path length.
- Scan again with `rewinddir` until a scan finds nothing, because removal during a scan can skip entries.
- Stop when a pass removes and moves nothing, after 4096 passes, or after 2^26 entries (a process outside the group can keep creating files). Then return false and leave the rest.

Files that the command marked immutable stay and cause the warning. Folders of a killed Noko process also stay; see section 13.

## 9. Files

| File | Change |
| --- | --- |
| `odin/sandbox/policy.odin` | Types, `clean_path`, `inside`, environment names, `reason_text`, `Cancel` |
| `odin/sandbox/profile.odin` | `render` |
| `odin/sandbox/machine.odin` | `step` |
| `odin/sandbox/admit_darwin.odin` | `Plan`, `prepare`, `destroy`, identity checks |
| `odin/sandbox/state_darwin.odin` | Create and remove the private folder |
| `odin/sandbox/run_darwin.odin` | Foreign spawn declarations, `run`, relay |
| `odin/sandbox/machine.qnt` | The model |
| `odin/sandbox/replay/main.odin` | Replay of the model's traces through `step` |
| `odin/sandbox/sandbox_test.odin`, `sandbox_darwin_test.odin` | Tests, with `#+test` |
| `odin/sandbox/cli/parse.odin`, `run_darwin.odin`, `run_other.odin`, `cli_test.odin` | The command. `run_other` parses, prints help, and otherwise refuses with `Seatbelt requires macOS` |
| `odin/cmd/noko/main.odin` | One import and one route |
| `tests/sandbox_run/check.py`, `mutants.py`, `driver/main.odin` | The checks of section 11 |
| `mise.toml` | The new task, and its name in `[tasks.test]` |
| `ODIN-PACKAGES.md` | One paragraph |

Not changed: `pluginexec` (slice plugins), `operator` (slice help; root help does not list `sandbox`), `containercli`.

## 10. Model and proof

**Quint: needed.** The order of end, limit, cancel, kill and reap decides whether Noko signals a stranger's process or reports a result while children still run.

`machine.qnt` holds the machine and a small world:

- `phase`, `cause`: as in section 7, lower case strings.
- `leader`: `"running"`, `"ended"` or `"reaped"`. `members`: other live processes. `ending`: other processes that are exiting and accept no signal. `members + ending <= 2`.
- Flags `cancel`, `deadline`, `graceOver`, `killOver`, `drained`, `drainOver`.
- `strayed: bool`, a signal was sent after the reap. `reaps: int`. `recaused: bool`, a set cause changed.
- `lastAction = { name, act }`, where `act` is `""` except for `turn`.

World actions, each a single event: `leaderEnds`, `memberEnds` (one from `members` to `ending`), `memberLeaves` (`ending` minus one), `fork` (only while some process lives and `members + ending < 2`), `cancels`, `passesDeadline`, `passesGrace` (only in stopping), `passesKill` (only in killing and confirming), `drains` and `passesDrain` (only in draining). `turn` applies the table to the current facts and then its effect: `term_group` may end the leader and any members; `kill_group` ends the leader and leaves 0 or 1 live member, the one that was being forked; members ended by a signal move to `ending`; `reap` makes the leader `"reaped"`.

`group` is `"live"` if `leader == "running" or members > 0`, else `"ending"` if `leader == "ended" or ending > 0`, else `"gone"`. `exited` is `leader != "running"`.

`safe` is the conjunction of:

- `noStraySignal`: `not(strayed)`;
- `reapedOnce`: `reaps <= 1`, and `phase` in confirming, draining or done implies `reaps == 1`;
- `reapedLast`: `leader == "reaped"` implies `members == 0`;
- `cleanResult`: `phase` in draining or done implies `members == 0`, `ending == 0` and `leader == "reaped"`;
- `oneCause`: `not(recaused)`, and `phase != "running"` implies `cause != "none"`;
- `lostOnlyLate`: `phase == "lost"` implies `killOver`.

Witness runs, each ending with `assert(safe)`: `exit_run`, `background_run` (leader ends, one member lives, the first kill ends it), `timeout_polite_run` (all end on TERM), `timeout_forced_run`, `cancel_run`, `late_fork_run` (a member survives the first kill), `exiting_member_run` (a member is still in `ending` for one turn after the reap, then leaves), `lost_run` (a member survives every kill), `lost_exiting_run` (a member stays in `ending` until `killOver`), `drain_limit_run`.

The replay reads the ITF traces as `odin/connectors/google/replay/main.odin` does. For each `turn` it builds `Facts` from the state before it, calls `sandbox.step`, and compares phase, cause and act. For other actions it checks that phase and cause did not change.

**Lean: not needed.** There is no arithmetic beyond one comparison, and `inside` is a short loop that is tested by table. This is a decision, not a gap.

## 11. Checks

### Package tests

`odin/sandbox`, 15 tests:

| Test | Expectation |
| --- | --- |
| `paths_are_cleaned` | `/a//b/./c/` is `/a/b/c`; `/tmp/x` is `/private/tmp/x`; `/tmpx` stays; refused: empty, `a`, `/`, `/./`, `/a/../b`, a newline, byte 127, invalid UTF-8, 1024 bytes; 1023 bytes pass |
| `inside_compares_components` | `/a/b` is inside `/a` and `/a/b`; `/a/bc` is not inside `/a/b` |
| `user_names_follow_the_rule` | Each name and prefix of section 5, the empty name, `BAD=KEY` and `3X` are refused; `PATH`, `_x`, `LDX` and `NOKO_X` pass |
| `host_names_keep_the_private_folders` | `NOKO_PLUGIN_ROOT` passes; `HOME` and `DYLD_X` do not |
| `profile_matches_the_golden_text` | Both texts of section 6, written out in the test |
| `profile_escapes_paths` | `/q"b\s` becomes `"/q\"b\\s"`; a relative path and a newline are `Bad_Path` |
| `machine_follows_the_table` | One row per line of the table, plus `exited` together with `cancel`, and Confirming with `Ending` and with `Live`: unchanged, act Wait |
| `only_esrch_proves_absence` | `group_state`: success, `EINVAL` and `EINTR` are `Live`, `EPERM` is `Ending`, `ESRCH` is `Gone` |
| `grants_are_admitted_by_kind` | A file and a folder pass; a missing path, a FIFO, a link and a path through a link are refused with their reasons; a grant typed in another case gets the name on disk if the volume ignores case |
| `reserved_places_are_refused` | Each place, its parent and a child, in each grant list; a link in place of `operator`: its target is refused; a dangling link is `Reserved_Unresolved` |
| `credentials_cannot_be_writable` | Same path, parent, child, and a hard link |
| `programs_must_be_readable_and_not_writable` | `/usr/bin/true` passes; a script in a read grant passes; the same in a write grant nested in the read grant is `Program_Writable`; elsewhere `Program_Outside`; mode 0600 `Program_Unavailable` |
| `a_replaced_grant_is_refused` | Rename another folder over a read grant after `prepare`: `run` returns `Changed` and `Not_Run` |
| `private_folders_are_removed` | A tree 100 levels deep, a folder of mode 000 and a link to a file outside: all gone, the outside file unchanged |
| `failed_allocations_leave_nothing` | `prepare` with an allocator that fails at the 1st, 2nd, ... call until it succeeds: each failure is `Out_Of_Memory`, no `sandbox-run-*` remains and the tracking allocator is empty |

`odin/sandbox/cli`, 5 tests: `help_wins_before_the_separator`, `options_fill_the_request`, `usage_errors_name_the_problem` (every message of section 3), `options_accept_only_an_empty_object` (`{}`, ` { } `; refused `[]`, `{"a":1}`, `{`, 4097 bytes), `words_after_the_separator_are_untouched` (`-- /bin/x --help -- --env`).

### Real runs

`check.py run PROGRAM DIR [prefix words]` runs each case against the driver and against `noko sandbox run`. Each case has its own HOME below `DIR`; the real `~/.noko` is never used. First it runs `/usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true`. If that fails, the whole check fails and says that it cannot run inside another sandbox.

| Case | Expectation |
| --- | --- |
| `writes_need_a_grant` | `echo test > "$1"` succeeds below `--write-path`; below `--read-path`, `--credential-path` and the working directory it fails, no file appears, stderr has `Operation not permitted`, the code is not 2 or 125 |
| `reads_need_a_grant` | `/bin/cat` prints a granted file; for a file beside it the code is not 0 and stdout is empty |
| `exec_from_writable` | `/bin/sh -c 'exec "$1"'` runs a script from a read grant (`ran`) and not from a write grant, where `/bin/cat` still reads it |
| `network` | `nc -z -w 2 127.0.0.1 PORT` to a listener owned by the check: fails without a connection, succeeds with `--allow-network` |
| `environment` | `--env` copies one variable; another is unset; `HOME` and `TMPDIR` are below `HOME/.noko/nokoapp/sandbox-run-` |
| `environment_names` | `--env LD_PRELOAD` and `--env NOKO_SANDBOX_X`, both set, give 125 |
| `reserved_refused` | `--read-path $HOME`, `--working-dir $HOME` and `--read-path` of the app root's `credentials` give 125 and name the path |
| `credential_overlap` | A credential inside a write grant gives 125 |
| `exit_codes` | `exit 17` is 17; `kill -TERM $$` is 143 |
| `time_limit` | `--timeout-ms 5000` with `printf started; exec /bin/sleep 30`: stdout `started`, code 125, the text of section 3, under 25 s. 5 s, not 1 s, so a loaded machine still sees `started` |
| `background_child` | `/bin/sleep 300 & echo $!; exit 0`: code 0 and that process is gone when Noko returns |
| `cancelled` | SIGINT after `started` appears: code 1, `sandbox error: cancelled`, the command is gone |
| `slow_reader` | 300,000 bytes, read only after 1.5 s: all arrive, code 0 |
| `closed_reader` | The check closes the read end of stdout at once. With `--timeout-ms 20000`, 1,000,000 bytes, then `exit 7`: code 7, not 125. Once more with stderr |
| `unwritable_output` | stdout is a file opened read only: code 7, exactly `sandbox warning: some output was lost` on stderr |
| `inherited_signals` | Noko is started with SIGCHLD and SIGHUP ignored; the command prints its process number, sleeps 1 s and exits 7; the check sends SIGHUP to Noko after that line: code 7, stderr empty |
| `empty_input` | `/bin/cat` with data on Noko's stdin prints nothing |
| `folder_removed` | The command makes 100 nested folders and one of mode 000 in `TMPDIR`: no `sandbox-run-*` remains, stderr is empty |
| `refused_backends` | `bubblewrap`, `container` and `--container-image x` give 125, stdout is empty and `~/.noko` was not created |
| `usage` | `--help` is the exact text, code 0; `--env A=b` is code 2 |
| `plugin_caller` (driver only) | Below |

The expected values are written by hand from this document and the Rust tests. The check never reads the Odin constants.

`tests/sandbox_run/driver/main.odin` passes its arguments to `sandbox_cli.process_main`. With the first word `plugin` it uses the library as the plugin launcher would: a program in a plugin folder that is a read grant, the project as working directory and write grant, `host_env` with `NOKO_PLUGIN_ROOT`, and an input file. The case expects the program's output, the input, the variable, a file written in the project and no file written in the plugin folder.

### Mutation controls

`SANDBOX_MUTANT` is a `#config` string in `policy.odin`, empty in every shipped build.

| Mutant | Seeded defect | Must fail, alone |
| --- | --- | --- |
| `exec_writable` | `render` leaves out `deny process-exec` | `exec_from_writable` |
| `network_open` | `render` always adds egress | `network` |
| `reserved_open` | Overlap with reserved places is not checked | `reserved_refused` |
| `env_unfiltered` | `user_env_name` accepts all | `environment_names` |
| `leader_only` | Signals go to the child only, and `group` is `Live` until `exited`, then `Gone` | `background_child` |
| `folder_kept` | `destroy` leaves the folder and returns true | `folder_removed` |
| `sink_hup` | `HUP` on the caller's descriptor is not counted as ready | `closed_reader` |
| `chld_ignored` | `sandbox_cli` leaves SIGCHLD as inherited | `inherited_signals` |
| `hup_taken` | `sandbox_cli` always handles SIGHUP | `inherited_signals` |
| `reap_early` | Killing reaps on `exited` alone | the replay of `late_fork_run` |
| `confirm_early` | Confirming accepts `Ending` as gone | the replay of `exiting_member_run` |

The last two are seen by the replay, not by a real run; other traces that reach the same state may fail with the named one. Two model mutants change `machine.qnt` in the same way and must violate `safe`: the first through `reapedLast`, the second through `cleanResult`. The clean driver runs before and after the mutants.

## 12. The mise task

Add at the end of the list in `[tasks.test]`: `"verify:sandbox-run"`. Place the task after `verify:web-fetch`:

```toml
[tasks."verify:sandbox-run"]
description = "Verify noko sandbox run: package boundaries, Quint stop order with production replay, memory-checked tests, real confined commands through the library and the CLI, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/sandbox_run
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/sandbox --forbid odin/approot --forbid odin/cmd --forbid odin/adapter --forbid odin/pluginexec --forbid vendor
python -B "$deps" odin/sandbox/cli --require odin/sandbox --require odin/approot --forbid odin/cmd --forbid odin/adapter --forbid odin/aicli --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/sandbox/cli
.raven/raven quint check odin/sandbox/machine.qnt
odin build odin/sandbox/replay -vet -o:none -out:"$d/replay"
python -B "$suite/check.py" model "$d/replay" "$d/model"
for row in sandbox:15 sandbox/cli:5; do
  package="${row%:*}"; count="${row#*:}"
  name=$(echo "$package" | tr / -)
  fixture=$(mktemp -d "$d/$name.XXXXXXXX")
  out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/$package" -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$name-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished $count tests"
done
odin build "$suite/driver" -vet -vet-packages:main,sandbox,sandbox_cli -o:none -out:"$d/driver"
python -B "$suite/check.py" run "$d/driver" "$d/run-driver"
python -B "$suite/check.py" run "$check_noko" "$d/run-noko" sandbox run
python -B "$suite/mutants.py" "$d/mutants"
'''
```

If a test is added, change its count here in the same edit.

## 13. Left open

- **Plugin launcher.** `pluginexec` still runs plugins unconfined. The slice that owns it can call `prepare` and `run`: grant its pinned copy and the plugin root for reading, and the project for writing when `--grant-cwd write` is given.
- **Plugin API socket.** Rust could allow one socket. No Odin server listens there yet.
- **Nested write denies** for Git metadata, and the exception that lets a plugin build run from its own folder. No Odin caller needs them.
- **Folders of a killed Noko process** (`sandbox-run-*`). They hold only what the command wrote. The gc slice can remove them.
- **A `web_auth_root` moved by configuration** is not reserved, as in Rust.
- **Linux and containers** (N28).
- **Root help** does not list `sandbox`; the help slice owns it.

## 14. Review findings

| Finding | Result |
| --- | --- |
| P1-1, `HUP` missing for output | Correct. Fixed in section 7, with the `sink_hup` mutant |
| P1-2, `EPERM` taken as proof that the group is gone | Correct. The proposed definition, alive unless `ESRCH`, was not taken as written: with an unreaped leader it never becomes false. Section 7 adds the phase Confirming after the reap instead, which gives the required guarantee |

## 15. Gekko gaps

None. This slice has no window, drawing or native text.

## 16. Implementation steps

1. Read `odin-safety/SKILL.md` and sections 2 to 6 and 10 of its guide. Read `odin/approot/open_darwin.odin`, `odin/providertransport/launch_image_darwin.odin` from line 360 and `odin/connectors/google/replay/main.odin`.
2. Write `policy.odin` with the types of section 4, the text rules of section 5 and `MUTANT :: #config(SANDBOX_MUTANT, "")`. Sort and compare paths as bytes.
3. Write `profile.odin`. Count the bytes in a first pass, allocate once, and write in a second pass, so that one checked allocation holds the text.
4. Write `machine.odin` exactly as the table in section 7, with the `reap_early` mutant in the Killing row and `confirm_early` in the Confirming row.
5. Write the pure tests now, with the golden text copied from section 6 and not from the code.
6. Write `admit_darwin.odin`. `prepare` fills a local result and releases everything through one `release(plan)` on each refusal. Do not use a `defer` that changes the returned refusal.
7. Write `state_darwin.odin`: create first, then removal as in section 8. Close each descriptor on every path; `closedir` closes the one given to `fdopendir`.
8. Write `run_darwin.odin`. Declare the spawn functions as `@(private = "file")`, like `odin/cmd/noko/topic_darwin.odin:18`, plus `posix_spawnattr_setpgroup`, `setsigmask` and `setsigdefault`. Destroy actions and attributes on every path. Close the child's pipe ends in the parent right after the spawn.
9. In the loop use one place that performs an `Act`. Assert that no `Term_Group` or `Kill_Group` is performed once `reaped` is true. The probe with signal 0 goes on in Confirming.
10. Map the end: Done with `Exited`, `Timeout` or `Cancelled` to the matching outcome; Lost to `Not_Stopped`. Read the exit code from the status of `waitpid`.
11. Write `cli/parse.odin` without effects. `Options` borrows argv; its lists are dynamic arrays owned by `Options` with a `destroy`.
12. Write `cli/run_darwin.odin` in this order: parse, help or usage, `--options`, backend and image, HOME, handlers for SIGINT and SIGTERM, for SIGHUP only if it is not ignored already, SIGCHLD at its default and an ignored SIGPIPE, working directory by `realpath`, program, `approot.open_explained(home, .App, true)`, `prepare`, `run`, `destroy`, messages. A refusal of `approot` prints `sandbox error: ` followed by its part and `cause_text`.
13. A command word with a `/` that is not absolute is joined to the working directory. A bare word is searched in `PATH`; if nothing is found the reason is `Program_Unavailable`.
14. Write `cli/run_other.odin` and `cli_test.odin`.
15. In `main.odin` add `import sandboxcli "../../sandbox/cli"`, and directly before the comment `Local container profiles`:

    ```odin
    	// One command in a macOS sandbox: exact `sandbox run`.
    	if len(args) >= 3 && args[1] == "sandbox" && args[2] == "run" {
    		os.exit(sandboxcli.process_main(args[3:]))
    	}
    ```

16. Write `machine.qnt`, the replay, the driver, `check.py` (modes `model` and `run`) and `mutants.py`. Use `tests/google_auth` as the pattern, including the 20 seeded traces and the check that every witness trace exists. Give every subprocess a time limit and kill leftovers in a `finally`.
17. Add the task and its name to `mise.toml`.
18. Add to `ODIN-PACKAGES.md`: "`odin/sandbox` confines one command with macOS Seatbelt. It imports only `core:` and never falls back to an unconfined start; callers pass HOME, the app root and all grants. `odin/sandbox/cli` is `noko sandbox run` (`docs/migration/noko-sandbox.md`, `mise run verify:sandbox-run`)."
19. Run `odin check` for each new package, then the whole type check and the safety checker. Do not build, test or prove anything. `odin/cmd/noko` needs the generated, git-ignored package `vendor/odin-http-client/.raven/tls`, which the checkout preparation makes with `build:http-tls`; without it that package cannot be checked.
20. In `notes/implementation.md` list every test, model, replay and mutant as NOT RUN. Name these as the likely trouble spots: `O_NOFOLLOW_ANY` through `posix.open`, `kill(-pid, .NONE)` giving `EPERM` before the reap and `ESRCH` after it, `poll` on devices and `HUP` on a closed pipe, the failing allocator with `Dynamic_Arena`, and the profile on the current macOS.
