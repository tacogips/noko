#!/bin/sh
set -eu
export LC_ALL=C
unset CDPATH

fail() {
    printf '%s\n' 'Apple helper installation refused. Use a trusted source tree and the pinned project Python.' >&2
    exit 1
}

usage() {
    printf '%s\n' 'Usage: /bin/sh odin/connectors/applehelper/stage.sh [--python-root PREFIX] BIN_DIR IDENTITY' >&2
    exit 1
}

offline=no
case "$#" in
    2) [ "$1" != --python-root ] || usage ;;
    4)
        [ "$1" = --python-root ] || usage
        case "$2" in
            *//*|*/./*|*/../*) fail ;;
            /3.13.18|/*/3.13.18) python_root=$2 ;;
            *) fail ;;
        esac
        offline=yes
        shift 2
        ;;
    *) usage ;;
esac
[ "$(/usr/bin/uname -s)" = Darwin ] || fail
uid=$(/usr/bin/id -u) || fail

# The legacy form uses only the account database home and the project pin.
if [ "$offline" = no ]; then
    account_home=$(/usr/bin/id -P "$uid" | /usr/bin/awk -F: 'NF == 10 {print $9}')
    [ -n "$account_home" ] || fail
    python_root="$account_home/.local/share/mise/installs/python/3.13.18"
fi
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

trusted_attributes() {
    [ ! -L "$1" ] || fail
    attrs=$(/usr/bin/stat -f '%u %Op %l' "$1" 2>/dev/null) || fail
    # The stat format produces only numbers separated by spaces.
    IFS=' '
    set -- $attrs
    [ "$#" -eq 3 ] || fail
    safe_mode "$1" "$2"
    path_owner=$1
    path_mode=$2
    path_links=$3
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
        trusted_attributes "$path"
        case "$rest" in
            */*) [ -d "$path" ] || fail; rest=${rest#*/} ;;
            *) [ -f "$path" ] && [ "$path_links" = 1 ] || fail; break ;;
        esac
    done
}

trusted_tree() {
    tree=$1
    shift
    unsafe=$(/usr/bin/find -P "$tree" \
        \( ! -type d ! -type f -o -perm +06022 -o \( ! -user root ! -user "$uid" \) "$@" \) \
        -print -quit 2>/dev/null) || fail
    [ -z "$unsafe" ] || fail
}

script=$0
while [ "${script#./}" != "$script" ]; do script=${script#./}; done
case "$script" in
    /*) ;;
    *) cwd=$(/bin/pwd -P) || fail; script="${cwd%/}/$script" ;;
esac
installer="${script%/*}/install.py"
trusted_attributes /
trusted_file "$installer"
trusted_file "$python"
[ -x "$python" ] || fail
trusted_file "$python_root/lib/libpython3.13.dylib"
zip="$python_root/lib/python313.zip"
if [ -L "$zip" ] || [ -e "$zip" ]; then trusted_file "$zip"; fi
stdlib="$python_root/lib/python3.13"
[ ! -L "$stdlib" ] && [ -d "$stdlib" ] || fail
if [ "$offline" = yes ]; then
    trusted_attributes "$python_root"
    [ "$path_owner" = "$uid" ] && [ "$((0$path_mode & 07777))" -eq "$((0700))" ] || fail
    # The component walk above already rejected links and traversal.
    physical_root=$(cd -P "$python_root" && /bin/pwd -P) || fail
    [ "$physical_root" = "$python_root" ] || fail
    trusted_tree "$python_root" -o \( -type f ! -links 1 \)
else
    trusted_tree "$stdlib"
fi

# CPython can consult configuration beside its executable, library or prefix
# before install.py gets control. Refuse even dangling redirect entries.
for redirect in \
    "$python_root/pyvenv.cfg" "$python_root/bin/pyvenv.cfg" \
    "$python_root/bin/python3._pth" "${python}._pth" \
    "$python_root/lib/libpython3.13._pth" "$python_root/lib/libpython3.13.dylib._pth" \
    "$python_root/pybuilddir.txt" "$python_root/bin/pybuilddir.txt" \
    "$python_root/Modules/Setup.local" "$python_root/bin/Modules/Setup.local"
do
    [ ! -L "$redirect" ] && [ ! -e "$redirect" ] || fail
done
exec /usr/bin/env -i LC_ALL=C "$python" -I -B -S "$installer" "$1" "$2"
