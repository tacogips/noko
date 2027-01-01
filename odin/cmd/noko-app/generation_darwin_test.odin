#+test
#+build darwin
package main

import "core:testing"
import px "core:sys/posix"
import dd "../../desktopdelivery"

// Testing is used only by the opt-in test bodies.
@(private = "file")
managed_launch_test_imports :: proc() {
	_ = testing.fail
}

when #config(NOKO_MANAGED_LAUNCH_TESTS, false) {
	@(test)
	managed_launch_decodes_exact_current_and_previous_frames :: proc(t: ^testing.T) {
		for previous in ([?]bool{false, true}) {
			record, ok := managed_launch_test_record(previous)
			if !testing.expect(t, ok) do return
			wire, decoded := generation_decode_launch(&record)
			if !testing.expect(t, decoded) do return
			testing.expect_value(t, wire.state.sequence, u64(9))
			testing.expect_value(t, wire.state.previous != {}, previous)
			testing.expect_value(t, wire.transaction[0], u8(4))
			testing.expect_value(t, wire.owner.parent.pid, i32(100))
			testing.expect_value(t, wire.child.birth, u64(4_000_002))
			testing.expect_value(t, wire.files[0].metadata.modified_sec, i64(-1))
			testing.expect_value(t, wire.files[0].metadata.size, i64(7))
			testing.expect_value(t, wire.files[1].id.inode, u64(19))

			// Parent PID above INT32_MAX, invalid device extension, noncanonical
			// state length and trailing bytes must never publish a handoff.
			for at in ([?]int{GENERATION_HEADER+132, GENERATION_HEADER+64, GENERATION_HEADER+164}) {
				bad := record
				bad.bytes[at] = 0xff
				_, accepted := generation_decode_launch(&bad)
				testing.expect(t, !accepted)
			}
			record.used -= 1
			_, truncated := generation_decode_launch(&record)
			testing.expect(t, !truncated)
		}
	}

	@(test)
	managed_launch_channel_refuses_wrong_phase_partial_and_tail :: proc(t: ^testing.T) {
		pair: [2]px.FD
		if !testing.expect(t, px.socketpair(.UNIX, .STREAM, px.Protocol(0), &pair) == .OK) do return
		defer testing.expect(t, px.close(pair[0]) == .OK)
		defer if pair[1] >= 0 do testing.expect(t, px.close(pair[1]) == .OK)
		if !testing.expect(t, generation_socket_prepare(pair[0])) do return

		// This is a real socketpair, but this process is its creator and
		// therefore its endpoint cannot authenticate our actual parent.
		testing.expect_value(t, generation_peer(pair[0]).pid, i32(0))
		h: Generation_Host
		record: Generation_Record
		payload: [112]u8
		ack: [GENERATION_HEADER+112]u8
		if !testing.expect(t, generation_pack_record(.Ack, payload[:], ack[:])) do return
		if !testing.expect(t, managed_launch_test_write(pair[1], ack[:])) do return
		deadline := generation_now(&h) + GENERATION_STOP_NS
		testing.expect(t, generation_read_record(&h, .Ack, &record, deadline, pair[0]))
		testing.expect(t, generation_channel_idle(pair[0]))
		if !testing.expect(t, managed_launch_test_write(pair[1], ack[:])) do return
		testing.expect(t, !generation_read_record(&h, .Launch, &record, deadline, pair[0]))
		testing.expect(t, !generation_channel_idle(pair[0]))

		// Drain the known bad input and show EOF in the middle of the body
		// cannot publish a record, even when its header is valid.
		leftover: [112]u8
		if !testing.expect(t, generation_transfer(&h, pair[0], leftover[:], deadline, false)) do return
		if !testing.expect(t, managed_launch_test_write(pair[1], ack[:GENERATION_HEADER+2])) do return
		closed := px.close(pair[1])
		pair[1] = -1
		testing.expect(t, closed == .OK)
		testing.expect(t, !generation_read_record(&h, .Ack, &record, deadline, pair[0]))
		testing.expect_value(t, record.used, 0)
	}

	@(test)
	managed_launch_stop_revokes_at_partial_and_rejects_replay :: proc(t: ^testing.T) {
		for bad_token in ([?]bool{false, true}) {
			pair: [2]px.FD
			if !testing.expect(t, px.socketpair(.UNIX, .STREAM, px.Protocol(0), &pair) == .OK) do return
			defer testing.expect(t, px.close(pair[0]) == .OK)
			defer testing.expect(t, px.close(pair[1]) == .OK)
			if !testing.expect(t, generation_socket_prepare(pair[0])) do return
			h := Generation_Host{control = .Live}
			h.binding[0], h.binding[79] = 7, 12
			payload := h.binding
			if bad_token do payload[79] = 13
			bytes: [91]u8
			if !testing.expect(t, generation_pack_record(.Stop, payload[:], bytes[:]) &&
			   managed_launch_test_write(pair[1], bytes[:4])) {return}
			testing.expect(t, generation_receive_control(&h, pair[0]))
			testing.expect_value(t, h.control, Generation_Control.Stop)
			testing.expect(t, !h.stop_received && h.stop_at == 4 && h.stop_deadline > 0)
			deadline := h.stop_deadline
			if !testing.expect(t, managed_launch_test_write(pair[1], bytes[4:])) do return
			testing.expect_value(t, generation_receive_control(&h, pair[0]), !bad_token)
			testing.expect_value(t, h.stop_deadline, deadline)
			if !bad_token {
				if !testing.expect(t, managed_launch_test_write(pair[1], bytes[:])) do return
				testing.expect(t, !generation_receive_control(&h, pair[0]))
			}
		}
	}

	@(test)
	managed_launch_bundle_shapes_are_checked_independently_of_environment :: proc(t: ^testing.T) {
		for name in ([?]string{
			"/work/Noko.app/Contents/MacOS/noko-app",
			"/work/Renamed/Contents/MacOS/noko-app",
			"/work/Renamed/MacOS/noko-app",
			"/work/renamed.APP/noko-app",
			"/work/.delivery-previous/noko-app",
			"/work/run.ABCD/install/partial/noko-app",
			"/work/run.ABCD/workspace/stage-a/noko-app",
		}) {
			testing.expect(t, generation_managed_path(name), name)
		}
		testing.expect(t, !generation_managed_path("/work/local/noko-app"))
		testing.expect(t, !generation_managed_path("/work/noko.app-build/noko-app"))
		actual, resolved := generation_process_path(i32(px.getpid()))
		testing.expect(t, resolved && generation_path_text(&actual) != "")
		testing.expect(t, generation_process(i32(px.getpid())).birth > 0)
		if resolved do testing.expect(t, generation_loose_spelling(&actual, &actual))
	}
}

// The fixture emits the wire order from launcher_session.Product._frame.
// Canonical state is produced by the public delivery encoder.
@(private = "file")
managed_launch_test_record :: proc(previous: bool) -> (Generation_Record, bool) {
	state := dd.State{
		root = {1, 12}, sequence = 9, current = {{0 = 1}, {0 = 2}},
	}
	if previous do state.previous = {{0 = 3}, {0 = 4}}
	state_bytes, err := dd.encode_state(state, context.allocator)
	if err != .None do return {}, false
	defer delete(state_bytes)
	record: Generation_Record
	// Build the payload separately because the frame encoder copies it.
	storage: [593]u8
	out := storage[:446+len(state_bytes)]
	out[0], out[16], out[32], out[48] = 1, 2, 3, 4
	at := 64
	for inode in ([?]u64{10, 11, 12, 13}) {
		managed_launch_test_number(out, &at, 1, 8)
		managed_launch_test_number(out, &at, inode, 8)
	}
	for value in ([?]u64{501, 100, 101}) {managed_launch_test_number(out, &at, value, 4)}
	for value in ([?]u64{3_000_001, 4_000_002, 7_000_003}) {managed_launch_test_number(out, &at, value, 8)}
	managed_launch_test_number(out, &at, u64(len(state_bytes)), 2)
	copy(out[at:], state_bytes)
	at += len(state_bytes)
	for inode in ([?]u64{15, 16, 17}) {
		managed_launch_test_number(out, &at, 1, 8)
		managed_launch_test_number(out, &at, inode, 8)
	}
	for inode in ([?]u64{18, 19}) {
		for value in ([?]u64{1, inode, 7}) {managed_launch_test_number(out, &at, value, 8)}
		for value in ([?]u64{0o100755, 501, 20, 1, 0, 9}) {managed_launch_test_number(out, &at, value, 4)}
		for value in ([?]u64{max(u64), 0, 1}) {
			managed_launch_test_number(out, &at, value, 8)
			managed_launch_test_number(out, &at, 99, 4)
		}
		out[at] = u8(inode)
		at += 32
	}
	record.used = GENERATION_HEADER + len(out)
	packed := at == len(out) && generation_pack_record(.Launch, out, record.bytes[:record.used])
	return record, packed
}

@(private = "file")
managed_launch_test_number :: proc(dst: []u8, at: ^int, value: u64, width: int) {
	for i in 0..<width {dst[at^+i] = u8(value >> uint(8*(width-i-1)))}
	at^ += width
}

@(private)
managed_launch_test_write :: proc(fd: px.FD, bytes: []u8) -> bool {
	for at := 0; at < len(bytes); {
		n := int(px.write(fd, raw_data(bytes[at:]), uint(len(bytes[at:]))))
		if n < 0 && px.errno() == .EINTR do continue
		if n <= 0 || n > len(bytes)-at do return false
		at += n
	}
	return true
}
