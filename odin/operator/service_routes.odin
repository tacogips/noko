package operator

// The extension uses discovery ordinals above the historical root catalog.
// Its rows are available only through the service projection.
@(private)
SERVICE_FIRST :: 181

service_count :: proc "contextless" () -> int {
	return WRIKE_COUNT + RESEND_COUNT + DOCUMENTOCR_COUNT
}

// i is relative to the extension. Entry.index is the absolute discovery ordinal.
service_at :: proc "contextless" (i: int) -> (Entry, bool) {
	if i < 0 || i >= service_count() {return {}, false}
	entry: Entry
	ok: bool
	switch {
	case i < WRIKE_COUNT:
		entry, ok = wrike_at(i)
	case i < WRIKE_COUNT + RESEND_COUNT:
		entry, ok = resend_at(i - WRIKE_COUNT)
	case:
		entry, ok = documentocr_at(i - WRIKE_COUNT - RESEND_COUNT)
	}
	if !ok {return {}, false}
	entry.index = SERVICE_FIRST + i
	return entry, true
}

// Exact lookup by qualified ID, for example noko.connector.wrike.tasks.list.
service_lookup :: proc "contextless" (id: string) -> (Entry, bool) {
	for i in 0..<service_count() {
		if entry, ok := service_at(i); ok && entry.id == id {return entry, true}
	}
	return {}, false
}

// The result borrows storage. Unknown IDs and short buffers publish no bytes.
render_service :: proc "contextless" (id: string, storage: []u8) -> ([]u8, bool) {
	entry, ok := service_lookup(id)
	if !ok {return nil, false}
	writer := Writer{buf = storage}
	render_entry(&writer, entry)
	if writer.total > len(storage) {return nil, false}
	return storage[:writer.total], true
}
