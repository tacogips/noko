package sessionhandover

// Deterministic rendering of one committed pending request.

import wb "../workboard"
import "core:fmt"
import "core:strings"

// Everything a report needs. The reason is borrowed.
View :: struct {
	request: wb.Request_ID,
	task:    wb.Task_ID,
	attempt: u64,
	reason:  string,
	sinks:   wb.Sinks,
	at:      u64,
}

REQUEST_PREFIX :: "handover-request-"

// Historical spellings in historical order.
@(private)
sink_names := [wb.Sink]string {
	.Command = "command",
	.File    = "file",
	.Git_Ref = "gitRef",
	.Store   = "store",
}

write_request_id :: proc(b: ^strings.Builder, id: wb.Request_ID) {
	strings.write_string(b, REQUEST_PREFIX)
	for byte_ in id {fmt.sbprintf(b, "%02x", byte_)}
}

// UTC RFC3339 of a positive Unix second.
write_utc :: proc(b: ^strings.Builder, seconds: u64) {
	days, rest := seconds / 86400, seconds % 86400
	z := days + 719468
	era := z / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	month := mp < 10 ? mp + 3 : mp - 9
	year := yoe + era * 400 + (month <= 2 ? 1 : 0)
	fmt.sbprintf(b, "%04d-%02d-%02dT%02d:%02d:%02dZ", year, month, day, rest / 3600, rest % 3600 / 60, rest % 60)
}

// JSON string escaping that also hides terminal and direction controls.
@(private)
write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for r in s {
		switch {
		case r == '"': strings.write_string(b, `\"`)
		case r == '\\': strings.write_string(b, `\\`)
		case r == '\n': strings.write_string(b, `\n`)
		case r == '\r': strings.write_string(b, `\r`)
		case r == '\t': strings.write_string(b, `\t`)
		case r < 0x20 || (r >= 0x7f && r <= 0x9f) || (r >= 0x2028 && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069):
			fmt.sbprintf(b, `\u%04x`, int(r))
		case: strings.write_rune(b, r)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_sinks :: proc(b: ^strings.Builder, sinks: wb.Sinks, quoted: bool) {
	strings.write_byte(b, '[')
	first := true
	for sink in wb.Sink {
		if sink not_in sinks {continue}
		if !first {strings.write_byte(b, ',')}
		first = false
		if quoted {
			write_quoted(b, sink_names[sink])
		} else {
			strings.write_string(b, sink_names[sink])
		}
	}
	strings.write_byte(b, ']')
}

render :: proc(b: ^strings.Builder, v: View, text: bool) {
	if text {
		strings.write_string(b, "pending requestId=")
		write_request_id(b, v.request)
		fmt.sbprintf(b, " taskId=%d attemptId=%d reason=", u64(v.task), v.attempt)
		write_quoted(b, v.reason)
		strings.write_string(b, " immediate=false target=null sinks=")
		write_sinks(b, v.sinks, false)
		strings.write_string(b, " requestedAt=")
		write_utc(b, v.at)
		strings.write_byte(b, '\n')
		return
	}
	strings.write_string(b, `{"requestId":"`)
	write_request_id(b, v.request)
	fmt.sbprintf(b, `","taskId":"%d","attemptId":"%d","reason":`, u64(v.task), v.attempt)
	write_quoted(b, v.reason)
	strings.write_string(b, `,"immediate":false,"target":null,"sinks":`)
	write_sinks(b, v.sinks, true)
	strings.write_string(b, `,"requestedAt":"`)
	write_utc(b, v.at)
	strings.write_string(b, "\"}\n")
}
