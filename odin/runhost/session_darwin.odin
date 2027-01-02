#+build darwin
package runhost

import fr "../flowrun"

// noko session events ID --store ROOT [--after N] [--limit N]
// Parse everything before opening anything. Usage errors exit 2, read
// failures exit 1 and both leave stdout empty. The response is built whole.
session_events_main :: proc(args: []string) -> int {
	usage :: "noko session: error: usage\n"
	if len(args) < 4 || len(args) > 8 || len(args) % 2 != 0 {
		_ = fr.native_write(.Err, usage)
		return 2
	}
	id, id_ok := canonical_run_id(args[1])
	if !id_ok || args[2] != "--store" || !root_spelling_ok(args[3]) {
		_ = fr.native_write(.Err, usage)
		return 2
	}
	after: u64
	limit: u64 = SESSION_EVENTS_DEFAULT_LIMIT
	seen_after, seen_limit := false, false
	for i := 4; i < len(args); i += 2 {
		v, ok := canonical_u64(args[i + 1])
		switch args[i] {
		case "--after":
			if seen_after || !ok {_ = fr.native_write(.Err, usage); return 2}
			seen_after, after = true, v
		case "--limit":
			if seen_limit || !ok {_ = fr.native_write(.Err, usage); return 2}
			seen_limit, limit = true, v
		case:
			_ = fr.native_write(.Err, usage)
			return 2
		}
	}
	if !events_args_ok(id, after, limit) {
		_ = fr.native_write(.Err, usage)
		return 2
	}
	page, reason := session_events(args[3], id, after, limit)
	if reason != .None {
		_ = fr.native_write(.Err, "noko session: error: confirmed events unavailable\n")
		return 1
	}
	storage: [1 << 17]u8
	b := Builder{buf = storage[:], ok = true}
	format_event_page(&b, &page)
	if !b.ok || !fr.native_write(.Out, string(storage[:b.n])) {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}

session_main :: proc(args: []string) -> int {
	if len(args) > 0 && args[0] == "result" {return session_result_main(args[1:])}
	fr.native_ignore_sigpipe()
	if len(args) > 0 && (args[0] == "list" || args[0] == "latest") {return session_directory_main(args)}
	if len(args) > 0 && (args[0] == "reconcile" || args[0] == "prune") {return session_maintenance_main(args)}
	if len(args) >= 1 && args[0] == "events" {
		return session_events_main(args)
	}
	if len(args) >= 1 && args[0] == "diff" {
		return session_diff_main(args)
	}
	if len(args) > 0 && args[0] == "family" {return session_family_main(args)}
	if len(args) >= 1 && args[0] == "lineage" {
		return session_lineage_main(args)
	}
	if len(args) > 0 {
		if _, report := report_action_of(args[0]); report {return session_report_main(args)}
	}
	valid := len(args) == 4 || len(args) == 6
	if valid {
		_, id_ok := canonical_run_id(args[1])
		valid = args[0] == "status" && id_ok && args[2] == "--store" && root_spelling_ok(args[3])
		if len(args) == 6 {
			valid = valid && args[4] == "--output" && args[5] == "json"
		}
	}
	if !valid {
		_ = fr.native_write(.Err, "noko session: error: usage\n")
		return 2
	}
	id, _ := canonical_run_id(args[1])
	receipt, reason := session_read_observed(args[3], id, nil, nil, allow_catalog = true)
	if reason != .None {
		_ = fr.native_write(.Err, "noko session: error: confirmed receipt unavailable\n")
		return 1
	}
	status := session_status(receipt)
	header, _, _, _ := decode_binding(receipt.binding[:])
	if catalog_binding_kind(receipt.binding[:]) != .Invalid {
		header, _, _, _ = decode_binding_catalog(receipt.binding[:])
	}
	storage: [1 << 17]u8
	b := Builder{buf = storage[:], ok = true}
	if len(args) == 6 {bput(&b, "{\"session\":{\"sessionId\":\"")} else {bput(&b, "sessionId: ")}
	bput_u64(&b, status.session_id)
	if len(args) == 6 {bput(&b, "\",\"revision\":\"")} else {bput(&b, "\nrevision: ")}
	bput_u64(&b, status.revision)
	if len(args) == 6 {bput(&b, "\",\"definition\":\"")} else {bput(&b, "\ndefinition: ")}
	bput_hex32(&b, header.identity.definition)
	if len(args) == 6 {bput(&b, "\",\"policy\":\"")} else {bput(&b, "\npolicy: ")}
	bput_hex32(&b, header.identity.policy)
	if len(args) == 6 {bput(&b, "\",\"digest\":\"")} else {bput(&b, "\ndigest: ")}
	bput_hex32(&b, receipt.chain)
	if len(args) == 6 {bput(&b, "\",\"terminal\":" )} else {bput(&b, "\nterminal: ")}
	if !status.terminal {bput(&b, "null")} else {bput_terminal(&b, receipt.terminal, false)}
	if len(args) == 6 {bput(&b, "}}")}
	bput(&b, "\n")
	if !b.ok || !fr.native_write(.Out, string(storage[:b.n])) {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}
