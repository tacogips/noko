package serviceclient

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import lv "../launchvalues"

Submit_Budget :: struct {
	deadline: time.Tick,
	stop: proc() -> bool,
}

Submit_Request :: struct {
	name, endpoint: string,
	saved: Request,
	options: lv.Options,
	json_output: bool,
}

Submit_Report :: struct {
	result: Submit_Result,
	sent: bool,
}

@(private)
Launch_Grant :: struct {
	pin: Pin,
	port: u16,
	run: u64,
	token: string, // borrows the caller's private stdin buffer
}

@(private)
submit_live :: proc(b: Submit_Budget) -> bool {
	return (b.stop == nil || !b.stop()) && time.tick_diff(time.tick_now(), b.deadline) > 0
}

// Return exactly three LF-terminated ASCII lines from a private, bounded
// nonblocking stream. The caller owns and wipes the buffer.
@(private)
submit_frame :: proc(buf: []u8, b: Submit_Budget) -> (int, Error) {
	if posix.isatty(0) {return 0, .Usage}
	flags := nonblocking(0)
	if flags < 0 {return 0, .Unavailable}
	used := 0
	err := Error.Usage
	for used < len(buf) {
		if !pause_io(0, {.IN}, b.deadline, b.stop) {
			err = .Unavailable
			break
		}
		n := posix.read(0, &buf[used], uint(len(buf)) - uint(used))
		if n < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN {continue}
			err = .Unavailable
			break
		}
		if n == 0 {
			err = .None
			break
		}
		used += int(n)
	}
	if posix.fcntl(0, .SETFL, flags) != 0 {return 0, .Unavailable}
	return used, err
}

@(private)
grant_words :: proc(line: string, fields: []string) -> bool {
	rest := line
	for i in 0..<len(fields) {
		word, has := strings.split_iterator(&rest, " ")
		if !has || word == "" {return false}
		fields[i] = word
		if i == len(fields) - 1 {return len(rest) == 0 && line[len(line)-1] != ' '}
	}
	return false
}

@(private)
decode_grant :: proc(frame, name, endpoint: string, g: ^Read_Guard) -> (Launch_Grant, Error) {
	for c in transmute([]u8)frame {
		if c != '\n' && (c < 32 || c > 126) {return {}, .Usage}
	}
	rest := frame
	first, _ := strings.split_iterator(&rest, "\n")
	second, _ := strings.split_iterator(&rest, "\n")
	token, _ := strings.split_iterator(&rest, "\n")
	if len(frame) == 0 || frame[len(frame)-1] != '\n' || len(rest) != 0 ||
	   strings.count(frame, "\n") != 3 || len(token) != 64 || !hex_text(token) {return {}, .Usage}
	parts: [7]string
	if !grant_words(first, parts[:]) || parts[0] != "execute-v1" || parts[1] != name {
		return {}, .Usage
	}
	port := port_number(parts[2], "/graphql")
	pid, pid_ok := decimal(parts[3], u64(max(i32)))
	sec, sec_ok := decimal(parts[4], max(u64))
	usec, usec_ok := decimal(parts[5], 999_999, true)
	run, run_ok := decimal(parts[6], max(u64))
	if port == 0 || !pid_ok || !sec_ok || !usec_ok || !run_ok {return {}, .Usage}
	if g == nil {
		if second != "direct" || endpoint != parts[2] {return {}, .Usage}
	} else {
		if !saved_grant_matches(second, port, &g.ticket) {return {}, .Stale}
	}
	pin := Pin{pid = i32(pid), uid = u32(posix.geteuid()), start_sec = sec, start_usec = usec}
	return {pin = pin, port = port, run = run, token = token}, .None
}

@(private)
saved_grant_matches :: proc(line: string, port: u16, t: ^Ticket) -> bool {
	parts: [7]string
	if !grant_words(line, parts[:]) || parts[0] != "saved" {return false}
	b := &t.binding
	d := &b.direct
	view, view_ok := decimal(parts[2], max(u64))
	generation, gen_ok := decimal(parts[5], max(u64))
	run, run_ok := decimal(parts[6], max(u64))
	return parts[1] == name_text(&b.name) && view_ok && view == t.revision &&
	       port_number(parts[3], "/graphql") == d.port && parts[4] == string(d.instance[:]) &&
	       gen_ok && generation == d.generation && run_ok && run == d.run &&
	       port != d.port && port != b.auth_port
}

@(private)
nonblocking :: proc(fd: posix.FD) -> i32 {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, transmute(posix.O_Flags)flags + {.NONBLOCK}) != 0 {return -1}
	return flags
}

@(private)
submit_guard :: proc(p: ^Profile, g: ^Read_Guard, b: Submit_Budget) -> Error {
	err := load_profile_until(p, g.request.profile, false, b.deadline, b.stop)
	if err != .None {return err}
	return status_current(p, g)
}

@(private)
submit_read_exchange :: proc(w: ^Wire, g: ^Read_Guard, b: Submit_Budget, kind: Exchange) -> (string, Error) {
	t := &g.ticket.binding
	port, pin, secret := t.auth_port, t.auth, string(g.credentials.human.token[:])
	if kind == .Managed {port, pin, secret = t.direct.port, t.service, string(g.credentials.delivery[:68])}
	b := b
	return exchange(w, kind, port, pin, t.direct.generation, secret, g, &b)
}

@(private)
submit_authorize :: proc(w: ^Wire, g: ^Read_Guard, b: Submit_Budget) -> Error {
	raw, err := submit_read_exchange(w, g, b, .Auth)
	if err != .None {return err}
	if !decode_auth(raw, human_user(&g.credentials.human)) {return .Denied}
	managed, reason := submit_read_exchange(w, g, b, .Managed)
	if reason != .None {return reason}
	_, reason = decode_status(managed, g.ticket.binding.direct.run)
	return reason
}

// A positive first write spends the attempt. Before each retry of a
// would-block first write, reopen and revalidate the full ticket under lock.
@(private)
submit_first_write :: proc(fd: posix.FD, data: []u8, launch: Launch_Grant,
                           g: ^Read_Guard, b: Submit_Budget) -> (int, Error) {
	for pause_io(fd, {.OUT}, b.deadline, b.stop) {
		p: Profile
		err := Error.None
		if g != nil {err = submit_guard(&p, g, b)}
		n := -1
		retry := false
		if err == .None {
			if !pin_live(launch.pin) || !submit_live(b) {
				err = .Unavailable
			} else {
				n = posix.write(fd, raw_data(data), uint(len(data)))
				retry = n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN)
			}
		}
		if g != nil {err = close_profile(&p, err)}
		if err != .None {return n, err}
		if n > 0 {return n, .None}
		if !retry {break}
	}
	return 0, .Unavailable
}

@(private)
submit_send :: proc(w: ^Wire, request: []u8, launch: Launch_Grant,
                    g: ^Read_Guard, b: Submit_Budget) -> Submit_Report {
	fd := posix.socket(.INET, .STREAM, posix.Protocol(0))
	if fd < 0 {return {result = .Failed}}
	result := Submit_Report{result = .Failed}
	if submit_live(b) && connect_peer(fd, launch.port, launch.pin, b.deadline, b.stop) {
		n, err := submit_first_write(fd, request, launch, g, b)
		result.sent = n > 0
		if err == .Stale {result.result = .Stale}
		if err == .None && write_deadline(fd, request[n:], b.deadline, b.stop) {
			raw, issue := receive_response(fd, w, b.deadline, b.stop)
			if issue == .None {result.result = submit_reply(raw, launch.run)}
		}
	}
	if posix.close(fd) != .OK {result.result = .Failed}
	return result
}

// A result fits in one nonblocking write, including to a pipe. Use no
// network wait under the profile lock. Direct timeout is a local outcome
// and gets a single immediate write even when its wait budget has elapsed.
@(private)
submit_publish :: proc(data: []u8, g: ^Read_Guard, b: Submit_Budget, timeout: bool) -> Error {
	p: Profile
	err := Error.None
	if g != nil {err = submit_guard(&p, g, b)}
	if err == .None {
		if (b.stop != nil && b.stop()) || (!timeout && !submit_live(b)) {
			err = .Unavailable
		} else {
			flags := nonblocking(1)
			if flags < 0 {
				err = .Output
			} else {
				written := -1
				for timeout || submit_live(b) {
					if b.stop != nil && b.stop() {break}
					written = posix.write(1, raw_data(data), uint(len(data)))
					if timeout || written >= 0 || posix.errno() != .EINTR {break}
				}
				restored := posix.fcntl(1, .SETFL, flags) == 0
				if written != len(data) || !restored {err = .Output}
			}
		}
	}
	if g != nil {err = close_profile(&p, err)}
	return err
}

@(private)
submit_attempt :: proc(r: Submit_Request, b: Submit_Budget, g: ^Read_Guard, run: ^u64) -> Submit_Report {
	frame: [4097]u8
	request: [512 + SUBMIT_BODY_MAX]u8
	wire: Wire
	defer {
		mem.zero_explicit(&frame, size_of(frame))
		mem.zero_explicit(&request, size_of(request))
		mem.zero_explicit(&wire, size_of(wire))
	}
	body := lv.Writer{buffer = request[512:]}
	if !encode_submit(&body, r.name, r.options) {return {result = .Usage}}
	n, err := submit_frame(frame[:], b)
	if err != .None {return {result = .Usage if err == .Usage else .Failed}}
	grant, issue := decode_grant(string(frame[:n]), r.name, r.endpoint, g)
	if issue != .None {return {result = .Stale if issue == .Stale else .Usage}}
	run^ = grant.run
	if !pin_live(grant.pin) {return {result = .Failed}}
	if g != nil && submit_authorize(&wire, g, b) != .None {return {result = .Stale}}
	header := lv.Writer{buffer = request[:512]}
	if !submit_header(&header, grant.port, body.used, grant.token) {return {result = .Usage}}
	copy(request[header.used:], request[512:512 + body.used])
	report := submit_send(&wire, request[:header.used + body.used], grant, g, b)
	if g != nil && (report.result == .Done || report.result == .Cancelled) &&
	   submit_authorize(&wire, g, b) != .None {report.result = .Stale}
	return report
}

// Accepts a parsed Status selector only for the saved form. The separate
// launch grant is consumed on this call. The caller installs SIGPIPE
// protection and retains its options documents through encoding.
submit :: proc(r: Submit_Request, b: Submit_Budget) -> Submit_Report {
	guard: Read_Guard
	g: ^Read_Guard
	credentials: Credentials
	defer mem.zero_explicit(&credentials, size_of(credentials))
	report := Submit_Report{result = .Failed}
	execute := true
	if r.endpoint != "" {
		if port_number(r.endpoint, "/graphql") == 0 || r.saved != {} {return {result = .Usage}}
	} else {
		if r.saved.verb != .Status || r.saved.selector == .Direct || !valid_path(r.saved.profile) {
			return {result = .Usage}
		}
		p: Profile
		err := load_profile_until(&p, r.saved.profile, false, b.deadline, b.stop)
		guard = {request = r.saved, credentials = &credentials}
		if err == .None {guard.ticket, err = read_initial(&p, r.saved, &credentials)}
		err = close_profile(&p, err)
		g = &guard
		execute = err == .None
	}
	run: u64
	if execute && submit_live(b) {report = submit_attempt(r, b, g, &run)}
	if b.stop != nil && b.stop() {
		report.result = .Interrupted
	} else if !submit_live(b) {
		report.result = .Timed_Out
		if g != nil {return report}
	}
	if report.result == .Done || report.result == .Cancelled || report.result == .Timed_Out {
		line: [128]u8
		data := submit_output(line[:], run, report.result, r.json_output)
		err := submit_publish(data, g, b, report.result == .Timed_Out)
		if b.stop != nil && b.stop() {
			report.result = .Interrupted
		} else if err != .None {
			report.result = .Output if err == .Output else .Stale
		}
	}
	return report
}
