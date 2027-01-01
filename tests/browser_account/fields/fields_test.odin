package fields

import "core:testing"
import lw "noko:localweb"

Fetch_Probe :: struct {
	id:       string,
	headers:  []lw.Header,
	expected: lw.Account_Fields,
}

Header_Bytes :: struct {
	name, value: [32]u8,
}

fetch_difference :: proc(actual, expected: lw.Account_Fields) -> string {
	switch {
	case actual.site != expected.site: return "site"
	case actual.mode != expected.mode: return "mode"
	case actual.dest != expected.dest: return "dest"
	case actual.authorization != expected.authorization: return "authorization"
	case actual.riela != expected.riela: return "riela"
	}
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

observe_fetch_probe :: proc(probe: Fetch_Probe) -> (actual: lw.Account_Fields, field: string) {
	storage: [6]Header_Bytes
	entries: [6]lw.Header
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
	actual = lw.account_fetch_fields(headers)
	observed := fetch_difference(actual, probe.expected)
	after := input_difference(headers, probe.headers, storage[:])
	for &entry, i in headers {
		for &byte in storage[i].name {byte = '!'}
		for &byte in storage[i].value {byte = '!'}
		entry = {}
	}
	saved := fetch_difference(actual, probe.expected)

	if before != "" {return actual, before}
	if observed != "" {return actual, observed}
	if after != "" {return actual, after}
	return actual, saved
}

@(test)
account_fetch_observations :: proc(t: ^testing.T) {
	site := lw.Header{"Sec-Fetch-Site", "same-origin"}
	mode := lw.Header{"Sec-Fetch-Mode", "same-origin"}
	dest := lw.Header{"Sec-Fetch-Dest", "empty"}
	legacy_dest := lw.Header{"Sec-Fetch-Dest", ""}

	probes := [?]Fetch_Probe{
		// Partial input comparison only. Ceremony 1222/2, input 1047, uses
		// head row 2326, step 0, inputs.rows["17"], columns 3-6. The joined
		// facts are fetchSite/fetchMode/fetchDest = same_origin/same_origin/empty.
		{"ceremony-1222-fetch", {site, mode, dest}, {.exact, .exact, .exact, false, false}},
		{"absent-site", {mode, dest}, {.absent, .exact, .exact, false, false}},
		{"absent-mode", {site, dest}, {.exact, .absent, .exact, false, false}},
		{"absent-dest", {site, mode}, {.exact, .exact, .absent, false, false}},

		// The first-wins control must first differ at duplicate-site, field site.
		{"duplicate-site", {site, mode, dest, {"sEc-FeTcH-sItE", "same-origin"}}, {.duplicate, .exact, .exact, false, false}},
		{"duplicate-mode", {site, mode, dest, {"sEc-FeTcH-mOdE", "same-origin"}}, {.exact, .duplicate, .exact, false, false}},
		{"duplicate-dest", {site, mode, dest, {"sEc-FeTcH-dEsT", "empty"}}, {.exact, .exact, .duplicate, false, false}},
		{"wrong-then-exact", {{"Sec-Fetch-Site", "cross-site"}, mode, dest, site}, {.duplicate, .exact, .exact, false, false}},
		{"exact-then-wrong", {site, mode, dest, {"Sec-Fetch-Site", "cross-site"}}, {.duplicate, .exact, .exact, false, false}},
		{"third-occurrence", {site, mode, dest, {"Sec-Fetch-Site", "cross-site"}, site}, {.duplicate, .exact, .exact, false, false}},

		{"cross-site", {{"Sec-Fetch-Site", "cross-site"}, mode, dest}, {.wrong, .exact, .exact, false, false}},
		{"navigate", {site, {"Sec-Fetch-Mode", "navigate"}, dest}, {.exact, .wrong, .exact, false, false}},
		{"document", {site, mode, {"Sec-Fetch-Dest", "document"}}, {.exact, .exact, .wrong, false, false}},
		{"empty-site", {{"Sec-Fetch-Site", ""}, mode, dest}, {.wrong, .exact, .exact, false, false}},
		{"Same-Origin", {{"Sec-Fetch-Site", "Same-Origin"}, mode, dest}, {.wrong, .exact, .exact, false, false}},
		{"comma-list", {site, {"Sec-Fetch-Mode", "same-origin, same-origin"}, dest}, {.exact, .wrong, .exact, false, false}},
		{"trailing-space", {site, {"Sec-Fetch-Mode", "same-origin "}, dest}, {.exact, .wrong, .exact, false, false}},

		{"nil", nil, {.absent, .absent, .absent, false, false}},
		{"unrelated", {{"Cookie", ""}, {"X-Unrelated", ""}}, {.absent, .absent, .absent, false, false}},
		{"X-Riela", {site, mode, dest, {"X-Riela", ""}}, {.exact, .exact, .exact, false, false}},
		{"Authorization-X", {site, mode, dest, {"Authorization-X", ""}}, {.exact, .exact, .exact, false, false}},
		{"Authorization", {site, mode, dest, {"Authorization", ""}}, {.exact, .exact, .exact, true, false}},
		{"X-Riela-Profile", {site, mode, dest, {"X-Riela-Profile", ""}}, {.exact, .exact, .exact, false, true}},
		// The case-sensitive prefix control must first differ here, field riela.
		{"x-RiElA-cSrF", {site, mode, dest, {"x-RiElA-cSrF", ""}}, {.exact, .exact, .exact, false, true}},
		{"x-RiElA-Synthetic", {site, mode, dest, {"x-RiElA-Synthetic", ""}}, {.exact, .exact, .exact, false, true}},
		{"forbidden-after-duplicate", {site, mode, dest, site, {"aUtHoRiZaTiOn", ""}, {"X-Riela-Profile", ""}}, {.duplicate, .exact, .exact, true, true}},

		// Displaced zero-length inputs, in their original relative order.
		{"legacy-ceremony-1222-fetch", {site, mode, legacy_dest}, {.exact, .exact, .wrong, false, false}},
		{"legacy-absent-site", {mode, legacy_dest}, {.absent, .exact, .wrong, false, false}},
		{"legacy-absent-mode", {site, legacy_dest}, {.exact, .absent, .wrong, false, false}},
		{"legacy-duplicate-site", {site, mode, legacy_dest, {"sEc-FeTcH-sItE", "same-origin"}}, {.duplicate, .exact, .wrong, false, false}},
		{"legacy-duplicate-mode", {site, mode, legacy_dest, {"sEc-FeTcH-mOdE", "same-origin"}}, {.exact, .duplicate, .wrong, false, false}},
		{"legacy-duplicate-dest", {site, mode, legacy_dest, {"sEc-FeTcH-dEsT", ""}}, {.exact, .exact, .duplicate, false, false}},
		{"legacy-wrong-then-exact", {{"Sec-Fetch-Site", "cross-site"}, mode, legacy_dest, site}, {.duplicate, .exact, .wrong, false, false}},
		{"legacy-exact-then-wrong", {site, mode, legacy_dest, {"Sec-Fetch-Site", "cross-site"}}, {.duplicate, .exact, .wrong, false, false}},
		{"legacy-third-occurrence", {site, mode, legacy_dest, {"Sec-Fetch-Site", "cross-site"}, site}, {.duplicate, .exact, .wrong, false, false}},
		{"legacy-cross-site", {{"Sec-Fetch-Site", "cross-site"}, mode, legacy_dest}, {.wrong, .exact, .wrong, false, false}},
		{"legacy-navigate", {site, {"Sec-Fetch-Mode", "navigate"}, legacy_dest}, {.exact, .wrong, .wrong, false, false}},
		{"legacy-empty-site", {{"Sec-Fetch-Site", ""}, mode, legacy_dest}, {.wrong, .exact, .wrong, false, false}},
		{"legacy-Same-Origin", {{"Sec-Fetch-Site", "Same-Origin"}, mode, legacy_dest}, {.wrong, .exact, .wrong, false, false}},
		{"legacy-comma-list", {site, {"Sec-Fetch-Mode", "same-origin, same-origin"}, legacy_dest}, {.exact, .wrong, .wrong, false, false}},
		{"legacy-trailing-space", {site, {"Sec-Fetch-Mode", "same-origin "}, legacy_dest}, {.exact, .wrong, .wrong, false, false}},
		{"legacy-X-Riela", {site, mode, legacy_dest, {"X-Riela", ""}}, {.exact, .exact, .wrong, false, false}},
		{"legacy-Authorization-X", {site, mode, legacy_dest, {"Authorization-X", ""}}, {.exact, .exact, .wrong, false, false}},
		{"legacy-Authorization", {site, mode, legacy_dest, {"Authorization", ""}}, {.exact, .exact, .wrong, true, false}},
		{"legacy-X-Riela-Profile", {site, mode, legacy_dest, {"X-Riela-Profile", ""}}, {.exact, .exact, .wrong, false, true}},
		{"legacy-x-RiElA-cSrF", {site, mode, legacy_dest, {"x-RiElA-cSrF", ""}}, {.exact, .exact, .wrong, false, true}},
		{"legacy-x-RiElA-Synthetic", {site, mode, legacy_dest, {"x-RiElA-Synthetic", ""}}, {.exact, .exact, .wrong, false, true}},
		{"legacy-forbidden-after-duplicate", {site, mode, legacy_dest, site, {"aUtHoRiZaTiOn", ""}, {"X-Riela-Profile", ""}}, {.duplicate, .exact, .wrong, true, true}},

		{"dest-name", {site, mode, {"sEc-FeTcH-dEsT", "empty"}}, {.exact, .exact, .exact, false, false}},
		{"dest-value-case", {site, mode, {"Sec-Fetch-Dest", "Empty"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-leading-sp", {site, mode, {"Sec-Fetch-Dest", " empty"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-trailing-sp", {site, mode, {"Sec-Fetch-Dest", "empty "}}, {.exact, .exact, .wrong, false, false}},
		{"dest-leading-tab", {site, mode, {"Sec-Fetch-Dest", "\tempty"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-trailing-tab", {site, mode, {"Sec-Fetch-Dest", "empty\t"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-ows-only", {site, mode, {"Sec-Fetch-Dest", " \t"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-interior", {site, mode, {"Sec-Fetch-Dest", "em pty"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-quoted", {site, mode, {"Sec-Fetch-Dest", "\"empty\""}}, {.exact, .exact, .wrong, false, false}},
		{"dest-list", {site, mode, {"Sec-Fetch-Dest", "empty, empty"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-iframe", {site, mode, {"Sec-Fetch-Dest", "iframe"}}, {.exact, .exact, .wrong, false, false}},
		{"dest-suffix", {site, mode, {"Sec-Fetch-Dest-X", "empty"}}, {.exact, .exact, .absent, false, false}},
		{"dest-equal", {site, mode, {"Sec-Fetch-Dest", "empty"}, {"Sec-Fetch-Dest", "empty"}}, {.exact, .exact, .duplicate, false, false}},
		{"dest-zero-pair", {site, mode, {"Sec-Fetch-Dest", ""}, {"Sec-Fetch-Dest", ""}}, {.exact, .exact, .duplicate, false, false}},
		{"dest-zero-first", {site, mode, {"Sec-Fetch-Dest", ""}, {"Sec-Fetch-Dest", "empty"}}, {.exact, .exact, .duplicate, false, false}},
		{"dest-zero-last", {site, mode, {"Sec-Fetch-Dest", "empty"}, {"Sec-Fetch-Dest", ""}}, {.exact, .exact, .duplicate, false, false}},
		{"dest-wrong-first", {site, mode, {"Sec-Fetch-Dest", "document"}, {"Sec-Fetch-Dest", "empty"}}, {.exact, .exact, .duplicate, false, false}},
		{"dest-wrong-last", {site, mode, {"Sec-Fetch-Dest", "empty"}, {"Sec-Fetch-Dest", "document"}}, {.exact, .exact, .duplicate, false, false}},
		{"dest-third", {site, mode, {"Sec-Fetch-Dest", "empty"}, {"Sec-Fetch-Dest", ""}, {"Sec-Fetch-Dest", "empty"}}, {.exact, .exact, .duplicate, false, false}},
	}

	first_probe, first_field := "", ""
	for probe, i in probes {
		actual, field := observe_fetch_probe(probe)
		// joins.json histories[0].cuts[2].expected also gives
		// forbiddenFieldsPresent = false. The probe checks each bit separately.
		if i == 0 && (actual.authorization || actual.riela) && field == "" {
			field = "forbiddenFieldsPresent"
		}
		if first_field == "" && field != "" {
			first_probe, first_field = probe.id, field
		}
	}

	zero: lw.Account_Fields
	zero_field := fetch_difference(zero, {.unobserved, .unobserved, .unobserved, false, false})
	if first_field == "" && zero_field != "" {
		first_probe, first_field = "zero", zero_field
	}
	testing.expectf(t, first_field == "", "%s: %s", first_probe, first_field)
}

@(test)
account_dest_token :: proc(t: ^testing.T) {
	probe := Fetch_Probe{
		"account_dest_token",
		{{"Sec-Fetch-Site", "same-origin"}, {"Sec-Fetch-Mode", "same-origin"}, {"Sec-Fetch-Dest", "empty"}},
		{.exact, .exact, .exact, false, false},
	}
	_, field := observe_fetch_probe(probe)
	testing.expectf(t, field == "", "%s: %s", probe.id, field)
}

@(test)
account_dest_zero_bytes :: proc(t: ^testing.T) {
	probe := Fetch_Probe{
		"account_dest_zero_bytes",
		{{"Sec-Fetch-Site", "same-origin"}, {"Sec-Fetch-Mode", "same-origin"}, {"Sec-Fetch-Dest", ""}},
		{.exact, .exact, .wrong, false, false},
	}
	_, field := observe_fetch_probe(probe)
	testing.expectf(t, field == "", "%s: %s", probe.id, field)
}
