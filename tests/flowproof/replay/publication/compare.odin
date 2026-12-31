package publication

import "core:encoding/json"
import "core:encoding/hex"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

SOURCE :: "tests/flowproof/publication.qnt"
MAX_ROWS :: 61
MAX_BYTES :: 32 * 1024 * 1024

Difference :: struct {
	source: string,
	step: int,
	arena: mem.Allocator,
}

fail :: proc(d: Difference, field, detail: string) -> bool {
	fmt.eprintf("%s step %d %s: %s\n", d.source, d.step, field, detail)
	return false
}

// check_trace compares one complete publication ITF file against observations
// made by publication.py. All decoded values are owned by the local arena.
check_trace :: proc(path, observation: string, a: mem.Allocator) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, block_allocator = a, array_allocator = a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	d := Difference{path, 0, scratch}
	trace, trace_digest, ok := read_document(path, d)
	if !ok do return false
	observed, _, observed_ok := read_document(observation, d)
	if !observed_ok do return false
	if len(trace) != 3 || len(observed) != 3 do return fail(d, "envelope", "unexpected record fields")
	expected_digest, digest_ok := observed["traceDigest"].(json.String)
	decoded: [32]u8
	if !digest_ok || len(expected_digest) != 64 do return fail(d, "traceDigest", "missing input digest")
	if n, valid := hex.decode_into_buffer(transmute([]byte)string(expected_digest), decoded[:]); !valid ||
	   len(n) != len(decoded) || trace_digest != decoded {
		return fail(d, "traceDigest", "observation belongs to different input bytes")
	}
	meta, meta_ok := trace["#meta"].(json.Object)
	vars, vars_ok := trace["vars"].(json.Array)
	rows, rows_ok := trace["states"].(json.Array)
	actual, actual_ok := observed["rows"].(json.Array)
	if !meta_ok || !vars_ok || !rows_ok || !actual_ok do return fail(d, "envelope", "missing ITF or observation records")
	source, source_ok := meta["source"].(json.String)
	format, format_ok := meta["format"].(json.String)
	status, status_ok := meta["status"].(json.String)
	obs_source, obs_source_ok := observed["source"].(json.String)
	if !source_ok || !valid_source(string(source)) || !format_ok || format != "ITF" ||
	   !status_ok || status != "ok" || !obs_source_ok || obs_source != SOURCE {
		return fail(d, "#meta", "wrong source, format or producer status")
	}
	seen: bit_set[0..=2]
	for v in vars {
		name, name_ok := v.(json.String)
		if !name_ok do return fail(d, "vars", "non-string variable name")
		switch name {
		case "answer": seen += {0}
		case "inp":    seen += {1}
		case "st":     seen += {2}
		}
	}
	if len(vars) != 3 || card(seen) != 3 || len(rows) < 1 || len(rows) > MAX_ROWS || len(rows) != len(actual) {
		return fail(d, "envelope", "unexpected variables or row count")
	}
	wire: Wire_Total
	for row, index in rows {
		d.step = index
		if !compare_row(row, actual[index], &wire, d) do return false
	}
	return true
}

valid_source :: proc(source: string) -> bool {
	if source == SOURCE do return true
	for run in ([?]string{"claim_run", "receipt_run", "pending_run", "staged_run", "committed_run",
	                      "partial_run", "stale_run", "draft_run", "created_run"}) {
		if strings.has_prefix(source, SOURCE) {
			tail := source[len(SOURCE):]
			if strings.has_prefix(tail, "::") && tail[2:] == run ||
			   strings.has_prefix(tail, " ") && tail[1:] == run {return true}
		}
	}
	return false
}

read_document :: proc(path: string, d: Difference) -> (json.Object, [32]u8, bool) {
	info, info_err := os.stat(path, d.arena)
	if info_err != nil || info.type != .Regular || info.size < 1 || info.size > MAX_BYTES {
		return nil, {}, fail(d, "file", "absent, nonregular, empty or oversized JSON")
	}
	bytes, read_err := os.read_entire_file(path, d.arena)
	if read_err != nil || len(bytes) != int(info.size) || !utf8.valid_string(string(bytes)) ||
	   strings.index_byte(string(bytes), 0) >= 0 {
		return nil, {}, fail(d, "file", "could not read exact UTF-8 JSON")
	}
	value, err := json.parse(bytes, .JSON, true, d.arena)
	doc, ok := value.(json.Object)
	if err != nil || !ok do return nil, {}, fail(d, "file", "malformed JSON object")
	digest: [32]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return doc, digest, true
}

compare_row :: proc(expected, observation: json.Value, wire: ^Wire_Total, d: Difference) -> bool {
	row, row_ok := expected.(json.Object)
	got, got_ok := observation.(json.Object)
	if !row_ok || !got_ok || len(row) != 4 || len(got) != 6 do return fail(d, "row", "invalid fields")
	meta, meta_ok := row["#meta"].(json.Object)
	row_index, row_index_ok := meta["index"].(json.Integer)
	obs_index, obs_index_ok := got["index"].(json.Integer)
	if !meta_ok || len(meta) != 1 || !row_index_ok || !obs_index_ok ||
	   row_index != json.Integer(d.step) || obs_index != row_index {
		return fail(d, "#meta.index", "row index mismatch")
	}
	inp, inp_ok := row["inp"].(json.Object)
	st, st_ok := row["st"].(json.Object)
	reply, reply_ok := row["answer"].(json.Object)
	raw, raw_ok := got["raw"].(json.Object)
	if !inp_ok || !st_ok || !reply_ok || !raw_ok {
		return fail(d, "row", "invalid publication record shape")
	}
	if !model_shape(inp, "inp", d) || !model_shape(st, "st", d) || !model_shape(reply, "answer", d) do return false
	op, _ := inp["op"].(json.String)
	if (d.step == 0) != (op == "init") do return fail(d, "inp.op", "misplaced initialization")
	if !same_model_value(inp, got["inp"], "inp", d) do return false
	if !same_model_value(st, got["st"], "st", d) do return false
	observed_answer, answer_ok := got["answer"].(json.Object)
	if !answer_ok do return fail(d, "answer", "missing observation")
	clock, clock_exists := got["clock"]
	if !clock_exists do return fail(d, "clock", "missing observation field")
	isolated, _ := inp["isolatedStatus"].(json.Boolean)
	if isolated {
		family, _ := st["family"].(json.String)
		seconds, seconds_ok := bigint(inp["seconds"])
		if op != "family_status" || family != "gmail.draft_create" || !seconds_ok ||
		   !draft_clock_status(clock, seconds, &observed_answer, d) {
			return fail(d, "clock", "invalid explicit Gmail status evidence")
		}
	} else if _, is_null := clock.(json.Null); !is_null {
		return fail(d, "clock", "unexpected explicit Gmail status evidence")
	}
	if !same_model_value(reply, observed_answer, "answer", d) do return false
	if !check_wire(op, raw, st, wire, d) do return false
	if wrike_commit, exists := raw["wrikeCommit"]; exists && !check_wrike_commit(wrike_commit, d) {
		return fail(d, "st.claim.key", "committed Wrike receipt does not match its authenticated dispatch")
	}
	if physical, exists := raw["gmailClaim"]; exists && !draft_claim_matches(physical, d) {
		return fail(d, "st.claim.key", "authenticated Gmail dispatch differs from physical journal")
	}
	if _, timed := raw["unsupportedClock"].(json.Integer); timed {
		return fail(d, "inp.seconds", "live Gmail workflow ran at real time; explicit invocation clock unavailable")
	}
	return true
}

Field :: struct {
	name: string,
	kind: u8,
}

// Record keys and scalar types are checked independently of the observation
// JSON. The nested records have no optional fields or untyped values.
fields_of :: proc(name: string) -> []Field {
	switch name {
	case "inp": return INPUT_FIELDS[:]
	case "st": return STATE_FIELDS[:]
	case "answer": return ANSWER_FIELDS[:]
	case "claim": return CLAIM_FIELDS[:]
	case "wire": return WIRE_FIELDS[:]
	case "evidence": return EVIDENCE_FIELDS[:]
	case "journalA", "journalB": return JOURNAL_FIELDS[:]
	case "key", "activeKey", "receiptKey", "uncertainKey": return KEY_FIELDS[:]
	}
	return nil
}

INPUT_FIELDS := [?]Field{{"op",'s'}, {"family",'s'}, {"contender",'s'}, {"seconds",'i'}, {"confirmation",'s'},
                        {"reply",'s'}, {"barrier",'s'}, {"reader",'s'}, {"isolatedStatus",'b'}}
STATE_FIELDS := [?]Field{{"family",'s'}, {"approved",'b'}, {"correlated",'b'}, {"observedSchedule",'s'},
                        {"claim",'o'}, {"wire",'o'}, {"evidence",'o'}, {"journalA",'o'}, {"journalB",'o'},
                        {"raceReady",'b'}, {"refusedPeer",'s'}, {"exactRecovery",'s'}, {"checkedFamily",'b'}}
ANSWER_FIELDS := [?]Field{{"exitCode",'i'}, {"decision",'s'}, {"familyState",'s'}, {"statusExit",'i'},
                         {"firstId",'s'}, {"secondId",'s'}, {"slots",'i'}}
CLAIM_FIELDS := [?]Field{{"owner",'s'}, {"key",'o'}, {"exact",'b'}, {"seconds",'i'}, {"cutAt",'s'}}
KEY_FIELDS := [?]Field{{"owner",'s'}, {"ordinal",'i'}, {"serial",'s'}, {"wave",'i'}, {"item",'i'}}
EVIDENCE_FIELDS := [?]Field{{"familyState",'s'}, {"firstId",'s'}, {"secondId",'s'}, {"slots",'i'}}
WIRE_FIELDS := [?]Field{{"requests",'i'}, {"method",'s'}, {"path",'s'}, {"owner",'s'}, {"reviewedBytes",'b'},
                       {"draftPosts",'i'}, {"messageSends",'i'}, {"previewGets",'i'}, {"liveGets",'i'}, {"reconciliationGets",'i'}}
JOURNAL_FIELDS := [?]Field{{"started",'b'}, {"literalReceipt",'b'}, {"followingReceipt",'b'}, {"activeKey",'o'},
                          {"staged",'b'}, {"receiptKey",'o'}, {"disposition",'s'}, {"nativeOutput",'s'},
                          {"outputFirst",'s'}, {"outputSecond",'s'}, {"cause",'s'}, {"uncertainKey",'o'},
                          {"sink",'s'}, {"adapter",'s'}}

model_shape :: proc(record: json.Object, name: string, d: Difference) -> bool {
	fields := fields_of(name)
	if len(fields) == 0 || len(fields) != len(record) do return fail(d, name, "unexpected field count")
	for field in fields {
		val, exists := record[field.name]
		if !exists do return fail(d, field.name, "missing ITF field")
		switch field.kind {
		case 's':
			if _, ok := val.(json.String); !ok do return fail(d, field.name, "expected ITF string")
		case 'b':
			if _, ok := val.(json.Boolean); !ok do return fail(d, field.name, "expected ITF boolean")
		case 'i':
			if _, ok := bigint(val); !ok do return fail(d, field.name, "expected canonical ITF integer")
		case 'o':
			nested, ok := val.(json.Object)
			if !ok || !model_shape(nested, field.name, d) do return false
		case:
			return false
		}
	}
	return true
}

bigint :: proc(v: json.Value) -> (i64, bool) {
	object, ok := v.(json.Object)
	if !ok || len(object) != 1 do return 0, false
	marked, present := object["#bigint"].(json.String)
	if !present || len(marked) == 0 || len(marked) > 20 do return 0, false
	s := string(marked)
	digits := s[1:] if s[0] == '-' else s
	if len(digits) == 0 || (digits[0] == '0' && s != "0") do return 0, false
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > '9' do return 0, false
	}
	return strconv.parse_i64(s, 10)
}

same_model_value :: proc(want, got: json.Value, field: string, d: Difference) -> bool {
	#partial switch value in want {
	case json.Object:
		if n, ok := bigint(want); ok {
			g, is_int := got.(json.Integer)
			if is_int && i64(g) == n do return true
			fmt.eprintf("%s step %d %s: expected %d, observed %v\n", d.source, d.step, field, n, got)
			return false
		}
		actual, ok := got.(json.Object)
		if !ok || len(actual) != len(value) do return fail(d, field, "different record shape")
		names, alloc_err := make([]string, len(value), d.arena)
		if alloc_err != nil do return fail(d, field, "allocation failed")
		i := 0
		for key in value {
			names[i] = key
			i += 1
		}
		slice.sort(names)
		for key in names {
			observed, has_key := actual[key]
			qualified, name_err := strings.concatenate({field, ".", key}, d.arena)
			if !has_key || name_err != nil do return fail(d, field, "missing record member")
			if !same_model_value(value[key], observed, qualified, d) do return false
		}
		return true
	case json.String:
		g, ok := got.(json.String)
		if ok && value == g do return true
	case json.Boolean:
		g, ok := got.(json.Boolean)
		if ok && value == g do return true
	}
	fmt.eprintf("%s step %d %s: expected %v, observed %v\n", d.source, d.step, field, want, got)
	return false
}
