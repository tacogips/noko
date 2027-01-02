package pdfcli

import pdf "../../vendor/odin-pdf"

// Value types, caps, the exit table and the fixed messages of `noko pdf`.
//
// Contract: odin/pdfcli/design.md (approved, design-review.md), proofs:
// proofs/Pdfcli.lean, model: pdfcli.qnt. Everything in this file is pure.
// `Request.path` borrows argv; nothing is copied.
//
// Overflow: a page number has at most 6 digits, so it is below 10^6 and fits
// u32 without a checked multiply. `Resolved.total` is a sum of disjoint ranges
// inside 1 ..= 100 000 and is at most 100 000. Byte counts are u64. `opens`,
// `loads` and `publications` are incremented, never assigned, and the phase
// order bounds them by one. `faults` saturates at 255.

import "../cliargs"

MAX_INPUT_BYTES     :: 64 << 20 // file snapshot
MAX_PATH_BYTES      :: 1023
MAX_DOC_PAGES       :: 100_000 // accepted document page count
MAX_SELECTED_PAGES  :: 10_000 // pages one command may report
MAX_SPEC_BYTES      :: 512
MAX_SPEC_ITEMS      :: 32
MAX_PAGE_DIGITS     :: 6
DEFAULT_TEXT_BYTES  :: 1 << 20
MAX_TEXT_BYTES      :: 16 << 20
MAX_DIMENSION_MILLI :: 1_000_000_000 // 1 000 000 pt
HEADER_WINDOW       :: 1024
ARG_BASE            :: 1 // "pdf" precedes the tail
MAX_OUTLINE_ROWS    :: 20_000
MAX_OUTLINE_TITLES  :: 16 << 20 // total raw title bytes
MAX_OUTLINE_LEVEL   :: 15
PDF_ITEMS           :: 3 // two value options and one positional at most

Command :: enum u8 {
	None = 0,
	Info,
	Pages,
	Text,
	Outline,
}

// last == 0: open end ("N-").
Range :: struct {
	first, last: u32,
}

Selection :: struct {
	all:   bool, // no --pages
	count: u8, // items used, 1 ..= MAX_SPEC_ITEMS when !all
	items: [MAX_SPEC_ITEMS]Range, // in the order written
}

// Closed ranges, each inside 1 ..= page_count.
Resolved :: struct {
	count: u8,
	items: [MAX_SPEC_ITEMS]Range,
	total: u32,
}

// Valid only when Decision.kind == .Run.
Request :: struct {
	command:        Command,
	path:           string, // borrowed from argv
	selection:      Selection,
	max_text_bytes: u64,
}

Stop :: enum u8 {
	None = 0,
	Help,
	Completed,
	// usage, decided from argv alone (design section 5, rows 1 to 12)
	Command_Required,
	Unknown_Command,
	Syntax,
	File_Required,
	File_Arity,
	File_Invalid,
	File_Stdin,
	File_Too_Long,
	File_Url,
	Pages_Invalid,
	Pages_Duplicate,
	Max_Text_Invalid,
	// after a Run decision
	Open_Failed,
	Not_Regular,
	Input_Empty,
	Input_Too_Large,
	No_Memory,
	Read_Failed,
	Input_Changed,
	Invalid_Pdf,
	Encrypted,
	Too_Many_Pages,
	Page_Out_Of_Range,
	Selection_Too_Large,
	Geometry_Invalid,
	Native_Failed,
	Output_Failed,
	Internal,
	Outline_Limit, // the library stopped the outline at a fixed row, byte or work cap
}

// The zero value is Usage with stop None: a forgotten decision never runs.
Decision_Kind :: enum u8 {
	Usage = 0,
	Help,
	Run,
}

Decision :: struct {
	kind:    Decision_Kind,
	stop:    Stop, // a usage stop when kind == .Usage
	diag:    cliargs.Diagnostic, // set only for stop == .Syntax
	offset:  i32, // index in the tail of the first parsed argument: 1 command, 0 top
	command: Command, // routed command, for the option table of a diagnostic
	request: Request,
}

Phase :: enum u8 {
	Start,
	Need_Input,
	Loaded,
	Ready,
	Report,
	Done,
}

Stdout_Kind :: enum u8 {
	None = 0,
	Help,
	Result,
}

Snapshot_Status :: enum u8 {
	Ok,
	Open_Failed,
	Not_Regular,
	Empty,
	Too_Large,
	No_Memory,
	Read_Failed,
	Changed,
}

Load_Status :: pdf.Load_Status
Outline_Status :: pdf.Outline_Status
Outline_Result :: pdf.Outline_Result

Render_Status :: enum u8 {
	Ok,
	Geometry_Invalid,
	Native_Failed,
	No_Memory,
	Outline_Limit,
}

Text_Status :: pdf.Text_Status

Machine :: struct {
	phase:        Phase,
	stop:         Stop,
	command:      Command,
	stdout:       Stdout_Kind,
	opens:        u8, // accepted snapshot reports, at most 1
	loads:        u8, // accepted native load reports, at most 1
	publications: u8, // accepted written reports that carried a stdout kind, at most 1
	faults:       u8, // refused calls, saturating at 255
	page_count:   u32, // 0 before a successful load
	selected:     u32, // 0 for info and before Ready
	selection:    Selection,
	resolved:     Resolved,
}

// One owning native handle value. All four are zero when nothing is owned.
Doc :: pdf.Document

Doc_Facts :: pdf.Doc_Facts

Rect :: pdf.Rect

// exit_code is a total function of Stop. The unreachable None maps to 1.
exit_code :: proc "contextless" (s: Stop) -> int {
	switch s {
	case .Help, .Completed:
		return 0
	case .None, .No_Memory, .Native_Failed, .Output_Failed, .Internal:
		return 1
	case .Command_Required, .Unknown_Command, .Syntax, .File_Required, .File_Arity, .File_Invalid,
	     .File_Stdin, .File_Too_Long, .File_Url, .Pages_Invalid, .Pages_Duplicate, .Max_Text_Invalid,
	     .Page_Out_Of_Range:
		return 2
	case .Not_Regular:
		return 3
	case .Input_Empty, .Invalid_Pdf, .Geometry_Invalid:
		return 4
	case .Input_Too_Large, .Too_Many_Pages, .Selection_Too_Large, .Outline_Limit:
		return 5
	case .Encrypted:
		return 6
	case .Open_Failed, .Read_Failed, .Input_Changed:
		return 7
	}
	return 1
}

// The twelve argv rows of design section 5. A `Usage` decision may carry only these.
usage_stop :: proc "contextless" (s: Stop) -> bool {
	#partial switch s {
	case .Command_Required, .Unknown_Command, .Syntax, .File_Required, .File_Arity, .File_Invalid,
	     .File_Stdin, .File_Too_Long, .File_Url, .Pages_Invalid, .Pages_Duplicate, .Max_Text_Invalid:
		return true
	}
	return false
}

// One literal per stop. None takes a parameter and none contains argv bytes.
stop_message :: proc "contextless" (s: Stop) -> string {
	switch s {
	case .None:                return "no error"
	case .Help:                return "help"
	case .Completed:           return "completed"
	case .Command_Required:    return "a pdf command is required: info, pages, text or outline"
	case .Unknown_Command:     return "unknown pdf command"
	case .Syntax:              return "invalid command line"
	case .File_Required:       return "a file is required"
	case .File_Arity:          return "exactly one file must be named"
	case .File_Invalid:        return "the file name is not usable"
	case .File_Stdin:          return "standard input is not supported; name a local file"
	case .File_Too_Long:       return "the file name is longer than 1023 bytes"
	case .File_Url:            return "URLs are not supported; name a local file"
	case .Pages_Invalid:       return "--pages must be a list such as 1,3-5,8- with pages 1 to 100000"
	case .Pages_Duplicate:     return "--pages names a page more than once"
	case .Max_Text_Invalid:    return "--max-text-bytes must be 1 to 16777216"
	case .Open_Failed:         return "the file could not be opened"
	case .Not_Regular:         return "not a regular file"
	case .Input_Empty:         return "the file is empty"
	case .Input_Too_Large:     return "the file is larger than 67108864 bytes"
	case .No_Memory:           return "out of memory"
	case .Read_Failed:         return "reading the file failed"
	case .Input_Changed:       return "the file changed while it was read"
	case .Invalid_Pdf:         return "not a readable PDF document"
	case .Encrypted:           return "encrypted documents are not supported"
	case .Too_Many_Pages:      return "the document has more than 100000 pages"
	case .Page_Out_Of_Range:   return "--pages names a page beyond the last page"
	case .Selection_Too_Large: return "more than 10000 pages selected; use --pages"
	case .Geometry_Invalid:    return "a selected page has no usable size"
	case .Native_Failed:       return "the system PDF library failed"
	case .Output_Failed:       return "writing the result failed"
	case .Internal:            return "internal error"
	case .Outline_Limit:       return "the outline is larger than the fixed outline limits"
	}
	return "internal error"
}
