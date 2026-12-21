#+private
#+build darwin
package pdfcli

import pdf "../../vendor/odin-pdf"

// Keep CLI policy here. Refuse encrypted files, even if already unlocked.
// Avoid loading PDFKit before the command's page-count limit passes.
native_load :: proc(bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
	return pdf.open_bytes(bytes, {text=want_text, text_page_limit=MAX_DOC_PAGES})
}

native_geometry :: pdf.geometry
native_close :: pdf.close
native_text :: pdf.text
native_outline :: pdf.outline
