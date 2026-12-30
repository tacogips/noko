#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:time"
import cfg "../../configtoml"
import registry "../../containerregistry"
import registry_store "../../containerregistry/store"
import tool "../../mediatool"
import rh "../../runhost"

@(private)
Media_Tool_Port :: struct {
	ctx: rawptr,
	observe: proc(ctx: rawptr, profile: tool.Profile, policy: tool.Apple_Policy, allocator: mem.Allocator) -> (tool.Observation, bool),
	run: tool.Run_Guest,
	native_observe: proc(profile: tool.Profile, policy: tool.Apple_Policy, name, root: string, pins: [4][32]u8,
	                     deadline: time.Tick, alive: proc(rawptr) -> bool, live_ctx: rawptr,
	                     identity_only: bool, a: mem.Allocator) -> (tool.Admission, tool.Apple_Local_Binding, tool.Outcome),
}

@(private)
media_cli_tool_config :: proc(port: Media_Tool_Port, document: ^cfg.Table, home: string, a: mem.Allocator,
                              work: ^rh.Media_Work, identity_only: bool) -> (tool.Admission, [32]u8, tool.Apple_Local_Binding, rh.Media_Outcome) {
	if port.observe == nil && port.native_observe == nil || port.run == nil {return {}, {}, {}, .Refused}
	settings, enabled := cfg.media_tools(document)
	apple, allowed := cfg.media_apple(document)
	if !enabled || !allowed {return {}, {}, {}, .Refused}
	root, err := strings.concatenate({home, "/.noko"}, a)
	if err != nil {return {}, {}, {}, .Refused}
	snapshot: registry.Snapshot
	registry.snapshot_init(&snapshot, a)
	defer registry.snapshot_destroy(&snapshot)
	if registry_store.load(root, &snapshot) != .None {return {}, {}, {}, .Refused}
	profile, found := tool.select_profile(&snapshot, settings.profile, {
		settings.memory_mib, settings.cpus, settings.pids, settings.timeout_seconds,
	})
	if !found {return {}, {}, {}, .Refused}
	policy := tool.Apple_Policy{path = apple.path, versions = apple.versions[:apple.count], trust_admin_group = apple.trust_admin_group}
	if port.native_observe != nil {
		local, opted_in := cfg.media_apple_local(document)
		if !opted_in {return {}, {}, {}, .Refused}
		deadline: time.Tick
		alive: proc(rawptr) -> bool
		live_ctx: rawptr
		if work != nil {deadline, alive, live_ctx = work.deadline, work.live, work.ctx}
		choice, binding, status := port.native_observe(profile, policy, settings.profile, root,
			{local.cli, local.helper, local.kernel, local.init}, deadline, alive, live_ctx, identity_only, a)
		if work == nil && status != .Ok {return {}, {}, {}, .Refused}
		return choice, binding.identity, binding, media_tool_outcome(status)
	}
	observation, observed := port.observe(port.ctx, profile, policy, a)
	if !observed {return {}, {}, {}, .Refused}
	admitted, allowed_now := tool.admit(profile, policy, observation)
	if !allowed_now {return {}, {}, {}, .Refused}
	// The retained grant lives beyond the registry snapshot, including after
	// it revalidates on a worker. Copy only the pinned target and version.
	image, image_err := strings.clone(admitted.profile.target.image, a)
	runner, runner_err := strings.clone(admitted.profile.target.runner_path, a)
	version, version_err := strings.clone(admitted.version, a)
	if image_err != nil || runner_err != nil || version_err != nil {return {}, {}, {}, .Refused}
	admitted.profile.target.image, admitted.profile.target.runner_path, admitted.version = image, runner, version
	admitted.install_root = runner[:len(runner) - len("/libexec/container")]
	hash: sha2.Context_256
	sha2.init_256(&hash)
	media_hash_field(&hash, "noko-media-apple-container-1")
	for field in ([5]string{settings.profile, runner, image, version, admitted.install_root}) {
		media_hash_field(&hash, field)
	}
	id := admitted.identity
	sha2.update(&hash, id.digest[:])
	for value in ([14]u64{
		u64(settings.memory_mib), u64(settings.cpus), u64(settings.pids), u64(settings.timeout_seconds),
		id.device, id.inode, id.size, u64(id.uid), u64(id.gid), u64(id.mode),
		u64(id.mtime_seconds), u64(id.mtime_nanos), u64(id.change_seconds), u64(id.change_nanos),
	}) {
		media_hash_number(&hash, value)
	}
	media_hash_number(&hash, u64(apple.trust_admin_group))
	media_hash_number(&hash, u64(apple.count))
	for component in observation.ancestors {
		media_hash_field(&hash, component.path)
		media_hash_number(&hash, u64(component.uid))
		media_hash_number(&hash, u64(component.gid))
		media_hash_number(&hash, u64(component.mode))
	}
	for v in apple.versions[:apple.count] {media_hash_field(&hash, v)}
	digest: [32]u8
	sha2.final(&hash, digest[:])
	return admitted, digest, {}, .Ok
}

@(private)
media_cli_tool_run :: proc(port: Media_Tool_Port, choice: tool.Admission, local: ^tool.Apple_Local_Binding, work: ^rh.Media_Work, a: mem.Allocator) -> rh.Media_Outcome {
	if port.run == nil || work.emit == nil {return .Refused}
	deadline := work.deadline
	host := time.tick_add(time.tick_now(), time.Duration(choice.profile.resources.timeout_seconds) * time.Second)
	if port.native_observe != nil {
		if local == nil {return .Refused}
		host = local.deadline
	}
	if time.tick_diff(host, deadline) > 0 {deadline = host}
	call_ctx := port.ctx
	if port.native_observe != nil {call_ctx = local}
	worker := tool.Worker{
		ctx = call_ctx, run = port.run, admitted = choice, work_ctx = work, a = a, input = work.input, deadline = deadline,
		alive = proc(ctx: rawptr) -> bool {
			w := (^rh.Media_Work)(ctx)
			return w.live(w.ctx)
		},
		emit = proc(ctx: rawptr, role: tool.Product, start, end: u32, data: []u8) -> bool {
			w := (^rh.Media_Work)(ctx)
			return w.emit(w.ctx, .Frame if role == .Frame else .Segment, start, end, data)
		},
	}
	result := tool.Outcome.Refused
	#partial switch work.view.op {
	case .Video_Frames:
		p := work.view.video
		result = tool.video_frames(&worker, {p.interval_seconds, p.dedupe_threshold, int(p.width)})
	case .Audio_Segments:
		p := work.view.audio
		result = tool.audio_segments(&worker, {p.segment_seconds, p.silence_noise_db, p.silence_min_seconds})
	}
	return media_tool_outcome(result)
}

@(private)
media_tool_outcome :: proc(result: tool.Outcome) -> rh.Media_Outcome {
	switch result {
	case .Refused: return .Refused
	case .Ok: return .Ok
	case .Failed: return .Failed
	case .Stopped: return .Stopped
	case .Uncertain: return .Uncertain
	}
	return .Refused
}
