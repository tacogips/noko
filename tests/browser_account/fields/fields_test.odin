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
		   (len(value) != 0 && raw_data(headers[i].value) != raw_data(value)) {return "input.value"}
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
	dest := lw.Header{"Sec-Fetch-Dest", ""}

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
		{"duplicate-dest", {site, mode, dest, {"sEc-FeTcH-dEsT", ""}}, {.exact, .exact, .duplicate, false, false}},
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
