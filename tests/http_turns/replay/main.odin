package main

// Replay of tests/http_turns/Turn.qnt through the production decisions.
//
// Input is one command per line on standard input. Every command applies a
// production decision to decoded inputs and prints the observed state as one
// JSON line. The expected values of a trace are never given to this program,
// so they can neither select nor replace an observation. The driver
// (tests/http_turns/replay.py) compares each line with the model.
//
//   reset                                  fresh settlement state
//   in NAME WROTE CODE                     httpturn.settle_step on that state
//   settle REASON LATCH                    httpturns.settle_reason
//   bind ROUTE GRANT MODEL ENDPOINT MODE   httpturns.check_binding
//
// The two import paths below are replaced by the mutation check, which builds
// this same file against mutated copies of settle.odin and policy.odin.

import "core:c"
import "core:fmt"
import "core:strings"
import "../../../odin/adapter"
import "../../../odin/httpturns"
import httpturn "../../../vendor/miko/httpturn"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private = "file", link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
}

settle: httpturn.Settle

lower :: proc(v: any) -> string {
	return strings.to_lower(fmt.tprintf("%v", v), context.temp_allocator)
}

state_line :: proc() {
	fmt.print("{")
	fmt.printf(
		"\"phase\":\"%s\",\"fault\":\"%s\",\"sends\":%d,\"head\":%v,\"evidence\":%v,\"trailer\":%v,\"emits\":%d,\"stopped\":%v,\"unknown\":%v,\"status\":%d",
		lower(settle.phase), lower(settle.fault), settle.sends, settle.head, settle.evidence, settle.trailer,
		settle.emits, settle.stopped, settle.unknown, settle.status,
	)
	fmt.println("}")
}

input_of :: proc(name: string) -> (httpturn.Input, bool) {
	switch name {
	case "admit":          return .Admit, true
	case "reject":         return .Reject, true
	case "head":           return .Head, true
	case "bad_status":     return .Bad_Status, true
	case "delta":          return .Delta, true
	case "usage":          return .Usage, true
	case "terminal":       return .Terminal, true
	case "trailer":        return .Trailer, true
	case "bad_frame":      return .Bad_Frame, true
	case "provider_error": return .Provider_Error, true
	case "eof":            return .Eof, true
	case "fail":           return .Fail, true
	case "cancel":         return .Cancel, true
	case "expire":         return .Expire, true
	case "revoke":         return .Revoke, true
	case "sink_stop":      return .Sink_Stop, true
	}
	return .Admit, false
}

reason_of :: proc(name: string) -> (adapter.Reason, bool) {
	switch name {
	case "none":              return .None, true
	case "transport_failed":  return .Transport_Failed, true
	case "driver_internal":   return .Driver_Internal, true
	case "driver_cancelled":  return .Driver_Cancelled, true
	case "protocol_failed":   return .Protocol_Failed, true
	case "timed_out":         return .Timed_Out, true
	case "permission_denied": return .Permission_Denied, true
	case "cancelled":         return .Cancelled, true
	case "tool_stop":         return .Tool_Stop, true
	case "output_exceeded":   return .Output_Exceeded, true
	case "sink_closed":       return .Sink_Closed, true
	case "refused":           return .Refused, true
	}
	return .None, false
}

latch_of :: proc(name: string) -> (httpturns.Latch, bool) {
	switch name {
	case "none":            return .None, true
	case "status":          return .Status, true
	case "receiver":        return .Receiver, true
	case "cancel":          return .Cancel, true
	case "expired":         return .Expired, true
	case "connect_timeout": return .Connect_Timeout, true
	case "head_timeout":    return .Head_Timeout, true
	case "idle_timeout":    return .Idle_Timeout, true
	case "revoked":         return .Revoked, true
	case "other":           return .Other, true
	}
	return .None, false
}

route_of :: proc(name: string) -> adapter.Route {
	if route, ok := adapter.parse_http_provider(name); ok {
		return route
	}
	return .Claude_Code // a foreign route
}

bind :: proc(route_name, grant_name, model, endpoint, mode: string) -> (verdict: string, ok: bool) {
	route := route_of(route_name)
	grant := route_of(grant_name)
	path := "/v1"
	public_base := "https://api.openai.com/v1"
	if row, known := httpturns.endpoint_of(route); known {
		path = row.path
		public_base = row.public_base
	}
	m, gm: string
	switch model {
	case "same":    m, gm = "m-1", "m-1"
	case "diff":    m, gm = "m-1", "m-2"
	case "invalid": m, gm = "bad model", "bad model"
	case: return "", false
	}
	e, ge: string
	switch endpoint {
	case "loopback":
		e = fmt.tprintf("http://127.0.0.1:4242%s", path)
		ge = e
	case "public":
		e, ge = public_base, public_base
	case "diff":
		e = fmt.tprintf("http://127.0.0.1:4242%s", path)
		ge = fmt.tprintf("http://127.0.0.1:4243%s", path)
	case "bad":
		e, ge = "x", "x"
	case "badport":
		e = fmt.tprintf("http://127.0.0.1:0%s", path)
		ge = e
	case: return "", false
	}
	run_mode := httpturns.Mode.Loopback
	switch mode {
	case "loopback":
	case "public":
		run_mode = .Public
	case: return "", false
	}
	v := httpturns.check_binding(route, adapter.http_provider_name(route), adapter.http_provider_name(grant), m, gm, e, ge, run_mode)
	return lower(v), true
}

bad :: proc(line: string) {
	// Only a fixed message: a command is never echoed.
	fmt.println("DECODE")
	_ = line
}

command :: proc(line: string) {
	fields := strings.split(line, " ", context.temp_allocator)
	if len(fields) == 0 {
		return
	}
	switch fields[0] {
	case "decision":
		if len(fields) != 2 { bad(line); return }
		decision_replay(fields[1])
	case "reset":
		settle = {}
		state_line()
	case "in":
		if len(fields) != 4 {
			bad(line)
			return
		}
		input, known := input_of(fields[1])
		code := 0
		for ch in transmute([]u8)fields[3] {
			if ch < '0' || ch > '9' {
				bad(line)
				return
			}
			code = code * 10 + int(ch - '0')
		}
		if !known || code > 65535 || (fields[2] != "0" && fields[2] != "1") {
			bad(line)
			return
		}
		_ = httpturn.settle_step(&settle, input, fields[2] == "1", u16(code))
		state_line()
	case "settle":
		if len(fields) != 3 {
			bad(line)
			return
		}
		reason, rok := reason_of(fields[1])
		latch, lok := latch_of(fields[2])
		if !rok || !lok {
			bad(line)
			return
		}
		fmt.println(lower(httpturns.settle_reason(reason, latch)))
	case "bind":
		if len(fields) != 6 {
			bad(line)
			return
		}
		verdict, ok := bind(fields[1], fields[2], fields[3], fields[4], fields[5])
		if !ok {
			bad(line)
			return
		}
		fmt.println(verdict)
	case:
		bad(line)
	}
}

main :: proc() {
	buf := make([dynamic]u8, 0, 4096)
	chunk: [4096]u8
	for {
		n := c_read(0, raw_data(chunk[:]), uint(len(chunk)))
		if n <= 0 {
			break
		}
		append(&buf, ..chunk[:n])
	}
	text := string(buf[:])
	for line in strings.split_lines_iterator(&text) {
		if len(line) > 0 {
			command(line)
		}
		free_all(context.temp_allocator)
	}
}
