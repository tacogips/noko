#!/bin/sh
# Synthetic `agy` that reports a failed result and exits unsuccessfully.
printf '%s\n' '{"event":"result","result":{"conversation_id":"synthetic-conversation","status":"ERROR","response":"must not appear"}}'
exit 1
