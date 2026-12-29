package google_service_consumer

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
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
