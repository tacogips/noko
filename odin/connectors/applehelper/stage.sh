#!/bin/sh
set -eu
export LC_ALL=C
unset CDPATH

fail() {
    printf '%s\n' 'Apple helper installation refused. Use a trusted source tree and the pinned project Python.' >&2
    exit 1
}

if [ "$#" -ne 2 ]; then
    printf '%s\n' 'Usage: sh odin/connectors/applehelper/stage.sh BIN_DIR IDENTITY' >&2
    exit 1
fi
[ "$(/usr/bin/uname -s)" = Darwin ] || fail
uid=$(/usr/bin/id -u) || fail

# Bootstrap from the account database and the project pin, without PATH or
# mise shims/configuration. The Python installer takes descriptor custody.
account_home=$(/usr/bin/id -P "$uid" | /usr/bin/awk -F: 'NF == 10 {print $9}')
[ -n "$account_home" ] || fail
python_root="$account_home/.local/share/mise/installs/python/3.13.18"
python="$python_root/bin/python3.13"

safe_mode() {
    case "$1" in
        0|"$uid") ;;
        *) fail ;;
    esac
    case "$2" in
        ''|*[!0-7]*) fail ;;
        *) [ "$((0$2 & 06022))" -eq 0 ] || fail ;;
    esac
}

trusted_file() {
    case "$1" in
        /*) rest=${1#/} ;;
        *) fail ;;
    esac
    path=
    while :; do
        leaf=${rest%%/*}
        case "$leaf" in
            ''|.|..) fail ;;
        esac
        path="$path/$leaf"
        [ ! -L "$path" ] || fail
        attrs=$(/usr/bin/stat -f '%u %Op %l' "$path" 2>/dev/null) || fail
        # The stat format produces only numbers separated by spaces.
        IFS=' '
        set -- $attrs
        [ "$#" -eq 3 ] || fail
        safe_mode "$1" "$2"
        case "$rest" in
            */*) [ -d "$path" ] || fail; rest=${rest#*/} ;;
            *) [ -f "$path" ] && [ "$3" = 1 ] || fail; break ;;
        esac
    done
}

script=$0
while [ "${script#./}" != "$script" ]; do script=${script#./}; done
case "$script" in
    /*) ;;
    *) cwd=$(/bin/pwd -P) || fail; script="${cwd%/}/$script" ;;
esac
installer="${script%/*}/install.py"
trusted_file "$installer"
trusted_file "$python"
[ -x "$python" ] || fail
trusted_file "$python_root/lib/libpython3.13.dylib"
for cfg in "$python_root/pyvenv.cfg" "$python_root/bin/pyvenv.cfg"; do
    [ ! -e "$cfg" ] && [ ! -L "$cfg" ] || fail
done
zip="$python_root/lib/python313.zip"
if [ -e "$zip" ] || [ -L "$zip" ]; then trusted_file "$zip"; fi
stdlib="$python_root/lib/python3.13"
[ -d "$stdlib" ] || fail
unsafe=$(/usr/bin/find -P "$stdlib" \
    \( ! -type d ! -type f -o -perm +06022 -o \( ! -user root ! -user "$uid" \) \) \
    -print -quit 2>/dev/null) || fail
[ -z "$unsafe" ] || fail
exec /usr/bin/env -i LC_ALL=C "$python" -I -B -S "$installer" "$1" "$2"
