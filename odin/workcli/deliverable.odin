package workcli

// Parsing, framing and rendering of the three deliverable actions. All of it
// is pure and portable. The CLI never echoes arguments, labels, paths, bytes
// or signatures in a diagnostic. List output carries IDs, kinds, fences,
// sequence, digest and length only.

import wb "../workboard"
import wd "../workdeliverables"
import wp "../workplan"

// Largest record frame: a four byte length, the typed value and the payload.
MAX_FRAME :: 4 + wd.MAX_META + wd.MAX_PAYLOAD

Frame_Error :: enum u8 {
	None,
	Truncated,
	Bad_Length,
	Empty_Payload,
	Too_Large,
}

// Split one record frame. The first four bytes are the big endian length of
// the typed JSON value. The payload is everything after it through EOF.
frame_split :: proc(data: []u8) -> (meta, payload: []u8, why: Frame_Error) {
	if len(data) > MAX_FRAME {return nil, nil, .Too_Large}
	if len(data) < 4 {return nil, nil, .Truncated}
	n := u64(data[0]) << 24 | u64(data[1]) << 16 | u64(data[2]) << 8 | u64(data[3])
	if n < 2 || n > wd.MAX_META {return nil, nil, .Bad_Length}
	if u64(len(data) - 4) < n {return nil, nil, .Truncated}
	meta = data[4:4 + int(n)]
	payload = data[4 + int(n):]
	if len(payload) == 0 {return nil, nil, .Empty_Payload}
	if len(payload) > wd.MAX_PAYLOAD {return nil, nil, .Too_Large}
	return meta, payload, .None
}

Deliverable_Parsed :: struct {
	op:     wp.Deliverable_Op,
	help:   bool,
	json:   bool,
	export: bool,
	store:  string, // borrowed from argv
	topic:  wb.Topic_ID,
	cap:    wp.Deliverable_Cap,
	fence:  wd.Fence,
	id:     wd.Digest,
	has_id: bool,
	after:  u64,
	limit:  int,
}

@(private)
DOpt :: enum u8 {
	Store,
	Topic,
	Profile,
	Target,
	Operation,
	Expected,
	Write,
	Json,
	Task,
	Revision,
	Generation,
	Attempt,
	Delivery,
	Accept,
	Id,
	Export,
	After,
	Limit,
}

@(private)
dopt_of :: proc(arg: string) -> (DOpt, bool, bool) { 	// option, takes value, known
	switch arg {
	case "--store": return .Store, true, true
	case "--topic": return .Topic, true, true
	case "--profile": return .Profile, true, true
	case "--target": return .Target, true, true
	case "--operation": return .Operation, true, true
	case "--expected": return .Expected, true, true
	case "--write": return .Write, false, true
	case "--json": return .Json, false, true
	case "--task": return .Task, true, true
	case "--revision": return .Revision, true, true
	case "--generation": return .Generation, true, true
	case "--attempt": return .Attempt, true, true
	case "--delivery": return .Delivery, true, true
	case "--accept": return .Accept, true, true
	case "--id": return .Id, true, true
	case "--export": return .Export, false, true
	case "--after": return .After, true, true
	case "--limit": return .Limit, true, true
	}
	return .Json, false, false
}

@(private)
digest_hex :: proc(text: string) -> (d: wd.Digest, ok: bool) {
	if !hex_decode(text, d[:]) || d == (wd.Digest{}) {return {}, false}
	return d, true
}

// args are the arguments after work, starting with the action name.
parse_deliverable :: proc(op: wp.Deliverable_Op, args: []string) -> (p: Deliverable_Parsed, why: Usage) {
	p.op = op
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		p.help = true
		return
	}
	seen: bit_set[DOpt;u32]
	values: [DOpt]string
	i := 1
	for i < len(args) {
		arg := args[i]
		if arg == "--help" || arg == "-h" {return {}, .Help_Not_Alone}
		opt, takes, ok := dopt_of(arg)
		if !ok {
			if len(arg) < 2 || arg[0] != '-' {return {}, .Wrong_Arguments}
			return {}, .Unknown_Option
		}
		if opt in seen {return {}, .Repeated_Option}
		seen += {opt}
		i += 1
		if takes {
			if i >= len(args) {return {}, .Missing_Value}
			values[opt] = args[i]
			i += 1
		}
	}
	if .Store not_in seen {return {}, .Missing_Store}
	if !path_ok(values[.Store]) {return {}, .Invalid_Store}
	p.store = values[.Store]
	if .Topic not_in seen {return {}, .Missing_Topic}
	topic, tok := wb.topic_make(values[.Topic])
	if !tok {return {}, .Invalid_Topic}
	p.topic = topic
	p.json = .Json in seen
	p.export = .Export in seen

	edit := wp.deliverable_is_edit(op)
	if !edit && (seen & {.Profile, .Target, .Operation, .Expected, .Write}) != {} {return {}, .Write_Option_On_Read}
	if op != .Verify && (seen & {.Id, .Export}) != {} {return {}, .Unknown_Option}
	if op != .List && (seen & {.After, .Limit}) != {} {return {}, .Unknown_Option}
	if p.export && p.json {return {}, .Unknown_Option}
	if op == .Verify && .Id not_in seen {return {}, .Missing_Fence}

	// The fence is always explicit. Nothing is defaulted or refreshed.
	for need in ([5]DOpt{.Task, .Revision, .Generation, .Attempt, .Delivery}) {
		if need not_in seen {return {}, .Missing_Fence}
	}
	if .Accept not_in seen {return {}, .Missing_Fence}
	task, ok1 := parse_u64(values[.Task])
	revision, ok2 := parse_u64(values[.Revision])
	generation, ok3 := parse_u64(values[.Generation])
	attempt, ok4 := parse_u64(values[.Attempt])
	if !ok1 || !ok2 || !ok3 || !ok4 || task == 0 || generation == 0 || attempt == 0 {return {}, .Invalid_Number}
	delivery, d1 := digest_hex(values[.Delivery])
	accept, d2 := digest_hex(values[.Accept])
	if !d1 || !d2 {return {}, .Invalid_Digest}
	p.fence = wd.Fence {
		topic      = topic,
		task       = wb.Task_ID(task),
		revision   = revision,
		generation = generation,
		attempt    = attempt,
		delivery   = delivery,
		accept     = accept,
	}
	if .Id in seen {
		id, iok := digest_hex(values[.Id])
		if !iok {return {}, .Invalid_Digest}
		p.id, p.has_id = id, true
	}
	p.limit = wd.MAX_PAGE
	if .Limit in seen {
		v, lok := parse_u64(values[.Limit])
		if !lok || v < 1 || v > wd.MAX_PAGE {return {}, .Invalid_Number}
		p.limit = int(v)
	}
	if .After in seen {
		v, aok := parse_u64(values[.After])
		if !aok {return {}, .Invalid_Number}
		p.after = v
	}

	p.cap.topic = topic
	if .Profile in seen {p.cap.profile = binding_of(values[.Profile])}
	if .Target in seen {p.cap.target = binding_of(values[.Target])}
	p.cap.write = .Write in seen
	if .Operation in seen {
		if granted, gok := wp.deliverable_parse_id(values[.Operation]); gok {
			p.cap.op_grant, p.cap.granted = .Named, granted
		} else {
			p.cap.op_grant = .Unknown
		}
	}
	if .Expected in seen {
		v, vok := parse_u64(values[.Expected])
		if !vok {return {}, .Invalid_Number}
		p.cap.has_expected, p.cap.expected = true, v
	}
	return
}

// ---- results ---------------------------------------------------------------

Deliverable_Item :: struct {
	id:      wd.Digest,
	seq:     u64,
	kind:    wd.Kind,
	digest:  wd.Digest,
	length:  u64,
	version: u64,
}

Deliverable_Report :: struct {
	op:         wp.Deliverable_Op,
	outcome:    Outcome,
	reason:     string,
	fence:      wd.Fence,
	has_item:   bool,
	item:       Deliverable_Item,
	items:      []Deliverable_Item, // borrowed
	more:       bool,
	high:       u64,
	has_board:  bool,
	board:      u64,
	duplicate:  bool,
	checkpoint: bool,
	candidate:  bool, // an indeterminate record names its candidate ID
}

outcome_of_deliverable :: proc(r: wd.Reason) -> Outcome {
	switch r {
	case .None: return .Ok
	case .Invalid, .Limit, .Absent: return .Rejected
	case .Denied, .Foreign: return .Denied
	case .Stale: return .Stale_Task
	case .Busy: return .Busy
	case .Corrupt: return .Corrupt
	case .IO, .Out_Of_Memory: return .Io
	case .Indeterminate: return .Indeterminate
	case .Unsafe: return .Unsafe
	case .Unsupported: return .Unsupported
	}
	return .Rejected
}

@(private)
put_digest :: proc(b: ^Buffer, d: wd.Digest) {
	hex := "0123456789abcdef"
	x := d
	for c in x {
		put_byte(b, hex[c >> 4])
		put_byte(b, hex[c & 15])
	}
}

@(private)
put_fence_text :: proc(b: ^Buffer, f: wd.Fence) {
	put(b, "task: ")
	put_u64(b, u64(f.task))
	put(b, "\nrevision: ")
	put_u64(b, f.revision)
	put(b, "\ngeneration: ")
	put_u64(b, f.generation)
	put(b, "\nattempt: ")
	put_u64(b, f.attempt)
	put_byte(b, '\n')
}

@(private)
put_item_text :: proc(b: ^Buffer, it: Deliverable_Item) {
	put(b, "id: ")
	put_digest(b, it.id)
	put(b, "\nkind: ")
	put(b, wd.kind_tag(it.kind))
	put(b, "\nsequence: ")
	put_u64(b, it.seq)
	put(b, "\ndigest: ")
	put_digest(b, it.digest)
	put(b, "\nlength: ")
	put_u64(b, it.length)
	put(b, "\nboard_version: ")
	put_u64(b, it.version)
	put_byte(b, '\n')
}

@(private)
put_item_json :: proc(b: ^Buffer, it: Deliverable_Item, f: wd.Fence) {
	put(b, `{"id":"`)
	put_digest(b, it.id)
	put(b, `","kind":"`)
	put(b, wd.kind_tag(it.kind))
	put(b, `","task":`)
	put_u64(b, u64(f.task))
	put(b, `,"revision":`)
	put_u64(b, f.revision)
	put(b, `,"generation":`)
	put_u64(b, f.generation)
	put(b, `,"attempt":`)
	put_u64(b, f.attempt)
	put(b, `,"sequence":`)
	put_u64(b, it.seq)
	put(b, `,"digest":"`)
	put_digest(b, it.digest)
	put(b, `","length":`)
	put_u64(b, it.length)
	put(b, `,"board_version":`)
	put_u64(b, it.version)
	put_byte(b, '}')
}

render_deliverable :: proc(r: ^Deliverable_Report, json: bool, b: ^Buffer) {
	name := wp.deliverable_name(r.op)
	if json {
		put(b, `{"op":"`)
		put(b, name)
		put(b, `","outcome":"`)
		put(b, outcome_name(r.outcome))
		put_byte(b, '"')
		if len(r.reason) > 0 {
			put(b, `,"reason":"`)
			put(b, r.reason)
			put_byte(b, '"')
		}
		if r.has_board {
			put(b, `,"board_version":`)
			put_u64(b, r.board)
		}
		if r.has_item {
			put(b, `,"item":`)
			put_item_json(b, r.item, r.fence)
			put(b, `,"duplicate":`)
			put(b, r.duplicate ? "true" : "false")
			put(b, `,"checkpoint_failed":`)
			put(b, r.checkpoint ? "true" : "false")
		}
		if r.op == .List && r.outcome != .Rejected && len(r.reason) == 0 {
			put(b, `,"items":[`)
			for it, i in r.items {
				if i > 0 {put_byte(b, ',')}
				put_item_json(b, it, r.fence)
			}
			put(b, `],"more":`)
			put(b, r.more ? "true" : "false")
			put(b, `,"high":`)
			put_u64(b, r.high)
		}
		put(b, "}\n")
		return
	}
	put(b, "noko work ")
	put(b, name)
	put(b, ": ")
	put(b, outcome_name(r.outcome))
	if len(r.reason) > 0 {
		put(b, " (")
		put(b, r.reason)
		put_byte(b, ')')
	}
	put_byte(b, '\n')
	if r.has_board {
		put(b, "version: ")
		put_u64(b, r.board)
		put_byte(b, '\n')
	}
	if r.has_item {
		put_item_text(b, r.item)
		if r.op == .Record {
			put(b, "duplicate: ")
			put(b, r.duplicate ? "true\n" : "false\n")
			put(b, "checkpoint_failed: ")
			put(b, r.checkpoint ? "true\n" : "false\n")
		}
	}
	if r.op == .List && len(r.reason) == 0 {
		put_fence_text(b, r.fence)
		for it in r.items {
			put(b, "--\n")
			put_item_text(b, it)
		}
		put(b, "more: ")
		put(b, r.more ? "true\n" : "false\n")
		put(b, "high: ")
		put_u64(b, r.high)
		put_byte(b, '\n')
	}
}

// Help for one deliverable action from the canonical operator registry.
render_deliverable_help :: proc(b: ^Buffer, op: wp.Deliverable_Op) -> bool {
	return render_deliverable_entry(b, op)
}
