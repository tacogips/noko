package main

import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import sm "../../servicemanifest"
import "core:crypto/sha2"
import "core:strings"

SERVICE_CHILD_ID :: "shared/command/list"
SERVICE_CHILD_VERSION :: "1.0.0"
SERVICE_CHILD_HANDLER :: "darwin-list-v1"
SERVICE_CHILD_USAGE :: "usage: noko service child inspect --root DIR --profile reader --id shared/command/list\n" +
	"       noko service child invoke --root DIR --profile reader --id shared/command/list --selection HEX --authorize-read\n"

@(private)
Service_Child_Options :: struct {
	root, profile, id: string,
	invoke, authorized: bool,
	selection: sm.Digest,
}

@(private)
service_child_hex :: proc(value: sm.Digest, out: ^[64]byte) -> string {
	digits := "0123456789abcdef"
	for byte, i in value {
		out[2*i] = digits[byte >> 4]
		out[2*i+1] = digits[byte & 15]
	}
	return string(out[:])
}

@(private)
service_child_nibble :: proc(ch: byte) -> (byte, bool) {
	switch ch {
	case '0' ..= '9': return ch - '0', true
	case 'a' ..= 'f': return ch - 'a' + 10, true
	}
	return 0, false
}

@(private)
service_child_digest :: proc(text: string) -> (sm.Digest, bool) {
	if len(text) != 64 {return {}, false}
	out: sm.Digest
	for i in 0 ..< len(out) {
		hi, a := service_child_nibble(text[2*i])
		lo, b := service_child_nibble(text[2*i+1])
		if !a || !b {return {}, false}
		out[i] = hi << 4 | lo
	}
	return out, true
}

@(private)
service_child_parse :: proc(args: []string) -> (Service_Child_Options, bool) {
	if len(args) == 0 || (args[0] != "inspect" && args[0] != "invoke") {return {}, false}
	out := Service_Child_Options{invoke = args[0] == "invoke"}
	seen_selection := false
	i := 1
	for i < len(args) {
		flag := args[i]
		i += 1
		if flag == "--authorize-read" {
			if !out.invoke || out.authorized {return {}, false}
			out.authorized = true
			continue
		}
		if i == len(args) {return {}, false}
		value := args[i]
		i += 1
		if value == "" || strings.has_prefix(value, "--") {return {}, false}
		switch flag {
		case "--root":
			if out.root != "" || !service_root_clean_ok(value) {return {}, false}
			out.root = value
		case "--profile":
			if out.profile != "" {return {}, false}
			if _, ok := sm.profile_ceiling(value); !ok {return {}, false}
			out.profile = value
		case "--id":
			if out.id != "" || len(value) > 2 * sm.MAX_NAME + 9 {return {}, false}
			out.id = value
		case "--selection":
			if !out.invoke || seen_selection {return {}, false}
			ok: bool
			out.selection, ok = service_child_digest(value)
			if !ok {return {}, false}
			seen_selection = true
		case:
			return {}, false
		}
	}
	return out, out.root != "" && out.profile != "" && out.id != "" && (out.invoke == seen_selection)
}

service_child_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	help_args := args
	if len(args) == 2 && (args[0] == "inspect" || args[0] == "invoke") {help_args = args[1:]}
	if len(help_args) == 1 && (help_args[0] == "--help" || help_args[0] == "-h") {
		return help_write(SERVICE_CHILD_USAGE)
	}
	opts, ok := service_child_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, SERVICE_CHILD_USAGE)
		return 2
	}
	if _, granted := service_child_ceiling(opts); !granted {return service_refuse("denied")}
	if opts.id != SERVICE_CHILD_ID {return service_refuse("unavailable")}
	return service_child_platform(opts)
}

@(private)
service_child_ceiling :: proc(opts: Service_Child_Options) -> (sm.Scopes, bool) {
	ceiling, valid := sm.profile_ceiling(opts.profile)
	return ceiling, valid && .Discover in ceiling && .Read in ceiling && (!opts.invoke || opts.authorized)
}

@(private)
service_child_hash :: proc(bytes: []byte) -> (digest: sm.Digest) {
	state: sha2.Context_256
	sha2.init_256(&state)
	sha2.update(&state, bytes)
	sha2.final(&state, digest[:])
	return
}

@(private)
service_child_u64 :: proc(buffer: []byte, value: u64) {
	for i in 0 ..< 8 {buffer[i] = byte(value >> (8 * uint(i)))}
}

@(private)
service_child_selection :: proc(
	selection: sm.Selection, profile: string, device, inode: u64,
	pkg, local: string, approved, entry: sm.Digest,
) -> (digest: sm.Digest) {
	state: sha2.Context_256
	sha2.init_256(&state)
	length: [8]byte
	identity: [16]byte
	service_child_u64(identity[:8], device)
	service_child_u64(identity[8:], inode)
	commitment, approval, payload := selection.commitment, approved, entry
	for field in ([]string{
		"noko-service-child-selection-v1", string(commitment[:]), profile,
		string(identity[:8]), string(identity[8:]), pkg, local, SERVICE_CHILD_HANDLER,
		string(approval[:]), string(payload[:]),
	}) {
		service_child_u64(length[:], u64(len(field)))
		sha2.update(&state, length[:])
		sha2.update(&state, transmute([]byte)field)
	}
	sha2.final(&state, digest[:])
	return
}
