#+build darwin
package main

import "base:intrinsics"
import "core:sys/posix"
import q "../../agentquota"
import local "../../quotaquery/local"

@(private = "file")
SUBSCRIPTION_SIGNALS :: [3]posix.Signal{.SIGPIPE, .SIGINT, .SIGTERM}

Subscription_Signals :: struct {
	prior: [len(SUBSCRIPTION_SIGNALS)]posix.sigaction_t,
	installed: int,
}

@(private = "file")
subscription_interrupted: i32 // accessed atomically, including in the signal handler

@(private = "file")
subscription_signal :: proc "c" (sig: posix.Signal) {
	// No host work in signal context. EPIPE is handled by the sink.
	if sig != .SIGPIPE {intrinsics.atomic_store(&subscription_interrupted, 1)}
}

subscription_stop_code :: proc(_: rawptr) -> q.Code {
	return .Cancelled if intrinsics.atomic_load(&subscription_interrupted) != 0 else .Ok
}

subscription_signals_start :: proc(scope: ^Subscription_Signals) -> bool {
	intrinsics.atomic_store(&subscription_interrupted, 0)
	action := posix.sigaction_t{sa_handler = subscription_signal}
	if posix.sigemptyset(&action.sa_mask) != 0 {return false}
	for sig, i in SUBSCRIPTION_SIGNALS {
		if posix.sigaction(sig, &action, &scope.prior[i]) != .OK {return false}
		scope.installed += 1
	}
	return true
}

subscription_signals_end :: proc(scope: ^Subscription_Signals) -> bool {
	ok := true
	signals := SUBSCRIPTION_SIGNALS
	for scope.installed > 0 {
		scope.installed -= 1
		i := scope.installed
		if posix.sigaction(signals[i], &scope.prior[i], nil) != .OK {ok = false}
	}
	return ok
}

Subscription_Sink :: struct {
	last_ms, deadline_ms: u64,
}

subscription_sink_start :: proc() -> (Subscription_Sink, q.Code) {
	now, ok := local.monotonic_ms()
	if !ok || now > max(u64) - 1000 {return {}, .Clock_Error}
	return {last_ms = now, deadline_ms = now + 1000}, .Ok
}

@(private = "file")
subscription_drain :: proc(sink: ^Subscription_Sink, fd: posix.FD, bytes: []u8, cancellable: bool) -> q.Code {
	rest := bytes
	for len(rest) != 0 {
		if cancellable && subscription_stop_code(nil) != .Ok {return .Cancelled}
		now, ok := local.monotonic_ms()
		if !ok || now < sink.last_ms {return .Clock_Error}
		if now >= sink.deadline_ms {return .Timeout}
		sink.last_ms = now
		// Bound each wait so SIGINT is observed even if delivered to another thread.
		ready := posix.pollfd{fd = fd, events = {.OUT}}
		count := posix.poll(&ready, 1, i32(min(sink.deadline_ms - now, 10)))
		if count < 0 && posix.errno() != .EINTR {return .Temporary}
		if count <= 0 {continue}
		if .OUT not_in ready.revents || .ERR in ready.revents || .HUP in ready.revents ||
		   .NVAL in ready.revents {return .Temporary}
		now, ok = local.monotonic_ms()
		if !ok || now < sink.last_ms {return .Clock_Error}
		if now >= sink.deadline_ms {return .Timeout}
		sink.last_ms = now
		if cancellable && subscription_stop_code(nil) != .Ok {return .Cancelled}
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n > 0 {
			rest = rest[int(n):]
			continue
		}
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		return .Temporary
	}
	return .Ok
}

subscription_write :: proc(sink: ^Subscription_Sink, fd: posix.FD, text: string, cancellable: bool) -> q.Code {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 {return .Temporary}
	nonblock := transmute(i32)posix.O_Flags{.NONBLOCK}
	changed := flags & nonblock == 0
	if changed && posix.fcntl(fd, .SETFL, flags | nonblock) < 0 {return .Temporary}
	code := subscription_drain(sink, fd, transmute([]u8)text, cancellable)
	if changed {
		// The open file description can be shared with the launcher.
		for _ in 0 ..< 16 {
			if posix.fcntl(fd, .SETFL, flags) >= 0 {return code}
			if posix.errno() != .EINTR {break}
		}
		return .Cleanup_Failed
	}
	return code
}
