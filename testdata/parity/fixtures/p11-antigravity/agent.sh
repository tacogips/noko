#!/bin/sh
# Synthetic `agy` stream-json agent. The answer lists every argument except the
# prompt, so both products are compared on the command line they build. The
# reported total differs from input plus output.
args=
for arg in "$@"; do
  case $arg in
    -p=*) args="$args -p" ;;
    *) args="$args $arg" ;;
  esac
done
args=${args# }
printf '%s\n' '{"event":"step_update","step_update":{"conversation_id":"synthetic-conversation","step_index":0,"state":"DONE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"synthetic.txt"},"output":"synthetic"}}}'
printf '{"event":"step_update","step_update":{"conversation_id":"synthetic-conversation","step_index":1,"state":"ACTIVE","step_type":"agent_response","text_delta":"%s"}}\n' "$args"
printf '{"event":"result","result":{"conversation_id":"synthetic-conversation","status":"SUCCESS","response":"%s","usage":{"input_tokens":7,"output_tokens":3,"total_tokens":42}}}\n' "$args"
