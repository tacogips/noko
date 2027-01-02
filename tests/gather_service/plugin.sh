# Invoked by the installed plugin's real, confined process guard.
root="$NOKO_PLUGIN_STATE_DIR"
attempt=1
until (set -C; printf '%d\n' "$$" > "$root/process-plugin-$attempt"); do
    test -f "$root/process-plugin-$attempt" && test "$attempt" -lt 3 || exit 92
    attempt=$((attempt + 1))
done
input=$(/bin/cat) || exit 90
test "$input" = '[{"deps":[],"id":"a"}]' || exit 91
printf '%s' "$input" > "$root/request-plugin-$attempt" || exit 93
printf '{"pid":%d,"input":%s}\n' "$$" "$input" > "$root/start-plugin-$attempt" || exit 94
n=0
while test ! -e "$root/release-plugin-$attempt"; do
    test "$n" -lt 450 || exit 98
    n=$((n + 1))
    /bin/sleep 0.1
done
printf '{"ids":["a"]}'
