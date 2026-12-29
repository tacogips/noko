package publicworkflow

import "core:strings"
import "core:mem"
import "core:net"
import transport "../transport"
import fp "../../flowplan"
import web "../web"

@(private)
host_of :: proc(url: string) -> string {
	if !strings.has_prefix(url, "https://") {return ""}
	end := strings.index_byte(url[8:], '/')
	if end < 0 {return ""}
	return url[8:8+end]
}

@(private)
host_matches :: proc(host, domain: string) -> bool {
	return host == domain || len(host) > len(domain) &&
		host[len(host)-len(domain)-1] == '.' && strings.has_suffix(host, domain)
}

@(private)
blocked :: proc(host: string, blocks: []string, discovery := false) -> bool {
	if host == "" || discovery && (host_matches(host, "x.com") || host_matches(host, "twitter.com")) {return true}
	for suffix in ([5]string{"local", "localhost", "internal", "localdomain", "home.arpa"}) {
		if host_matches(host, suffix) {return true}
	}
	for block in blocks {
		buf: [253]u8
		name, ok := fp.public_dns_name(block, &buf, true)
		if !ok || host_matches(host, name) {return true}
	}
	return false
}

@(private)
provider_destination :: proc(url: string) -> bool {
	host := host_of(url)
	for intermediary in ([4]string{"bing.com", "duckduckgo.com", "googleadservices.com", "doubleclick.net"}) {
		if host_matches(host, intermediary) {return true}
	}
	if strings.has_prefix(host, "maps.google.") || strings.has_prefix(host, "news.google.") {return true}
	if len(host) == 0 {return true}
	path, _, _ := strings.partition(url[8+len(host):], "?")
	path = strings.trim_right(path, "/")
	if (strings.has_prefix(host, "google.") || strings.has_prefix(host, "www.google.")) &&
		(path == "" || path == "/search" || path == "/maps" || path == "/news") {return true}
	return provider_endpoint(url)
}

@(private)
provider_endpoint :: proc(url: string) -> bool {
	host := host_of(url)
	if host == "" {return true}
	path, _, _ := strings.partition(url[8+len(host):], "?")
	path = strings.trim_right(path, "/")
	for route, tag in PROVIDERS {
		if tag == .Invalid || host != route.host {continue}
		// Providers may decode or normalize these spellings before routing.
		if strings.contains(path, "%") || strings.contains(path, "//") {return true}
		parts := path
		for part in strings.split_iterator(&parts, "/") {
			if part == "." || part == ".." {return true}
		}
		if strings.equal_fold(path, strings.trim_right(route.path, "/")) {return true}
	}
	return false
}

@(private)
hex_value :: proc(b: u8) -> (u8, bool) {
	switch b {
	case '0'..='9': return b-'0', true
	case 'a'..='f': return b-'a'+10, true
	case 'A'..='F': return b-'A'+10, true
	}
	return 0, false
}

@(private)
decode_query :: proc(input: string, out: []u8) -> (string, bool) {
	if len(input) > len(out) {return "", false}
	n := 0
	for i := 0; i < len(input); i += 1 {
		c := input[i]
		if c == '%' {
			if i+2 >= len(input) {return "", false}
			hi, h := hex_value(input[i+1])
			lo, l := hex_value(input[i+2])
			if !h || !l {return "", false}
			c = hi*16+lo
			i += 2
		} else if c == '+' {c = ' '}
		out[n] = c
		n += 1
	}
	return string(out[:n]), true
}

// Public IP literals are discovery data only. They never satisfy a page grant.
@(private)
admit_candidate_ip :: proc(raw: string, a: mem.Allocator) -> (string, bool) {
	if len(raw) < 8 || len(raw) > web.MAX_URL || !strings.equal_fold(raw[:8], "https://") {return "", false}
	rest := raw[8:]
	end := len(rest)
	for i in 0..<len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {end = i; break}
	}
	host := rest[:end]
	if strings.has_suffix(host, ":443") {host = host[:len(host)-4]}
	bracketed := len(host) >= 2 && host[0] == '[' && host[len(host)-1] == ']'
	if bracketed {host = host[1:len(host)-1]}
	ip := net.parse_address(host)
	address: transport.Address
	switch v in ip {
	case net.IP4_Address:
		if bracketed {return "", false}
		address = transport.ipv4(v[0], v[1], v[2], v[3])
	case net.IP6_Address:
		if !bracketed {return "", false}
		address = {true, transmute([16]u8)v}
	}
	if ip == nil || !transport.address_public(address) {return "", false}
	ip_storage: [64]u8
	printed := strings.builder_from_bytes(ip_storage[:])
	canonical := net.address_to_string(ip, &printed)
	if !bracketed && host != canonical {return "", false}
	// The same HTTPS path validation applies to DNS names and literals.
	placeholder := "https://placeholder.example"
	url, err := strings.concatenate({placeholder, rest[end:]}, a)
	if err != nil {return "", false}
	defer delete(url, a)
	normalized, status := web.admit_public_https(url, a)
	if status != .Ok {return "", false}
	defer delete(normalized, a)
	if bracketed {
		result, alloc_err := strings.concatenate({"https://[", canonical, "]", normalized[len(placeholder):]}, a)
		return result, alloc_err == nil
	}
	result, alloc_err := strings.concatenate({"https://", canonical, normalized[len(placeholder):]}, a)
	return result, alloc_err == nil
}

// Returns allocator-owned text. This path never resolves a candidate.
@(private)
candidate_url :: proc(raw: string, blocks: []string, a: mem.Allocator, discovery := true) -> (string, bool) {
	url, status := web.admit_public_https(raw, a)
	dns := status == .Ok
	if !dns {
		if !discovery || status == .Memory {return "", false}
		var_ok: bool
		url, var_ok = admit_candidate_ip(raw, a)
		if !var_ok {return "", false}
	}
	defer delete(url, a)
	if dns && (blocked(host_of(url), blocks, discovery) ||
	   (provider_destination(url) if discovery else provider_endpoint(url))) {return "", false}
	canonical, normalized := web.join_url(url, url, a)
	if !normalized {return "", false}
	defer delete(canonical, a)
	path, _, query := strings.partition(canonical, "?")
	buf: [web.MAX_URL*3+8]u8
	n := copy(buf[:], path)
	separator: u8 = '?'
	for pair in strings.split_iterator(&query, "&") {
		key, _, _ := strings.partition(pair, "=")
		decoded: [web.MAX_URL]u8
		name, ok := decode_query(key, decoded[:])
		if !ok {return "", false}
		if len(name) >= 4 && strings.equal_fold(name[:4], "utm_") ||
		   strings.equal_fold(name, "gclid") || strings.equal_fold(name, "fbclid") {continue}
		buf[n] = separator
		n += 1 + copy(buf[n+1:], pair)
		separator = '&'
	}
	value, err := strings.clone(string(buf[:n]), a)
	return value, err == nil
}
