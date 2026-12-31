#+build darwin
package s3serve

import "core:c"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"
import storage "../../storage"
import cli ".."
import sigv4 "../../../vendor/soko/odin/sigv4"

EXCHANGE_TIME :: 10 * time.Second
POLL_MS :: 50

foreign import system "system:System"
foreign system {
	@(link_name = "flock")
	flock :: proc "c" (fd: c.int, operation: c.int) -> c.int ---
}

// Directory, grant and signing input are inherited from the launcher.
Descriptors :: struct {dir, grant, signing: posix.FD}

Mount :: struct {
	dir: posix.FD,
	caller: cli.Channel,
	listener: posix.FD,
	path: cli.Path,
	frame: []u8,
	grant: storage.Grant_Frame,
	deadline: cli.Deadline,
	begin_ns, last_ns: i64,
	revoked: storage.Status,
	creds: sigv4.Credentials,
	key_frame: [SIGNING_LEN+1]u8,
	seen: Signatures,
	sign_scratch: []u8,
}

// Close errors are terminal. A close is never retried on an uncertain FD.
close_checked :: proc(fd: ^posix.FD) -> bool {
	old := fd^
	fd^ = -1
	return old < 0 || posix.close(old) == .OK
}

protect_fd :: proc(fd: posix.FD) -> bool {
	return posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) >= 0
}

input_fd :: proc(fd: posix.FD) -> bool {
	mode := posix.fcntl(fd, .GETFL)
	return mode >= 0 && mode & 3 != 1 && cli.set_nonblock(fd)
}

// Opens the lock on its own file description. Passing another duplicate of
// the launcher's fd therefore cannot acquire the same lock a second time.
lock_directory :: proc(fd: posix.FD) -> posix.FD {
	own := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if own < 0 {return -1}
	if flock(c.int(own), 2 | 4) != 0 { // LOCK_EX | LOCK_NB
		_ = close_checked(&own)
		return -1
	}
	return own
}

mount_live :: proc(m: ^Mount) -> storage.Status {
	if m.revoked != .Ok {
		return m.revoked
	}
	now := time.to_unix_nanoseconds(time.now())
	if now < m.last_ns {
		m.revoked = .Cancelled
	} else if u64(now) >= m.grant.deadline_ns {
		m.revoked = .Timeout
	} else {
		m.last_ns = now
		m.revoked = cli.authority_lost(m.deadline, m.caller)
	}
	if m.revoked != .Ok && !close_checked(&m.listener) {
		m.revoked = .Cleanup_Failed
	}
	return m.revoked
}

lifetime_check :: proc(user: rawptr) -> storage.Status {
	return mount_live(cast(^Mount)user)
}

// Wait at most one poll slice before rechecking revocation and the wall clock.
ready :: proc(m: ^Mount, fd: posix.FD, events: c.short, dl: cli.Deadline) -> bool {
	for mount_live(m) == .Ok {
		left := min(cli.left_ms(dl), cli.left_ms(m.deadline))
		if left == 0 {return false}
		fds := [?]cli.Pollfd{{fd = c.int(fd), events = events}}
		n := cli.poll_fds(fds[:], min(left, POLL_MS))
		if n > 0 {return mount_live(m) == .Ok}
		if n < 0 && posix.errno() != .EINTR {return false}
	}
	return false
}

// S must be a pipe and reach EOF just after the frame. A single deadline
// covers both grant and credential handshakes.
read_credentials :: proc(m: ^Mount, fd: posix.FD, dl: cli.Deadline) -> bool {
	buf := m.key_frame[:]
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK ||
	   u32(transmute(posix._mode_t)st.st_mode) & cli.S_IFMT != cli.S_IFIFO || !input_fd(fd) {
		return false
	}
	got := 0
	for ready(m, fd, cli.POLLIN, dl) {
		n, eof, failed := cli.read_some(fd, buf[got:])
		got += n
		if failed || got > SIGNING_LEN {return false}
		if eof {
			creds, ok := credentials(buf[:got])
			m.creds = creds
			return ok
		}
	}
	return false
}

start_listener :: proc(m: ^Mount) -> int {
	sock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0}, 4)
	if err != nil {return 0}
	m.listener = posix.FD(sock)
	ep, e := net.bound_endpoint(sock)
	ip, is4 := ep.address.(net.IP4_Address)
	if e != nil || !is4 || ip != net.IP4_Loopback || ep.port < 1 || ep.port > 65535 ||
	   !protect_fd(m.listener) || !cli.set_nonblock(m.listener) {
		return 0
	}
	return ep.port
}

// Only the fixed loopback URL is announced. All inherited mount descriptors
// are consumed, even when the launch fails.
serve :: proc(d: Descriptors, streams: cli.Streams) -> int {
	m := Mount{dir = d.dir, caller = {fd = d.grant}, listener = -1}
	defer wipe(m.key_frame[:])
	defer wipe(transmute([]u8)m.seen.used[:])
	signing := d.signing
	lock := posix.FD(-1)
	code := mount(&m, &signing, &lock, streams)
	for fd in ([?]^posix.FD{&m.listener, &signing, &m.caller.fd, &m.dir, &lock}) {
		if !close_checked(fd) {code = 1}
	}
	if code != 0 {
		_ = cli.write_text(streams.err_fd, "storage s3 serve: unavailable; inspect the store before reopening\n")
	}
	return code
}

mount :: proc(m: ^Mount, signing, lock: ^posix.FD, streams: cli.Streams) -> int {
	if !protect_fd(m.dir) || !protect_fd(m.caller.fd) || !protect_fd(signing^) ||
	   !cli.channel_ok(m.caller.fd) || !input_fd(m.caller.fd) || !cli.signals_install() {
		return 1
	}
	defer cli.signals_restore()
	handshake := cli.deadline_after(cli.HANDSHAKE)
	frame, st := cli.read_grant_frame(m.caller.fd, handshake)
	if st != .Ok {return 1}
	defer delete(frame)
	m.frame = frame
	gf, err := storage.decode_grant(frame)
	now := time.to_unix_nanoseconds(time.now())
	if err != .None || now <= 0 || gf.deadline_ns > u64(max(i64)) ||
	   gf.deadline_ns <= u64(now) || !sigv4.valid_bucket(gf.grant.bucket) ||
	   !storage.valid_name(gf.grant.prefix, true) || !cli.dir_matches(m.dir, gf) {
		return 1
	}
	left := time.Duration(i64(gf.deadline_ns)-now)
	if left > cli.GRANT_LIFETIME_MAX {return 1}
	m.grant, m.deadline, m.begin_ns, m.last_ns = gf, cli.deadline_after(left), now, now
	lock^ = lock_directory(m.dir)
	if lock^ < 0 || !cli.dir_matches(lock^, gf) ||
	   !cli.sibling_path(&m.path) || !cli.sibling_checked(cli.path_cstring(&m.path)) {
		return 1
	}
	if !read_credentials(m, signing^, handshake) || !close_checked(signing) {
		return 1
	}
	scratch, aerr := make([]u8, SIGNING_SCRATCH_MAX)
	if aerr != nil {return 1}
	defer delete(scratch)
	m.sign_scratch = scratch
	if mount_live(m) != .Ok {return 1}
	port := start_listener(m)
	if port == 0 || mount_live(m) != .Ok {return 1}
	label: [48]u8
	w := Writer{buf = label[:]}
	put(&w, "http://127.0.0.1:")
	put_num(&w, u64(port))
	host := string(label[len("http://"):w.used])
	put(&w, "\n")
	announce := cli.Delivery_Ops{
		ctx = m,
		stopped = proc(ctx: rawptr) -> bool {return lifetime_check(ctx) != .Ok},
	}
	if cli.deliver(posix.FD(streams.out_fd), label[:w.used], m.deadline, true, announce) != .Ok {
		return 1
	}

	for attempt in 1 ..= CONNECTION_MAX {
		client, ok := accept(m)
		if !ok {return 0 if m.revoked != .Ok && m.revoked != .Cleanup_Failed else 1}
		remaining := m.deadline.budget - time.tick_since(m.deadline.start)
		deadline := cli.deadline_after(min(EXCHANGE_TIME, remaining))
		status := storage.Status.Ok
		if !protect_fd(client) || !cli.set_nonblock(client) {
			status = .Unavailable
		} else {
			status = exchange(m, client, host, u64(attempt), deadline)
		}
		if !close_checked(&client) || status == .Cleanup_Failed || status == .Unknown_Mutation ||
		   status == .Unavailable ||
		   m.revoked == .Cleanup_Failed {
			return 1
		}
		if m.revoked != .Ok {return 0}
	}
	return 0
}

accept :: proc(m: ^Mount) -> (posix.FD, bool) {
	for _ in 0 ..< 8 {
		if !ready(m, m.listener, cli.POLLIN, m.deadline) {break}
		sock, addr, err := net.accept_tcp(net.TCP_Socket(m.listener))
		if err != nil {continue}
		ip, is4 := addr.address.(net.IP4_Address)
		if is4 && ip == net.IP4_Loopback {return posix.FD(sock), true}
		// The bound IPv4 loopback endpoint cannot admit non-loopback peers.
		_ = posix.close(posix.FD(sock))
		break
	}
	return -1, false
}

read :: proc(m: ^Mount, client: posix.FD, buf: []u8, dl: cli.Deadline) -> (int, bool) {
	for ready(m, client, cli.POLLIN, dl) {
		n, eof, failed := cli.read_some(client, buf)
		if failed || eof {return 0, false}
		if n != 0 {return n, true}
	}
	return 0, false
}

exchange :: proc(m: ^Mount, client: posix.FD, host: string, attempt: u64, dl: cli.Deadline) -> storage.Status {
	raw: [HEADER_MAX]u8
	defer wipe(raw[:])
	x := Response{mount = m, client = client, deadline = dl}
	filled, end := 0, 0
	for filled < len(raw) {
		n, ok := read(m, client, raw[filled:], dl)
		if !ok {
			return refuse(&x, 400)
		}
		from := max(0, filled-3)
		filled += n
		at := strings.index(string(raw[from:filled]), "\r\n\r\n")
		if at >= 0 {
			end = from + at + 4
			break
		}
	}
	if end == 0 {return refuse(&x, 400)}
	head, status := parse_head(string(raw[:end]), host)
	if status != 0 {return refuse(&x, status)}
	if mount_live(m) != .Ok {return m.revoked}
	sec, signed := signing_head(head, m.last_ns, m.begin_ns, i64(m.grant.deadline_ns))
	if !signed {return refuse(&x, 403)}

	query: Query_Scratch
	rf, rejected := request_for(head, m.grant, &query)
	if rejected != 0 {return refuse(&x, rejected)}
	length := rf.req.length
	if filled-end > length {return refuse(&x, 400)}
	body, err := make([]u8, length)
	if err != nil {return refuse(&x, 503)}
	defer delete(body)
	n := copy(body, raw[end:filled])
	for n < length {
		got, ok := read(m, client, body[n:], dl)
		if !ok {return refuse(&x, 400)}
		n += got
	}
	// Any bytes queued after the declared body are surplus, even when the
	// header and the whole body arrived in separate TCP reads.
	if st := request_live(&x); st != .Ok {
		return refuse(&x, http_status(st))
	}
	if _, still_fresh := signing_head(head, m.last_ns, m.begin_ns, i64(m.grant.deadline_ns)); !still_fresh {
		return refuse(&x, 403)
	}
	if rejected = authenticate(head, body, m.creds, sec, m.sign_scratch, &m.seen); rejected != 0 {
		return refuse(&x, rejected)
	}
	if mount_live(m) != .Ok {return m.revoked}
	// Only inspect the admitted path's metadata here. The worker owns the
	// full tree scan, all object effects and their publication.
	if ps := path_status(m, rf.req); ps != .Ok {
		_ = refuse(&x, http_status(ps))
		return ps
	}

	rf.attempt, rf.payload = attempt, body
	x.request = rf
	f := cli.execute(&m.path, m.dir, m.frame, m.grant, rf, dl, m.caller,
		cli.Reply_Sink{user = &x, write = send_reply},
		cli.Lifetime{user = &x, check = exchange_live})
	if f.status != .Ok && !x.attempted_send {
		_ = refuse(&x, http_status(f.status))
	}
	return f.status
}
