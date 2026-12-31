#+build darwin
package timeline_screen

import "core:mem"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"

// An in-process hub value. Only scalar fields with no invalid representation
// are copied from the mailbox before validation.
@(private)
Instance_Request :: struct {
	root: appmodel.Desktop_Pin,
	profile, identity: appmodel.Desktop_Text,
	birth, digests: appmodel.Desktop_Digests,
	selection_revision: u64,
	scope: u8,
}

// Open_Key keeps its legacy numeric field. The typed variant carries the
// reference and originating stamp through the existing inline event record.
open_event :: proc(ref: appmodel.Run_Reference, stamp := appmodel.Desktop_Stamp{}) -> appshell.Event {
	return {kind = .Open_Key, outcome = {desktop = {key = {stamp = stamp}, run = ref}}}
}

@(private)
instance_stamp_current :: proc(runtime: ^appmodel.Desktop_Runtime, stamp: appmodel.Desktop_Stamp, ref: appmodel.Instance_Run) -> bool {
	profile := ref.binding.profile
	observed := stamp.profile
	if !appservice.desktop_stamp_valid(stamp) ||
	   appmodel.desktop_string(&profile) != string(observed[:stamp.profile_n]) {
		return false
	}
	return stamp == appmodel.desktop_observe(runtime)
}

// Post the exact history reference through the same bounded hub as other
// desktop actions. The action only changes what the read-only Source follows.
post_instance :: proc(hub: ^appmodel.Hub, section: int, stamp: appmodel.Desktop_Stamp, ref: appmodel.Instance_Run, attempt, generation: u64) -> (u64, bool) {
	if hub == nil || attempt > ATTEMPT_MASK || !appmodel.run_reference_valid(ref) {return 0, false}
	if !instance_stamp_current(appmodel.hub_env(hub).desktop, stamp, ref) {return 0, false}
	b := ref.binding
	request := Instance_Request{
		root = b.root, profile = b.profile, identity = b.identity, birth = b.birth, digests = b.digests,
		selection_revision = b.selection_revision, scope = u8(b.scope),
	}
	key := appmodel.Desktop_Key{
		stamp = stamp, section_generation = generation, verb = VERB_SHOW_INSTANCE,
		target = ref.session, expected_revision = b.revision,
	}
	value := attempt
	return appmodel.hub_post_desktop(hub, section, key, mem.ptr_to_bytes(&value), mem.ptr_to_bytes(&request))
}

@(private)
source_desktop_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
	r := (^Reader)(state)
	if action.verb != VERB_SHOW_INSTANCE || action.value_n != size_of(u64) || r.hub == nil || stopped(stop) {
		return {state = .Refused}
	}
	input := appmodel.hub_take_desktop(r.hub, action)
	defer appmodel.hub_release_desktop(r.hub, input)
	request: Instance_Request
	if len(input) != size_of(request) {return {state = .Refused}}
	copy(mem.ptr_to_bytes(&request), input)
	if request.scope > u8(appmodel.Desktop_Scope.Project) {return {state = .Refused}}
	ref := appmodel.Instance_Run{
		session = action.desktop.target,
		binding = {
			root = request.root, profile = request.profile, identity = request.identity,
			scope = appmodel.Desktop_Scope(request.scope), revision = action.desktop.expected_revision,
			selection_revision = request.selection_revision, selected = true, birth = request.birth, digests = request.digests,
		},
	}
	attempt: u64
	value := action.value
	copy(mem.ptr_to_bytes(&attempt), value[:size_of(u64)])
	if attempt > ATTEMPT_MASK || !appmodel.run_reference_valid(ref) {return {state = .Refused}}
	stamp := action.desktop.stamp
	if !instance_stamp_current(r.desktop, stamp, ref) {return {state = .Stale}}
	reset_instance(r, ref, stamp)
	if r.instance_attempt != attempt {clear_output(r)}
	r.instance_attempt, r.output_ticket = attempt, action.ticket
	return {state = .Pending, run = ref}
}
