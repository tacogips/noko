# Container steps

A workflow step can run a program in a local container and pass its result on.
Audit item N28. The code, tests, model, replay, checks and the mise task
`verify:container-steps` are written. Only `odin check` and the whole type check
have run: nothing has been built or executed, so N28 stays open until
`verify:container-steps` passes.

Rust reference: commit `3c7ee38`, read with `git show`. The main files are
`crates/services/noko-sandbox/src/container_run.rs`, `container_run/desktop.rs`,
`container_run/command.rs`, `guest.rs`, `crates/core/noko-workflow/src/model/execution.rs`,
`src/composition/native_nodes.rs` and `src/composition/execution/container.rs`.

Base: `9b6f091`. Related designs: `noko-command-steps.md` (called CMD below) and
`noko-data-steps.md` (called DATA). The kind tag is 9, as reserved in DATA section 4.1.

## 1. Current gap

Checked in the base checkout.

| Fact | Where |
| --- | --- |
| The plan has no container kind. The enum ends at `Data = 6` | `odin/flowplan/graph.odin:9-17`, spellings in `odin/flowplan/kinds.odin:30` |
| The runner has no container kind | `odin/flowrun/plan.odin:26-35`, `odin/flowrun/kinds.odin:20` |
| No worker exists for one. Any other kind gets `{}, false` | `odin/runhost/step_host_darwin.odin:27-39` |
| Containers are only registered, looked up and checked with `image inspect` | `odin/containercli/engine_darwin.odin`, header: "Nothing here runs, pulls or starts a container" |
| Selection and endpoint lookup exist, but are package private | `odin/containercli/run_darwin.odin:37,74`, `engine_darwin.odin` `engine_endpoint`, `find_runner` |
| The guard kills only its own process group. A container belongs to the engine, so it survives | `odin/commandrun/guard_darwin.odin` `signal_own_group` |
| Launch rights default to true for every kind but Agent and Command | `odin/runhost/coordinator.odin:1146-1149` |
| Rust has the kind | `3c7ee38:crates/core/noko-workflow/src/model/node.rs:99` |

The coordinator line matters: a new kind that starts a program would get a launch
right without a grant unless this slice adds its own line there.

## 2. User journey

1. The user registers an image once:
   `noko sandbox container register tools --runtime docker --image tools:1`, then
   `noko sandbox container default tools`. This exists today.
2. The plan holds a step:

   ```json
   {"id": "count", "kind": "container", "container": {
     "command": ["wc", "-c"], "output": "stdout"}}
   ```
3. The user runs it and states consent:
   `noko workflow run --store DIR --run-id 7 --containers --authorize-launch plan.json`.
4. Noko checks the engine and the image, starts one container without network or host
   files, writes the earlier result to its stdin and stores its stdout as the result.
5. If noko stops in between, `noko workflow resume --store DIR --run-id 7 --containers
   --authorize-launch` removes what is left and continues. A step with
   `"repeatable": true` runs again; any other step ends as `ambiguous`.
6. Without `--containers` the run is `denied` and nothing is created.

## 3. Scope and route

One route: the Docker client on macOS through a local unix socket. Docker Desktop,
OrbStack and Colima all offer that. The container shares no host path.

| Runtime | Behavior | Reason |
| --- | --- | --- |
| docker | runs | same as Rust `container_run/desktop.rs` |
| podman | `podman_unsupported` | Rust refuses Podman on macOS too |
| apple-container | `apple_unsupported` | Rust needs CLI verification, admitted versions and custody records. Odin has none of them, and `containerregistry/resolve.odin` already answers `Apple_Not_Admitted` |

Noko never pulls or builds an image for a step.

## 4. Plan grammar

`noko-plan-2` only. The node has `kind: "container"` and one member `container`.
`text` and `agentSandbox` on such a node are refused by the existing rules of
`schema_node`. Unknown members are refused.

| Member | Rule | Default |
| --- | --- | --- |
| `profile` | registered name: 1 to 64 bytes, first alphanumeric, then alphanumeric, `-`, `_`; not `default`, `auto` or a runtime name | none |
| `runtime` | `docker`, `podman` or `apple-container`; needs `image`; not with `profile` | none |
| `image` | 1 to 512 bytes, first alphanumeric, then alphanumeric or `/ : @ . _ -`; needs `runtime` or `profile` | none |
| `command` | required, 1 to 64 entries, see below | |
| `env` | the rule of command steps (`schema_command_env`): `name` with `value` or `secret`, at most 32. A literal value may not hold CR or LF | empty |
| `cwd` | absolute guest path, 2 to 1023 bytes or `/`, clean components, no control character | the image's own |
| `workspace` | `{"mode": "ephemeral", "mountPath": PATH}`, `mountPath` optional | absent |
| `resources` | `{"cpuMax": 1..4, "memoryMaxMb": 64..4096, "pidsMax": 16..512}`, each optional | 1, 512, 128 |
| `networkPolicy` | `disabled`, `denied` or `none`; all mean no network | `disabled` |
| `timeoutMs` | 1 to 3600000 | 300000 |
| `output` | required: `stdout`, `status`, `report`, as command steps | |
| `accept` | `success` or `any`; `any` not with `stdout` | `success` |
| `repeatable` | boolean | false |

The limits 64 and 512 are `MAX_STORED_NAME_BYTES` and `MAX_NEW_IMAGE_BYTES` of
`odin/containerregistry/registry.odin:12,16`. `flowplan` states them again and a table
test compares the two grammars (section 14.2).

Selection:

| Given | Target |
| --- | --- |
| nothing | registered default with the `[sandbox.default_container]` overrides |
| `profile` | that profile |
| `profile` + `image` | the profile's runtime and runner with this image |
| `runtime` + `image` | exactly these; runner found on PATH |
| anything else | refused, `Invalid_Value` at the offending member |

`command[0]` is the program: literal, 1 to 1023 bytes, no leading `-`, no `..`
component, no `{{`, no control character. It may be a bare name that the image
resolves. Later entries are text of 0 to 4096 bytes or `{"param": ID}`.

`mountPath` (default `/workspace`) is absolute with clean components, without
`:`, `,`, `"`, `=`, spaces or control characters. It may not be `/`, nor equal to,
below or above `/proc`, `/sys`, `/dev`, `/run`, `/var/run`.

Plan-wide limits stay those of command steps (1024 arguments, 512 variables). Both
kinds share the flat tables `Backing.args` and `Backing.envs`.

### 4.1 Differences from Rust

| Topic | Rust | Here | Why |
| --- | --- | --- | --- |
| executable selection | plan may name `runnerPath`, `runnerKind`, `auto` | refused | a plan must not choose a host program; a profile can |
| templates | `argsTemplate`, `envTemplate` | `{"param"}` and stdin | same as command steps |
| arguments | 1024 of 32768 bytes | 64 of 4096 bytes | the existing command limits and wire format |
| timeout | silently cut to 300 s | default 300 s, up to 1 h, over that refused | Rust's own limit range is 1 h; a silent cut hides a mistake |
| result | JSONL object parsed from stdout | text forms of command steps | the Odin runner passes text |
| writable paths | host-like state, home and temp paths as tmpfs | `/tmp` and the workspace as tmpfs | host path names should not appear in the guest |
| default cwd | host working directory name | the image's own | same reason |
| variable names | any | `NOKO_`, `RIELA_`, `LD_`, `DYLD_`, `IFS` refused | existing command rule |
| container name | random | derived from the run and the step | the engine then refuses a second container for the step, and a resume can find it |
| explicit image | checked against an inventory | checked with `image inspect` | gives the same answer without a cache |
| stderr | in the failure text | discarded | existing command rule; nothing secret can leak from it |

## 5. Invariants

- **I1 Consent.** No engine client starts without `--containers` and
  `--authorize-launch` in this process. On resume the grant must match the stored one.
- **I2 Nothing before checks.** A refusal on `run` leaves the store empty. A refusal
  on `resume` leaves every stored byte unchanged.
- **I3 One container.** At most one container of a step exists at any time.
- **I4 No leftover behind a certain end.** When a step ends with a result, a failure,
  a timeout or a cancel, noko has either seen the client's normal exit or confirmed
  the removal. Otherwise the end is `ambiguous`.
- **I5 Repeats.** A step is repeated only if it is `repeatable` and the earlier
  container is confirmed absent. Another step starts at most once.
- **I6 Stops win.** After a cancel or deadline no new attempt starts.
- **I7 Isolation.** Every start has `--network=none`, `--read-only`, `--cap-drop=ALL`,
  `--pull=never`, limits, and no bind mount, volume or port.
- **I8 Secrets.** A secret value is never in an argument list, a named file, the
  journal, a stored result or any output.
- **I9 Same engine.** A resume uses the endpoint that the run was sealed with.
- **I10 Old stores.** Plans without container steps write the same bytes as before.

## 6. Packages and public API

```
flowplan  (grammar, view)            imports nothing new
flowrun   (kind row, plan.containers) imports nothing new
containercli  -> containerregistry, containerregistry/store   (one new file)
containerrun  -> commandrun, containerops                      (new package)
runhost   -> containerrun, containercli, flowplan, flowrun, runstate, commandrun
cmd/noko  -> containerrun (helper verb), runhost
```

`containerrun` must not import `flowplan`, `flowrun`, `runstate`, `runstore`,
`runhost`, `containercli` or `cmd`. It knows nothing about plans or journals.
`runstate`, `runstore` need no source change: they read `kind_traits` and
`repeatable` already. The stored format needs no new version, see section 9.

### 6.1 `odin/flowplan/container.odin` (new)

```odin
MAX_CONTAINER_ARGS           :: 64
DEFAULT_CONTAINER_TIMEOUT_MS :: 300000
MAX_CONTAINER_TIMEOUT_MS     :: 3600000

Container_View :: struct {
	profile, runtime, image: string, // empty when not given
	cwd, workspace:          string, // empty when not given
	args, env:               u32,
	cpus, memory_mib, pids:  u32,
	timeout_ms:              u32,
	output:                  Command_Output,
	accept_any, repeatable:  bool,
}
container     :: proc(p: ^Plan, i: Node_Index) -> (Container_View, bool)
container_arg :: proc(p: ^Plan, i: Node_Index, k: u32) -> (string, bool)
container_env :: proc(p: ^Plan, i: Node_Index, k: u32) -> (Command_Env, bool)
```

Private: `Container_Record` (spans and numbers), `schema_container(s, i) -> bool`,
`lower_container(p, b, node, obj) -> Diagnostic`. An omitted workspace path is
returned as the static string `/workspace` when `workspace` is present, so the
record holds a flag. Reuse `schema_command_env`, `literal_text`, `clean_components`,
`schema_boolean`, `positive`, `choice`, `fields`, `resolved_text`, `token_span`.
Leave `command.odin` as it is. The two lowering loops look alike; fold them after the
sibling slices are merged.

`resources` numbers have a lower bound, so check `validated_uint` after `positive`.

### 6.2 `odin/containercli/step_darwin.odin` (new)

```odin
Step_Select :: struct {profile, runtime, image: string}
Step_Reason :: enum u8 {
	None, No_Default, Profile_Unavailable, Invalid_Config, Registry_Unreadable,
	Podman_Unsupported, Apple_Unsupported, Endpoint_Refused, Runner_Missing, Out_Of_Memory,
}
// Both strings are allocated from the caller's allocator.
Step_Target :: struct {runner, image: string}

step_endpoint :: proc(a: mem.Allocator) -> (endpoint: string, reason: Step_Reason)
step_target   :: proc(want: Step_Select, a: mem.Allocator) -> (target: Step_Target, reason: Step_Reason)
step_target_destroy :: proc(t: ^Step_Target, a: mem.Allocator)
```

They use the package's own `app_root`, `store.load`, `store.read_root_file`,
`parse_overrides`, `reg.resolve`, `reg.find`, `engine_endpoint(.Docker)` and
`find_runner`. Nothing is started. Open a `runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD`
at the top of each and clone the results before it closes. An endpoint above 1024
bytes is `Endpoint_Refused`. An explicit `runtime` + `image` does not read the
registry. Mapping of `reg.Resolution`:

| Resolution | Reason |
| --- | --- |
| `No_Default` | `No_Default` |
| `Profile_Unavailable` | `Profile_Unavailable` |
| `Apple_Not_Admitted` | `Apple_Unsupported` |
| any other refusal | `Invalid_Config` |

Do not edit `engine_darwin.odin` or `run_darwin.odin`: mutation controls of
`tests/containerregistry` pin their text.

### 6.3 `odin/containerrun` (new)

`client.odin`, pure:

```odin
CLIENT_VERB :: "__container-client"
MAX_ARGV    :: 192
NAME_BYTES  :: 37 // "noko-" and 32 hexadecimal digits
IMAGE_ID_BYTES :: 71 // "sha256:" and 64 hexadecimal digits
INFO_FORMAT  :: "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}"
IMAGE_FORMAT :: `{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}`

Engine :: struct {runner, endpoint, config_dir: string} // all borrowed
Launch :: struct {
	name, label, image_id:  string,
	cwd, workspace:         string, // empty: not given
	args:                   []string, // args[0] is the program
	env_names:              []string,
	cpus, memory_mib, pids: u32,
}
Client :: struct {text: [8192]u8, n: int, argv: [MAX_ARGV]string, argc: int}

build_run    :: proc(c: ^Client, self: string, e: Engine, l: Launch) -> bool
build_info   :: proc(c: ^Client, e: Engine) -> bool
build_image  :: proc(c: ^Client, e: Engine, image: string) -> bool
build_remove :: proc(c: ^Client, e: Engine, name: string) -> bool
build_list   :: proc(c: ^Client, e: Engine, name: string) -> bool
step_name    :: proc(dst: ^[NAME_BYTES]u8, digest: [32]u8)
parse_info   :: proc(text: string) -> bool
parse_image  :: proc(text: string) -> (id: string, ok: bool) // borrows text
```

`argv` points into `text` and into the caller's strings, so a `Client` is filled in
place and never copied. `build_*` return false when a bound is reached.

`outcome.odin`, pure:

```odin
Outcome :: enum u8 {Not_Launched, Result, Engine_Failed, Timed_Out, Stopped, Lost}
needs_removal :: proc "contextless" (status: cr.Run_Status, end: cr.End) -> bool
settle        :: proc "contextless" (status: cr.Run_Status, end: cr.End, removed: bool) -> Outcome
ENGINE_FAILED :: `{"status":"engine_failed","stage":"run"}`
```

`engine_darwin.odin`:

```odin
Reason :: enum u8 {
	None, Runner_Untrusted, Storage_Low, Storage_Config, Engine_Unavailable,
	Engine_Limits, Image_Missing, Image_Unsupported, Out_Of_Memory, Io,
}
Config_Dir :: struct {path: [1100]u8, n: int}

config_open  :: proc(d: ^Config_Dir) -> bool   // mkdtemp, mode 0700, below TMPDIR or /tmp
config_close :: proc(d: ^Config_Dir)            // rmdir only; twice is harmless
trusted_runner :: proc(path: string, a: mem.Allocator) -> (resolved: string, ok: bool)
check_storage  :: proc(path: string) -> Reason  // reads NOKO_CONTAINER_MIN_FREE_MIB
check_engine   :: proc(guard: string, e: Engine, a: mem.Allocator) -> Reason
image_identity :: proc(guard: string, e: Engine, image: string, dst: ^[IMAGE_ID_BYTES]u8, a: mem.Allocator) -> Reason
remove         :: proc(guard: string, e: Engine, name: string, a: mem.Allocator) -> bool
run :: proc(
	guard: string, e: Engine, l: Launch, env: []cr.Env_Entry, stdin: []u8, limits: cr.Limits,
	cancelled: cr.Cancel_Check, ctx: rawptr, out: ^cr.Capture, a: mem.Allocator,
) -> (outcome: Outcome, end: cr.End)
```

`helper_darwin.odin`: `client_main :: proc(args: []string) -> int`.

Every engine command goes through `commandrun.run` with `cwd = "/"`. There is no
second process runner. `commandrun.MAX_ARGS` rises from 64 to 192
(`odin/commandrun/wire.odin:13`), because the engine options need room. The plan
limit of command steps stays 64 in `flowplan/command.odin`.

## 7. The engine client

### 7.1 Checks before a start

| Check | Rule | Reason word |
| --- | --- | --- |
| runner | resolve links with `realpath`; regular file; owner root or this user; an execute bit; `mode & 0o6022 == 0`; each parent directory owned by root or this user, not world-writable, group-writable only for group 0 or 80 | `runner_untrusted` |
| free space | `statvfs` of HOME, `f_bavail * f_frsize` with overflow check, at least the minimum | `storage_low` |
| minimum | `NOKO_CONTAINER_MIN_FREE_MIB`, 1 to 1048576, default 1024; parse with `containerops.policy_apply_env` | `storage_config` |
| engine answers | `info --format INFO_FORMAT` exits 0 within the probe allowance with at most 4096 bytes | `engine_unavailable` |
| engine limits | first line equals `linux true true true true`, second line is an absolute path, nothing follows but one LF | `engine_limits` |
| image | `image inspect --format IMAGE_FORMAT -- IMAGE` exits 0 | `image_missing` |
| image shape | `sha256:` and 64 lower-case hexadecimal digits, `linux`, `0` | `image_unsupported` |

All probes of one admission share one allowance of 10 s on a monotonic clock, from the first
`info` through the last image, callee checks included. Each command and its greeting get no more
than is left. Nothing is launched once it is spent or the clock is lost or goes back, an answer at
its end is refused, and time is reported as `engine_unavailable`, never as a missing image. The
removal and list commands keep their own limits.

The command runner is handed the allowance itself (`commandrun.Limits.budget`). It asks before
the guard is launched, after the greeting and immediately before every request write, and no wait
for the greeting or for the answer is longer than what is left. A request cut short is closed
without a stop frame. The request carries the deadline to the guard, which refuses to fork at or
after it, or on a lost or reversed clock. A completed request still gets its stop, grace, shutdown
and confirmed reap with no time left. These are decisions of the two processes: they do not bound
how the system schedules them, the time of a fork and exec already begun, or when the probe returns.

A setting of 0 clears the value in `containerops`; here it is `storage_config`, as in
Rust. The storage limit in `config.toml` is a cleanup policy and is not read.

### 7.2 Exact start command

The guard runs this (`self` is `cr.self_path`):

```
self __container-client CONFIG_DIR COUNT NAME... RUNNER <engine arguments>
```

with the step's variables, secrets included, as its environment. The engine
arguments, in this order:

```
--host=ENDPOINT --config=CONFIG_DIR run --rm --pull=never --read-only
--privileged=false --cap-drop=ALL --security-opt=no-new-privileges
--no-healthcheck --restart=no --log-driver=none --name=NAME --label=noko.run=RUN
--cpus=N --memory=Nm --memory-swap=Nm --pids-limit=N --env-file=/dev/fd/3
[--workdir=CWD] --entrypoint=PROGRAM --interactive --network=none
--tmpfs=/tmp:rw,nosuid,nodev,mode=1777 [--tmpfs=WORKSPACE:rw,nosuid,nodev,mode=1777]
-- IMAGE_ID ARG...
```

The workspace mount is left out when it is `/tmp`. `RUN` is the run id as 16
hexadecimal digits. The image is started by its id, so a tag moved after the check
has no effect. At most 91 engine arguments and 36 helper arguments exist, below 192.

The other commands start the runner directly with an empty environment:

```
RUNNER --host=ENDPOINT --config=CONFIG_DIR info --format INFO_FORMAT
RUNNER --host=ENDPOINT --config=CONFIG_DIR image inspect --format IMAGE_FORMAT -- IMAGE
RUNNER --host=ENDPOINT --config=CONFIG_DIR rm --force --volumes -- NAME
RUNNER --host=ENDPOINT --config=CONFIG_DIR container ls --all --quiet --filter name=NAME
```

### 7.3 The helper

The guard passes no extra descriptor, so the helper makes it. `client_main`:

1. Parses `CONFIG_DIR`, `COUNT` (0 to 32), the names, `RUNNER` (absolute) and the
   rest. Any mismatch exits 125.
2. Creates a file in `CONFIG_DIR` with `mkstemp`, unlinks it at once, and writes
   `NAME=VALUE\n` for each name from its own environment. A missing variable, CR, LF,
   or a failed or short write exits 125.
3. Seeks to 0. Moves the file to descriptor 3 with `dup2`, or, if it already is 3,
   clears `FD_CLOEXEC`. Closes 4 to 1023.
4. Calls `execve(RUNNER, arguments, empty environment)`. If it returns, exits 125.

It prints nothing. It allocates only before the write and never returns to noko's
`main`. The file has no name while it holds data, so a crash leaves nothing readable.

### 7.4 Result of one start

| `run` status | `end` | Removal | Outcome |
| --- | --- | --- | --- |
| `Not_Launched` | any | no | `Not_Launched` |
| `Ended` | exited, not 125 | no, `--rm` did it | `Result` |
| `Ended` | exited 125, signalled, spawn failed | yes | `Engine_Failed`, else `Lost` |
| `Ended` | timed out | yes | `Timed_Out`, else `Lost` |
| `Cancelled` | any | yes | `Stopped`, else `Lost` |
| `Lost` | any | attempted | `Lost` always |

"else" means the removal was not confirmed. `remove` runs `rm`; exit 0 confirms. If
not, it runs `ls`; exit 0 and only blanks confirms. Each has 5 s, both ignore a
cancel, since a cancelled step still must be cleaned. A program that itself exits
with 125 cannot be told from an engine error, so it is an engine error, as in Rust.

## 8. Consent and grant

New option `--containers` for `run` and `resume`, without a value. New file
`odin/runhost/container_grant.odin`, pure:

```odin
CONTAINER_GRANT_TAG :: "noko-container-grant-1"
strip_containers :: proc(rest: []string, buf: ^[32]string) -> (out: []string, found, ok: bool)
container_request_ok :: proc(req: Request) -> bool
container_fingerprint :: proc(endpoint, command_dir: string, commands, has_grant: bool, grant: fr.Grant) -> [32]u8
```

`strip_containers` runs directly before `strip_commands`. It removes the flag. If
neither `--claude` nor `--commands` remains, exactly one `--authorize-launch` must
remain and is removed too. If one of them remains, the later parser takes it. A
repeated flag is a usage error. A plan with agent, command and container steps so
takes `--containers --commands DIR --claude ... --authorize-launch` with one consent.

`container_request_ok` holds the exclusions of `--commands`: no pause-uncertain,
profile, progress, snapshot, inputs, durable window, prompt repair or alternate
model. `validate_request` calls it too.

Fingerprint:

```
SHA-256("noko-container-grant-1" || u32le len(endpoint) || endpoint || inner)
inner = command_fingerprint(...) if commands, else grant_fingerprint(...)
```

It goes into the existing 32-byte binding field. The endpoint is sealed because a
resume through another engine would find no container and call that "absent".

| Case | Answer |
| --- | --- |
| plan has containers, flag absent | `denied` |
| flag given, plan has none | `denied` |
| resume with the flag but other endpoint, directory or agent grant | `denied`, store unchanged |
| resume without the flag, a launch may follow | `denied` |
| resume without the flag, the run can only be stopped or settled | settled, no engine contact |
| resume with the matching grant, the run can only be stopped or settled | leftover removed first, then settled; nothing starts |

## 9. Stored format

No new version. A plan with a container step has `versioned = true`, so it writes
journal header 4 and the `NOKOPLN1` binding, as command and data steps do. The plan
source in the store names the kind. A binary of the base commit refuses such a store
with `invalid_plan` and changes nothing. Old stores open as before.

The result is a normal result blob of at most 4096 bytes.

## 10. Host flow

New file `odin/runhost/container_host_darwin.odin`.

```odin
@(private) Container_Pin :: struct {runner, image_id: string} // owned by the Session
@(private) Container_Slot :: struct { /* stable request of one live step */ }
@(private) Container_Session :: struct {
	granted:  bool,
	endpoint: string,
	guard:    [1100]u8,
	guard_n:  int,
	config:   containerrun.Config_Dir,
	secrets:  [dynamic]Secret,
	pins:     [128]Container_Pin, // by plan node
	slots:    [fr.MAX_CONCURRENCY]^Container_Slot,
}
@(private) container_endpoint  :: proc(s: ^Session, out: ^Report) -> bool
@(private) container_preflight :: proc(s: ^Session, out: ^Report, images: bool) -> bool
@(private) container_sweep     :: proc(s: ^Session, out: ^Report) -> bool
@(private) container_prepare   :: proc(s: ^Session, slot: int, ticket: fr.Ticket) -> bool
@(private) container_work      :: proc(ctx: rawptr, job: ^fr.Job)
@(private) container_release   :: proc(s: ^Session)
```

**Run**, in this order, all before `walk_root`: consent check; `container_endpoint`;
`container_preflight(images = true)`; `granted = true`.

A fresh root whose tree starts containers, also only in a called workflow, arms its
stop signals before the first engine probe and disarms them once at its end. A stop
joins the running probe, starts no other and reports `cancelled` with nothing
published; this holds for the root's probes and for those of its callee checks. A
refused arm probes nothing.

A signal also ends the probes of a root `resume` or `continue` that began live. Once the
probe's guard is joined, this is no refusal: no further launch check runs, the sweep
removes the leftovers without observing the signal, and only then does a safety recovery
commit the cancellation. It grants no repeat and dispatches nothing. A probe whose guard
is not reaped, or a removal that is not confirmed, answers `container_unavailable` and
writes nothing. `reconcile` probes to the end.

**Preflight** has two forms. `images` says whether a container may start afterwards.

| # | Step | `images = true` | `images = false` |
| --- | --- | --- | --- |
| 1 | `guard`, `guard_n` from `cr.self_path`; an empty path is `internal` | yes | yes |
| 2 | secrets | all container nodes | no |
| 3 | `containercli.step_target`, then `trusted_runner`; store `pins[node].runner` | all container nodes | only nodes of a dispatched step |
| 4 | `check_storage` | yes | no |
| 5 | `config_open`; a failure is reason `io` | yes | yes |
| 6 | `check_engine`, once for each different runner | yes | no |
| 7 | `image_identity`, once for each different runner and image; store `pins[node].image_id` | yes | no |

`images = false` prepares only the removal. It needs the guard, a trusted runner, the
endpoint and the config directory, and nothing else. An unset secret, a full disk, a
missing image or a broken profile of another step must not keep a leftover container
alive. `image_id` stays empty and `granted` stays false, so nothing can start. If no
container step is dispatched, this form returns true at once and opens nothing. A
dispatched step is an entry of `rs.active_view(s.head)` with phase `.Dispatched`; its
plan node comes from `key.ticket.step`.

**Resume**: if the flag is given, `container_endpoint`, then the grant comparison. After
`refuse_access` and before any recovery write: preflight with `images = !safety`,
then `container_sweep`, then `granted = !safety`. A signal that ended a probe of the
preflight makes the run `safety`; after the sweep the clock and the stops are sampled
again. `safety` is true with a pending
cancel mark, after the deadline or a lost clock, and also for each run with a
dispatched step that is not repeatable (`safety_only`,
`odin/runhost/execute.odin:1599`). The sweep must therefore work with
`images = false`; this is the common case after a killed owner.

**Sweep**: for each `rs.active_view(s.head)` entry that is dispatched and whose step
is a container step, compute its name and call `containerrun.remove` with `guard`,
`pins[node].runner`, `endpoint` and the config directory. If one is not confirmed,
answer `container_unavailable` with reason `engine_unavailable` and write nothing.
So a repeat always follows a confirmed absence (I5).

**Name**: `SHA-256("noko-container-name-1" || s.binding_bytes || le32 serial || le32
step || le32 wave || le32 item)`, first 16 bytes. The attempt is left out on purpose:
an engine refuses a used name, so two attempts can never live together. The binding
bytes hold the creation time and boot id, so two stores with the same run id do not
share names. The numbers are the fields of `fr.Ticket`
(`odin/flowrun/machine.odin:34`); its run id is already in the binding.

**Work** maps the outcome:

| Outcome | Job call | Stored |
| --- | --- | --- |
| `Result` | mask secrets, `cr.render_result`, `job_command_done(…, failed)` | the text |
| `Timed_Out` | `cr.render_result` with the timed-out end, `job_command_done(…, failed)` | report |
| `Engine_Failed` | `job_command_done(ENGINE_FAILED, true)`, even with `accept: any` | that object |
| `Stopped` | `job_command_stopped` | nothing |
| `Lost` | `job_command_lost(job, false)`, run ends `ambiguous` | nothing |
| `Not_Launched` | `job_command_lost(job, true)`, internal failure | nothing |

**Failure text** for `stepFailures`: the report without stdout
(`cr.report_metadata`), or `ENGINE_FAILED` if the evidence equals it.

**Refusal line**: `noko: workflow run: container_unavailable node=count reason=image_missing`.
Reason words are the enum names in lower case. Missing secrets keep the existing
`secret_missing` and `secret_invalid` with node and variable name. No image, path or
engine message is printed.

```odin
Container_Detail :: struct {set: bool, node: [128]u8, node_len: int, reason: string} // static word
```

### 10.1 Known leftovers

- A killed noko leaves the container running until its program ends or a resume with
  the grant removes it. If the run was settled without the grant, use
  `docker ps --filter label=noko.run=RUN` and `docker rm --force`.
- `workflow cancel` on a run without a living owner does not contact the engine.
- If the client is stopped while the engine still creates the container, a created
  but never started container can appear after the check. Its name is the step's, so
  it cannot run beside a repeat.
- A crash can leave an empty private directory in TMPDIR.
- An image tag can be moved between a run and a resume. The resume then uses the new
  image for steps that have not run.
- Exception to I4: a cancel or deadline outranks an unconfirmed removal in the
  coordinator. The run then ends `cancelled` or `timeout`, not `ambiguous`, and the
  container may stay. Remove it by the label as above.
- Exception to I4: an owner killed after the stop was committed and before the
  removal leaves the container on a run that has ended. A resume of an ended run
  sweeps nothing.

## 11. Ownership and threads

| Memory | Owner | Lifetime |
| --- | --- | --- |
| selection strings, endpoint, pins, secrets | `Container_Session`, allocator `s.a` | released in `cleanup_session` after `effect_pool_destroy` |
| `Container_Slot` | `Container_Session.slots` | borrowed by one worker until its job is joined; zeroed, then freed |
| `Client` | stack of `run`, `remove`, `check_*` | that call; never returned or copied |
| capture | the slot | zeroed at the end of every `container_work` |
| config directory | `Container_Session` | `config_close` in `container_release` |

- `container_release` stands beside `command_release` in `cleanup_session`, so no
  worker can read freed memory. It zeroes secret values before `delete`.
- The slot holds only strings owned by the session or the admitted plan. Each pointer
  field gets a `// lifetime:` comment. A slot is never copied, since `argv` points
  into it.
- No new thread is created. `commandrun` and the pool keep their threads.
- Every `new`, `make`, clone, `mkdtemp`, `open` and pipe result is checked. An
  allocation failure in preflight is `out_of_memory`; in `container_prepare` it is
  `false`, which the coordinator records as an internal failure.
- No named result is freed or assigned in a `defer`. Cleanup on failure uses a local
  `keep` flag as in `containerregistry/store/fs_darwin.odin` `open_root`.
- Ending a run can take up to 10 s longer per live container, for its removal.

## 12. Files

New:

| File | Content |
| --- | --- |
| `odin/flowplan/container.odin`, `container_test.odin` | grammar, lowering, accessors |
| `odin/containercli/step_darwin.odin`, `step_darwin_test.odin` | selection |
| `odin/containerrun/client.odin`, `outcome.odin`, `engine_darwin.odin`, `helper_darwin.odin`, `containerrun_test.odin` | engine client |
| `odin/runhost/container_grant.odin`, `container_host_darwin.odin`, `container_test.odin` | grant and host |
| `odin/runhost/container_step.qnt`, `container_replay/main.odin` | model and replay |
| `odin/flowrun/container_kind_test.odin` | kind row |
| `tests/container_steps/` | `check.py`, `mutations.py`, `names.py`, `fake_engine.py`, `consumer/main.odin` |

Changed, a line or a few each. The kind goes after `Data` in every table:

| # | File | Change |
| --- | --- | --- |
| 1 | `odin/flowplan/graph.odin` | `Container = 9,`; `case "container": return .Container` in `node_kind` |
| 2 | `odin/flowplan/kinds.odin` | `kind_rules`: `{input = true, join = true, gated = true, bound = 4096}`; `KIND_NAMES`; `schema_kind_member`; `lower_kind` |
| 3 | `odin/flowplan/plan.odin` | `containers: [128]Container_Record,` in `Backing` |
| 4 | `odin/flowplan/diagnostic.odin` | `safe_field`: `container profile runtime image workspace mode mountPath resources cpuMax memoryMaxMb pidsMax networkPolicy` |
| 5 | `odin/flowplan/local/view.odin` | case `.Container`: kind, `repeatable`, `p.containers += 1` |
| 6 | `odin/flowrun/plan.odin` | `Container = 9,`; `containers: int,` in `Plan` |
| 7 | `odin/flowrun/kinds.odin` | `{input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_TEXT_BYTES}` |
| 8 | `odin/planhost/planhost.odin` | `caps.kinds += {.Container}` |
| 9 | `odin/planhost/cli/kind_views.odin` | `case .Container: kind = "container"` |
| 10 | `odin/nodecatalog/catalog.odin`, `odin/noderun/plan.odin`, `odin/cmd/noko/web_console_darwin.odin` | the spelling |
| 11 | `odin/noderun/plan.odin:149` | add `&& k != .Container`, or `node run container` would be admitted |
| 12 | `odin/commandrun/wire.odin:13` | `MAX_ARGS :: 192` |
| 13 | `odin/runhost/types.odin` | `containers: bool` in `Request`; `Container_Detail`; `container` in `Report` |
| 14 | `odin/runhost/parse.odin` | block before `command_buf` |
| 15 | `odin/runhost/report.odin` | one block after `out.command.set` |
| 16 | `odin/runhost/step_host_darwin.odin` | cases in `step_worker` and `step_failure_text` |
| 17 | `odin/runhost/coordinator.odin:1149` | `if kind == .Container {has_auth = s.container.granted}` |
| 18 | `odin/runhost/execute.odin` | section 12.1 |
| 19 | `odin/cmd/noko/main.odin:265`, `odin/runhost/tests/driver/main.odin:10` | `if len(args) >= 2 && args[1] == containerrun.CLIENT_VERB {os.exit(containerrun.client_main(args[2:]))}` |
| 20 | `mise.toml` | new task; one name at the end of `[tasks.test]` depends |

Values 7, 8, 10 and 11 stay free. If an enumerated array over `Node_Kind` breaks on
the gap, make it `#sparse`, as `web_console_node_names` already is.

### 12.1 Sites in `execute.odin`

| Line | Change |
| --- | --- |
| 27 | `container: Container_Session,` |
| 139 | before the block: `if req.containers && !container_request_ok(req) {return false}` |
| 331 | `container_release(s)` |
| 516 | `"denied" if plan.commands > 0 \|\| plan.containers > 0 else "unsupported"` |
| 551 | after the block: refuse `denied` if `(plan.containers > 0) != req.containers \|\| typed && req.containers` |
| 635 | after the block: if `req.containers`, endpoint, preflight with images, `granted = true` |
| 728 | after the block: if `req.containers`, `fp = container_fingerprint(...)` |
| 1406 | refuse `denied` for `req.containers && plan.containers == 0`; then, if `req.containers`, `container_endpoint` |
| 1410 | new first branch `if plan.containers > 0 {grant_matches = container_grant_matches(s, plan, fp)}` and `else if plan.commands > 0` |
| 1451, 1467 | `supplied \|\| req.commands \|\| req.containers` |
| 1462 | `\|\| plan.containers > 0` |
| 1495 | after the command secrets: `if plan.containers > 0 {preflight(images = !safety); sweep; granted = !safety}`; each refusal returns |

`container_grant_matches` lives in `container_host_darwin.odin` and is the command
branch plus: `req.containers`, `req.commands == (plan.commands > 0)` and the
container fingerprint.

The plain resume path when `--commands` is given but the plan has none is refused by
the existing block at 1406, also for plans with containers. Keep that.

## 13. Proof and model

**Lean: none.** There is no new arithmetic beyond one checked multiplication and
fixed bounds. A theorem would restate the code.

**Quint: yes.** Crash, cancel, repeat and an outside engine interact here, and the
command model does not know a container that outlives its owner. `container_step.qnt`
starts from `data_step.qnt`:

State: `repeatable, granted, rev, phase, attempt, high, cause, owner, right, reply,
result, stopped, starts` as there, plus `box` (attempt whose container exists, or 0),
`client` (attempt whose client lives, or 0), `boxes` (most containers seen at once)
and `outcome`. The model also has `ending` (why a removal is owed) and `leftover`
(a container may stay behind a certain end, the two exceptions of section 10.1).

Actions: `reserve`, `dispatch`, `start`; `create` (the engine makes the container; it
is refused when `box != 0`); `exit(ok)` (natural end, `box = 0`); `clientDies` (125 or
a signal, box may stay); `timeout`; `cancel`; `deadline`; `remove(confirmed)`;
`complete`; `crash` (the owner and client end, `box` stays); `boxEnds` (a leftover
ends by itself); `recover(grant, swept)`.

Invariants:

| Name | Statement |
| --- | --- |
| `oneBox` | `boxes <= 1` |
| `certainEndIsClean` | a cause other than ambiguous, reached by `complete`, implies `box == 0` |
| `repeatAfterAbsence` | a recover that reserves again implies `box == 0` before it |
| `onceUnlessRepeatable` | `not(repeatable) implies starts <= 1` |
| `stopsAreFinal` | after causes 4 and 5 `high == stopped` |
| `grantGate` | a start, a sweep or a repeat implies `granted` |

`certainEndIsClean` leaves out a cancel or deadline that is recorded in the journal
while the worker still removes its container; add `reply == 0` for causes 4 and 5.
It also leaves out `leftover` and a run settled without the grant. So the model does
not prove I4 for the exceptions of section 10.1.

Named runs (suffix `_run`): success, engine error with removal, removal not
confirmed, timeout, cancel while running, crash and repeat, crash without repeat,
resume without grant, and sweep not confirmed.

`container_replay/main.odin` follows `data_replay/main.odin`. Each step calls
production code: `rs.create`, `rs.prepare`, `rs.can_repeat`, `consume_start`,
`containerrun.needs_removal`, `containerrun.settle`. It compares every state field.
The engine itself is simulated in the replay.

## 14. Acceptance tests

Expected values come from this document or from separate code in the test. No test
starts a real engine.

### 14.1 The fake engine

`tests/container_steps/fake_engine.py` is copied into a private directory of each
case as `docker`, with the first line `#!PYTHON -IB`. `PYTHON` is the resolved
`sys.executable`; the check stops with a clear message if that path has a space.
Its environment is empty, so all state is beside its own file:

- `calls.jsonl`: argument list, environment names, the bytes of descriptor 3, SHA-256
  of stdin. `behavior.json`: answers and faults for this case. `boxes/NAME`: process id.
- It parses options strictly. An unknown or missing option ends with 64.
- `run` refuses an existing name with 125. It starts the guest in its own session, to
  behave like an engine: killing the client does not stop the guest.
- Guest programs: `say TEXT`, `cat`, `exit N`, `sleep S`, `env NAME`, `stubborn`.
- `rm` kills the guest and deletes the entry; an unknown name ends with 1.

Every case ends by killing guests that are still listed and reports them as an error
unless the case expects one. All cases set `NOKO_CONTAINER_MIN_FREE_MIB=1` and
`DOCKER_HOST=unix:///private/fake.sock`, except those that test these settings.

### 14.2 Odin tests

| Package | Test | Checks |
| --- | --- | --- |
| flowplan | `container_grammar_accepts_the_table` | each row of section 4, both bounds, defaults |
| flowplan | `container_grammar_refuses_each_rule` | one plan for each rule, with code and location |
| flowplan | `container_views_hold_the_plan` | view, arguments, parameters, variables; shared tables with a command node |
| flowrun | `container_row_is_a_declared_repeat` | the traits row and `result_limit` |
| containercli | `step_target_covers_every_selection` | private HOME, table of section 4 and every reason |
| containercli | `step_endpoint_refuses_remote_engines` | tcp, ssh, relative, long, context |
| containerrun | `run_arguments_are_exact` | the list of 7.2 typed out in the test |
| containerrun | `argument_bounds_refuse_and_never_cut` | 64 arguments and 32 names fit, text overflow is false |
| containerrun | `probe_answers_are_parsed_strictly` | good, reordered, extra line, `false`, short id, volumes |
| containerrun | `settle_is_the_whole_table` | every status, end kind and removal |
| containerrun | `runner_trust_follows_owner_and_mode` | private files with modes 0755, 0775, 0777, 04755, link, directory |
| runhost | `container_flag_is_stripped_exactly` | alone, with commands, with an agent, repeated, no consent |
| runhost | `container_fingerprint_binds_every_part` | independent SHA-256 of typed bytes; each part changes it |
| runhost | `container_requests_exclude_other_modes` | each option of section 8 |
| runhost | `container_names_differ_by_ticket_and_binding` | and are equal for two attempts |
| runhost | `container_failures_hold_no_output` | both evidence forms |

The table test for names and images against `containerregistry` is in
`tests/container_steps/consumer/main.odin` (`grammar` mode), because `flowplan` must
not import the registry. The consumer also offers `client`, which prints the
arguments of one launch, and `settle`.

### 14.3 Process cases (`check.py process`)

| Case | Expected |
| --- | --- |
| values | chain of `cat`, `say`, `exit 3` with `status` and `any`; stdin digest is that of the earlier text; results stored; `status` needs no flag |
| arguments | recorded list equals the list typed in the check |
| fan-out | two items at once, two names, joined in order |
| selection | default, profile, profile with image, runtime with image |
| refusals | one run for each reason word; exit 1, the exact line, store empty, no `run` call |
| consent | no flag, flag without steps, flag with each excluded option; store empty; no engine call |
| failure | exit 5 with `stdout`: `failed`, `stepFailures` has the status and no output |
| engine error | the fake ends `run` with 125: `engine_failed`, also with `accept: any`; one `rm` |
| not removed | 125, `rm` and `ls` fail: `ambiguous` |
| timeout | a stubborn guest: `timed_out`, guest gone, one `rm` with the same name |
| cancel, SIGINT, deadline | right cause, guest gone |
| SIGKILL, not repeatable | guest lives; resume with the grant removes it, ends `ambiguous`, one `run` in total |
| SIGKILL, settle only | not repeatable, with a secret variable and a second container step whose profile is removed after the kill; resume with the secret unset and `NOKO_CONTAINER_MIN_FREE_MIB=0`, which a start refuses as `storage_config`: guest gone, `ambiguous`; the resume calls only `rm`, no `info`, `image inspect` or `run` |
| deadline after SIGKILL (driver) | repeatable; resume with the grant and `RH_FAKE_NOW=exact`, as `case_gate_stop` of the command steps: one `rm`, guest gone, cause timeout, no second `run` |
| SIGKILL, repeatable | resume removes it, then starts once more: the order in `calls.jsonl` is `run`, `rm`, `run`, all with one name; `succeeded` |
| sweep fails | `rm` and `ls` fail on resume: `container_unavailable`, every store byte unchanged |
| other engine | resume with another `DOCKER_HOST`: `denied`, store unchanged, no engine call |
| secret | a random canary: seen on descriptor 3 and by the guest, masked in the result; absent from `ps`, `calls.jsonl` arguments, store, output and the TMPDIR tree. Also with SIGKILL |
| mixed | command and container step under one consent; `--containers` alone is `denied` |
| crash points (driver) | `after_reserve:2`, `after_dispatch:2`, `after_result_sync`, `after_receipt_commit:2`, each repeatable or not; starts and cause as in CMD |

`check.py records`: the driver of base commit `9b6f091` refuses a container store on
`status` and `resume` with `invalid_plan` and leaves it unchanged. A command store and
a data store from the base driver resume with the new one.

`check.py noko`: `validate --check-agent` lists `{"node": "c0", "kind": "container"}`
in `stepKinds` and starts nothing; `workflow run` without a store, `node run
container`, `rerun` and `call-step` refuse; `node list` does not list the kind as
built in.

Reuse `Home`, `view`, `cause`, `describe`, `expect_gone`, `wait_file`, `crashed` from
`tests/command_steps/check.py`, loaded as `tests/data_steps/check.py` does.

### 14.4 Mutation controls

`mutations.py` imports the helpers of `tests/command_steps/mutations.py`. Each
unedited check must pass first. A build failure does not count as a kill.

| # | File | Edit | Must fail |
| --- | --- | --- | --- |
| M1 | `containerrun/outcome.odin` | no removal after `Cancelled` | `settle_is_the_whole_table`, case cancel |
| M2 | `containerrun/outcome.odin` | 125 is a `Result` | `settle_is_the_whole_table` |
| M3 | `containerrun/client.odin` | `--network=none` becomes `--network=bridge` | `run_arguments_are_exact` |
| M4 | `runhost/execute.odin` | the run path sets `s.container.granted = false` | case values: every start is withheld |
| M5 | `runhost/container_host_darwin.odin` | sweep returns true at once | case SIGKILL, repeatable |
| M6 | `runhost/container_grant.odin` | endpoint left out of the hash | `container_fingerprint_binds_every_part`, case other engine |
| M7 | `runhost/container_host_darwin.odin` | the attempt is part of the name | `container_names_differ_by_ticket_and_binding` |
| M8 | `containerrun/outcome.odin` | `Lost` after an unconfirmed removal becomes `Engine_Failed` | replay of `container_step.qnt` |
| M9 | `runhost/container_host_darwin.odin` | the `images = false` form returns before `pins[node].runner` is stored | case SIGKILL, not repeatable |

M4 shows that the coordinator line is consulted: without the line this edit would
change nothing. Dropping the line itself has no visible effect, since the earlier
consent checks refuse first. It is a second barrier.

## 15. Mise task

Append `"verify:container-steps"` to the end of `depends` of `[tasks.test]`
(`mise.toml:51`) and add this after `verify:data-steps`:

```toml
[tasks."verify:container-steps"]
description = "Container steps: plan grammar, engine arguments, a fake engine with surviving containers, consent and sealed endpoint, removal after stops, crash recovery, Quint life cycle with production replay, old binaries, secrets and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/containerrun --require odin/commandrun --require odin/containerops --forbid odin/containercli --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runstore --forbid odin/runhost --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/containercli --require odin/containerregistry --forbid odin/containerrun --forbid odin/commandrun --forbid odin/runhost --forbid odin/cmd --forbid vendor
python -B "$deps" odin/flowplan --forbid odin/containerregistry --forbid odin/containerrun --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/containerrun --require odin/containercli --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in commandrun containerrun containercli flowplan flowplan/local noderun; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:1 runhost:5; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/container_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build tests/container_steps/consumer -vet -vet-packages:main,containerrun -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,containerrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
model=odin/runhost/container_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runhost/container_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/container_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/container_steps/check.py records "$work/none/driver" "$scratch"
python -B tests/container_steps/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/container_steps/check.py pure "$work/speed/consumer" "$scratch"
fi
python -B tests/container_steps/check.py process "$check_noko" "$scratch"
python -B tests/container_steps/check.py noko "$check_noko" "$work/none/driver" "$scratch"
python -B tests/container_steps/mutations.py "$scratch/mutations"
'''
```

## 16. Implementation instructions

In the build-free phase only `odin check PACKAGE -vet [-no-entry-point]` and the given
type check script may run. Write everything else and list it as NOT RUN.

1. Read the shared odin-safety `SKILL.md` and `GUIDE.md`, then CMD sections 6 to 9 and
   DATA section 4.
2. Write `odin/flowplan/container.odin` and rows 1 to 4 of section 12. Check
   `odin/flowplan`. Write `container_test.odin`.
3. Rows 5 to 11. Check `flowrun`, `flowplan/local`, `planhost`, `planhost/cli`,
   `nodecatalog`, `noderun`. The compiler names a missed exhaustive switch; add only
   the spelling there. Write `container_kind_test.odin`.
4. Raise `commandrun.MAX_ARGS`. Search its tests and `tests/command_steps` for a case
   that expects 65 arguments to fail on the wire, and move it to 193 if one exists.
5. Write `containerrun/client.odin` and `outcome.odin` with their tests. Type the
   expected argument list by hand from section 7.2.
6. Write `containerrun/engine_darwin.odin` and `helper_darwin.odin`. Take the
   `statvfs` declaration and struct from `cmd/noko/container_ops_darwin.odin:20-35`.
   Every probe checks `status == .Ended`, `end.kind == .Exited`, code 0 and
   `capture.total == capture.n <= 4096`.
7. Write `containercli/step_darwin.odin` and its test. Do not touch the other files.
8. Write `runhost/container_grant.odin`, then rows 13 to 15 and its tests.
9. Write `runhost/container_host_darwin.odin`: session, endpoint, preflight, sweep,
   prepare, work, release. `container_prepare` follows `command_prepare`. Copy no
   secret into the slot; keep references to the session's strings.
10. Rows 16 to 18. Go through section 12.1 from the bottom of `execute.odin` to the
    top, so the line numbers stay right. Compare each with the text named there.
11. Row 19 in both mains. The check stands directly after the guard verb.
12. Write the Quint model, then the replay.
13. Write `fake_engine.py`, `check.py`, `names.py`, the consumer and `mutations.py`.
14. Add the mise task and the one word in `[tasks.test]`.
15. Run the safety checker
    `python3 -B .../shared/odin-safety/check.py --base 9b6f091c003b09ae7ef76bc98b7a0dd85127aa21`
    and repair each finding, or explain it with `// safety:`.
16. Run the type check script. Repair what it reports.
17. Check `git status`: only files of section 12 changed, nothing deleted, nothing
    under `vendor/`, every source file below 1000 lines except those that already
    were longer.
18. Write `notes/implementation.md`: what was written, what was checked, and each
    test, model, proof and mutation as NOT RUN.

When merging with a sibling slice, keep both lines in every table and order them by
tag. `mise run test` and `verify:safety` belong to the later build phase.

## 17. Left open

- Apple Container and Podman.
- Image builds and pulls, the `build` member, bundle files in the guest.
- Network access, host paths, volumes, ports.
- `{{…}}` templates; results above 4096 bytes; stderr as evidence.
- The `[container_storage]` limit of `config.toml` as a run condition.
- Container steps in a run without `--store`, in `node run`, `call-step`, rerun, and
  in monitored, prompt-repair, window and catalog runs. All refuse.
- Command or agent steps inside a container, and media tool containers.
- Removing leftovers from `workflow cancel` or without the original grant.

## 18. Gekko gaps

None. This slice has no device code.
