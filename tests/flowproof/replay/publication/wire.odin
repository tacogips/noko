package publication

import "core:encoding/json"

Wire_Total :: struct {
	requests, preview_gets, live_gets, reconciliation_gets, draft_posts, message_sends: int,
	method, path: json.String,
	reviewed_bytes: bool,
}

// Read the peer ledger independently of the producer's normalized counters.
// At this boundary only real provider requests enter the delta.
check_wire :: proc(op: json.String, raw, state: json.Object, total: ^Wire_Total, d: Difference) -> bool {
	if dispatch, exists := raw["wire"]; exists {
		delta, descriptor := dispatch.(json.Array)
		if !descriptor do return fail(d, "raw.wire", "expected peer ledger array")
		for event in delta {
			request, valid := event.(json.Object)
			if !valid || len(request) != 6 do return fail(d, "raw.wire", "invalid peer ledger event")
			method, method_ok := request["method"].(json.String)
			path, path_ok := request["path"].(json.String)
			bytes_equal, byte_check := request["byteEqual"].(json.Boolean)
			digest, digest_ok := request["digest"].(json.String)
			size, size_ok := request["size"].(json.Integer)
			if !method_ok || !path_ok || !byte_check || !digest_ok || len(digest) != 64 || !size_ok || size < 0 {
				return fail(d, "raw.wire", "invalid method, route or body evidence")
			}
			if method == "GET" {
				if size != 0 do return fail(d, "raw.wire.size", "GET sent a body")
				switch op {
				case "approve": total.preview_gets += 1
				case "reconcile": total.reconciliation_gets += 1
				case "attempt", "resume", "race_claim": total.live_gets += 1
				case: return fail(d, "raw.wire.method", "read outside approval, invocation or reconciliation")
				}
				continue
			}
			if method != "POST" && method != "PATCH" do return fail(d, "raw.wire.method", "unexpected mutation verb")
			if op != "attempt" && op != "resume" && op != "race_claim" {
				return fail(d, "raw.wire.method", "mutation outside invocation")
			}
			total.requests += 1
			total.method = method
			total.path = path
			total.reviewed_bytes = bool(bytes_equal)
			if size == 0 do return fail(d, "raw.wire.size", "mutation sent no body")
			if method == "POST" && path == "/gmail/v1/users/me/drafts" do total.draft_posts += 1
			if method == "POST" && path == "/gmail/v1/users/me/messages/send" do total.message_sends += 1
		}
	}
	wire, ok := state["wire"].(json.Object)
	if !ok do return fail(d, "st.wire", "missing model record")
	counters := [?]struct {field: string, count: int}{
		{"requests", total.requests}, {"previewGets", total.preview_gets}, {"liveGets", total.live_gets},
		{"reconciliationGets", total.reconciliation_gets}, {"draftPosts", total.draft_posts},
		{"messageSends", total.message_sends},
	}
	for counter in counters {
		if n, valid := bigint(wire[counter.field]); !valid || n != i64(counter.count) {
			return fail(d, counter.field, "peer ledger count differs")
		}
	}
	model_method, _ := wire["method"].(json.String)
	model_path, _ := wire["path"].(json.String)
	model_bytes, _ := wire["reviewedBytes"].(json.Boolean)
	if model_method != total.method do return fail(d, "st.wire.method", "peer ledger method differs")
	if model_path != total.path do return fail(d, "st.wire.path", "peer ledger route differs")
	if bool(model_bytes) != total.reviewed_bytes do return fail(d, "st.wire.reviewedBytes", "peer byte equality differs")
	return true
}
