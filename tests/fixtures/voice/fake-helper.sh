#!/bin/sh
if [ "$1" = devices ]; then
  printf '%s\n' '[{"uid":"test-mic","name":"Test microphone","default":true}]'
  exit 0
fi
if [ "$1" != capture ] || [ "$2" != --device ] || [ "$3" != test-mic ]; then
  printf '%s\n' '{"error":"unexpected device"}' >&2
  exit 1
fi
printf '%s\n' '{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}'
# One 1.2 second frame: 400 ms of tone followed by 800 ms of silence.
printf '\000\226\000\000'
i=0
while [ "$i" -lt 6400 ]; do printf '\020\047'; i=$((i + 1)); done
i=0
while [ "$i" -lt 12800 ]; do printf '\000\000'; i=$((i + 1)); done
