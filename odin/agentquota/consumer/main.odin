package main

import "core:fmt"
import "core:os"
import "core:time"
import quota ".."

clock :: proc(ctx: rawptr) -> (u64, u64, bool) { return 1 + u64(time.duration_milliseconds(time.tick_since((^time.Tick)(ctx)^))), 1000, true }

main :: proc() {
 assert(len(os.args) == 3)
 fixture := os.args[1]
 cases := [?]struct { route: quota.Route, source: quota.Source, body: string, used: u64 } {
  {.Claude, .OAuth, `{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":125,"resets_at":"1970-01-01T00:00:02Z"},"extra_usage":{"is_enabled":true,"used_credits":125}}`, 0},
  {.Codex, .Wham, `{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":60}},"credits":{"unlimited":true,"balance":"12.5"}}`, 25_000_000},
  {.Codex, .Session, `{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}`, 100_000_000},
  {.Gemini, .Status, `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`, 75_000_000},
  {.Antigravity, .Status, `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`, 75_000_000},
  {.Muse, .Allowance, `{"allowance":{"observedAtMs":1000,"five_hour":{"used_percent":0}}}`, 0},
  {.Kiro, .Text, `Trial credits: 25/100`, 25_000_000},
 }
 for c, i in cases {
  transports := [?]quota.Transport{.Response, .Process}
  for transport in transports {
   r: quota.Reader
   assert(quota.init(&r, u64(i+1)))
   key := quota.Key{route = c.route, source = c.source, transport = transport, account = u64(i+10), generation = 9}
   req := quota.Request{key = key, grant_id = 7, budget_ms = 1000, max_age_ms = 1000}
   grant := quota.Grant{key = key, id = 7, expiry_ms = 10000, executable = fixture, cwd = os.args[2], home = os.args[2]}
   origin := time.tick_now()
   ticket, code := quota.begin(&r, req, grant, quota.Clock{ctx = &origin, sample = clock})
   assert(code == .Ok)
   input := quota.Input{transport = transport}
   if transport == .Response { input.reply = {ticket = ticket, status = .Ok, bytes = transmute([]u8)c.body} }
   out := quota.acquire(&r, ticket, input)
   if out.code != .Ok { fmt.eprintf("%v %v: %v\n", c.route, transport, out.code); os.exit(1) }
   assert(out.snapshot.key == key && out.snapshot.window_count > 0)
   assert(out.snapshot.windows[0].used_percent.present && out.snapshot.windows[0].used_percent.value == c.used)
   assert(!out.snapshot.windows[0].reset_ms.present || c.route == .Codex)
   if c.route == .Claude {
    assert(out.snapshot.window_count == 2 && out.snapshot.any_limit_hit)
    first, second := out.snapshot.windows[0], out.snapshot.windows[1]
    assert(first.name == .Five_Hour && first.duration_seconds == {true, 18000})
    assert(first.remaining_percent == {true, 100_000_000} && !first.hit && !first.reset_ms.present)
    assert(second.name == .Seven_Day && second.duration_seconds == {true, 604800})
    assert(second.used_percent == {true, 125_000_000} && second.remaining_percent == {true, 0} && second.hit)
    assert(second.reset_ms == {true, 2000} && out.snapshot.earliest_reset_ms == {true, 2000})
    assert(out.snapshot.freshness == .Fresh && out.snapshot.credits.present)
    assert(out.snapshot.credits.unit == .USD && out.snapshot.credits.enabled == {true, true})
    assert(out.snapshot.credits.used == {true, 1_250_000} && !out.snapshot.credits.limit.present)
   }
   if c.route == .Gemini || c.route == .Antigravity {
    assert(out.snapshot.windows[0].remaining_percent == {true, 25_000_000})
    assert(!out.snapshot.windows[0].hit && !out.snapshot.any_limit_hit)
    assert(!out.snapshot.earliest_reset_ms.present && out.snapshot.freshness == .Fresh)
   }
   if c.source == .Session {
    assert(out.snapshot.freshness == .Stale && out.snapshot.any_limit_hit)
    assert(out.snapshot.windows[0].duration_seconds.present && out.snapshot.windows[0].duration_seconds.value == 18000)
    assert(out.snapshot.windows[0].reset_ms.present && out.snapshot.windows[0].reset_ms.value == 61000)
   }
   assert(quota.read(&r, ticket) == out)
   assert(!out.cleanup.lost && !out.cleanup.reap_failed && !out.cleanup.overrun)
  }
 }
 // A real child may write plausible data and then fail. Exit status must win,
 // and neither the returned outcome nor the reader may expose that data.
 failures := [?]struct { route: quota.Route, source: quota.Source, want: quota.Code } {
  {.Claude, .OAuth, .Missing_Auth}, {.Codex, .Wham, .Unauthorized},
  {.Gemini, .Status, .Rate_Limited}, {.Antigravity, .Status, .Unsupported},
  {.Muse, .Allowance, .Temporary},
 }
 failure_fixture := fmt.tprintf("%s.fail", fixture)
 for c, i in failures {
  r: quota.Reader
  assert(quota.init(&r, u64(100+i)))
  key := quota.Key{route = c.route, source = c.source, transport = .Process, account = 42, generation = 1}
  req := quota.Request{key = key, grant_id = 7, budget_ms = 1000, max_age_ms = 1000}
  grant := quota.Grant{key = key, id = 7, expiry_ms = 10000, executable = failure_fixture, cwd = os.args[2], home = os.args[2]}
  origin := time.tick_now()
  ticket, code := quota.begin(&r, req, grant, quota.Clock{ctx = &origin, sample = clock})
  assert(code == .Ok)
  out := quota.acquire(&r, ticket, quota.Input{transport = .Process})
  assert(out.code == c.want && out.snapshot.window_count == 0 && !out.snapshot.credits.present)
  assert(quota.read(&r, ticket).code == c.want)
  assert(!out.cleanup.lost && !out.cleanup.reap_failed && !out.cleanup.overrun)
 }
 fmt.println("seven route/source pairs passed both public transports; five process failures rejected output")
}
