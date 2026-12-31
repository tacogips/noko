package resend_model

import "core:strconv"
import "../spec"

URL :: struct {
	buffer: [16 * 1024]u8,
	used: int,
	failed: bool,
}

write :: proc(out: ^URL, parts: ..string) {
	for text in parts {
		if len(text) > len(out.buffer) - out.used {out.failed = true; return}
		out.used += copy(out.buffer[out.used:], text)
	}
}

escape :: proc(out: ^URL, text: string) {
	for c in transmute([]u8)text {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
					c == '-' || c == '_' || c == '.' || c == '~' {
			bytes := [1]u8{c}
			write(out, string(bytes[:]))
		} else {
			hex := "0123456789ABCDEF"
			bytes := [3]u8{'%', hex[c >> 4], hex[c & 15]}
			write(out, string(bytes[:]))
		}
		if out.failed {return}
	}
}

api_url :: proc(out: ^URL, id: spec.ID, target, attachment: string,
                limit: int = 0, after: string = "", before: string = "") -> bool {
	out^ = {}
	write(out, spec.ORIGIN)
	prefix: string
	#partial switch id {
	case .Domains_Get, .Domains_List: prefix = "/domains"
	case .Emails_Get, .Emails_List, .Emails_Send, .Emails_Update, .Sent_List, .Sent_Get: prefix = "/emails"
	case .Emails_Batch: prefix = "/emails/batch"
	case .Receiving_Get, .Receiving_List, .Received_List, .Received_Get: prefix = "/emails/receiving"
	case: return false
	}
	write(out, prefix)
	if target != "" {
		if !spec.identifier(target) || prefix == "/emails" && (target == "receiving" || target == "batch") {return false}
		write(out, "/")
		escape(out, target)
	}
	if id == .Sent_List || id == .Sent_Get || id == .Received_List || id == .Received_Get {
		write(out, "/attachments")
		if attachment != "" {
			if !spec.identifier(attachment) {return false}
			write(out, "/")
			escape(out, attachment)
		}
	}
	if limit > 0 {
		buf: [24]u8
		write(out, "?limit=", strconv.write_int(buf[:], i64(limit), 10))
		if after != "" {write(out, "&after="); escape(out, after)}
		if before != "" {write(out, "&before="); escape(out, before)}
	}
	return !out.failed
}
