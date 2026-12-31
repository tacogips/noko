package connector_googledocs

import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import spec "spec"
import review "../productivityreview"

// A validated path is still only a name. The Darwin file handles verify
// ownership and linkage before reading or publishing.
saved_path_valid :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > 1023 || path[0] != '/' ||
	   !utf8.valid_string(path) || strings.index_byte(path, 0) >= 0 {return false}
	part := path[1:]
	for {
		i := strings.index_byte(part, '/')
		leaf := part if i < 0 else part[:i]
		if leaf == "" || leaf == "." || leaf == ".." || len(leaf) > 255 {return false}
		if i < 0 {return true}
		part = part[i+1:]
	}
}

@(private)
SAVED_OPTIONS := [spec.Option]Option {
	.Invalid = .Account,
	.Document_Id = .Document_Id,
	.Spreadsheet_Id = .Spreadsheet_Id,
	.File_Id = .File_Id,
	.Drive_Id = .Drive_Id,
	.Permission_Id = .Permission_Id,
	.Comment_Id = .Comment_Id,
	.Reply_Id = .Reply_Id,
	.Revision_Id = .Revision_Id,
	.Metadata_Id = .Metadata_Id,
	.Range = .Range,
	.Include_Tabs = .Include_Tabs,
	.Suggestions = .Suggestions,
	.Input_File = .Input_File,
	.Query = .Query,
	.Page_Size = .Page_Size,
	.Page_Token = .Page_Token,
	.Page_All = .Page_All,
	.Max_Pages = .Max_Pages,
	.Mime_Type = .Mime_Type,
	.Max_Bytes = .Max_Bytes,
	.Output = .Output,
	.Overwrite = .Overwrite,
	.Value_Input = .Value_Input,
	.Add_Parents = .Add_Parents,
	.Remove_Parents = .Remove_Parents,
	.Title = .Title,
	.Name = .Name,
	.Parent_Id = .Parent_Id,
	.Destination = .Destination,
	.Content = .Content,
	.Action = .Action,
	.Type = .Type,
	.Role = .Role,
	.Email = .Email,
	.Domain = .Domain,
	.Keep_Forever = .Keep_Forever,
	.Publish = .Publish,
	.Text = .Text,
	.Json = .Json,
	.Json_File = .Json_File,
	.Json_Values = .Json_Values,
	.Values = .Values,
	.Major_Dimension = .Major_Dimension,
	.Sheet_Id = .Sheet_Id,
	.Input = .Input,
	.Confirm_Spreadsheet = .Confirm_Spreadsheet,
	.Confirm_Range = .Confirm_Range,
	.Confirm_Clear = .Confirm_Clear,
	.Confirm_File = .Confirm_File,
	.Confirm_Permission = .Confirm_Permission,
	.Confirm_Comment = .Confirm_Comment,
	.Confirm_Reply = .Confirm_Reply,
	.Confirm_Revision = .Confirm_Revision,
	.Acknowledge_Delete = .Acknowledge_Delete,
	.Acknowledge_Broad = .Acknowledge_Broad,
}

@(private)
saved_request_of :: proc(selection: spec.Selection) -> (Request, Status) {
	row := spec.identity(selection.operation)
	if selection.version != spec.VERSION || row.product == .Invalid {return {}, .Forbidden_Command}
	r := Request{max_bytes = DEFAULT_MAX_BYTES, max_pages = DEFAULT_MAX_PAGES}
	found := false
	for &command, op in COMMANDS {
		if command.id != row.suffix {continue}
		if (command.change != .None) != (row.effect == .Change) ||
		   (command.need.access == .Writer) != (row.role == .Writer) {return {}, .Forbidden_Command}
		switch row.product {
		case .Invalid: return {}, .Forbidden_Command
		case .Docs: if command.need.service != .Docs {return {}, .Forbidden_Command}
		case .Sheets: if command.need.service != .Sheets {return {}, .Forbidden_Command}
		case .Drive: if command.need.service != .Drive {return {}, .Forbidden_Command}
		}
		r.op, found = op, true
		break
	}
	if !found {return {}, .Forbidden_Command}
	if !accept_value(&r, .Account, selection.account) {return {}, .Invalid_Argument}
	r.values[.Account] = selection.account
	r.seen = {.Account}
	allowed, required := options_of(r.op)
	allowed -= EVERY + {.Expected_Modified, .Expected_Role}
	if len(selection.operands) > card(allowed) {return {}, .Invalid_Argument}
	for field in selection.operands {
		if field.option <= .Invalid || field.option > max(spec.Option) {return {}, .Invalid_Argument}
		o := SAVED_OPTIONS[field.option]
		if o not_in allowed || o in r.seen || field.flag != (o in FLAGS) {return {}, .Invalid_Argument}
		r.seen += {o}
		if field.flag {
			if field.value != "" {return {}, .Invalid_Argument}
		} else {
			if !accept_value(&r, o, field.value) {return {}, .Invalid_Argument}
			r.values[o] = field.value
		}
	}
	if required - r.seen != {} ||
	   .Max_Pages in r.seen && .Page_All not_in r.seen ||
	   .Overwrite in r.seen && .Output not_in r.seen ||
	   write_problem(&r) != "" {return {}, .Invalid_Argument}
	return r, .Ok
}

@(private)
digest_matches :: proc(text: string, digest: [32]u8) -> bool {
	if len(text) != 64 {return false}
	hex := "0123456789abcdef"
	for b, i in digest {
		if text[2*i] != hex[b >> 4] || text[2*i+1] != hex[b & 15] {return false}
	}
	return true
}

@(private)
check_saved_inputs :: proc(r: ^Request, digest: string, inputs: Inputs) -> ([32]u8, Status) {
	file := r.seen & {.Input_File, .Json_File, .Input}
	if card(file) > 1 {return {}, .Invalid_Argument}
	sum: [32]u8
	if file == {} {
		if digest != "" || len(inputs.bytes) != 0 || inputs.input != {} {return {}, .Invalid_Argument}
	} else {
		for o in file {
			if !saved_path_valid(r.values[o]) {return {}, .Invalid_Argument}
		}
		if inputs.input.file.inode == 0 || inputs.input.parent.inode == 0 ||
		   inputs.input.file.owner != inputs.input.parent.owner || len(inputs.bytes) == 0 {
			return {}, .Invalid_Argument
		}
		limit := r.max_bytes if .Input in file else u64(INPUT_LIMIT)
		if u64(len(inputs.bytes)) > limit {return {}, .Input_Too_Large}
		hash: sha2.Context_256
		sha2.init_256(&hash)
		sha2.update(&hash, inputs.bytes)
		sha2.final(&hash, sum[:])
		if !digest_matches(digest, sum) {return {}, .Invalid_Argument}
	}
	if .Output not_in r.seen {
		if inputs.sink != {} {return {}, .Invalid_Argument}
	} else {
		sink := inputs.sink
		if sink.path != r.values[.Output] || !saved_path_valid(sink.path) ||
		   sink.replace != (.Overwrite in r.seen) || sink.parent.inode == 0 ||
		   (!sink.replace && sink.previous != {}) ||
		   (sink.replace && (sink.previous.inode == 0 || sink.previous.owner != sink.parent.owner ||
		                     sink.previous.device != sink.parent.device)) {
			return {}, .Invalid_Argument
		}
	}
	return sum, .Ok
}

// Used by family binders to check typed operands before opening files.
saved_validate :: proc(selection: spec.Selection) -> Status {
	_, st := saved_paths(selection)
	return st
}

prepare_saved :: proc(selection: spec.Selection, inputs: Inputs, allocator: mem.Allocator) -> (Prepared, Status) {
	r, st := saved_request_of(selection)
	if st != .Ok {return {}, st}
	digest, checked := check_saved_inputs(&r, selection.input_sha256, inputs)
	if checked != .Ok {return {}, checked}
	for option in r.seen & DOCUMENTS {
		document := r.values[option]
		if option == .Input_File || option == .Json_File {document = string(inputs.bytes)}
		if !utf8.valid_string(document) {return {}, .Invalid_Argument}
		scanned, err := scan(transmute([]u8)document, "", paged = false)
		if err != nil {return {}, .Memory}
		if !scanned.valid || scanned.nodes > MAX_NODES {return {}, .Invalid_Argument}
		value, why := json.parse(document, .JSON, false, allocator)
		if why == .Out_Of_Memory || why == .Invalid_Allocator {return {}, .Memory}
		if why != .None {return {}, .Invalid_Argument}
		option_valid := true
		if .Value_Input in COMMANDS[r.op].fields {
			if object, object_ok := value.(json.Object); object_ok {
				if supplied, exists := object["valueInputOption"]; exists {
					word, text := supplied.(json.String)
					option_valid = text && (word == "RAW" || word == "USER_ENTERED")
				}
			}
		}
		json.destroy_value(value, allocator)
		if !option_valid {return {}, .Invalid_Argument}
	}
	p := Prepared{allocator = allocator, operation = selection.operation, input = inputs.input, input_digest = digest}
	p.request.op, p.request.max_bytes, p.request.max_pages, p.request.seen = r.op, r.max_bytes, r.max_pages, r.seen
	published := false
	defer if !published {prepared_destroy(&p)}
	for value, o in r.values {
		if value == "" {continue}
		cloned, err := strings.clone(value, allocator)
		if err != nil {return {}, .Memory}
		p.request.values[o] = cloned
	}
	p.sink = inputs.sink
	p.sink.path = p.request.values[.Output]

	buffer: [URL_LIMIT]u8
	url, fits := build_url(&r, "", buffer[:])
	if !fits {return {}, .Input_Too_Large}
	owned_url, url_error := strings.clone(url, allocator)
	if url_error != nil {return {}, .Memory}
	p.url = owned_url
	c := &COMMANDS[r.op]
	if c.change != .None {
		body: strings.Builder
		body.buf.allocator = allocator
		defer {
			mem.zero_explicit(raw_data(body.buf), len(body.buf))
			strings.builder_destroy(&body)
		}
		verified: Maybe([]u8)
		if r.seen & {.Input_File, .Json_File} != {} {verified = inputs.bytes}
		o := build_body(&r, &body, verified)
		if o.status != .Ok {return {}, o.status}
		if len(body.buf) > 0 {
			bytes, err := slice.clone(body.buf[:], allocator)
			if err != nil {return {}, .Memory}
			p.body = bytes
		}
	} else if .Post in c.traits {
		found, err := scan(inputs.bytes, "", paged = false)
		if err != nil {return {}, .Memory}
		if !found.valid || !found.object || found.nodes > MAX_NODES {return {}, .Invalid_Argument}
		bytes, copied := slice.clone(inputs.bytes, allocator)
		if copied != nil {return {}, .Memory}
		p.body = bytes
	}
	if .Upload in c.traits {
		bytes, err := slice.clone(inputs.bytes, allocator)
		if err != nil {return {}, .Memory}
		p.upload = bytes
	}
	p.ready = true
	published = true
	return p, .Ok
}

prepared_destroy :: proc(p: ^Prepared) {
	if p == nil {return}
	for value in p.request.values {release_decoded(value, p.allocator)}
	release_decoded(p.url, p.allocator)
	mem.zero_explicit(raw_data(p.body), len(p.body))
	delete(p.body, p.allocator)
	mem.zero_explicit(raw_data(p.upload), len(p.upload))
	delete(p.upload, p.allocator)
	p^ = {}
}

// The local paths are descriptions, not rights. Host callers compare them
// to their exact secondary grants before opening any descriptor.
Saved_Paths :: struct {
	input, input_sha256, output: string,
	input_limit: u64,
	overwrite: bool,
}

saved_paths :: proc(selection: spec.Selection) -> (Saved_Paths, Status) {
	r, st := saved_request_of(selection)
	if st != .Ok {return {}, st}
	p := Saved_Paths{output = r.values[.Output], overwrite = .Overwrite in r.seen}
	fields := r.seen & {.Input_File, .Json_File, .Input}
	if card(fields) > 1 || (p.output != "" && !saved_path_valid(p.output)) {return {}, .Invalid_Argument}
	for o in fields {
		p.input, p.input_sha256 = r.values[o], selection.input_sha256
		p.input_limit = r.max_bytes if o == .Input else INPUT_LIMIT
	}
	if p.input == "" {
		if selection.input_sha256 != "" {return {}, .Invalid_Argument}
	} else {
		hash: [32]u8
		if !saved_path_valid(p.input) || !review.hex_decode(p.input_sha256, hash[:]) {return {}, .Invalid_Argument}
	}
	return p, .Ok
}
