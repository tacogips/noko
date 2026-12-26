#+build darwin
package connector_gmailcli

// The one line on stderr that helps after a failure. It names the account and
// the command, and never a token or anything the provider sent. A path is
// written with write_quoted, so that no control of it reaches the terminal.

import "core:strings"
import gmail "../gmail"
import google "../google"

explain :: proc(b: ^strings.Builder, st: gmail.Status, signin: google.Status, req: gmail.Request, http: int, reason: gmail.Reason) {
	if st == .Ok {return}
	login :: proc(b: ^strings.Builder, account: string) {
		strings.write_string(b, "Run: noko google auth login --account ")
		strings.write_string(b, account)
		strings.write_string(b, " --service gmail:reader")
	}
	quoted :: proc(b: ^strings.Builder, account: string) {
		strings.write_byte(b, '"')
		strings.write_string(b, account)
		strings.write_byte(b, '"')
	}
	text := strings.builder_make(context.temp_allocator)
	collecting := gmail.writes_store(req.op)
	switch {
	case signin != .Ok:
		needs := [1]google.Need{NEED}
		google.message(&text, signin, req.account, needs[:])
	case reason == .Scope:
		strings.write_string(&text, "The sign-in of ")
		quoted(&text, req.account)
		strings.write_string(&text, " does not allow reading mail. ")
		login(&text, req.account)
	case reason == .Api_Disabled:
		strings.write_string(&text, "The Gmail API is not enabled in your Google Cloud project. Enable it in the console, then try again.")
	case reason == .Rate:
		strings.write_string(&text, "Gmail limits the requests right now. Try again later.")
		if collecting {strings.write_string(&text, " Use resume to continue.")}
	case reason == .Other_Mailbox:
		quoted(&text, req.account)
		strings.write_string(&text, " now signs in to another mailbox than the one collected before. Sign in to the earlier one, then use resume, or use another --account.")
	case reason == .Already_Collected:
		strings.write_string(&text, "This search was collected before. Use resume or digest, or change --q, for example with after:2026/12/01.")
	case reason == .Not_Collected:
		strings.write_string(&text, "This search was not collected yet. Use collect.")
	case reason == .Answer_Lost && req.save != "":
		write_quoted(&text, req.save)
		strings.write_string(&text, " was written, but the answer could not be put together.")
	case reason == .Answer_Lost && collecting:
		strings.write_string(&text, "The collection finished and is kept, but its report was lost. Use digest.")
	case reason == .Answer_Lost:
		strings.write_string(&text, "The answer could not be put together. Nothing was changed.")
	case reason == .File_Exists:
		write_quoted(&text, req.save)
		strings.write_string(&text, " exists already. Nothing was changed.")
	case reason == .File_Failed:
		write_quoted(&text, req.save)
		strings.write_string(&text, " could not be written.")
	case reason == .File_Unsynced:
		write_quoted(&text, req.save)
		strings.write_string(&text, " was written, but its folder could not be synced to disk.")
	case st == .Auth && http == 401:
		strings.write_string(&text, "Gmail refused the sign-in of ")
		quoted(&text, req.account)
		strings.write_string(&text, ". ")
		login(&text, req.account)
	case collecting && (st == .Cancelled || st == .Timeout || st == .Transport):
		strings.write_string(&text, "The pages that finished are kept. Use resume to continue.")
	case collecting && st == .Limit:
		strings.write_string(&text, "The pages that finished are kept. Use a narrower --q.")
	}
	if strings.builder_len(text) == 0 {return}
	strings.write_string(b, "noko gmail: ")
	strings.write_string(b, strings.to_string(text))
	strings.write_byte(b, '\n')
}
