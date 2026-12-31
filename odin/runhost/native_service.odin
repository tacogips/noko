package runhost

import "core:crypto/sha2"
import "core:mem"
import ocr "../connectors/documentocr/spec"
import wrike "../connectors/wrike/spec"
import fpl "../flowplan"

// The host owns ctx until join. Callbacks are synchronous and borrow all
// arguments. Binding samples the current authority without launching work.
Native_Service_Adapter :: struct {
	ctx: rawptr,
	bind: proc(rawptr, fpl.Native_Op, fpl.Native_View, ^Service_Grant, Native_Connector_Preview, bool) -> ([32]u8, bool),
	run: proc(rawptr, ^Native_Dispatch, []u8, mem.Allocator) -> (int, Native_Result),
}

@(private)
Service_Config :: struct {
	preview: Native_Connector_Preview,
	binding: [32]u8,
}

@(private)
native_service_seal :: proc(s: ^Session, prior: [32]u8) -> [32]u8 {
	h: sha2.Context_256
	sha2.init_256(&h)
	#partial switch g in s.native_grant.service {
	case Native_Wrike_Grant:
		catalog_launch_hash_text(&h, "noko-native-wrike-grant-1")
		for field in ([7]string{wrike.get(g.operation).name, g.account, g.create_grant,
		                         g.reader_account, g.reader_grant, g.apply, g.confirm}) {
			catalog_launch_hash_text(&h, field)
		}
	case Resend_Grant:
		catalog_launch_hash_text(&h, "noko-native-resend-grant-1")
		for field in ([11]string{g.grant, g.account, g.read_grant, g.create_grant, g.headers_grant,
		                          g.body_grant, g.key, g.state_account, g.state_grant, g.apply, g.confirm}) {
			catalog_launch_hash_text(&h, field)
		}
		catalog_launch_hash_number(&h, u64(g.paid))
	case DocumentOCR_Grant:
		domain := "noko-native-document-ocr-v1beta3-grant-1" if g.version == .V1beta3 else "noko-native-document-ocr-v1-grant-1"
		catalog_launch_hash_text(&h, domain)
		for field in ([9]string{ocr.get(g.operation).operation, ocr.version_text(g.version), g.account,
		                         g.reader_account, g.reader_grant, g.storage_account, g.input_read, g.apply, g.confirmation}) {
			catalog_launch_hash_text(&h, field)
		}
		for field in g.storage_grants {catalog_launch_hash_text(&h, field)}
		catalog_launch_hash_number(&h, u64(g.paid))
	case Docs_Grant:
		catalog_launch_hash_text(&h, "noko-native-docs-grant-1")
		catalog_launch_hash_number(&h, u64(g.operation))
		for field in ([4]string{g.account, g.apply, g.confirm, g.read_grant}) {
			catalog_launch_hash_text(&h, field)
		}
		catalog_launch_hash_number(&h, u64(g.has_read))
	case Sheets_Grant:
		catalog_launch_hash_text(&h, "noko-native-sheets-grant-1")
		catalog_launch_hash_number(&h, u64(g.operation))
		for field in ([4]string{g.account, g.apply, g.confirm, g.read_grant}) {
			catalog_launch_hash_text(&h, field)
		}
		catalog_launch_hash_number(&h, u64(g.has_read))
	case Drive_Grant:
		catalog_launch_hash_text(&h, "noko-native-drive-grant-1")
		catalog_launch_hash_number(&h, u64(g.operation))
		for field in ([6]string{g.account, g.apply, g.confirm, g.read_grant, g.create_grant, g.overwrite_grant}) {
			catalog_launch_hash_text(&h, field)
		}
		catalog_launch_hash_number(&h, u64(g.has_read))
		catalog_launch_hash_number(&h, u64(g.has_create))
		catalog_launch_hash_number(&h, u64(g.has_overwrite))
	case Calendar_Grant:
		catalog_launch_hash_text(&h, "noko-native-calendar-grant-1")
		catalog_launch_hash_number(&h, u64(g.operation))
		for field in ([3]string{g.account, g.apply, g.confirm}) {
			catalog_launch_hash_text(&h, field)
		}
	case Gmail_Action_Grant:
		catalog_launch_hash_text(&h, "noko-native-gmail-action-grant-1")
		catalog_launch_hash_number(&h, u64(g.operation))
		for field in ([6]string{g.account, g.apply, g.confirm, g.create_grant, g.reader_grant, g.target}) {
			catalog_launch_hash_text(&h, field)
		}
		catalog_launch_hash_number(&h, u64(g.has_create))
		catalog_launch_hash_number(&h, u64(g.has_reader))
		catalog_launch_hash_number(&h, u64(g.has_target))
		catalog_launch_hash_number(&h, u64(g.store_read))
		catalog_launch_hash_number(&h, u64(g.allowance))
	}
	preview := s.native_service.preview
	if social := social_grant_view(&s.native_grant.service); social.op != .Invalid {
		social_hash_preview(&h, social.op, preview)
		social_hash_grant(&h, social)
	}
	legacy := prior
	for field in ([7]string{NATIVE_CATALOG_OWNER, preview.snapshot.id, preview.step,
	                         transmute(string)preview.snapshot.authority[:], transmute(string)preview.source[:],
	                         transmute(string)preview.instance[:], transmute(string)legacy[:]}) {
		catalog_launch_hash_text(&h, field)
	}
	catalog_launch_hash_number(&h, u64(preview.snapshot.sequence))
	catalog_launch_hash_text(&h, transmute(string)s.native_identity[:])
	out: [32]u8
	sha2.final(&h, out[:])
	return out
}
