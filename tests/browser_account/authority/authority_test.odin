#+test

package authority

import "core:testing"
import lw "noko:localweb"

Authority_Probe :: struct {
	id:       string,
	port:     u16,
	headers:  []lw.Header,
	expected: lw.Account_Authority_Fields,
}

Header_Bytes :: struct {
	name, value: [32]u8,
}

authority_difference :: proc(actual, expected: lw.Account_Authority_Fields) -> string {
	if actual.host != expected.host {return "host"}
	if actual.origin != expected.origin {return "origin"}
	return ""
}

input_difference :: proc(headers, literals: []lw.Header, bytes: []Header_Bytes) -> string {
	for literal, i in literals {
		name := string(bytes[i].name[:len(literal.name)])
		value := string(bytes[i].value[:len(literal.value)])
		if name != literal.name || headers[i].name != literal.name ||
		   raw_data(headers[i].name) != raw_data(name) {return "input.name"}
		if value != literal.value || headers[i].value != literal.value ||
		   raw_data(headers[i].value) != raw_data(value) {return "input.value"}
	}
	return ""
}

observe_authority_probe :: proc(probe: Authority_Probe) -> string {
	storage: [4]Header_Bytes
	entries: [4]lw.Header
	headers: []lw.Header
	if probe.headers != nil {
		headers = entries[:len(probe.headers)]
	}
	for literal, i in probe.headers {
		name := storage[i].name[:len(literal.name)]
		value := storage[i].value[:len(literal.value)]
		copy(name, literal.name)
		copy(value, literal.value)
		headers[i] = {string(name), string(value)}
	}

	before := input_difference(headers, probe.headers, storage[:])
	actual := lw.account_authority_fields(headers, probe.port)
	observed := authority_difference(actual, probe.expected)
	after := input_difference(headers, probe.headers, storage[:])
	for &entry, i in headers {
		for &byte in storage[i].name {byte = '!'}
		for &byte in storage[i].value {byte = '!'}
		entry = {}
	}
	saved := authority_difference(actual, probe.expected)

	if before != "" {return before}
	if observed != "" {return observed}
	if after != "" {return after}
	return saved
}

@(test)
account_authority_observations :: proc(t: ^testing.T) {
	P :: 17879
	host := lw.Header{"Host", "localhost:17879"}
	numeric_host := lw.Header{"Host", "127.0.0.1:17879"}
	origin := lw.Header{"Origin", "http://localhost:17879"}
	numeric_origin := lw.Header{"Origin", "http://127.0.0.1:17879"}
	empty_host := lw.Header{"Host", ""}
	empty_origin := lw.Header{"Origin", ""}
	host_min := lw.Header{"Host", "localhost:1"}
	origin_min := lw.Header{"Origin", "http://localhost:1"}
	host_max := lw.Header{"Host", "localhost:65535"}
	origin_max := lw.Header{"Origin", "http://localhost:65535"}

	probes := [?]Authority_Probe{
		// Partial comparison for ceremony 1222/2, input 1047. Head row 2326,
		// step 0, inputs.rows["17"], columns 1 and 2, gives host localhost
		// at the example port and Origin absent, as in joins.json cut 2.
		{"2326", P, {host}, {.exact, .absent}},
		{"16", P, {numeric_host}, {.wrong, .absent}},
		{"17", P, {host}, {.exact, .absent}},
		{"18", P, {}, {.absent, .absent}},
		// First divergence for keep_first_host.
		{"19", P, {host, host}, {.duplicate, .absent}},
		{"20", P, {host, numeric_host}, {.duplicate, .absent}},
		{"21", P, {{"Host", "LOCALHOST:17879"}}, {.wrong, .absent}},
		{"22", P, {{"Host", "localhost:17880"}}, {.wrong, .absent}},
		{"23", P, {host}, {.exact, .absent}},
		{"671", P, {host}, {.exact, .absent}},
		// First divergence for numeric_origin_prefix.
		{"672", P, {host, origin}, {.exact, .exact}},
		{"673", P, {host, numeric_origin}, {.exact, .wrong}},
		{"674", P, {host, {"Origin", "http://localhost:17880"}}, {.exact, .wrong}},
		{"675", P, {host, {"Origin", "http://foreign.invalid:17879"}}, {.exact, .wrong}},
		// First divergence for keep_first_origin.
		{"676", P, {host, origin, origin}, {.exact, .duplicate}},
		{"677", P, {host, origin, numeric_origin}, {.exact, .duplicate}},

		{"nil", P, nil, {.absent, .absent}},
		{"lookalike-names", P, {{"Host-X", "localhost:17879"}, {"X-Origin", "http://localhost:17879"}}, {.absent, .absent}},
		{"mixed-case-names", P, {{"hOsT", "localhost:17879"}, {"oRiGiN", "http://localhost:17879"}}, {.exact, .exact}},
		{"origin-alone", P, {origin}, {.absent, .exact}},
		{"wrong-host-exact-origin", P, {numeric_host, origin}, {.wrong, .exact}},
		{"three-hosts-before-origin", P, {numeric_host, host, host, origin}, {.duplicate, .exact}},
		{"three-origins-before-host", P, {numeric_origin, origin, numeric_origin, host}, {.exact, .duplicate}},
		{"interleaved-empty-repeats", P, {empty_host, origin, host, empty_origin}, {.duplicate, .duplicate}},
		{"empty-host", P, {empty_host, origin}, {.wrong, .exact}},
		{"empty-origin", P, {host, empty_origin}, {.exact, .wrong}},

		{"host-empty-suffix", P, {{"Host", "localhost:"}, origin}, {.wrong, .exact}},
		{"host-leading-zero", P, {{"Host", "localhost:017879"}, origin}, {.wrong, .exact}},
		{"host-plus", P, {{"Host", "localhost:+17879"}, origin}, {.wrong, .exact}},
		{"host-nondigit", P, {{"Host", "localhost:1787x"}, origin}, {.wrong, .exact}},
		{"host-slash", P, {{"Host", "localhost:17879/"}, origin}, {.wrong, .exact}},
		{"host-space", P, {{"Host", "localhost:17879 "}, origin}, {.wrong, .exact}},
		{"host-nul", P, {{"Host", "localhost:17879\x00"}, origin}, {.wrong, .exact}},
		{"host-comma-list", P, {{"Host", "localhost:17879,17879"}, origin}, {.wrong, .exact}},
		{"host-out-of-range", P, {{"Host", "localhost:65536"}, origin}, {.wrong, .exact}},

		{"origin-empty-suffix", P, {host, {"Origin", "http://localhost:"}}, {.exact, .wrong}},
		{"origin-leading-zero", P, {host, {"Origin", "http://localhost:017879"}}, {.exact, .wrong}},
		{"origin-plus", P, {host, {"Origin", "http://localhost:+17879"}}, {.exact, .wrong}},
		{"origin-nondigit", P, {host, {"Origin", "http://localhost:1787x"}}, {.exact, .wrong}},
		{"origin-slash", P, {host, {"Origin", "http://localhost:17879/"}}, {.exact, .wrong}},
		{"origin-space", P, {host, {"Origin", "http://localhost:17879 "}}, {.exact, .wrong}},
		{"origin-nul", P, {host, {"Origin", "http://localhost:17879\x00"}}, {.exact, .wrong}},
		{"origin-comma-list", P, {host, {"Origin", "http://localhost:17879,17879"}}, {.exact, .wrong}},
		{"origin-out-of-range", P, {host, {"Origin", "http://localhost:65536"}}, {.exact, .wrong}},

		{"host-dotted", P, {{"Host", "localhost.:17879"}, origin}, {.wrong, .exact}},
		{"origin-null", P, {host, {"Origin", "null"}}, {.exact, .wrong}},
		{"origin-https", P, {host, {"Origin", "https://localhost:17879"}}, {.exact, .wrong}},
		{"origin-upper-host", P, {host, {"Origin", "http://LOCALHOST:17879"}}, {.exact, .wrong}},
		{"origin-root-path", P, {host, {"Origin", "http://localhost:17879/"}}, {.exact, .wrong}},

		{"port-1", 1, {host_min, origin_min}, {.exact, .exact}},
		{"port-1-other-host", 1, {host, origin_min}, {.wrong, .exact}},
		{"port-1-other-origin", 1, {host_min, origin}, {.exact, .wrong}},
		{"port-65535", 65535, {host_max, origin_max}, {.exact, .exact}},
		{"port-65535-other-host", 65535, {host, origin_max}, {.wrong, .exact}},
		{"port-65535-other-origin", 65535, {host_max, origin}, {.exact, .wrong}},
		{"port-1-zero-padded-host", 1, {{"Host", "localhost:01"}, origin_min}, {.wrong, .exact}},
		{"port-1-zero-padded-origin", 1, {host_min, {"Origin", "http://localhost:01"}}, {.exact, .wrong}},
	}

	first_probe, first_field := "", ""
	for probe in probes {
		field := observe_authority_probe(probe)
		if first_field == "" && field != "" {
			first_probe, first_field = probe.id, field
		}
	}
	zero: lw.Account_Authority_Fields
	zero_field := authority_difference(zero, {.unobserved, .unobserved})
	if first_field == "" && zero_field != "" {
		first_probe, first_field = "zero", zero_field
	}
	testing.expectf(t, first_field == "", "%s: %s", first_probe, first_field)
}
