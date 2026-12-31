// A collection keeps one writer lease, releasing the transaction lock for IO.
package connector_web

import "core:os"
import "core:strings"
import "core:time"
import "core:sync"
import registry "../registry"
import transport "../transport"
import collection "../webcollect"

COLLECT_TIMEOUT_SECONDS :: 40
COLLECT_REQUEST_SECONDS :: 2

@(private)
Collection_Action :: enum u8 { None, Collect, Read, Stop }

Collection_Point :: enum u8 { Before_Reserve, Before_Admission, After_Answer, After_Admission, Before_Output }

Collection_Controls :: struct {
	// All callbacks are synchronous and the caller owns data through run_collection_fixture.
	data: rawptr,
	reach: proc(data: rawptr, point: Collection_Point) -> bool,
	persist: collection.Probe,
	now: proc(data: rawptr) -> time.Tick,
	cancel: ^transport.Cancel,
}

@(private)
Collection_Context :: struct {
	controls: Collection_Controls,
	client: ^transport.Client,
	cancel: ^transport.Cancel,
	invocation_end, request_end: time.Tick,
}

@(private)
Collection_Work :: struct {
	owner: collection.Owner,
	state, staged: collection.State,
	page: collection.Page,
	line: [COLLECT_WIRE + 1]u8,
}

@(private)
clock :: proc(c: ^Collection_Context) -> time.Tick {
	return c.controls.now(c.controls.data) if c.controls.now != nil else time.tick_now()
}

@(private)
remaining :: proc(c: ^Collection_Context, end: time.Tick) -> time.Duration {
	if c.cancel != nil && sync.atomic_load(&c.cancel.flag) != 0 {return 0}
	return time.tick_diff(clock(c), end)
}

@(private)
reach_collection :: proc(c: ^Collection_Context, point: Collection_Point) -> bool {
	return (c.controls.reach == nil || c.controls.reach(c.controls.data, point)) &&
	       remaining(c, c.invocation_end) > 0
}

@(private)
collection_probe :: proc(data: rawptr, point: collection.Point, committing: bool) -> bool {
	c := cast(^Collection_Context)data
	return c.controls.persist == nil || c.controls.persist(c.controls.data, point, committing)
}

@(private)
collection_permit :: proc(data: rawptr) -> bool {
	c := cast(^Collection_Context)data
	return remaining(c, c.invocation_end) > 0
}

@(private)
collection_status :: proc(result: collection.Decision) -> Status {
	switch result {
	case .Ok: return .Ok
	case .Missing: return .Missing
	case .Busy: return .Busy
	case .Conflict: return .Conflict
	case .Corrupt: return .Corrupt
	case .Stopped: return .Stopped
	case .Exhausted: return .Exhausted
	case .Uncertain: return .Uncertain
	case .Expired: return .Timeout
	case .Unsupported: return .Unsupported
	case .Invalid, .Io: return .Collection_Io
	}
	return .Collection_Io
}

@(private)
collect_registered :: proc() -> bool {
	f, found := registry.find("web")
	if !found || !f.any_host || f.local || f.configured_host || len(f.hosts) != 0 ||
	   len(f.credential_hosts) != 0 || f.credential_header != "" || f.credential_prefix != "" {
		return false
	}
	for op in f.operations {
		if op.id == "collect" {return op.effect == .Read && op.scope == "public_web"}
	}
	return false
}

// Check the exact base under the transaction lock before a live admission or
// publication. The only other writer allowed under our lease is stop.
@(private)
live_ticket :: proc(s: ^collection.State, entry: collection.Entry, page: collection.Url) -> Status {
	if s.phase == .Stopped {return .Stopped}
	if !collection.permitted(s, entry.ticket) || s.ledger[s.requests-1] != entry ||
	   s.page_keys[entry.page].url != page {return .Conflict}
	return .Ok
}

@(private)
initial_load :: proc(w: ^Collection_Work, c: Command, source: collection.Source,
                      observer: collection.Observer) -> Status {
	result := collection.load(&w.owner, &w.state)
	if result == .Missing && c.action != .Read {
		collection.init(&w.state, source)
		if c.action == .Stop {collection.stop(&w.state)}
		result = collection.save(&w.owner, &w.state, observer)
	}
	if result != .Ok {return collection_status(result)}
	if c.action != .Read {
		if st := collection.mark(&w.owner); st != .Ok {return collection_status(st)}
	}
	if c.action == .Stop && w.state.phase != .Complete && w.state.phase != .Stopped {
		collection.stop(&w.state)
		return collection_status(collection.save(&w.owner, &w.state, observer))
	}
	if c.action == .Collect && collection.pending(&w.state) {
		ticket := w.state.ledger[w.state.requests-1].ticket
		if collection.settle(&w.state, ticket, .Lost) != .Ok {return .Corrupt}
		return collection_status(collection.save(&w.owner, &w.state, observer))
	}
	return .Ok
}

@(private)
admit_next :: proc(w: ^Collection_Work, c: ^Collection_Context, observer: collection.Observer) -> Status {
	if !reach_collection(c, .Before_Reserve) {return .Timeout}
	if st := collection.lock(&w.owner, c.invocation_end); st != .Ok {return collection_status(st)}
	if st := collection.load(&w.owner, &w.state); st != .Ok {return collection_status(st)}
	if w.state.phase == .Complete {return collection_status(collection.unlock(&w.owner))}
	decision := collection.reserve_next(&w.state)
	if decision == .Exhausted {
		if collection.fail_exhausted(&w.state) != .Ok {return .Corrupt}
		if saved := collection.save(&w.owner, &w.state, observer); saved != .Ok {return collection_status(saved)}
		return .Exhausted
	}
	if decision != .Ok {return collection_status(decision)}
	if st := collection.save(&w.owner, &w.state, observer); st != .Ok {return collection_status(st)}
	return collection_status(collection.unlock(&w.owner))
}

@(private)
collect_loop :: proc(w: ^Collection_Work, cmd: Command, c: ^Collection_Context, source: collection.Source,
                      observer: collection.Observer) -> (Status, int) {
	dispatched: u8
	for w.state.phase == .Ready {
		if st := admit_next(w, c, observer); st != .Ok {return st, 0}
		if w.state.phase == .Complete {break}
		entry := w.state.ledger[w.state.requests-1]
		page := w.state.page_keys[entry.page].url
		target_data: [collection.URL_LIMIT + len(collection.ALIAS)]u8
		target := Writer_Buf{data = target_data[:]}
		put(&target, collection.url_text(&page))
		if entry.target == .Alias {put(&target, collection.ALIAS)}
		if target.over {return .Corrupt, 0}
		url := string(target_data[:target.n])
		if st := collect_admitted(url); st != .Ok {return st, 0}

		if !reach_collection(c, .Before_Admission) {return .Timeout, 0}
		if st := collection.lock(&w.owner, c.invocation_end); st != .Ok {return collection_status(st), 0}
		if st := collection.load(&w.owner, &w.state); st != .Ok {return collection_status(st), 0}
		if st := live_ticket(&w.state, entry, page); st != .Ok {return st, 0}
		start := clock(c)
		left := time.tick_diff(start, c.invocation_end)
		if left <= 0 || (c.cancel != nil && sync.atomic_load(&c.cancel.flag) != 0) {return .Timeout, 0}
		if !collection.dispatch(&w.state, entry.ticket, &dispatched) {return .Conflict, 0}
		c.request_end = time.tick_add(start, min(left, COLLECT_REQUEST_SECONDS * time.Second))
		if st := collection.unlock(&w.owner); st != .Ok {return collection_status(st), 0}

		if !reach_collection(c, .After_Admission) {return .Timeout, 0}
		answer := collect_read_page(c, source, url, entry, &page, &w.page)
		if !reach_collection(c, .After_Answer) {return .Timeout, 0}
		if st := collection.lock(&w.owner, c.invocation_end); st != .Ok {return collection_status(st), 0}
		if st := collection.load(&w.owner, &w.state); st != .Ok {return collection_status(st), 0}
		if verdict := collection.publication(&w.state, entry.ticket, dispatched); verdict != .Ok {
			return collection_status(verdict), 0
		}
		if st := live_ticket(&w.state, entry, page); st != .Ok {return st, 0}
		committing := answer.disposition == .Commit
		if committing {
			#partial switch collection.commit(&w.state, &w.staged, entry.ticket, &w.page) {
			case .Ok:
				output := Writer_Buf{data = w.line[:]}
				collect_render(&output, cmd, &w.staged)
				if output.over {return .Too_Large, 0}
				w.state = w.staged
			case .Exhausted:
				committing = false
				answer = {.Failed, .Exhausted, 0}
			case:
				return .Conflict, 0
			}
		}
		if !committing {
			if st := collection.settle(&w.state, entry.ticket, answer.disposition); st != .Ok {
				return collection_status(st), 0
			}
		}
		if st := collection.save(&w.owner, &w.state, observer, committing); st != .Ok {
			return collection_status(st), 0
		}
		if st := collection.unlock(&w.owner); st != .Ok {return collection_status(st), 0}
		if answer.status != .Ok {return answer.status, answer.http}
	}
	return .Ok, 0
}

@(private)
collection_run :: proc(w: ^Collection_Work, cmd: Command, c: ^Collection_Context,
                         source: collection.Source, home: string) -> (Status, int) {
	active := cmd.action == .Collect
	if !collection_permit(c) {return .Timeout, 0}
	ob := collection.Observer{c, collection_probe, collection_permit}
	if st := collection.owner_open(&w.owner, home, cmd.key, source, cmd.action != .Read, active); st != .Ok {
		return collection_status(st), 0
	}
	if st := collection.lock(&w.owner, c.invocation_end); st != .Ok {return collection_status(st), 0}
	if st := initial_load(w, cmd, source, ob); st != .Ok {return st, 0}
	if st := collection.unlock(&w.owner); st != .Ok {return collection_status(st), 0}
	if !active || w.state.phase == .Complete {return .Ok, 0}
	if w.state.phase == .Stopped {return .Stopped, 0}
	if w.state.phase != .Ready {return .Conflict, 0}

	client: transport.Client
	opened := c.client == nil
	if opened {
		if transport.client_open(&client, {any_host = true}) != .None {return .Unsupported, 0}
		c.client = &client
	}
	defer if opened {
		transport.client_close(&client)
		c.client = nil
	}
	if !c.client.options.any_host || c.client.options.endpoint != nil || len(c.client.options.hosts) != 0 {
		return .Unsupported, 0
	}
	return collect_loop(w, cmd, c, source, ob)
}

@(private)
collect_command :: proc(client: ^transport.Client, cmd: Command, out: ^strings.Builder,
                        controls: Collection_Controls) -> (Status, int) {
	if !collect_registered() {return .Unsupported, 0}
	if len(cmd.url) > collection.SOURCE_LIMIT {return .Refused_Url, 0}
	if st := collect_admitted(cmd.url); st != .Ok {return st, 0}
	source, valid := collection.source_of(cmd.url)
	if !valid {return .Refused_Url, 0}
	home_buffer: [1025]u8
	home, err := os.lookup_env(home_buffer[:], "HOME")
	if err != nil || home == "" {return .Corrupt, 0}
	return collect_with_home(client, cmd, out, controls, source, home)
}

@(private)
collect_with_home :: proc(client: ^transport.Client, cmd: Command, out: ^strings.Builder,
                           controls: Collection_Controls, source: collection.Source, home: string) -> (Status, int) {
	c := Collection_Context{controls = controls, client = client, cancel = controls.cancel}
	c.invocation_end = time.tick_add(clock(&c), COLLECT_TIMEOUT_SECONDS * time.Second)
	w, alloc := new(Collection_Work)
	if alloc != nil {return .Memory, 0}
	defer free(w)
	if len(out.buf) > max(int) - len(w.line) || reserve(&out.buf, len(out.buf) + len(w.line)) != nil {
		return .Memory, 0
	}
	st, http := collection_run(w, cmd, &c, source, home)
	closed := collection.owner_close(&w.owner)
	if closed == .Uncertain || (st == .Ok && closed != .Ok) {return collection_status(closed), 0}
	if st != .Ok {return st, http}
	if !reach_collection(&c, .Before_Output) {return .Uncertain, 0}
	line := Writer_Buf{data = w.line[:]}
	collect_render(&line, cmd, &w.state)
	if line.over {return .Too_Large, 0}
	return collect_publish(out, string(w.line[:line.n])), 0
}

@(private)
execute_collect :: proc(client: ^transport.Client, c: Command, out: ^strings.Builder,
                         controls := Collection_Controls{}) -> int {
	st, http := collect_command(client, c, out, controls)
	if st != .Ok {render_failure(out, st, http)}
	return exit_code(st)
}

// Fixture entry point requires the existing test transport. Production uses
// the same parser and executor, with no hooks and no injected clock.
run_collection_fixture :: proc(client: ^transport.Client, args: []string, out: ^strings.Builder,
                                controls: Collection_Controls, host := Host{}) -> int {
	c, ok := parse_arguments(args)
	if client == nil || client.options.test == nil || !ok || c.action == .None {return run(client, args, out, host)}
	return execute_collect(client, c, out, controls)
}
