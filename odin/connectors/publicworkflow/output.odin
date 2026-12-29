package publicworkflow

import "core:encoding/json"
import "core:mem"
import "core:io"
import "core:strings"
import "core:time"
import fp "../../flowplan"
import secret "../secret"
import transport "../transport"

Result :: enum u8 {Failed, Ok, Stopped}

Authority :: struct {
	ctx: rawptr,
	live: proc(ctx: rawptr) -> bool,
	host: proc(ctx: rawptr, name: string) -> bool,
	cancel: ^transport.Cancel,
	deadline: time.Tick,
}

Credential_Host :: struct {
	ctx: rawptr,
	lookup: proc(ctx: rawptr, handle: fp.Public_Credential, a: mem.Allocator) -> secret.Secret,
	model: string,
	approved: bit_set[fp.Public_Credential; u8],
}

@(private)
alive :: proc(rights: Authority) -> bool {
	return rights.live != nil && rights.live(rights.ctx) && time.tick_diff(time.tick_now(), rights.deadline) > 0
}

@(private)
Json_Output :: struct {bytes: []u8, used: int}

@(private)
json_write :: proc(ctx: rawptr, mode: io.Stream_Mode, data: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
	if mode != .Write {return 0, .Unsupported}
	buffer := (^Json_Output)(ctx)
	if len(data) > len(buffer.bytes)-buffer.used {return 0, .Short_Write}
	buffer.used += copy(buffer.bytes[buffer.used:], data)
	return i64(len(data)), .None
}

@(private)
encode_json :: proc(value: any, dst: []u8) -> (int, bool) {
	buffer := Json_Output{bytes = dst}
	if json.marshal_to_writer({json_write, &buffer}, value) != nil || buffer.used == 0 {
		return 0, false
	}
	return buffer.used, true
}

@(private)
publish :: proc(value: any, rights: Authority, dst: []u8, secrets: []secret.Secret = nil) -> (int, Result) {
	if !alive(rights) {return 0, .Stopped}
	n, ok := encode_json(value, dst)
	if !ok {return 0, .Failed}
	for token in secrets {
		if token != nil && strings.contains(string(dst[:n]), secret.expose(token)) {return 0, .Failed}
	}
	if !alive(rights) {return 0, .Stopped}
	return n, .Ok
}
