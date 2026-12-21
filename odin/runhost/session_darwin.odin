#+build darwin
package runhost

import fr "../flowrun"

session_main :: proc(args: []string) -> int {
	if len(args) > 0 && args[0] == "result" {return session_result_main(args[1:])}
	fr.native_ignore_sigpipe()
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
	receipt, reason := session_read(args[3], id)
	if reason != .None {
		_ = fr.native_write(.Err, "noko session: error: confirmed receipt unavailable\n")
		return 1
	}
	status := session_status(receipt)
	header, _, _, _ := decode_binding(receipt.binding[:])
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
