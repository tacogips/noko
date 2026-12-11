#!/bin/sh
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize"}' | "$PARITY_AGENT"
