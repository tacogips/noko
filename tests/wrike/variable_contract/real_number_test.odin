package wrike_variable_contract

import "core:testing"

@(private)
expect_page_size_image :: proc(t: ^testing.T, size: int, digits: string, digit_count: int) {
	prefix :: `{"scope":{"accountId":"X"},"page":{"pageSize":`
	suffix :: `}}`
	#assert(len(prefix) + len(suffix) == 48)
	expected: [len(prefix) + 4 + len(suffix)]u8
	n := copy(expected[:], prefix)
	n += copy(expected[n:], digits)
	n += copy(expected[n:], suffix)
	expect_saved_image(t, saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, digits}),
		{op = .Tasks_List, target = {.Account, "X"}, page_size = size}, string(expected[:n]), 48 + digit_count)
}

@(test)
real_page_size_decimal_domain :: proc(t: ^testing.T) {
	for size in 1..=1000 {
		// Compute each digit from its place value, without a formatter or parser.
		digits: [4]u8
		count := 0
		for place in ([?]int{1000, 100, 10, 1}) {
			if size < place do continue
			digits[count] = '0' + u8((size / place) % 10)
			count += 1
		}
		decimal := string(digits[:count])
		expect_real_scalar(t, "page size", decimal, size, decimal, count)
		expect_page_size_image(t, size, decimal, count)
	}
}

@(test)
real_page_size_decimal_literals :: proc(t: ^testing.T) {
	for row in ([?]struct {size: int, digits: string, count: int}{
		{1, "1", 1},
		{9, "9", 1},
		{10, "10", 2},
		{99, "99", 2},
		{100, "100", 3},
		{101, "101", 3},
		{109, "109", 3},
		{110, "110", 3},
		{999, "999", 3},
		{1000, "1000", 4},
	}) {
		expect_real_scalar(t, "literal page size", row.digits, row.size, row.digits, row.count)
		expect_page_size_image(t, row.size, row.digits, row.count)
	}
	// The saved spelling is present in both cases and must reach direct_request.
	expect_request_refusal(t, "explicit zero", saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, "+000"}))
	expect_request_refusal(t, "first unsigned overflow",
		saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, "18446744073709551616"}))
}
