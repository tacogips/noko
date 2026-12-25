# noko work

Edit a work board of one private store with explicit grants. Reads need no grant.

## Commands

```text
noko work register EDIT
noko work create EDIT KIND TITLE [PARENT]
noko work retitle EDIT TASK TITLE
noko work move EDIT TASK PARENT|none
noko work locate EDIT TASK PARENT
noko work unlocate EDIT TASK PARENT
noko work status EDIT TASK STATUS REVISION
noko work link EDIT FROM TO
noko work unlink EDIT FROM TO
noko work comment EDIT TASK BODY [REPLY]
noko work promote EDIT TASK COMMENT
noko work list READ
noko work lanes READ
noko work show READ TASK
noko work tree READ ROOT DEPTH
noko work dependencies READ TASK
noko work depend EDIT TASK REQUIRED
noko work undepend EDIT TASK REQUIRED
noko work unblock EDIT TASK REVISION
noko work assign EDIT --request HEX --signature HEX
noko work deliver EDIT --request HEX --signature HEX
noko work accept EDIT --request HEX --signature HEX
noko work reject EDIT --request HEX --signature HEX
noko work retry EDIT --request HEX --signature HEX
noko work supersede EDIT --request HEX --signature HEX
noko work reopen EDIT --request HEX --signature HEX
noko work handover-show READ TASK
noko work serve --store ROOT --topic TOPIC --once
noko work deliverable-record --store DIR --topic TOPIC --task N --revision R --generation G --attempt A --delivery HEX --accept HEX --profile local --target local --operation noko.work.deliverable-record --write --expected VERSION < FRAME
noko work deliverable-list --store DIR --topic TOPIC --task N --revision R --generation G --attempt A --delivery HEX --accept HEX [--after SEQ] [--limit N] [--json]
noko work deliverable-verify --store DIR --topic TOPIC --task N --revision R --generation G --attempt A --delivery HEX --accept HEX --id HEX [--export] [--json]
```

## Examples

```sh
noko work list --store "$DIR" --topic topic:general --json
noko work show --store "$DIR" --topic topic:general "$TASK"
```

## Notes

READ is `--store DIR --topic topic:SLUG [--json]`. EDIT is READ plus `--profile local --target local
--operation noko.work.ACTION --write --expected VERSION`, where VERSION comes from a read. Options
precede positionals. DIR is an existing private (0700) directory. The signed handover actions also
take `--request HEX --signature HEX`, made offline; no private key is read.
`noko work --help` and `noko work serve --help` print exact syntax, and each action takes `--help`.
Exit 0 ok, unchanged or empty, 1 otherwise, 2 usage. See `noko help board`.
