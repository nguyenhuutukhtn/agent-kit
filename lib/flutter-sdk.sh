#!/usr/bin/env bash
# Shared private Flutter SDK preparation for agent-codex and agent-kit warm.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"

flutter_sdk_prepare() { # ROOT HOST_FLUTTER ERROR_PREFIX; sets FLUTTER_SDK_COPY
    local flutter_root flutter_version flutter_parent flutter_tmp copy_status cp_reflink
    local sdk_root=$1 host_flutter=$2 error_prefix=$3

    host_flutter=$("$AGENT_KIT_PYTHON" - "$host_flutter" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
    ) || {
        echo "$error_prefix: cannot resolve flutter executable" >&2
        return 2
    }
    flutter_root=$(cd -P "$(dirname "$host_flutter")/.." 2>/dev/null && pwd) || {
        echo "$error_prefix: cannot resolve Flutter SDK root" >&2
        return 2
    }
    [[ -f "$flutter_root/bin/flutter" ]] || {
        echo "$error_prefix: invalid Flutter SDK (bin/flutter is missing)" >&2
        return 2
    }
    flutter_version=$("$AGENT_KIT_PYTHON" - "$flutter_root" <<'PY'
import json, os, sys
root = sys.argv[1]
value = ""
try:
    with open(os.path.join(root, "bin", "cache", "flutter.version.json"), encoding="utf-8") as handle:
        data = json.load(handle)
        candidate = data.get("frameworkVersion", "") if isinstance(data, dict) else ""
        if isinstance(candidate, str):
            value = candidate.strip()
except (OSError, ValueError, TypeError):
    pass
if not value:
    try:
        with open(os.path.join(root, "version"), encoding="utf-8") as handle:
            value = handle.readline().strip()
    except OSError:
        pass
if not value or value in (".", "..") or "/" in value or "\\" in value or "\0" in value:
    raise SystemExit(2)
print(value)
PY
    ) || {
        echo "$error_prefix: cannot determine Flutter SDK version" >&2
        return 2
    }

    "$AGENT_KIT_PYTHON" - "$sdk_root" "$error_prefix" <<'PY' || return 2
import os, sys
root, prefix = sys.argv[1:]
for path in (os.path.join(root, "build"), os.path.join(root, "build", "flutter-sdk")):
    label = os.path.relpath(path, root)
    if os.path.lexists(path) and os.path.islink(path):
        raise SystemExit(prefix + ": refusing symlinked " + label)
    if os.path.lexists(path) and not os.path.isdir(path):
        raise SystemExit(prefix + ": refusing non-directory " + label)
    if not os.path.exists(path):
        os.mkdir(path, 0o755)
PY

    flutter_parent="$sdk_root/build/flutter-sdk"
    FLUTTER_SDK_COPY="$flutter_parent/$flutter_version"
    if [[ -L "$FLUTTER_SDK_COPY" || ( -e "$FLUTTER_SDK_COPY" && ! -d "$FLUTTER_SDK_COPY" ) ]]; then
        echo "$error_prefix: refusing symlinked or non-directory build/flutter-sdk/$flutter_version" >&2
        return 2
    fi
    [[ ! -d "$FLUTTER_SDK_COPY" ]] || return 0
    flutter_tmp=$(mktemp -d "$flutter_parent/.tmp.XXXXXX") || {
        echo "$error_prefix: cannot create Flutter SDK temporary directory" >&2
        return 1
    }
    cp_reflink=()
    if cp --help 2>/dev/null | grep -q -- '--reflink'; then cp_reflink=(--reflink=auto); fi
    (
        trap 'rm -rf "$flutter_tmp"' EXIT HUP INT TERM
        cp -a ${cp_reflink[@]+"${cp_reflink[@]}"} "$flutter_root/." "$flutter_tmp/"
        copy_status=$?
        if ((copy_status != 0)); then
            echo "$error_prefix: failed to copy Flutter SDK" >&2
            exit "$copy_status"
        fi
        if [[ -L "$FLUTTER_SDK_COPY" || ( -e "$FLUTTER_SDK_COPY" && ! -d "$FLUTTER_SDK_COPY" ) ]]; then
            echo "$error_prefix: refusing symlinked or non-directory build/flutter-sdk/$flutter_version" >&2
            exit 2
        fi
        [[ ! -d "$FLUTTER_SDK_COPY" ]] || exit 0
        mv "$flutter_tmp" "$FLUTTER_SDK_COPY"
        copy_status=$?
        if ((copy_status == 0)); then
            # A destination created in the final race window makes mv nest the
            # temp directory instead of renaming it on some platforms.
            nested_tmp="$FLUTTER_SDK_COPY/$(basename "$flutter_tmp")"
            if [[ -d "$nested_tmp" ]]; then
                rm -rf "$nested_tmp"
                [[ ! -L "$FLUTTER_SDK_COPY" && -f "$FLUTTER_SDK_COPY/bin/flutter" ]] && exit 0
                exit 1
            fi
            exit 0
        fi
        if [[ ! -L "$FLUTTER_SDK_COPY" && -d "$FLUTTER_SDK_COPY" && -f "$FLUTTER_SDK_COPY/bin/flutter" ]]; then
            exit 0
        fi
        exit "$copy_status"
    )
}
