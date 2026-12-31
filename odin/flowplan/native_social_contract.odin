package flowplan

// The compiler consumes only the family specs, never their effect executors.
import x "../connectors/x/spec"
import youtube "../connectors/youtube/spec"
import thread "../connectors/thread/spec"
import instagram "../connectors/instagram/spec"
import tiktokbusiness "../connectors/tiktokbusiness/spec"
import googlemarketing "../connectors/googlemarketing/spec"
import googleanalytics "../connectors/googleanalytics/spec"
import metamarketing "../connectors/metamarketing/spec"

SOCIAL_NATIVE_VERSION :: 1

// An executable, saved-capable row from a family spec. Zero ID refuses.
Social_Row :: struct {
	id: u16,
	name: string, // exact canonical local spelling, excluding the family
	approval: bool,
}

// The compiler supplies checked literals. A decoder may return strings
// borrowing plan storage, but cannot retain this cursor or allocate operands.
Social_Literal :: struct {
	@(private="file") tape: []Token,
	@(private="file") pool, source: []u8,
	@(private="file") index: u32,
}

Social_Literal_Kind :: enum u8 {Invalid, Object, Array, Text, Number, Boolean, Null}

Social_File_Ref :: struct {
	path: string,
	length: u64,
	sha256: [32]u8,
}

X_View :: struct {
	version: u8,
	operation: x.ID,
	account: string,
	operands: x.Operands,
}

YouTube_View :: struct {
	version: u8,
	operation: youtube.ID,
	account: string,
	operands: youtube.Operands,
}

Thread_View :: struct {
	version: u8,
	operation: thread.ID,
	account: string,
	operands: thread.Operands,
}

Instagram_View :: struct {
	version: u8,
	operation: instagram.ID,
	account: string,
	operands: instagram.Operands,
}

TikTok_Business_View :: struct {
	version: u8,
	operation: tiktokbusiness.ID,
	account: string,
	operands: tiktokbusiness.Operands,
}

Google_Marketing_View :: struct {
	version: u8,
	operation: googlemarketing.ID,
	account: string,
	operands: googlemarketing.Operands,
}

Google_Analytics_View :: struct {
	version: u8,
	operation: googleanalytics.ID,
	account: string,
	operands: googleanalytics.Operands,
}

Meta_Marketing_View :: struct {
	version: u8,
	operation: metamarketing.ID,
	account: string,
	operands: metamarketing.Operands,
}

