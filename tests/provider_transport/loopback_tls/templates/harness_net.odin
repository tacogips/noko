#+build darwin
package providertransport

// TEST-ONLY. Staged by tests/provider_transport/loopback_tls/check.py into a
// disposable copy of this package under .raven, never into odin/providertransport.
// It holds the case configuration, the telemetry records and the two seams
// of adapter-design.md that touch the descriptor: harness_map_connect (S3) and
// the replacement native_peer (S5). Everything else of the dial is production.

import "core:c"

HARNESS_LOOPBACK :: [4]u8{127, 0, 0, 1}

@(private)
HARNESS_SO_SNDBUF :: 0x1001 // Darwin <sys/socket.h> SO_SNDBUF

Harness_Peer_Mode :: enum u8 {
	Normal, // the logical tuple is the pin (the verified inverse of the S3 map)
	Wrong_Address, // physical check passes, logical address differs from the pin
	Wrong_Port, // physical check passes, logical port differs from the pin
	Decoy, // S3 connects to the decoy listener, so the physical check fails
}

// Set once by the host before pt.open. Constants only, never learned from a run.
Harness_Cfg :: struct {
	configured:   bool,
	listen_port:  u16, // this case's fixture listener
	decoy_port:   u16, // driver owned decoy listener
	expect_pin:   Addr, // the independent constant S3 compares the dialed pin with
	peer_mode:    Harness_Peer_Mode,
	logical_addr: Addr, // returned by the peer wrapper in the two logical modes
	logical_port: u16,
	sndbuf_bytes: c.int, // client send buffer of a blocked transfer, zero keeps the default
}

// Bounded record the host prints. Observers never choose a result.
Harness_Tel :: struct {
	map_calls:         int,
	map_refused:       bool, // pin differs from the case constant, or unconfigured
	map_pin:           Addr,
	map_target_port:   u16, // the loopback port the connect was mapped to
	peer_calls:        int,
	physical_ok:       bool, // getpeername answered
	physical_addr:     Addr,
	physical_port:     u16,
	physical_mismatch: bool, // not 127.0.0.1 or not this case's listener port
	returned_ok:       bool,
	returned_addr:     Addr,
	returned_port:     u16,
	resolve_calls:     int,
	events_total:      int,
	events_consumed:   int,
	resolve_refused:   bool, // missing event, family or query difference
	query_mismatch:    bool,
	records_delivered: int,
	sndbuf_bytes:      c.int, // send buffer S3 applied, zero when it applied none
}

harness_cfg: Harness_Cfg
harness_tel: Harness_Tel

harness_configure :: proc(cfg: Harness_Cfg) -> bool {
	if harness_cfg.configured || cfg.listen_port == 0 || cfg.sndbuf_bytes < 0 { return false }
	harness_cfg = cfg
	harness_cfg.configured = true
	return true
}

harness_telemetry :: proc() -> Harness_Tel {
	return harness_tel
}

// S3. Replaces sockaddr_of(pin, PUBLIC_PORT) in native_connect. The dialed pin
// must equal the case constant in family and all 16 address bytes (and the
// port is the production constant). Only then is a literal loopback target
// returned, so a wrong selection is caught before any connect call exists.
@(private)
harness_map_connect :: proc(st: ^State, pin: Addr) -> (ss: Sockaddr_Storage, n: c.uint, op: Op) {
	t := &harness_tel
	t.map_calls += 1
	t.map_pin = pin
	if !harness_cfg.configured || t.map_calls != 1 {
		t.map_refused = true
		return {}, 0, .Failed
	}
	if pin.family != harness_cfg.expect_pin.family || pin.b != harness_cfg.expect_pin.b {
		t.map_refused = true
		return {}, 0, .Failed
	}
	port := harness_cfg.listen_port
	if harness_cfg.peer_mode == .Decoy { port = harness_cfg.decoy_port }
	if port == 0 {
		t.map_refused = true
		return {}, 0, .Failed
	}
	// Set before connect, so the size is fixed and auto-tuning is off.
	if harness_cfg.sndbuf_bytes > 0 {
		sz := harness_cfg.sndbuf_bytes
		if st == nil || st.native.fd < 0 || c_setsockopt(st.native.fd, SOL_SOCKET, HARNESS_SO_SNDBUF, &sz, size_of(sz)) != 0 {
			t.map_refused = true
			return {}, 0, .Failed
		}
		t.sndbuf_bytes = sz
	}
	t.map_target_port = port
	target := Addr{family = .V4}
	lo := HARNESS_LOOPBACK
	for i in 0 ..< 4 {
		target.b[i] = lo[i]
	}
	ss, n = sockaddr_of(target, port)
	return ss, n, .Ok
}

// S5. The physical connection is always read with the production reader
// (renamed native_peer_physical by S4) and must be literal loopback at this
// case's listener port, else no tuple is produced. Only after that check does it
// return the logical tuple of the case: the pin in the normal modes or the
// predeclared tuple of the two logical denial modes.
@(private)
native_peer :: proc(st: ^State) -> (a: Addr, port: u16, ok: bool) {
	t := &harness_tel
	t.peer_calls += 1
	pa, pp, pok := native_peer_physical(st)
	t.physical_ok = pok
	t.physical_addr = pa
	t.physical_port = pp
	lo := HARNESS_LOOPBACK
	good := pok && pa.family == .V4 && pp == harness_cfg.listen_port
	if good {
		for i in 0 ..< 4 {
			if pa.b[i] != lo[i] { good = false }
		}
		for i in 4 ..< 16 {
			if pa.b[i] != 0 { good = false }
		}
	}
	if !good || !harness_cfg.configured {
		t.physical_mismatch = true
		return {}, 0, false
	}
	switch harness_cfg.peer_mode {
	case .Wrong_Address, .Wrong_Port:
		t.returned_ok, t.returned_addr, t.returned_port = true, harness_cfg.logical_addr, harness_cfg.logical_port
		return harness_cfg.logical_addr, harness_cfg.logical_port, true
	case .Normal, .Decoy:
	}
	if !st.sess.pin_set || st.sess.pin.family != harness_cfg.expect_pin.family || st.sess.pin.b != harness_cfg.expect_pin.b {
		return {}, 0, false
	}
	t.returned_ok, t.returned_addr, t.returned_port = true, st.sess.pin, PUBLIC_PORT
	return st.sess.pin, PUBLIC_PORT, true
}
