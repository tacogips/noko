package agentquota

// Parse the reviewed RFC3339 subset without locale or floating point. Offset
// arithmetic is signed so instants before the epoch are rejected, not wrapped.
@(private)
rfc3339_ms :: proc(s: string) -> (u64, bool) {
 if len(s) < 20 { return 0, false }
 if s[4] != '-' || s[7] != '-' || (s[10] != 'T' && s[10] != 't') || s[13] != ':' || s[16] != ':' { return 0, false }
 y, ok1 := time_digits(s, 0, 4)
 m, ok2 := time_digits(s, 5, 2)
 d, ok3 := time_digits(s, 8, 2)
 h, ok4 := time_digits(s, 11, 2)
 minute, ok5 := time_digits(s, 14, 2)
 sec, ok6 := time_digits(s, 17, 2)
 if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6) || y < 1970 || m < 1 || m > 12 || h > 23 || minute > 59 || sec > 59 { return 0, false }
 lengths := [12]int{31,28,31,30,31,30,31,31,30,31,30,31}
 leap := y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
 if leap { lengths[1] = 29 }
 if d < 1 || d > lengths[m-1] { return 0, false }
 days: i64
 for year := 1970; year < y; year += 1 {
  days += 365
  if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) { days += 1 }
 }
 for month := 0; month < m-1; month += 1 { days += i64(lengths[month]) }
 days += i64(d-1)
 pos := 19
 millis := 0
 if pos < len(s) && s[pos] == '.' {
  pos += 1
  start := pos
  for pos < len(s) && s[pos] >= '0' && s[pos] <= '9' {
   if pos-start >= 3 { return 0, false }
   millis = millis * 10 + int(s[pos]-'0')
   pos += 1
  }
  count := pos-start
  if count == 0 { return 0, false }
  for count < 3 { millis *= 10; count += 1 }
 }
 offset: i64
 if pos < len(s) && (s[pos] == 'Z' || s[pos] == 'z') {
  pos += 1
 } else {
  if pos+6 != len(s) || (s[pos] != '+' && s[pos] != '-') || s[pos+3] != ':' { return 0, false }
  oh, a := time_digits(s, pos+1, 2)
  om, b := time_digits(s, pos+4, 2)
  if !a || !b || oh > 23 || om > 59 { return 0, false }
  offset = i64(oh*60+om)*60
  if s[pos] == '-' { offset = -offset }
  pos += 6
 }
 if pos != len(s) { return 0, false }
 seconds := days*86400 + i64(h*3600+minute*60+sec) - offset
 if seconds < 0 || seconds > 253402300799 { return 0, false }
 return u64(seconds)*1000 + u64(millis), true
}

@(private)
time_digits :: proc(s: string, start, count: int) -> (int, bool) {
 if start < 0 || count < 0 || start+count > len(s) { return 0, false }
 n := 0
 for i in start..<start+count {
  if s[i] < '0' || s[i] > '9' { return 0, false }
  n = n*10 + int(s[i]-'0')
 }
 return n, true
}
