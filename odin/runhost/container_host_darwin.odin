#+build darwin
package runhost

// The container effect of the coordinator
// (docs/migration/noko-container-steps.md sections 10 and 11): the engine
// checks before anything may start, the removal of leftovers on resume, the
// stable request of one live step, its worker and its failure view.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import cr "../commandrun"
import cli "../containercli"
import crun "../containerrun"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"

@(private)
CONTAINER_NAME_TAG :: "noko-container-name-1"

// What the preflight settled for one plan node. Both strings are owned by the
// Session. image_id stays empty when no container may start.
@(private)
Container_Pin :: struct {runner, image_id: string}

// The request of one live step. It is never copied: request strings point into
// it, into the Session and into the admitted plan.
@(private)
Container_Slot :: struct {
	a:         mem.Allocator,
	guard:     [1100]u8,
	guard_n:   int,
	name:      [crun.NAME_BYTES]u8,
	label:     [16]u8,
	args:      [fpl.MAX_CONTAINER_ARGS]string,
	env:       [fpl.MAX_COMMAND_ENV]cr.Env_Entry,
	env_names: [fpl.MAX_COMMAND_ENV]string,
	hidden:    [fpl.MAX_COMMAND_ENV]string,
	n_env:     int,
	n_hidden:  int,
	// lifetime: the strings of engine and launch belong to this slot, to the
	// Session (runner, image id, endpoint, directory) and to the admitted plan;
	// all three outlive the joined worker.
	engine:    crun.Engine,
	launch:    crun.Launch,
	limits:    cr.Limits,
	form:      cr.Form,
	accept:    bool,
	capture:   cr.Capture,
}

@(private)
Container_Session :: struct {
	endpoint: string, // owned by s.a, in a root, a probe and a child alike
	guard:    [1100]u8,
	guard_n:  int,
	config:   crun.Config_Dir,
	secrets:  [dynamic]Secret,
	pins:     [128]Container_Pin, // by plan node
	slots:    [fr.MAX_CONCURRENCY]^Container_Slot,
}

#assert(fr.MAX_NODES == 128 && fpl.MAX_COMMAND_ENV == crun.MAX_NAMES)

// Runs after the effect pool is destroyed, so no worker reads freed memory.
@(private)
container_release :: proc(s: ^Session) {
	for secret in s.container.secrets {
		if len(secret.value) > 0 {
			mem.zero_explicit(raw_data(secret.value), len(secret.value))
		}
		delete(secret.value, s.a)
		delete(secret.name, s.a)
	}
	delete(s.container.secrets)
	s.container.secrets = nil
	for slot in s.container.slots {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Container_Slot))
			free(slot, s.a)
		}
	}
	s.container.slots = {}
	for &pin in s.container.pins {
		delete(pin.runner, s.a)
		delete(pin.image_id, s.a)
		pin = {}
	}
	delete(s.container.endpoint, s.a)
	s.container.endpoint = ""
	crun.config_close(&s.container.config)
}

@(private)
step_reason_word :: proc(reason: cli.Step_Reason) -> string {
	switch reason {
	case .None: return "none"
	case .No_Default: return "no_default"
	case .Profile_Unavailable: return "profile_unavailable"
	case .Invalid_Config: return "invalid_config"
	case .Registry_Unreadable: return "registry_unreadable"
	case .Podman_Unsupported: return "podman_unsupported"
	case .Apple_Unsupported: return "apple_unsupported"
	case .Endpoint_Refused: return "endpoint_refused"
	case .Runner_Missing: return "runner_missing"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "invalid_config"
}

@(private)
engine_reason_word :: proc(reason: crun.Reason) -> string {
	switch reason {
	case .None: return "none"
	case .Runner_Untrusted: return "runner_untrusted"
	case .Storage_Low: return "storage_low"
	case .Storage_Config: return "storage_config"
	case .Engine_Unavailable: return "engine_unavailable"
	case .Engine_Limits: return "engine_limits"
	case .Image_Missing: return "image_missing"
	case .Image_Unsupported: return "image_unsupported"
	case .Out_Of_Memory: return "out_of_memory"
	case .Io: return "io"
	}
	return "io"
}

// Sets the refusal and returns false. node is the plan node, or -1. No image,
// path or engine message is reported.
@(private)
container_refuse :: proc(s: ^Session, out: ^Report, node: int, reason: string) -> bool {
	if reason == "out_of_memory" {
		report_error(out, "out_of_memory")
		return false
	}
	report_error(out, "container_unavailable")
	out.container = {set = true, reason = reason}
	if node >= 0 && s.admitted.has {
		if view, ok := fpl.node(&s.admitted.handle, fpl.Node_Index(node)); ok {
			out.container.node_len = copy(out.container.node[:], view.id)
		}
	}
	return false
}

@(private)
container_endpoint :: proc(s: ^Session, out: ^Report) -> bool {
	// A reopen resolves it for the seal and the preflight asks again. A second
	// value would leak the first.
	if s.container.endpoint != "" {return true}
	if frame := s.calls.frame; frame != nil {
		// A child never reads the environment, so it cannot reach another
		// engine. The clone is its own, because container_release frees it.
		if frame.tree.endpoint == "" {
			report_error(out, "internal")
			return false
		}
		owned, err := strings.clone(frame.tree.endpoint, s.a)
		if err != nil {
			report_error(out, "out_of_memory")
			return false
		}
		s.container.endpoint = owned
		return true
	}
	endpoint, reason := cli.step_endpoint(s.a)
	if reason != .None {return container_refuse(s, out, -1, step_reason_word(reason))}
	s.container.endpoint = endpoint
	return true
}

// Every secret of every container node, read once from noko's environment. A
// missing or unusable variable names node and variable only.
@(private)
container_secrets :: proc(s: ^Session, out: ^Report) -> bool {
	plan := s.plan
	handle := &s.admitted.handle
	s.container.secrets = make([dynamic]Secret, s.a)
	for i in 0 ..< plan.n_nodes {
		index := fpl.Node_Index(i)
		view, is_container := fpl.container(handle, index)
		if !is_container {continue}
		for k in 0 ..< view.env {
			entry, known := fpl.container_env(handle, index, k)
			if !known {
				report_error(out, "internal")
				return false
			}
			if !entry.is_secret {continue}
			if _, seen := container_secret(s, entry.secret); seen {continue}
			value, found := os.lookup_env_alloc(entry.secret, s.a)
			code := ""
			if !found {
				code = "secret_missing"
			} else if len(value) < SECRET_MIN || len(value) > cr.MAX_SECRET {
				code = "secret_invalid"
			}
			name := ""
			if code == "" {
				owned, err := strings.clone(entry.secret, s.a)
				if err == nil {
					name = owned
					if _, append_err := append(&s.container.secrets, Secret{name, value}); append_err == nil {continue}
				}
				code = "out_of_memory"
			}
			// The value was not handed to the session.
			if len(value) > 0 {mem.zero_explicit(raw_data(value), len(value))}
			delete(value, s.a)
			delete(name, s.a)
			report_error(out, code)
			if code != "out_of_memory" {
				node, _ := fpl.node(handle, index)
				out.command.set = true
				out.command.node_len = copy(out.command.node[:], node.id)
				out.command.name_len = copy(out.command.name[:], entry.secret)
			}
			return false
		}
	}
	return true
}

@(private)
container_secret :: proc(s: ^Session, name: string) -> (string, bool) {
	for secret in s.container.secrets {
		if secret.name == name {return secret.value, true}
	}
	return "", false
}

// The plan node of a dispatched container step, from the head's open attempts.
@(private)
dispatched_container :: proc(s: ^Session, active: rs.Active) -> (node: int, ok: bool) {
	if active.phase != .Dispatched {return 0, false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(active.key.ticket.step))
	if !found {return 0, false}
	if _, is_container := fpl.container(handle, sv.node); !is_container {return 0, false}
	return int(sv.node), true
}

@(private)
container_engine :: proc(s: ^Session, node: int) -> crun.Engine {
	return {
		runner = s.container.pins[node].runner,
		endpoint = s.container.endpoint,
		config_dir = string(s.container.config.path[:s.container.config.n]),
	}
}

// The checks of section 10. With images a start may follow, so everything is
// checked. Without images only what a removal needs is prepared: an unset
// secret, a full disk or a missing image must not keep a leftover alive.
@(private)
container_preflight :: proc(s: ^Session, out: ^Report, images: bool) -> bool {
	plan := s.plan
	if plan == nil || plan.containers == 0 {return true}
	if !s.admitted.has {
		report_error(out, "internal")
		return false
	}
	handle := &s.admitted.handle
	wanted: [128]bool
	any_wanted := false
	if images {
		for i in 0 ..< plan.n_nodes {
			if plan.nodes[i].kind == .Container {wanted[i], any_wanted = true, true}
		}
	} else {
		for active in rs.active_view(s.head) {
			if node, ok := dispatched_container(s, active); ok {wanted[node], any_wanted = true, true}
		}
	}
	if !any_wanted {return true}
	exe := cr.self_path(&s.container.guard)
	if exe == "" {
		report_error(out, "internal")
		return false
	}
	s.container.guard_n = len(exe)
	if images && !container_secrets(s, out) {return false}

	targets: [128]cli.Step_Target
	defer for &target in targets {cli.step_target_destroy(&target, s.a)}
	first := -1
	for i in 0 ..< plan.n_nodes {
		if !wanted[i] {continue}
		if first < 0 {first = i}
		view, is_container := fpl.container(handle, fpl.Node_Index(i))
		if !is_container {
			report_error(out, "internal")
			return false
		}
		target, reason := cli.step_target({view.profile, view.runtime, view.image}, s.a)
		if reason != .None {return container_refuse(s, out, i, step_reason_word(reason))}
		targets[i] = target
		resolved, trusted := crun.trusted_runner(target.runner, s.a)
		if !trusted {return container_refuse(s, out, i, engine_reason_word(.Runner_Untrusted))}
		s.container.pins[i].runner = resolved
	}
	if images {
		home := posix.getenv("HOME")
		if home == nil {return container_refuse(s, out, first, engine_reason_word(.Io))}
		if r := crun.check_storage(string(home)); r != .None {return container_refuse(s, out, first, engine_reason_word(r))}
	}
	if s.container.config.n == 0 && !crun.config_open(&s.container.config) {
		return container_refuse(s, out, first, engine_reason_word(.Io))
	}
	if !images {return true}
	guard := string(s.container.guard[:s.container.guard_n])
	for i in 0 ..< plan.n_nodes {
		if !wanted[i] {continue}
		seen := false
		for j in 0 ..< i {
			if wanted[j] && s.container.pins[j].runner == s.container.pins[i].runner {seen = true; break}
		}
		if seen {continue}
		if r := crun.check_engine(guard, container_engine(s, i), s.a); r != .None {
			return container_refuse(s, out, i, engine_reason_word(r))
		}
	}
	for i in 0 ..< plan.n_nodes {
		if !wanted[i] {continue}
		source := -1
		for j in 0 ..< i {
			if wanted[j] && s.container.pins[j].runner == s.container.pins[i].runner && targets[j].image == targets[i].image {
				source = j
				break
			}
		}
		identity: [crun.IMAGE_ID_BYTES]u8
		id := ""
		if source >= 0 {
			id = s.container.pins[source].image_id
		} else {
			if r := crun.image_identity(guard, container_engine(s, i), targets[i].image, &identity, s.a); r != .None {
				return container_refuse(s, out, i, engine_reason_word(r))
			}
			id = string(identity[:])
		}
		owned, err := strings.clone(id, s.a)
		if err != nil {return container_refuse(s, out, i, "out_of_memory")}
		s.container.pins[i].image_id = owned
	}
	return true
}

// One name per step of one run: an engine refuses a used name, so two attempts
// can never live together. The attempt is left out on purpose. binding holds
// the creation time and boot id, so stores with the same run id do not share
// names.
@(private)
container_name :: proc(dst: ^[crun.NAME_BYTES]u8, binding: []u8, key: rs.Key) {
	buf: [len(CONTAINER_NAME_TAG) + BINDING_BYTES + 16]u8
	n := copy(buf[:], CONTAINER_NAME_TAG)
	n += copy(buf[n:], binding[:min(len(binding), BINDING_BYTES)])
	for value in ([?]u32{key.ticket.serial, key.ticket.step, key.ticket.wave, key.ticket.item}) {
		put_le(buf[n:n + 4], u64(value))
		n += 4
	}
	crun.step_name(dst, sha256(buf[:n]))
}

// Removes what an earlier owner left. false writes nothing: a repeat always
// follows a confirmed absence.
@(private)
container_sweep :: proc(s: ^Session, out: ^Report) -> bool {
	plan := s.plan
	if plan == nil || plan.containers == 0 {return true}
	guard := string(s.container.guard[:s.container.guard_n])
	for active in rs.active_view(s.head) {
		node, ok := dispatched_container(s, active)
		if !ok {continue}
		name: [crun.NAME_BYTES]u8
		container_name(&name, s.binding_bytes[:], active.key)
		if !crun.remove(guard, container_engine(s, node), string(name[:]), s.a) {
			return container_refuse(s, out, node, engine_reason_word(.Engine_Unavailable))
		}
	}
	return true
}

// Fills the stable request of one dispatched container step.
@(private)
container_prepare :: proc(s: ^Session, slot_idx: int, ticket: fr.Ticket) -> bool {
	if !s.admitted.has || s.container.config.n == 0 || s.container.guard_n == 0 {return false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(ticket.step))
	if !found {return false}
	view, is_container := fpl.container(handle, sv.node)
	if !is_container || int(sv.node) >= len(s.container.pins) {return false}
	pin := s.container.pins[sv.node]
	if pin.runner == "" || pin.image_id == "" {return false}
	slot := s.container.slots[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Container_Slot, s.a)
		if err != nil {return false}
		s.container.slots[slot_idx] = slot
	}
	mem.zero_explicit(slot, size_of(Container_Slot))
	slot.a = s.a
	slot.guard_n = copy(slot.guard[:], s.container.guard[:s.container.guard_n])
	for k in 0 ..< view.args {
		arg, ok := fpl.container_arg(handle, sv.node, k)
		if !ok {return false}
		slot.args[k] = arg
	}
	for k in 0 ..< view.env {
		entry, ok := fpl.container_env(handle, sv.node, k)
		if !ok {return false}
		value := entry.value
		if entry.is_secret {
			value, ok = container_secret(s, entry.secret)
			if !ok {return false}
			slot.hidden[slot.n_hidden] = value
			slot.n_hidden += 1
		}
		slot.env[k] = {entry.name, value}
		slot.env_names[k] = entry.name
		slot.n_env += 1
	}
	slot.label = id_hex(s.identity.run_id)
	container_name(&slot.name, s.binding_bytes[:], {identity = s.identity, ticket = ticket})
	slot.engine = container_engine(s, int(sv.node))
	slot.launch = {
		name = string(slot.name[:]), label = string(slot.label[:]), image_id = pin.image_id,
		cwd = view.cwd, workspace = view.workspace, args = slot.args[:view.args], env_names = slot.env_names[:slot.n_env],
		cpus = view.cpus, memory_mib = view.memory_mib, pids = view.pids,
	}
	slot.limits = {timeout_ms = u64(view.timeout_ms), grace_ms = cr.DEFAULT_GRACE_MS, hello_ms = cr.DEFAULT_HELLO_MS}
	switch view.output {
	case .Stdout: slot.form = .Stdout
	case .Status: slot.form = .Status
	case .Report: slot.form = .Report
	}
	slot.accept = view.accept_any
	return true
}

// Runs on the job's worker thread.
@(private)
container_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Container_Slot)(ctx)
	outcome, end := crun.run(
		string(slot.guard[:slot.guard_n]), slot.engine, slot.launch, slot.env[:slot.n_env],
		transmute([]u8)job.eff.input, slot.limits, fr.job_cancelled, job, &slot.capture, slot.a,
	)
	defer mem.zero_explicit(&slot.capture, size_of(cr.Capture))
	switch outcome {
	case .Not_Launched: fr.job_command_lost(job, true)
	case .Lost: fr.job_command_lost(job, false)
	case .Stopped: fr.job_command_stopped(job)
	case .Engine_Failed:
		text := crun.ENGINE_FAILED
		fr.job_command_done(job, transmute([]u8)text, true)
	case .Result, .Timed_Out:
		cr.mask_secrets(&slot.capture, slot.hidden[:slot.n_hidden])
		result: [cr.RESULT_BYTES]u8
		defer mem.zero_explicit(&result, size_of(result))
		n, failed, ok := cr.render_result(result[:], slot.form, slot.accept, end, &slot.capture)
		if !ok {
			fr.job_command_lost(job, false)
			return
		}
		fr.job_command_done(job, result[:n], failed)
	}
}

// The report of a failed step without its output, or the engine error.
@(private)
container_failure_text :: proc(evidence: []u8, dst: []u8) -> (n: int, ok: bool) {
	if string(evidence) == crun.ENGINE_FAILED {
		if len(evidence) > len(dst) {return 0, false}
		return copy(dst, evidence), true
	}
	prefix, known := cr.report_metadata(evidence)
	if !known || len(prefix) >= len(dst) {return 0, false}
	n = copy(dst, prefix)
	dst[n] = '}'
	return n + 1, true
}
