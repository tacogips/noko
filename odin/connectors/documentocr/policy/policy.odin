package documentocr_policy

import "core:mem"
import "core:strings"
import "../codec"
import "../spec"
import gcs "../../gcsreader/spec"

MAX_POLICY :: 16 * 1024
CLOUD_SCOPE :: "https://www.googleapis.com/auth/cloud-platform"

Owner :: struct {uid, device, inode: u64}

Limit :: struct {bytes, count, pages: u64}

Policy :: struct {
	owner: Owner,
	account, subject, client, origin: string,
	role: spec.Role,
	api: spec.Version,
	project, location, processor, processor_version: string,
	file, mime: string,
	storage_account, reader_account: string,
	input_uri, output_uri: string,
	generation, protection_seconds: u64,
	limits: [spec.ID]Limit,
	storage: bool,
	storage_grants: bit_set[gcs.Grant],
	storage_limits: [gcs.Grant]Limit,
	canonical: string,
}

limit_decode :: proc(node: codec.Node, max_bytes, max_count, max_pages: u64) -> (out: Limit, ok: bool) {
	if !codec.only(node, {"bytes", "count", "pages"}) {return {}, false}
	bytes := codec.natural(node, "bytes") or_return
	count := codec.natural(node, "count") or_return
	pages := codec.natural(node, "pages") or_return
	if bytes == 0 || bytes > max_bytes || count == 0 || count > max_count || pages == 0 || pages > max_pages {return {}, false}
	return {bytes, count, pages}, true
}

@(private)
batch_targets :: proc(target: codec.Node, p: ^Policy) -> bool {
	p.input_uri = codec.text(target, "input") or_return
	p.output_uri = codec.text(target, "output") or_return
	p.generation = codec.natural(target, "generation", true) or_return
	if _, ok := gcs.parse(p.input_uri, false); !ok {return false}
	if _, ok := gcs.parse(p.output_uri, true); !ok {return false}
	return p.generation > 0
}

// All returned strings borrow the caller's arena. The same closed schema is
// checked for supplied policy files and the persisted compact bytes.
decode :: proc(data: string, owner: Owner, allocator: mem.Allocator) -> (out: Policy, ok: bool) {
	if len(data) > MAX_POLICY {return {}, false}
	root := codec.parse(data, allocator) or_return
	if !codec.only(root, {"version", "owner", "family", "account", "subject", "role", "origin", "credentialKind", "clientId", "operations", "targets", "limits"}) {return {}, false}
	if v := codec.natural(root, "version") or_return; v != 1 {return {}, false}
	local := codec.member(root, "owner") or_return
	if !codec.only(local, {"uid", "device", "inode"}) {return {}, false}
	p: Policy
	p.owner.uid = codec.natural(local, "uid") or_return
	p.owner.device = codec.natural(local, "device") or_return
	p.owner.inode = codec.natural(local, "inode") or_return
	if p.owner != owner || owner.inode == 0 {return {}, false}
	p.account = codec.text(root, "account") or_return
	p.subject = codec.text(root, "subject") or_return
	p.client = codec.text(root, "clientId") or_return
	p.origin = codec.text(root, "origin") or_return
	family := codec.text(root, "family") or_return
	role := codec.text(root, "role") or_return
	kind := codec.text(root, "credentialKind") or_return
	if !spec.account_valid(p.account) || !spec.segment(p.subject) || !spec.segment(p.client) ||
	   kind != "google-oauth" {return {}, false}
	target := codec.member(root, "targets") or_return
	rights := codec.member(root, "operations") or_return
	limits := codec.member(root, "limits") or_return
	if rights.kind != .Array || len(rights.items) == 0 || len(rights.items) > spec.COUNT ||
	   limits.kind != .Object || len(limits.keys) != len(rights.items) {return {}, false}
	last := ""
	if family == gcs.FAMILY {
		if role != "reader" || p.origin != "https://" + gcs.HOST ||
		   !codec.only(target, {"input", "output", "generation", "protectionSeconds", "writerAccount", "readerAccount", "mimeType", "inputImmutable", "exclusiveOutput"}) ||
		   !batch_targets(target, &p) {return {}, false}
		immutable := codec.member(target, "inputImmutable") or_return
		exclusive := codec.member(target, "exclusiveOutput") or_return
		if immutable.kind != .Bool || !immutable.flag || exclusive.kind != .Bool || !exclusive.flag {return {}, false}
		p.storage = true
		p.protection_seconds = codec.natural(target, "protectionSeconds") or_return
		p.reader_account = codec.text(target, "readerAccount") or_return
		p.storage_account = codec.text(target, "writerAccount") or_return
		p.mime = codec.text(target, "mimeType") or_return
		if p.protection_seconds == 0 || p.protection_seconds > 86400 ||
		   !spec.account_valid(p.reader_account) || !spec.account_valid(p.storage_account) ||
		   !spec.mime_valid(p.mime) {return {}, false}
		for op in rights.items {
			if op.kind != .String || op.text <= last {return {}, false}
			last = op.text
			found := false
			for name, grant in gcs.NAMES {
				if op.text != name {continue}
				p.storage_limits[grant] = limit_decode(codec.member(limits, op.text) or_return, spec.MAX_JSON, 1000, 100) or_return
				p.storage_grants += {grant}
				found = true
			}
			if !found {return {}, false}
		}
	} else {
		if family != spec.FAMILY || !codec.only(target, {"api", "project", "location", "processor", "processorVersion", "file", "mimeType", "input", "output", "generation", "storageAccount", "readerAccount"}) {return {}, false}
		for candidate in spec.Role {
			if candidate != .Invalid && role == spec.role_text(candidate) {p.role = candidate}
		}
		api := codec.text(target, "api") or_return
		p.api = spec.version_parse(api)
		p.project = codec.text(target, "project") or_return
		p.location = codec.text(target, "location") or_return
		if !spec.segment(p.project) {return {}, false}
		host_buffer: [96]u8
		host := spec.host_for(p.location, host_buffer[:]) or_return
		if !strings.has_prefix(p.origin, "https://") || p.origin[8:] != host {return {}, false}
		need_processor, need_version, need_file, need_batch := false, false, false, false
		for op in rights.items {
			if op.kind != .String || op.text <= last {return {}, false}
			last = op.text
			row := spec.resolve(p.api, op.text)
			if row.id == .Invalid || row.operation != op.text || row.role != p.role {return {}, false}
			n := u64(1)
			pages := u64(1)
			if row.id == .Documents_Delete {n = spec.MAX_DELETE}
			if row.id == .Processors_List || row.id == .Documents_List {n, pages = 100, spec.MAX_PAGES}
			p.limits[row.id] = limit_decode(codec.member(limits, op.text) or_return, spec.MAX_JSON, n, pages) or_return
			need_processor = need_processor || row.id != .Processors_List && row.id != .Operation_Get
			need_version = need_version || row.id == .Version_Process || row.id == .Version_Batch
			need_file = need_file || spec.is_process(row.id)
			need_batch = need_batch || spec.is_batch(row.id)
		}
		for key in target.keys {
			switch key {
			case "processor": if !need_processor {return {}, false}
			case "processorVersion": if !need_version {return {}, false}
			case "file", "mimeType": if !need_file {return {}, false}
			case "input", "output", "generation", "storageAccount": if !need_batch {return {}, false}
			case "readerAccount": if !need_batch && p.role != .Deleter {return {}, false}
			}
		}
		if need_processor {
			p.processor = codec.text(target, "processor") or_return
			if !spec.segment(p.processor) {return {}, false}
		}
		if need_version {
			p.processor_version = codec.text(target, "processorVersion") or_return
			if !spec.segment(p.processor_version) {return {}, false}
		}
		if need_file {
			p.file = codec.text(target, "file") or_return
			p.mime = codec.text(target, "mimeType") or_return
			if !strings.has_prefix(p.file, "/") || !spec.mime_valid(p.mime) {return {}, false}
		}
		if p.role == .Deleter {
			if reader, found := codec.member(target, "readerAccount"); found {
				if reader.kind != .String || !spec.account_valid(reader.text) || reader.text == p.account {return {}, false}
				p.reader_account = reader.text
			}
		}
		if need_batch {
			if !batch_targets(target, &p) {return {}, false}
			p.storage_account = codec.text(target, "storageAccount") or_return
			p.reader_account = codec.text(target, "readerAccount") or_return
			if !spec.account_valid(p.storage_account) || !spec.account_valid(p.reader_account) {return {}, false}
		}
	}
	buffer := codec.open(MAX_POLICY, allocator)
	codec.emit(&buffer, root, allocator)
	p.canonical = codec.value(&buffer) or_return
	return p, true
}

subject_for :: proc(p: Policy) -> string {
	if p.storage {return "google-storage:reader"}
	switch p.role {
	case .Reader: return "google-document-ocr:reader"
	case .Writer: return "google-document-ocr:writer"
	case .Deleter: return "google-document-ocr:deleter"
	case .Invalid: return ""
	}
	return ""
}

allows :: proc(p: Policy, s: spec.Selection) -> bool {
	if p.storage || p.account != s.account || p.api != s.version ||
	   p.role != spec.get(s.id).role || p.limits[s.id].bytes == 0 {return false}
	if s.mode == .Status {return true}
	if p.project != s.project || p.location != s.location ||
	   s.processor != "" && p.processor != s.processor ||
	   s.processor_version != "" && p.processor_version != s.processor_version ||
	   u64(s.page_limit) > p.limits[s.id].pages || u64(s.page_size) > p.limits[s.id].count {return false}
	if s.id == .Documents_Delete {return p.reader_account == s.reader_account}
	if spec.is_process(s.id) {return p.file == s.file && p.mime == s.mime}
	if spec.is_batch(s.id) {
		return p.input_uri == s.gcs_input && p.output_uri == s.gcs_output &&
		       p.generation == s.generation && p.storage_account == s.storage_account && p.reader_account == s.reader_account
	}
	return true
}
