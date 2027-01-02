package catalog

// The stored event time, UTC RFC3339 with whole seconds.

import "core:fmt"
import "core:time"

@(private)
TIMESTAMP_BYTES :: len("YYYY-MM-DDTHH:MM:SSZ")

// The result borrows out, which holds at least TIMESTAMP_BYTES.
@(private)
utc_timestamp :: proc(out: []u8, at: time.Time) -> string {
 year, month, day := time.date(at)
 hour, minute, second := time.clock_from_time(at)
 return fmt.bprintf(out, "%04d-%02d-%02dT%02d:%02d:%02dZ", year, int(month), day, hour, minute, second)
}

@(private)
valid_timestamp :: proc(text: string) -> bool {
 shape := "0000-00-00T00:00:00Z"
 if len(text) != len(shape) { return false }
 for i in 0..<len(shape) {
  if shape[i] == '0' {
   if text[i] < '0' || text[i] > '9' { return false }
  } else if text[i] != shape[i] { return false }
 }
 two :: proc(s: string, at: int) -> int { return int(s[at] - '0') * 10 + int(s[at + 1] - '0') }
 year := two(text, 0) * 100 + two(text, 2)
 month, day := two(text, 5), two(text, 8)
 if month < 1 || month > 12 || day < 1 { return false }
 leap := year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
 days := [12]int{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
 limit := days[month - 1]
 if month == 2 && leap { limit += 1 }
 return day <= limit && two(text, 11) < 24 && two(text, 14) < 60 && two(text, 17) < 60
}
