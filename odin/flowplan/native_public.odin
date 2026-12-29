package flowplan

import "core:strings"
import "core:unicode"

Public_Provider :: enum u8 {Invalid, Bing_RSS, DuckDuckGo_HTML, GitHub_Repositories, HN_Algolia, OpenRouter_Exa}
PUBLIC_PROVIDER_NAMES :: [6]string{"", "bing-rss", "duckduckgo-html", "github-repositories", "hn-algolia", "openrouter-exa"}
Public_Credential :: enum u8 {OpenRouter, Art_Latest}
PUBLIC_CREDENTIAL_NAMES :: [2]string{"OPENROUTER_API_KEY", "ART_LATEST_LLM_API_KEY"}
PUBLIC_HOST_LIMIT :: 20

Public_Search_View :: struct {
	query: string,
	providers: [2]Public_Provider,
	provider_count, max_providers, max_query_variants, result_limit: u32,
	exact_phrase, identifier_fallback, stop_when_sufficient: bool,
	credential: Public_Credential,
	blocked_hosts: [PUBLIC_HOST_LIMIT]string,
	blocked_count: u32,
}

Public_Page_View :: struct {
	url: string,
	max_text_chars, timeout_ms: u32,
	blocked_hosts: [PUBLIC_HOST_LIMIT]string,
	blocked_count: u32,
}

@(private)
Public_Record :: struct {
	operand: Span,
	blocked: [PUBLIC_HOST_LIMIT]Span,
	blocked_count: u32,
	search: struct {
		providers: [2]Public_Provider,
		provider_count, max_providers, max_query_variants, result_limit: u32,
		exact_phrase, identifier_fallback, stop_when_sufficient: bool,
		credential: Public_Credential,
	},
	page: struct {max_text_chars, timeout_ms: u32},
}

public_provider :: proc(name: string) -> Public_Provider {
	for spelling, provider in PUBLIC_PROVIDER_NAMES {
		if name == spelling {return Public_Provider(provider)}
	}
	return .Invalid
}

// Validate a DNS name and copy its canonical lower-case form into caller storage.
public_dns_name :: proc(raw: string, dst: ^[253]u8, allow_suffix := false) -> (string, bool) {
	name := raw
	if strings.has_suffix(name, ".") {name = name[:len(name)-1]}
	if len(name) == 0 || len(name) > len(dst) {return "", false}
	label_start := 0
	dots := 0
	for i := 0; i <= len(name); i += 1 {
		if i == len(name) || name[i] == '.' {
			if i == label_start || i-label_start > 63 || name[label_start] == '-' || name[i-1] == '-' {
				return "", false
			}
			if i < len(name) {
				dst[i] = '.'
				dots += 1
				label_start = i+1
			}
			continue
		}
		c := name[i]
		if c >= 'A' && c <= 'Z' {c += 'a'-'A'}
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return "", false}
		dst[i] = c
	}
	canonical := string(dst[:len(name)])
	if dots == 0 && !allow_suffix {return "", false}
	last := canonical[label_start:]
	digits := true
	for i in 0..<len(last) {
		if last[i] < '0' || last[i] > '9' {digits = false; break}
	}
	if digits {return "", false}
	if strings.has_prefix(last, "0x") {
		hex := len(last) > 2
		for i in 2..<len(last) {
			if !(last[i] >= '0' && last[i] <= '9' || last[i] >= 'a' && last[i] <= 'f') {hex = false; break}
		}
		if hex {return "", false}
	}
	return canonical, true
}

@(private)
public_block_schema :: proc(s: ^Schema, array: u32) -> bool {
	if array == 0 {return true}
	if s.tape[array].kind != .Array {return reject(s, array, .Wrong_Type)}
	count := 0
	for i := array+1; i < s.tape[array].next; i = s.tape[i].next {
		if count == PUBLIC_HOST_LIMIT {return reject(s, i, .Count_Limit)}
		if s.tape[i].kind != .Text {return reject(s, i, .Wrong_Type)}
		buf: [253]u8
		if _, ok := public_dns_name(decoded(s, i), &buf, true); !ok {return reject(s, i, .Invalid_Value)}
		count += 1
	}
	return true
}

@(private)
public_query_ok :: proc(q: string) -> bool {
	if strings.trim_space(q) == "" {return false}
	count := 0
	for c in q {
		if unicode.is_control(c) || count == 300 {return false}
		count += 1
	}
	return true
}

@(private)
schema_public_search :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "query", "providers", "max_providers", "max_query_variants",
		"exact_phrase", "identifier_fallback", "stop_when_sufficient", "max_results", "limit",
		"blockedHosts", "credentialEnvironment"}, 2, &f) {return false}
	q, providers := f.values[1], f.values[2]
	if s.tape[q].kind != .Text {return reject(s, q, .Wrong_Type)}
	if !public_query_ok(decoded(s, q)) {return reject(s, q, .Invalid_Value)}
	if providers != 0 {
		if s.tape[providers].kind != .Array {return reject(s, providers, .Wrong_Type)}
		count := 0
		names := PUBLIC_PROVIDER_NAMES
		for i := providers+1; i < s.tape[providers].next; i = s.tape[i].next {
			if count == 2 {return reject(s, i, .Count_Limit)}
			if !choice(s, i, names[1:]) {return false}
			count += 1
		}
		if count == 0 {return reject(s, providers, .Invalid_Value)}
	}
	for i in f.values[3:5] {if i != 0 && !positive(s, i, 2) {return false}}
	for i in f.values[5:8] {if i != 0 && !schema_boolean(s, i) {return false}}
	for i in f.values[8:10] {if i != 0 && !positive(s, i, 10) {return false}}
	credentials := PUBLIC_CREDENTIAL_NAMES
	return public_block_schema(s, f.values[10]) &&
		(f.values[11] == 0 || choice(s, f.values[11], credentials[:]))
}

@(private)
schema_public_page :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "url", "blockedHosts", "maxTextChars", "timeoutMs"}, 2, &f) {return false}
	url, chars, timeout := f.values[1], f.values[3], f.values[4]
	if !literal_text(s, url, 4096) {return false}
	if _, valid := public_page_authority(decoded(s, url)); !valid {return reject(s, url, .Invalid_Value)}
	if chars != 0 && !positive(s, chars, 20000) {return false}
	if timeout != 0 {
		if !positive(s, timeout, 30000) {return false}
		if validated_uint(s, timeout) < 1000 {return reject(s, timeout, .Invalid_Value)}
	}
	return public_block_schema(s, f.values[2])
}

@(private)
public_uint :: proc(s: ^Schema, obj: u32, key: string, fallback: u32) -> u32 {
	i := lookup_member(s, obj, key)
	return validated_uint(s, i) if i != 0 else fallback
}

@(private)
lower_public_blocks :: proc(s: ^Schema, obj: u32, r: ^Public_Record) {
	array := lookup_member(s, obj, "blockedHosts")
	if array == 0 {return}
	for i := array+1; i < s.tape[array].next; i = s.tape[i].next {
		r.blocked[r.blocked_count] = token_span(s.tape[i])
		r.blocked_count += 1
	}
}

@(private)
lower_public_search :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	r: Public_Record
	r.operand = token_span(s.tape[lookup_member(s, obj, "query")])
	lower_public_blocks(s, obj, &r)
	q := &r.search
	q.providers, q.provider_count = {.Bing_RSS, .DuckDuckGo_HTML}, 2
	if array := lookup_member(s, obj, "providers"); array != 0 {
		q.providers, q.provider_count = {}, 0
		for i := array+1; i < s.tape[array].next; i = s.tape[i].next {
			provider := public_provider(decoded(s, i))
			if provider == q.providers[0] {continue}
			q.providers[q.provider_count] = provider
			q.provider_count += 1
		}
	}
	q.max_providers = public_uint(s, obj, "max_providers", 2)
	q.max_query_variants = public_uint(s, obj, "max_query_variants", 1)
	q.result_limit = min(public_uint(s, obj, "limit", 5), public_uint(s, obj, "max_results", 10))
	q.exact_phrase = s.tape[lookup_member(s, obj, "exact_phrase")].kind == .True
	q.identifier_fallback = s.tape[lookup_member(s, obj, "identifier_fallback")].kind == .True
	q.stop_when_sufficient = s.tape[lookup_member(s, obj, "stop_when_sufficient")].kind == .True
	if i := lookup_member(s, obj, "credentialEnvironment"); i != 0 && decoded(s, i) == PUBLIC_CREDENTIAL_NAMES[int(Public_Credential.Art_Latest)] {
		q.credential = .Art_Latest
	}
	return r
}

@(private)
lower_public_page :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	r: Public_Record
	r.operand = token_span(s.tape[lookup_member(s, obj, "url")])
	lower_public_blocks(s, obj, &r)
	r.page.max_text_chars = public_uint(s, obj, "maxTextChars", 20000)
	r.page.timeout_ms = public_uint(s, obj, "timeoutMs", 20000)
	return r
}

@(private)
public_search_view :: proc(pool: []u8, operands: ^Native_Operands) -> Native_View {
	r, ok := &operands^.(Public_Record)
	if !ok {return nil}
	text, q := material(pool, r.operand), &r.search
	if !public_query_ok(text) || q.provider_count < 1 || q.provider_count > 2 || r.blocked_count > PUBLIC_HOST_LIMIT {
		return nil
	}
	view := Public_Search_View{
		query = strings.trim_space(text),
		providers = q.providers, provider_count = q.provider_count, max_providers = q.max_providers,
		max_query_variants = q.max_query_variants, result_limit = q.result_limit,
		exact_phrase = q.exact_phrase, identifier_fallback = q.identifier_fallback,
		stop_when_sufficient = q.stop_when_sufficient, credential = q.credential,
		blocked_count = r.blocked_count,
	}
	for span, i in r.blocked[:r.blocked_count] {view.blocked_hosts[i] = material(pool, span)}
	return view
}

@(private)
public_page_view :: proc(pool: []u8, operands: ^Native_Operands) -> Native_View {
	r, ok := &operands^.(Public_Record)
	if !ok {return nil}
	url := material(pool, r.operand)
	if _, valid := public_page_authority(url); !valid || r.blocked_count > PUBLIC_HOST_LIMIT {return nil}
	view := Public_Page_View{
		url = url, max_text_chars = r.page.max_text_chars, timeout_ms = r.page.timeout_ms,
		blocked_count = r.blocked_count,
	}
	for span, i in r.blocked[:r.blocked_count] {view.blocked_hosts[i] = material(pool, span)}
	return view
}

// Validates a literal page operand and borrows its DNS authority spelling.
public_page_authority :: proc(url: string) -> (string, bool) {
	if len(url) < 8 || len(url) > 4096 || !strings.equal_fold(url[:8], "https://") {return "", false}
	for c in url {
		if unicode.is_control(c) || unicode.is_space(c) || c == '\\' {return "", false}
	}
	rest := url[8:]
	end := len(rest)
	for i in 0..<len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {end = i; break}
	}
	host := rest[:end]
	if strings.has_suffix(host, ":443") {host = host[:len(host)-4]}
	buf: [253]u8
	_, ok := public_dns_name(host, &buf)
	return host, ok
}
