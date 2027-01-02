package pdfinspect

// Fixed ceilings and the one admission decision every counter uses.
//
// Contract: docs/migration/noko-pdf-inspection.md. Proof of `admit`:
// proofs/Inspection.lean. All limits are inclusive.

MAX_SNAPSHOT  :: 64 << 20
MAX_SLOTS     :: 16_384
MAX_PAGES     :: 1_024
MAX_DEPTH     :: 32
MAX_TOKENS    :: 1_000_000
MAX_INVENTORY :: 256
MAX_FILES     :: 256
MAX_NAME      :: 4_096
MAX_JSON      :: 1 << 20
MAX_STREAM    :: 8 << 20
MAX_CHARGE    :: 32 << 20
MAX_PUBLISHED :: 16 << 20

// Private shape caps. They keep dictionary scans linear in practice.
@(private) MAX_DICT  :: 256
@(private) MAX_ARRAY :: 4_096

// admit is exact: it holds when used + charge fits cap, and the subtraction
// cannot wrap because used <= cap is checked first.
admit :: proc "contextless" (used, charge, cap: u64) -> bool {
	return used <= cap && charge <= cap - used
}

// spend adds charge to used when admitted. A refusal leaves used unchanged.
spend :: proc "contextless" (used: ^u64, charge, cap: u64) -> bool {
	if !admit(used^, charge, cap) {
		return false
	}
	used^ += charge
	return true
}

Limit :: enum u8 {
	None,
	Snapshot,
	Slots,
	Pages,
	Depth,
	Tokens,
	Inventory,
	Files,
	Name,
	Json,
	Stream,
	Charge,
	Published,
}

// One Budget lives for one CLI invocation.
Budget :: struct {
	tokens:    u64,
	charge:    u64, // encoded plus decoded bytes
	inventory: u64,
	published: u64,
}

limit_code :: proc "contextless" (l: Limit) -> string {
	switch l {
	case .None:      return "none"
	case .Snapshot:  return "snapshot"
	case .Slots:     return "xref-slots"
	case .Pages:     return "pages"
	case .Depth:     return "depth"
	case .Tokens:    return "tokens"
	case .Inventory: return "inventory"
	case .Files:     return "files"
	case .Name:      return "name"
	case .Json:      return "json"
	case .Stream:    return "stream"
	case .Charge:    return "charge"
	case .Published: return "published"
	}
	return "none"
}

Status :: enum u8 {
	Ok,
	Damaged,
	Unsupported,
	Limit,
	Encrypted,
	No_Memory,
	Internal,
}

Finding :: enum u8 {
	None,
	Header,
	Tail,
	Startxref,
	Xref,
	Xref_Entry,
	Trailer,
	Revision,
	Object_Header,
	Object_Gap,
	Object_Overlap,
	Syntax,
	Duplicate_Key,
	Stream_Length,
	Stream_Delimiter,
	Missing_Reference,
	Catalog,
	Page_Tree,
	Page_Cycle,
	Page_Count,
	Page_Box,
	Name_Tree,
	Filespec,
	Resource,
	Image_Length,
	Text_String,
	Flate_Data,
	Embedded_Size,
	Annotation,
	Native_Disagreement,
	Unsupported_Filter,
	Unsupported_Content,
	Unsupported_Action,
	Unsupported_Image,
	Unsupported_Shape,
}

// A failure carries a status, one finding for Damaged and Unsupported, and
// one limit for Limit. The zero value is success.
Failure :: struct {
	status:  Status,
	finding: Finding,
	limit:   Limit,
}

finding_code :: proc "contextless" (f: Finding) -> string {
	switch f {
	case .None:                return "none"
	case .Header:              return "header"
	case .Tail:                return "tail"
	case .Startxref:           return "startxref"
	case .Xref:                return "xref"
	case .Xref_Entry:          return "xref-entry"
	case .Trailer:             return "trailer"
	case .Revision:            return "revision"
	case .Object_Header:       return "object-header"
	case .Object_Gap:          return "object-gap"
	case .Object_Overlap:      return "object-overlap"
	case .Syntax:              return "syntax"
	case .Duplicate_Key:       return "duplicate-key"
	case .Stream_Length:       return "stream-length"
	case .Stream_Delimiter:    return "stream-delimiter"
	case .Missing_Reference:   return "missing-reference"
	case .Catalog:             return "catalog"
	case .Page_Tree:           return "page-tree"
	case .Page_Cycle:          return "page-cycle"
	case .Page_Count:          return "page-count"
	case .Page_Box:            return "page-box"
	case .Name_Tree:           return "name-tree"
	case .Filespec:            return "filespec"
	case .Resource:            return "resource"
	case .Image_Length:        return "image-length"
	case .Text_String:         return "text-string"
	case .Flate_Data:          return "flate-data"
	case .Embedded_Size:       return "embedded-size"
	case .Annotation:          return "annotation"
	case .Native_Disagreement: return "native-disagreement"
	case .Unsupported_Filter:  return "unsupported-filter"
	case .Unsupported_Content: return "unsupported-content"
	case .Unsupported_Action:  return "unsupported-action"
	case .Unsupported_Image:   return "unsupported-image"
	case .Unsupported_Shape:   return "unsupported-shape"
	}
	return "none"
}

@(private)
damaged :: proc "contextless" (f: Finding) -> Failure {
	return Failure{status = .Damaged, finding = f}
}

@(private)
unsupported :: proc "contextless" (f: Finding) -> Failure {
	return Failure{status = .Unsupported, finding = f}
}

@(private)
limited :: proc "contextless" (l: Limit) -> Failure {
	return Failure{status = .Limit, limit = l}
}

// Charges one stream. `encoded` and `decoded` are each bounded by MAX_STREAM
// and both count against MAX_CHARGE. Checked by subtraction before any use.
charge_stream :: proc "contextless" (b: ^Budget, encoded, decoded: u64) -> Failure {
	if encoded > MAX_STREAM || decoded > MAX_STREAM {
		return limited(.Stream)
	}
	if !admit(b.charge, encoded, MAX_CHARGE) {
		return limited(.Charge)
	}
	if !admit(b.charge + encoded, decoded, MAX_CHARGE) {
		return limited(.Charge)
	}
	b.charge += encoded + decoded
	return {}
}

// The most a decoder may produce now: the smaller of the per-stream cap and
// the remaining total, after the encoded size is charged.
@(private)
decode_allowance :: proc "contextless" (b: ^Budget) -> (n: u64, by_total: bool) {
	remaining := MAX_CHARGE - min(b.charge, MAX_CHARGE)
	if remaining < MAX_STREAM {
		return remaining, true
	}
	return MAX_STREAM, false
}
