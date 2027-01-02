package main

// The byte corpus of corpus.py. check.py requires the two to be identical.

CORPUS_N :: 8

PARENT :: "canary-p7q say \"hi\" back\\slash\nnext\ttab\rcr \b\f\x01 é 日本 \U0001F600 " + X60
PLAIN_PARENT :: "plain parent " + Z80
GOOD :: "canary-r3zshort \"r\" \\ \n\t\b\f\x01 é \U0001F600"

X10 :: "xxxxxxxxxx"
X60 :: X10 + X10 + X10 + X10 + X10 + X10
Z10 :: "zzzzzzzzzz"
Z80 :: Z10 + Z10 + Z10 + Z10 + Z10 + Z10 + Z10 + Z10
Y10 :: "yyyyyyyyyy"
// Frame of the refusal handover and 99 bytes equals the parent frame.
Y99 :: Y10 + Y10 + Y10 + Y10 + Y10 + Y10 + Y10 + Y10 + Y10 + "yyyyyyyyy"
// The overflow handover line is two bytes shorter.
Y101 :: Y99 + "yy"
S10 :: "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01"
GROWN :: S10 + S10 + S10 + S10

corpus :: proc(code: int) -> string {
	switch code {
	case 1: return PARENT
	case 2: return PLAIN_PARENT
	case 3: return GOOD
	case 4: return "ok"
	case 5: return GROWN
	case 6: return Y99
	case 7: return Y101
	case 8: return "no"
	}
	return ""
}
