package commandrun

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_OBSERVED_FILES :: 256
MAX_CHANGE_RECORDS :: MAX_OBSERVED_FILES * 2
CHANGE_VERSION :: "noko-change-1"
SELECTION_DOMAIN :: "noko-change-selection-1"

File_Value :: struct {size: u64, digest: [32]u8}
Observed_File :: struct {path: string, value: File_Value}
Change_Kind :: enum u8 {Added = 1, Modified = 2, Removed = 3}
Change_Record :: struct {path: string, kind: Change_Kind, before, after: File_Value}
Changes :: struct {
	records: [MAX_CHANGE_RECORDS]Change_Record,
	total: int,
	counts: [Change_Kind]u32,
	digest: [32]u8,
}

// Observations and the resulting records borrow the snapshot path storage.
merge_observations :: proc(before, after: []Observed_File, out: ^Changes) -> bool {
	out^ = {}
	if !observations_ordered(before) || !observations_ordered(after) {return false}
	i, j := 0, 0
	for i < len(before) || j < len(after) {
		row: Change_Record
		switch {
		case i == len(before) || j < len(after) && after[j].path < before[i].path:
			row = {after[j].path, .Added, {}, after[j].value}
			j += 1
		case j == len(after) || before[i].path < after[j].path:
			row = {before[i].path, .Removed, before[i].value, {}}
			i += 1
		case:
			old, new := before[i], after[j]
			i += 1
			j += 1
			if old.value == new.value {continue}
			row = {old.path, .Modified, old.value, new.value}
		}
		out.records[out.total] = row
		out.total += 1
		out.counts[row.kind] += 1
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string(CHANGE_VERSION))
	digest_count(&h, out.total)
	for row in out.records[:out.total] {
		digest_path(&h, row.path)
		kind := [1]u8{u8(row.kind)}
		sha2.update(&h, kind[:])
		digest_value(&h, row.kind != .Added, row.before)
		digest_value(&h, row.kind != .Removed, row.after)
	}
	sha2.final(&h, out.digest[:])
	return true
}

@(private)
observations_ordered :: proc(rows: []Observed_File) -> bool {
	if len(rows) > MAX_OBSERVED_FILES {return false}
	for row, i in rows {
		if row.path == "" || len(row.path) > MAX_PATH || !utf8.valid_string(row.path) ||
			i > 0 && rows[i-1].path >= row.path {return false}
	}
	return true
}

// Paths must already be in strict byte order.
selection_digest :: proc(paths: []string) -> (digest: [32]u8, ok: bool) {
	if len(paths) == 0 || len(paths) > 32 {return}
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string(SELECTION_DOMAIN))
	digest_count(&h, len(paths))
	for path, i in paths {
		if path == "" || len(path) > MAX_PATH || !utf8.valid_string(path) ||
			i > 0 && paths[i-1] >= path {return}
		digest_path(&h, path)
	}
	sha2.final(&h, digest[:])
	return digest, true
}

@(private)
digest_count :: proc(h: ^sha2.Context_256, n: int) {
	b: [4]u8
	store_u32(b[:], u32(n))
	sha2.update(h, b[:])
}

@(private)
digest_path :: proc(h: ^sha2.Context_256, path: string) {
	digest_count(h, len(path))
	sha2.update(h, transmute([]u8)path)
}

@(private)
digest_value :: proc(h: ^sha2.Context_256, present: bool, value: File_Value) {
	p := [1]u8{u8(present)}
	sha2.update(h, p[:])
	if !present {return}
	size: [8]u8
	store_u32(size[:], u32(value.size))
	store_u32(size[4:], u32(value.size >> 32))
	sha2.update(h, size[:])
	digest := value.digest
	sha2.update(h, digest[:])
}

Change_Reason :: enum u8 {Complete, Binding, Policy, IO, Unstable, Limit, Cancelled}
Change_Origin :: struct {
	source, selection: [32]u8,
	source_size, wave, item, serial: u32,
	attempt: u64,
}

@(private)
CHANGE_REASONS := [Change_Reason]string{
	.Complete = "", .Binding = "binding", .Policy = "policy", .IO = "io",
	.Unstable = "unstable", .Limit = "limit", .Cancelled = "cancelled",
}
@(private)
CHANGE_KINDS := [Change_Kind]string{.Added = "added", .Modified = "modified", .Removed = "removed"}
@(private)
CHANGE_FORMS := [Form]string{.Stdout = "stdout", .Status = "status", .Report = "report"}
@(private)
CHANGE_HEX : string = "0123456789abcdef"

@(private)
put_digest :: proc(w: ^Writer, d: [32]u8) {
	buf: [64]u8
	for b, i in d {
		buf[2*i], buf[2*i+1] = CHANGE_HEX[b >> 4], CHANGE_HEX[b & 15]
	}
	put(w, string(buf[:]))
}

@(private)
put_json_string :: proc(w: ^Writer, text: string) {
	put(w, `"`)
	start := 0
	for i in 0 ..< len(text) {
		if !w.ok {return}
		c := text[i]
		if c >= 32 && c != '"' && c != '\\' {continue}
		put(w, text[start:i])
		switch c {
		case '"': put(w, `\"`)
		case '\\': put(w, `\\`)
		case:
			escape := [6]u8{'\\', 'u', '0', '0', CHANGE_HEX[c >> 4], CHANGE_HEX[c & 15]}
			put(w, string(escape[:]))
		}
		start = i+1
	}
	put(w, text[start:])
	put(w, `"`)
}

@(private)
safe_inline_path :: proc(path: string, hidden: []string) -> bool {
	for i in 0 ..< len(path) {
		if path[i] < 32 || path[i] == 127 {return false}
	}
	for secret in hidden {
		if len(secret) != 0 && strings.contains(path, secret) {return false}
	}
	return true
}

@(private)
put_file_value :: proc(w: ^Writer, present: bool, value: File_Value) {
	if !present {
		put(w, "null")
		return
	}
	put(w, `{"size":`)
	put_uint(w,value.size)
	put(w,`,"sha256":"`)
	put_digest(w,value.digest)
	put(w,`"}`)
}

@(private)
put_change :: proc(w: ^Writer, row: Change_Record) {
	put(w,`{"path":`)
	put_json_string(w,row.path)
	put(w,`,"kind":"`)
	put(w,CHANGE_KINDS[row.kind])
	put(w,`","before":`)
	put_file_value(w,row.kind != .Added,row.before)
	put(w,`,"after":`)
	put_file_value(w,row.kind != .Removed,row.after)
	put(w,"}")
}

@(private)
change_payload :: proc(w: ^Writer, prefix, records: string, count: int, reason: Change_Reason, changes: ^Changes) {
	put(w,prefix)
	if reason != .Complete {
		put(w,`,"capture":"incomplete","phase":"after","reason":"`)
		put(w,CHANGE_REASONS[reason])
		put(w,`","counts":null}`)
		return
	}
	put(w,`,"capture":"complete","counts":{"added":`)
	put_uint(w,u64(changes.counts[.Added]))
	put(w,`,"modified":`)
	put_uint(w,u64(changes.counts[.Modified]))
	put(w,`,"removed":`)
	put_uint(w,u64(changes.counts[.Removed]))
	put(w,`},"total":`)
	put_uint(w,u64(changes.total))
	put(w,`,"inline":`)
	put_uint(w,u64(count))
	put(w,`,"omitted":`)
	put_uint(w,u64(changes.total-count))
	put(w,`,"digest":"`)
	put_digest(w,changes.digest)
	put(w,`","records":[`)
	put(w,records)
	put(w,"]}")
}

// The legacy result determines disposition. The outer report keeps its
// canonical classifier metadata, while its final string carries the envelope.
render_change_result :: proc(dst: []u8, form: Form, accept: bool, end: End, capture: ^Capture,
	origin: Change_Origin, reason: Change_Reason, changes: ^Changes, limit: u32, hidden: []string,
) -> (int, bool, bool) {
	if !valid_change_result(reason,changes) {
		return 0, false, false
	}
	legacy, outer: [RESULT_BYTES]u8
	defer {
		mem.zero_explicit(&legacy,size_of(legacy))
		mem.zero_explicit(&outer,size_of(outer))
	}
	n, failed, ok := render_result(legacy[:],form,accept,end,capture)
	if !ok {return 0, failed, false}
	n_outer, outer_ok := render_report(outer[:],end,capture)
	if !outer_ok {return 0, failed, false}
	metadata, metadata_ok := report_metadata(outer[:n_outer])
	if !metadata_ok {return 0, failed, false}
	used := wrap_change_result(dst,form,string(legacy[:n]),metadata,origin,reason,changes,limit,hidden)
	return used, failed, used > 0
}

// Like settle_result, with observation evidence around the same legacy value.
settle_change_result :: proc(dst: []u8, form: Form, accept: bool, end: End, capture: ^Capture,
	origin: Change_Origin, reason: Change_Reason, changes: ^Changes, limit: u32, hidden: []string,
	schema: string, a: mem.Allocator,
) -> (int, bool, bool) {
	if schema == "" {
		mask_secrets(capture,hidden)
		return render_change_result(dst,form,accept,end,capture,origin,reason,changes,limit,hidden)
	}
	if !valid_change_result(reason,changes) {return 0, false, false}
	legacy, outer, published: [RESULT_BYTES]u8
	defer {
		mem.zero_explicit(&legacy,size_of(legacy))
		mem.zero_explicit(&outer,size_of(outer))
		mem.zero_explicit(&published,size_of(published))
	}
	n, failed, ok := settle_result(legacy[:],form,accept,end,capture,schema,hidden,a)
	if !ok {return 0, failed, false}
	metadata: string
	if failed {
		metadata, ok = report_metadata(legacy[:n])
	} else {
		size, good := render_report_text(outer[:],end,capture,false)
		if !good {return 0, false, false}
		metadata, ok = report_metadata(outer[:size])
	}
	if !ok {return 0, failed, false}
	used := wrap_change_result(published[:],form,string(legacy[:n]),metadata,origin,reason,changes,limit,hidden)
	if used == 0 && !failed {
		// Even the zero-record envelope exceeds the publication bound.
		failed = true
		metadata, _ = report_metadata(transmute([]u8)INVALID_SUMMARY)
		used = wrap_change_result(published[:],form,INVALID_SUMMARY,metadata,origin,reason,changes,limit,hidden)
	}
	if used == 0 || used > len(dst) {return 0, failed, false}
	return copy(dst,published[:used]), failed, true
}

@(private)
valid_change_result :: proc(reason: Change_Reason, changes: ^Changes) -> bool {
	return reason != .Complete || (changes != nil && changes.total >= 0 && changes.total <= MAX_CHANGE_RECORDS &&
		changes.digest != ([32]u8{}))
}

@(private)
wrap_change_result :: proc(dst: []u8, form: Form, legacy, metadata: string,
	origin: Change_Origin, reason: Change_Reason, changes: ^Changes, limit: u32, hidden: []string,
) -> int {
	header, records, inner, trial: [RESULT_BYTES]u8
	defer {
		mem.zero_explicit(&header,size_of(header))
		mem.zero_explicit(&records,size_of(records))
		mem.zero_explicit(&inner,size_of(inner))
		mem.zero_explicit(&trial,size_of(trial))
	}
	prefix := Writer{dst = header[:], ok = true}
	put(&prefix,`{"version":"` + CHANGE_VERSION + `","form":"`)
	put(&prefix,CHANGE_FORMS[form])
	put(&prefix,`","legacy":`)
	put_json_string(&prefix,legacy)
	put(&prefix,`,"source":{"size":`)
	put_uint(&prefix,u64(origin.source_size))
	put(&prefix,`,"sha256":"`)
	put_digest(&prefix,origin.source)
	put(&prefix,`"},"wave":`)
	put_uint(&prefix,u64(origin.wave))
	put(&prefix,`,"item":`)
	put_uint(&prefix,u64(origin.item))
	put(&prefix,`,"serial":`)
	put_uint(&prefix,u64(origin.serial))
	put(&prefix,`,"attempt":`)
	put_uint(&prefix,u64(origin.attempt))
	put(&prefix,`,"selection":"`)
	put_digest(&prefix,origin.selection)
	put(&prefix,`"`)
	if !prefix.ok {return 0}

	rows := Writer{dst = records[:], ok = true}
	max_inline := min(int(limit), changes.total) if reason == .Complete else 0
	used := 0
	for count in 0 ..= max_inline {
		if count > 0 {
			row := changes.records[count-1]
			if !safe_inline_path(row.path,hidden) {break}
			if count > 1 {put(&rows,",")}
			put_change(&rows,row)
			if !rows.ok {break}
		}
		envelope := Writer{dst = inner[:], ok = true}
		change_payload(&envelope,string(header[:prefix.n]),string(records[:rows.n]),count,reason,changes)
		if !envelope.ok {break}
		report := Writer{dst = trial[:min(len(dst),RESULT_BYTES)], ok = true}
		put(&report,metadata)
		put(&report,`,"stdout":`)
		put_json_string(&report,string(inner[:envelope.n]))
		put(&report,"}")
		if !report.ok {break}
		used = copy(dst,trial[:report.n])
	}
	return used
}
