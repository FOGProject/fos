#!/bin/bash
# Registration helpers shared by fog.man.reg and fog.replacehost.
#
# Source it after funcs.sh. fogLogin() needs callServer, $web, $sysuuid and
# $mac from the caller.
#
# A kernel-line variable is exported, and a login must not reach the environment
# of another program. So the names that hold it are not exported.
export -n user64 pass64
user64=""
pass64=""
fogAuthed=""
# Asks for a FOG GUI login until the server accepts it, three tries at most.
# On success sets user64/pass64 for the registration POST and fogAuthed=1,
# and returns 0. Asks nothing again once a login was accepted.
# Both domain join and imaging need it: the server copies the domain join
# account onto the new host only for a signed-in operator
# (GHSA-97vv-f7hc-rp5m).
fogLogin() {
    [[ -n $fogAuthed ]] && return 0
    local ret=""
    local retry=3
    # Local, so the plaintext password does not outlive this function.
    local +x username=""
    local +x password=""
    while [[ ! $retry -eq 0 ]]; do
        echo " * Enter FOG GUI Username and Password"
        echo -n "    Username: "
        # read trims leading and trailing blanks, as the web UI trims every
        # posted value, so the two agree on what the password is.
        read -r username
        echo -n "    Password: "
        read -rs password
        # Quoted printf, not a bare echo: word splitting and globbing changed
        # a password holding spaces, '*' or '?', or one spelled -n or -e, so a
        # correct login read as invalid. The tr joins base64's 76-column wrap.
        user64=$(printf '%s' "$username" | base64 | tr -d '\n')
        pass64=$(printf '%s' "$password" | base64 | tr -d '\n')
        callServer "${web}service/checkcredentials.php" "sysuuid=${sysuuid}&mac=$mac&username=$user64&password=$pass64"
        ret="${serverBody:-$serverReason}"
        case $ret in
            '#!ok')
                echo
                fogAuthed=1
                return 0
                ;;
            '#!il')
                let retry-=1
                echo
                echo " * Error: Invalid Login! ($retry remaining)"
                ;;
            '#!rl')
                # The server rate limits this endpoint after
                # repeated bad credentials and answers '#!rl'
                # until the window expires. Without this case it
                # fell through to "Unexpected response from
                # server", which sends the user looking for a
                # network fault instead of waiting.
                let retry-=1
                echo
                echo " * Error: Too many failed logins. Wait a few minutes and try again."
                ;;
            *)
                let retry-=1
                echo
                echo " * Error: Unexpected response from server ($retry remaining)"
                ;;
        esac
    done
    # A rejected login must not reach the registration POST.
    user64=""
    pass64=""
    return 1
}
