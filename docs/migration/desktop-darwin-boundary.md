# Darwin desktop bindings

Design only. Apply [I9 and the source rule](noko-app-shell.md) together.
Checks must stay invisible. Every file under every `odin/app*` directory
and `odin/cmd/noko-app`, including tests and comments, must pass the
unchanged `tests/app_shell/check.py::source`. Keep all forbidden strings,
the file count guard and all three required calls. Only
`odin/appshell/desk_darwin.odin` begins accessory mode, attaches the status
item and calls the resident loop. No alternate entry, activation from
initialization, conditional exclusion, spelling trick or exception.

## Ownership and import direction

Use one Darwin backend `odin/macdesk` for the missing native operations and
one independent Darwin test utility `tests/native_completion/testbirth`.
The former owns AppKit objects and the AuthenticationServices delegate.
The latter observes only its own process. Neither imports the other.

* `cmd/noko-app/main_darwin.odin` still passes `appshell.native_desk()` to
  `shell_create`. Keep attach/update/detach/poll, pump and last result,
  run, the Noko 1380 × 840 activating config and all Desk composition in
  `desk_darwin.odin`. Construction only fills a value. In particular
  `tests/app_instances/driver/desktop_runtime.odin` can still read its config
  without invoking native operations.
* `appshell -> macdesk -> window, serviceclient, authusers, webauth` plus
  standard and system bindings. Use the existing
  `../../vendor/emaki/odin/gekko/window` import in both packages and keep
  all other Gekko imports through that same Emaki tree. No second class
  registry. Keep Gekko's window and status APIs. No repository panel or
  assertion implementation with these semantics was found outside the desk.
  `desktopapp` already imports shell and screens, so importing it back
  would cycle. `darwinfs` owns filesystem operations. Neither is a UI leaf.
  No backend dependency on app packages, commands, worker hosts or fixtures.
* Keep Desk, Passkey_Desk, View, Shell, selection checks, screen events,
  service lifetimes and fake injection in their current owners. Screens
  and drivers continue to import shell. No new backend imports in model,
  service, decisions, replay, CLI or protocol owners. Headless decisions
  and the birth probe need no GUI. Existing shell consumers still compile
  Gekko and the native binding. I9 constrains execution even in those
  binaries. No check invokes a real Desk effect, modal, entitlement probe
  or authenticator.

## Production migration

All backend files are Darwin-only. Public declarations below use Odin
signatures. `sc` is the existing serviceclient package. Keep ordinary Odin
calling convention for Desk slots. The unused user argument is the existing
injection ABI and conveys no native handle.

```odin
Author_Panel :: struct {
    title, message, accept, text: string,
    limit: int,
    editable: bool,
}
Connection_Field :: struct {
    label: string,
    bytes: [267]u8,
    n: int,
}
Path_Kind :: enum u8 {Invalid, File, Folder}
choose_path :: proc(kind: Path_Kind, a: mem.Allocator) -> (string, bool)
author_panel :: proc(user: rawptr, request: Author_Panel, a: mem.Allocator) -> (string, bool)
connection_input :: proc(user: rawptr, w: ^window.Window, fields: []Connection_Field) -> bool
passkey_available :: proc(user: rawptr, w: ^window.Window, origin: string) -> bool
passkey_start :: proc(user: rawptr, w: ^window.Window, input: ^sc.Passkey_Request) -> u64
passkey_ready :: proc(user: rawptr, ticket: u64) -> bool
passkey_take :: proc(user: rawptr, ticket: u64, out: ^sc.Assertion) -> (sc.Error, bool)
passkey_cancel :: proc(user: rawptr, ticket: u64)
```

Move the two structs verbatim. In `appshell/authoring.odin` and
`appshell/connections_darwin.odin` respectively use true aliases
`Author_Panel :: macdesk.Author_Panel` and
`Connection_Field :: macdesk.Connection_Field`. Keep
`desktop_darwin.odin::File_Purpose` and its u8 order in shell. Settings'
private Connection_Field enum still indexes its Connection_Form of shell
cells. No distinct types, layout casts, duplicate buffers at the boundary
or translation of service errors. Leave sc.Passkey_Request (origin, challenge
and monotonic deadline), sc.Assertion (five bounded arrays and lengths)
and sc.Error with their existing owner.

1. In `appshell/desk_darwin.odin` keep the private file-purpose filter
   (.Definition and .Agent_Executable only) mapping to .File, and map
   author_folder to .Folder. Reject any other path kind. Bind author_panel
   and connection_input directly from macdesk. Move the panel implementations
   and their file-private lookup, string and release helpers to
   `macdesk/panels_darwin.odin`.
2. Move the native form from `appshell/desk_connections_darwin.odin` to
   `macdesk/form_darwin.odin`. Move its System pthread_main_np binding,
   object type, getClass and contextless string construction shared with
   passkeys to private `macdesk/objects_darwin.odin`. Preserve the non-null
   source for zero-length strings. Keep panel lookUpClass and string
   helpers file-private and separate. Remove the superseded shell form file.
3. Move the complete native provider from `appshell/desk_passkey_darwin.odin`
   to `macdesk/passkey_darwin.odin`, including framework linkage, checks,
   class registration, callbacks, singleton and retirement. Preserve
   [the delivery availability requirement](desktopdelivery.md) by keeping
   the shell's private `native_passkey_available :: macdesk.passkey_available`
   binding in the original passkey file alongside the private typed
   `Passkey_Desk` table mapping available to that binding and start, ready,
   take and cancel directly to their macdesk counterparts. Install that
   table in native_desk. Start reuses the very same availability procedure.
   There is one implementation and no forwarding procedure per selector.

Only operation-level types cross the boundary. Make foreign declarations,
selectors, class helpers, the busy flag, ticket storage, callback functions
and raw objects private. Keep the original ABI widths and method encodings.
No arbitrary message dispatch, exposed native pointer, registration on
import, second delegate or new thread.

## Behavior to preserve

**Panels.** On the existing main-thread call stack use a scoped autorelease
pool per modal. Balance every owned allocation on every exit before drain.
Borrow request strings only during the call. Keep the single-selection
NSOpenPanel flags for files versus directories, no alias resolution,
directory creation or packages as directories. Require response 1, a file
URL, absent host or UTF-8 empty/localhost host and nonnil absolute filesystem
representation of 1–1023 bytes. Clone with a. Keep view_choose_file's
independent path and NUL checks. Preserve the alert title, message, accept
and Cancel order and response 1000. Zero limit confirms without an editor.
Otherwise reject excessive initial bytes, preserve the 560 × 250 scroll
view and 530 × 250 plain text view, vertical scrolling, editability and
disabled automatic substitutions and correction. Read-only acceptance and
confirmation return empty,true. For edits copy exactly 1..limit UTF-8
bytes by measured length into a before drain. Preserve each nil check,
cancel and allocation failure as empty,false. No temporary or framework
borrow escapes. Caller deletes successful nonempty results with a.
Keep view_author_folder, view_author_panel and panel_result including
rechecking presentation and freeing rejected results after nested turns.
Preserve desktopapp catalog, definition, grant and workspace callers.

**Form.** Check main thread before touching window or shared state, require
a window and native window, reject reentry and counts outside 1..11.
Hold the one busy flag through modal cleanup and reset by defer even on
failure. Preserve all copy, geometry, label order, first responder, tab
cycle and Review/Cancel order. Borrow cells for one call. Check each
initial n in 0..267. Keep the pool, alert, pane and subview ownership,
including releasing each editor after the pane retains it. Only response
1000 proceeds. Stage all outputs in the local eleven cells. Require each
UTF-8 pointer, byte length at most 267, C string length equal to measured
length and no CR/LF. Empty values remain possible. Publish bytes and n
together only after every field passes. Preserve labels and leave the
entire input unchanged on refusal. No login, parsing or persistence here.

**Passkeys.** Preserve [native enrollment](native-completion.md) and
[selection ownership](desktop-runtime-interface.md). Settings continues
to gate the offer through the actual Desk. Require the main thread, live
native window, sc.canonical_origin, wa.rp_id_of, dotted non-localhost RP
and exactly HTTPS plus RP without a port. Require provider and controller
classes, cancel support, required verification symbol and the running
task's associated-domains array containing exactly the matching
`webcredentials:` entry. Keep bounded construction and release the task,
key, copied value and comparison string on all acquired paths. Platform
association remains independently required. No profile, package plan or
test result grants availability.

* Start returns zero off-main, while occupied, at counter exhaustion,
  on expired deadline, failed availability or any delegate/setup failure.
  Preserve the process-lived NokoPasskeyDelegate, both protocols, all three
  method registrations and disposal of incomplete unregistered classes.
  Borrow input only during start. Copy challenge into NSData, use the
  platform provider with required verification, release temporary owned
  RP and provider, retain the native anchor and own the initialized
  controller. Increment next once, publish ticket and controller before
  installing delegate and presentation provider and performing requests.
* Each C callback restores runtime.default_context() before Odin work.
  Only main-thread matching controller gets the anchor. Ignore foreign,
  nil, late and duplicate completions. Require the platform assertion
  class. Copy original credential ID, client JSON, authenticator data,
  signature and user ID with existing capacity checks before narrowing.
  Require nonempty ID, client and signature, at least 37 authenticator
  bytes and exact handle size. Malformed success completes Unavailable.
  Error 1001 completes Denied, others Unavailable. Publish ready last.
* Ready requires main thread and matching nonzero ticket. Take off-main
  or with wrong/zero ticket yields (.Stale,true), pending yields
  (.Unavailable,false), neither retires nor writes out. Completed take
  copies only on .None, retires without cancel and returns (error,true).
  Caller owns and wipes its copy. Cancel only retires a matching nonzero
  main-thread ticket. Clear ticket, ready, controller and anchor and
  explicitly zero the internal assertion before detaching both callbacks,
  optionally cancelling and releasing controller and anchor once. Preserve
  next and delegate. No callback holds a View, shell or worker pointer.
* Keep shell ticket and screen serial distinct. Preserve active screen,
  current selection and callback checks before start, recheck after start,
  ready delivery, take and cancel on invalidation, hide and teardown.
  Keep Settings offer/answer, polling, deadlines, discard and wipe paths,
  worker synchronization, owner retention and shutdown joins unchanged.

## Independent journey evidence

In `odin/appscreens/settings/connections_journey_darwin_test.odin` retain
both test and Darwin constraints and the POSIX import. Replace only the
Darwin import and inline BSDINFO read in connection_test_submit with
`../../../tests/native_completion/testbirth`. Like
`odin/specialisthost/testfds`, use an ordinary Darwin source in a utility
imported exclusively by tests. Its entire API in `birth_darwin.odin` is

```odin
Birth :: struct {pid: posix.pid_t, sec, usec: u64}
current :: proc() -> (Birth, bool)
```

Read posix.getpid() and darwin.proc_pidinfo for that PID with .BSDINFO,
argument zero and a local darwin.proc_bsdinfo. Require the exact structure
size and nonzero pbi_start_tvsec. Return {},false on failure. Return PID,
pbi_start_tvsec and pbi_start_tvusec verbatim on success, including zero
microseconds. No caching, clock substitute, arithmetic or guessed wire
values. Only POSIX and Darwin imports. serviceclient.process_pin and Pin
are private peer checks with additional UID, PID and microsecond policy.
Keep them independent. Worker birth combines units and the app generation
reader belongs to main. Neither supplies this test contract.

Require testing.expect on success and nonzero seconds before the loop,
return false on failure. Use the same observation's pid, sec, usec as the
three decimal arguments after launch.port in both execute-v1 submissions.
Keep run 7, stale then current revision, saved binding, token, byte limits,
pipe handling, child wait and all outcome and unchanged-store assertions.
Keep the separate auth PID assignment. No production dependency on testbirth.

## Acceptance still open

The coordinator owns execution. This document records no passing gate.

1. Compare before/after direct imports and compiler dependency reports via
   the package-design deps.py helper for shell, decide, Settings, app entry,
   model, service and CLI, plus both new packages after extraction. Preserve
   every existing mise require/forbid constraint and toolchain setting.
   Require macdesk through shell in the app and Settings, forbid the reverse
   edge, and show no new backend edge in headless owners. Inspect production
   and test source lists separately, including the CLI-defined Settings test
   build. A report including test files alone cannot establish product
   linkage. Check linked framework dependencies separately and confirm a
   single Gekko tree and no test probe in shipped inputs.
2. Include all new files in clean and sparse source copies, dependency
   reports, fixture trees, compiler input inventories and invalidation keys
   according to the consuming build. Copy macdesk with shell and testbirth
   with Settings test sources even when the journey is unregistered.
   Preserve relative paths and prepared dependencies. Reconcile actual
   exported source lists with desktop delivery and image source custody,
   retaining pinned build argv and independent expectations. Report any
   missing edge, stale manifest or blocked gate separately. Do not adjust
   validation tools, pins, schedules or expected counts to obtain success.
3. Type-check and vet the new packages explicitly and all affected consumers
   including the external Desk assignments. Use normal check modes, nil,
   uninitialized and atomic vetting, fatal bad memory on tests, safety,
   package and check-mode gates. Retain allocation failure and sanitizer
   coverage for callback and memory ownership. Review every native early
   return, retain and deferred release against the old implementation.
   Fake Desk results establish shell behavior only. They cannot establish
   real UI presentation, association or callback execution.
4. Keep the unchanged source scan, app-shell, runs, instances, workflows,
   topics, timeline and operations gates, drivers, pixels, mutation controls,
   proofs and replays. Keep selection_change_retires_picker_and_async_passkey,
   flows and instances fake panels, native authoring, catalog and managed
   offscreen journeys. Preserve the normal Settings suite and separately
   require the one settings_screen.native_connections_mounted_journey with
   NOKO_NATIVE_CONNECTIONS_TEST_CLI bound to the actual test CLI as in
   tests/native_completion/check.sh. Keep isolated peers, fake Desk and test
   authenticator, origin, cancellation, profile switch, stale callback,
   identity and persistence assertions. No visible desktop or live accounts.
   Record commit, commands, final exits and complete log paths. Missing,
   truncated or failed evidence leaves the gate open. Full integration
   remains for stage 4.
5. This change relocates existing operations without changing transitions,
   exact calculations or bounds. No additional formal artifact is proposed.
   If implementation requires a new or changed state machine, stop for a
   reviewed invariant, Quint simulation, checking and production replay.
   A new verified exact algorithm requires its Lean theorem before code and
   proof and consumer evidence afterward. Preserve all prior obligations.
