package knowledgecli

import kn "../knowledge"

EXIT_OK :: 0
EXIT_FAIL :: 1
EXIT_USAGE :: 2

// A stable machine name, a fixed retry advice and the exit status. Diagnostics
// never echo arguments, paths, payloads or credentials.
Outcome :: struct {
	name:  string,
	retry: string,
	code:  int,
}

RETRY_REFRESH :: "refresh with show or list, then reconfirm the new version and revisions"
RETRY_NONE :: "do not retry unchanged"

usage_outcome :: proc(u: Usage) -> Outcome {
	name: string
	switch u {
	case .None, .Help: name = "ok"
	case .Missing_Verb: name = "usage-missing-verb"
	case .Unknown_Verb: name = "usage-unknown-verb"
	case .Unknown_Option: name = "usage-unknown-option"
	case .Duplicate_Option: name = "usage-duplicate"
	case .Missing_Option: name = "usage-missing-option"
	case .Inapplicable_Option: name = "usage-inapplicable-option"
	case .Conflicting_Option: name = "usage-conflicting-option"
	case .Bad_Value: name = "usage-bad-value"
	case .Missing_Operand: name = "usage-missing-operand"
	case .Extra_Operand: name = "usage-extra-operand"
	case .Bad_Consent: name = "usage-bad-consent"
	case .Oversized: name = "usage-oversized"
	case .Bad_Utf8: name = "usage-bad-utf8"
	}
	return Outcome{name, "fix the command line; noko knowledge --help shows every form", EXIT_USAGE}
}

why_outcome :: proc(w: Why) -> Outcome {
	switch w {
	case .None: return Outcome{"ok", "", EXIT_OK}
	case .Consent_Mismatch:
		return Outcome{"consent-mismatch", "repeat --confirm with exactly the verb, ID, scope, version, revision and peer of this command", EXIT_USAGE}
	case .Stale_Version: return Outcome{"stale-version", RETRY_REFRESH, EXIT_FAIL}
	case .Not_Found: return Outcome{"not-found", RETRY_NONE, EXIT_FAIL}
	case .Stale_Revision: return Outcome{"stale-revision", RETRY_REFRESH, EXIT_FAIL}
	case .ID_Unavailable: return Outcome{"id-unavailable", "choose another ID", EXIT_FAIL}
	case .Self_Link: return Outcome{"self-link", RETRY_NONE, EXIT_FAIL}
	}
	return Outcome{"internal", RETRY_NONE, EXIT_FAIL}
}

// Store and domain reasons. Anything that hides a note maps to not-found.
store_outcome :: proc(r: kn.Reason) -> Outcome {
	switch r {
	case .None: return Outcome{"ok", "", EXIT_OK}
	case .Missing, .Protected, .Denied: return why_outcome(.Not_Found)
	case .Stale_Version: return why_outcome(.Stale_Version)
	case .Stale_Revision: return why_outcome(.Stale_Revision)
	case .Exists, .Tombstoned: return why_outcome(.ID_Unavailable)
	case .Self_Link: return why_outcome(.Self_Link)
	case .Busy: return Outcome{"busy", "another writer holds the store; retry unchanged after it finishes", EXIT_FAIL}
	case .Indeterminate:
		return Outcome{"indeterminate", "the write may have been published: reopen with show or list and compare before any retry", EXIT_FAIL}
	case .Table_Full: return Outcome{"store-full", RETRY_NONE, EXIT_FAIL}
	case .Too_Large: return Outcome{"too-large", RETRY_NONE, EXIT_FAIL}
	case .Overflow: return Outcome{"counter-overflow", RETRY_NONE, EXIT_FAIL}
	case .Out_Of_Memory: return Outcome{"out-of-memory", "retry when memory is available", EXIT_FAIL}
	case .IO: return Outcome{"io-error", "check the store directory, then retry", EXIT_FAIL}
	case .Unsafe_Path: return Outcome{"unsafe-store", "use a private 0700 directory you own with no links", EXIT_FAIL}
	case .Unsupported: return Outcome{"unsupported", RETRY_NONE, EXIT_FAIL}
	case .Corrupt, .Object_Missing, .Object_Corrupt, .Object_Conflict:
		return Outcome{"store-damaged", "do not write; restore the store from a backup", EXIT_FAIL}
	case .Invalid_Media, .Invalid_Tag, .Invalid_Topic, .Invalid_Category, .Invalid_Limit, .Invalid_Cursor, .Invalid_ID, .Invalid_Text, .Invalid, .Reserved_Marker:
		return Outcome{"invalid-input", "fix the input and repeat", EXIT_FAIL}
	}
	return Outcome{"internal", RETRY_NONE, EXIT_FAIL}
}

// Input transfer failures, all raised before any mutation.
Transfer :: enum u8 {
	None,
	Unsafe,
	Not_Regular,
	Too_Large,
	Short,
	Changed,
	Read_Error,
	Not_Text,
	Memory,
}

transfer_outcome :: proc(t: Transfer) -> Outcome {
	name: string
	switch t {
	case .None: name = "ok"
	case .Unsafe: name = "input-unsafe"
	case .Not_Regular: name = "input-not-regular"
	case .Too_Large: name = "input-too-large"
	case .Short: name = "input-short"
	case .Changed: name = "input-changed"
	case .Read_Error: name = "input-read-error"
	case .Not_Text: name = "input-not-text"
	case .Memory: return store_outcome(.Out_Of_Memory)
	}
	return Outcome{name, "nothing was changed; fix the input and repeat", EXIT_FAIL}
}

@(private)
source_outcome :: proc(e: Source_Error) -> Outcome {
	name: string
	retry := RETRY_NONE
	switch e {
	case .None: return Outcome{"ok", "", EXIT_OK}
	case .Missing: name = "source-missing"
	case .Revoked: name = "source-revoked"
	case .Stale: name, retry = "source-stale", "inspect the source and confirm the current generation"
	case .Exists: name = "source-exists"
	case .Exhausted: name = "source-exhausted"
	case .Capacity: name = "source-capacity"
	case .Consent: name, retry = "source-consent-mismatch", "repeat the exact source command in --confirm"
	case .Corrupt: name = "source-corrupt"
	case .Unsafe: name = "source-unsafe"
	case .Foreign: name = "source-foreign"
	case .Busy: name, retry = "source-busy", "retry after the store lock is released"
	case .Indeterminate: name, retry = "source-indeterminate", "reopen with source inspect before repeating a write"
	case .IO: name = "source-io"
	case .Memory: return store_outcome(.Out_Of_Memory)
	}
	return Outcome{name, retry, EXIT_FAIL}
}
