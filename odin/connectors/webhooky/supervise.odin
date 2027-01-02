#+build darwin
package webhooky

import "core:mem"
import "core:strings"
import "core:time"
import evs "../../eventsserve"
import hook "../../hookintake"
import tr "../transport"

Notice :: enum u8 { None, Disconnected, Clean_Close, Deadline, Policy, Unsafe_Output }

Supervisor :: struct {
	client: tr.Client,
	socket: tr.Upgrade,
	hosts: [1]string,
	url: string,
	allocator: mem.Allocator,
	run_start, run_end: i64,
	run_delay, reconnect_delay: int,
	connected, terminal: bool,
	notice: Notice,
	test_deadline: ^bool, // consulted only between exchanges in test builds
	test_seconds: ^i64, // borrowed test clock, stable during synchronous calls
}

// A canonical HTTPS DNS origin. No path, even a trailing slash, is part
// of this binding. Transport additionally checks resolution and dialing.
origin_host :: tr.upgrade_host

// Initialize in place. Endpoint and test setup borrow their owner until close.
supervisor_open :: proc(s: ^Supervisor, endpoint, uuid: string, test: ^tr.Test_Setup, a: mem.Allocator) -> bool {
	host, valid := origin_host(endpoint)
	if !valid || !uuid_valid(uuid) do return false
	url, err := strings.concatenate({endpoint, "/_ws/", uuid}, a)
	if err != nil do return false
	s.hosts[0] = host
	if tr.client_open(&s.client, {hosts = s.hosts[:], test = test}, a) != .None {
		delete(url, a)
		return false
	}
	s.url, s.allocator = url, a
	return true
}

supervisor_close :: proc(s: ^Supervisor) {
	tr.upgrade_close(&s.socket)
	tr.client_close(&s.client)
	if s.url != "" do delete(s.url, s.allocator)
	s^ = {}
}

request_cancelled :: proc(r: evs.Remote_Request) -> bool {
	return r.cancelled != nil && r.cancelled(r.cancel_user)
}

@(private = "file")
live_request :: proc(user: rawptr) -> bool {
	return !request_cancelled((^evs.Remote_Request)(user)^)
}

// Gap and terminal notices contain no provider-supplied data. Read/clear only
// from the owner after collecting a completed exchange.
supervisor_notice :: proc(s: ^Supervisor) -> Notice {
	notice := s.notice
	s.notice = .None
	return notice
}

@(private = "file")
disconnect :: proc(s: ^Supervisor, reason: Notice, run_failure: bool, observation: ^evs.Remote_Observation) {
	tr.upgrade_close(&s.socket)
	s.connected = false
	s.notice = reason
	switch reason {
	case .Policy, .Unsafe_Output:
		s.terminal = true
		observation.result = .Denied if reason == .Policy else .Invalid
	case .Clean_Close, .Deadline:
		s.run_end, s.reconnect_delay, s.run_delay = 0, 0, 0
		observation.result = .Continue
	case .Disconnected:
		observation.result = .Transient
		if time.tick_now()._nsec-s.run_start >= i64(time.Minute) do s.run_delay = 0
		if run_failure {
			s.run_end, s.reconnect_delay = 0, 0
			s.run_delay = clamp(s.run_delay*2, 1000, 60000)
			observation.delay_ms = s.run_delay
		} else {
			s.reconnect_delay = clamp(s.reconnect_delay*2, 500, 30000)
			observation.delay_ms = s.reconnect_delay
		}
	case .None:
		observation.result = .Denied
	}
}

@(private = "file")
start_run :: proc(s: ^Supervisor, now: i64) {
	s.run_start = now
	s.run_end = now + i64(tr.UPGRADE_RUN)
}

// Start one session or read one message. The owner regains control after the
// upgrade, ready/filtered markers and every record. The one-record handoff
// applies backpressure even before the shared eight-record queue limit.
supervisor_exchange :: proc(s: ^Supervisor, request: evs.Remote_Request, reg: ^hook.Registration,
                             evidence: ^Evidence) -> (out: evs.Remote_Observation) {
	out.ticket = request.ticket
	evidence^ = {}
	if request_cancelled(request) {
		disconnect(s, .None, false, &out)
		return
	}
	if s.terminal {
		out.result = .Denied
		return
	}
	descriptor := request.descriptor
	credential, valid := credentials(descriptor.binding.endpoint, request.credentials)
	if !valid || reflected(s.url, {credential.key, credential.secret}) || request.ticket.generation == 0 || request.ticket.attempt == 0 ||
	   (descriptor.operation != .Relay_Stream && descriptor.operation != .Relay_Verify) ||
	   (descriptor.operation == .Relay_Verify && reg == nil) {
		disconnect(s, .Policy, false, &out)
		return
	}
	// lifetime: upgrade_admission clears this stack borrow under the bridge
	// mutex before the exchange returns. The TLS guard can use it meanwhile.
	live := request
	admission := tr.Live_Admission{ctx = &live, allowed = live_request}
	defer tr.upgrade_admission(&s.socket, {})
	now := time.tick_now()._nsec
	if s.run_end == 0 do start_run(s, now)
	expired := now >= s.run_end
	when ODIN_TEST {
		if s.test_deadline != nil do expired |= s.test_deadline^
	}
	if expired {
		disconnect(s, .Deadline, false, &out)
		return
	}
	scratch := s.client.allocator
	if !s.connected {
		authorization, err := strings.concatenate({"Bearer ", credential.key, ":", credential.secret}, scratch)
		if err != nil {
			disconnect(s, .Disconnected, true, &out)
			return
		}
		defer delete(authorization, scratch)
		failure := tr.upgrade_open(&s.socket, &s.client, s.url, authorization, admission, s.run_end)
		if failure.code == .None {
			s.connected = true
			out.result = .Continue
		} else if failure.code == .Cancelled {
			disconnect(s, .None, false, &out)
		} else if time.tick_now()._nsec >= s.run_end {
			disconnect(s, .Deadline, false, &out)
		} else if failure.status == 401 || failure.status == 403 ||
		   failure.code == .Host_Refused || failure.code == .Address_Refused ||
		   failure.code == .Tls_Validation || failure.code == .Invalid_Request {
			disconnect(s, .Policy, false, &out)
		} else if failure.status == 429 || failure.status >= 500 {
			disconnect(s, .Disconnected, s.reconnect_delay == 0, &out)
		} else if failure.code == .Protocol || failure.code == .Too_Large || failure.code == .Tls_Protocol {
			disconnect(s, .Unsafe_Output, false, &out)
		} else {
			disconnect(s, .Disconnected, s.reconnect_delay == 0, &out)
		}
		return
	}

	tr.upgrade_admission(&s.socket, admission)
	bytes, status := tr.upgrade_next(&s.socket, scratch)
	switch status {
	case .None, .Invalid:
		disconnect(s, .Unsafe_Output, false, &out)
	case .Lost:
		disconnect(s, .Disconnected, false, &out)
	case .Memory:
		disconnect(s, .Disconnected, true, &out)
	case .Deadline:
		disconnect(s, .Deadline, false, &out)
	case .Cancelled:
		disconnect(s, .None, false, &out)
	case .Clean_Close:
		disconnect(s, .Clean_Close, false, &out)
	case .Policy_Close:
		disconnect(s, .Policy, false, &out)
	case .Message:
		defer delete(bytes)
		out = observe(s, request, bytes[:], credential, reg, evidence)
	}
	return
}

// The parsers share the scratch allocator. Classify allocation pressure
// separately from invalid input, including failures reported through a bool.
@(private = "file")
Allocation_Use :: struct {
	backing: mem.Allocator,
	failed: bool,
}

@(private = "file")
observe_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                         old: rawptr, old_size: int, location := #caller_location) ->
                         ([]u8, mem.Allocator_Error) {
	use := (^Allocation_Use)(data)
	memory, err := use.backing.procedure(use.backing.data, mode, size, alignment, old, old_size, location)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		use.failed |= err != nil
	}
	return memory, err
}

@(private = "file")
observe :: proc(s: ^Supervisor, request: evs.Remote_Request, data: []u8, credential: Credentials,
                 reg: ^hook.Registration, evidence: ^Evidence) -> (out: evs.Remote_Observation) {
	out.ticket = request.ticket
	scratch_use := Allocation_Use{backing = s.client.allocator}
	output_use := Allocation_Use{backing = request.allocator}
	scratch := mem.Allocator{observe_allocate, &scratch_use}
	output := mem.Allocator{observe_allocate, &output_use}
	secrets := []string{credential.key, credential.secret}
	record, status := record_read(data, secrets, scratch)
	switch status {
	case .Ready:
		out.result = .Continue
		return
	case .Invalid, .Reflected:
		reason := Notice.Disconnected if scratch_use.failed else Notice.Unsafe_Output
		disconnect(s, reason, scratch_use.failed, &out)
		return
	case .Record:
	}
	defer record_destroy(&record)
	binding := request.descriptor.binding
	wire, token: string
	if request.descriptor.operation == .Relay_Verify {
		now := supervisor_seconds(s)
		result: Verify_Result
		wire, token, evidence^, result = verify(&record, reg, request.descriptor.frame_authority,
			{now, now > 0}, binding.include_fetched, request_cancelled(request), credential, scratch, output)
		if result == .Invalid {
			pressure := scratch_use.failed || output_use.failed
			reason := Notice.Disconnected if pressure else Notice.Unsafe_Output
			if request_cancelled(request) do reason = .None
			disconnect(s, reason, pressure, &out)
			return
		}
	} else if !record.fetched || binding.include_fetched {
		ok: bool
		wire, token, ok = envelope(&record.doc, record.payload, binding.id, record.t, secrets, scratch, output)
		if !ok {
			pressure := scratch_use.failed || output_use.failed
			disconnect(s, .Disconnected if pressure else .Unsafe_Output, pressure, &out)
			return
		}
	}
	if request_cancelled(request) {
		delete(wire, request.allocator)
		delete(token, request.allocator)
		disconnect(s, .None, false, &out)
		return
	}
	s.reconnect_delay, s.run_delay = 0, 0
	if wire == "" {
		out.result = .Continue
		return
	}
	items, err := make([]evs.Remote_Event, 1, request.allocator)
	if err != nil {
		delete(wire, request.allocator)
		delete(token, request.allocator)
		disconnect(s, .Disconnected, true, &out)
		return
	}
	items[0].envelope = wire
	out.result, out.token, out.events = .Page, token, items
	return
}

// The same clock feeds verification and the owner's transactional recheck.
supervisor_seconds :: proc(s: ^Supervisor) -> i64 {
	when ODIN_TEST {
		if s.test_seconds != nil do return s.test_seconds^
	}
	return time.to_unix_nanoseconds(time.now()) / i64(time.Second)
}
