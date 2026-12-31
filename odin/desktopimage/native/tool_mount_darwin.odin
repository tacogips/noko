package imagenative

import dd "../../desktopdelivery"

@(private)
Tool_Mount_Coverage :: enum { Unavailable, Partial, Complete }

@(private)
Tool_Mount_Directory_State :: enum { Unknown, Private_Empty_Visible, Private_Empty_Held }

@(private)
Tool_Mount_Directory :: struct {
	path: string,
	id: dd.Root_ID,
	state: Tool_Mount_Directory_State,
}

@(private)
Tool_Mount_Device_Kind :: enum { Unknown, Whole, Whole_Filesystem, Filesystem, Metadata }

@(private)
Tool_Mount_Device :: struct {
	name: string,
	id: dd.Root_ID,
	kind: Tool_Mount_Device_Kind,
}

// Borrow immutable storage retained by the observation owner. Complete means
// a trusted platform sample covers all associations and disk nodes that can
// conflict with these operands, including unmounted associations and nodes.
// Sample numbers increase under the same owner, across calls. The producer
// must sample at the actual boundary, under continuing custody. In particular
// exclusive means competing changes to the held image, private mountpoint
// and their association were excluded since the preceding boundary.
// Neither plist text nor agreement between two samples establishes these facts.
@(private)
Tool_Mount_Frame :: struct {
	authority: Tool_Authority,
	call: dd.ID,
	sample: u64,
	coverage: Tool_Mount_Coverage,
	exclusive: bool,
	image: Named_Pin,
	directory: Tool_Mount_Directory,
	associations: []Mount_Observation,
	devices: []Tool_Mount_Device,
}

// Retain this value and its backing strings independently of engine input.
// Ownership records a proven association created by the bound attach. It
// supplies neither forward authority nor permission for containment.
@(private)
Tool_Mount_Ownership :: struct {
	authority: Tool_Authority,
	attachment: Attachment,
	sample: u64,
}

@(private)
Tool_Mount_Result :: struct {
	call: dd.ID, // canonical invocation of this result, even when no receipt exists
	observed_attachment: Attachment,
	ownership: Tool_Mount_Ownership,
	disappearance: Detach_Observation,
	receipt: Tool_Receipt,
	execution_error, evidence_error: Tool_Error,
	may_have_started, recovery_required: bool,
}

@(private)
tool_mount_frame_matches :: proc(f: Tool_Mount_Frame, authority: Tool_Authority, call: dd.ID,
	image: Named_Pin, path: string, id: dd.Root_ID, state: Tool_Mount_Directory_State,
) -> bool {
	return f.coverage == .Complete && f.exclusive && f.sample != 0 &&
		call != {} && f.call == call && f.authority == authority &&
		authority.scope >= .Production && authority.scope <= .Copy &&
		authority.attempt != {} && authority.request_digest != {} && authority.policy_digest != {} && authority.deadline != 0 &&
		named_pin_valid(image) && tool_path_valid(path) && root_pin_valid(id) && image.path != path && image.id != id &&
		f.image == image && f.directory == (Tool_Mount_Directory{path, id, state})
}

@(private)
tool_mount_same_disk :: proc(a, b: string) -> bool {
	if a == "" || b == "" do return false
	if a == b do return true
	disk_a, _, valid_a := parse_disk_device(a)
	disk_b, _, valid_b := parse_disk_device(b)
	return valid_a && valid_b && disk_a == disk_b
}

@(private)
tool_mount_same_id :: proc(a, b: dd.Root_ID) -> bool {
	return root_pin_valid(a) && a == b
}

@(private)
tool_mount_related :: proc(a: Attachment, m: Mount_Observation) -> bool {
	return m.image.path == a.image.path || tool_mount_same_id(a.image.id, m.image.id) ||
		m.mountpoint == a.mountpoint || tool_mount_same_id(a.mountpoint_id, m.mountpoint_id) ||
		tool_mount_same_id(a.mountpoint_id, m.mounted_root) ||
		tool_mount_same_id(a.mounted_root, m.mountpoint_id) || tool_mount_same_id(a.mounted_root, m.mounted_root) ||
		tool_mount_same_disk(a.device, m.device) || tool_mount_same_disk(a.device, m.volume_device) ||
		tool_mount_same_id(a.device_id, m.device_id) || tool_mount_same_id(a.device_id, m.volume_device_id) ||
		tool_mount_same_id(a.volume_device_id, m.device_id) || tool_mount_same_id(a.volume_device_id, m.volume_device_id)
}

@(private)
tool_mount_related_device :: proc(a: Attachment, d: Tool_Mount_Device) -> bool {
	return tool_mount_same_disk(a.device, d.name) ||
		tool_mount_same_id(a.device_id, d.id) || tool_mount_same_id(a.volume_device_id, d.id)
}

@(private)
tool_mount_absent :: proc(f: Tool_Mount_Frame, a: Attachment) -> bool {
	for m in f.associations {
		if tool_mount_related(a, m) do return false
	}
	for d in f.devices {
		if tool_mount_related_device(a, d) do return false
	}
	return true
}

@(private)
tool_mount_unique_current :: proc(f: Tool_Mount_Frame, a: Attachment) -> (Mount_Observation, bool) {
	current: Mount_Observation
	for m in f.associations {
		if !tool_mount_related(a, m) do continue
		if current != {} || !mount_current(a, m) do return {}, false
		current = m
	}
	if current == {} do return {}, false

	whole, volume := false, false
	whole_disk, _, _ := parse_disk_device(a.device)
	whole_volume := a.device == a.volume_device
	whole_kind := Tool_Mount_Device_Kind.Whole_Filesystem if whole_volume else .Whole
	for d, i in f.devices {
		if !tool_mount_related_device(a, d) do continue
		if d == (Tool_Mount_Device{a.device, a.device_id, whole_kind}) && !whole {
			whole = true
		} else if !whole_volume && d == (Tool_Mount_Device{a.volume_device, a.volume_device_id, .Filesystem}) && !volume {
			volume = true
		} else {
			// Allow only independently typed disk metadata besides the
			// one mounted filesystem. An unknown partition vetoes use.
			disk, part, ok := parse_disk_device(d.name)
			if !ok || disk != whole_disk || part == 0 || !root_pin_valid(d.id) || d.kind != .Metadata ||
			   d.name == a.volume_device || d.id == a.device_id || d.id == a.volume_device_id {
				return {}, false
			}
			for other, j in f.devices {
				if i != j && (other.name == d.name || other.id == d.id) do return {}, false
			}
		}
	}
	if !whole || (!whole_volume && !volume) do return {}, false
	return current, true
}

@(private)
tool_mount_attach_key :: proc(inv: ^Tool_Invocation) -> Attachment {
	return {
		attempt = inv.authority.attempt, invocation = inv.id,
		request_digest = inv.authority.request_digest, scope = inv.authority.scope,
		image = inv.subject, mountpoint = inv.mountpoint, mountpoint_id = inv.mountpoint_id,
	}
}

// Check immediately before the prepared Attach. The second check, after the
// new disk is known, also tests that exact disk family against this baseline.
@(private)
tool_mount_before_attach :: proc(inv: ^Tool_Invocation, before: Tool_Mount_Frame) -> bool {
	if inv == nil || inv.intent != (Tool_Intent{.Attach, .DMG, false}) || inv.tool != .Hdiutil do return false
	a := tool_mount_attach_key(inv)
	return tool_mount_frame_matches(before, inv.authority, inv.id, a.image, a.mountpoint, a.mountpoint_id,
		.Private_Empty_Visible) && tool_mount_absent(before, a)
}

@(private)
tool_mount_execution_bound :: proc(inv: ^Tool_Invocation, e: Tool_Execution) -> bool {
	return e.invocation == inv.id && e.attempt == inv.authority.attempt &&
		e.request_digest == inv.authority.request_digest && e.scope == inv.authority.scope && e.intent == inv.intent
}

@(private)
tool_mount_result :: proc(inv: ^Tool_Invocation, e: Tool_Execution) -> Tool_Mount_Result {
	err := check_tool_execution(inv, e)
	if err == .None && (e.state < .Not_Started || e.state > .Unknown) do err = .Recovery_Required
	return {
		call = inv.id, execution_error = err, evidence_error = .Invalid,
		may_have_started = !(tool_mount_execution_bound(inv, e) && e.state == .Not_Started && e.cleanup_clean),
	}
}

// Reconcile independent evidence even when child interpretation fails. The
// caller retains both original frames and raw execution privately, including
// partial samples. Returned strings borrow immutable frame/invocation storage.
@(private)
tool_mount_after_attach :: proc(inv: ^Tool_Invocation, e: Tool_Execution,
	before, after: Tool_Mount_Frame,
) -> (result: Tool_Mount_Result) {
	if inv == nil || inv.intent != (Tool_Intent{.Attach, .DMG, false}) || inv.tool != .Hdiutil {
		return {execution_error = .Invalid, evidence_error = .Invalid, may_have_started = true, recovery_required = true}
	}
	result = tool_mount_result(inv, e)
	result.recovery_required = result.may_have_started
	result.evidence_error = .Recovery_Required
	a := tool_mount_attach_key(inv)
	if after.sample <= before.sample ||
	   !tool_mount_frame_matches(after, inv.authority, inv.id, a.image, a.mountpoint, a.mountpoint_id,
		.Private_Empty_Held) {
		return
	}
	for m in after.associations {
		if !tool_mount_related(a, m) do continue
		if m.image != a.image || m.mountpoint != a.mountpoint || m.mountpoint_id != a.mountpoint_id do continue
		candidate := a
		candidate.device, candidate.device_id = m.device, m.device_id
		candidate.volume_device, candidate.volume_device_id = m.volume_device, m.volume_device_id
		candidate.mounted_root = m.mounted_root
		if !attachment_for(candidate, inv.authority) do continue
		current, unique := tool_mount_unique_current(after, candidate)
		if !unique do return
		result.observed_attachment = candidate
		result.recovery_required = true
		if !tool_mount_before_attach(inv, before) || !tool_mount_absent(before, candidate) ||
		   !tool_mount_execution_bound(inv, e) || !e.exact_launch || e.state <= .Not_Started || e.state > .Unknown {
			return
		}
		result.ownership = {inv.authority, candidate, after.sample}
		result.evidence_error = .None
		if result.execution_error != .None do return
		// This invokes interpret_attachment through the existing parser and
		// independently compares the device and partition in its stdout.
		result.receipt, result.evidence_error = interpret_tool_result(inv, e, {mount = current})
		if result.evidence_error == .None do result.recovery_required = false
		return
	}
	return
}

// Compare the entire claim against the independently retained record and a
// fresh platform sample. A pending attach invocation is insufficient. Future
// containment also needs its own permission, budget and child custody.
@(private)
tool_mount_owned_current :: proc(owned: Tool_Mount_Ownership, claimed: Attachment,
	f: Tool_Mount_Frame, call: dd.ID,
) -> (Mount_Observation, bool) {
	a := owned.attachment
	if a != claimed || owned.sample == 0 || f.sample <= owned.sample ||
	   !attachment_for(a, owned.authority) ||
	   !tool_mount_frame_matches(f, owned.authority, call, a.image, a.mountpoint, a.mountpoint_id, .Private_Empty_Held) {
		return {}, false
	}
	return tool_mount_unique_current(f, a)
}

@(private)
tool_mount_before_mounted :: proc(inv: ^Tool_Invocation, owned: Tool_Mount_Ownership,
	before: Tool_Mount_Frame,
) -> (Mount_Observation, bool) {
	if inv == nil || !inv.intent.mounted || tool_for(inv.intent) == .Invalid ||
	   inv.tool != tool_for(inv.intent) || inv.authority != owned.authority || inv.id == owned.attachment.invocation {
		return {}, false
	}
	return tool_mount_owned_current(owned, inv.attachment, before, inv.id)
}

@(private)
tool_mount_after_mounted :: proc(inv: ^Tool_Invocation, owned: Tool_Mount_Ownership, e: Tool_Execution,
	before, after: Tool_Mount_Frame,
) -> (result: Tool_Mount_Result) {
	if inv == nil do return {execution_error = .Invalid, evidence_error = .Invalid}
	result = tool_mount_result(inv, e)
	pre, pre_ok := tool_mount_before_mounted(inv, owned, before)
	post, post_ok := tool_mount_before_mounted(inv, owned, after)
	result.evidence_error = .Identity
	if !pre_ok || !post_ok || after.sample <= before.sample || e.mount_before != pre || post != pre {
		result.recovery_required = result.may_have_started
		return
	}
	result.evidence_error = .None
	result.recovery_required = result.may_have_started &&
		(!tool_mount_execution_bound(inv, e) || e.state <= .Not_Started || e.state >= .Unknown ||
		 !e.reaped || !e.cleanup_clean)
	if result.execution_error == .None do result.receipt, result.evidence_error = interpret_tool_result(inv, e, {mount = post})
	return
}

@(private)
tool_mount_before_detach :: proc(inv: ^Tool_Invocation, owned: Tool_Mount_Ownership,
	retained, claimed: Verified_Mount, before: Tool_Mount_Frame, readers_closed: bool,
) -> (Mount_Observation, bool) {
	if inv == nil || inv.intent != (Tool_Intent{.Detach, .DMG, false}) || inv.tool != .Hdiutil ||
	   inv.authority != owned.authority || inv.id == owned.attachment.invocation || !readers_closed ||
	   retained != claimed || retained.attachment != inv.attachment || retained.inventory == {} ||
	   inv.executable.path != APPLE_PATH[.Hdiutil] || inv.network_allowed || inv.word_count != 3 ||
	   inv.target_len != 0 || inv.requirement_len != 0 ||
	   inv.words != ([MAX_TOOL_WORDS]string{0 = APPLE_PATH[.Hdiutil], 1 = "detach", 2 = owned.attachment.device}) {
		return {}, false
	}
	return tool_mount_owned_current(owned, inv.attachment, before, inv.id)
}

// Shared disappearance check for later forward and containment detach. It
// requires a fresh exact pre-operation association and the original visible
// empty directory, with both devices (and their disk family) now absent.
@(private)
tool_mount_disappearance :: proc(owned: Tool_Mount_Ownership, call: dd.ID,
	before, after: Tool_Mount_Frame,
) -> (Detach_Observation, bool) {
	a := owned.attachment
	_, current := tool_mount_owned_current(owned, a, before, call)
	if !current || after.sample <= before.sample ||
	   !tool_mount_frame_matches(after, owned.authority, call, a.image, a.mountpoint, a.mountpoint_id,
		.Private_Empty_Visible) {
		return {}, false
	}
	observation := Detach_Observation{attachment = a, mountpoint_id = after.directory.id, unmounted = true}
	association_remains := false
	for m in after.associations {
		if !tool_mount_related(a, m) do continue
		// A replacement at the target contradicts the visible-directory
		// observation. A lingering association elsewhere also vetoes finality.
		if m.mountpoint == a.mountpoint || m.mountpoint_id == a.mountpoint_id do observation.unmounted = false
		association_remains = true
	}
	if association_remains do return observation, false
	for d in after.devices {
		if tool_mount_related_device(a, d) do return observation, false
	}
	observation.device_detached = true
	return observation, true
}

// Even independently confirmed disappearance cannot turn a failed detach
// into a forward receipt. Preserve may_have_started and the original ownership
// for reconciliation. The owner records the exact call and whether it may
// have started before releasing this result. It must fence further detach
// after an uncertain attempt or observed disappearance.
@(private)
tool_mount_after_detach :: proc(inv: ^Tool_Invocation, owned: Tool_Mount_Ownership,
	retained, claimed: Verified_Mount, e: Tool_Execution, before, after: Tool_Mount_Frame, readers_closed: bool,
) -> (result: Tool_Mount_Result) {
	if inv == nil || inv.intent != (Tool_Intent{.Detach, .DMG, false}) || inv.tool != .Hdiutil {
		return {execution_error = .Invalid, evidence_error = .Invalid, may_have_started = true, recovery_required = true}
	}
	result = tool_mount_result(inv, e)
	result.recovery_required = result.may_have_started
	result.evidence_error = .Recovery_Required
	disappeared, observed := tool_mount_disappearance(owned, inv.id, before, after)
	result.disappearance = disappeared
	if disappeared.unmounted do result.recovery_required = true
	current, prepared := tool_mount_before_detach(inv, owned, retained, claimed, before, readers_closed)
	if !observed || !prepared || e.mount_before != current do return
	result.evidence_error = .None
	if result.execution_error == .None do result.receipt, result.evidence_error = interpret_tool_result(inv, e, {detach = disappeared})
	if result.receipt.detached != {} do result.recovery_required = false
	return
}
