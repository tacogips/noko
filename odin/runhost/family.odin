#+build darwin
package runhost

// Local child reservations (docs/migration/noko-child-reservation.md). This
// file holds the pure parts of the family host: argv parsing, the immutable
// host evidence codecs and the bounded read projection. Nothing here opens a
// file, samples a clock or touches a store.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

Family_Verb :: enum u8 {
	Run_Child,
	Resume_Child,
	Cancel_Child,
}

HELP_RUN_CHILD :: "usage: noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD\n" +
	"Binds the second step of PARENT to one call of CHILD and runs both under one journal.\n" +
	"example: noko workflow run-child --store \"$ROOT\" --run-id 7 \"$PARENT\" \"$CHILD\"\n"
HELP_RESUME_CHILD :: "usage: noko workflow resume-child --store ROOT --run-id N\n"
HELP_CANCEL_CHILD :: "usage: noko workflow cancel-child --store ROOT --run-id N\n"
HELP_SESSION_FAMILY :: "usage: noko session family N --store ROOT [--output json]\n"

// Names under the private h-IDHEX host directory. All are written once and
// never changed except the receipt, which only moves forward.
FAMILY_FILE_PARENT :: "source"
FAMILY_FILE_CHILD :: "child"
FAMILY_FILE_INPUT :: "input"
FAMILY_FILE_BINDING :: "fbind"
FAMILY_FILE_RECEIPT :: "frcpt"

FAMILY_RECEIPT_MAGIC :: "NKOFRC01"
FAMILY_RECEIPT_BYTES :: 8 + st.FAMILY_HEADER_BYTES + 8 + 32 + 1 + 445 + 32
FAMILY_OUTPUT_BYTES :: 4096

Family_Request :: struct {
	verb:        Family_Verb,
	root:        string,
	run_id:      u64,
	max_steps:   u32,
	deadline_ms: u64,
	parent:      string, // Run_Child only
	child:       string, // Run_Child only
}

family_verb_name :: proc "contextless" (v: Family_Verb) -> string {
	switch v {
	case .Run_Child: return "run-child"
	case .Resume_Child: return "resume-child"
	case .Cancel_Child: return "cancel-child"
	}
	return "run-child"
}

family_help_text :: proc "contextless" (v: Family_Verb) -> string {
	switch v {
	case .Run_Child: return HELP_RUN_CHILD
	case .Resume_Child: return HELP_RESUME_CHILD
	case .Cancel_Child: return HELP_CANCEL_CHILD
	}
	return HELP_RUN_CHILD
}

family_verb_of :: proc(name: string) -> (Family_Verb, bool) {
	switch name {
	case "run-child": return .Run_Child, true
	case "resume-child": return .Resume_Child, true
	case "cancel-child": return .Cancel_Child, true
	}
	return .Run_Child, false
}

@(private)
operand_ok :: proc(s: string) -> bool {
	return len(s) > 0 && s[0] != '-' && no_nul(s)
}

// Bounded canonical decimal in 1..max. Reuses the run ID grammar.
@(private)
bounded_decimal :: proc(s: string, max: u64) -> (u64, bool) {
	v, ok := canonical_run_id(s)
	return v, ok && v <= max
}

// Pure argv boundary. Nothing is opened. Extra options and operands are usage.
parse_family_request :: proc(verb: string, tail: []string) -> (Family_Request, Parse_Kind) {
	v, known := family_verb_of(verb)
	if !known {return {}, .Usage}
	req := Family_Request{verb = v, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	if len(tail) == 1 && tail[0] == "--help" {return req, .Help}
	if len(tail) < 4 || tail[0] != "--store" || tail[2] != "--run-id" {return {}, .Usage}
	if len(tail[1]) == 0 || tail[1][0] == '-' || !root_spelling_ok(tail[1]) {return {}, .Usage}
	req.root = tail[1]
	id, id_ok := canonical_run_id(tail[3])
	if !id_ok {return {}, .Usage}
	req.run_id = id
	rest := tail[4:]
	if v != .Run_Child {
		if len(rest) != 0 {return {}, .Usage}
		return req, .Ok
	}
	have_steps, have_deadline := false, false
	for len(rest) >= 2 && (rest[0] == "--max-steps" || rest[0] == "--deadline-ms") {
		if rest[0] == "--max-steps" {
			n, ok := bounded_decimal(rest[1], fr.MAX_BUDGET)
			if have_steps || !ok {return {}, .Usage}
			have_steps, req.max_steps = true, u32(n)
		} else {
			n, ok := bounded_decimal(rest[1], fr.MAX_DEADLINE_MS)
			if have_deadline || !ok {return {}, .Usage}
			have_deadline, req.deadline_ms = true, n
		}
		rest = rest[2:]
	}
	if len(rest) != 2 || !operand_ok(rest[0]) || !operand_ok(rest[1]) {return {}, .Usage}
	req.parent, req.child = rest[0], rest[1]
	return req, .Ok
}

// Top-level "id" of a compiled workflow document. The text has already passed
// the closed plan grammar, so a depth scan with string skipping is exact.
workflow_id_of :: proc(doc: []u8) -> (id: []u8, ok: bool) {
	depth := 0
	i := 0
	for i < len(doc) {
		c := doc[i]
		switch c {
		case '{', '[': depth += 1
		case '}', ']': depth -= 1
		case '"':
			start := i + 1
			i += 1
			for i < len(doc) && doc[i] != '"' {
				if doc[i] == '\\' {i += 1}
				i += 1
			}
			if i >= len(doc) {return nil, false}
			if depth == 1 && string(doc[start:i]) == "id" {
				j := i + 1
				for j < len(doc) && (doc[j] == ' ' || doc[j] == '\n' || doc[j] == '\t' || doc[j] == '\r') {j += 1}
				if j < len(doc) && doc[j] == ':' {
					j += 1
					for j < len(doc) && (doc[j] == ' ' || doc[j] == '\n' || doc[j] == '\t' || doc[j] == '\r') {j += 1}
					if j < len(doc) && doc[j] == '"' {
						k := j + 1
						for k < len(doc) && doc[k] != '"' {
							if doc[k] == '\\' {k += 1}
							k += 1
						}
						if k >= len(doc) {return nil, false}
						return doc[j + 1:k], true
					}
				}
			}
		}
		i += 1
	}
	return nil, false
}

// Both snapshots must name different workflows with different bytes.
family_ids_differ :: proc(parent, child: []u8) -> bool {
	a, aok := workflow_id_of(parent)
	b, bok := workflow_id_of(child)
	return aok && bok && string(a) != string(b)
}

// The boot pin is the leading eight bytes of the digest of the boot UUID.
family_boot_pin :: proc(boot: [16]u8) -> u64 {
	b := boot
	d := sha256(b[:])
	return receipt_get_le(d[:8])
}

// The one derivation of both member headers' host pins. Digests of the exact
// immutable files, never the authoring paths.
family_pins :: proc(device, inode: u64, boot: [16]u8, parent_len, child_len: int) -> st.Family_Pins {
	return {
		device = device, inode = inode, boot = family_boot_pin(boot), policy_version = st.FAMILY_POLICY_VERSION,
		parent_length = u32(parent_len), child_length = u32(child_len),
	}
}

// Compose the bound header. The caller supplies the checked limit and the
// absolute deadline budget and the clock reading shared by both members.
family_bind :: proc(
	run_id: u64, parent, child: []u8, input: rs.Ref, call_step: u32, limit: u32, start_ms, deadline_ms: u64,
	pins: st.Family_Pins,
) -> st.Family_Image_Header {
	h: st.Family_Image_Header
	h.family = {
		root = {
			identity = {run_id = run_id, definition = sha256(parent)}, limit = limit,
			start_ms = start_ms, deadline_ms = deadline_ms,
		},
		child_definition = sha256(child), input = input, call_step = call_step,
	}
	h.pins = pins
	st.family_bind_policy(&h.family, pins)
	return h
}

// Confirmed receipt of a family head. The terminal is the root terminal.
Family_Receipt :: struct {
	binding:  [st.FAMILY_HEADER_BYTES]u8,
	revision: u64,
	chain:    [32]u8,
	phase:    rs.Link_Phase,
	terminal: rs.Terminal,
}

encode_family_receipt :: proc(v: Family_Receipt) -> (out: [FAMILY_RECEIPT_BYTES]u8, ok: bool) {
	binding := v.binding
	h, reason := st.decode_family_header(binding[:])
	if reason != .None || v.revision == 0 || v.revision > rs.MAX_REVISION || u8(v.phase) > u8(rs.Link_Phase.Consumed) {return {}, false}
	t := v.terminal
	if t.cause == .None {
		if t != (rs.Terminal{}) {return {}, false}
	} else {
		if u8(t.cause) > u8(rs.Cause.Out_Of_Memory) || t.identity != h.family.root.identity || t.uncertain_count > u32(len(t.uncertain)) {return {}, false}
		for i in int(t.uncertain_count) ..< len(t.uncertain) {
			if t.uncertain[i] != (rs.Key{}) {return {}, false}
		}
	}
	chain := v.chain
	copy(out[:8], FAMILY_RECEIPT_MAGIC)
	copy(out[8:8 + st.FAMILY_HEADER_BYTES], binding[:])
	at := 8 + st.FAMILY_HEADER_BYTES
	put_le(out[at:at + 8], v.revision)
	copy(out[at + 8:at + 40], chain[:])
	out[at + 40] = u8(v.phase)
	receipt_write_terminal(out[at + 41:at + 486], t)
	digest := sha256(out[:at + 486])
	copy(out[at + 486:], digest[:])
	return out, true
}

decode_family_receipt :: proc(data: []u8) -> (v: Family_Receipt, ok: bool) {
	if len(data) != FAMILY_RECEIPT_BYTES || string(data[:8]) != FAMILY_RECEIPT_MAGIC {return {}, false}
	at := 8 + st.FAMILY_HEADER_BYTES
	digest := sha256(data[:at + 486])
	for b, i in digest {
		if data[at + 486 + i] != b {return {}, false}
	}
	copy(v.binding[:], data[8:at])
	v.revision = receipt_get_le(data[at:at + 8])
	copy(v.chain[:], data[at + 8:at + 40])
	if data[at + 40] > u8(rs.Link_Phase.Consumed) {return {}, false}
	v.phase = rs.Link_Phase(data[at + 40])
	valid: bool
	v.terminal, valid = receipt_read_terminal(data[at + 41:at + 486])
	if !valid {return {}, false}
	canonical, canon_ok := encode_family_receipt(v)
	if !canon_ok {return {}, false}
	for b, i in canonical {
		if b != data[i] {return {}, false}
	}
	return v, true
}

// One confirmed read. A singleton shows only the root row. Missing values
// stay explicit in both renderings.
Family_Row :: struct {
	family:           bool,
	id, revision:     u64,
	digest:           [32]u8,
	definition:       [32]u8,
	child_definition: [32]u8,
	terminal:         rs.Cause,
	link:             rs.Link,
}

@(private)
link_phase_name :: proc "contextless" (p: rs.Link_Phase) -> string {
	switch p {
	case .None: return "none"
	case .Reserved: return "reserved"
	case .Started: return "started"
	case .Settled: return "settled"
	case .Consumed: return "consumed"
	}
	return "none"
}

@(private)
bput_cause_or_missing :: proc(b: ^Builder, c: rs.Cause, json: bool) {
	if c == .None {
		bput(b, "null" if json else "-")
		return
	}
	if json {bput_qstr(b, cause_name(c))} else {bput(b, cause_name(c))}
}

@(private)
bput_pair :: proc(b: ^Builder, json: bool, first: bool, name: string) {
	if json {
		if !first {bput(b, ",")}
		bput_qstr(b, name)
		bput(b, ":")
	} else {
		bput(b, " ")
		bput(b, name)
		bput(b, "=")
	}
}

@(private)
bput_pair_u64 :: proc(b: ^Builder, json, first: bool, name: string, v: u64) {
	bput_pair(b, json, first, name)
	if json {bput(b, "\"")}
	bput_u64(b, v)
	if json {bput(b, "\"")}
}

@(private)
bput_pair_hex :: proc(b: ^Builder, json, first: bool, name: string, v: [32]u8) {
	bput_pair(b, json, first, name)
	if json {bput(b, "\"")}
	bput_hex32(b, v)
	if json {bput(b, "\"")}
}

// Fixed field order, decimal string counters, lowercase hex and a final LF in
// at most FAMILY_OUTPUT_BYTES. A failure to fit is false and no partial text.
render_family_rows :: proc(dst: []u8, row: Family_Row, json: bool) -> (n: int, ok: bool) {
	if len(dst) < FAMILY_OUTPUT_BYTES {return 0, false}
	b := Builder{buf = dst[:FAMILY_OUTPUT_BYTES], ok = true}
	if json {bput(&b, "{\"rows\":[{")} else {bput(&b, "root")}
	bput_pair_u64(&b, json, true, "sessionId", row.id)
	if json {
		bput(&b, ",\"role\":\"root\"")
	}
	bput_pair_u64(&b, json, false, "revision", row.revision)
	bput_pair_hex(&b, json, false, "digest", row.digest)
	bput_pair_hex(&b, json, false, "definition", row.definition)
	bput_pair(&b, json, false, "link")
	if !row.family {
		bput(&b, "null" if json else "-")
	} else if json {
		bput_qstr(&b, link_phase_name(row.link.phase))
	} else {
		bput(&b, link_phase_name(row.link.phase))
	}
	bput_pair(&b, json, false, "terminal")
	bput_cause_or_missing(&b, row.terminal, json)
	if json {bput(&b, "}")} else {bput(&b, "\n")}
	if row.family && row.link.phase != .None {
		if json {bput(&b, ",{")} else {bput(&b, "child")}
		bput_pair_u64(&b, json, true, "sessionId", row.id)
		if json {bput(&b, ",\"role\":\"child\"")}
		bput_pair_u64(&b, json, false, "ordinal", u64(row.link.ordinal))
		bput_pair_u64(&b, json, false, "parent", row.id)
		bput_pair_hex(&b, json, false, "definition", row.child_definition)
		bput_pair_u64(&b, json, false, "attempt", row.link.key.attempt)
		bput_pair(&b, json, false, "phase")
		if json {bput_qstr(&b, link_phase_name(row.link.phase))} else {bput(&b, link_phase_name(row.link.phase))}
		bput_pair(&b, json, false, "terminal")
		if row.link.phase >= .Settled {bput_cause_or_missing(&b, row.link.cause, json)} else {bput(&b, "null" if json else "-")}
		if json {bput(&b, "}")} else {bput(&b, "\n")}
	}
	if json {bput(&b, "]}\n")}
	if !b.ok {return 0, false}
	return b.n, true
}
