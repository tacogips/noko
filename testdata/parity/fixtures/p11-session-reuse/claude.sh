#!/bin/sh
# Synthetic Claude Code agent. Its answer reports the conversation the product
# asked it to resume and whether the session start prompt reached it, and its
# conversation id names the one it continued, so a chain of steps is visible.
resume=none
previous=
for arg in "$@"; do
  if [ "$previous" = "--resume" ]; then resume=$arg; fi
  previous=$arg
done
input=$(cat)
case "$* $input" in
  *START*) start=yes ;;
  *) start=no ;;
esac
id="conv-after-$resume"
text="resume=$resume start=$start"
printf '{"type":"system","subtype":"init","session_id":"%s"}\n' "$id"
printf '{"type":"assistant","session_id":"%s","message":{"role":"assistant","content":[{"type":"text","text":"%s"}],"usage":{"input_tokens":1,"output_tokens":1}}}\n' "$id" "$text"
printf '{"type":"result","subtype":"success","is_error":false,"session_id":"%s","result":"%s","usage":{"input_tokens":1,"output_tokens":1}}\n' "$id" "$text"
