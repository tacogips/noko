#+test
#+build darwin
package runhost

import "core:os"
import "core:sys/posix"
import "core:testing"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"

@(test)
attempt_watch_policy_and_typed_denials :: proc(t: ^testing.T) {
	prefix := []string{"--store", "/tmp/store-p", "--run-id", "5"}
	buf: [32]string
	req, kind := parse_request("run", argv(&buf, prefix, {"--stall-recovery"}, GRANT, {"flow.json"}))
	if !testing.expect(t, kind == .Ok) {return}
	p, prompt, ok := rp.watch_policy(req.watch, req.deadline_ms)
	testing.expect(t, ok && p.check_ms == 30000 && p.stall_ms == 180000 && p.grace_ms == 90000)
	testing.expect(t, p.strategy == .Nudge && p.max_nudges == 2 && p.max_replacements == 2)
	testing.expect_value(t, prompt, rp.WATCH_DEFAULT_PROMPT)
	testing.expect(t, watch_request_valid(req))

	typed := req
	typed.watch.layer.check_s.value = 1
	testing.expect(t, !watch_request_valid(typed))
	typed = req
	typed.watch.prompt = "hidden"
	testing.expect(t, !watch_request_valid(typed))
	typed = req
	typed.prompt.has_limit = true
	testing.expect(t, !watch_request_valid(typed))
	typed = req
	typed.has_grant = false
	testing.expect(t, !watch_request_valid(typed))

	bad := [][]string{
		{"--stall-max-nudges", "0"},
		{"--stall-recovery", "--no-stall-recovery"},
		{"--no-stall-recovery", "--no-stall-recovery"},
		{"--stall-recovery", "--stall-recovery"},
		{"--stall-recovery", "--stall-seconds", "5", "--max-replacements", "1"},
		{"--stall-recovery", "--stall-strategy", "Nudge"},
		{"--stall-recovery", "--stall-nudge-grace-seconds", "0"},
		{"--stall-recovery", "--stall-check-interval-seconds", "01"},
		{"--stall-recovery", "--stall-check-interval-seconds", "181"},
		{"--stall-recovery", "--stall-threshold-seconds", "300"},
		{"--stall-recovery", "--stall-threshold-seconds", "18446744073709551615"},
		{"--stall-recovery", "--stall-max-handover-restarts", "33"},
		{"--stall-recovery", "--stall-nudge-prompt", "\u2003\t"},
		{"--stall-recovery", "--stall-nudge-prompt", "a\x00b"},
		{"--stall-recovery", "--stall-nudge-prompt", "\xff"},
	}
	for options in bad {
		_, kind = parse_request("run", argv(&buf, prefix, options, GRANT, {"flow.json"}))
		testing.expect_value(t, kind, Parse_Kind.Usage)
	}
	_, kind = parse_request("run", argv(&buf, prefix, GRANT, {"flow.json", "--stall-recovery"}))
	testing.expect_value(t, kind, Parse_Kind.Usage)
	req, kind = parse_request("run", argv(&buf, prefix, GRANT, {"--no-stall-recovery", "flow.json"}))
	testing.expect(t, kind == .Ok && req.watch == {} && req.progress == {})
	_, kind = parse_request("run", argv(&buf, prefix, GRANT, {"--max-steps", "--no-stall-recovery", "3", "flow.json"}))
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

@(test)
attempt_watch_codex_window_and_resume_argv :: proc(t: ^testing.T) {
	path: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &path, "/rh-watch-XXXXXX")
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	model, configured := fixture_model(t, root)
	if !configured {return}
	buf: [32]string
	prefix := []string{"--store", "/tmp/store-p", "--run-id", "5", WINDOW_FLAG}
	grant := []string{"--authorize-launch", "--watch-codex", "/fixture/peer", "--trusted-profile",
	                  "--model", model, "--workdir", "/fixture/work", "--home", "/fixture/work/private"}
	policy := []string{"--stall-recovery", "--stall-check-interval-seconds", "1",
	                   "--stall-threshold-seconds", "2", "--stall-nudge-grace-seconds", "3",
	                   "--stall-strategy", "rerun", "--stall-max-nudges", "0",
	                   "--stall-max-handover-restarts", "0", "--stall-nudge-prompt", "--watch-codex"}
	req, kind := parse_request("run", argv(&buf, prefix, policy, grant, {"flow.json"}))
	if !testing.expect(t, kind == .Ok) {return}
	p, prompt, ok := rp.watch_policy(req.watch, req.deadline_ms)
	testing.expect(t, ok && p.strategy == .Rerun && p.max_nudges == 0 && p.max_replacements == 0)
	testing.expect_value(t, prompt, "--watch-codex")
	testing.expect(t, req.durable_window && req.watch_grant && req.watch_trusted && req.grant.route == .Codex)
	baseline := watch_grant_commitment(req.grant, req.watch_trusted, 0)
	testing.expect(t, watch_grant_commitment(req.grant, false, 0) != baseline)
	testing.expect(t, watch_grant_commitment(req.grant, true, 1) != baseline)
	changed := req.grant
	changed.executable = "/fixture/substitute"
	testing.expect(t, watch_grant_commitment(changed, true, 0) != baseline)
	changed = req.grant
	changed.effort_medium = false
	testing.expect(t, !watch_codex_grant_valid(changed, true))

	req, kind = parse_request("resume", argv(&buf, prefix, grant))
	testing.expect(t, kind == .Ok && req.durable_window && req.watch_grant && req.watch == {})
	_, kind = parse_request("resume", argv(&buf, prefix, policy, grant))
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("resume", argv(&buf, prefix, grant[:3], grant[4:]))
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("resume", argv(&buf, prefix, grant[:4], grant[6:]))
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("resume", argv(&buf, prefix, grant, {"--node", "node"}))
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("run", argv(&buf, prefix, grant, {"flow.json"}))
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

@(test)
attempt_watch_manifest_binds_policy_prompt_and_window :: proc(t: ^testing.T) {
	watch := rp.Watch_Request{layer = {monitoring = .Enabled, max_replacements = {true, 0}},
	                          prompt_set = true, prompt = "resume from the checkpoint"}
	policy, prompt, ok := rp.watch_policy(watch, 300000)
	if !testing.expect(t, ok) {return}
	manifest := st.Watch_Manifest{
		mode = .Window, route = .Codex, strategy = .Nudge,
		run_id = 7, start_ms = 1000, deadline_ms = 300000, root_limit = 12,
		revision_limit = rs.MAX_REVISION,
		compiler = {0 = 1}, instance = {0 = 2}, source = {0 = 3}, window_pin = {0 = 4}, grant = {0 = 5},
		policy = rc.policy_digest(policy),
		check_ms = policy.check_ms, stall_ms = policy.stall_ms, grace_ms = policy.grace_ms,
		final_limit = policy.final_limit, max_nudges = policy.max_nudges,
		max_replacements = policy.max_replacements,
		prompt = {size = u32(len(prompt)), hash = sha256(transmute([]u8)prompt)},
	}
	bytes, digest, encoded := st.watch_manifest_encode(manifest)
	if !testing.expect(t, encoded) {return}
	h := rs.Header{
		identity = {run_id = manifest.run_id, definition = manifest.source},
		limit = manifest.root_limit, start_ms = manifest.start_ms, deadline_ms = manifest.deadline_ms,
		stall_ms = policy.stall_ms, monitored = true, watch = manifest.mode,
	}
	boot := [16]u8{0 = 9}
	h.identity.policy = watch_binding_policy(h, boot, digest)
	binding, built := build_watch_binding(h, boot, digest)
	if !testing.expect(t, built) {return}
	h_read, m_read, p_read, bound := open_watch_binding(binding[:], bytes[:], prompt)
	testing.expect(t, bound && h_read == h && m_read == manifest && p_read == policy)
	path: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &path, "/rh-watch-input-XXXXXX")
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	dir, device, _, walk := walk_root(root)
	if !testing.expect(t, walk == .None) {return}
	defer close_fd(dir)
	input: Watch_Input
	defer watch_input_clear(&input)
	testing.expect(t, watch_stage_input(dir, device, binding[:], bytes[:], prompt) == .None)
	testing.expect(t, watch_read_input(dir, device, binding[:], &input) == .None &&
	                  input.header == h && input.policy == policy && string(input.text[:len(prompt)]) == prompt)
	if !testing.expect(t, posix.unlinkat(posix.FD(dir), WATCH_PROMPT_NAME, {}) == .OK) {return}
	substituted_prompt := transmute([]u8)string("substitute")
	if !testing.expect(t, write_immutable(dir, WATCH_PROMPT_NAME, substituted_prompt, device) == .None) {return}
	testing.expect(t, watch_read_input(dir, device, binding[:], &input) == .Bad_Result && input == {})
	_, _, _, bound = decode_binding(binding[:])
	testing.expect(t, !bound)
	image := transmute([]u8)string("selected-watch-image")
	image_scratch: [64]u8
	ref, stage_reason := watch_stage_blob(dir, device, image, image_scratch[:])
	testing.expect(t, stage_reason == .None && ref == ref_of(image))
	retry, retry_reason := watch_stage_blob(dir, device, image, image_scratch[:])
	testing.expect(t, retry_reason == .None && retry == ref)
	n, read_reason := watch_read_blob(dir, device, ref, image_scratch[:])
	testing.expect(t, read_reason == .None && n == len(image) && string(image_scratch[:n]) == string(image))
	ref.hash[0] ~= 1
	_, read_reason = watch_read_blob(dir, device, ref, image_scratch[:])
	testing.expect(t, read_reason == .Missing)
	manifest_anchor, selected_head := digest, st.Digest{0 = 41}
	record := rs.Record{identity = h.identity, expected = 1, revision = 2, now_ms = h.start_ms, event = {op = .Reserve}}
	delta := st.Watch_Delta{revision = 2, sample_ms = record.now_ms, previous = manifest_anchor, expected_head = selected_head}
	row, attachment, row_ok := st.encode_watch_delta(delta, record)
	if !testing.expect(t, row_ok) {return}
	row_scratch: [st.WATCH_DELTA_BYTES]u8
	_, stage_reason = watch_stage_blob(dir, device, row[:], row_scratch[:])
	testing.expect(t, stage_reason == .None)
	reader := Watch_Delta_Reader{dir = dir, device = device, previous = manifest_anchor}
	next_head := st.Digest{0 = 42}
	testing.expect(t, !watch_read_selected_delta(&reader, next_head, selected_head, attachment, record))
	testing.expect(t, reader.previous == manifest_anchor)
	testing.expect(t, watch_read_selected_delta(&reader, selected_head, next_head, attachment, record))
	testing.expect(t, reader.previous == attachment && reader.last.revision == 2)
	wrong_mode := binding
	copy(wrong_mode[:8], BINDING_MAGIC_WATCH)
	outer := sha256(wrong_mode[:200])
	copy(wrong_mode[200:], outer[:])
	_, _, _, bound = open_watch_binding(wrong_mode[:], bytes[:], prompt)
	testing.expect(t, !bound)
	wrong_boot := binding
	wrong_boot[152] ~= 1
	outer = sha256(wrong_boot[:200])
	copy(wrong_boot[200:], outer[:])
	_, _, _, bound = open_watch_binding(wrong_boot[:], bytes[:], prompt)
	testing.expect(t, !bound)
	opened, decoded := st.watch_manifest_decode(bytes[:], digest)
	if !testing.expect(t, decoded && opened == manifest) {return}
	restored, restored_ok := watch_restore_policy(opened, prompt)
	testing.expect(t, restored_ok && restored == policy)
	_, restored_ok = watch_restore_policy(opened, "resume from the wrong point")
	testing.expect(t, !restored_ok)
	opened.max_replacements += 1
	_, restored_ok = watch_restore_policy(opened, prompt)
	testing.expect(t, !restored_ok)
	substitute, _, substitute_ok := st.watch_manifest_encode(opened)
	if !testing.expect(t, substitute_ok) {return}
	_, decoded = st.watch_manifest_decode(substitute[:], digest)
	testing.expect(t, !decoded)
	_, decoded = st.watch_manifest_decode(bytes[:len(bytes)-1], digest)
	testing.expect(t, !decoded)
	manifest.mode = .Normal
	_, _, encoded = st.watch_manifest_encode(manifest)
	testing.expect(t, !encoded)
}
