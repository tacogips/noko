package localweb

import "core:unicode/utf8"

// What one fresh read of the selected inventory scope established.
Inventory :: enum u8 {
	Proven_Empty,
	Present, // data this host cannot decode
	Unreadable, // missing, unsafe or failed read
}

Reply :: struct {
	status:   int,
	body:     string,
	no_store: bool,
}

PROFILE_MAX :: 64
BOOTSTRAP_BUF :: 1024
RECORD_BUF :: 256
RECORD_MAX :: 16 * 1024
TOKEN_BYTES :: 64
LOOPBACK_HOST :: "127.0.0.1"

valid_utf8 :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}

// One safe path component.
profile_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > PROFILE_MAX || name[0] == '.' || name[0] == '-' {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-', '.':
		case: return false
		}
	}
	return true
}

// Fixed replies. Bootstrap needs live values from bootstrap_decide and
// bootstrap_body.
reply_for :: proc(action: Action, inventory: Inventory) -> Reply {
	switch action {
	case .Health:
		return {200, `{"serviceName":"noko"}`, false}
	case .Overview:
		switch inventory {
		case .Proven_Empty:
			return {200, `{"activeInstances":0,"instances":0,"serviceName":"noko"}`, true}
		case .Present, .Unreadable:
			return {503, `{"error":"unavailable","serviceName":"noko"}`, true}
		}
	case .Bootstrap:
		return {200, "", true}
	case .Unknown_Api:
		return {404, `{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}`, true}
	case .Auth_Unavailable:
		return {503, `{"error":{"code":"service_unavailable","message":"service_unavailable"}}`, true}
	case .Unknown_Auth:
		return {404, `{"error":{"code":"not_found","message":"not_found"}}`, true}
	case .Not_Found:
		return {404, `{"error":"not_found"}`, true}
	}
	return {500, `{"error":"internal"}`, true}
}
