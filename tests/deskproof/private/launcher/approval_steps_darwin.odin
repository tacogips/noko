#+build darwin
package main

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import link "../../../tests/deskproof/transport/link"

@(private)
deskproof_ticket_predicates :: proc() -> bool {
	deadline :: u64(800_000_000_000)
	floor :: u64(200_000_000_000)
	vectors := [?]struct{now, prior, deadline: u64, live: bool}{
		{0, 0, deadline, false},
		{floor-1, 0, deadline, false},
		{floor, 0, deadline, true},
		{floor+1, 0, deadline, true},
		{floor, floor, deadline, true},
		{floor+1, floor+1, deadline, true},
		{floor, floor+1, deadline, false},
		{deadline-1, floor, deadline, true},
		{deadline, floor, deadline, false},
		{deadline+1, floor, deadline, false},
		{1, 0, 0, false},
		{max(u64)-APPROVAL_WINDOW_NS-1, 0, max(u64), false},
		{max(u64)-APPROVAL_WINDOW_NS, 0, max(u64), true},
		{max(u64)-1, max(u64)-1, max(u64), true},
		{max(u64)-2, max(u64)-1, max(u64), false},
		{max(u64), max(u64)-1, max(u64), false},
	}
	for v in vectors {
		if ticket_clock_live(v.now, v.prior, v.deadline) != v.live {
			fmt.eprintf("approval ticket predicate now=%d prior=%d deadline=%d want=%v\n",
				v.now, v.prior, v.deadline, v.live)
			return false
		}
	}
	probe := Session{
		acquired = true, ticket = {deadline = deadline}, grant = {deadline = deadline},
		ticket_time = floor+1, snapshot_time = floor+1,
	}
	// Raw probes must leave every session field unchanged before looking
	// at the live filesystem or transferring a nonce.
	for cut in ([3]local.Install_Clock_Cut{.Snapshot, .Grant, .First_Enactment}) {
		if cut == .Snapshot do probe.snapshot_time = 0
		if cut == .Grant do probe.snapshot_time = floor+1
		if cut == .First_Enactment {
			probe.consumed = true
			probe.reply_time = floor+1
		}
		before := probe
		for sample in ([4]u64{0, floor, deadline, deadline+1}) {
			if accept_install_clock(&probe, cut, probe.grant, sample) || probe != before {
				fmt.eprintf("approval raw probe changed session cut=%v sample=%d\n", cut, sample)
				return false
			}
		}
	}
	original := [3]string{"up", "A", "B"}
	swapped := [3]string{"up", "B", "A"}
	with_nul := [3]string{"up", "A\x00", "B"}
	original_bytes := [7]u8{'u','p',0,'A',0,'B',0}
	swapped_bytes := [7]u8{'u','p',0,'B',0,'A',0}
	job_bytes := [4]u8{'j','o','b',0}
	original_digest := link.digest(original_bytes[:])
	swapped_digest := link.digest(swapped_bytes[:])
	job_digest := link.digest(job_bytes[:])
	return args_digest(original[:]) == original_digest && args_digest(swapped[:]) == swapped_digest &&
		ticket_args_match(original[:], original_digest) &&
		!ticket_args_match(swapped[:], original_digest) && !ticket_args_match(original[:], swapped_digest) &&
		!ticket_args_match(original[:], job_digest) && !ticket_args_match(with_nul[:], args_digest(with_nul[:]))
}

@(private)
deskproof_serve :: proc() -> bool {
	server: link.Server
	if err := link.accept(&server, .Approval); err != .None {
		fmt.eprintln("approval companion admission", err)
		return false
	}
	defer link.abort_server(&server)
	first, err := link.next(&server)
	if err != .None || first.closing || first.index != 0 {
		fmt.eprintln("approval first request", err)
		return false
	}
	if !deskproof_ticket_predicates() {
		return deskproof_admission_reply(&server, first, 1, .Invalid, 0)
	}

	// This is the independent launch control, before any history is credited.
	// The inherited descriptors and ticket come from the foreground checkout.
	args := [1]string{"status"}
	request, valid := parse_request(args[:], nil)
	if !valid do return deskproof_admission_reply(&server, first, 2, .Invalid, 0)
	s := Session{request = request}
	before := clock_ns(4)
	primary := open_session(&s, args[:])
	after := clock_ns(4)
	accepted := s.ticket_time
	ticket_ok := accepted != 0 && before != 0 && before <= accepted && accepted <= after &&
		ticket_clock_live(accepted, 0, s.ticket.deadline)
	dir_ok := launcher_environment()
	path: [1024]u8
	leaf := ""
	if posix.fcntl(RUN_FD, posix.FCNTL_Cmd(50), raw_data(path[:])) >= 0 && path[len(path)-1] == 0 {
		named := string(cstring(raw_data(path[:])))
		leaf = named[strings.last_index_byte(named, '/')+1:]
	}
	if primary != .None {
		// A successfully decoded ticket precedes launcher_environment. The
		// latter reads the kernel path of the same inherited descriptor.
		fmt.eprintf("approval launch open_session primary=%v ticketBracket=%v before=%d ticket=%d after=%d deadline=%d environment=%v runLeaf=%s acquired=%v consumed=%v\n",
			primary, ticket_ok, before, accepted, after, s.ticket.deadline, dir_ok, leaf, s.acquired, s.consumed)
	}
	cleanup := u32(0)
	if local.root_close(&s.root) != .None do cleanup += 1
	if local.workspace_close(&s.workspace) != .None do cleanup += 1
	if local.workspace_close(&s.run) != .None do cleanup += 1
	if close_inherited(s.request.verb) != .None do cleanup += 1
	if !ticket_ok do return deskproof_admission_reply(&server, first, 3, primary, cleanup)
	if !dir_ok do return deskproof_admission_reply(&server, first, 4, primary, cleanup)
	return deskproof_admission_reply(&server, first, 5, primary, cleanup)
}

@(private)
deskproof_admission_reply :: proc(server: ^link.Server, request: link.Request, cut: u16, primary: dd.Error, cleanup: u32) -> bool {
	data: [50]u8
	body := &link.Cursor{data = data[:]}
	hash := request.frame.hash
	link.put_bytes(body, hash[:])
	link.put_be(body, u8(1))
	link.put_be(body, u16(0))
	link.put_be(body, u8(2))
	link.put_be(body, cut)
	link.put_i64(body, i64(primary))
	link.put_be(body, cleanup)
	_ = link.reply(server, data[:])
	return false
}
