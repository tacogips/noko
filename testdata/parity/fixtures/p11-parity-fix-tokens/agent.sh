#!/bin/sh
# Synthetic Claude Code agent. Like the real CLI it reports input and output
# tokens and no total of its own.
cat >/dev/null 2>&1
printf '%s\n' '{"type":"system","subtype":"init","session_id":"synthetic-session"}'
printf '%s\n' '{"type":"assistant","session_id":"synthetic-session","message":{"role":"assistant","content":[{"type":"text","text":"{\"result\":\"synthetic\"}"}],"usage":{"input_tokens":7,"output_tokens":3}}}'
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"synthetic-session","result":"{\"result\":\"synthetic\"}","usage":{"input_tokens":7,"output_tokens":3}}'
