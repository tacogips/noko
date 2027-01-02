package connector_transport

// One address the user typed, for example a trace collector inside their
// network. A client opened with Options.endpoint reaches that authority and
// nothing else: private addresses and any port are allowed, plain http only as
// the parser allows it (a loopback literal), and a credential is refused. The
// zero Endpoint reaches nothing.

import http "../../../vendor/odin-http-client/odin/http"

// One authority the user typed. A client opened with it reaches that authority and nothing else.
Endpoint :: struct {
	authority: Authority,
}

// No IO. Host_Refused is plain http to another machine.
endpoint_of :: proc(url: string) -> (Endpoint, Code) {
	target, err := http.parse_uri(url, true)
	if err == .Policy_Denied {return {}, .Host_Refused}
	if err != .None {return {}, .Invalid_Request}
	authority, ok := authority_of(target.tls, target.host, target.port)
	if !ok {return {}, .Invalid_Request}
	return {authority = authority}, .None
}

// The address of a literal host. t.kind is Ip4 or Ip6.
@(private)
literal_address :: proc "contextless" (t: ^http.Target) -> Address {
	if t.kind == .Ip4 {return ipv4(t.ip4[0], t.ip4[1], t.ip4[2], t.ip4[3])}
	a := Address{v6 = true}
	for group, i in t.ip6 {
		a.b[2 * i] = u8(group >> 8)
		a.b[2 * i + 1] = u8(group & 0xff)
	}
	return a
}
