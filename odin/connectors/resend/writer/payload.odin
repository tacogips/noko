package resend_writer

import "core:encoding/json"
import "core:encoding/base64"
import "core:strings"
import "core:time"
import "../account"
import "../model"
import "../spec"

Payload :: struct {
	messages, recipients, attachments, scheduled: int,
}

// Validate all items before any call can obtain credentials or reserve a key.
// The transport sends the original bytes, including unknown fields, order,
// mixed-case user map keys and exact nested JSON.
validate_payload :: proc(args: ^spec.Selection, bytes: []u8, policy: ^account.Policy, now: i64) -> (Payload, bool) {
	if args.id != .Emails_Send && args.id != .Emails_Batch && args.id != .Emails_Update ||
				!account.allows(policy, args.id, args.target, "") {return {}, false}
	limit := policy.limits[args.id]
	doc: model.Document
	defer model.close(&doc)
	value, valid := model.open(&doc, string(bytes), limit.bytes)
	if !valid {return {}, false}
	if args.id == .Emails_Update {
		obj, object := value.(json.Object)
		if !object || args.target == "" || !model.closed(obj, {"scheduled_at"}) ||
					!schedule(model.text(obj, "scheduled_at"), now, limit.schedule) {return {}, false}
		return {messages = 1, scheduled = 1}, true
	}
	if !args.paid || args.target != "" {return {}, false}
	info: Payload
	if args.id == .Emails_Send {
		obj, object := value.(json.Object)
		if !object || !email(obj, policy, limit, now, &info) {return {}, false}
	} else {
		list, array := value.(json.Array)
		if !array || len(list) < 1 || len(list) > 100 || len(list) > limit.items {return {}, false}
		for entry in list {
			obj, object := entry.(json.Object)
			if !object || !email(obj, policy, limit, now, &info) {return {}, false}
		}
	}
	return info, true
}

@(private)
email :: proc(obj: json.Object, policy: ^account.Policy, limit: account.Limits, now: i64, out: ^Payload) -> bool {
	known := [?]string{"from", "to", "subject", "text", "html", "cc", "bcc", "reply_to", "headers",
                     "variables", "template", "attachments", "scheduled_at"}
	for key, _ in obj {
		for normalized in known {
			if key != normalized && strings.equal_fold(key, normalized) {return false}
		}
	}
	from := model.text(obj, "from")
	sender, ok := address(from)
	if !ok || !account.contains(policy.targets.senders, sender) {return false}
	_, domain, _ := spec.split_once(sender, '@')
	if !account.contains(policy.targets.domains, domain) {return false}
	_, template := obj["template"]
	if _, empty := obj["template"].(json.Null); empty {template = false}
	subject, subject_ok := optional_text(obj, "subject")
	body, text_ok := optional_text(obj, "text")
	html, html_ok := optional_text(obj, "html")
	if !subject_ok || !text_ok || !html_ok || !header_text(subject) ||
				!template && (strings.trim_space(subject) == "" || strings.trim_space(body) == "" && strings.trim_space(html) == "") {
		return false
	}
	if headers, supplied := obj["headers"]; supplied {
		h, object := headers.(json.Object)
		if !object {return false}
		for name, data in h {
			text, is_text := data.(json.String)
			if !is_text || !header_name(name) || !header_text(text) ||
						strings.equal_fold(name, "from") || strings.equal_fold(name, "to") ||
						strings.equal_fold(name, "cc") || strings.equal_fold(name, "bcc") ||
						strings.equal_fold(name, "reply-to") || strings.equal_fold(name, "sender") ||
						strings.equal_fold(name, "return-path") || strings.equal_fold(name, "subject") {return false}
		}
	}
	if variables, supplied := obj["variables"]; supplied {
		if _, object := variables.(json.Object); !object {return false}
	}

	total := 0
	recipients_fields := [?]string{"to", "cc", "bcc", "reply_to"}
	for field in recipients_fields {
		value, present := obj[field]
		if !present && field != "to" {continue}
		if _, empty := value.(json.Null); empty && field != "to" {continue}
		count, approved := recipients(value, policy.targets.recipients)
		if !approved {return false}
		if field != "reply_to" {total += count}
	}
	if total > limit.recipients {return false}
	attachments := 0
	if value, has := obj["attachments"]; has {
		array, is_array := value.(json.Array)
		if !is_array || len(array) > limit.attachments {return false}
		for element in array {
			attachment, is_object := element.(json.Object)
			if !is_object || !model.closed(attachment, {"filename", "content", "content_type", "content_id"}) ||
						!spec.plain(model.text(attachment, "filename"), 255) ||
						!inline_content(model.text(attachment, "content")) {return false}
			for key, option in attachment {
				if key == "content" || key == "filename" {continue}
				text, typed := option.(json.String)
				if !typed || !spec.plain(text, 255) {return false}
			}
		}
		attachments = len(array)
	}
	if _, scheduled := obj["scheduled_at"]; scheduled {
		if !schedule(model.text(obj, "scheduled_at"), now, limit.schedule) {return false}
		out.scheduled += 1
	}
	out.messages += 1
	out.recipients += total
	out.attachments += attachments
	return true
}

@(private)
optional_text :: proc(obj: json.Object, field: string) -> (string, bool) {
	value, exists := obj[field]
	if !exists {return "", true}
	if _, empty := value.(json.Null); empty {return "", true}
	return value.(json.String)
}

@(private)
header_text :: proc(s: string) -> bool {
	return strings.index_byte(s, '\r') < 0 && strings.index_byte(s, '\n') < 0 && strings.index_byte(s, 0) < 0
}

@(private)
header_name :: proc(s: string) -> bool {
	if !spec.visible(s, 128) {return false}
	for c in transmute([]u8)s {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return false}
	}
	return true
}

@(private)
address :: proc(value: string) -> (string, bool) {
	if !header_text(value) || len(value) > 254 {return "", false}
	text := strings.trim_space(value)
	start := strings.index_byte(text, '<')
	if start >= 0 {
		if text[len(text)-1] != '>' || strings.index_byte(text[:start], '>') >= 0 {return "", false}
		text = text[start+1:len(text)-1]
	}
	return text, account.mailbox(text)
}

@(private)
recipients :: proc(value: json.Value, allowed: []string) -> (int, bool) {
	#partial switch v in value {
	case json.String:
		mailbox, parsed := address(v)
		return 1, parsed && account.contains(allowed, mailbox)
	case json.Array:
		if len(v) == 0 || len(v) > 50 {return 0, false}
		for item in v {
			text, valid := item.(json.String)
			mailbox, parsed := address(text)
			if !valid || !parsed || !account.contains(allowed, mailbox) {return 0, false}
		}
		return len(v), true
	}
	return 0, false
}

@(private)
schedule :: proc(s: string, now: i64, cap: int) -> bool {
	if cap <= 0 || now <= 0 || now > max(i64) - i64(cap) {return false}
	unix, valid := scheduled_time(s)
	return valid && unix > now && unix <= now + i64(cap)
}

// The provider and local input both use an explicit RFC 3339 offset.
scheduled_time :: proc(s: string) -> (i64, bool) {
	if len(s) < 20 || len(s) > 35 || s[10] != 'T' && s[10] != 't' {return 0, false}
	zone := 19
	if s[zone] == '.' {
		zone += 1
		first_digit := zone
		for zone < len(s) && s[zone] >= '0' && s[zone] <= '9' {zone += 1}
		if zone == first_digit {return 0, false}
	}
	switch len(s) - zone {
	case 1:
		if s[zone] != 'Z' && s[zone] != 'z' {return 0, false}
	case 6:
		if s[zone] != '+' && s[zone] != '-' || s[zone+3] != ':' {return 0, false}
		_, hour := spec.decimal(s[zone+1:zone+3], 23)
		_, minute := spec.decimal(s[zone+4:], 59)
		if !hour || !minute {return 0, false}
	case:
		return 0, false
	}
	local, offset, n := time.iso8601_to_time_and_offset(s)
	if n != len(s) {return 0, false}
	// Apply the offset in seconds so it cannot overflow the nanosecond clock.
	nanos := time.time_to_unix_nano(local)
	seconds := nanos / 1_000_000_000
	if nanos % 1_000_000_000 < 0 {seconds -= 1}
	return seconds - i64(offset) * 60, true
}

@(private)
inline_content :: proc(s: string) -> bool {
	n, err := base64.decoded_len(s, options = {.Strict})
	if err != nil || n == 0 {return false}
	for c in transmute([]u8)strings.trim_right(s, "=") {
		if base64.DEC_TABLE[c] < 0 {return false}
	}
	return true
}
