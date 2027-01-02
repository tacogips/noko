// `noko storage s3`: objects in one bucket on an S3 service
// (docs/migration/noko-s3-live.md). This file holds the limits, the types and
// the pure rules: what an account may do and what an answer means. All network
// access goes through odin/connectors/transport.
package connector_s3

import "core:strings"
import auth "../auth"
import transport "../transport"
import sigv4 "../../../vendor/soko/odin/sigv4"

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(S3_MUTANT, "")

SERVICE :: "s3"

MAX_OBJECT :: 64 << 20
MAX_NAME :: 1024
MAX_DELIMITER :: 16
MAX_LIST :: 1000
DEFAULT_LIST :: 100
MAX_XML :: 8 << 20
MAX_ERROR :: 64 << 10
MAX_TOKEN :: 2048
MAX_TARGET :: 8000
MAX_ETAG :: 256
MAX_ENDPOINT :: 512
MAX_CREDENTIAL :: 4096

MIN_SECRET :: 16
MAX_SECRET :: 1024
MAX_KEY_ID :: 128
MAX_REGION :: 64

Right :: enum u8 {
	Read,
	Write,
	Delete,
}

Rights :: bit_set[Right;u8]

// Strings are borrowed. endpoint is "https://host" plus an optional base path
// without a final slash.
Account :: struct {
	endpoint, region, key_id, bucket, prefix: string,
	rights:                                   Rights,
	max_bytes:                                int,
}

Verb :: enum u8 {
	Help,
	Login,
	Accounts,
	Logout,
	Check,
	Put,
	Get,
	Head,
	List,
	Delete,
}

// Inclusive offsets.
Range :: struct {
	first, last: u64,
}

// Strings borrow the arguments.
Request :: struct {
	verb:                         Verb,
	name:                         string, // account name
	account:                      Account, // Login only; key_id is empty
	replace:                      bool,
	key, if_match, if_none_match: string,
	range:                        Maybe(Range),
	prefix:                       Maybe(string), // absent: the account prefix
	delimiter, cursor:            string,
	limit:                        int,
}

Status :: enum u8 {
	Ok,
	Usage,
	Bad_Cursor,
	Bad_Credential,
	Unsafe_Input,
	No_Account,
	Account_Exists,
	Not_Allowed,
	Too_Large,
	Not_Found,
	No_Bucket,
	Access_Denied,
	Key_Refused,
	Precondition,
	Not_Modified,
	Bad_Range,
	Wrong_Place,
	Untrusted,
	Address_Refused,
	Rejected,
	Unavailable,
	Unknown_Result,
	Bad_Response,
	Encoding,
	Cancelled,
	Input_Failed,
	Store_Busy,
	Store_Failed,
	Output_Failed,
	Unsupported,
	Memory,
	Store_Uncertain, // an account change that may or may not be saved
	Saved_Unreported, // an account change that was saved, with its result not written
}

Input :: enum u8 {
	Ok,
	Too_Large,
	Unsafe,
	Failed,
	Memory,
}

Stream :: enum u8 {
	Out,
	Err,
}

// lifetime: the caller owns everything here for the whole call of run.
Env :: struct {
	store:   ^auth.Store,
	cancel:  ^transport.Cancel,
	ctx:     rawptr,
	now:     proc(ctx: rawptr) -> i64, // Unix seconds
	// hosts stay borrowed by the client until run closes it.
	connect: proc(ctx: rawptr, client: ^transport.Client, hosts: []string) -> transport.Code,
	// Appends at most limit bytes to out, which is empty.
	input:   proc(ctx: rawptr, credential: bool, limit: int, out: ^[dynamic]u8) -> Input,
	armed:   proc(ctx: rawptr), // input is complete, a signal may now be a cancel; may be nil
	write:   proc(ctx: rawptr, to: Stream, data: []u8) -> bool,
}

// Why the service said no, from the code in its error body.
Reason :: enum u8 {
	None,
	No_Bucket,
	Bad_Key,
	Wrong_Region,
}

Answer :: struct {
	code:     transport.Code,
	delivery: transport.Delivery,
	status:   int,
	reason:   Reason,
}

right_of :: proc "contextless" (v: Verb) -> Right {
	switch v {
	case .Put:
		return .Write
	case .Delete:
		return .Delete
	case .Help, .Login, .Accounts, .Logout, .Check, .Get, .Head, .List:
	}
	return .Read
}

// No segment of the key is "." or "..": a URL library on the way could drop it.
dot_free :: proc "contextless" (s: string) -> bool {
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			segment := s[start:i]
			if segment == "." || segment == ".." {return false}
			start = i + 1
		}
	}
	return true
}

key_ok :: proc(key: string) -> bool {
	return sigv4.valid_object_key(key) && dot_free(key)
}

delimiter_ok :: proc(d: string) -> bool {
	return len(d) <= MAX_DELIMITER && sigv4.valid_object_key(d)
}

// Empty is the whole bucket.
list_prefix_ok :: proc(p: string) -> bool {
	return p == "" || sigv4.valid_object_key(p)
}

// An account prefix is empty or a folder: it ends in "/" and holds no control
// character, because the store record is made of lines.
account_prefix_ok :: proc(p: string) -> bool {
	if p == "" {return true}
	if !key_ok(p) || p[len(p) - 1] != '/' {return false}
	for r in p {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
	}
	return true
}

etag_ok :: proc "contextless" (e: string) -> bool {
	if len(e) == 0 || len(e) > MAX_ETAG {return false}
	for i in 0 ..< len(e) {
		if e[i] < 0x21 || e[i] > 0x7e {return false}
	}
	return true
}

// What the account allows. list_prefix is the prefix a listing will send and is
// ignored for other verbs.
admit :: proc(a: Account, r: ^Request, list_prefix: string) -> Status {
	switch r.verb {
	case .Help, .Login, .Accounts, .Logout:
		return .Usage
	case .Check:
	case .Put, .Get, .Head, .Delete:
		if !key_ok(r.key) {return .Usage}
	case .List:
		if !list_prefix_ok(list_prefix) {return .Usage}
	}
	if right_of(r.verb) not_in a.rights {return .Not_Allowed}
	outside := false
	#partial switch r.verb {
	case .Put, .Get, .Head, .Delete:
		// The folder itself is not an object inside it.
		outside = len(r.key) <= len(a.prefix) || !strings.has_prefix(r.key, a.prefix)
	case .List:
		outside = !strings.has_prefix(list_prefix, a.prefix)
	}
	return outside && MUTANT != "prefix_open" ? .Not_Allowed : .Ok
}

// True when a 206 answer for `want` says it carries bytes first to last of
// total, and length bytes arrived. No term can overflow.
range_ok :: proc "contextless" (want: Range, first, last, total, length: u64) -> bool {
	return first == want.first && first <= last && last <= want.last && last < total &&
	       (last == want.last || last == total - 1) && length != 0 && length - 1 == last - first
}

// The meaning of one exchange. The first matching rule wins.
classify :: proc "contextless" (v: Verb, a: Answer) -> Status {
	when MUTANT != "loss_hidden" {
		// A write that may have been acted on without a definite answer.
		if v == .Put || v == .Delete {
			uncertain := a.status == 0 || a.status == 408 || (a.status >= 200 && a.status < 300) || a.status >= 500
			if a.code != .None && a.delivery == .Unknown {return .Unknown_Result}
			if a.code != .None && a.delivery == .Answered && uncertain {return .Unknown_Result}
			if a.code == .None && (a.status == 408 || a.status >= 500) {return .Unknown_Result}
		}
	}
	// A refusal whose text could not be read is still that refusal.
	textless := a.status >= 300 && (a.code == .Too_Large || a.code == .Encoding || a.code == .Protocol || a.code == .Io)
	if a.code != .None && !textless {
		switch a.code {
		case .None:
		case .Cancelled, .Stopped:
			return .Cancelled
		case .Too_Large:
			return .Too_Large
		case .Encoding:
			return .Encoding
		case .Tls_Validation:
			return .Untrusted
		case .Host_Refused, .Address_Refused:
			return .Address_Refused
		case .Resolution, .Connect, .Tls_Protocol, .Timeout, .Io, .Rate_Limited:
			return .Unavailable
		case .Unsupported:
			return .Unsupported
		case .Memory:
			return .Memory
		case .Invalid_Request, .Protocol, .Redirect_Refused, .Redirect_Limit, .File:
			return .Bad_Response
		}
	}
	switch {
	case a.status >= 200 && a.status < 300:
		return .Ok
	case a.status == 304:
		return .Not_Modified
	case a.status >= 300 && a.status < 400, a.reason == .Wrong_Region:
		return .Wrong_Place
	case a.status == 401 || a.status == 403:
		return a.reason == .Bad_Key ? .Key_Refused : .Access_Denied
	case a.status == 400 && a.reason == .Bad_Key:
		return .Key_Refused
	case a.status == 404:
		// A HEAD answer has no body, so only the verb can name the bucket.
		return a.reason == .No_Bucket || v == .List || v == .Check ? .No_Bucket : .Not_Found
	case a.status == 412:
		return .Precondition
	case a.status == 416:
		return .Bad_Range
	case a.status == 408 || a.status == 409 || a.status == 429 || a.status >= 500:
		return .Unavailable
	}
	return .Rejected
}

// The exit code and the error code of a status.
exit_of :: proc(st: Status) -> (int, string) {
	switch st {
	case .Ok:
		return 0, ""
	case .Not_Found:
		return 1, "NOT_FOUND"
	case .No_Bucket:
		return 1, "NO_BUCKET"
	case .Precondition:
		return 1, "PRECONDITION"
	case .Not_Modified:
		return 1, "NOT_MODIFIED"
	case .Bad_Range:
		return 1, "RANGE"
	case .Too_Large:
		return 1, "LIMIT"
	case .Rejected:
		return 1, "REJECTED"
	case .Bad_Response, .Encoding:
		return 1, "BAD_RESPONSE"
	case .Store_Failed, .Unsupported, .Memory:
		return 1, "STORE"
	case .Output_Failed:
		return 1, "OUTPUT"
	case .Input_Failed:
		return 1, "INPUT"
	case .Usage, .Bad_Cursor:
		return 2, "USAGE"
	case .Bad_Credential, .Unsafe_Input, .No_Account, .Account_Exists, .Wrong_Place, .Untrusted, .Address_Refused:
		return 3, "CONFIG"
	case .Not_Allowed, .Access_Denied, .Key_Refused:
		return 4, "ACCESS"
	case .Unavailable, .Store_Busy:
		return 5, "TEMPORARY"
	case .Unknown_Result:
		return 6, "UNKNOWN_RESULT"
	case .Cancelled:
		return 130, "CANCELLED"
	case .Store_Uncertain:
		return 6, "UNKNOWN_RESULT"
	case .Saved_Unreported:
		return 1, "OUTPUT"
	}
	return 1, "STORE"
}

// Fixed sentences: nothing from the service, a name or a key is in them.
message :: proc(st: Status) -> string {
	switch st {
	case .Ok:
		return "Done."
	case .Usage:
		return "Bad arguments. Run: noko storage s3 --help"
	case .Bad_Cursor:
		return "This cursor does not belong to this listing. Use it with the same options, or list again without it."
	case .Bad_Credential:
		return "The key file is not in the expected form. Run: noko storage s3 --help"
	case .Unsafe_Input:
		return "Give the key as a redirected file that only you can read, not as typed text. Run: chmod 600 key.json"
	case .No_Account:
		return "This account is not saved. Run: noko storage s3 login --help"
	case .Account_Exists:
		return "This account is already saved. Add --replace to log in again."
	case .Not_Allowed:
		return "This account may not do that. Its rights and prefix are set at login: noko storage s3 accounts"
	case .Too_Large:
		return "This is larger than the limit of the command or the account."
	case .Not_Found:
		return "There is no such object."
	case .No_Bucket:
		return "There is no such bucket at this endpoint."
	case .Access_Denied:
		return "The service denied access."
	case .Key_Refused:
		return "The service refused the access key. Check it and the clock, then log in again with --replace."
	case .Precondition:
		return "The condition on the object did not hold. Nothing was changed."
	case .Not_Modified:
		return "The object has not changed."
	case .Bad_Range:
		return "The service did not answer this byte range."
	case .Wrong_Place:
		return "The bucket is not at this endpoint or region. Check both and log in again with --replace."
	case .Untrusted:
		return "The certificate of the endpoint is not trusted."
	case .Address_Refused:
		return "The endpoint does not resolve to a public address."
	case .Rejected:
		return "The service rejected the request."
	case .Unavailable:
		return "The service could not be reached or is busy. Try again later."
	case .Unknown_Result:
		return "The answer was lost. The change may have happened. Check with: noko storage s3 head"
	case .Bad_Response:
		return "The service answered in a form that is not accepted."
	case .Encoding:
		return "The object is stored with a content encoding that is not supported."
	case .Cancelled:
		return "Cancelled."
	case .Input_Failed:
		return "The input could not be read."
	case .Store_Busy:
		return "The account is being changed by another command. Try again."
	case .Store_Failed:
		return "The credential store is not usable."
	case .Output_Failed:
		return "The result could not be written."
	case .Unsupported:
		return "noko storage s3 is not supported on this system."
	case .Memory:
		return "Out of memory."
	case .Store_Uncertain:
		return "The account may or may not have been changed. Check with: noko storage s3 accounts, before you try again."
	case .Saved_Unreported:
		return "The account was changed, but the result could not be written. Check with: noko storage s3 accounts"
	}
	return "Failure."
}
