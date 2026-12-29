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
}

@(private)
media_cli_tool_config :: proc(port: Media_Tool_Port, document: ^cfg.Table, home: string, a: mem.Allocator) -> (tool.Admission, [32]u8, bool) {
	if port.observe == nil || port.run == nil {return {}, {}, false}
	settings, enabled := cfg.media_tools(document)
	apple, allowed := cfg.media_apple(document)
	if !enabled || !allowed {return {}, {}, false}
	root, err := strings.concatenate({home, "/.noko"}, a)
	if err != nil {return {}, {}, false}
	snapshot: registry.Snapshot
	registry.snapshot_init(&snapshot, a)
	defer registry.snapshot_destroy(&snapshot)
	if registry_store.load(root, &snapshot) != .None {return {}, {}, false}
	profile, found := tool.select_profile(&snapshot, settings.profile, {
		settings.memory_mib, settings.cpus, settings.pids, settings.timeout_seconds,
	})
	if !found {return {}, {}, false}
	policy := tool.Apple_Policy{path = apple.path, versions = apple.versions[:apple.count], trust_admin_group = apple.trust_admin_group}
	observation, observed := port.observe(port.ctx, profile, policy, a)
	if !observed {return {}, {}, false}
	admitted, allowed_now := tool.admit(profile, policy, observation)
	if !allowed_now {return {}, {}, false}
	// The retained grant lives beyond the registry snapshot, including after
	// it revalidates on a worker. Copy only the pinned target and version.
	image, image_err := strings.clone(admitted.profile.target.image, a)
	runner, runner_err := strings.clone(admitted.profile.target.runner_path, a)
	version, version_err := strings.clone(admitted.version, a)
	if image_err != nil || runner_err != nil || version_err != nil {return {}, {}, false}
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
	return admitted, digest, true
}

@(private)
media_cli_tool_run :: proc(port: Media_Tool_Port, choice: tool.Admission, work: ^rh.Media_Work, a: mem.Allocator) -> rh.Media_Outcome {
	if port.run == nil || work.emit == nil {return .Refused}
	deadline := work.deadline
	host := time.tick_add(time.tick_now(), time.Duration(choice.profile.resources.timeout_seconds) * time.Second)
	if time.tick_diff(host, deadline) > 0 {deadline = host}
	worker := tool.Worker{
		ctx = port.ctx, run = port.run, admitted = choice, work_ctx = work, a = a, input = work.input, deadline = deadline,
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
	switch result {
	case .Refused: return .Refused
	case .Ok: return .Ok
	case .Failed: return .Failed
	case .Stopped: return .Stopped
	case .Uncertain: return .Uncertain
	}
	return .Refused
}
