#+test

package decoder

import companion "../../../odin/companion"

VOICE_BYTES :: #load("../oracle-voice.manifest.v1", string)
APPLE_BYTES :: #load("../oracle-apple.manifest.v1", string)
BOTH_BYTES :: #load("../oracle-both.manifest.v1", string)

MAGIC :: "noko.companions.v1"
COMMIT :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
STORAGE_DIGEST :: "64fe53547c695e38de8f6f10e8c2f62b99e4f5c248a552efd35a35910eae9302"
STORAGE_ID :: "com.tacogips.noko.storage"
STORAGE_CDHASH :: "4444444444444444444444444444444444444444"
BIN_ROW :: "bin dir 0700 0 - - -\n"

// Offset checks use literal field widths and these decimal spellings.
// All expectations are independent of the decoder and fixture loading.
Expected_Row :: struct {
	member: companion.Member,
	wire_length: string,
}

Fixture :: struct {
	name, raw, build: string,
	selection: companion.Selection,
	count: int,
	rows: [14]Expected_Row,
}

BIN :: Expected_Row{{"bin", .Dir, .None, 0o700, 0, "-", "-", "-"}, "0"}
STORAGE :: Expected_Row{{
	"bin/noko-storage", .Exe, .Storage, 0o755, 16, STORAGE_DIGEST, STORAGE_ID, STORAGE_CDHASH,
}, "16"}
VOICE_HOST :: Expected_Row{{
	"bin/noko", .Exe, .Host, 0o755, 19,
	"b6811f2784bdb47b63ae73f3985a40aee010b2bc119963f674f64627397d068d",
	"com.tacogips.noko", "1111111111111111111111111111111111111111",
}, "19"}
APPLE_HOST :: Expected_Row{{
	"bin/noko", .Exe, .Host, 0o755, 19,
	"909c503d00120610a1f0400059e3d8cf23456380b0d25c7d56f22de703262b17",
	"com.tacogips.noko", "2222222222222222222222222222222222222222",
}, "19"}
BOTH_HOST :: Expected_Row{{
	"bin/noko", .Exe, .Host, 0o755, 18,
	"7de79922ce160e327a00b9c785b4c87a432b44302c99b447ce1888367c4e7487",
	"com.tacogips.noko", "3333333333333333333333333333333333333333",
}, "18"}

APP :: Expected_Row{{"bin/NokoAppleNotifier.app", .Dir, .None, 0o755, 0, "-", "-", "-"}, "0"}
CONTENTS :: Expected_Row{{"bin/NokoAppleNotifier.app/Contents", .Dir, .None, 0o755, 0, "-", "-", "-"}, "0"}
PLIST :: Expected_Row{{
	"bin/NokoAppleNotifier.app/Contents/Info.plist", .File, .None, 0o644, 14,
	"513ff812698ec1fabb9a28215ee30f0c9afec410e788a60cc07945b163cb5734", "-", "-",
}, "14"}
MACOS :: Expected_Row{{"bin/NokoAppleNotifier.app/Contents/MacOS", .Dir, .None, 0o755, 0, "-", "-", "-"}, "0"}
NOTIFIER :: Expected_Row{{
	"bin/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier", .Exe, .Apple, 0o755, 23,
	"85546e3cb08dea53c95903ec1f75dc28b587f924ed88b4fdda5b23443270376b",
	"com.tacogips.noko-apple.notifier", "6666666666666666666666666666666666666666",
}, "23"}
SIGNATURE_DIR :: Expected_Row{{
	"bin/NokoAppleNotifier.app/Contents/_CodeSignature", .Dir, .None, 0o755, 0, "-", "-", "-",
}, "0"}
CODE_RESOURCES :: Expected_Row{{
	"bin/NokoAppleNotifier.app/Contents/_CodeSignature/CodeResources", .File, .None, 0o644, 22,
	"9fe31f66aa3e20622c5730339d282a1130c8a06e361233e20810486c9d59e569", "-", "-",
}, "22"}

LIBEXEC :: Expected_Row{{"libexec", .Dir, .None, 0o700, 0, "-", "-", "-"}, "0"}
NOKO_LIBEXEC :: Expected_Row{{"libexec/noko", .Dir, .None, 0o700, 0, "-", "-", "-"}, "0"}
CAPTURE :: Expected_Row{{
	"libexec/noko/noko-voice-capture", .Exe, .Voice, 0o755, 22,
	"5bd6488df29ef46b69ebba7766c9913108c99cc108c22b0afb3b98544eb0ccac",
	"dev.noko.voice-capture", "5555555555555555555555555555555555555555",
}, "22"}
SIDECAR :: Expected_Row{{
	"libexec/noko/noko-voice-capture.sha256", .File, .None, 0o600, 65,
	"3f82fe09b65a5d3a62e408edb2fd2fa73cb190e805b4e49decfd0a3b42d19cdb", "-", "-",
}, "65"}

FIXTURES :: [3]Fixture{
	{
		"voice", VOICE_BYTES, "1111111111111111111111111111111111111111111111111111111111111111",
		.Voice, 7, {BIN, VOICE_HOST, STORAGE, LIBEXEC, NOKO_LIBEXEC, CAPTURE, SIDECAR, {}, {}, {}, {}, {}, {}, {}},
	},
	{
		"apple", APPLE_BYTES, "2222222222222222222222222222222222222222222222222222222222222222",
		.Apple, 10,
		{BIN, APP, CONTENTS, PLIST, MACOS, NOTIFIER, SIGNATURE_DIR, CODE_RESOURCES, APPLE_HOST, STORAGE,
		 {}, {}, {}, {}},
	},
	{
		"both", BOTH_BYTES, "3333333333333333333333333333333333333333333333333333333333333333",
		.Both, 14,
		{BIN, APP, CONTENTS, PLIST, MACOS, NOTIFIER, SIGNATURE_DIR, CODE_RESOURCES, BOTH_HOST, STORAGE,
		 LIBEXEC, NOKO_LIBEXEC, CAPTURE, SIDECAR},
	},
}
