// Prints the address decisions of odin/connectors/transport for the table of
// proofs/Address.lean. The gate compares the two byte for byte.
package main

import "core:fmt"
import "core:os"
import transport "../../../odin/connectors/transport"

Block4 :: struct {
	first: u32,
	bits:  uint,
}

BLOCKS4 := [?]Block4 {
	{0x00000000, 8}, {0x0a000000, 8}, {0x64400000, 10}, {0x7f000000, 8}, {0xa9fe0000, 16},
	{0xac100000, 12}, {0xc0000000, 24}, {0xc0000200, 24}, {0xc0586300, 24}, {0xc0a80000, 16},
	{0xc6120000, 15}, {0xc6336400, 24}, {0xcb007100, 24}, {0xe0000000, 3},
}

Block6 :: struct {
	first: u128,
	bits:  uint,
}

v4 :: proc(n: u32) {
	a := transport.ipv4(u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n))
	fmt.printfln("v4 %d.%d.%d.%d %d", a.b[0], a.b[1], a.b[2], a.b[3], int(transport.address_public(a)))
}

v6 :: proc(n: u128) {
	a := transport.Address{v6 = true}
	for i in 0 ..< 16 {a.b[i] = u8(n >> uint(120 - 8 * i))}
	fmt.print("v6 ")
	for b in a.b {fmt.printf("%02x", b)}
	fmt.printfln(" %d", int(transport.address_public(a)))
}

main :: proc() {
	if len(os.args) > 1 {
		if len(os.args) != 2 || os.args[1] != "collect" {os.exit(2)}
		collection_vectors()
		return
	}
	for k in BLOCKS4 {
		size := u64(1) << (32 - k.bits)
		if k.first != 0 {v4(k.first - 1)}
		v4(k.first)
		v4(u32(u64(k.first) + size - 1))
		if u64(k.first) + size < 1 << 32 {v4(u32(u64(k.first) + size))}
	}
	blocks6 := [?]Block6 {
		{u128(0x20000000) << 96, 3},
		{u128(0x20010000) << 96, 23},
		{u128(0x20010db8) << 96, 32},
		{u128(0x20020000) << 96, 16},
		{u128(0x3ff00000) << 96, 12},
	}
	for k in blocks6 {
		size := u128(1) << (128 - k.bits)
		v6(k.first - 1)
		v6(k.first)
		v6(k.first + size - 1)
		v6(k.first + size)
	}
	mapped := u128(0xffff) << 32
	for k in BLOCKS4 {v6(mapped + u128(k.first))}
	v6(mapped + 0x08080808)
	v6(u128(0x0064ff9b) << 96 + 0x08080808)
	v6(1)
	v6(u128(0xfe80) << 112 + 1)
	v6(u128(0xfc00) << 112 + 1)
	v6(u128(0xff02) << 112 + 1)
	v4(0x08080808)
	v6(u128(0x26064700) << 96 + 0x1111)
	v6(u128(0x20014860) << 96 + u128(0x48600000) << 32 + 0x8888)
}
