package runstore
import "core:testing"
@(test)
committed_rejects_invalid_capability :: proc(t: ^testing.T) {
 _, _, status := committed(-1, 1)
 testing.expect(t, status.reason == .Invalid)
}
