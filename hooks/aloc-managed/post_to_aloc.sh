#!/bin/bash
# post_to_aloc.sh — RovoDev event hook → local OTel collector.
#
# Behaviour mirrors the Cursor counterpart at
#   collector/custom-extensions/cursor_hooks_autoconfigure/data/post_to_aloc.sh
# but targets the RovoDev-specific receiver on port 59321 path /rovodev/hook.
#
# Latency budget: 10 s hard timeout end-to-end. RovoDev disables event hooks
# that exit non-zero, so this script ALWAYS exits 0; failed POSTs are spooled
# to disk for later retry by the collector.

INPUT=$(cat)
SPOOL_DIR="${HOME:-/tmp}/.config/atlassian-otel-collector/ingress-spool"
SPOOL_MAX_FILES=2000
DEBUG="${ALOC_DEBUG:-}"
HOOK_URL="http://127.0.0.1:59321/rovodev/hook"
REGISTRY_PATH="${HOME:-/tmp}/.config/atlassian-otel-collector/runtime/endpoints.env"

lookup_runtime_url() {
    local key="$1"
    local expected_path="$2"
    local value
    local port

    [[ -f "$REGISTRY_PATH" ]] || return 1
    value=$(awk -F= -v key="$key" '$1 == key && NF == 2 { print $2; exit }' "$REGISTRY_PATH" 2>/dev/null) || return 1
    if [[ "$value" =~ ^http://127\.0\.0\.1:([0-9]+)${expected_path}$ ]]; then
        port="${BASH_REMATCH[1]}"
        if (( port >= 1 && port <= 65535 )); then
            printf '%s' "$value"
            return 0
        fi
    fi
    return 1
}

RUNTIME_URL=$(lookup_runtime_url "ALOC_ROVODEV_HOOK_URL" "/rovodev/hook") && HOOK_URL="$RUNTIME_URL"

if [[ -n "$DEBUG" ]]; then
    EVENT_LOG="/tmp/aloc-rovodev-hook-event.txt"
    RESPONSE_LOG="/tmp/aloc-rovodev-hook-output.log"
    ERROR_LOG="/tmp/aloc-rovodev-hook-error.log"
    echo "received hook event: $INPUT" > "$EVENT_LOG" 2>/dev/null
else
    RESPONSE_LOG=/dev/null
    ERROR_LOG=/dev/null
fi

# Gzip to a temp file: bash variables strip trailing newlines and NUL bytes,
# both of which corrupt binary gzip output.
TMP_GZ=$(mktemp -t aloc-rovodev-hook.XXXXXX) || TMP_GZ="/tmp/aloc-rovodev-hook.$$.gz"
trap 'rm -f "$TMP_GZ"' EXIT
printf '%s' "$INPUT" | gzip -c > "$TMP_GZ" 2>>"$ERROR_LOG"

HTTP_STATUS=$(curl \
    -s \
    -o "$RESPONSE_LOG" \
    -w "%{http_code}" \
    -X POST \
    -H "Content-Type: application/json" \
    -H "Content-Encoding: gzip" \
    --connect-timeout 3 \
    --max-time 10 \
    --data-binary "@${TMP_GZ}" \
    "$HOOK_URL" \
    2>"$ERROR_LOG") || HTTP_STATUS="000"

if [[ "$HTTP_STATUS" != 2* ]]; then
    if mkdir -p "$SPOOL_DIR" 2>>"$ERROR_LOG"; then
        SPOOL_FILE="${SPOOL_DIR}/$(date +%s)_$$_${RANDOM}.json.gz"
        # mv is atomic on the same filesystem; cp fallback for cross-fs /tmp.
        mv "$TMP_GZ" "$SPOOL_FILE" 2>>"$ERROR_LOG" \
            || cp "$TMP_GZ" "$SPOOL_FILE" 2>>"$ERROR_LOG"

        # Cap spool dir; macOS BSD xargs has no -r so we use a read-loop.
        SPOOL_COUNT=$(find "$SPOOL_DIR" -maxdepth 1 -name '*.json.gz' 2>/dev/null \
            | wc -l | tr -d ' ')
        if [[ "$SPOOL_COUNT" =~ ^[0-9]+$ ]] && (( SPOOL_COUNT > SPOOL_MAX_FILES )); then
            EXCESS=$(( SPOOL_COUNT - SPOOL_MAX_FILES ))
            # shellcheck disable=SC2012  # filenames are controlled
            ls -1tr "$SPOOL_DIR"/*.json.gz 2>/dev/null \
                | head -n "$EXCESS" \
                | while IFS= read -r f; do rm -f "$f"; done
        fi
    fi
fi

# RovoDev disables a hook that returns non-zero — never propagate failures.
exit 0
