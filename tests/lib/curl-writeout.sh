# Shared by the curl doubles in tests/checks/. Sourced, never run.
#
# callServer() asks curl for a write-out string (-w) after the body, and reads
# the header value and the status off the end of it. A double that hardcodes
# that shape keeps passing when the string changes. This builds the tail from
# the -w string callServer really passed, so a change to it changes the double.
#
#   curl_writeout <http_code> <x-fog-shutdown value> <curl argv...>
#
# FAKE_NEXT is the x-fog-next value, empty when unset (an absent header).
# FAKE_TASK is the x-fog-task value, the same way, and FAKE_HOST_MAC is the
# x-fog-host-mac value.
#
# Prints the -w string with its variables expanded, and nothing when there is no
# -w. Returns 99 when the string uses a variable the double does not know. The
# stub exits with it, callServer sees a transport failure (its curl stderr goes
# to /dev/null, so the message below is for a direct run), and the test fails
# instead of passing on a literal.
curl_writeout() {
    local code="$1" shut="$2" fmt="" out
    shift 2
    while [[ $# -gt 0 ]]; do
        [[ $1 == -w ]] && { fmt="$2"; shift; }
        shift
    done
    out="${fmt//'%header{x-fog-shutdown}'/$shut}"
    out="${out//'%header{x-fog-next}'/${FAKE_NEXT-}}"
    out="${out//'%header{x-fog-task}'/${FAKE_TASK-}}"
    out="${out//'%header{x-fog-host-mac}'/${FAKE_HOST_MAC-}}"
    out="${out//'%{http_code}'/$code}"
    if [[ $out == *'%{'* || $out == *'%header{'* ]]; then
        echo "curl double: unknown write-out variable in: $fmt" >&2
        return 99
    fi
    printf '%s' "$out"
}
