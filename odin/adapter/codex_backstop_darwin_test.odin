#+test
#+build darwin
package adapter

import "core:testing"
import codex "../../vendor/miko/codex"

@(test)
test_codex_backstop_budget :: proc(t: ^testing.T) {
 opts: codex.Options
 for c in ([?]struct{remaining, want: u64}{
  {0, 1000}, {25, 1025}, {300_000, 301_000},
  {u64(codex.MAX_TIME_MS), u64(codex.MAX_TIME_MS)},
  {max(u64), u64(codex.MAX_TIME_MS)},
 }) {
  configure_codex_backstop(&opts, c.remaining)
  testing.expect_value(t, opts.startup_ms, c.want)
  testing.expect_value(t, opts.turn_ms, c.want)
 }
}
