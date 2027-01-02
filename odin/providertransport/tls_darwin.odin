#+build darwin
package providertransport

// Darwin TLS through the OS Secure Transport context bound to the connected
// descriptor with our own nonblocking I/O functions. Every handshake step,
// read and write returns to a stop check within 20 ms. Server trust is
// evaluated by the OS in a private child (trust_super_darwin.odin) against
// system anchors with the original host name and with network fetches
// disabled. The owner never blocks in an evaluation. There is no trust option, no bypass and no
// custom crypto. ALPN offers http/1.1 only. No peer id is set, so no session
// is reused. Secure Transport has no early data. The negotiated version ceiling
// is the OS one.

import "core:c"
import CF "core:sys/darwin/CoreFoundation"

foreign import tlssec "system:Security.framework"
foreign import tlscf "system:CoreFoundation.framework"

@(private)
ERR_WOULD_BLOCK :: i32(-9803)
@(private)
ERR_CLOSED_GRACEFUL :: i32(-9805)
@(private)
ERR_CLOSED_ABORT :: i32(-9806)
@(private)
ERR_SERVER_AUTH :: i32(-9841)

@(private)
SSL_CLIENT_SIDE :: 1
@(private)
SSL_STREAM_TYPE :: 0
@(private)
TLS_PROTOCOL_12 :: 8
@(private)
SESSION_BREAK_ON_SERVER_AUTH :: 0
@(private)
CF_UTF8 :: u32(0x08000100)
// The largest TLS plaintext record, 2^14 bytes (RFC 5246 6.2.1, RFC 8446 5.1).
// One write call hands Secure Transport at most this much, which bounds the
// ciphertext it buffers.
@(private)
TLS_WRITE_CHUNK :: 16 * 1024

@(private)
Ssl_Read_Fn :: #type proc "c" (conn: rawptr, data: rawptr, len: ^uint) -> i32
@(private)
Ssl_Write_Fn :: #type proc "c" (conn: rawptr, data: rawptr, len: ^uint) -> i32
// The shape of SSLWrite.
@(private)
Tls_Write_Fn :: #type proc "c" (ctx: rawptr, data: rawptr, len: uint, processed: ^uint) -> i32

@(default_calling_convention = "c")
foreign tlssec {
	@(private)
	SSLCreateContext :: proc(alloc: rawptr, side: c.int, kind: c.int) -> rawptr ---
	@(private)
	SSLSetIOFuncs :: proc(ctx: rawptr, rd: Ssl_Read_Fn, wr: Ssl_Write_Fn) -> i32 ---
	@(private)
	SSLSetConnection :: proc(ctx: rawptr, conn: rawptr) -> i32 ---
	@(private)
	SSLSetPeerDomainName :: proc(ctx: rawptr, name: cstring, len: uint) -> i32 ---
	@(private)
	SSLSetProtocolVersionMin :: proc(ctx: rawptr, version: c.int) -> i32 ---
	@(private)
	SSLSetSessionOption :: proc(ctx: rawptr, option: c.int, value: u8) -> i32 ---
	@(private)
	SSLSetALPNProtocols :: proc(ctx: rawptr, protocols: rawptr) -> i32 ---
	@(private)
	SSLCopyALPNProtocols :: proc(ctx: rawptr, protocols: ^rawptr) -> i32 ---
	@(private)
	SSLHandshake :: proc(ctx: rawptr) -> i32 ---
	@(private)
	SSLRead :: proc(ctx: rawptr, data: rawptr, len: uint, processed: ^uint) -> i32 ---
	@(private)
	SSLWrite :: proc(ctx: rawptr, data: rawptr, len: uint, processed: ^uint) -> i32 ---
	@(private)
	SSLClose :: proc(ctx: rawptr) -> i32 ---
	@(private)
	SecPolicyCreateSSL :: proc(server: u8, hostname: rawptr) -> rawptr ---
	@(private)
	SecTrustSetNetworkFetchAllowed :: proc(trust: rawptr, allow: u8) -> i32 ---
	@(private)
	SecTrustEvaluateWithError :: proc(trust: rawptr, err: ^rawptr) -> u8 ---
}

@(default_calling_convention = "c")
foreign tlscf {
	@(private)
	CFRelease :: proc(obj: rawptr) ---
	@(private)
	CFArrayCreate :: proc(alloc: rawptr, values: ^rawptr, n: int, callbacks: rawptr) -> rawptr ---
	@(private)
	CFArrayGetCount :: proc(arr: rawptr) -> int ---
	@(private)
	CFArrayGetValueAtIndex :: proc(arr: rawptr, i: int) -> rawptr ---
}

@(private)
Tls :: struct {
	ctx:      rawptr,
	alpn_str: rawptr, // kept alive for the whole context
	alpn_arr: rawptr,
	secure:   bool, // handshake completed
	disarmed: bool, // callbacks refuse all I/O
	want_out: bool, // last blocked direction
}

// Nonblocking read. Partial data is reported with would block as Secure
// Transport expects.
@(private)
tls_io_read :: proc "c" (conn: rawptr, data: rawptr, len: ^uint) -> i32 {
	st := (^State)(conn)
	t := &st.native.tls
	want := len^
	len^ = 0
	if t.disarmed || st.native.fd < 0 { return ERR_CLOSED_ABORT }
	n := c_recv(st.native.fd, data, want, 0)
	if n > 0 {
		len^ = uint(n)
		if uint(n) < want {
			t.want_out = false
			return ERR_WOULD_BLOCK
		}
		return 0
	}
	if n == 0 { return ERR_CLOSED_GRACEFUL }
	e := c_errno_loc()^
	if e == EAGAIN || e == EINTR {
		t.want_out = false
		return ERR_WOULD_BLOCK
	}
	return ERR_CLOSED_ABORT
}

@(private)
tls_io_write :: proc "c" (conn: rawptr, data: rawptr, len: ^uint) -> i32 {
	st := (^State)(conn)
	t := &st.native.tls
	want := len^
	len^ = 0
	if t.disarmed || st.native.fd < 0 { return ERR_CLOSED_ABORT }
	n := c_send(st.native.fd, data, want, 0)
	if n >= 0 {
		len^ = uint(n)
		if uint(n) < want {
			t.want_out = true
			return ERR_WOULD_BLOCK
		}
		return 0
	}
	e := c_errno_loc()^
	if e == EAGAIN || e == EINTR {
		t.want_out = true
		return ERR_WOULD_BLOCK
	}
	return ERR_CLOSED_ABORT
}

@(private)
tls_wait :: proc(st: ^State) -> Op {
	return fd_wait(st, POLLOUT if st.native.tls.want_out else POLLIN)
}

// Certificate and name failures are validation. Everything else is protocol.
@(private)
tls_class :: proc(rc: i32) -> Tls_Result {
	switch rc {
	case -9807, -9808, -9812, -9813, -9814, -9815, -9825, -9826, -9827, -9828, -9829, -9831, -9843:
		return .Validation
	}
	return .Protocol
}

@(private)
trust_probe :: proc(ctx: rawptr) -> Op {
	return check((^State)(ctx))
}

// Copies the leaf-first peer chain from Secure Transport without evaluating
// it. The caller owns the returned request buffer.
@(private)
tls_peer_request :: proc(st: ^State, id: Trust_Id) -> (req: []u8, op: Op) {
	arr: rawptr
	if SSLCopyPeerCertificates(st.native.tls.ctx, &arr) != 0 || arr == nil { return nil, .Failed }
	defer CFRelease(arr)
	count := CFArrayGetCount(arr)
	if count <= 0 || count > TRUST_MAX_CERTS { return nil, .Failed }

	datas: [TRUST_MAX_CERTS]rawptr
	certs: [TRUST_MAX_CERTS][]u8
	got := 0
	defer for i in 0 ..< got { CFRelease(datas[i]) }
	for i in 0 ..< count {
		cert := CFArrayGetValueAtIndex(arr, i)
		if cert == nil { return nil, .Failed }
		d := SecCertificateCopyData(cert)
		if d == nil { return nil, .Failed }
		datas[got] = d
		got += 1
		n := CFDataGetLength(d)
		p := CFDataGetBytePtr(d)
		if n <= 0 || p == nil { return nil, .Failed }
		certs[i] = ([^]u8)(p)[:n]
	}
	buf, ok, alloc_failed := trust_request_make(id, certs[:count], st.allocator)
	if alloc_failed { return nil, .Alloc }
	if !ok { return nil, .Failed }
	return buf, .Ok
}

// One trust decision per handshake. The chain goes to the prepared private
// child, which evaluates it with the OS server policy for the exact host name
// of this destination, system anchors and no network fetch. The owner only
// polls in short slices. Success needs a matching reply, a clean exit and a
// fresh stop check, so a late answer cannot be used.
@(private)
tls_trust :: proc(st: ^State) -> (ok: bool, op: Op) {
	// The generation was checked and assigned at reservation and is bound to
	// this handle. No reservation means no authority.
	generation := st.native.reservation.gen
	if generation == 0 || !st.native.reservation.transferred { return false, .Failed }
	id := Trust_Id{generation = generation, dest = st.dest, attempt = 1}
	req, rop := tls_peer_request(st, id)
	if rop != .Ok { return false, rop }
	defer trust_request_free(req, st.allocator)
	stop := Trust_Stop{ctx = st, probe = trust_probe, end_ns = effective_end(st)}
	verdict, eop := trust_exchange(st.native.slot, &st.native.trust, id, req, stop)
	if !st.native.trust.cleanup_ok { st.facts.cleanup_failed = true }
	if eop != .Ok { return false, eop }
	// A failed cleanup bound denies success.
	if !st.native.trust.cleanup_ok { return false, .Failed }
	// The decision is consumed only after a final stop check.
	if stop_op := check(st); stop_op != .Ok { return false, stop_op }
	switch verdict {
	case .Trusted: return true, .Ok
	case .Denied:  return false, .Ok
	case .Failed:
	}
	return false, .Failed
}

// The negotiated protocol must be http/1.1 or absent.
@(private)
tls_alpn_ok :: proc(st: ^State) -> bool {
	t := &st.native.tls
	list: rawptr
	if SSLCopyALPNProtocols(t.ctx, &list) != 0 || list == nil { return true }
	defer CFRelease(list)
	count := CFArrayGetCount(list)
	if count == 0 { return true }
	if count != 1 { return false }
	buf: [16]u8
	item := CFArrayGetValueAtIndex(list, 0)
	if item == nil { return false }
	if !bool(CF.StringGetCString(auto_cast item, cstring(raw_data(buf[:])), CF.Index(len(buf)), CF.StringEncoding(CF_UTF8))) { return false }
	want := "http/1.1"
	for i in 0 ..< len(want) {
		if buf[i] != want[i] { return false }
	}
	return buf[len(want)] == 0
}

// Handshake after peer verification. Op is Ok when a verdict was reached. On
// a stop or a native failure Op reports why and the verdict is meaningless.
@(private)
native_tls :: proc(st: ^State, host: string) -> (res: Tls_Result, op: Op) {
	t := &st.native.tls
	if st.sess.stage != .Peer_Verified || st.native.fd < 0 || t.ctx != nil { return .Protocol, .Failed }
	if len(host) == 0 || len(host) > 100 { return .Protocol, .Failed }

	t.ctx = SSLCreateContext(nil, SSL_CLIENT_SIDE, SSL_STREAM_TYPE)
	if t.ctx == nil { return .Protocol, .Alloc }
	if SSLSetIOFuncs(t.ctx, tls_io_read, tls_io_write) != 0 { return .Protocol, .Failed }
	if SSLSetConnection(t.ctx, st) != 0 { return .Protocol, .Failed }
	if SSLSetPeerDomainName(t.ctx, cstring(raw_data(host)), uint(len(host))) != 0 { return .Protocol, .Failed }
	if SSLSetProtocolVersionMin(t.ctx, TLS_PROTOCOL_12) != 0 { return .Protocol, .Failed }
	if SSLSetSessionOption(t.ctx, SESSION_BREAK_ON_SERVER_AUTH, 1) != 0 { return .Protocol, .Failed }

	t.alpn_str = rawptr(CF.StringCreateWithCString(nil, "http/1.1", CF.StringEncoding(CF_UTF8)))
	if t.alpn_str == nil { return .Protocol, .Alloc }
	items := [1]rawptr{t.alpn_str}
	t.alpn_arr = CFArrayCreate(nil, &items[0], 1, nil)
	if t.alpn_arr == nil { return .Protocol, .Alloc }
	if SSLSetALPNProtocols(t.ctx, t.alpn_arr) != 0 { return .Protocol, .Failed }

	trusted := false
	for {
		if op = check(st); op != .Ok { return .Protocol, op }
		rc := SSLHandshake(t.ctx)
		if op = check(st); op != .Ok { return .Protocol, op }
		switch rc {
		case 0:
			if !trusted { return .Protocol, .Failed } // the server auth step must have run
			if !tls_alpn_ok(st) { return .Protocol, .Ok }
			t.secure = true
			return .Ok, .Ok
		case ERR_WOULD_BLOCK:
			if op = tls_wait(st); op != .Ok { return .Protocol, op }
		case ERR_SERVER_AUTH:
			if trusted { return .Protocol, .Ok }
			valid, top := tls_trust(st)
			if top != .Ok { return .Protocol, top }
			if !valid { return .Validation, .Ok }
			trusted = true
		case:
			return tls_class(rc), .Ok
		}
	}
}

// Reads decrypted bytes. A stop seen after the native read delivers nothing.
// Otherwise delivered bytes win and an error is reported by the next call. A
// close notify is a clean end. Anything else that ends the stream is an error,
// never EOF.
@(private)
native_read :: proc(st: ^State, buf: []u8) -> (n: int, op: Op) {
	t := &st.native.tls
	for {
		if op = check(st); op != .Ok { return 0, op }
		processed: uint
		rc := SSLRead(t.ctx, raw_data(buf), uint(len(buf)), &processed)
		if op = check(st); op != .Ok { return 0, op }
		if processed > 0 { return int(processed), .Ok }
		switch rc {
		case ERR_WOULD_BLOCK:
			if op = tls_wait(st); op != .Ok { return 0, op }
		case ERR_CLOSED_GRACEFUL:
			return 0, .Eof
		case:
			return 0, .Failed
		}
	}
}

// Writes at most one chunk. SSLWrite can accept plaintext and still report
// would block while its ciphertext is queued. Accepted plaintext is never
// supplied again. Empty writes flush the queue until it drains, and only then
// is the accepted count reported. Every attempt, including a flush after a
// wait, passes the stop check and the session write guard first.
@(private)
tls_write_loop :: proc(st: ^State, buf: []u8, write_fn: Tls_Write_Fn) -> (n: int, op: Op) {
	if len(buf) == 0 || write_fn == nil { return 0, .Failed }
	t := &st.native.tls
	want := uint(min(len(buf), TLS_WRITE_CHUNK))
	accepted: uint = 0
	for {
		if op = check(st); op != .Ok { return 0, op }
		if op = write_guard(st); op != .Ok { return 0, op }
		processed: uint
		t.want_out = true
		rc: i32
		if accepted == 0 {
			rc = write_fn(t.ctx, raw_data(buf), want, &processed)
			if processed > want { return 0, .Failed }
			accepted = processed
		} else {
			rc = write_fn(t.ctx, nil, 0, &processed)
			if processed != 0 { return 0, .Failed }
		}
		if rc == 0 {
			if accepted == 0 { return 0, .Failed }
			return int(accepted), .Ok
		}
		if rc != ERR_WOULD_BLOCK {
			// An active stop wins over a concurrent I/O error.
			if op = check(st); op != .Ok { return 0, op }
			return 0, .Failed
		}
		if op = tls_wait(st); op != .Ok { return 0, op }
	}
}

// Sends application bytes.
@(private)
native_write :: proc(st: ^State, buf: []u8) -> (n: int, op: Op) {
	return tls_write_loop(st, buf, SSLWrite)
}

// Idempotent release of the context. One nonblocking close notify attempt is
// made after a completed handshake. It never waits for the peer.
@(private)
tls_teardown :: proc(st: ^State) {
	t := &st.native.tls
	if t.ctx != nil {
		if t.secure && !t.disarmed && st.native.fd >= 0 { _ = SSLClose(t.ctx) }
	}
	t.disarmed = true
	t.secure = false
	if t.ctx != nil {
		CFRelease(t.ctx)
		t.ctx = nil
	}
	if t.alpn_arr != nil {
		CFRelease(t.alpn_arr)
		t.alpn_arr = nil
	}
	if t.alpn_str != nil {
		CFRelease(t.alpn_str)
		t.alpn_str = nil
	}
}
