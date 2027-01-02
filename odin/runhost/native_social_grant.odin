package runhost

import "core:strings"
import "core:unicode/utf8"
import fp "../flowplan"
import x "../connectors/x/spec"
import youtube "../connectors/youtube/spec"
import thread "../connectors/thread/spec"
import instagram "../connectors/instagram/spec"
import tiktokbusiness "../connectors/tiktokbusiness/spec"
import googlemarketing "../connectors/googlemarketing/spec"
import googleanalytics "../connectors/googleanalytics/spec"
import metamarketing "../connectors/metamarketing/spec"

@(private)
Social_Grant_View :: struct {
	op: fp.Native_Op,
	id: u16,
	account: string,
	rights: Social_Rights,
	approval: Social_Approval,
	x_primary: x.Right,
	x_choices: x.Choices,
}

@(private)
social_grant_view :: proc(g: ^Service_Grant) -> Social_Grant_View {
	if g == nil {return {}}
	#partial switch v in g^ {
	case X_Grant: return {.X, u16(v.operation), v.account, v.rights, v.approval, v.primary, v.choices}
	case YouTube_Grant: return {.YouTube, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	case Thread_Grant: return {.Thread, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	case Instagram_Grant: return {.Instagram, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	case TikTok_Business_Grant: return {.TikTok_Business, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	case Google_Marketing_Grant: return {.Google_Marketing, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	case Google_Analytics_Grant: return {.Google_Analytics, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	case Meta_Marketing_Grant: return {.Meta_Marketing, u16(v.operation), v.account, v.rights, v.approval, {}, {}}
	}
	return {}
}

@(private)
social_select_grant :: proc(qualified, account: string, rights: Social_Rights, approval: Social_Approval, preview: bool) -> (Service_Grant, bool) {
	if qualified == "x.rules.validate" {
		if preview || approval != {} {return nil, false}
		grant, ok := social_make_grant(.X, fp.x_workflow_row(.update_stream_rules), account, rights, approval, false)
		if !ok {return nil, false}
		typed := grant.(X_Grant)
		typed.primary = x.secondary_right(.Rules_Validate)
		return typed, true
	}
	op := fp.native_social_family(qualified)
	row := fp.native_social_lookup(qualified)
	return social_make_grant(op, row, account, rights, approval, preview)
}

@(private)
social_make_grant :: proc(op: fp.Native_Op, row: fp.Social_Row, account: string, rights: Social_Rights,
                         approval: Social_Approval, preview: bool) -> (Service_Grant, bool) {
	r := rights
	choices: x.Choices
	primary: x.Right
	if op == .X {
		origin, credential: Maybe(string)
		if r.x_origin != "" {origin = r.x_origin}
		if r.x_credential != "" {credential = r.x_credential}
		ok: bool
		choices, ok = x.decode_choices(x.ID(row.id), origin, credential)
		if !ok {return nil, false}
		if !choices.has_origin && !choices.has_credential {choices = {}}
		r.x_origin, r.x_credential = "", ""
		primary = x.operation_right(x.ID(row.id))
	}
	if !social_grant_valid({op, row.id, account, r, approval, primary, choices}, preview) {return nil, false}
	#partial switch op {
	case .X: return X_Grant{operation = x.ID(row.id), account = account, rights = r, approval = approval,
		primary = primary, choices = choices}, true
	case .YouTube: return YouTube_Grant{youtube.ID(row.id), account, rights, approval}, true
	case .Thread: return Thread_Grant{thread.ID(row.id), account, rights, approval}, true
	case .Instagram: return Instagram_Grant{instagram.ID(row.id), account, rights, approval}, true
	case .TikTok_Business: return TikTok_Business_Grant{tiktokbusiness.ID(row.id), account, rights, approval}, true
	case .Google_Marketing: return Google_Marketing_Grant{googlemarketing.ID(row.id), account, rights, approval}, true
	case .Google_Analytics: return Google_Analytics_Grant{googleanalytics.ID(row.id), account, rights, approval}, true
	case .Meta_Marketing: return Meta_Marketing_Grant{metamarketing.ID(row.id), account, rights, approval}, true
	}
	return nil, false
}

// The typed grant must match the source AND the family's exact rights validator.
// This check is repeated for direct typed callers and before worker dispatch.
native_social_grant_matches :: proc(g: ^Service_Grant, op: fp.Native_Op, view: fp.Native_View, preview: bool) -> bool {
	selected := social_grant_view(g)
	if selected.op != op || !fp.native_social_matches(op, view) || !social_grant_valid(selected, preview) {return false}
	_, _, id, account := fp.native_social_identity(view)
	if selected.id != id || selected.account != account {return false}
	checked := g^
	valid := false
	#partial switch v in view {
	case fp.X_View: valid = x_workflow_rights(v, &checked.(X_Grant), preview)
	case fp.YouTube_View: valid = youtube_workflow_rights(v, &checked.(YouTube_Grant), preview)
	case fp.Thread_View: valid = thread_workflow_rights(v, &checked.(Thread_Grant), preview)
	case fp.Instagram_View: valid = instagram_workflow_rights(v, &checked.(Instagram_Grant), preview)
	case fp.TikTok_Business_View: valid = tiktokbusiness_workflow_rights(v, &checked.(TikTok_Business_Grant), preview)
	case fp.Google_Marketing_View: valid = googlemarketing_workflow_rights(v, &checked.(Google_Marketing_Grant), preview)
	case fp.Google_Analytics_View: valid = googleanalytics_workflow_rights(v, &checked.(Google_Analytics_Grant), preview)
	case fp.Meta_Marketing_View: valid = metamarketing_workflow_rights(v, &checked.(Meta_Marketing_Grant), preview)
	}
	return valid && checked == g^
}

@(private)
social_grant_valid :: proc(g: Social_Grant_View, preview: bool) -> bool {
	row := fp.native_social_row(g.op, g.id)
	if row.id == 0 || fp.native_social_local_lookup(g.op, row.name) != row || !fp.social_account_name(g.account) {return false}
	if row.approval == .Invalid {return false}
	if preview {
		if row.approval == .None || g.approval != {} {return false}
	} else {
		required := row.approval == .Required || row.approval == .By_Operands &&
		            (g.approval.apply != "" || g.approval.confirm != "")
		if !native_approval_fields(required, g.approval.apply, g.approval.confirm) ||
		   (!required && g.approval.assertions != {}) {return false}
		if g.op == .X && (g.approval.assertions != {} ||
		   required && (!x_hex(g.approval.apply, 32) || !x_hex(g.approval.confirm, 64))) {return false}
	}
	if g.op == .X {
		if g.x_choices != {} && !x.choices_valid(x.ID(g.id), g.x_choices) {return false}
		if g.x_primary != {} && g.x_primary != x.operation_right(x.ID(g.id)) &&
		   !(x.ID(g.id) == .update_stream_rules && g.x_primary == x.secondary_right(.Rules_Validate) &&
		     !preview && g.approval == {}) {return false}
	} else if g.x_primary != {} || g.x_choices != {} {return false}
	a := g.approval.assertions
	for field in ([9]string{a.id, a.path, a.status, a.account, a.name, a.customer_id, a.resource_name,
	                          a.manager_customer_id, a.client_customer_id}) {
		if field != "" && !social_option_text(field) {return false}
	}
	r := g.rights
	if r.x_origin != "" || r.x_credential != "" {return false}
	if (r.reader_account == "") != (r.reader_grant == "") {return false}
	// An Instagram upload continuation needs a separate status grant for
	// its predecessor, using the original writer alias and upload right.
	upload_predecessor := g.op == .Instagram && instagram.ID(g.id) == .Upload
	if r.reader_account != "" && (!fp.social_account_name(r.reader_account) ||
	   !social_local_right(r.reader_grant) ||
	   (r.reader_account == g.account && r.reader_grant == row.name && !upload_predecessor)) {return false}
	if int(r.related_count) > len(r.related) {return false}
	for item, i in r.related {
		if i >= int(r.related_count) {
			if item != {} {return false}
			continue
		}
		if !fp.social_account_name(item.account) || !social_local_right(item.operation) ||
		   (item.account == g.account && item.operation == row.name) ||
		   (item.account == r.reader_account && item.operation == r.reader_grant) {return false}
		for prior in r.related[:i] {
			if prior == item {return false}
		}
	}
	for files, field in ([4]Social_File_Grants{r.read, r.create, r.headers, r.body}) {
		if int(files.count) > len(files.paths) {return false}
		for path, i in files.paths {
			if i >= int(files.count) {
				if path != "" {return false}
				continue
			}
			valid := fp.social_file_path(path)
			if g.op == .Meta_Marketing && metamarketing.ID(g.id) == .Plan_Apply && field == 0 {
				valid = metamarketing.relative_path(path)
			}
			if g.op == .Instagram && (field == 0 || field == 3) {
				valid = instagram.relative_path(path)
			}
			if field == 0 {
				#partial switch g.op {
				case .YouTube: valid = youtube.file_valid({path = path}, max(u64))
				case .TikTok_Business:
					if tiktokbusiness.ID(g.id) == .Reports_Integrated {valid = tiktokbusiness.file_path(path)}
				}
			}
			if !valid {return false}
			for prior in 0..<i {
				if files.paths[prior] == path {return false}
			}
		}
	}
	return true
}

@(private)
social_local_right :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 512 || strings.has_suffix(text, ".") ||
	   fp.native_social_family(text) != .Invalid {return false}
	remaining := text
	for component in strings.split_iterator(&remaining, ".") {
		if component == "" {return false}
		for c in transmute([]u8)component {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {return false}
		}
	}
	return true
}

@(private)
social_option_text :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 4096 || strings.has_prefix(value, "--") || !utf8.valid_string(value) {return false}
	for c in transmute([]u8)value {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

// Scan for the closed family marker before legacy bounded option buffers.
@(private)
social_tail_selected :: proc(tail: []string) -> bool {
	for i in 0..<len(tail)-1 {
		if tail[i] != "--connector-grant" {continue}
		name, _, _ := strings.partition(tail[i+1], "@")
		if fp.native_social_family(name) != .Invalid {return true}
	}
	return false
}

@(private)
social_set_text :: proc(dst: ^string, value: string) -> bool {
	if dst^ != "" || !social_option_text(value) {return false}
	dst^ = value
	return true
}

@(private)
social_add_file :: proc(files: ^Social_File_Grants, path: string) -> bool {
	// The completed selector checks the path against the family and right.
	if int(files.count) >= len(files.paths) || !social_option_text(path) {return false}
	for prior in files.paths[:files.count] {
		if prior == path {return false}
	}
	files.paths[files.count] = path
	files.count += 1
	return true
}

// Names here use the standalone spelling. The caller removes the exact
// connector prefix on workflow routes.
@(private)
social_right_option :: proc(r: ^Social_Rights, flag, value: string) -> bool {
	switch flag {
	case "origin": return social_set_text(&r.x_origin, value)
	case "credential": return social_set_text(&r.x_credential, value)
	case "read-grant": return social_add_file(&r.read, value)
	case "create-grant": return social_add_file(&r.create, value)
	case "headers-grant": return social_add_file(&r.headers, value)
	case "body-grant": return social_add_file(&r.body, value)
	case "reader-account": return social_set_text(&r.reader_account, value)
	case "reader-grant": return social_set_text(&r.reader_grant, value)
	case "related-grant":
		operation, sep, account := strings.partition(value, "@")
		if sep == "" || !social_option_text(operation) || !fp.social_account_name(account) ||
		   int(r.related_count) >= len(r.related) {return false}
		entry := Social_Related_Grant{operation, account}
		for previous in r.related[:r.related_count] {
			if previous == entry {return false}
		}
		r.related[r.related_count] = entry
		r.related_count += 1
		return true
	}
	return false
}

@(private)
social_assertion_option :: proc(a: ^Social_Assertions, flag, value: string) -> bool {
	switch flag {
	case "--connector-confirm-id": return social_set_text(&a.id, value)
	case "--connector-confirm-path": return social_set_text(&a.path, value)
	case "--connector-confirm-status": return social_set_text(&a.status, value)
	case "--connector-confirm-account": return social_set_text(&a.account, value)
	case "--connector-confirm-name": return social_set_text(&a.name, value)
	case "--connector-confirm-customer-id": return social_set_text(&a.customer_id, value)
	case "--connector-confirm-resource-name": return social_set_text(&a.resource_name, value)
	case "--connector-confirm-manager-customer-id": return social_set_text(&a.manager_customer_id, value)
	case "--connector-confirm-client-customer-id": return social_set_text(&a.client_customer_id, value)
	}
	return false
}
