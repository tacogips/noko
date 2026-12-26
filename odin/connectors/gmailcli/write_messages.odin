#+build darwin
package connector_gmailcli

// The one line on stderr after a draft or send command failed. It never holds a
// token, an upload address or anything that Gmail sent. A path or a value of
// the user is written as a JSON string, so control bytes cannot reach the
// terminal.

import "core:strings"
import gmail "../gmail"
import gmailwrite "../gmailwrite"
import google "../google"

// gmail.write_json_string, and also DEL and the C1 controls escaped, which some
// terminals obey.
@(private)
write_quoted :: proc(b: ^strings.Builder, s: string) {
	hex := "0123456789abcdef"
	start := 0
	strings.write_byte(b, '"')
	for r, i in s {
		if r < 0x20 || r == '"' || r == '\\' || (r >= 0x7f && r <= 0x9f) {
			strings.write_string(b, s[start:i])
			// Every escaped rune is below U+00A0, so two hex digits are enough.
			switch r {
			case '"':  strings.write_string(b, "\\\"")
			case '\\': strings.write_string(b, "\\\\")
			case '\n': strings.write_string(b, "\\n")
			case '\r': strings.write_string(b, "\\r")
			case '\t': strings.write_string(b, "\\t")
			case:
				strings.write_string(b, "\\u00")
				strings.write_byte(b, hex[(r >> 4) & 15])
				strings.write_byte(b, hex[r & 15])
			}
			start = i + (r < 0x80 ? 1 : 2)
		}
	}
	strings.write_string(b, s[start:])
	strings.write_byte(b, '"')
}

explain_write :: proc(b: ^strings.Builder, r: gmailwrite.Result, signin: google.Status, req: gmailwrite.Request, http: int, reason: gmail.Reason) {
	if r.st == .Ok && !r.unknown {return}
	login :: proc(b: ^strings.Builder, account: string, need: google.Need) {
		buf: [32]u8
		strings.write_string(b, "Run: noko google auth login --account ")
		strings.write_string(b, account)
		strings.write_string(b, " --service ")
		strings.write_string(b, google.need_text(need, buf[:]))
	}
	text := strings.builder_make(context.temp_allocator)
	w :: strings.write_string
	need := write_need(req.op)
	problem := r.trouble.problem
	switch {
	case r.unknown:
		if gmailwrite.sends(req.op) {
			w(&text, "The answer of Gmail was lost, so the mail may have been sent. Look in Sent before you try again.")
		} else {
			w(&text, "The answer of Gmail was lost, so the draft may have been changed. Look in Drafts before you try again.")
		}
	case problem == .Accepted_Unread:
		w(&text, "Gmail accepted the request, but its answer could not be read. Do not repeat it.")
	case signin != .Ok:
		needs := [1]google.Need{need}
		google.message(&text, signin, req.account, needs[:])
	case problem == .No_Permission:
		w(&text, "Sending needs your permission. Add --allow-send, or make a draft with: noko gmail draft create.")
	case problem == .Mail_File || problem == .Attachment_File:
		write_quoted(&text, r.trouble.detail)
		w(&text, " could not be read.")
	case problem == .Mail_Json:
		w(&text, "The mail file is not one JSON object.")
	case problem == .Mail_Field:
		w(&text, "The mail field ")
		write_quoted(&text, r.trouble.detail)
		w(&text, " is missing, unknown or not usable.")
	case problem == .Attachment_Name:
		w(&text, "The attachment name ")
		write_quoted(&text, r.trouble.detail)
		w(&text, " is not usable.")
	case problem == .Attachment_Type:
		w(&text, "The attachment type ")
		write_quoted(&text, r.trouble.detail)
		w(&text, " is not usable.")
	case problem == .Too_Large:
		w(&text, "The mail is larger than 25 MiB.")
	case problem == .Original_Id:
		w(&text, "The message has no usable Message-ID, so it cannot be answered in its thread.")
	case problem == .Original_Text:
		w(&text, "The message has no plain text that can be quoted. Use --as-attachment.")
	case problem == .Original_Raw:
		w(&text, "The original message could not be read.")
	case reason == .Answer_Lost:
		w(&text, "The answer could not be put together. Nothing was changed.")
	case reason == .Rate:
		w(&text, "Gmail limits the requests right now. Nothing was changed. Try again later.")
	case reason == .Scope:
		w(&text, "The sign-in of \"")
		w(&text, req.account)
		w(&text, "\" does not allow this. ")
		login(&text, req.account, need)
	case reason == .Api_Disabled:
		w(&text, "The Gmail API is not enabled in your Google Cloud project. Enable it in the console, then try again.")
	case r.st == .Auth && http == 401:
		w(&text, "Gmail refused the sign-in of \"")
		w(&text, req.account)
		w(&text, "\". ")
		login(&text, req.account, need)
	}
	if strings.builder_len(text) == 0 {return}
	w(b, "noko gmail: ")
	w(b, strings.to_string(text))
	strings.write_byte(b, '\n')
}
