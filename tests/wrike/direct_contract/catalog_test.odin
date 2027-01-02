package wrike_direct_contract

import "core:testing"
import directdoc "../../../odin/connectors/wrike/reader/direct"
import spec "../../../odin/connectors/wrike/spec"

@(test)
catalog_objects_fields_and_bounds :: proc(t: ^testing.T) {
	expected_objects := [?]struct {
		name:  string,
		count: int,
		first: directdoc.Field,
		last:  directdoc.Field,
	}{
		{"Task", 28, {"id", {"ID", .Required}}, {"metadata", {"MetadataEntry", .List_Required_Items}}},
		{"TaskDates", 5, {"type", {"String", .Plain}}, {"workOnWeekends", {"Boolean", .Plain}}},
		{"CustomFieldValue", 2, {"id", {"ID", .Required}}, {"value", {"String", .Plain}}},
		{"MetadataEntry", 2, {"key", {"String", .Required}}, {"value", {"String", .Plain}}},
		{"Folder", 19, {"id", {"ID", .Required}}, {"metadata", {"MetadataEntry", .List_Required_Items}}},
		{"ProjectDetail", 8, {"authorId", {"ID", .Plain}}, {"contractType", {"String", .Plain}}},
		{"Attachment", 16, {"id", {"ID", .Required}}, {"height", {"Int", .Plain}}},
		{"DownloadedFile", 3, {"path", {"String", .Required}}, {"contentType", {"String", .Plain}}},
		{"TaskConnection", 2, {"nodes", {"Task", .Required_List_Required_Items}}, {"pageInfo", {"PageInfo", .Required}}},
		{"PageInfo", 2, {"resultCount", {"Int", .Required}}, {"nextPageToken", {"String", .Plain}}},
	}

	testing.expect_value(t, directdoc.object_count(), len(expected_objects))

	total_fields := 0
	for expected, i in expected_objects {
		name, count, ok := directdoc.object_at(i)
		testing.expect(t, ok)
		testing.expect_value(t, name, expected.name)
		testing.expect_value(t, count, expected.count)
		total_fields += count

		first, fok := directdoc.field_at(i, 0)
		testing.expect(t, fok)
		testing.expect_value(t, first, expected.first)

		last, lok := directdoc.field_at(i, count - 1)
		testing.expect(t, lok)
		testing.expect_value(t, last, expected.last)

		for j in 0 ..< count {
			f, valid := directdoc.field_at(i, j)
			testing.expect(t, valid)
			testing.expect(t, f.name != "")
			testing.expect(t, f.result.name != "")
			testing.expect(t, f.result.wrap != .Invalid)
		}

		bad_low, low_ok := directdoc.field_at(i, -1)
		testing.expect(t, !low_ok)
		testing.expect_value(t, bad_low, directdoc.Field{})

		bad_high, high_ok := directdoc.field_at(i, count)
		testing.expect(t, !high_ok)
		testing.expect_value(t, bad_high, directdoc.Field{})
	}
	testing.expect_value(t, total_fields, 87)

	for bad in ([?]int{-1, len(expected_objects), 99}) {
		name, count, ok := directdoc.object_at(bad)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
		testing.expect_value(t, count, 0)
		f, fok := directdoc.field_at(bad, 0)
		testing.expect(t, !fok)
		testing.expect_value(t, f, directdoc.Field{})
	}
}

@(test)
catalog_roots_cover_exact_reader_operations :: proc(t: ^testing.T) {
	expected := #partial [spec.ID]directdoc.Ref{
		.Tasks_List           = {"TaskConnection", .Plain},
		.Tasks_Get            = {"Task", .Plain},
		.Folders_List         = {"Folder", .Required_List_Required_Items},
		.Folders_Get          = {"Folder", .Plain},
		.Attachments_List     = {"Attachment", .Required_List_Required_Items},
		.Attachments_Get      = {"Attachment", .Plain},
		.Attachments_Download = {"DownloadedFile", .Required},
	}

	read_count := 0
	for op in spec.ID {
		ref, ok := directdoc.root_at(op)
		want := expected[op]
		if want.wrap != .Invalid {
			read_count += 1
			testing.expect(t, ok)
			testing.expect_value(t, ref, want)
			testing.expect_value(t, spec.get(op).role, spec.Role.Reader)
		} else {
			testing.expect(t, !ok)
			testing.expect_value(t, ref, directdoc.Ref{})
		}
	}
	testing.expect_value(t, read_count, 7)
}
