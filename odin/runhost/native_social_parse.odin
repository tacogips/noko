package runhost

import "core:strings"
import fp "../flowplan"
import fr "../flowrun"

// Called before any legacy selector consumes a token. The ordinary argv
// buffers cannot represent repeated file and operation permissions.
@(private)
parse_social_tail :: proc(req: ^Request, tail: []string) -> bool {
	if req.op != .Run && req.op != .Resume {return false}
	budget: [5]string
	n := 0
	steps, deadline := false, false
	for i := 0; i < len(tail); i += 1 {
		flag := tail[i]
		switch flag {
		case "--authorize-launch":
			if req.native.authorized {return false}
			req.native.authorized = true
			continue
		case "--allow-paid":
			if req.native.social.paid {return false}
			req.native.social.paid = true
			continue
		case "--connector-yes":
			if req.native.assertions.yes {return false}
			req.native.assertions.yes = true
			continue
		}
		if i+1 >= len(tail) {return false}
		value := tail[i+1]
		i += 1
		if !social_option_text(value) {return false}
		switch flag {
		case CATALOG_OPTION:
			coord, ok := catalog_token_parse(value)
			if req.op != .Run || req.has_snapshot || !ok {return false}
			req.has_snapshot, req.snapshot = true, coord
		case "--max-steps", "--deadline-ms":
			if req.op != .Run {return false}
			if flag == "--max-steps" {
				if steps {return false}
				steps = true
			} else {
				if deadline {return false}
				deadline = true
			}
			budget[n], budget[n+1] = flag, value
			n += 2
		case "--connector-grant":
			if !social_set_text(&req.native.connector, value) {return false}
		case "--connector-apply":
			if !social_set_text(&req.native.apply, value) {return false}
		case "--connector-confirm":
			if !social_set_text(&req.native.confirm, value) {return false}
		case:
			prefix :: "--connector-"
			if !strings.has_prefix(flag, prefix) ||
			   !social_right_option(&req.native.social, flag[len(prefix):], value) &&
			   !social_assertion_option(&req.native.assertions, flag, value) {return false}
		}
	}
	if !native_request_ok(req^) {return false}
	if req.op == .Run {
		budget[n] = "catalog-dummy"
		dec, code := fr.decide(budget[:n+1])
		if code != .None || dec.help {return false}
		req.max_steps, req.deadline_ms = dec.max_steps, dec.deadline_ms
	}
	return true
}

Social_Preview_Request :: struct {
	snapshot, step: string,
	grant: Service_Grant,
}

// Standalone args start with OP. The family uses this parser only when a
// snapshot or step flag claims the saved preview route.
native_social_preview_request :: proc(op: fp.Native_Op, args: []string) -> (Social_Preview_Request, bool) {
	if len(args) == 0 {return {}, false}
	row := fp.native_social_local_lookup(op, args[0])
	if row.id == 0 {return {}, false}
	request: Social_Preview_Request
	rights: Social_Rights
	account, grant: string
	plan := false
	for i := 1; i < len(args); i += 1 {
		flag := args[i]
		if flag == "--plan" {
			if plan {return {}, false}
			plan = true
			continue
		}
		if flag == "--allow-paid" {
			if rights.paid {return {}, false}
			rights.paid = true
			continue
		}
		if i+1 >= len(args) || !social_option_text(args[i+1]) {return {}, false}
		value := args[i+1]
		i += 1
		switch flag {
		case "--snapshot": if !social_set_text(&request.snapshot, value) {return {}, false}
		case "--step": if !social_set_text(&request.step, value) {return {}, false}
		case "--account": if !social_set_text(&account, value) {return {}, false}
		case "--grant": if !social_set_text(&grant, value) {return {}, false}
		case:
			if !strings.has_prefix(flag, "--") || !social_right_option(&rights, flag[2:], value) {return {}, false}
		}
	}
	if !plan || grant != row.name || !catalog_id_valid(request.step) {return {}, false}
	if _, ok := catalog_token_parse(request.snapshot); !ok {return {}, false}
	selected, ok := social_make_grant(op, row, account, rights, {}, true)
	if !ok {return {}, false}
	request.grant = selected
	return request, true
}
