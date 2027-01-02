# noko step union: every step kind in one plan, under one grant

Status: design. Base commit `250cdd2a7774e151422d01436dc38dd15492e17e`.
Nothing in this document has been built, tested, modelled or proved yet. The
only values computed so far are the digests in section 12, with plain Python.

Four accepted branches each add step kinds and each wrap the run grant in their
own way. This slice brings them together and replaces the four wrappings by one
value with one canonical order, one function that seals and one that compares.

| Branch | Tip | Starts at | Adds |
| --- | --- | --- | --- |
| `integration/noko-state-steps` | a5880db7 | 9b6f091c | records steps, `--state` |
| `integration/noko-git-steps` | 3da7baa2 | 9b6f091c | git steps, `--git-repo`, `--allow-git-commit`, `--allow-git-push` |
| `integration/noko-plugin-steps` | 03a23424 | 9b6f091c | plugin steps, sandbox, `--plugins` |
| `integration/noko-workflow-calls` | 186ad3ec | 5bb4574c | workflow call steps, `--workflows` |

The designs of the branches (`noko-state-steps.md`, `noko-git-steps.md`,
`noko-plugin-steps.md`, `noko-workflow-calls.md`) stay valid except where
section 13 says otherwise.

## 1. Verified current gap

Read from the base and the branches, and from a throwaway merge outside the
checkout. Line numbers of a branch are those of the file in that branch.

1. The base knows three authorities. `odin/runhost/pure.odin:81`
   (`grant_fingerprint`) seals the agent grant,
   `odin/runhost/command_grant.odin:43` (`command_fingerprint`) wraps it, and
   `odin/runhost/container_grant.odin:48` (`container_fingerprint`) wraps that.
   `execute.odin:734-748` chooses one by the options and `execute.odin:1433-1462`
   chooses the comparison by a chain of `else if plan.X > 0`.
2. Each branch adds one more wrapping around "agent or command" only:
   `state_fingerprint` (state `records_grant.odin:104`), `git_fingerprint` (git
   `git_grant.odin:46`), `plugin_fingerprint` (plugin `plugin_grant.odin:48`).
   None knows another branch's authority.
3. Each branch adds its own comparison: `state_resume_matches` (state
   `records_grant.odin:134`), `step_grants_match` (git `git_grant.odin:69`),
   `launch_grant_matches` (plugin `plugin_host_darwin.odin:122`),
   `calls_grant_ok` (calls `call_tree_darwin.odin:515`), beside the base's
   `container_grant_matches` (`container_host_darwin.odin:372`). In a textual
   merge the first matching branch of the chain wins. A plan with a container
   and a git step would then be compared by the container rule, which looks
   neither at the repository nor at the push permission. That is a real hole:
   a resume with another repository would be accepted.
4. The authority of a live step is a separate flag per kind:
   `s.command.granted`, `s.container.granted` (`coordinator.odin:1146-1152`),
   `s.steps.granted` (state), `s.plugin.granted` (plugin), `git_authority` (git
   `git_host_darwin.odin:123`), `s.calls.granted` (calls). In the state and
   calls forms the default for an unlisted kind is "allowed".
5. A workflow tree knows only agents and commands: `Callees.agents, commands`
   (calls `workflowcall/callees.odin`), `tree_need`
   (`call_tree_darwin.odin:504`), `child_grants` (`workflow_grant.odin:52`,
   called at `call_host_darwin.odin:324`), `call_secrets`
   (`call_tree_darwin.odin:220`). A callee with a records, plugin, container or
   git step would be found without a grant only when the child starts, after the
   root already wrote records.
6. `check_dynamic` (calls `flowplan/dynamic.odin:78-84`) decides what may write
   beside a second worker. It lists command, workflow and writing agents. It
   does not know plugin steps. Git's rule that a git step is never a fan-out
   worker is a rule on one plan, so a callee with a git step below a fan-out
   evades it.
7. The app switches are exhaustive over `Node_Kind` and know no kind above
   Container: `odin/appscreens/flows/graph.odin:17`, `flows.odin:52`,
   `canvas_view.odin:86` and `:97`. The same is true of
   `odin/nodecatalog/catalog.odin:91`, `odin/noderun/plan.odin:138`,
   `odin/planhost/cli/kind_views.odin:20` and
   `odin/cmd/noko/web_console_darwin.odin:32`.

What is already right: the stored kind numbers do not collide. They are
Literal 0, Pass 1, Fail 2, Agent 3, Command 4, Sleep 5, Data 6, Records 7,
Plugin 8, Container 9, Workflow 10, Git 11. They are kept as they are.

## 2. User journey

A person has a plan that reads a collection with a records step, renders with a
container, publishes with a plugin, commits and pushes with git, and calls a
child workflow that runs an agent.

1. `noko workflow run PLAN ID --root R --state DIR --containers --plugins DIR
   --git-repo REPO --allow-git-commit --allow-git-push --claude ...
   --workflows DEFS --authorize-launch` starts it.
2. Leaving any of these out is refused with `denied` (or `push_denied` for the
   push alone). Adding one the plan and its callees do not use is refused with
   `denied`. Nothing is created in either case.
3. The machine loses power. `noko workflow resume ID ...` with the same options
   continues. With a missing, an extra or a different option it is refused and
   no byte of the store changes. `--workflows` is not repeated, because the
   definitions are frozen in the run.
4. If the deadline passed meanwhile, `resume` without any option settles the run
   and starts nothing.
5. The child workflow gets the agent grant only. It cannot push, even though its
   parent can.

## 3. Invariants

- **U1 Need.** `need` is computed from the plan alone, or for a root with calls
  from the plan and all callees: one bit per authority that some step needs.
  Sleep, data, literal, pass and fail steps need none. A call needs what its
  callee's tree needs.
- **U2 Exact.** A run starts, and a resume launches, only if `given == need`.
- **U3 Sealed.** The run stores one 32-byte seal of the canonical grant. A
  resume that supplies any grant is accepted only if it gives the same seal.
- **U4 No write.** Every refusal of U2 or U3 happens before the first write, in
  a run before the first directory and in a resume before recovery.
- **U5 Stop.** Only a resume whose sampled decision is already a stop may go on
  without a grant, only if none was supplied, and then the live authority is
  empty. A supplied wrong grant is refused also there. A continue never uses
  this exception.
- **U6 Live.** A step starts only if the live authority contains the authority
  of its kind. The live authority is `need` after U2 and U3, or empty.
- **U7 Tree.** A child is given exactly the needs of its own subtree, which are
  a subset of what its parent was given, with the same values.
- **U8 Canonical.** Two different canonical grants never have the same encoded
  bytes. Equal grants written in another option order have the same bytes.
- **U9 Old runs.** A grant with only the agent, only the commands, both or
  neither seals to the bytes of the base.
- **U10 Kinds.** Stored kind numbers never change.
- **U11 Git order.** A git step is never run by two workers of a wave, also not
  through a callee.

## 4. The one grant value: package `odin/stepgrant`

Pure. Imports only `core:crypto/sha2` and other `core` packages. No IO and no
allocation. It does not import runhost, flowrun or statestep, so the rule can be
tested, modelled and proved alone.

`odin/stepgrant/grant.odin`:

```odin
package stepgrant

// The byte of a section is the stored node kind that needs it. Git_Push has no
// section of its own: it is the second field of Git.
Authority :: enum u8 {
	Agent     = 3,
	Command   = 4,
	Records   = 7,
	Plugin    = 8,
	Container = 9,
	Git       = 11,
	Git_Push  = 15,
}
Needs :: bit_set[Authority; u16]
ALL :: Needs{.Agent, .Command, .Records, .Plugin, .Container, .Git, .Git_Push}

Agent     :: struct {executable, working_dir, home, model: string}
Allowance :: struct {kind: u8, name: string}

// lifetime: every string and slice borrows the caller for one call.
Grant :: struct {
	given:       Needs,
	agent:       Agent,
	command_dir: string,
	records_dir: string,
	allowances:  []Allowance, // sorted by kind, then name, no duplicate
	plugin_dir:  string,
	targets:     [][32]u8, // sorted, no duplicate (target_value)
	endpoint:    string,
	repo:        string,
}

MAX_FIELD :: 4096

// A usable value: Git_Push only with Git, no data for an authority that is not
// given, sorted lists, no field above MAX_FIELD.
// Empty fields and empty lists are canonical: whether a value makes sense is
// checked by its own admission, not here.
canonical :: proc(g: ^Grant) -> bool

// The one value a run stores and a resume compares. ok is false when g is not
// canonical; the caller then refuses.
seal :: proc(g: ^Grant) -> (value: [32]u8, ok: bool)

// Exactly the bytes that runs of agents only always stored.
agent_seal :: proc(present: bool, agent: Agent) -> [32]u8

// Binds the plugin id a plan asks for to the target it resolved to.
target_value :: proc(id: string, target_digest: [32]u8) -> [32]u8

// In place. Return the kept prefix length after removing duplicates.
sort_targets    :: proc(targets: [][32]u8) -> int
sort_allowances :: proc(list: []Allowance)
```

`odin/stepgrant/admit.odin`:

```odin
Verdict :: enum u8 {
	Granted,      // launch with live authority
	Stop_Only,    // settle the run, start nothing
	Refused,      // "denied"
	Push_Refused, // "push_denied": only the push permission is missing
}

// A new run.
admit_run :: proc "contextless" (need, given: Needs) -> Verdict

// A resume, continue or reconcile. same_seal is the comparison of the stored
// value with seal of the supplied grant. safety is false for a reconcile.
admit_resume :: proc "contextless" (need, given: Needs, same_seal, safety: bool) -> (verdict: Verdict, live: Needs)

// The authority of a child. ok is false unless child is a subset of parent.
narrow :: proc "contextless" (parent, child: Needs) -> (Needs, bool)
```

Rules, first match decides:

`admit_run`
1. `given == need`: Granted.
2. `need - given == {.Git_Push}` and `given - need == {}`: Push_Refused.
3. otherwise Refused.

`admit_resume`
1. `given == {}`: `need == {}` → Granted, `{}`; `safety` → Stop_Only, `{}`;
   otherwise Refused.
2. `given != need`: as `admit_run` 2 and 3.
3. `!same_seal`: Refused.
4. Granted; live is `{}` when `safety`, otherwise `need`.

### 4.1 Encoding

`f(x)` is the length of x as 4 bytes little endian, then x.

**Given is a subset of {Agent, Command}** (the bytes of the base):

- agent value `A` = SHA256(`00`) without an agent, otherwise
  SHA256(`01` ‖ f(executable) ‖ f(working_dir) ‖ f(home) ‖ f(model));
- without commands the seal is `A`;
- with commands it is SHA256("noko-command-grant-1" ‖ f(command_dir) ‖ A).

**Any other given**: SHA256("noko-step-grant-1" ‖ section*), sections of the
given authorities in ascending kind byte, each `kind byte ‖ f(payload)`, where
the payload is a list of f(field):

| Kind byte | Authority | Fields |
| --- | --- | --- |
| 3 | Agent | executable, working_dir, home, model |
| 4 | Command | command_dir |
| 7 | Records | records_dir, then per allowance: kind byte ‖ name |
| 8 | Plugin | plugin_dir, then each 32-byte target value |
| 9 | Container | endpoint |
| 11 | Git | repo, then one byte: 1 with push, otherwise 0 |

`target_value(id, d)` = SHA256("noko-step-target-1" ‖ f(id) ‖ d).

The hash is streamed. The payload length is summed first, so there is no fixed
buffer and no silent cut. An allowance's kind byte is the ordinal of
`statestep.Allow_Kind`; a test pins those ordinals because they are now stored.

Runs with container steps exist only in development and were never released, so
their seal may change. The same holds for the four branches.

## 5. runhost

### 5.1 New files

`odin/runhost/step_grant.odin` (pure, all platforms):

```odin
// What the request gives. A typed HTTP turn host counts as the agent.
request_given :: proc(req: ^Request, typed: bool) -> sg.Needs
// What the steps of one plan need.
plan_needs :: proc(plan: ^fr.Plan) -> sg.Needs
// The step authority of a kind. ok is false for kinds that need none.
kind_authority :: proc(kind: fr.Node_Kind) -> (sg.Authority, bool)
// The one list of run modes that cannot hold step authority.
step_modes_ok :: proc(req: Request) -> bool
// targets and scratch are owned by the caller for the life of the result.
request_grant :: proc(req: ^Request, given: sg.Needs, endpoint: string, targets: [][32]u8, scratch: ^Grant_Scratch) -> sg.Grant
Grant_Scratch :: struct {allowances: [statestep.MAX_ALLOW]sg.Allowance}
// The report code of a refusal: "push_denied" for Push_Refused, else "denied".
verdict_code :: proc(v: sg.Verdict) -> string
// Can this request match a plain seal at all? False with an --allow-model, a
// profile or an agent grant that is not valid.
plain_request :: proc(req: ^Request) -> bool
Resume_Gate :: enum u8 {Proceed, Show, Refuse}
// What a reopen does with its verdict (5.4 step 5). launches is need != {} or
// plan.calls > 0. pending is a wait that nobody has answered yet.
resume_gate :: proc "contextless" (op: Operation, given: sg.Needs, verdict: sg.Verdict, launches, pending, safety: bool) -> Resume_Gate
```

`request_given` sets `.Agent` for `req.has_grant`, for `req.profile_mode` and
for `typed`. Only `execute_run` passes `typed`. A reopen passes false: typed
turns give no fresh authority there, and counting them would refuse the
grant-free safety recovery that a typed run has today.

`plain_request` is `len(req.allow_model) == 0 && !req.profile_mode &&
(!req.has_grant || fr.grant_valid(&req.grant))`. `sg.Grant` holds neither the
allowed model nor the profiles, so the seal alone would not notice them.

`kind_authority` is an exhaustive `switch` with no default, so a new kind does
not compile until its authority is decided. `.Workflow` returns no authority
here; section 7 covers it. `plan_needs` reads the counters `agents, commands,
records, plugins, containers, gits, pushes` of `fr.Plan`.

`step_modes_ok` holds the condition now repeated in `container_request_ok`,
`plugin_request_ok`, `state_request_ok`, the git block of `validate_request` and
`workflows_request_ok`: op is Run or Resume, no pause-uncertain, profile mode,
progress, snapshot, inputs, durable window, prompt or allow-model. The wrappers
keep their names (tests use them) and add only their own spelling checks:
`root_spelling_ok`, `git_paths_apart`, allowance names, and for workflows
"op is Run".

`odin/runhost/step_authority_darwin.odin`:

```odin
// Every check of the machine that must hold before a step of s.plan may start.
// Creates nothing. Sets the report on refusal. images is false for a stop.
step_preflight :: proc(s: ^Session, out: ^Report, images: bool) -> bool
// Fills s.targets, sorted: the target values of s.plan and, for a root, of all
// callees. A child looks at its own plan only and refuses a value that is not
// in Call_Tree.targets. A plan without plugin steps gives an empty list.
step_targets :: proc(s: ^Session, out: ^Report) -> bool
// False only for a child with calls: its binding holds Call_Tree.digest.
own_seal :: proc(s: ^Session) -> bool
// seal of the supplied grant with the resolved endpoint and targets.
session_seal :: proc(s: ^Session, given: sg.Needs) -> ([32]u8, bool)
// May a step of this kind start now? agent_ok is the coordinator's own check.
step_authority :: proc(s: ^Session, kind: fr.Node_Kind, step: u32, agent_ok: bool) -> bool
```

`Session` gains `authority: sg.Needs` (live, U6) and
`targets: [dynamic][32]u8` (owner: the session, allocated with `s.a`, freed in
`cleanup_session` after the pool). These fields replace `s.command.granted`,
`s.container.granted`, `s.steps.granted`, `s.plugin.granted` and the flag inside
`git_authority`. `s.calls.granted` stays: a call itself has no `Authority` bit.

`step_authority` is an exhaustive switch with no default:

| Kind | Allowed when |
| --- | --- |
| Literal, Pass, Fail, Sleep, Data | always |
| Agent | `agent_ok` (the HTTP rule in `coordinator.odin:1153` stays after it) |
| Command, Records, Plugin, Container | the bit is in `s.authority` |
| Git | `.Git` is live, and `.Git_Push` too when the step pushes |
| Workflow | `s.calls.granted` |

`dispatch_one` calls it once in place of `coordinator.odin:1146-1152`, and
passes `key` (not `key.ticket`) to `step_worker`, as the git branch does.

### 5.2 Removed

`command_fingerprint`, `container_fingerprint`, `state_fingerprint`,
`git_fingerprint`, `plugin_fingerprint`, `request_fingerprint`,
`plugin_grant_fingerprint`, `state_resume_matches`, `step_grants_match`,
`launch_grant_matches`, `container_grant_matches`, `calls_grant_ok`,
`git_grant_code`. `grant_fingerprint(has_grant, grant)` stays as a two-line
wrapper of `sg.agent_seal`, because the model, profile and progress manifests
use it for single agent grants. No caller may build a grant hash in another way.

### 5.3 Order of `execute_run`

1. Admission, catalog match, access rule: unchanged.
2. The version check of `execute.odin:520`: `denied` if
   `plan_needs(plan) - {.Agent} != {}`, otherwise `unsupported`.
3. Prompt, monitored and pause-uncertain checks: unchanged.
4. `calls_open`: loads the callees and checks the graph (section 7). It checks
   no grant, except `--workflows` exactly when the plan has calls.
5. `need := tree_need(s)`, `given := request_given(...)`,
   `sg.admit_run(need, given)`. This one gate replaces `execute.odin:547-564`
   and the gates of the branches. Typed input with anything beyond `{.Agent}`
   is `denied`.
6. Typed, profile and model checks, `refuse_access`: unchanged.
7. `step_preflight(s, out, true)`: command secrets, container endpoint, engine,
   images and secrets, state directory, git repository, plugin targets, in this
   order. The endpoint is resolved whenever `.Container in need`, also when
   `plan.containers == 0` and only a callee has a container; the engine, image
   and secret checks return early for such a root. A child resolves it only when
   its own plan has a container (section 7.3). Then `calls_preflight`.
8. `step_targets`, for every session. `session_seal` only if `own_seal(s)`. Not
   canonical: `internal_validate`. In a root with calls `calls_seal` puts the
   value in the callee file. `s.authority = need`,
   `s.calls.granted = plan.calls > 0`.
9. Durable work. `fp` starts as the seal. Model, profile, progress and typed
   values replace it exactly as today. With calls, in a root and in a child, `fp`
   is `Call_Tree.digest`, the digest of the root's callee file, which contains
   the root's seal. So only a session without calls stores its own seal.

### 5.4 Order of `execute_reopen` (resume, continue, reconcile)

1. The path until the grant gate is unchanged, plus `calls_reopen` as in the
   calls branch.
2. `need := tree_need(s)`, `given := request_given(&s.req, false)`. An
   authority in `given - need` is refused first (`denied`), whatever else holds.
3. `same_seal`, false unless `given == need` and `given != {}`. Only then
   anything is resolved:
   - `profile_on`, `model_on`, `progress_on`: today's comparison of that mode,
     unchanged, with its own checks of `allow_model`, `profile_mode` and
     `grant_valid`. These modes exist only for plans with `need == {.Agent}`.
   - otherwise, `!plain_request(&s.req)`: false.
   - otherwise resolve what the seal covers: `container_endpoint` under the rule
     of 5.3 step 7, then the plugin programs of the plan and `step_targets`. A
     failed resolution refuses with its own code and writes nothing. If
     `own_seal(s)`, `same_seal := session_seal == sealed`, where `sealed` is
     `tree.callees.grant` for a root with calls and the binding value otherwise.
     A child with calls has no own value: the digest compared in `calls_reopen`
     and the root's match cover it, so `same_seal` is true for it.
4. `verdict, live := sg.admit_resume(need, given, same_seal, safety)`.
5. `resume_gate`, the first matching rule decides:
   1. Continue: Proceed if `verdict == .Granted` and `launches`, otherwise
      Refuse. It always launches, so Stop_Only is a refusal here.
   2. Resume with a pending wait and no `safety`: Show if `given == {}` or
      `verdict == .Granted`, otherwise Refuse. This rule stands before the next
      one, because without a grant the verdict of such a run is Refused.
   3. Granted and Stop_Only: Proceed. Every other verdict: Refuse.
6. Refuse reports `verdict_code(verdict)`. Show runs `control_admit` as today,
   fills the view and returns. It writes nothing and starts nothing.
7. Proceed with Granted and `launches`: `refuse_access`, then
   `step_preflight(s, out, !safety)` for the plan, with the container sweep where
   it is today. Git and records checks run only when `!safety`.
   `s.authority = live`, `s.calls.granted = plan.calls > 0 && !safety`.
8. Proceed with Stop_Only: nothing is resolved and `s.authority` stays empty.

The base refuses a continue of a plan that launches nothing. The calls branch
admits one for a root with calls that need no authority. `launches` keeps both.

### 5.5 Options

`parse_request` strips in this order: `strip_state` (64-token buffer), catalog
options, `strip_workflows`, `strip_git`, `strip_containers`, `strip_plugins`,
`strip_commands`, then the agent options. State must be first: a request with
every option has up to 43 tokens after the run id, and 25 once the state options
are gone, which fits the other 32-token buffers.

`strip_containers` leaves `--authorize-launch` in place when one of `--claude`,
`--commands` or `--plugins` follows; `strip_plugins` when `--claude` or
`--commands` does; `strip_commands` when `--claude` does. The last one consumes
it. `--state` and `--allow-git-commit` are explicit consent themselves, as in their branches.
`--workflows` is an option of `run` only.

## 6. flowplan, flowrun and the other switches

- `flowplan.lower` runs both `check_dynamic(b)` and the git branch's
  `check_git(p, b)`. Neither replaces the other.
- `check_dynamic`: command, workflow, plugin and agents above read-only are
  writers. Two of them at a time need `writeOwnership.mode` `shared-workspace`,
  and they are refused under a read-only declaration. A records step that writes
  is refused under a read-only declaration but may run two at a time, because
  its host locks per collection. A container is no writer: it mounts no host
  directory. Git is never a worker (its own rule).
- `KIND_NAMES` keeps the base order and appends records, git, plugin, workflow.
- `diagnostic.odin`: the union of the branches' safe fields, sorted, without
  duplicates (`itemsFrom`, `writeOwnership`, `mode` occur in more than one).
- `run_caps(agent, command, workflow)`: Sleep, Data, Records, Plugin, Container
  and Git always; Workflow only with the third argument, as in its branch.
- `noderun.builtin_of` excludes every kind that is not a catalog builtin:
  Agent, Command, Data, Container, Records, Plugin, Workflow, Git.
- `odin/appscreens/flows`: `Step_Kind` gains `Records, Plugin, Workflow, Git`.
  `step_kind` maps them. `kind_title`: "Records", "Plugin", "Workflow", "Git".
  `kind_color`: Records emerald (local data, like Data); Plugin, Workflow and
  Git amber (they act, like Command).
- `web_console_node_names`: `records`, `plugin`, `workflow`, `git`.

## 7. Workflow trees

### 7.1 The frozen file

`callees` was never released, so its layout changes in place. Magic stays
`NOKOCLS1`.

```
8 magic ‖ 32 grant seal ‖ u32 max_steps ‖ u16 needs ‖ u8 count
row: u8 id length ‖ u16 needs ‖ u32 source length ‖ id ‖ source
```

`Callees.agents, commands` become `needs: u16`, and `Callee` gains
`needs: u16`. `workflowcall` imports only core, so it stores plain bits and
refuses any bit outside `NEEDS_MASK :: 0x8B98`; runhost has
`#assert(wc.NEEDS_MASK == transmute(u16)sg.ALL)`. The header needs are those of
the whole tree. The needs of a row are those of the callee **and everything
below it**. `callees_decode` also refuses a row whose needs are not a subset of
the header's, and Git_Push without Git.

`callees_seal(file: []u8, grant: [32]u8) -> bool` writes bytes 8 to 40 of an
encoded file. `calls_open` encodes with a zero value; after the preflights the
root seals once, decodes again and takes the digest.

### 7.2 Graph

Two pure additions to `odin/workflowcall/graph.odin`:

```odin
// own[k] is what node k itself needs. below[k] adds everything reachable.
// Only valid for a graph that graph_check accepted.
graph_needs :: proc(g: ^Graph, own: ^[MAX_CALLEES + 1]u16) -> (below: [MAX_CALLEES + 1]u16)
// The lowest callee that a fan-out reaches, directly or below it, and whose own
// needs contain a bit of mask. 0 when there is none.
graph_fanout_reach :: proc(g: ^Graph, own: ^[MAX_CALLEES + 1]u16, mask: u16) -> int
```

A tree with a git step at or below a fan-out call is refused with the new code
`call_git` and the callee's id, before anything exists (U11).

### 7.3 Grants of the tree

- `tree_need(s) -> sg.Needs`: a root with calls, the header needs; a child, the
  needs of its row; any other session, `plan_needs(s.plan)`.
- `calls_preflight` replaces `call_secrets`. For each callee it makes a probe
  `Session` on the heap (allocator `s.a`, the root's request, the callee's
  admitted plan, `calls.frame` nil, no descriptors), runs `refuse_access`, the
  command access check and `step_preflight(probe, out, true)` with a clone of the
  root's endpoint already in `probe.container.endpoint`, appends the probe's
  target values to the root's list, and releases the probe with
  `cleanup_session`'s own release procs. A refusal names the callee.
- On a root resume with `.Plugin` in need, the callees are admitted again from
  the frozen bytes with every declared parameter bound to `"x"` and their
  targets resolved again. Plugin ids, versions and integrity values cannot come
  from a parameter (they are literal in the grammar), so this finds the same
  set. A plugin that changed in a callee is therefore refused at the root,
  before a write.
- The child's request is `child_request`: the parent's values copied for exactly
  the bits of the row, through `sg.narrow`. `state_grant` brings `Request.links`
  with it. The repository comes with `push` only if the row has Git_Push. The
  extra `admit_bound` in `call_child` goes away.
- `Call_Tree` gains `endpoint: string` and `targets: [][32]u8`. Both borrow the
  root session (`s.container.endpoint`, `s.targets`). The root sets them after
  `step_targets`, at a run and at a resume, before the pool starts.
- Every session owns its `s.container.endpoint`, because `container_release`
  (`container_host_darwin.odin:92`) frees it for each session. So
  `container_endpoint` does this:
  1. It returns true when the session already has one. `execute_reopen` resolves
     it for the seal and `step_preflight` asks again; a second value would leak
     the first.
  2. In a child (`s.calls.frame != nil`) it clones `frame.tree.endpoint` with
     `s.a`. An empty one is `internal`, a failed clone `out_of_memory`. It never
     reads the environment, so a child cannot reach another engine. The bytes
     are those of the root, so the seal of a leaf child is the same at a resume.
  3. Otherwise it resolves as today.
- A child checks that `plan_needs(plan)` is a subset of its row and, in
  `step_targets`, that each of its target values is in `Call_Tree.targets`;
  otherwise `corrupt_validate`. This also holds for a child with calls. A row
  may contain `.Plugin` or `.Container` for a grandchild alone: such a child has
  an empty target list, resolves no endpoint and computes no seal.
- `--workflows` at a run is required exactly when the plan has calls. On a
  resume it is a usage error. A tree that needs no authority resumes without
  options, as a plan of data steps does.

## 8. Ownership and failure

- `sg.Grant` borrows. It lives on the stack of `session_seal` and never crosses
  a thread.
- `Session.targets` is owned by the session. Workers read `s.plugin.targets`
  (the resolved programs), never this list.
- Probe sessions are owned by `calls_preflight` and released on every path
  before it returns. No worker ever sees one.
- `Session.container.endpoint` is owned by its session in a root, a probe and a
  child alike, allocated with that session's `s.a` and freed once by
  `container_release`. No session ever stores a borrowed one there.
- `Call_Tree` stays owned by the root and is read-only, except for the counter
  `runs`, from the start of the pool. `Call_Tree.endpoint` and `targets` carry a
  `// lifetime:` comment: borrowed from the root session, read by children on
  worker threads. `cleanup_session` destroys the pool first, which joins every
  child, and only then frees both. `calls_release` does not free them.
- A refusal after `step_preflight` leaves no store entry. Secrets read by a
  preflight are zeroed by the existing release procs.
- A crash between any two durable writes leaves either no journal (the run id is
  free or reported as today) or a binding with the complete seal. The seal is
  computed before the first directory is made, so no crash can store a partial
  one.
- A plugin changed after the resume check is still refused by `plugin_work`,
  which resolves again.

## 9. Lean

`odin/stepgrant/proofs/StepGrant.lean`, no Mathlib, in the style of
`odin/workflowcall/proofs/CallGraph.lean`. Bytes are `List UInt8` or `Nat`
values below 256.

1. `le32_inj`: for a, b < 2^32, equal 4-byte encodings give a = b.
2. `field_split`: if `f x ++ r = f y ++ s` with both lengths < 2^32 then
   `x = y` and `r = s`.
3. `fields_inj`: the concatenation of f over a list of byte strings is
   injective, by induction.
4. `sections_inj`: a list of (kind, payload) encoded as `kind :: f payload` is
   injective.
5. `grant_inj`: the map from a canonical grant (present sections with their
   field lists, each kind at most once, ascending) to its sections is injective,
   so `encode g = encode h → g = h`.
6. `push_inj`: the one-byte push field separates the two values.
7. `forms_apart`: the preimages of the agent value (first byte 0 or 1), the
   command value and the canonical value are pairwise different. The first bytes
   are 0, 1 and 'n'; the two tags differ inside their first 17 bytes.
8. `seal_inj`: with a hypothesis `H` injective on the encoded preimages,
   `seal g = seal h → g = h` over the legacy and the canonical forms. The
   collision resistance of SHA-256 is this hypothesis and is stated, not proved.
9. `narrow_trans`: a chain of narrowings ends in a subset of the root's needs.

## 10. Quint

`odin/stepgrant/step_grants.qnt`, replayed by `odin/stepgrant/replay/main.odin`
against the production `admit_run`, `admit_resume`, `narrow` and `seal`.

State: `need` (set of the seven authorities, Git_Push only with Git), `sealed`
(the grant values at run, each authority with version 0 or 1), `live`,
`started` (authorities used by a started step), `writes` (counter), `phase`
(`New, Running, Crashed, Settled, Refused`), `child` (needs of the child, or
none), `lastWrites` and `lastCall` (inputs and verdict of the last operation,
for the replay).

Actions: `run(given)`, `start(a)`, `crash`, `resume(given, versions, safety)`,
`reconcile(given, versions)`, `call(childNeed)`, `childStart(a)`, `finish`.

Invariant `safe`, the conjunction of:
- a started step had its authority in `live`, and `live ⊆ need`;
- a run or launch happened only with `given == need` and equal versions;
- a refused operation left `writes == lastWrites`;
- after Stop_Only or a stop with a grant, `live` is empty;
- a child's authority is a subset of its parent's live authority.

Named runs (`*_run`): every pair of authorities runs and resumes; less, more and
different are each refused; only the push missing; stop without a grant; stop
with a wrong grant; crash, resume, crash, resume; a child with fewer needs;
a child that asks for more.

The replay maps version 0 or 1 to two fixed values per authority, builds the
`sg.Grant`, takes `same_seal` from comparing two production seals, and compares
verdict and live set at each step.

## 11. Acceptance tests

Expectations come from sections 4 and 5 or from the independent encoder in
section 12, never from the output of the code under test.

### 11.1 Unit

`odin/stepgrant/stepgrant_test.odin`: the literals of section 12; order of
allowances and targets does not matter after sorting; an unsorted, duplicated or
overlong value and Git_Push alone are not canonical; data for an authority that
is not given is not canonical; changing any single field of any section changes
the seal; `admit_run` and `admit_resume` over all 128 × 128 pairs (invalid push
sets skipped) against a set-based oracle written with loops over the bits, not
with `==`; `narrow`.

`odin/runhost/step_grant_test.odin`: `every_kind_names_its_authority` (a literal
table of all twelve kinds), `one_switch_decides_who_may_start`,
`base_seals_are_unchanged`, `allowance_kinds_are_pinned`,
`combined_options_fit_the_buffers` (the longest command parses, and one token
more is a usage error), `request_given_counts_every_mode` (each single option
gives its bit; a profile and typed turns give `.Agent`; nothing gives `{}`),
`only_a_plain_request_matches_a_seal` (an allowed model, a profile and an
invalid agent grant, one at a time), `resume_gate_decides_continue_and_waits` (a
literal table: continue with Granted, Stop_Only and Refused, and with nothing to
launch; a pending wait without a grant, with the right one and with a wrong one,
each with and without `safety`; reconcile with each verdict).

`odin/runhost/step_authority_darwin_test.odin`: `a_child_owns_its_endpoint`. Two
heap sessions with a `Call_Frame` share one `Call_Tree` whose endpoint belongs
to a root value. Each calls `container_endpoint` twice and `container_release`
once. The root's bytes are intact after the first release, the two clones have
other addresses, and the memory tracking of the test run reports no bad free and
no leak.

`odin/workflowcall/workflowcall_test.odin`: `graph_needs`, `graph_fanout_reach`,
the new header and row bits, a row that needs more than its header.

`odin/flowplan`: a plugin step at concurrency 2 without shared ownership; a
records write under a read-only declaration; both `check_dynamic` and
`check_git` run on one plan.

`odin/appscreens/flows/flows_test.odin`: each stored kind has a title and is
not shown as "Text".

The existing branch tests on fingerprints keep their names and their claims
("covers every field", "old fingerprints are unchanged"). They build an
`sg.Grant` and call `sg.seal`.

### 11.2 Process: `tests/step_combinations/check.py`

It loads the helpers of the existing checks with importlib: `Home` and
`recorder` (command_steps), the fake engine (container_steps), `install`
(plugin_steps), `Repo` (git_steps), `Box` (state_steps), `Tree`
(workflow_calls). All homes, stores, repositories and sockets are private.

`KINDS` is a table with one row per kind: node fragment, options, need bits, and
one *different* value per authority (another directory, endpoint, allowance,
repository, plugin content, or agent model). Rows: agent, command, sleep, data,
records, plugin, container, git (commit), push, workflow (a child with one
literal). `CASES` is every unordered pair of these ten rows, 45 pairs. The pair
git and push is a commit followed by its push under one repository.

For each pair, with a literal expected need set written in the table:

1. `run` with the exact options succeeds. The stored seal is the value of
   `vectors.py` for that pair. It is read from the binding, and for a pair with
   `workflow` from bytes 8 to 40 of the root's `callees` file. There the binding
   holds the SHA-256 of that file, and the binding of the literal child holds
   the value for "none".
2. Each needed option removed: `denied` (`push_denied` for push only), store
   absent.
3. Each foreign option added: `denied`, store absent.
4. Cut at `after_dispatch:2`, then resume with one less, one more and one
   different: refused, and the snapshot of the store is byte-equal.
5. The right resume completes. Each effect happened once, by the marks that the
   fakes write.
6. Cut again with a short deadline, wait until it passed, resume without
   options: settled, no effect started.

Further cases:

- All authorities in one plan.
- A nested tree. The root needs everything and calls `middle` and `leaf`.
  `middle` has a records and an agent step and calls `grand`, which has an agent
  step only. `leaf` has a records and an agent step and no call. The bindings of
  `leaf` and `grand` hold the values of `vectors.py` for records + agent and for
  agent. The binding of `middle` holds the SHA-256 of the root's `callees` file,
  as the root's own binding does. The needs of the rows in that file are the
  literal bits of records + agent, records + agent, and agent.
- A root with only a data step and a call, whose callee calls a grandchild with
  a plugin and a container step. It runs, is cut in the grandchild and resumes.
  Another endpoint at the resume is refused at the root, with nothing written.
- Two children with a container step at the same time below one fan-out, then a
  container step of the root. All three use the same engine socket.
- A plain agent run cut after a dispatch and resumed with the right grant plus
  `--allow-model M`, and with a profile instead of the grant: both `denied`, the
  store byte-equal.
- A question run with an agent step: `resume` without a grant shows the pending
  question again, with a wrong grant it is `denied`; after the deadline
  `continue` without a grant is `denied`. The store is byte-equal each time.
  Then `resume` without a grant settles the run.
- `call_git` for a git callee below a fan-out, direct and one level deeper.
- A plugin changed in a grandchild, refused at the root resume with nothing
  written.
- A callee with a missing secret, missing image or missing plugin, refused at
  the run.
- Stores of the base binary (agent only, command only, both) resumed by the new
  one with every old file byte-equal.

The base binary comes from the way `tests/command_steps/check.py` (`base_binary`)
builds it, with the base commit of this slice.

### 11.3 Mutation controls: `tests/step_combinations/mutations.py`

Same form as `tests/container_steps/mutations.py`: a staged copy, the unedited
copy passes first, each old text occurs exactly once, and each control must fail
for its stated reason.

| Id | Edit | Must fail |
| --- | --- | --- |
| U1 | `seal` leaves out the Git section | literals; pair command+git resumed with another repository |
| U2 | `given == need` becomes `need <= given` in `admit_run` | "one more" cases |
| U3 | `admit_resume` ignores `same_seal` | "one different" cases |
| U4 | the legacy form is used for no given set | `base_seals_are_unchanged` |
| U5 | `child_request` passes the root's needs instead of the row's | the nested tree: `admit_run` of `middle` and `leaf` refuses the wider grant, so the run that must succeed fails |
| U6 | `step_authority` returns true for Git | `one_switch_decides_who_may_start` |
| U7 | callee targets are not added | plugin changed in a grandchild |
| U8 | `graph_fanout_reach` looks only at direct calls | `call_git` one level deeper |
| U9 | Stop_Only keeps `need` as live | the Quint replay |
| U10 | `plain_request` leaves out `allow_model` | `only_a_plain_request_matches_a_seal`; the agent run resumed with `--allow-model` |
| U11 | the continue rule of `resume_gate` accepts Stop_Only | `resume_gate_decides_continue_and_waits` |
| U12 | the pending rule of `resume_gate` is removed | `resume_gate_decides_continue_and_waits`; the question shown again |
| U13 | `container_endpoint` of a child borrows instead of cloning | `a_child_owns_its_endpoint` |
| U14 | the root resolves the endpoint only if `plan.containers > 0` | the container only in a grandchild |

The controls of the branch checks whose text moves are aimed at the new place
with the same claim: container M4, M6 and M6-run; state M2, M7 and M11; git M2,
M3 and M9; plugin M1, M2 and M8; calls M5, M7 and M9. None is dropped.

## 12. Independent vectors

`tests/step_combinations/vectors.py` starts from this encoder, which shares
nothing with the Odin code:

```python
import hashlib, struct
H = lambda b: hashlib.sha256(b).digest()
f = lambda b: struct.pack("<I", len(b)) + b
def agent(fields): return H(b"\0") if fields is None else H(b"\1" + b"".join(map(f, fields)))
def command(d, fields): return H(b"noko-command-grant-1" + f(d) + agent(fields))
def target(i, d): return H(b"noko-step-target-1" + f(i) + d)
def canonical(sections):  # [(kind, [field, ...])]
    return H(b"noko-step-grant-1" + b"".join(
        bytes([k]) + f(b"".join(map(f, fields))) for k, fields in sorted(sections)))
```

Values used below: agent `/bin/agent`, `/w`, `/h`, `m`; command `/c`; records
`/st` with allowances (0, `a`) and (1, `b`); plugin `/p` with targets
(`acme/demo`, 32 × `11`) and (`mail/send`, 32 × `22`); container
`unix:///a.sock`; git `/r`.

Target values: `acme/demo`
`48d58b21dbbee7ceb8b98cb497da100e8793e7f00eed66ade8d7d797ca7653f7`, `mail/send`
`cfea63804bf60d578f233295a345d9a49f52a114189ccdf24841bb74a1f739fc`.

| Given | Seal |
| --- | --- |
| none | `6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d` |
| agent | `6776046fe4b19dba890deb6542772f2f9f0a54d6845a3cb5e20ea84004845d23` |
| agent + command | `3c624cd8619e4c9d97560f813b5e2b6a52da36587f6828300a8f6a0812c3830d` |
| agent + records | `561c58622ad393d6269b490a049bc3aa38f9a10fbf4eaf3340abfe7323ab1118` |
| agent + plugin | `04117dbfdea301847f48f1762eea3e398e03fc3e6bc1a209f76e1ca04784892b` |
| agent + container | `afd2d05faa51f733b5f93c702cb2517d488868afc60d30db85702ce1c93305d6` |
| agent + git | `dcb1a5bc02357621a2c5f79e50966166a30e8e199e010bf7ce4da4744846ceb7` |
| agent + push | `99b8901bd1f2bc84657b3c118429a63aec1fe070abd855f98bc50150c2fe4fdb` |
| command | `e0ae855fd06d0d3786dcb4bb95d91be46e9beb0f175df8656c50708f37b1b659` |
| command + records | `dc3c8e3e1e53cf2c15d8374efb3167fe037cec8b9e67c44190f654336efed04f` |
| command + plugin | `59533068db2836dff55a662668e9baebc9f01e8548925a327443609810fd435d` |
| command + container | `eb28749359cda148460d9d5c8b2806a06e1ae3fdbbfa258a4f6b36f79ab2b012` |
| command + git | `3983ce101d3847d2bba0b32903d1efa9364b922ab4f22e20543be8f815f22768` |
| command + push | `2799cccfa2c7ff696d40693a3bf5534a23a739e055f7cdd3881bc11324ba1c0e` |
| records | `0b13e81d47966c4d79b1fc84b4968259cd71423d1ff80dd3d809f3e5d773a4b8` |
| records + plugin | `99becda215d60d136613f5f156b45f66c363ec43dcff99d255aa71b1712257f5` |
| records + container | `9532c6a269f3482c15c898f9a994d03cb98cc3d08677d32d24def2de62299049` |
| records + git | `a89011365ebf8c0c73c6c3bf32890b45f23b08fbcb1bd6207b44d8725581da07` |
| records + push | `397e7fde9d84d6d25a30813c5a923946ea3892a60aecba9ec74601d3f019a146` |
| plugin | `c413e096dcfef5a78c8a595af03a7c821acf9fc53f6be1777c41f2cecaed4690` |
| plugin + container | `7d5daff5252d6d176cc00f89715f8c93e8b1b3e472ea4e124939e3228676f542` |
| plugin + git | `1793e5861e1615f380c6ba93b56637edfe212ba4cade90be6fa9903ecf731eb5` |
| plugin + push | `19131ab3c8b9d3304ac0c70a2373af5418e0523dcedf412d8a374eb6b5f93e56` |
| container | `3443112927600ce5fb530ba050f9e3897c8b4b75bbd71e02dbe8b84ce8d96212` |
| container + git | `23df79d54fd219cd2c669fedcb08a51e71fdde3c77e8d2e719669d99b39618cb` |
| container + push | `825856dec23c2553f42eabb5d3de0fc77e68a9ba518f564742812765bc37a494` |
| git | `80612c73d17f54b0b7ce1b4d27ddc1e7c7e09caf3198a03de8639d4c06a2b8bf` |
| push | `869343f316b795ed8702b04f55d1e69464045e3e7a8ba6da998b1ab9ada5a9d2` |
| all | `128a8c0c835538ecfcde597382c566000dc01134f33934022483f29aac28f97a` |

`push` is git with the push permission. `all` is every authority with push.
The first three rows and `command` are the base's own format.

## 13. Changes to the branch designs

- State, git, plugin, container: the paragraph on the fingerprint is replaced by
  a pointer to section 4. Their options, refusal codes and step rules stay.
- Workflow calls: the callee file layout, the grants of a child and the consent
  rule are those of section 7. New refusal `call_git`.
- `noko-command-steps.md`: the merged list of kinds. Its fingerprint stays.

## 14. Package boundaries

| Package | May import | Must not import |
| --- | --- | --- |
| `odin/stepgrant` | core | every `odin/` package, vendor |
| `odin/workflowcall` | core | as in its branch |
| `odin/runhost` | `stepgrant` (new), all packages of the branches | `odin/cmd`, `vendor/raven` |
| `odin/flowplan` | `datastep`, `statestep`, `cachepolicy` | `stepgrant`, `workflowcall`, `gitstep`, `pluginexec`, `flowrun`, `runhost` |

`ODIN-PACKAGES.md` gains the row of `stepgrant` beside the rows the plugin
branch adds.

## 15. Files

Add: `odin/stepgrant/{grant,admit,stepgrant_test}.odin`,
`odin/stepgrant/step_grants.qnt`, `odin/stepgrant/replay/main.odin`,
`odin/stepgrant/proofs/StepGrant.lean`,
`odin/runhost/{step_grant,step_authority_darwin,step_grant_test,
step_authority_darwin_test}.odin`,
`tests/step_combinations/{check,vectors,mutations,names}.py`, and every file the
branches add.

Change beyond the merge: `odin/runhost/{pure,command_grant,container_grant,
container_host_darwin,records_grant,git_grant,git_host_darwin,plugin_grant,
plugin_host_darwin,workflow_grant,call_tree_darwin,call_host_darwin,coordinator,
execute,parse,types,step_host_darwin}.odin` and their tests,
`odin/runhost/plugin_replay/main.odin`, `odin/workflowcall/{callees,graph}.odin`,
`odin/flowplan/{dynamic,kinds,diagnostic}.odin`,
`odin/appscreens/flows/{flows,graph,canvas_view}.odin`, the mutation and name
tables of the branch checks, `ODIN-PACKAGES.md`, `mise.toml`.

`execute.odin` has 1833 lines already. It must not be longer after this slice
than after the plain merge: the gates move out into the two new files.

## 16. The mise task

Placed after `verify:workflow-calls`. `verify:step-combinations` and the
branches' own tasks are added to `depends` of `[tasks.test]`.

```toml
[tasks."verify:step-combinations"]
description = "All step kinds in one plan: one canonical grant with proof, Quint model with production replay, every pair of kinds run, refused, cut and resumed, call trees and mutation controls"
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
python -B "$deps" odin/stepgrant --forbid vendor --forbid odin/statestep --forbid odin/workflowcall --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/workflowcall --forbid vendor --forbid odin/stepgrant --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/flowplan --forbid odin/stepgrant --forbid odin/workflowcall --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/stepgrant --require odin/workflowcall --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in stepgrant workflowcall flowplan flowplan/local noderun; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  fixture=$(mktemp -d "$work/$mode/runhost.XXXXXXXX")
  mkdir "$fixture/.raven"
  names=$(python -B tests/step_combinations/names.py runhost 9)
  out=$(cd "$fixture" && odin test "$here/odin/runhost" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/runhost-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 9 tests?"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,stepgrant,workflowcall,flowrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
.raven/raven lean prove odin/stepgrant/proofs/StepGrant.lean
model=odin/stepgrant/step_grants.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/stepgrant/replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/step_combinations/check.py pure "$scratch"
python -B tests/step_combinations/check.py records "$work/none/driver" "$scratch"
python -B tests/step_combinations/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/step_combinations/check.py process "$work/speed/driver" "$scratch"
fi
python -B tests/step_combinations/check.py noko "$check_noko" "$scratch"
python -B tests/step_combinations/mutations.py "$scratch/mutations"
'''
```

`check.py` verbs: `pure` checks `vectors.py` against the table of section 12;
`records` the base stores; `process` the pair table and the tree cases on the
driver; `noko` the pair table without cut points on the real binary.

The app test `odin/appscreens/flows` runs in its existing task.

## 17. Gekko gaps

None. The slice adds four values to existing switches of the flows screen and
uses the colours that are there.

## 18. Implementation instructions

Work in the checkout. No commit, push, stash, reset or branch change. During the
build-free phase only `odin check` and `typecheck.py` run; everything else is
written and listed as NOT RUN in `notes/implementation.md`.

1. Run `git status`. It must be clean apart from this document.
2. Merge state:
   `git diff 9b6f091c003b09ae7ef76bc98b7a0dd85127aa21..integration/noko-state-steps | git apply --3way`.
   Conflicts: mise.toml; cmd/noko/web_console_darwin;
   flowplan/{diagnostic,graph,kinds,local/view,plan}; flowrun/{kinds,plan};
   nodecatalog/catalog; noderun/plan; planhost/planhost;
   runhost/{coordinator,execute,main_darwin,parse,types}. The base side is the
   later one (dynamic fan-out and containers); keep both sides' meaning. Then
   `git add` the resolved files, so the next `--3way` applies.
3. Merge git the same way from the same start. More conflicts:
   flowrun/kinds_test, planhost/cli/kind_views, runhost/step_host_darwin. Take
   `step_worker(..., key: rs.Key)` and change the state arm to `key.ticket`.
   Remove the comment that 7 to 10 are reserved.
4. Merge plugin the same way. More conflicts: ODIN-PACKAGES.md,
   cmd/noko/main.odin, runhost/tests/driver/main.odin. Take its
   `step_authority` name; its body is replaced in step 9.
5. Merge calls: start `5bb4574ca338ac2d722b1bfe825b0a6a620e38cd`, branch
   `integration/noko-workflow-calls`. More conflicts:
   docs/migration/noko-command-steps.md, runhost/report.odin.
6. In all switches and tables apply section 6. In mise.toml keep every task of
   every branch whole; the trial showed that `verify:*-steps` bodies are easily
   interleaved, so compare each with `git show <branch>:./mise.toml`.
7. Check that no conflict marker is left (`git grep -nE '^(<<<<<<<|=======|>>>>>>>)'`),
   that `git diff --name-status` of each branch is covered, and write the list
   of all 232 branch files with their outcome in `notes/implementation.md`.
   (65 state, 52 git, 67 plugin, 48 calls; shared files occur more than once.)
8. Write `odin/stepgrant` with its tests, literals from section 12.
9. Write `runhost/step_grant.odin` and `step_authority_darwin.odin`. Replace the
   gates of `execute_run` (5.3) and `execute_reopen` (5.4), the authority lines
   of the coordinator, and the granted flags. Delete everything in 5.2. Keep the
   order of 5.4 step 5 in `resume_gate` and nowhere else, and rewrite
   `container_endpoint` as in 7.3 before a child may use it.
10. Parse order and the `--authorize-launch` rule (5.5).
11. `workflowcall`: layout, `callees_seal`, `graph_needs`,
    `graph_fanout_reach`. Then `call_tree_darwin.odin` and
    `call_host_darwin.odin` as in section 7.
12. Move the branches' fingerprint tests to `sg.seal`, keeping names and counts
    in each `names.py`. Update `runhost/plugin_replay/main.odin`.
13. App, web console, catalog, noderun switches.
14. Write the Quint model, its replay and the Lean file.
15. Write `tests/step_combinations` and re-aim the listed branch controls. For
    each control check with a text search that its old text occurs once.
16. Add the mise task, the `[tasks.test]` entries (this task and the tasks the
    branches add), `ODIN-PACKAGES.md` and the notes of section 13.
17. Add the new package to the boundary lines of the branch tasks:
    `odin/runhost --require odin/stepgrant`.
18. Run `odin check` on every changed package with `-vet` (libraries with
    `-no-entry-point`), then `typecheck.py`, then the memory safety checker
    against the base. Repair, or explain with `// safety:`.
19. Search once more for `fingerprint(`, `.granted` and `sha2` in
    `odin/runhost`. What is left must be `grant_fingerprint`, `s.calls.granted`
    and hashes that are not grants.
20. In `notes/implementation.md` list every test, model, proof and control as
    NOT RUN, with what most likely needs attention: the cut points of
    combinations with a container, the 64-token parse path, Lean step 5, and the
    timing of the pair table (45 pairs; run them three at a time as the calls
    check does).

One pass covers steps 1 to 20. If it cannot be finished, the order above leaves
a working tree at the end of steps 7, 13 and 18.

## 19. Left open

- **A child's container after a stop without a grant.** The root is settled and
  a container of a child may stay. It carries the label `noko.run=RUN` and can be
  removed by it. This is the known case of `noko-container-steps.md` section
  10.1, now also through a call.
- **Engine and secrets of callees at a resume.** The root resume checks its own
  plan and the plugin targets of all callees. An engine or secret that vanished
  meanwhile is found when the child is reopened and fails that step; it cannot
  widen any authority.
- **Catalog and app definitions.** `definition_caps` still admits no gated kind,
  so the flows screen cannot open such a plan from the catalog. The switches are
  ready; the capability is a separate decision.
- **Reruns and maintenance** of versioned runs stay unsupported, as in the base.
- The open items of the four branch documents stay open.
- Everything in sections 9 to 11 is unproved and unrun until the later pass.

## Implementation status (2026-12-26)

Sections 4 to 16 are written. Only `odin check`, the type check over packages and tests and the memory safety
rules ran. No test, Quint model, replay, Lean proof, process check, mutation control or mise task has been built
or run, so every acceptance claim of section 11 stays open. Deviations from the design:

* `Needs` is not the stored mask: the compiler numbers a `bit_set` from its lowest value, so `stepgrant.bits`
  and `from_bits` convert.
* `Verdict` lists `Refused` first, so the zero value refuses.
* The process checks cut after the first dispatch (`after_dispatch:1`), not the second: a dispatched command
  or plugin that is not repeatable ends as ambiguous instead of completing.
* `statestep/host` `Route_Link.with` takes criteria and instruction, which the base's routine offer needs.
