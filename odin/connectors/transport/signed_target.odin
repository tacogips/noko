package connector_transport

import "core:strings"
import "core:time"
import secret "../secret"

// signed_run has validated the origin and the bounded origin-form target.
// Keep the full allocation for delete with the client's wiping allocator.
@(private)
signed_uri_copy :: proc(c: ^Client, url: string, signed: secret.Secret) -> ([]u8, bool) {
	target := secret.expose(signed)
	total := len(url) - 1 + len(target)
	buf, err := make([]u8, total, c.allocator)
	if err != nil || len(buf) != total {return nil, false}
	base := copy(buf, url[:len(url)-1])
	copy(buf[base:], target)
	return buf, true
}

// GET an opaque origin-form target once. The caller provides a client pinned
// to a single DNS host and the already checked public HTTPS origin. The
// ordinary Request contains only the origin and slash. No caller headers,
// credentials, redirects or retries are available on this entry point.
@(private)
signed_run :: proc(c: ^Client, origin: string, target: secret.Secret, limits: Limits,
                   live: Live_Admission, stop: ^Cancel, file: i32) -> (Response, Failure) {
	if c == nil || !c.ready || c.options.any_host || c.options.endpoint != nil ||
				len(c.options.hosts) != 1 || live.allowed == nil || !signed_origin_form(secret.expose(target)) {
		return {}, {code = .Invalid_Request}
	}
	host := c.options.hosts[0]
	if len(origin) != len("https://") + len(host) || !strings.has_prefix(origin, "https://") ||
				origin[len("https://"):] != host || len(origin) > 261 {
		return {}, {code = .Host_Refused}
	}
	url: [262]u8
	n := copy(url[:], origin)
	url[n] = '/'
	bounded := limits
	bounded.attempts, bounded.redirects = 1, 0
	bounded.total = min(bounded.total, 30 * time.Second) if bounded.total > 0 else 30 * time.Second
	return run(c, {method = .GET, url = string(url[:n+1]), limits = bounded, admission = live, cancel = stop, whole = file >= 0},
            file, target)
}

signed_origin_form :: proc "contextless" (path: string) -> bool {
	if len(path) == 0 || len(path) > secret.MAX_BYTES || path[0] != '/' ||
				len(path) > 1 && path[1] == '/' {return false}
	segment_start := 1
	query := false
	for i := 1; i < len(path); i += 1 {
		c := path[i]
		if c <= 0x20 || c >= 0x7f || c == '#' || c == '\\' {return false}
		if !query && (c == '/' || c == '?') {
			if bad_signed_segment(path[segment_start:i]) {return false}
			segment_start = i + 1
			query = c == '?'
		}
		if c == '%' {
			if i + 2 >= len(path) {return false}
			high, high_ok := signed_hex(path[i+1])
			low, low_ok := signed_hex(path[i+2])
			if !high_ok || !low_ok {return false}
			decoded := high * 16 + low
			if decoded < 0x20 || decoded == 0x7f || decoded == '\\' ||
						!query && (decoded == '/' || decoded == '.' || decoded == '?' || decoded == '#' || decoded == '%') {return false}
			i += 2
		}
	}
	return query || !bad_signed_segment(path[segment_start:])
}

@(private)
bad_signed_segment :: proc "contextless" (segment: string) -> bool {return segment == "." || segment == ".."}

@(private)
signed_hex :: proc "contextless" (c: byte) -> (byte, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Performs one foreground exchange to a protected target held in wiping
// memory. Request.url is only the pinned HTTPS origin followed by a slash.
perform_sealed :: proc(c: ^Client, request: Request, target: secret.Secret) -> (Response, Failure) {
	if c == nil || !c.ready || c.options.any_host || c.options.endpoint != nil ||
	   len(c.options.hosts) != 1 || !request.foreground_admission ||
	   request.before_send.allowed == nil || request.limits.redirects != 0 ||
	   request.limits.attempts < 0 || request.limits.attempts > 1 ||
	   !signed_origin_form(secret.expose(target)) {
		return {}, {code = .Invalid_Request}
	}
	host := c.options.hosts[0]
	prefix :: "https://"
	url := request.url
	if len(url) != len(prefix) + len(host) + 1 || !strings.has_prefix(url, prefix) ||
	   url[len(prefix):len(url)-1] != host || url[len(url)-1] != '/' {
		return {}, {code = .Host_Refused}
	}
	return run(c, request, -1, target)
}
