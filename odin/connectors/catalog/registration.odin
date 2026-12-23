package connector_catalog

// Closed registration view for the connector host. One row per exact ID and release
// pair for a specific linked implementation. Document rows derive from the shipped
// descriptors. PDF info is a typed variant and is never encoded as an Anydoc operation.
// A row conveys no authority and no path. The whole table is validated before any
// selection.

ID_PDF_INFO :: "noko.pdf.info"

// Schema version of the typed input and result, independent of the implementation release.
SCHEMA :: u32(1)
RELEASES :: 2
ROUTES :: 3
REG_COUNT :: ROUTES * RELEASES
HANDLER_REVISION :: u32(1)

// Per release input ceilings in bytes. Release 1 is the smaller adapter.
RELEASE_1_INPUT_BYTES :: u64(500_000)
RELEASE_2_INPUT_BYTES :: u64(1_000_000)
// Output ceilings per result kind and the common encoded envelope ceiling.
DETECT_OUTPUT_BYTES :: u64(256)
INFO_OUTPUT_BYTES :: u64(256)
MARKDOWN_OUTPUT_BYTES :: u64(1_000_000)
ENCODED_OUTPUT_BYTES :: u64(8_000_000)

Route :: enum u8 {
	None,
	Document_Detect,
	Document_Convert,
	Pdf_Info,
}

// Private handler tags. Each is bound by the host to one fixed call site.
Handler :: enum u8 {
	None,
	Anydoc_Detect,
	Anydoc_Convert,
	Pdf_Info,
}

Registration_Request :: enum u8 {
	None,
	Detect_Request,
	Convert_Request,
	Info_Request,
}

Registration_Result :: enum u8 {
	None,
	Classification,
	Markdown,
	Pdf_Info,
}

Registration :: struct {
	id:             string,
	release:        u32,
	schema:         u32,
	route:          Route,
	handler:        Handler,
	handler_rev:    u32,
	request:        Registration_Request,
	result:         Registration_Result,
	delivery:       Delivery,
	effect:         Effects,
	scopes:         Scopes,
	platforms:      Platforms,
	input_ceiling:  u64,
	output_ceiling: u64,
}

Registration_Error :: enum u8 {
	None,
	Empty,
	Size,
	Bad_Id,
	Duplicate,
	Hole,
	Bad_Release,
	Bad_Schema,
	Bad_Route,
	Bad_Handler,
	Shared_Handler,
	Inconsistent,
	Bad_Bits,
	Bad_Delivery,
	Bad_Platform,
	Bad_Limits,
	Not_In_Catalog,
}

@(private)
route_of_index :: proc "contextless" (i: int) -> Route {
	switch i {
	case 0: return .Document_Detect
	case 1: return .Document_Convert
	case 2: return .Pdf_Info
	}
	return .None
}

@(private)
release_input :: proc "contextless" (release: u32) -> u64 {
	if release == 1 {return RELEASE_1_INPUT_BYTES}
	return RELEASE_2_INPUT_BYTES
}

// Build the whole table by value. Rows 0..1 are detect, 2..3 convert, 4..5 PDF info,
// each in release order.
registration_table :: proc() -> [REG_COUNT]Registration {
	t: [REG_COUNT]Registration
	for i in 0 ..< REG_COUNT {
		route := route_of_index(i / RELEASES)
		release := u32(i % RELEASES) + 1
		r := Registration {
			release        = release,
			schema         = SCHEMA,
			route          = route,
			handler_rev    = HANDLER_REVISION,
			delivery       = .Synchronous,
			effect         = {.Reads_Local},
			scopes         = {.Read_Private_Directory},
			platforms      = {.Darwin},
			input_ceiling  = release_input(release),
		}
		switch route {
		case .Document_Detect:
			d, _ := lookup(ID_DETECT, VERSION)
			r.id, r.handler, r.request, r.result = d.id, .Anydoc_Detect, .Detect_Request, .Classification
			r.effect, r.scopes, r.platforms, r.delivery = d.effect, d.scopes, d.platforms, d.delivery
			r.output_ceiling = DETECT_OUTPUT_BYTES
		case .Document_Convert:
			d, _ := lookup(ID_CONVERT, VERSION)
			r.id, r.handler, r.request, r.result = d.id, .Anydoc_Convert, .Convert_Request, .Markdown
			r.effect, r.scopes, r.platforms, r.delivery = d.effect, d.scopes, d.platforms, d.delivery
			r.output_ceiling = MARKDOWN_OUTPUT_BYTES
		case .Pdf_Info:
			r.id, r.handler, r.request, r.result = ID_PDF_INFO, .Pdf_Info, .Info_Request, .Pdf_Info
			r.output_ceiling = INFO_OUTPUT_BYTES
		case .None:
		}
		t[i] = r
	}
	return t
}

registration_at :: proc(index: int) -> (r: Registration, ok: bool) {
	if index < 0 || index >= REG_COUNT {return {}, false}
	t := registration_table()
	return t[index], true
}

// Exact ID and release. Case variants, prefixes and unknown releases miss. The table is
// validated first and an invalid table yields no row.
registration_lookup :: proc(id: string, release: u32) -> (r: Registration, ok: bool) {
	t := registration_table()
	if registration_validate(t[:]) != .None {return {}, false}
	for row in t {
		if row.id == id && row.release == release {return row, true}
	}
	return {}, false
}

// Highest release shipped for an ID, 0 when the ID is unknown.
registration_latest :: proc(id: string) -> u32 {
	t := registration_table()
	if registration_validate(t[:]) != .None {return 0}
	best := u32(0)
	for row in t {
		if row.id == id && row.release > best {best = row.release}
	}
	return best
}

REG_EFFECT_MASK :: u8(1 << u8(Effect.Reads_Local))
REG_SCOPE_MASK :: u8(1 << u8(Scope.Read_Private_Directory))
REG_PLATFORM_MASK :: u8(1 << u8(Platform.Darwin))

// Whole-table validation. One row per exact ID and release pair, consistent schema,
// platform, scope, effect, delivery and limits across releases, unique handler per route,
// no unknown bits, no holes and no collisions.
registration_validate :: proc(table: []Registration) -> Registration_Error {
	if len(table) == 0 {return .Empty}
	if len(table) != REG_COUNT {return .Size}
	for r, i in table {
		if len(r.id) == 0 {return .Bad_Id}
		if r.release == 0 || r.release > RELEASES {return .Bad_Release}
		if r.schema != SCHEMA {return .Bad_Schema}
		if r.route == .None || r.handler == .None || r.request == .None || r.result == .None {return .Bad_Route}
		if r.handler_rev == 0 {return .Bad_Handler}
		if r.delivery != .Synchronous {return .Bad_Delivery}
		if transmute(u8)r.effect != REG_EFFECT_MASK || transmute(u8)r.scopes != REG_SCOPE_MASK {return .Bad_Bits}
		if transmute(u8)r.platforms != REG_PLATFORM_MASK {return .Bad_Platform}
		if r.input_ceiling == 0 || r.output_ceiling == 0 || r.output_ceiling > ENCODED_OUTPUT_BYTES {return .Bad_Limits}
		// Handler and tags follow the route one for one.
		switch r.route {
		case .Document_Detect:
			if r.handler != .Anydoc_Detect || r.request != .Detect_Request || r.result != .Classification {return .Bad_Handler}
			if _, ok := lookup(r.id, VERSION); !ok {return .Not_In_Catalog}
		case .Document_Convert:
			if r.handler != .Anydoc_Convert || r.request != .Convert_Request || r.result != .Markdown {return .Bad_Handler}
			if _, ok := lookup(r.id, VERSION); !ok {return .Not_In_Catalog}
		case .Pdf_Info:
			if r.handler != .Pdf_Info || r.request != .Info_Request || r.result != .Pdf_Info || r.id != ID_PDF_INFO {return .Bad_Handler}
		case .None:
			return .Bad_Route
		}
		for j in 0 ..< i {
			o := table[j]
			if o.id == r.id && o.release == r.release {return .Duplicate}
			if o.id == r.id {
				if o.route != r.route || o.handler != r.handler || o.request != r.request || o.result != r.result ||
				   o.schema != r.schema || o.delivery != r.delivery || o.effect != r.effect || o.scopes != r.scopes ||
				   o.platforms != r.platforms || o.output_ceiling != r.output_ceiling {return .Inconsistent}
			} else if o.route == r.route || o.handler == r.handler {
				return .Shared_Handler
			}
		}
	}
	// No holes: every ID has every release 1..RELEASES exactly once.
	for r in table {
		for want in 1 ..= RELEASES {
			found := false
			for o in table {
				if o.id == r.id && o.release == u32(want) {found = true}
			}
			if !found {return .Hole}
		}
	}
	return .None
}
