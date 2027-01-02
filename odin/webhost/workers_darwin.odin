#+build darwin
package webhost

// The worker settings adapter beside the other HTTP handlers. It binds one pool
// to this host, profile and publication and renders its snapshots. Decisions
// stay in localweb (authority) and webworkers (lifecycle).

import "core:strings"
import lw "../localweb"
import ww "../webworkers"

// The explicit startup opt-in. Disabled keeps the historical replies.
Workers :: struct {
	enabled, writable: bool,
}

@(private)
WORKERS_OWNER :: 1
@(private)
WORKERS_LOST :: 0

@(private)
Workers_Host :: struct {
	config:  Workers,
	pool:    ww.Pool,
	control: ^Control, // borrowed for the serving lifetime
}

// The owner this host may act as right now. Once the publication or control
// socket is lost the pool is joined and never recreated.
@(private)
workers_owner :: proc(workers: ^Workers_Host) -> u64 {
	if control_authority(workers.control) {return WORKERS_OWNER}
	ww.destroy(&workers.pool)
	return WORKERS_LOST
}

// Called once per loop turn, so progress never blocks HTTP or control.
@(private)
workers_progress :: proc(workers: ^Workers_Host) {
	if ww.snapshot(workers.pool).phase == .Stopped {return}
	if workers_owner(workers) == WORKERS_OWNER {ww.poll(workers.pool)}
}

@(private)
workers_failure := [ww.Failure]string {
	.None            = "null",
	.Spawn_Failed    = `"spawn_failed"`,
	.Ready_Timeout   = `"ready_timeout"`,
	.Unexpected_Exit = `"unexpected_exit"`,
}

@(private)
workers_phase := [ww.Phase]string {
	.Stopped  = "stopped",
	.Starting = "starting",
	.Running  = "running",
	.Stopping = "stopping",
}

@(private)
workers_document :: proc(buf: []u8, view: ww.Snapshot) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"enabled":`)
	strings.write_string(&b, "true" if view.enabled else "false")
	strings.write_string(&b, `,"count":`)
	strings.write_int(&b, int(view.count))
	strings.write_string(&b, `,"phase":"`)
	strings.write_string(&b, workers_phase[view.phase])
	strings.write_string(&b, `","generation":`)
	strings.write_u64(&b, view.generation)
	strings.write_string(&b, `,"live":`)
	strings.write_int(&b, int(view.live))
	strings.write_string(&b, `,"queued":`)
	strings.write_int(&b, int(view.queued))
	strings.write_string(&b, `,"busy":`)
	strings.write_int(&b, int(view.busy))
	strings.write_string(&b, `,"completed":`)
	strings.write_int(&b, int(view.completed))
	strings.write_string(&b, `,"result":`)
	if view.completed == 1 {
		strings.write_u64(&b, u64(view.result))
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, `,"failure":`)
	strings.write_string(&b, workers_failure[view.failure])
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// One completely framed, authorized request. buf receives the document.
@(private)
workers_reply :: proc(workers: ^Workers_Host, route: lw.Workers_Route, body: []u8, buf: []u8) -> lw.Reply {
	event := ww.Event{grant = workers.config.writable}
	invalid := false
	switch route {
	case .None:
		return gate_reply(500, `{"error":"internal"}`)
	case .Read:
		event.op = .Read
		invalid = len(body) != 0
	case .Write:
		setting, ok := ww.parse_setting(body)
		event.op, event.enabled, event.count = .Write, setting.enabled, setting.count
		invalid = !ok
	case .Start:
		event.op = .Start
		invalid = !ww.parse_empty(body)
	case .Stop:
		event.op = .Stop
		invalid = !ww.parse_empty(body)
	}
	if invalid {return gate_reply(400, `{"error":"invalid_worker_request"}`)}
	event.owner = workers_owner(workers)
	if event.owner == WORKERS_LOST {return gate_reply(403, `{"error":"worker_forbidden"}`)}
	view, code := ww.call(workers.pool, event)
	switch code {
	case .Ok: return gate_reply(200, workers_document(buf, view))
	case .Pending: return gate_reply(202, workers_document(buf, view))
	case .Conflict: return gate_reply(409, `{"error":"worker_conflict"}`)
	case .Forbidden: return gate_reply(403, `{"error":"worker_forbidden"}`)
	case .Invalid: return gate_reply(400, `{"error":"invalid_worker_request"}`)
	case .Unavailable, .Stale: return gate_reply(503, `{"error":"worker_unavailable"}`)
	}
	return gate_reply(500, `{"error":"internal"}`)
}
