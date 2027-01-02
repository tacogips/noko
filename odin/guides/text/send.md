# noko send

Hand one instruction to a real local agent, or to a private local host that the owner enrolled.

## Commands

```text
noko send TEXT --authorize-launch --agent PROFILE --executable EXE [--home DIR] [--model MODEL] [--access LEVEL] [--working-dir DIR] [--topic SLUG] [--deadline-ms N] [--local] [--detach] [--output text|json|jsonl]
noko send --serve [--once]
noko send TEXT --host DIR [--topic SLUG] [--working-dir DIR] [--local | --node ENV] [--after ID]... [--detach | --immediate] [--output text|json|jsonl]
noko send --resume ID --host DIR [--output text|json|jsonl]
noko send --status ID --host DIR [--output text|json|jsonl]
```

## Examples

```sh
noko send "$TASK" --authorize-launch --agent codex --executable "$CODEX" --working-dir "$WORK"
noko send --status "$ID" --host "$HOST"
```

## Notes

PROFILE is claude-code, codex, antigravity, cursor, pi-rpc, cursor-acp, kiro-acp, opencode-acp or
muse-acp. An agent starts only with `--authorize-launch`. LEVEL is read-only, workspace-write or
danger-full-access, and the default is full access: pass a narrower level when the task allows it.
`--detach` needs a running `noko send --serve`. See `noko send --help`.
Exit 0 success, 1 failure, 2 usage. Follow agents with `noko help drone`.
