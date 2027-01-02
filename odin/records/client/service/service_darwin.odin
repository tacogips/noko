#+build darwin
// Service pump of the private records channels.
//
// serve runs one owner that the trusted host has already opened. Endpoint i
// is the descriptor of channel i in the owner table, so the channel number
// comes from the descriptor and never from a frame. serve reads strict
// frames, hands each typed request to the public owner call, and writes the
// typed reply. The owner stays the only code that touches the database and
// checks the grant again before any lookup.
//
// Lifetime. serve takes every endpoint descriptor and closes each one before
// it returns, on every path. It never closes or opens the owner. The host
// calls owner.close after serve returns. serve returns when the stop flag is
// set, when every client has closed, or when it cannot continue.
//
// One thread pumps all channels and runs one owner call at a time. Calls
// that can wait on a lock or scan rows, Query, Set and Delete, run beside a
// short lived watcher thread that reads Cancel frames from that channel and
// flips the owner cancel flag. The watcher is joined before the reply is
// written, so the pump never reads a descriptor while a watcher does.
//
// A client that breaks the frame rules, sends a second request before the
// reply, reuses or lowers a request id, cancels an unknown id or leaves a
// frame unfinished past the frame timeout loses its channel. Other channels
// are not affected. Diagnostics never carry request data.
package recordsservice

import client ".."
import owner "../../owner"
import "base:intrinsics"
import "core:mem"
import "core:sys/posix"
import "core:thread"

DEFAULT_FRAME_MS :: 5000
POLL_MS :: 10
WATCH_MS :: 2

// The reply entries are the owner entries. The cast below needs equal layout.
#assert(size_of(owner.Entry) == size_of(client.Entry))
#assert(offset_of(owner.Entry, key) == offset_of(client.Entry, key))
#assert(offset_of(owner.Entry, value) == offset_of(client.Entry, value))
#assert(offset_of(owner.Entry, created) == offset_of(client.Entry, created))
#assert(offset_of(owner.Entry, updated) == offset_of(client.Entry, updated))
#assert(offset_of(owner.Entry, revision) == offset_of(client.Entry, revision))

// Set from any thread to end serve.
Stop :: struct {
	flag: u32,
}

request_stop :: proc(s: ^Stop) {
	if s != nil {
		intrinsics.atomic_store(&s.flag, 1)
	}
}

Config :: struct {
	stop:             ^Stop, // nil means serve until every client closes
	frame_timeout_ms: int, // bound for the rest of a frame once it starts, zero means the default
	allocator:        mem.Allocator, // zero value means context.allocator
	// Optional notification on the serving thread, once all links are open
	// and before checking stop or polling. False fails the service.
	ready:         proc(data: rawptr) -> bool,
	ready_data:    rawptr, // borrowed by serve for the synchronous notification
}

Exit :: enum u8 {
	Stopped, // the stop flag was set
	Drained, // every client closed
	Failed, // bad arguments, link setup, readiness notification, or poll failure
}

// The trusted owner channel table for the bindings the host also hands to
// the workflow processes. One source keeps both sides identical. The strings
// borrow the bindings, which must outlive owner.open. Release the slice with
// delete.
owner_channels :: proc(bindings: []client.Binding, allocator := context.allocator) -> ([]owner.Channel, bool) {
	table, err := make([]owner.Channel, len(bindings), allocator)
	if err != nil {
		return nil, false
	}
	for b, i in bindings {
		table[i] = owner.Channel {
			workflow = b.workflow,
			shared   = b.shared,
			allowed  = permissions_of(b.allowed),
		}
	}
	return table, true
}

permissions_of :: proc(p: client.Permissions) -> (out: owner.Permissions) {
	for each in client.Permission {
		if each not_in p {
			continue
		}
		switch each {
		case .Get:
			out |= {owner.Permission.Get}
		case .List:
			out |= {owner.Permission.List}
		case .Query:
			out |= {owner.Permission.Query}
		case .Set:
			out |= {owner.Permission.Set}
		case .Delete:
			out |= {owner.Permission.Delete}
		case .Page:
			out |= {owner.Permission.Page}
		}
	}
	return out
}

// The owner status for the wire, one to one.
status_of :: proc(e: owner.Error) -> client.Status {
	switch e {
	case .None:
		return .None
	case .Invalid:
		return .Invalid
	case .Denied:
		return .Denied
	case .Bad_Scope:
		return .Bad_Scope
	case .Bad_Key:
		return .Bad_Key
	case .Reserved_Key:
		return .Reserved_Key
	case .Bad_Page:
		return .Bad_Page
	case .Bad_Value:
		return .Bad_Value
	case .Bad_Pattern:
		return .Bad_Pattern
	case .Too_Large:
		return .Too_Large
	case .Conflict:
		return .Conflict
	case .Overflow:
		return .Overflow
	case .Cancelled:
		return .Cancelled
	case .Busy:
		return .Busy
	case .Work_Limit:
		return .Work_Limit
	case .Unknown_Outcome:
		return .Unknown_Outcome
	case .In_Use:
		return .In_Use
	case .Not_Found:
		return .Not_Found
	case .Unsafe:
		return .Unsafe
	case .Corrupt:
		return .Corrupt
	case .Resource:
		return .Resource
	case .Io:
		return .Io
	case .Closed:
		return .Closed
	}
	return .Invalid
}

@(private)
op_of :: proc(op: client.Op) -> owner.Op {
	switch op {
	case .Get:
		return .Get
	case .Head:
		return .Head
	case .List:
		return .List
	case .Query:
		return .Query
	case .Set:
		return .Set
	case .Delete:
		return .Delete
	}
	return .Get
}

// Pump the channels of an opened owner. See the package comment for the
// descriptor lifetime. endpoints[i] serves owner channel i.
serve :: proc(o: ^owner.Owner, endpoints: []posix.FD, cfg: Config) -> Exit {
	allocator := cfg.allocator
	if allocator.procedure == nil {
		allocator = context.allocator
	}
	frame_ms := cfg.frame_timeout_ms if cfg.frame_timeout_ms > 0 else DEFAULT_FRAME_MS
	frame_ms = min(frame_ms, client.MAX_TIMEOUT_MS)
	n := len(endpoints)
	if o == nil || n < 1 || n > client.MAX_LINKS || n > owner.MAX_CHANNELS {
		for fd in endpoints {
			if fd >= 3 {
				posix.close(fd)
			}
		}
		return .Failed
	}
	links: [client.MAX_LINKS]client.Link
	last: [client.MAX_LINKS]u32
	ready: [client.MAX_LINKS]bool
	failed := false
	for fd, i in endpoints {
		l, st := client.link_open(fd)
		if st != .None {
			failed = true
			continue
		}
		links[i] = l
	}
	exit := Exit.Drained
	if failed || (cfg.ready != nil && !cfg.ready(cfg.ready_data)) {
		exit = .Failed
	} else {
		for {
			if cfg.stop != nil && intrinsics.atomic_load(&cfg.stop.flag) != 0 {
				exit = .Stopped
				break
			}
			live := 0
			for i in 0 ..< n {
				if links[i].open {
					live += 1
				}
			}
			if live == 0 {
				break
			}
			if !client.poll_links(links[:n], ready[:n], POLL_MS) {
				exit = .Failed
				break
			}
			for i in 0 ..< n {
				if ready[i] && links[i].open && !serve_one(o, i, &links[i], &last[i], frame_ms, allocator) {
					client.link_close(&links[i])
				}
			}
		}
	}
	for i in 0 ..< n {
		client.link_close(&links[i])
	}
	return exit
}

// Read and answer one frame. False means the channel must close.
@(private)
serve_one :: proc(o: ^owner.Owner, ch: int, link: ^client.Link, last: ^u32, frame_ms: int, allocator: mem.Allocator) -> bool {
	// Reclaim per-call temporaries so a long-lived owner does not grow.
	defer free_all(context.temp_allocator)
	f, st := client.read_frame(link, {.Request, .Cancel}, frame_ms, client.Idle{}, allocator)
	if st != .None {
		return false
	}
	defer client.destroy_frame(&f, allocator)
	if f.tag == .Cancel {
		// A late cancel for the call that was just answered is harmless.
		return f.id == last^
	}
	if f.id <= last^ {
		return false
	}
	last^ = f.id
	req, dst := client.decode_request(f.body)
	if dst != .None {
		return false
	}
	return answer(o, ch, link, f.id, req, frame_ms, allocator)
}

@(private)
send_status :: proc(link: ^client.Link, id: u32, st: client.Status, frame_ms: int) -> bool {
	frame := client.status_frame(id, st)
	return client.link_write(link, frame[:], frame_ms) == .None
}

@(private)
Watch :: struct {
	link:   ^client.Link,
	id:     u32,
	cancel: ^owner.Cancel,
	done:   u32,
	fault:  u32,
}

// Reads Cancel frames for the call in flight. Anything else from the client
// while a call runs is a protocol fault, and the call is cancelled too.
@(private)
watch_main :: proc(th: ^thread.Thread) {
	w := (^Watch)(th.data)
	for intrinsics.atomic_load(&w.done) == 0 {
		h, st := client.link_header(w.link, WATCH_MS)
		#partial switch st {
		case .None:
			if h.tag == .Cancel && h.id == w.id {
				client.link_consume(w.link)
				owner.cancel(w.cancel)
				continue
			}
			intrinsics.atomic_store(&w.fault, 1)
			owner.cancel(w.cancel)
			return
		case .Timeout:
			continue
		case:
			intrinsics.atomic_store(&w.fault, 1)
			owner.cancel(w.cancel)
			return
		}
	}
}

@(private)
watched :: proc(op: client.Op) -> bool {
	return op == .Query || op == .Set || op == .Delete
}

@(private)
answer :: proc(o: ^owner.Owner, ch: int, link: ^client.Link, id: u32, req: client.Request, frame_ms: int, allocator: mem.Allocator) -> bool {
	cancel: owner.Cancel
	// A cancel that is already waiting wins before any lookup.
	h, hst := client.link_header(link, 0)
	#partial switch hst {
	case .None:
		if h.tag != .Cancel || h.id != id {
			return false
		}
		client.link_consume(link)
		return send_status(link, id, .Cancelled, frame_ms)
	case .Timeout:
	case:
		return false
	}
	oreq := owner.Request {
		channel  = ch,
		op       = op_of(req.op),
		kind     = req.kind,
		scope    = req.scope,
		key      = req.key,
		prefix   = req.prefix,
		pattern  = req.pattern,
		value    = req.value,
		expected = req.expected,
		limit    = req.limit,
		offset   = req.offset,
		cancel   = &cancel,
	}
	watch := Watch {
		link   = link,
		id     = id,
		cancel = &cancel,
	}
	th: ^thread.Thread
	if watched(req.op) {
		th = thread.create(watch_main)
		if th == nil {
			return send_status(link, id, .Resource, frame_ms)
		}
		th.data = &watch
		thread.start(th)
	}
	res, oerr := owner.call(o, oreq, allocator)
	if th != nil {
		intrinsics.atomic_store(&watch.done, 1)
		thread.join(th)
		thread.destroy(th)
	}
	defer owner.destroy_result(&res, allocator)
	if intrinsics.atomic_load(&watch.fault) != 0 {
		return false
	}
	out := client.Result {
		exists   = res.exists,
		live     = res.live,
		revision = res.revision,
		applied  = res.applied,
		created  = res.created,
		entry    = client.Entry(res.entry),
		entries  = transmute([]client.Entry)res.entries,
		more     = res.more,
		complete = res.complete,
		reason   = res.reason,
		visited  = res.visited,
		scanned  = res.scanned,
		steps    = res.steps,
		cost     = res.cost,
	}
	frame, fail := client.reply_frame(id, status_of(oerr), out, allocator)
	if fail != .None {
		// The result cannot be sent. The status says why and nothing else.
		return send_status(link, id, fail, frame_ms)
	}
	defer delete(frame, allocator)
	return client.link_write(link, frame, frame_ms) == .None
}
