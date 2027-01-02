package workerhost

import "core:fmt"
import placement "../placement"
import store "../placementstore"

// The reusable entry points and the narrow `noko worker` command line.
//
//   noko worker classify --root DIR --allow-native   (one JSON array on stdin)
//   noko worker resume   --root DIR --allow-native
//   noko worker cancel   --root DIR
//   noko worker inspect  --root DIR
//
// The private child entry is the exact tail `__child`. It is not listed in help
// and refuses to run outside a controller. Every result is one JSON object on
// standard output. The exit status is 0 for a completed classification, an
// accepted cancel request or a successful inspection, 1 for a cancelled, failed or
// blocked batch and 2 for a rejected request.

USAGE :: `Usage: noko worker <command>
  classify --root DIR --allow-native   classify 1 to 16 document headers from a JSON array on stdin
  resume   --root DIR --allow-native   recover an interrupted batch and finish it
  cancel   --root DIR                  record a durable cancellation request
  inspect  --root DIR                  read a consistent snapshot, never writes
` + LEASE_USAGE

@(private)
Out :: struct {
	buf:  [24576]u8,
	n:    int,
	over: bool,
}

@(private)
put :: proc(o: ^Out, s: string) {
	if o.over || o.n + len(s) > len(o.buf) {
		o.over = true
		return
	}
	copy(o.buf[o.n:], s)
	o.n += len(s)
}

@(private)
put_int :: proc(o: ^Out, v: i64) {
	tmp: [24]u8
	put(o, fmt.bprintf(tmp[:], "%d", v))
}

@(private)
put_bool :: proc(o: ^Out, v: bool) {
	put(o, "true" if v else "false")
}

@(private)
outcome_text :: proc(o: Outcome) -> string {
	switch o {
	case .Complete:  return "complete"
	case .Cancelled: return "cancelled"
	case .Failed:    return "failed"
	case .Blocked:   return "blocked"
	case .Rejected:  return "rejected"
	}
	return "rejected"
}

@(private)
phase_text :: proc(p: placement.Phase) -> string {
	switch p {
	case .Queued:    return "queued"
	case .Reserved:  return "reserved"
	case .Ready:     return "ready"
	case .Charged:   return "charged"
	case .Lost:      return "lost"
	case .Done:      return "done"
	case .Cancelled: return "cancelled"
	case .Exhausted: return "exhausted"
	}
	return "unknown"
}

// One stable JSON line for a rejection. No path and no raw input is ever included.
@(private)
reject_line :: proc(op, reason: string) -> int {
	o: Out
	put(&o, `{"v":1,"op":"`)
	put(&o, op)
	put(&o, `","outcome":"rejected","reason":"`)
	put(&o, reason)
	put(&o, "\"}\n")
	_ = write_all(1, o.buf[:o.n])
	return 2
}

// The versioned report. It lists the ordered jobs, attempts, charges, pending
// deliveries, stop evidence and receipt summaries. Inputs and paths are omitted.
// Every selected receipt is read back and checked against its digest.
@(private)
render :: proc(op: string, db: ^store.Store, snap: ^store.Snapshot, outcome: Outcome, reason: string, evidence: []Evidence, peak: int) -> (int, bool) {
	o: Out
	st := &snap.state
	put(&o, `{"v":1,"op":"`)
	put(&o, op)
	put(&o, `","batch":"`)
	put(&o, string(snap.meta.id[:snap.meta.id_len]))
	put(&o, `","revision":`)
	put_int(&o, snap.meta.revision)
	put(&o, `,"epoch":`)
	put_int(&o, i64(st.epoch))
	put(&o, `,"outcome":"`)
	put(&o, outcome_text(outcome))
	put(&o, `","reason":"`)
	put(&o, reason)
	put(&o, `","cancel_requested":`)
	put_bool(&o, st.cancel)
	put(&o, `,"launches":`)
	put_int(&o, i64(st.launches))
	put(&o, `,"charges":`)
	put_int(&o, i64(st.charges))
	put(&o, `,"pending":{"stop":`)
	put_int(&o, i64(snap.pending_stop))
	put(&o, `,"ack":`)
	put_int(&o, i64(snap.pending_ack))
	put(&o, `},"jobs":[`)
	for i in 0 ..< int(st.n) {
		j := &st.jobs[i]
		name: [MAX_NAME]u8
		head: [MAX_HEAD]u8
		name_len, _, _, err := store.input(db, i, name[:], head[:])
		if err != .None {return 1, false}
		if i > 0 {put(&o, ",")}
		put(&o, `{"index":`)
		put_int(&o, i64(i))
		put(&o, `,"name":"`)
		put(&o, string(name[:name_len]))
		put(&o, `","state":"`)
		put(&o, phase_text(j.phase))
		put(&o, `","attempts":`)
		put_int(&o, i64(j.b.attempt))
		put(&o, `,"charged":`)
		put_int(&o, i64(j.charged))
		if j.phase == .Done {
			receipt: [MAX_RESULT]u8
			n, rerr := store.receipt_bytes(db, i, receipt[:])
			if rerr != .None || n < 1 {return 1, false}
			f, fl := code_names(j.code)
			hex := hex_digest(j.digest)
			put(&o, `,"format":"`)
			tmp: [48]u8
			put(&o, fmt.bprintf(tmp[:], "%v", f))
			put(&o, `","failure":"`)
			put(&o, fmt.bprintf(tmp[:], "%v", fl))
			put(&o, `","sha256":"`)
			put(&o, string(hex[:]))
			put(&o, `"`)
		}
		put(&o, "}")
	}
	put(&o, `],"children":[`)
	for e, i in evidence {
		if i > 0 {put(&o, ",")}
		put(&o, `{"slot":`)
		put_int(&o, i64(e.slot))
		put(&o, `,"job":`)
		put_int(&o, i64(e.idx))
		put(&o, `,"attempt":`)
		put_int(&o, i64(e.attempt))
		put(&o, `,"pid":`)
		put_int(&o, i64(e.facts.pid))
		put(&o, `,"ppid":`)
		put_int(&o, i64(e.facts.ppid))
		put(&o, `,"env":`)
		put_int(&o, i64(e.facts.env))
		put(&o, `,"fds":[`)
		first := true
		for open, fd in e.facts.fds {
			if !open {continue}
			if !first {put(&o, ",")}
			first = false
			put_int(&o, i64(fd))
		}
		put(&o, `],"cpu":`)
		put_int(&o, i64(e.facts.cpu))
		put(&o, `,"nofile":`)
		put_int(&o, i64(e.facts.nofile))
		put(&o, `,"fsize":`)
		put_int(&o, i64(e.facts.fsize))
		put(&o, `,"core":`)
		put_int(&o, i64(e.facts.core))
		put(&o, "}")
	}
	put(&o, `],"peak_children":`)
	put_int(&o, i64(peak))
	put(&o, "}\n")
	if o.over {return 1, false}
	if !write_all(1, o.buf[:o.n]) {return 1, false}
	return 0, true
}

@(private)
Args :: struct {
	root:   string,
	native: bool,
}

// Exact forms only. A repeated or unknown option is a usage error.
@(private)
parse_args :: proc(tail: []string, native_allowed: bool) -> (Args, bool) {
	a: Args
	seen_root, seen_native := false, false
	i := 0
	for i < len(tail) {
		switch tail[i] {
		case "--root":
			if seen_root || i + 1 >= len(tail) {return {}, false}
			seen_root = true
			a.root = tail[i + 1]
			i += 2
		case "--allow-native":
			if !native_allowed || seen_native {return {}, false}
			seen_native = true
			a.native = true
			i += 1
		case:
			return {}, false
		}
	}
	return a, seen_root
}

@(private)
db_path :: proc(root: string, buf: []u8) -> (string, bool) {
	if len(root) + 10 > len(buf) {return "", false}
	copy(buf, root)
	copy(buf[len(root):], "/state.db")
	return string(buf[:len(root) + 9]), true
}

@(private)
read_stdin :: proc(buf: []u8) -> (int, bool) {
	n := 0
	for n < len(buf) {
		remaining: int = len(buf) - n
		got := c_read(0, raw_data(buf[n:]), uint(remaining))
		if got < 0 {return 0, false}
		if got == 0 {break}
		n += got
	}
	return n, n <= MAX_STDIN
}

@(private)
Fresh :: struct {
	items: Items,
	input: [MAX_STDIN + 1]u8,
	heads: [MAX_ITEMS]store.Input,
}

@(private)
run_batch :: proc(op: string, c: ^Ctl, resume: bool) -> int {
	outcome := drive(c, resume)
	// The final report reads the durable state, not controller memory.
	c.db.mode = .Read
	snap, err := store.snapshot(&c.db)
	if err != .None {
		return reject_line(op, "stored-state-unreadable")
	}
	code, ok := render(op, &c.db, &snap, outcome, c.reason, c.evidence[:c.n_evidence], c.peak)
	if !ok {return 1}
	_ = code
	switch outcome {
	case .Complete:
		return 0
	case .Cancelled, .Failed, .Blocked, .Rejected:
		return 1
	}
	return 1
}

@(private)
local_classify_command :: proc(tail: []string) -> int {
	args, ok := parse_args(tail, true)
	if !ok {return reject_line("classify", "usage")}
	if !args.native {return reject_line("classify", "missing-native-authorization")}
	private_umask()
	c: Ctl
	init_ctl(&c)
	defer close_ctl(&c)
	c.root = open_root(args.root)
	if c.root < 0 {return reject_line("classify", "root-not-private")}
	if !root_is_empty(c.root) {return reject_line("classify", "root-not-fresh")}
	fresh, aerr := new(Fresh)
	if aerr != nil {return reject_line("classify", "out-of-memory")}
	defer free(fresh)
	n, read_ok := read_stdin(fresh.input[:])
	if !read_ok {return reject_line("classify", reject_text(.Size))}
	if r := parse_items(fresh.input[:n], &fresh.items); r != .None {return reject_line("classify", reject_text(r))}
	img, pinned := pin_image()
	if !pinned {return reject_line("classify", "image-not-pinned")}
	c.img = img
	lock := take_controller_lock(c.root, true)
	if lock < 0 {return reject_line("classify", "controller-busy")}
	defer c_close(lock)

	random: [16]u8
	random_bytes(random[:])
	id: [32]u8
	hex_into(id[:], random[:])
	copy(c.batch[:], id[:])
	c.batch_len = len(id)
	for i in 0 ..< fresh.items.n {
		it := &fresh.items.item[i]
		fresh.heads[i] = store.Input {
			name = string(it.name[:it.name_len]),
			head = it.head[:it.head_len],
		}
	}
	pbuf: [1024]u8
	path, pok := db_path(args.root, pbuf[:])
	if !pok {return reject_line("classify", "root-not-private")}
	if !prepare_slots(&c) {return reject_line("classify", "slot-unavailable")}
	db, oerr := store.open(path, .Create)
	if oerr != .None {return reject_line("classify", "store-unavailable")}
	if cerr := store.create(&db, string(id[:]), c.img.sha, fresh.heads[:fresh.items.n], 1); cerr != .None {
		store.close(&db)
		return reject_line("classify", "store-unavailable")
	}
	store.close(&db)
	db, oerr = store.open(path, .Write)
	if oerr != .None {return reject_line("classify", "store-unavailable")}
	c.db = db
	return run_batch("classify", &c, false)
}

@(private)
local_resume_command :: proc(tail: []string) -> int {
	args, ok := parse_args(tail, true)
	if !ok {return reject_line("resume", "usage")}
	if !args.native {return reject_line("resume", "missing-native-authorization")}
	private_umask()
	c: Ctl
	init_ctl(&c)
	defer close_ctl(&c)
	c.root = open_root(args.root)
	if c.root < 0 {return reject_line("resume", "root-not-private")}
	img, pinned := pin_image()
	if !pinned {return reject_line("resume", "image-not-pinned")}
	c.img = img
	lock := take_controller_lock(c.root, false)
	if lock < 0 {return reject_line("resume", "controller-busy-or-missing")}
	defer c_close(lock)
	pbuf: [1024]u8
	path, pok := db_path(args.root, pbuf[:])
	if !pok {return reject_line("resume", "root-not-private")}
	db, oerr := store.open(path, .Write)
	if oerr != .None {return reject_line("resume", "store-unavailable")}
	c.db = db
	return run_batch("resume", &c, true)
}

@(private)
local_cancel_command :: proc(tail: []string) -> int {
	args, ok := parse_args(tail, false)
	if !ok {return reject_line("cancel", "usage")}
	private_umask()
	root := open_root(args.root)
	if root < 0 {return reject_line("cancel", "root-not-private")}
	defer c_close(root)
	pbuf: [1024]u8
	path, pok := db_path(args.root, pbuf[:])
	if !pok {return reject_line("cancel", "root-not-private")}
	db, oerr := store.open(path, .Write)
	if oerr != .None {return reject_line("cancel", "store-unavailable")}
	defer store.close(&db)
	d, _, _, err := store.apply(&db, placement.Event{kind = .Cancel}, nil, -1)
	if err != .None || (d != .Cancel_Recorded && d != .Cancel_Repeat) {
		return reject_line("cancel", "store-unavailable")
	}
	db.mode = .Read
	snap, serr := store.snapshot(&db)
	if serr != .None {return reject_line("cancel", "stored-state-unreadable")}
	code, rok := render("cancel", &db, &snap, Outcome.Cancelled, "cancel requested", nil, 0)
	_ = code
	if !rok {return 1}
	return 0
}

@(private)
local_inspect_command :: proc(tail: []string) -> int {
	args, ok := parse_args(tail, false)
	if !ok {return reject_line("inspect", "usage")}
	root := open_root(args.root)
	if root < 0 {return reject_line("inspect", "root-not-private")}
	defer c_close(root)
	pbuf: [1024]u8
	path, pok := db_path(args.root, pbuf[:])
	if !pok {return reject_line("inspect", "root-not-private")}
	db, oerr := store.open(path, .Read)
	if oerr != .None {
		#partial switch oerr {
		case .Missing: return reject_line("inspect", "missing")
		case .Busy:    return reject_line("inspect", "busy-or-recovery-required")
		}
		return reject_line("inspect", "corrupt")
	}
	defer store.close(&db)
	snap, serr := store.snapshot(&db)
	if serr != .None {
		#partial switch serr {
		case .Busy:    return reject_line("inspect", "busy-or-recovery-required")
		case .Missing: return reject_line("inspect", "missing")
		case .Version: return reject_line("inspect", "unsupported-version")
		}
		return reject_line("inspect", "corrupt")
	}
	outcome := Outcome.Blocked
	if placement.settled(&snap.state) {outcome = .Complete}
	code, rok := render("inspect", &db, &snap, outcome, "", nil, 0)
	_ = code
	if !rok {return reject_line("inspect", "corrupt")}
	return 0
}

// The command tail after `noko worker`.
process_main :: proc(tail: []string) -> int {
	ignore_sigpipe()
	if len(tail) == 1 && tail[0] == "__child" {return child_main()}
	if len(tail) == 1 && (tail[0] == "--help" || tail[0] == "-h") {
		return 0 if write_all(1, transmute([]u8)string(USAGE)) else 1
	}
	if len(tail) == 0 {return reject_line("worker", "usage")}
	switch tail[0] {
	case "classify": return classify_command(tail[1:])
	case "resume":   return resume_command(tail[1:])
	case "cancel":   return cancel_command(tail[1:])
	case "inspect":  return inspect_command(tail[1:])
	}
	return reject_line("worker", "usage")
}
