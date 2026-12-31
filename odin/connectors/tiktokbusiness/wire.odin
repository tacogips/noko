package tiktokbusiness

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:time"
import "core:strings"
import "core:crypto/hash"
import spec "spec"
import fx "../soceffects"
import sec "../secret"
import tr "../transport"

@(private)
Buffer :: struct {data: []u8, n: int, failed: bool}

@(private)
add :: proc(b: ^Buffer, text: string) {
	if b.failed || len(text) > len(b.data)-b.n {b.failed = true; return}
	b.n += copy(b.data[b.n:], text)
}

@(private)
contents :: proc(b: ^Buffer) -> string {return string(b.data[:b.n])}

@(private)
encode :: proc(b: ^Buffer, value: string) {
	hex := "0123456789ABCDEF"
	for i in 0..<len(value) {
		c := value[i]
		if c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' ||
		   c == '-' || c == '_' || c == '.' || c == '~' {
			tmp := [1]u8{c}
			add(b, string(tmp[:]))
		} else {
			tmp := [3]u8{'%', hex[c>>4], hex[c&15]}
			add(b, string(tmp[:]))
		}
	}
}

@(private)
param :: proc(b: ^Buffer, key, value: string) {
	add(b, "&" if strings.contains(contents(b), "?") else "?")
	add(b, key)
	add(b, "=")
	encode(b, value)
}

@(private)
text_list :: proc(buf: []u8, values: []string) -> (string, bool) {
	b := Buffer{data = buf}
	add(&b, "[")
	for value, i in values {
		if i != 0 {add(&b, ",")}
		add(&b, "\"")
		add(&b, value)
		add(&b, "\"")
	}
	add(&b, "]")
	return contents(&b), !b.failed
}

@(private)
wire_limits :: proc() -> tr.Limits {
	return {body = spec.BODY_LIMIT, error_body = 64*1024, connect = 10*time.Second,
		head = 30*time.Second, idle = 30*time.Second, total = 120*time.Second, attempts = 1}
}

@(private)
make_read_wire :: proc(id: spec.ID, operands: spec.Operands, token, app_secret: sec.Secret, app_id: string,
                       target: []u8, allocator: mem.Allocator) -> (fx.Wire, bool) {
	if spec.validate(id, operands) != .Ok {return {}, false}
	row := spec.get(id)
	b := Buffer{data = target}
	add(&b, row.path)
	wire := fx.Wire{method = .GET, authority = spec.HOST, limits = wire_limits(), transient_attempts = spec.ATTEMPTS,
		credential = tr.Credential{host = spec.HOST, header = "Access-Token", value = token}}
	paging: spec.Pagination
	list: spec.Campaigns
	scratch: [spec.ID_COUNT*(spec.ID_LIMIT+3)+2]u8
	#partial switch value in operands {
	case spec.Advertiser_List:
		if !spec.decimal_id(app_id) || app_secret == nil {return {}, false}
		param(&b, "app_id", app_id)
		param(&b, "secret", sec.expose(app_secret))
		if b.failed {return {}, false}
		var_ok: bool
		wire.sealed_target, var_ok = sec.make_secret(contents(&b), allocator)
		if !var_ok {return {}, false}
		wire.target = row.path
		return wire, true
	case spec.Advertiser_Get:
		ids := [1]string{value.advertiser}
		field, ok := text_list(scratch[:], ids[:])
		if !ok {return {}, false}
		param(&b, "advertiser_ids", field)
	case spec.Campaigns: list = value
	case spec.Adgroups: list = spec.Campaigns(value)
	case spec.Ads: list = spec.Campaigns(value)
	case spec.Report:
		report := value
		paging = report.page
		param(&b, "advertiser_id", report.advertiser)
		param(&b, "start_date", report.start_date)
		param(&b, "end_date", report.end_date)
		param(&b, "data_level", report.level)
		field, ok := text_list(scratch[:], report.dimensions[:report.dimension_count])
		if !ok {return {}, false}
		param(&b, "dimensions", field)
		field, ok = text_list(scratch[:], report.metrics[:report.metric_count])
		if !ok {return {}, false}
		param(&b, "metrics", field)
		param(&b, "report_type", "BASIC")
	case: return {}, false
	}
	if list.advertiser != "" {
		paging = list.page
		param(&b, "advertiser_id", list.advertiser)
		if list.selection.count != 0 {
			ids, ok := text_list(scratch[:], list.selection.ids[:list.selection.count])
			if !ok {return {}, false}
			filter: [len(scratch)+32]u8
			param(&b, "filtering", fmt.bprintf(filter[:], "{{\"%s\":%s}}", row.id_key, ids))
		}
	}
	if paging.page != 0 {
		p: [16]u8
		param(&b, "page", strconv.write_int(p[:], i64(paging.page), 10))
		param(&b, "page_size", strconv.write_int(p[:], i64(paging.size), 10))
	}
	if row.fields != "" {param(&b, "fields", row.fields)}
	wire.target = contents(&b)
	return wire, !b.failed
}

@(private)
post_headers := [1]fx.Field{{"Content-Type", "application/json"}}

@(private)
make_update_wire :: proc(id: spec.ID, operands: spec.Operands, token: sec.Secret, body: []u8) -> (fx.Wire, bool) {
	row := spec.get(id)
	if row.role != .Writer || spec.validate(id, operands) != .Ok || len(body) < 256 {return {}, false}
	input := update_value(operands)
	extra := ",\"allow_partial_success\":false" if id == .Adgroups_Status_Update else ""
	payload := fmt.bprintf(body, "{{\"advertiser_id\":\"%s\",\"operation_status\":\"%s\",\"%s\":[\"%s\"]%s}}",
		input.advertiser, input.status, row.id_key, input.resource, extra)
	return {method = .POST, authority = spec.HOST, target = row.path, body = transmute([]u8)payload,
		headers = post_headers[:], limits = wire_limits(), transient_attempts = spec.ATTEMPTS,
		credential = tr.Credential{host = spec.HOST, header = "Access-Token", value = token}}, true
}

@(private)
hash_bytes :: proc(bytes: []u8) -> fx.Digest {
	result: fx.Digest
	hash.hash(.SHA256, bytes, result[:])
	return result
}
