#+build darwin
package instances_screen

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import app "../../appmodel"
import service "../../appservice"
import approot "../../approot"
import jobs "../../desktopjobs"
import execution "../../instanceexecution"
import local "../../instanceexecution/local"
import instances "../../instances"

@(private = "file")
WITNESS :: "tests/deskproof/private/instances/review_authorize_darwin_test.odin"

@(private = "file")
PLAN :: `{"format":"noko-local-v1","id":"daily","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
CHANGED_PLAN :: `{"format":"noko-local-v1","id":"daily","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"changed"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
observe_field :: proc(t: ^testing.T, scenario: string, step: int, field: string, actual, expected: $T) -> bool {
	return testing.expectf(t, actual == expected, "%s/%s step=%d field=%s expected=%v actual=%v",
		WITNESS, scenario, step, field, expected, actual)
}

@(private = "file")
Case :: enum {
	Affirm_Run, Affirm_Reload, Selection_Denied,
	Choice_Mode, Choice_Catalog, Choice_Instance, Choice_Next_Session,
	Choice_Active_Sessions, Choice_Active_Count, Choice_Preview, Choice_Operation, Choice_Grant,
	Selected, Access, Count, Steps, Deadline, Grant_Paths, Legacy_Effort, Models,
	Workdir, Definition, Executables, Homes, Profiles, Default_Profile, Profile_Mode,
	Invalid_Mode, Missing_Reload_Operand, Invalid_Run_Operand, Unterminated_Payload,
	Missing_Selection, Missing_Launch,
}

@(private = "file")
Probe :: struct {
	t: ^testing.T,
	scenario: string,
	stamp, selected_stamp: app.Desktop_Stamp,
	deny: bool,
	selections, launches: int,
	// Borrowed for the synchronous selection and launch callbacks.
	args: []string,
	ticket: u64,
	key: app.Desktop_Key,
	choice: app.Desktop_Choice,
	signal: ^service.Signal,
}

@(private = "file")
observe_stamp :: proc(user: rawptr) -> app.Desktop_Stamp {
	return (^Probe)(user).stamp
}

@(private = "file")
select_for_test :: proc(user: rawptr, stamp: app.Desktop_Stamp, ctx: rawptr, commit: app.Desktop_Commit) -> bool {
	probe := (^Probe)(user)
	probe.selections += 1
	probe.selected_stamp = stamp
	return !probe.deny && stamp == probe.stamp && commit(ctx)
}

@(private = "file")
count_launch :: proc(user: rawptr, admission: app.Desktop_Admission, signal: ^service.Signal) -> app.Desktop_Outcome {
	probe := (^Probe)((^jobs.Jobs)(user).authority.user)
	probe.launches += 1
	observe_field(probe.t, probe.scenario, 3, "admission.ticket", admission.ticket, probe.ticket)
	observe_field(probe.t, probe.scenario, 3, "admission.key", admission.key, probe.key)
	observe_field(probe.t, probe.scenario, 3, "admission.choice", admission.choice, probe.choice)
	observe_field(probe.t, probe.scenario, 3, "admission.config_fd", admission.catalog_config_fd, i32(-1))
	observe_field(probe.t, probe.scenario, 3, "admission.store_fd", admission.catalog_store_fd, i32(-1))
	observe_field(probe.t, probe.scenario, 3, "admission.default_root", admission.default_root, app.Desktop_Pin{})
	observe_field(probe.t, probe.scenario, 3, "admission.signal_matches", signal == probe.signal, true)
	observe_field(probe.t, probe.scenario, 3, "admission.argc", len(admission.args), len(probe.args))
	for i in 0 ..< min(len(admission.args), len(probe.args)) {
		label: [32]u8
		observe_field(probe.t, probe.scenario, 3, fmt.bprintf(label[:], "admission.argv[%d]", i), admission.args[i], probe.args[i])
	}
	return {state = .Completed}
}

@(private = "file")
Store_View :: struct {
	live: bool,
	revision, next: u64,
	birth: app.Desktop_Digests,
	selection: execution.Selection,
	history_count: int,
}

@(private = "file")
read_store :: proc(user: rawptr, view: ^instances.Key_View) -> instances.Change {
	out := (^Store_View)(user)
	out^ = {live = view.live, revision = view.row.revision, next = view.next,
		birth = {view.row.binding.revision, view.row.binding.instance},
		selection = view.selection, history_count = len(view.history)}
	return {}
}

@(private = "file")
review_case :: proc(t: ^testing.T, scenario: Case, target: local.Target, stamp: app.Desktop_Stamp, definition: string) {
	label: [64]u8
	name := fmt.bprintf(label[:], "%v", scenario)
	probe := Probe{t = t, scenario = name, stamp = stamp, deny = scenario == .Selection_Denied}
	// Only the offer registry is used. These synchronous callbacks borrow Probe
	// and Reader until the deferred review cleanup invalidates the offer.
	registry := jobs.Jobs{ready = true, authority = {user = &probe, observe = observe_stamp}}
	runtime := app.Desktop_Runtime{owner = &probe, jobs = &registry, observe = observe_stamp,
		selection = select_for_test, launch = count_launch}
	// lifetime: Reader is kept until the registry no longer borrows it.
	reader, allocated := new(Reader)
	if !observe_field(t, name, 0, "reader.allocate", allocated, nil) {return}
	defer free(reader)
	reader.allocator, reader.valid, reader.home = context.allocator, true, target.home
	d := &reader.desktop
	d.runtime = &runtime
	d.sequence = 1
	d.published = {stamp = stamp, generation = 1, binding = target.binding}
	defer desktop_review_clear(d, reader.allocator)
	observe_field(t, name, 0, "preview_id", d.preview_id, u64(0))
	observe_field(t, name, 0, "requested_mode", d.requested_mode, app.Desktop_Mode.None)
	observe_field(t, name, 0, "review.empty", d.review == {}, true)
	observe_field(t, name, 0, "payload.nil", d.payload == nil, true)
	observe_field(t, name, 0, "offer.registry", jobs.offer_snapshot(&registry, stamp), jobs.Offer_View{})

	mode := app.Desktop_Mode.Instance_Run
	input: [posix.PATH_MAX + 1]u8
	payload: []u8
	if scenario == .Affirm_Reload || scenario == .Definition ||
	   scenario == .Invalid_Run_Operand || scenario == .Unterminated_Payload {
		mode = .Instance_Reload
		n := copy(input[:len(input)-1], definition)
		payload = input[:n+1]
	}
	preview := desktop_preview(reader, target, mode, payload)
	if !observe_field(t, name, 1, "preview.state", preview.state, app.Desktop_State.Committed) {return}
	observe_field(t, name, 1, "preview_id", d.preview_id, u64(2))
	observe_field(t, name, 1, "sequence", d.sequence, u64(2))
	observe_field(t, name, 1, "preview.mode", d.review.choice.mode, mode)
	observe_field(t, name, 1, "requested_mode", d.requested_mode, mode)
	observe_field(t, name, 1, "preview.binding", d.review.choice.instance, target.binding)
	if !observe_field(t, name, 1, "payload.bytes", string(d.payload), string(payload)) {return}
	observe_field(t, name, 1, "selection.calls", probe.selections, 0)
	observe_field(t, name, 1, "launch.calls", probe.launches, 0)

	key := app.Desktop_Key{stamp = stamp, section_generation = 1, verb = DESKTOP_AUTHORIZE,
		target = d.preview_id, expected_revision = target.binding.revision}
	offer := jobs.offer_snapshot(&registry, stamp)
	if mode == .Instance_Run {
		observe_field(t, name, 1, "offer.serial", d.offer, u64(1))
		observe_field(t, name, 1, "offer.key", d.offer_key, key)
		observe_field(t, name, 1, "offer.registry", offer, jobs.Offer_View{
			serial = 1, key = key, mode = mode, source = ID, target = target.binding.identity,
			max_steps = d.review.steps, deadline_ms = d.review.deadline_ms,
		})
	} else {
		observe_field(t, name, 1, "offer.serial", d.offer, u64(0))
		observe_field(t, name, 1, "offer.registry", offer, jobs.Offer_View{})
	}

	original, original_mode := d.review, mode
	expected_state := app.Desktop_State.Stale
	expected_problem, preview_problem := "", ""
	expected_selections, expected_launches := 0, 0
	switch scenario {
	case .Affirm_Run, .Affirm_Reload:
		expected_state = .Completed
		expected_selections, expected_launches = 1, 1
	case .Selection_Denied:
		expected_selections = 1
	case .Choice_Mode:
		d.review.choice.mode = .Instance_Concurrent
	case .Choice_Catalog: d.review.choice.catalog.sequence = 1
	case .Choice_Instance: d.review.choice.instance.revision += 1
	case .Choice_Next_Session: d.review.choice.next_session += 1
	case .Choice_Active_Sessions: d.review.choice.active_sessions[0] = 1
	case .Choice_Active_Count: d.review.choice.active_count = 1
	case .Choice_Preview: d.review.choice.preview[0] ~= 1
	case .Choice_Operation: d.review.choice.operation[0] ~= 1
	case .Choice_Grant: d.review.choice.grant[0] ~= 1
	case .Selected: d.review.selected.revision[0] ~= 1
	case .Access: d.review.access[0].access.level = .Read_Only
	case .Count: d.review.count += 1
	case .Steps: d.review.steps += 1
	case .Deadline: d.review.deadline_ms += 1
	case .Grant_Paths: d.review.grant_paths[0].root.inode = 1
	case .Legacy_Effort: d.review.legacy_effort_medium = !d.review.legacy_effort_medium
	case .Models: d.review.models[0].profile = .Claude
	case .Workdir: d.review.workdir.bytes[0], d.review.workdir.length = '/', 1
	case .Definition: d.review.definition.bytes[0] = '!'
	case .Executables: d.review.executables[0].bytes[0], d.review.executables[0].length = '/', 1
	case .Homes: d.review.homes[0].bytes[0], d.review.homes[0].length = '/', 1
	case .Profiles: d.review.profiles += 1
	case .Default_Profile: d.review.default_profile = .Claude
	case .Profile_Mode: d.review.profile_mode = !d.review.profile_mode
	case .Invalid_Mode:
		d.review.choice.mode = .None
		expected_state, preview_problem, expected_problem = .Refused, "InvalidInput", "InvalidInput"
	case .Missing_Reload_Operand:
		d.review.choice.mode = .Instance_Reload
		expected_state, preview_problem, expected_problem = .Refused, "InvalidInput", "InvalidInput"
	case .Invalid_Run_Operand:
		d.review.choice.mode = .Instance_Run
		expected_state, preview_problem, expected_problem = .Refused, "InvalidInput", "InvalidInput"
	case .Unterminated_Payload:
		d.payload[len(d.payload)-1] = 'x'
		expected_state = .Refused
	case .Missing_Selection:
		runtime.selection = nil
		expected_state = .Refused
	case .Missing_Launch:
		runtime.launch = nil
		expected_state = .Refused
	}

	// Validate the candidate independently from the original request.
	tokens: [local.GRANT_TOKENS]string
	operands, decoded := decode_operands(d.payload, &tokens)
	if !observe_field(t, name, 2, "payload.decoded", decoded, scenario != .Unterminated_Payload) {return}
	if scenario != .Unterminated_Payload {
		observe_field(t, name, 2, "payload.bytes", string(d.payload), string(payload))
	}
	if decoded {
		args: [40]string
		digits: [24]u8
		input_target := target
		tail := local.command_tail(&input_target, d.review.choice.mode, operands, &args, &digits)
		recomputed: local.Review
		why := local.preview(target, d.review.choice.mode, operands, tail, &recomputed)
		if !observe_field(t, name, 2, "preview.recomputed.problem", why, preview_problem) {return}
		if why == "" {
			if scenario == .Choice_Mode {
				want := original
				want.choice.mode = .Instance_Concurrent
				observe_field(t, name, 2, "candidate.concurrent", recomputed, want)
				tail = local.command_tail(&input_target, original_mode, operands, &args, &digits)
				why = local.preview(target, original_mode, operands, tail, &recomputed)
				if !observe_field(t, name, 2, "original.recomputed.problem", why, "") {return}
			}
			observe_field(t, name, 2, "preview.recomputed", recomputed, original)
			mismatch := scenario >= .Choice_Mode && scenario <= .Profile_Mode
			observe_field(t, name, 2, "review.mismatch", recomputed != d.review, mismatch)
		}
	}

	// Independently spell the expected public argv for the affirmative cases.
	run_args := [?]string{"instance", "run", "--store", target.root, "--profile", "default",
		"--scope", "user", "--identity", "nightly", "--if-revision", "1", "--wait"}
	reload_args := [?]string{"instance", "reload", "--store", target.root, "--profile", "default",
		"--scope", "user", "--identity", "nightly", "--if-revision", "1", "--definition", definition}
	stopped: service.Signal
	probe.key, probe.ticket, probe.choice, probe.signal = key, 41, original.choice, &stopped
	probe.args = reload_args[:] if mode == .Instance_Reload else run_args[:]
	outcome := desktop_authorize(reader, target, {ticket = 41, desktop = key, selection = stamp}, &stopped)
	observe_field(t, name, 3, "outcome", outcome, app.Desktop_Outcome{state = expected_state})
	observe_field(t, name, 3, "selection.calls", probe.selections, expected_selections)
	observe_field(t, name, 3, "selection.stamp", probe.selected_stamp, stamp if expected_selections == 1 else app.Desktop_Stamp{})
	observe_field(t, name, 3, "launch.calls", probe.launches, expected_launches)
	observe_field(t, name, 3, "reader.valid", reader.valid, expected_launches == 0)
	observe_field(t, name, 3, "problem", app.problem_text(&d.problem), expected_problem)
	observe_field(t, name, 3, "requested_mode", d.requested_mode, app.Desktop_Mode.None)
	observe_field(t, name, 3, "review.empty", d.review == {}, true)
	observe_field(t, name, 3, "payload.nil", d.payload == nil, true)
	observe_field(t, name, 3, "preview_id", d.preview_id, u64(0))
	observe_field(t, name, 3, "sequence", d.sequence, u64(2))
	observe_field(t, name, 3, "offer.serial", d.offer, u64(0))
	observe_field(t, name, 3, "offer.key", d.offer_key, app.Desktop_Key{})
	observe_field(t, name, 3, "offer.registry", jobs.offer_snapshot(&registry, stamp), jobs.Offer_View{})
	observe_field(t, name, 3, "stamp", app.desktop_observe(&runtime), stamp)
	observe_field(t, name, 3, "published.stamp", d.published.stamp, stamp)
	observe_field(t, name, 3, "published.generation", d.published.generation, u64(1))
	observe_field(t, name, 3, "published.binding", d.published.binding, target.binding)

	observe_store_unchanged(t, name, target)
	fmt.printf("%s/%s observed through step=4\n", WITNESS, name)
}

@(private = "file")
observe_store_unchanged :: proc(t: ^testing.T, name: string, target: local.Target) {
	store: Store_View
	pin := instances.Root_Pin{target.binding.root.device, target.binding.root.inode}
	why := instances.execution_transact(instances.Target{target.root, "default", .User}, "nightly", false, &pin, &store, read_store)
	observe_field(t, name, 4, "store.read", why, instances.Error.None)
	b := target.binding
	observe_field(t, name, 4, "store.live", store.live, true)
	observe_field(t, name, 4, "store.revision", store.revision, b.revision)
	observe_field(t, name, 4, "store.birth", store.birth, b.birth)
	observe_field(t, name, 4, "store.selection", store.selection, execution.Selection{
		present = true, revision = b.selection_revision, digests = {b.digests.revision, b.digests.instance}})
	observe_field(t, name, 4, "store.next", store.next, u64(1))
	observe_field(t, name, 4, "store.history_count", store.history_count, 0)
}

@(private = "file")
Public_Case :: enum {
	Direct_Concurrent, Offered_Concurrent, Edited_Direct, Edited_Offered,
	Stale_Offer, Dismissed, Replaced, Changed_Definition,
}

@(private = "file")
Payload_Release :: struct {
	backing: mem.Allocator,
	frees, bytes: int,
	nonzero: bool,
}

@(private = "file")
observe_payload_release :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	release := (^Payload_Release)(data)
	if mode == .Free && old != nil && old_size > 0 {
		release.frees += 1
		release.bytes += old_size
		for byte in (cast([^]u8)old)[:old_size] {
			release.nonzero = release.nonzero || byte != 0
		}
	}
	return release.backing.procedure(release.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
source_turn :: proc(probe: ^Probe, reader: ^Reader, key: app.Desktop_Key, stop: ^service.Signal,
	input: []u8 = nil) -> app.Desktop_Outcome {
	hub := reader.desktop.hub
	ticket, posted := app.hub_post_desktop(hub, 0, key, input = input)
	if !observe_field(probe.t, probe.scenario, 2, "hub.posted", posted, true) {return {}}
	action, running := app.hub_begin_action(hub)
	if !observe_field(probe.t, probe.scenario, 2, "hub.running", running, true) {return {}}
	observe_field(probe.t, probe.scenario, 2, "hub.ticket", action.ticket, ticket)
	observe_field(probe.t, probe.scenario, 2, "hub.key", action.desktop, key)
	if key.verb == DESKTOP_AUTHORIZE {probe.ticket = ticket}
	out := SCREEN.source.desktop_act(reader, action, stop)
	app.hub_finish_action(hub, action, app.CODE_UNSUPPORTED, out)
	return out
}

@(private = "file")
public_review_case :: proc(t: ^testing.T, scenario: Public_Case, target: local.Target,
	stamp: app.Desktop_Stamp, definition: string) {
	label: [64]u8
	name := fmt.bprintf(label[:], "%v", scenario)
	probe := Probe{t = t, scenario = name, stamp = stamp}
	// lifetime: the synchronous Source and offer callbacks borrow probe, runtime
	// and reader only while the review and hub are alive.
	registry := jobs.Jobs{ready = true, authority = {user = &probe, observe = observe_stamp}}
	runtime := app.Desktop_Runtime{owner = &probe, jobs = &registry, observe = observe_stamp,
		selection = select_for_test, launch = count_launch}
	hub, created := app.hub_create({home = target.home, desktop = &runtime}, {SCREEN.source}, context.allocator)
	if !observe_field(t, name, 0, "hub.created", created, true) {return}
	defer app.hub_destroy(hub)
	reader, allocated := new(Reader)
	if !observe_field(t, name, 0, "reader.allocate", allocated, nil) {return}
	defer free(reader)
	release := Payload_Release{backing = context.allocator}
	reader.allocator = {observe_payload_release, &release}
	reader.valid, reader.home = true, target.home
	identity, valid_identity := instances.text_make("nightly")
	if !observe_field(t, name, 0, "identity.valid", valid_identity, true) {return}
	reader.want = {set = true, scope = .User, identity = identity}
	d := &reader.desktop
	d.runtime, d.hub, d.sequence = &runtime, hub, 1
	d.published = {stamp = stamp, generation = 1, binding = target.binding}
	defer desktop_review_clear(d, reader.allocator)

	affirmative := scenario == .Direct_Concurrent || scenario == .Offered_Concurrent
	mode := app.Desktop_Mode.Instance_Run
	verb := DESKTOP_PREVIEW_RUN
	input: [posix.PATH_MAX + 1]u8
	payload: []u8
	if affirmative {
		mode, verb = .Instance_Concurrent, DESKTOP_PREVIEW_CONCURRENT
	}
	if scenario >= .Dismissed {
		mode, verb = .Instance_Reload, DESKTOP_PREVIEW_RELOAD
		n := copy(input[:len(input)-1], definition)
		payload = input[:n+1]
	}
	key := app.Desktop_Key{stamp = stamp, section_generation = 1, verb = verb,
		target = 1, expected_revision = target.binding.revision}
	stopped: service.Signal
	preview := source_turn(&probe, reader, key, &stopped, payload)
	if !observe_field(t, name, 1, "preview.state", preview.state, app.Desktop_State.Committed) {return}
	observe_field(t, name, 1, "requested_mode", d.requested_mode, mode)
	observe_field(t, name, 1, "preview.mode", d.review.choice.mode, mode)
	observe_field(t, name, 1, "payload.bytes", string(d.payload), string(payload))
	d.published.preview_id, d.published.review = d.preview_id, d.review
	key.target, key.verb = 2, DESKTOP_AUTHORIZE
	observe_field(t, name, 1, "preview_id", d.preview_id, key.target)
	offer := jobs.offer_snapshot(&registry, stamp)
	if mode == .Instance_Reload {
		observe_field(t, name, 1, "offer.registry", offer, jobs.Offer_View{})
	} else {
		observe_field(t, name, 1, "offer.registry", offer, jobs.Offer_View{
			serial = 1, key = key, mode = mode, source = ID, target = target.binding.identity,
			max_steps = d.review.steps, deadline_ms = d.review.deadline_ms,
		})
	}
	observe_field(t, name, 1, "selection.calls", probe.selections, 0)
	observe_field(t, name, 1, "launch.calls", probe.launches, 0)
	run_args := [?]string{"instance", "run", "--store", target.root, "--profile", "default",
		"--scope", "user", "--identity", "nightly", "--if-revision", "1", "--wait"}
	probe.key, probe.choice, probe.signal, probe.args = key, d.review.choice, &stopped, run_args[:]

	if scenario == .Edited_Direct || scenario == .Edited_Offered {
		d.review.choice.mode = .Instance_Concurrent
	}
	if scenario == .Stale_Offer {jobs.offer_invalidate(&registry, offer.serial, offer.key)}
	if scenario == .Changed_Definition {
		// Change the live definition after preview, with a still-valid Reload
		// and the same selection, key, payload, and review.
		if !observe_field(t, name, 2, "definition.write", os.write_entire_file(definition, CHANGED_PLAN, {.Read_User, .Write_User}), nil) {return}
		args: [40]string
		digits: [24]u8
		input_target := target
		tail := local.command_tail(&input_target, mode, {definition}, &args, &digits)
		rebuilt: local.Review
		if !observe_field(t, name, 2, "live.preview", local.preview(target, mode, {definition}, tail, &rebuilt), "") {return}
		observe_field(t, name, 2, "live.review_mismatch", rebuilt != d.review, true)
	}

	expected := app.Desktop_State.Completed if affirmative else app.Desktop_State.Stale
	out: app.Desktop_Outcome
	switch scenario {
	case .Offered_Concurrent, .Edited_Offered:
		taken, ok := jobs.offer_take(&registry, offer.serial, offer.key)
		if !observe_field(t, name, 2, "offer.taken", ok, true) {return}
		observe_field(t, name, 2, "offer.consumed", jobs.offer_snapshot(&registry, stamp), jobs.Offer_View{})
		probe.ticket = 41
		out = taken.start(taken.user, probe.ticket, taken.view.key, &stopped)
		observe_field(t, name, 3, "offer.start_again", taken.start(taken.user, 42, taken.view.key, &stopped),
			app.Desktop_Outcome{state = .Stale})
	case .Dismissed:
		key.verb = DESKTOP_DISMISS
		expected = .Completed
		out = source_turn(&probe, reader, key, &stopped)
	case .Replaced:
		replace := key
		replace.verb, replace.target = DESKTOP_PREVIEW_CONCURRENT, 1
		if !observe_field(t, name, 2, "replacement.preview", source_turn(&probe, reader, replace, &stopped).state,
			app.Desktop_State.Committed) {return}
		observe_field(t, name, 2, "replacement.released_payload", release.frees, 1)
		observe_field(t, name, 2, "replacement.requested_mode", d.requested_mode, app.Desktop_Mode.Instance_Concurrent)
		observe_field(t, name, 2, "replacement.preview_id", d.preview_id, u64(3))
		observe_field(t, name, 2, "replacement.payload.empty", len(d.payload), 0)
		replacement := d.review
		d.published.preview_id, d.published.review = d.preview_id, replacement
		new_offer := jobs.offer_snapshot(&registry, stamp)
		new_key := key
		new_key.target = 3
		observe_field(t, name, 2, "replacement.offer", new_offer, jobs.Offer_View{
			serial = 1, key = new_key, mode = .Instance_Concurrent, source = ID, target = target.binding.identity,
			max_steps = replacement.steps, deadline_ms = replacement.deadline_ms,
		})
		out = source_turn(&probe, reader, key, &stopped)
		stale_dismiss := key
		stale_dismiss.verb = DESKTOP_DISMISS
		observe_field(t, name, 2, "replacement.stale_dismiss", source_turn(&probe, reader, stale_dismiss, &stopped),
			app.Desktop_Outcome{state = .Stale})
		observe_field(t, name, 2, "replacement.review_retained", d.review, replacement)
		observe_field(t, name, 2, "replacement.offer_retained", jobs.offer_snapshot(&registry, stamp), new_offer)
		new_key.verb = DESKTOP_DISMISS
		observe_field(t, name, 2, "replacement.dismiss", source_turn(&probe, reader, new_key, &stopped),
			app.Desktop_Outcome{state = .Completed})
	case .Direct_Concurrent, .Edited_Direct, .Stale_Offer, .Changed_Definition:
		out = source_turn(&probe, reader, key, &stopped)
	}
	observe_field(t, name, 3, "outcome", out, app.Desktop_Outcome{state = expected})
	calls := 1 if affirmative else 0
	observe_field(t, name, 3, "selection.calls", probe.selections, calls)
	observe_field(t, name, 3, "selection.stamp", probe.selected_stamp, stamp if affirmative else app.Desktop_Stamp{})
	observe_field(t, name, 3, "launch.calls", probe.launches, calls)
	observe_field(t, name, 3, "reader.valid", reader.valid, !affirmative)
	observe_field(t, name, 3, "problem", app.problem_text(&d.problem), "")
	observe_field(t, name, 3, "requested_mode", d.requested_mode, app.Desktop_Mode.None)
	observe_field(t, name, 3, "review.empty", d.review == {}, true)
	observe_field(t, name, 3, "preview_id", d.preview_id, u64(0))
	observe_field(t, name, 3, "payload.nil", d.payload == nil, true)
	observe_field(t, name, 3, "payload.release.calls", release.frees, 1 if len(payload) > 0 else 0)
	observe_field(t, name, 3, "payload.release.bytes", release.bytes, len(payload))
	observe_field(t, name, 3, "payload.release.nonzero", release.nonzero, false)
	observe_field(t, name, 3, "offer.serial", d.offer, u64(0))
	observe_field(t, name, 3, "offer.key", d.offer_key, app.Desktop_Key{})
	observe_field(t, name, 3, "offer.registry", jobs.offer_snapshot(&registry, stamp), jobs.Offer_View{})
	observe_field(t, name, 3, "stamp", app.desktop_observe(&runtime), stamp)
	observe_field(t, name, 3, "published.stamp", d.published.stamp, stamp)
	observe_field(t, name, 3, "published.generation", d.published.generation, u64(1))
	observe_field(t, name, 3, "published.binding", d.published.binding, target.binding)
	observe_store_unchanged(t, name, target)
	fmt.printf("deskproof instances public %s\n", name)
}

@(test)
deskproof_instance_review_authorization :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	resolved, path: [posix.PATH_MAX]u8
	if !observe_field(t, "setup", 0, "TMPDIR.present", base != nil, true) {return}
	if !observe_field(t, "setup", 0, "TMPDIR.resolved", posix.realpath(base, raw_data(resolved[:])) != nil, true) {return}
	template := fmt.bprintf(path[:len(path)-1], "%s/deskproof-instance.XXXXXX", string(cstring(raw_data(resolved[:]))))
	if !observe_field(t, "setup", 0, "home.template_fits", len(template) < len(path)-1, true) {return}
	if !observe_field(t, "setup", 0, "home.created", posix.mkdtemp(raw_data(path[:])) != nil, true) {return}
	home := string(cstring(raw_data(path[:])))
	defer observe_field(t, "setup", 5, "home.remove", os.remove_all(home), nil)

	fd, opened := approot.open(home, .App, true)
	if !observe_field(t, "setup", 0, "app.open", opened, approot.Status.Ready) {return}
	facts: posix.stat_t
	stat := posix.fstat(posix.FD(fd), &facts)
	closed := posix.close(posix.FD(fd))
	if !observe_field(t, "setup", 0, "app.stat", stat, posix.result.OK) ||
	   !observe_field(t, "setup", 0, "app.close", closed, posix.result.OK) {return}
	root_buf, definition_buf: [posix.PATH_MAX]u8
	root, found := folder_path(root_buf[:], home, "")
	if !observe_field(t, "setup", 0, "store.path", found, true) {return}
	definition := fmt.bprintf(definition_buf[:], "%s/plan.json", home)
	if !observe_field(t, "setup", 0, "definition.path_fits", len(definition) < len(definition_buf), true) {return}
	if !observe_field(t, "setup", 0, "store.mkdir", os.make_directory(root, {.Read_User, .Write_User, .Execute_User}), nil) ||
	   !observe_field(t, "setup", 0, "definition.write", os.write_entire_file(definition, PLAN, {.Read_User, .Write_User}), nil) {return}
	to := instances.Target{root, "default", .User}
	created := instances.execute(to, {verb = .Create, identity = "nightly", workflow = "daily",
		display_name = "Nightly", definition = definition})
	defer instances.result_release(&created)
	if !observe_field(t, "setup", 0, "instance.create", created.error, instances.Error.None) {return}

	row: Store_View
	pin: instances.Root_Pin
	why := instances.execution_transact(to, "nightly", false, &pin, &row, read_store)
	if !observe_field(t, "setup", 0, "store.read", why, instances.Error.None) ||
	   !observe_field(t, "setup", 0, "instance.live", row.live, true) {return}
	observe_field(t, "setup", 0, "instance.revision", row.revision, u64(1))
	observe_field(t, "setup", 0, "instance.unselected", row.selection, execution.Selection{})
	profile, _ := app.desktop_text("default")
	identity, _ := app.desktop_text("nightly")
	target := local.Target{root = root, home = home, binding = {
		root = {pin.device, pin.inode}, scope = .User, profile = profile, identity = identity,
		revision = row.revision, birth = row.birth,
	}}
	// Seed a selected literal plan through the ordinary preview/reload API.
	// Only the control's launch callback is counted during authorization.
	arguments: [40]string
	digits: [24]u8
	tail := local.command_tail(&target, .Instance_Reload, {definition}, &arguments, &digits)
	review: local.Review
	if !observe_field(t, "setup", 0, "reload.preview", local.preview(target, .Instance_Reload, {definition}, tail, &review), "") {return}
	alive :: proc(_: rawptr) -> bool {return true}
	if !observe_field(t, "setup", 0, "reload.commit", local.reload_desktop(target, tail, definition, &review.choice, nil, alive), "") {return}
	why = instances.execution_transact(to, "nightly", false, &pin, &row, read_store)
	if !observe_field(t, "setup", 0, "store.read_selected", why, instances.Error.None) ||
	   !observe_field(t, "setup", 0, "selection.present", row.selection.present, true) {return}
	target.binding.selected = row.selection.present
	target.binding.selection_revision = row.selection.revision
	target.binding.digests = {row.selection.digests.revision, row.selection.digests.instance}
	stamp := app.Desktop_Stamp{root = {u64(u32(facts.st_dev)), u64(facts.st_ino)}, profile_n = 7,
		selection_generation = 1}
	stamp.owner[0] = 1
	copy(stamp.profile[:], "default")

	for scenario in Case {review_case(t, scenario, target, stamp, definition)}
	for scenario in Public_Case {public_review_case(t, scenario, target, stamp, definition)}
}
