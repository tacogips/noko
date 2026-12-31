package google_service_consumer

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import policy "../../odin/connectors/googleservice/policy"
import spec "../../odin/connectors/googleservice/spec"
import wire "../../odin/connectors/googleservice/wire"
import writer "../../odin/connectors/googleservice/writer"
import intent "../../odin/connectors/googleservice/intent"

@(test)
exclusive_marker :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "google-service-marker.*", context.allocator)
	if !testing.expect_value(t, err, os.Error(nil)) {return}
	defer delete(dir)
	defer {
		cleaned := os.remove_all(dir)
		testing.expect_value(t, cleaned, os.Error(nil))
	}
	name, copied := strings.clone_to_cstring(dir)
	if !testing.expect_value(t, copied, nil) {return}
	defer delete(name)
	fd := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return}
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	testing.expect_value(t, posix.fchmod(fd, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	key, same_key: intent.Key
	testing.expect(t, !intent.signing_key_at(fd, false, &key))
	testing.expect(t, key == {})
	testing.expect(t, intent.signing_key_at(fd, true, &key))
	testing.expect(t, key != {})
	testing.expect(t, intent.signing_key_at(fd, false, &same_key))
	testing.expect(t, key == same_key)
	priority_storage(t, fd, &key)
	testing.expect_value(t, posix.unlinkat(fd, intent.SIGNING_KEY_FILE, {}), posix.result.OK)
	testing.expect_value(t, posix.symlinkat("missing", fd, intent.SIGNING_KEY_FILE), posix.result.OK)
	testing.expect(t, !intent.signing_key_at(fd, true, &same_key))
	testing.expect(t, same_key == {})
	id := intent.ID{0 = 1}
	digest := intent.Digest{0 = 2}
	testing.expect_value(t, intent.marker_at(fd, id), intent.Marker.Absent)
	testing.expect_value(t, intent.consume_at(fd, id, digest), intent.Consumption.Durable)
	testing.expect_value(t, intent.marker_at(fd, id), intent.Marker.Present)
	testing.expect_value(t, intent.consume_at(fd, id, digest), intent.Consumption.Already_Consumed)
	testing.expect_value(t, intent.consume_at(fd, {}, digest), intent.Consumption.Uncertain)
	symlink_id := intent.ID{0 = 2}
	testing.expect_value(t, posix.symlinkat("missing", fd, "02000000000000000000000000000000.consumed"), posix.result.OK)
	testing.expect_value(t, intent.marker_at(fd, symlink_id), intent.Marker.Uncertain)
	testing.expect_value(t, intent.consume_at(fd, symlink_id, digest), intent.Consumption.Already_Consumed)
}

@(private)
priority_storage :: proc(t: ^testing.T, fd: posix.FD, key: ^intent.Key) {
	operands := spec.Operands{fields = {.Project, .Service}, project = "123", service = "api.example"}
	storage: wire.Storage
	request, built := writer.build(.Services_Enable, &operands, &storage)
	if !testing.expect(t, built) {return}
	binding := policy.Binding{"demo", {0 = 1}, .Writer, 1}
	id := intent.ID{0 = 19}
	plan, signed := intent.sign(id, .Services_Enable, binding, {}, {0 = 1}, request, 42, key)
	if !testing.expect(t, signed) {return}
	record, ok := intent.priority_plan_record(&plan, &operands)
	if !testing.expect(t, ok && intent.save_priority_at(fd, &record)) {return}
	testing.expect(t, !intent.save_priority_at(fd, &record))
	reopened: intent.Priority_Plan
	if !testing.expect(t, intent.load_priority_at(fd, id, &reopened)) {return}
	restored, args, decoded := intent.priority_view(&reopened)
	testing.expect(t, decoded && args == operands)
	testing.expect(t, intent.verify(&restored, .Services_Enable, binding, {}, request, plan.confirmation, 43, key))
	name :: "projects/123/operations/op"
	testing.expect(t, !intent.save_receipt_at(fd, id, plan.confirmation, key, .Pending, name))
	testing.expect_value(t, intent.consume_at(fd, id, plan.confirmation), intent.Consumption.Durable)
	testing.expect(t, intent.save_receipt_at(fd, id, plan.confirmation, key, .Pending, name))
	testing.expect(t, !intent.save_receipt_at(fd, id, plan.confirmation, key, .Succeeded, "projects/123/operations/other"))
	testing.expect(t, intent.save_receipt_at(fd, id, plan.confirmation, key, .Succeeded, name))
	testing.expect(t, !intent.save_receipt_at(fd, id, plan.confirmation, key, .Failed, name))
	receipt, complete := intent.load_receipt_at(fd, id, plan.confirmation, key)
	testing.expect(t, complete && receipt.state == .Succeeded)
	testing.expect_value(t, string(receipt.operation[:receipt.length]), name)
	wrong := key^
	wrong[0] = 1 if wrong[0] == 0 else 0
	_, invalid := intent.load_receipt_at(fd, id, plan.confirmation, &wrong)
	testing.expect(t, !invalid)
}
