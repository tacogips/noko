#+build darwin
package webhost

import "core:mem"
import "core:strconv"

@(private)
BROWSER_FRAME_MAX :: 16 * 1024
@(private)
BROWSER_HEAD_MAX :: 1024
@(private)
BROWSER_BODY_MAX :: BROWSER_FRAME_MAX - BROWSER_HEAD_MAX

// A single canonical base64 SHA-256 token, without the CSP quotes. The CLI's
// asset receipt checks that the hashes correspond to the embedded bytes.
@(private = "file")
browser_hash_token :: proc(token: string) -> bool {
	if len(token) != 51 || token[:7] != "sha256-" || token[50] != '=' {return false}
	for b in transmute([]u8)token[7:49] {
		switch b {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '+', '/':
		case: return false
		}
	}
	switch token[49] {
	case 'A', 'E', 'I', 'M', 'Q', 'U', 'Y', 'c', 'g', 'k', 'o', 's', 'w', '0', '4', '8': return true
	}
	return false
}

// The caller owns buf and can publish it only after the full frame fits.
@(private)
encode_browser :: proc(buf: []u8, browser: Browser_Document) -> (int, bool) {
	if len(browser.body) == 0 || len(browser.body) > BROWSER_BODY_MAX ||
	   !browser_hash_token(browser.script_csp) || !browser_hash_token(browser.style_csp) {return 0, false}
	decimal: [5]u8
	content_length, formatted := strconv.write_int(decimal[:], i64(len(browser.body)), 10)
	if !formatted {return 0, false}
	parts := [?]string{
		"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: ",
		content_length,
		"\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nCache-Control: no-store\r\n",
		"Content-Security-Policy: default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; object-src 'none'; connect-src 'self'; script-src '",
		browser.script_csp,
		"'; style-src '",
		browser.style_csp,
		"'\r\n\r\n",
	}
	head_limit := min(len(buf), BROWSER_HEAD_MAX)
	used := 0
	for part in parts {
		if len(part) > head_limit - used {return 0, false}
		used += copy(buf[used:], part)
	}
	if len(browser.body) > min(len(buf), BROWSER_FRAME_MAX) - used {return 0, false}
	used += copy(buf[used:], browser.body)
	return used, true
}

@(private)
browser_reply :: proc(host: ^Host, c: ^Connection) -> bool {
	out, err := make([]u8, BROWSER_FRAME_MAX, host.allocator)
	if err != nil {
		respond(c, gate_reply(503, UNAVAILABLE))
		return true
	}
	length, ok := encode_browser(out, host.browser)
	if !ok {
		mem.zero_explicit(raw_data(out), len(out))
		delete(out, host.allocator)
		respond(c, gate_reply(503, UNAVAILABLE))
		return true
	}
	return publish_reply(c, out, length, deadline_now())
}
