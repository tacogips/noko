// Replays traces of odin/connectors/calendar/change.qnt through change_next.
// The loop around it (waits, renewal, cancel) is only tracked here;
// tests/calendar checks it over TLS.
//
// usage: replay <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import calendar ".."

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

evidence :: proc(answer, where_: string) -> calendar.Evidence {
	switch answer {
	case "unreached":            return {kind = .Not_Sent, transient = true}
	case "unsent":               return {kind = .Not_Sent}
	case "ok":                   return {kind = .Answered, status = 200, readable = true, retry_after = -1}
	case "ok_unread":            return {kind = .Answered, status = 200, retry_after = -1}
	case "error_done", "error_not": return {kind = .Answered, status = 503, readable = true, retry_after = -1}
	case "lost_done", "lost_not": return {kind = .Lost}
	case "limited":              return {kind = .Answered, status = 429, readable = true, retry_after = -1}
	case "limited_long":         return {kind = .Answered, status = 403, readable = true, rate_limited = true, retry_after = 61}
	case "limited_unread":       return {kind = .Answered, status = 429, retry_after = -1}
	case "unauthorized":         return {kind = .Answered, status = 401, readable = true, retry_after = -1}
	case "refused":              return {kind = .Answered, status = 404, readable = true, retry_after = -1}
	}
	fail(where_, "unknown answer %q", answer)
}

OUTCOMES := [calendar.Outcome]string {
	.Unknown        = "unknown",
	.Applied        = "applied",
	.Applied_Unread = "applied_unread",
	.Refused        = "refused",
	.Rate_Limited   = "rate_limited",
	.Not_Sent       = "not_sent",
	.Unauthorized   = "unauthorized",
}

// The wait before the first, second and third retry, written by hand.
WAITS := [4]i64{0, 500, 1000, 2000}

integer :: proc(v: json.Value, where_: string) -> int {
	o, ok := v.(json.Object)
	if !ok {fail(where_, "not an integer")}
	text, sok := o["#bigint"].(json.String)
	n, pok := strconv.parse_int(text)
	if !sok || !pok {fail(where_, "not an integer")}
	return n
}

text_of :: proc(v: json.Value, where_: string) -> string {
	s, ok := v.(json.String)
	if !ok {fail(where_, "not a string")}
	return s
}

main :: proc() {
	if len(os.args) < 2 {fail("usage", "replay <trace>...")}
	steps := 0
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		value, jerr := json.parse(data, .JSON, true)
		if err != nil || jerr != .None {fail(path, "cannot read the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		c: calendar.Change
		phase, outcome := "sending", ""
		for item, n in states {
			state, _ := item.(json.Object)
			action, _ := state["lastAction"].(json.Object)
			where_ := fmt.tprintf("%s step %d", path, n)
			name := text_of(action["name"], where_)
			if n == 0 {
				if name != "init" {fail(where_, "first state is not init")}
			} else {
				steps += 1
				switch name {
				case "answer":
					step := calendar.change_next(&c, evidence(text_of(action["arg"], where_), where_))
					outcome = ""
					switch step.kind {
					case .Wait:
						phase = "waiting"
						if c.retries < 1 || c.retries > 3 || step.wait_ms != WAITS[c.retries] {
							fail(where_, "wait %d ms at retry %d", step.wait_ms, c.retries)
						}
					case .Renew:
						phase = "renewing"
					case .Done:
						phase, outcome = "done", OUTCOMES[step.outcome]
					}
				case "tick", "renew":
					phase = "sending"
				case "cancel":
					phase, outcome = "done", "cancelled"
				case "renew_failed":
					phase, outcome = "done", "signed_out"
				case "rest":
				case:
					fail(where_, "unknown action %q", name)
				}
			}
			if want := text_of(state["phase"], where_); want != phase {fail(where_, "phase %s, model %s", phase, want)}
			if want := text_of(state["outcome"], where_); want != outcome {fail(where_, "outcome %q, model %q", outcome, want)}
			if want := integer(state["retries"], where_); want != c.retries {fail(where_, "retries %d, model %d", c.retries, want)}
			renewed, bok := state["renewed"].(json.Boolean)
			if !bok || renewed != c.renewed {fail(where_, "renewed %v does not match", c.renewed)}
		}
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 1, steps)
}
