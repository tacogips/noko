// What a failed sign-in or lease says to the user, each with the command that
// helps. Nothing here holds a secret.
package connector_google

import "core:strings"

@(private)
write_needs :: proc(b: ^strings.Builder, needs: []Need) {
	for n in needs {
		buf: [32]u8
		strings.write_string(b, " --service ")
		strings.write_string(b, need_text(n, buf[:]))
	}
}

// For a .Changed or .Replaced that Env.unidentified marks. Running the command
// again meets the same record, so the user removes the local copy and signs in
// anew. Nothing is removed for them.
unidentified_message :: proc(b: ^strings.Builder, account: string, needs: []Need) {
	w :: strings.write_string
	w(b, "The saved sign-in of \"")
	w(b, account)
	w(b, "\" has no login identity, because an earlier noko wrote it, so noko cannot tell whether it is the one this command started with. It was left unchanged, and another try gives the same answer. Check the account: noko google auth accounts. Then remove the local copy: noko google auth logout --account ")
	w(b, account)
	w(b, ". Then sign in again: noko google auth login --account ")
	w(b, account)
	write_needs(b, needs)
	w(b, ". Logout does not end the access that Google granted: noko stays listed at https://myaccount.google.com/permissions")
}

// The text for a failure, naming the command that helps.
message :: proc(b: ^strings.Builder, st: Status, account: string, needs: []Need, service_seconds := 0) {
	login :: proc(b: ^strings.Builder, account: string, needs: []Need) {
		strings.write_string(b, "Run: noko google auth login --account ")
		strings.write_string(b, account)
		write_needs(b, needs)
	}
	quoted :: proc(b: ^strings.Builder, account: string) {
		strings.write_byte(b, '"')
		strings.write_string(b, account)
		strings.write_byte(b, '"')
	}
	w :: strings.write_string
	switch st {
	case .Ok:
		w(b, "ok")
	case .Store_Failed:
		w(b, "The credential store could not be used.")
	case .Unsaved:
		w(b, "Google signed you in, but the result could not be saved. Google still lists noko: remove it at https://myaccount.google.com/permissions")
	case .Changed:
		w(b, "The sign-in of ")
		quoted(b, account)
		w(b, " changed while you signed in, so it was left as it is. ")
		login(b, account, needs)
	case .Memory:
		w(b, "Out of memory.")
	case .Unsupported:
		w(b, "Google sign-in is not supported on this system.")
	case .No_Client:
		w(b, "There is no client file.")
	case .Client_Unsafe:
		w(b, "The client file is not private.")
	case .Client_Invalid:
		w(b, "The client file is not a Google OAuth client file.")
	case .Client_Redirect:
		w(b, "The client file has no usable redirect address. Register http://127.0.0.1:PORT/PATH for a Web client.")
	case .Client_Refused:
		w(b, "Google refused the OAuth client. Check the client file.")
	case .Listen_Failed:
		w(b, "The callback port on 127.0.0.1 could not be opened.")
	case .Browser_Failed:
		w(b, "The browser could not be opened. Try --no-browser.")
	case .Not_Signed_In:
		w(b, "There is no Google sign-in for ")
		quoted(b, account)
		w(b, ". ")
		login(b, account, needs)
	case .Sign_In_Again:
		w(b, "Google no longer accepts the sign-in of ")
		quoted(b, account)
		w(b, ". ")
		login(b, account, nil)
	case .Revoked:
		w(b, "The access of ")
		quoted(b, account)
		w(b, " was revoked. ")
		login(b, account, needs)
	case .Scope_Missing:
		w(b, "The Google account ")
		quoted(b, account)
		w(b, " has not allowed ")
		for n, i in needs {
			buf: [32]u8
			if i > 0 {w(b, ", ")}
			w(b, need_text(n, buf[:]))
		}
		w(b, ". ")
		login(b, account, needs)
	case .Denied:
		w(b, "The sign-in was refused in the browser.")
	case .Consent_Failed:
		w(b, "Google did not complete the sign-in.")
	case .Nothing_Granted:
		w(b, "Google granted none of the requested services. Nothing was changed.")
	case .Code_Refused:
		w(b, "Google refused the sign-in code. Sign in again.")
	case .Network:
		w(b, "Google was not reached. The sign-in of ")
		quoted(b, account)
		w(b, " is unchanged. Try again.")
	case .Service_Failed:
		w(b, "Google could not answer. Nothing was changed. Try again later.")
	case .Bad_Response:
		w(b, "Google sent an answer that noko does not understand. Nothing was changed.")
	case .Timed_Out:
		w(b, "No answer arrived from the browser in time.")
		for need in needs {
			if need.service == .Google_Service {
				if service_seconds > 0 {
					w(b, " The sign-in limit was ")
					write_number(b, i64(service_seconds))
					w(b, " second." if service_seconds == 1 else " seconds.")
				}
				w(b, " Rerun login with --no-browser and use the fresh link. Never paste a callback URL.")
				break
			}
		}
	case .Busy:
		w(b, "Another noko process is using this account. Try again.")
	case .Too_Many_Answers:
		w(b, "Too many wrong answers arrived at the callback address. Sign in again.")
	case .Revoke_Failed:
		w(b, "Google did not confirm the revoke. The local sign-in of ")
		quoted(b, account)
		w(b, " is kept.")
	case .Partial:
		w(b, "Saved, but Google did not allow every service. ")
		login(b, account, needs)
	case .Cancelled:
		w(b, "Cancelled.")
	case .Replaced:
		w(b, "Another sign-in of ")
		quoted(b, account)
		w(b, " replaced the one this command started with, so it was left alone. Run the command again.")
	}
}
