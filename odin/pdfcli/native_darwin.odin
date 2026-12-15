#+private
#+build darwin
package pdfcli

// Private CoreFoundation, CoreGraphics and PDFKit bindings (design section 7.2).
// Public system API only: no private selector, no C shim, no drawing or bitmap
// context, no content-stream scanner, no unlock call, no write call, no URL object.
//
// ABI (64-bit Darwin): NSUInteger and size_t are 64-bit, CGFloat is f64, CGRect
// is returned by value from C functions only (Rect has four f64, laid out like
// CGRect), `CGPDFDocumentGetVersion` writes two C int. No selector returns a
// struct, so objc_msgSend_stret is never needed. Only the architecture the
// gate runs on is verified.
//
// Ownership: `native_load` returns one owning `Doc` { data, provider, cg, kit }
// and releases whatever it created on every non-Ok status (zero Doc). The
// document stays valid until `native_close`, which releases kit, cg, provider,
// data in that order, clears the handle and tolerates a zero handle. Pages from
// CGPDFDocumentGetPage and pageAtIndex: are borrowed and never released. Every
// native call runs inside an autorelease pool; `native_text` copies the UTF-16
// units out before its pool drains.

import "base:intrinsics"
import "core:c"
import "core:mem"
import NS "core:sys/darwin/Foundation"

foreign import frameworks {
	"system:CoreFoundation.framework",
	"system:CoreGraphics.framework",
	"system:Foundation.framework",
	"system:PDFKit.framework",
}

Rawref :: rawptr

// CGPDFBox: kCGPDFMediaBox = 0, kCGPDFCropBox = 1.
BOX_MEDIA :: i32(0)
BOX_CROP  :: i32(1)

@(default_calling_convention = "c")
foreign frameworks {
	CFDataCreate :: proc(allocator: Rawref, bytes: [^]u8, length: int) -> Rawref ---
	CFRelease :: proc(ref: Rawref) ---
	CGDataProviderCreateWithCFData :: proc(data: Rawref) -> Rawref ---
	CGDataProviderRelease :: proc(provider: Rawref) ---
	CGPDFDocumentCreateWithProvider :: proc(provider: Rawref) -> Rawref ---
	CGPDFDocumentRelease :: proc(doc: Rawref) ---
	CGPDFDocumentIsEncrypted :: proc(doc: Rawref) -> bool ---
	CGPDFDocumentGetVersion :: proc(doc: Rawref, major: ^c.int, minor: ^c.int) ---
	CGPDFDocumentGetNumberOfPages :: proc(doc: Rawref) -> uint ---
	CGPDFDocumentGetPage :: proc(doc: Rawref, page_number: uint) -> Rawref ---
	CGPDFPageGetBoxRect :: proc(pdf_page: Rawref, box: i32) -> Rect ---
	CGPDFPageGetRotationAngle :: proc(pdf_page: Rawref) -> i32 ---
}

@(objc_class = "PDFDocument")
PDFDocument :: struct {
	using _: NS.Object,
}

@(objc_class = "PDFPage")
PDFPage :: struct {
	using _: NS.Object,
}

msg :: intrinsics.objc_send

kit_doc_create :: proc(data: Rawref) -> ^PDFDocument {
	allocated := msg(^PDFDocument, PDFDocument, "alloc")
	if allocated == nil {
		return nil
	}
	return msg(^PDFDocument, allocated, "initWithData:", data)
}

kit_doc_locked :: proc(doc: ^PDFDocument) -> bool {
	return msg(bool, doc, "isLocked")
}

kit_doc_page_count :: proc(doc: ^PDFDocument) -> uint {
	return msg(uint, doc, "pageCount")
}

// Borrowed (autoreleased) page, or nil.
kit_doc_page :: proc(doc: ^PDFDocument, index: uint) -> ^PDFPage {
	return msg(^PDFPage, doc, "pageAtIndex:", index)
}

kit_page_string :: proc(pg: ^PDFPage) -> ^NS.String {
	return msg(^NS.String, pg, "string")
}

ns_string_length :: proc(s: ^NS.String) -> uint {
	return msg(uint, s, "length")
}

// Copy exactly range.length UTF-16 units. The caller guarantees buffer space.
ns_string_copy_units :: proc(s: ^NS.String, buffer: [^]u16, range: NS.Range) {
	msg(nil, s, "getCharacters:range:", buffer, range)
}

obj_release :: proc(o: rawptr) {
	if o != nil {
		msg(nil, cast(^NS.Object)o, "release")
	}
}

@(private = "file")
release_parts :: proc(data, provider, cg: Rawref) {
	if cg != nil {
		CGPDFDocumentRelease(cg)
	}
	if provider != nil {
		CGDataProviderRelease(provider)
	}
	if data != nil {
		CFRelease(data)
	}
}

// Loads one bounded snapshot. CFDataCreate copies, so the caller may free
// `bytes` as soon as this returns. `want_text` additionally creates a PDFKit
// document, which must agree with CoreGraphics on the page count.
native_load :: proc(bytes: []u8, want_text: bool) -> (doc: Doc, facts: Doc_Facts) {
	NS.scoped_autoreleasepool()
	if len(bytes) == 0 {
		return {}, Doc_Facts{status = .Invalid}
	}
	data := CFDataCreate(nil, raw_data(bytes), len(bytes))
	if data == nil {
		return {}, Doc_Facts{status = .No_Memory}
	}
	provider := CGDataProviderCreateWithCFData(data)
	if provider == nil {
		release_parts(data, nil, nil)
		return {}, Doc_Facts{status = .No_Memory}
	}
	cg := CGPDFDocumentCreateWithProvider(provider)
	if cg == nil {
		release_parts(data, provider, nil)
		return {}, Doc_Facts{status = .Invalid}
	}
	// No unlock is attempted: an encrypted document is refused even when the
	// empty password would open it.
	if CGPDFDocumentIsEncrypted(cg) {
		release_parts(data, provider, cg)
		return {}, Doc_Facts{status = .Encrypted}
	}
	major, minor: c.int
	CGPDFDocumentGetVersion(cg, &major, &minor)
	if major < 0 || major > 99 || minor < 0 || minor > 99 {
		release_parts(data, provider, cg)
		return {}, Doc_Facts{status = .Invalid}
	}
	count := u64(CGPDFDocumentGetNumberOfPages(cg))
	kit: ^PDFDocument
	if want_text && count >= 1 && count <= MAX_DOC_PAGES {
		kit = kit_doc_create(data)
		if kit == nil {
			release_parts(data, provider, cg)
			return {}, Doc_Facts{status = .Invalid}
		}
		if kit_doc_locked(kit) || u64(kit_doc_page_count(kit)) != count {
			obj_release(kit)
			release_parts(data, provider, cg)
			return {}, Doc_Facts{status = .Invalid}
		}
	}
	doc = Doc{data = data, provider = provider, cg = cg, kit = kit}
	facts = Doc_Facts{status = .Ok, page_count = count, major = i32(major), minor = i32(minor)}
	return
}

native_close :: proc(doc: ^Doc) {
	NS.scoped_autoreleasepool()
	if doc == nil {
		return
	}
	obj_release(doc.kit)
	release_parts(doc.data, doc.provider, doc.cg)
	doc^ = {}
}

// Raw crop and media rectangles and the raw rotation of a one-based page.
native_geometry :: proc(doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
	NS.scoped_autoreleasepool()
	if doc.cg == nil || page < 1 {
		return {}, {}, 0, false
	}
	pg := CGPDFDocumentGetPage(doc.cg, uint(page))
	if pg == nil {
		return {}, {}, 0, false
	}
	return CGPDFPageGetBoxRect(pg, BOX_CROP), CGPDFPageGetBoxRect(pg, BOX_MEDIA), CGPDFPageGetRotationAngle(pg), true
}

// Copies min(length, max_units) UTF-16 units of the page string into a buffer
// from `a` and reports the full length. A nil or empty string is a blank page.
native_text :: proc(doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
	NS.scoped_autoreleasepool()
	kit := cast(^PDFDocument)doc.kit
	if kit == nil || page < 1 {
		return Page_Units{status = .Missing}
	}
	pg := kit_doc_page(kit, uint(page) - 1)
	if pg == nil {
		return Page_Units{status = .Missing}
	}
	s := kit_page_string(pg)
	if s == nil {
		return Page_Units{status = .Ok}
	}
	length := u64(ns_string_length(s))
	if length == 0 {
		return Page_Units{status = .Ok}
	}
	take := min(length, max_units)
	if take > u64(max(int)) / 2 {
		return Page_Units{status = .No_Memory}
	}
	buf, err := make([]u16, int(take), a)
	if err != nil {
		return Page_Units{status = .No_Memory}
	}
	ns_string_copy_units(s, raw_data(buf), NS.Range{0, NS.UInteger(take)})
	return Page_Units{status = .Ok, units = buf, total_units = length}
}
