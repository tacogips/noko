package x

import "core:crypto/hash"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import soc "../soceffects"
import "spec"

Media_Processing_State :: enum u8 {Invalid, Ready, Waiting, Failed}

Media_Processing :: struct {
	state: Media_Processing_State,
	delay_seconds: u64,
}

media_poll_delay :: proc(dm: bool, reported: u64 = 1) -> u64 {
	return min(max(u64(1), reported), 60 if dm else 5)
}

@(private)
media_uint :: proc(node: soc.JSON_Node) -> (u64, bool) {
	if node.kind != .Number && node.kind != .String {return 0, false}
	if len(node.text) == 0 || len(node.text) > 20 {return 0, false}
	for c in transmute([]u8)node.text {
		if c < '0' || c > '9' {return 0, false}
	}
	used: int
	n, ok := strconv.parse_u64(node.text, 10, &used)
	return n, ok && used == len(node.text)
}

@(private)
media_valid_id :: proc(id: string) -> bool {
	_, ok := media_uint({kind = .String, text = id})
	return ok && (len(id) == 1 || id[0] != '0')
}

@(private)
media_provider_id :: proc(root: soc.JSON_Node, legacy: bool, standalone: bool = false) -> (string, bool) {
	found: string
	data, has_data := soc.json_member(root, "data")
	if has_data && data.kind != .Object && (!standalone || data.kind != .Null) {return "", false}
	for container in ([?]soc.JSON_Node{root, data}) {
		for key in ([?]string{"id", "media_id", "media_id_string"}) {
			field, present := soc.json_member(container, key)
			if !present {continue}
			// Check redundant ID echoes for contradictions, including
			// aliases outside the designated source for this protocol.
			if !media_valid_id(field.text) || (field.kind != .Number && field.kind != .String) ||
			   (key == "media_id_string" && field.kind != .String) {return "", false}
			if found != "" && found != field.text {return "", false}
			found = field.text
		}
	}
	authoritative := false
	for key in ([?]string{"id", "media_id"}) {
		_, has := soc.json_member(data, key)
		authoritative = authoritative || (!legacy && has)
	}
	_, has_root := soc.json_member(root, "media_id")
	_, has_legacy := soc.json_member(root, "media_id_string")
	_, has_id := soc.json_member(root, "id")
	return found, found == "" || has_root || ((legacy || standalone) && has_legacy) ||
	       (standalone && has_id) || authoritative
}

@(private)
media_echo_number :: proc(root: soc.JSON_Node, key: string, expected: u64) -> bool {
	data, _ := soc.json_member(root, "data")
	for container in ([?]soc.JSON_Node{root, data}) {
		if field, present := soc.json_member(container, key); present {
			number, ok := media_uint(field)
			if !ok || number != expected {return false}
		}
	}
	return true
}

@(private)
media_processing_node :: proc(info: soc.JSON_Node, dm: bool) -> Media_Processing {
	state, ok := member_kind(info, "state", .String)
	if !ok {return {}}
	report := u64(1)
	if delay, seen := soc.json_member(info, "check_after_secs"); seen {
		if delay.kind != .Number {return {}}
		report, ok = media_uint(delay)
		if !ok {return {}}
	}
	_, has_error := soc.json_member(info, "error")
	if has_error && state.text != "failed" {return {}}
	switch state.text {
	case "succeeded": return {state = .Ready}
	case "pending", "in_progress": return {.Waiting, media_poll_delay(dm, report)}
	case "failed": return {state = .Failed}
	}
	return {}
}

@(private)
media_processing_object :: proc(root: soc.JSON_Node, dm, require_positive: bool) -> Media_Processing {
	data, _ := soc.json_member(root, "data")
	top, a := soc.json_member(root, "processing_info")
	nested, b := soc.json_member(data, "processing_info")
	if !a && !b {return {} if require_positive else {state = .Ready}}
	parsed := media_processing_node(top if a else nested, dm)
	if a && b {
		// The two spellings describe one state. Reject conflicting raw states,
		// even if they map to the same scheduling category or clamped delay.
		top_state, _ := soc.json_member(top, "state")
		nested_state, _ := soc.json_member(nested, "state")
		top_delay, top_has := soc.json_member(top, "check_after_secs")
		nested_delay, nested_has := soc.json_member(nested, "check_after_secs")
		if parsed != media_processing_node(nested, dm) || top_state.text != nested_state.text ||
		   top_has != nested_has || top_delay.text != nested_delay.text {return {}}
	}
	return parsed
}

@(private)
media_response_root :: proc(response: ^soc.Response, a: mem.Allocator) -> (soc.JSON_Node, bool) {
	if response == nil || response.status < 200 || response.status >= 300 {return {}, false}
	if len(response.body) == 0 {return {kind = .Object}, true}
	root, valid := reply_object(response, a)
	if !valid || provider_errors(root) {return {}, false}
	for key in ([?]string{"error", "error_code", "errorCode"}) {
		if _, exists := soc.json_member(root, key); exists {return {}, false}
	}
	if ok, exists := soc.json_member(root, "ok"); exists && (ok.kind != .Bool || !ok.flag) {return {}, false}
	return root, true
}

@(private)
media_evidence :: proc(response: ^soc.Response) -> soc.Digest {
	evidence: soc.Digest
	hash.hash_bytes_to_buffer(.SHA256, response.body, evidence[:])
	return evidence
}

@(private)
media_outcome_id :: proc(outcome: ^soc.Outcome) -> (string, bool) {
	if outcome == nil || int(outcome.correlation_len) > len(outcome.correlation) {return "", false}
	id := string(outcome.correlation[:outcome.correlation_len])
	return id, media_valid_id(id)
}

// The shared owner obtains this descriptor from the sealed FINALIZE recipe.
// Persist/reconstruct it only through the authenticated plan, never from argv
// or a provider reply. It contains no file handles or credential values.
Media_Status_Recipe :: struct {
	phase: Media_Phase,
	ordinal: u32,
	dm, legacy: bool,
	prefix: string,
	limits: soc.Wire_Limits,
}

media_status_recipe :: proc(state: ^Media_Operation, ordinal: u32) -> (Media_Status_Recipe, bool) {
	row, ok := media_phase(state, ordinal)
	if !ok || row.kind != .Finalize {return {}, false}
	binding, bound := media_right_binding(state, spec.secondary_right(.Media_Status))
	if !bound {return {}, false}
	row.kind, row.right, row.access, row.request_limit = .Status, spec.secondary_right(.Media_Status),
		binding.access, binding.request_limit
	return {row, ordinal, state.dm, state.legacy, state.prefix, state.options.limits}, true
}

@(private)
media_status_id :: proc(recipe: Media_Status_Recipe, original: ^soc.Outcome) -> (string, bool) {
	row := recipe.phase
	if recipe.ordinal == 0 || row.kind != .Status || row.right != spec.secondary_right(.Media_Status) ||
	   !media_binding_valid({row.access, row.request_limit}, row.right) || original == nil ||
	   original.intent == {} || original.phase != recipe.ordinal ||
	   original.confirmed != original.phase-1 || original.acknowledged != row.before {return "", false}
	if recipe.legacy {
		if recipe.dm || row.authority != MEDIA_UPLOAD_AUTHORITY || recipe.prefix != "OAuth " {return "", false}
	} else if !soc.host_allowed(.X, row.authority) ||
	          (recipe.prefix != "Bearer " && (recipe.prefix != "OAuth " || !recipe.dm)) {return "", false}
	if original.category != .Pending && original.category != .Unknown && original.category != .Unsent {
		return "", false
	}
	if original.category == .Pending && (!original.durable || original.evidence == {}) {return "", false}
	return media_outcome_id(original)
}

// Construct and authorize the exact read. No file is needed on reopen.
media_status_wire :: proc(recipe: Media_Status_Recipe, original: ^soc.Outcome, user: rawptr,
                          authorize: Media_Authorize_Wire, a: mem.Allocator) -> (soc.Wire, bool) {
	id, ok := media_status_id(recipe, original)
	if !ok || authorize == nil {return {}, false}
	row := recipe.phase
	path := "/2/media/upload?media_id="
	if recipe.legacy {path = MEDIA_LEGACY_UPLOAD_PATH + "?command=STATUS&media_id="}
	target, err := strings.concatenate({path, id}, a)
	if err != nil {return {}, false}
	wire := soc.Wire{method = .GET, authority = row.authority, target = target, correlation = id,
		limits = recipe.limits, credential = soc.Credential{row.authority, "Authorization", recipe.prefix, nil}}
	if recipe.legacy {wire.x_upload = .Status}
	if _, valid := soc.wire_digest(&wire); !valid {return {}, false}
	token, allowed := authorize(user, row, wire, a)
	if !allowed || token == nil {return {}, false}
	wire.credential = soc.Credential{row.authority, "Authorization", recipe.prefix, token}
	return wire, true
}

// Only explicit succeeded, with a checked returned upload ID, can resolve a
// Pending finalization or an uncertain finalization claim. A failed observation
// is returned separately so the driver can stop immediately.
media_status_match :: proc(recipe: Media_Status_Recipe, original: ^soc.Outcome, response: ^soc.Response,
                           a: mem.Allocator) -> (soc.Verified_Verdict, soc.Receipt, Media_Processing) {
	id, ok := media_status_id(recipe, original)
	if !ok {return {}, {}, {}}
	root, decoded := media_response_root(response, a)
	if !decoded {return {}, {}, {}}
	reported, consistent := media_provider_id(root, recipe.legacy)
	if !consistent || reported != id {return {}, {}, {}}
	processing := media_processing_object(root, recipe.dm, true)
	receipt := soc.Receipt{correlation = id, evidence = media_evidence(response), acknowledged = recipe.phase.after}
	switch processing.state {
	case .Ready:
		receipt.category = .Complete
		return .Effect, receipt, processing
	case .Waiting:
		receipt.category = .Pending
		return .Pending, receipt, processing
	case .Invalid, .Failed:
		return {}, {}, processing
	}
	return {}, {}, {}
}

// The locked driver waits before charging the next request and still checks
// liveness and the exact bound read right at charge, send and resolution.
media_poll_wait :: proc(ctx: ^soc.Context, dm: bool, processing: Media_Processing) -> bool {
	if processing.state != .Waiting || !media_live(ctx) {return false}
	now := time.tick_now()
	delay := time.Duration(media_poll_delay(dm, processing.delay_seconds)) * time.Second
	if time.tick_diff(now, ctx.deadline) <= delay {return false}
	until := time.tick_add(now, delay)
	for media_live(ctx) {
		left := time.tick_diff(time.tick_now(), until)
		if left <= 0 {return true}
		time.sleep(min(left, 50*time.Millisecond))
	}
	return false
}

// Delay is advisory and is derived from the same reply that matched Pending.
// The driver must retain it only while that receipt is current.
media_finalize_processing :: proc(response: ^soc.Response, dm: bool, a: mem.Allocator) -> Media_Processing {
	root, valid := media_response_root(response, a)
	if !valid {return {}}
	return media_processing_object(root, dm, false)
}
