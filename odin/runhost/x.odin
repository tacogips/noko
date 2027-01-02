package runhost

import fp "../flowplan"
import auth "../connectors/auth"
import x "../connectors/x/spec"

@(private)
x_hex :: proc(text: string, length: int) -> bool {
	if len(text) != length {return false}
	nonzero := false
	for c in transmute([]u8)text {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
		nonzero = nonzero || c != '0'
	}
	return nonzero
}

// The primary operation and account come from the registered literal node.
// Every secondary or file right outside the row's inventory is rejected.
x_workflow_rights :: proc(view: fp.X_View, grant: ^X_Grant, preview: bool) -> bool {
	operands := view.operands
	if grant == nil || view.version != x.VERSION || fp.x_workflow_row(view.operation).id == 0 ||
	   !auth.valid_name(view.account) || view.account != grant.account || view.operation != grant.operation ||
	   view.operands.id != view.operation || view.choices != grant.choices ||
	   (view.choices != {} && !x.choices_valid(view.operation, view.choices)) {return false}
	required := x.primary_right(&operands)
	if required == {} || (grant.primary != required &&
	   !(grant.primary == {} && view.operation <= .publish_article && required == x.operation_right(view.operation))) {return false}
	r := grant.rights
	if r.x_origin != "" || r.x_credential != "" {return false}
	if r.headers != {} || r.body != {} || r.paid || int(r.related_count) > len(r.related) ||
	   int(r.read.count) > len(r.read.paths) || int(r.create.count) > len(r.create.paths) {return false}
	needs, valid := x.rights_for(&operands)
	if !valid {return false}
	if len(view.memory) != 0 {
		if view.operation != .posts && view.operation != .search_posts && view.operation != .following_timeline {return false}
		needs.related[0], needs.count = x.secondary_right(.Memory_Read), 1
	}
	status_reader := operands.attachments != nil || view.operation == .finalize_media_upload && r.reader_account != ""
	if view.operation == .finalize_media_upload && status_reader {needs.related[0], needs.count = x.secondary_right(.Media_Status), 1}
	reader := needs.actor.name
	if status_reader {reader = x.secondary_right(.Media_Status).name}
	if reader != "" {
		if !auth.valid_name(r.reader_account) || r.reader_account == view.account || r.reader_grant != reader {return false}
	} else if r.reader_account != "" || r.reader_grant != "" {return false}
	if int(r.related_count)+int(status_reader) != int(needs.count) {return false}
	for supplied, i in r.related {
		if i >= int(r.related_count) {
			if supplied != {} {return false}
			continue
		}
		right := x.resolve_right(supplied.operation)
		matches := false
		for expected in needs.related[:needs.count] {if right == expected {matches = true; break}}
		if !matches || right == x.secondary_right(.Media_Status) || !auth.valid_name(supplied.account) {return false}
		for prior in r.related[:i] {if prior.operation == supplied.operation {return false}}
		legacy := status_reader && view.choices.credential == .OAuth1 && view.operation <= .quote_post
		if supplied.account != view.account && !legacy {return false}
	}
	if !x_workflow_files(view, r) {return false}
	if grant.approval.assertions != {} {return false}
	if !x.needs_approval(&operands) {return !preview && grant.approval == {}}
	if preview {return grant.approval == {}}
	return x_hex(grant.approval.apply, 32) && x_hex(grant.approval.confirm, 64)
}

@(private)
x_workflow_files :: proc(view: fp.X_View, rights: Social_Rights) -> bool {
	for list in ([2]Social_File_Grants{rights.read, rights.create}) {
		for path, i in list.paths {
			if i >= int(list.count) {
				if path != "" {return false}
				continue
			}
			if !x.absolute_input_path(path) {return false}
			for j in 0..<i {if list.paths[j] == path {return false}}
		}
	}
	o := view.operands
	count := 0
	for ref in view.memory {
		if !x.file_ref_valid(ref, 80_000) || !x.absolute_input_path(ref.path) ||
		   count >= int(rights.read.count) || rights.read.paths[count] != ref.path {return false}
		count += 1
	}
	if view.operation == .send_encrypted_chat_message {
		ref := view.protected_input
		if !x.file_ref_valid(ref, x.MAX_DOCUMENT) || !x.absolute_input_path(ref.path) ||
		   rights.read.count == 0 || rights.read.paths[0] != ref.path {return false}
		count += 1
	} else if view.protected_input != {} {return false}
	for attachment in o.attachments {
		if count >= int(rights.read.count) || rights.read.paths[count] != attachment.ref.path {return false}
		count += 1
	}
	if ref, found := x.value(&o, "filePath").(x.File_Ref); found {
		if count >= int(rights.read.count) || rights.read.paths[count] != ref.path {return false}
		count += 1
	}
	if ref, found := o.local.source.(x.File_Ref); found {
		if count >= int(rights.read.count) || rights.read.paths[count] != ref.path {return false}
		count += 1
	}
	if view.operation == .digest {
		action, _ := o.local.mode.(x.Digest_Action)
		if view.output != "" {return false}
		if action == .Read_State {return int(rights.read.count) == count+1 && rights.create.count == 0}
		if action == .Persist_State {
			return int(rights.read.count) == count+1 && rights.create.count == 1 &&
			       rights.read.paths[count] == rights.create.paths[0]
		}
	}
	if view.operation == .collect {
		if view.output != "" {return false}
		mode, _ := o.local.mode.(x.Collect_Input_Mode)
		caches := int(mode.user_cache)+int(mode.usage_cache)
		if int(rights.read.count) != count+caches || int(rights.create.count) != caches {return false}
		for i in 0..<caches {if rights.create.paths[i] != rights.read.paths[count+i] {return false}}
		return true
	}
	if int(rights.read.count) != count {return false}
	is_stream := x.get(view.operation).effect == .Stream
	payload := false
	for field in o.select_fields.fields[:o.select_fields.count] {if field == "payload" {payload = true}}
	for field in o.projection.fields {if field.parent == 0 && field.field == "payload" {payload = true}}
	if is_stream || payload {
		return x.absolute_input_path(view.output) && rights.create.count == 1 && rights.create.paths[0] == view.output
	}
	return view.output == "" && rights.create.count == 0
}
