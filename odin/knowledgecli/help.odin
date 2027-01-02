package knowledgecli

// Pure help for exactly `noko knowledge --help` or `-h`. It names every
// action with its syntax and gaps; it reads nothing and grants nothing.
HELP :: "noko knowledge: local user notes in one private store directory (no daemon, no network)\n" +
	"\n" +
	"ordinary forms use the private store and search index under $HOME/.noko/nokoapp/knowledge:\n" +
	"  noko knowledge add --library L --notebook N (--file PATH | --stdin) [--topic T] [--tag CLASS:VALUE]...\n" +
	"  noko knowledge update ID --expected-revision R (--file PATH | --stdin)\n" +
	"  noko knowledge show ID [--output text|json]\n" +
	"  noko knowledge list [--library L] [--notebook N] [--topic T] [--category knowledge|chat-log] [--output text|json]\n" +
	"  noko knowledge search QUERY [--topic T] [--class C] [--limit N] [--output text|json]\n" +
	"  noko knowledge attach ID --file PATH [--media-type TYPE/SUBTYPE]\n" +
	"  noko knowledge link SRC DST\n" +
	"\n" +
	"explicit forms (chosen by --store or any option only they have):\n" +
	"\n" +
	"SCOPE (every action) = --store ABS --library L --notebook B and exactly one of --topic T | --topicless\n" +
	"  ABS is the absolute path of an existing private (0700) directory you own, with no links in the path.\n" +
	"  Notes are matched by literal scope and topic presence; other scopes, system and chat material are never visible.\n" +
	"  ID, revision and version are canonical decimals; you choose a new note ID yourself.\n" +
	"\n" +
	"reads (optional --output text|json; output is escaped and token-looking secrets are redacted):\n" +
	"  noko knowledge list SCOPE [--after ID] [--limit 1..100] [--category knowledge|chat-log]\n" +
	"  noko knowledge find SCOPE --title TEXT          first note whose title slug equals TEXT's\n" +
	"  noko knowledge show SCOPE ID\n" +
	"  noko knowledge related SCOPE ID                 outgoing links to notes you can read\n" +
	"  noko knowledge export SCOPE ID --revision R --raw-stdout > FILE       Markdown bytes, unframed\n" +
	"  noko knowledge read-attachment SCOPE ID --revision R --digest HEX --raw-stdout > FILE\n" +
	"\n" +
	"writes (each needs --actor user --version V --revision R and the matching --confirm):\n" +
	"  CONSENT = --actor user --version V --revision R --confirm VERB user ID LIBRARY NOTEBOOK (topic T|topicless) V R [PEER P]\n" +
	"  noko knowledge create SCOPE ID CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]...   R is 0\n" +
	"  noko knowledge edit SCOPE ID CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]... | --clear-tags\n" +
	"  noko knowledge attach SCOPE ID CONSENT --media-type TYPE/SUBTYPE (--file ABS | --stdin)\n" +
	"  noko knowledge link SCOPE ID PEER CONSENT --peer-revision P        PEER P appears in --confirm\n" +
	"  noko knowledge delete SCOPE ID CONSENT\n" +
	"  V is the store version a list or show printed (0 for an empty store); R the note revision shown.\n" +
	"  A stale version or revision changes nothing: refresh, then confirm again.\n" +
	"\n" +
	"named local scopes (all require --store ABS and accept --output text|json):\n" +
	"  noko knowledge source create N --store ABS --generation 0 --library L --notebook B --topicless --actor user --confirm create user N 0 L B topicless\n" +
	"  noko knowledge source list --store ABS\n" +
	"  noko knowledge source inspect N --store ABS\n" +
	"  noko knowledge source test N --store ABS --generation G\n" +
	"  noko knowledge source rotate N --store ABS --generation G --library L --notebook B --topic T --actor user --confirm rotate user N G L B topic T\n" +
	"  noko knowledge source revoke N --store ABS --generation G --actor user --confirm revoke user N G\n" +
	"  noko knowledge list --store ABS --source N --generation G [--after ID] [--limit 1..100] [--category CATEGORY]\n" +
	"  noko knowledge find --store ABS --source N --generation G --title TEXT\n" +
	"  A name is 1 to 64 ASCII bytes, starts with a lowercase letter, and may contain lowercase letters, digits, underscores and hyphens.\n" +
	"  Create starts at generation 1. Rotate and revoke advance it by one. Revoked names stay retired.\n" +
	"  For create or rotate choose --topic T or --topicless and repeat the corresponding scope in --confirm.\n" +
	"  Missing, revoked and stale names fail without output. Inspect resolves the current generation after an uncertain write.\n" +
	"  Named selectors require an explicit private store and cannot be mixed with literal scope selectors.\n" +
	"\n" +
	"limits: Markdown 16 MiB of NUL-free UTF-8, attachments 32 MiB, 64 tags, title query 1024 bytes, page 100.\n" +
	"explicit gaps: no system notes, no body or ranked search, no indexes, no remote access, no topic moves.\n" +
	"exit: 0 success, 1 failure (reason and retry advice on stderr), 2 usage.\n"
