#!/bin/bash
export initversion=19800101
. /usr/share/fog/lib/partition-funcs.sh
. /usr/share/fog/lib/ipv6-funcs.sh
REG_LOCAL_MACHINE_XP="/ntfs/WINDOWS/system32/config/system"
REG_LOCAL_MACHINE_7="/ntfs/Windows/System32/config/SYSTEM"
# 1 to turn on massive debugging of partition table restoration
[[ -z $ismajordebug ]] && ismajordebug=0
#If a sub shell gets invoked and we lose kernel vars this will reimport them
for var in $(cat /proc/cmdline); do
	var=$(echo "${var}" | awk -F= '{name=$1; gsub(/[+][_][+]/," ",$2); gsub(/"/,"\\\"", $2); value=$2; if (length($2) == 0 || $0 !~ /=/ || $0 ~ /nvme_core\.default_ps_max_latency_us=/) {print "";} else {printf("%s=%s", name, value)}}')
    [[ -z $var ]] && continue;
    # || : so a word that fails (a.b=1, a=x;b=1) never ends a set -e shell (fos#254)
    eval "export ${var}" 2>/dev/null || :
done
# The kernel line can define a function named for a builtin (declare, unset,
# builtin). It can export that function to every child process. It can alias a
# builtin, or turn one off. Any of these makes the builtin do nothing. Then
# the ct* assignments and checks for the HTTPS deploy (fos#126) would keep
# values from the kernel line. So every such function and alias goes here.
# This block runs before anything below runs a builtin.
# POSIX mode finds a special builtin (unset) before a function of that name.
# An assignment is not a command, so no function can stop either step.
# POSIX mode also expands aliases. So these lines quote each command name
# (\unset) and run no keyword until unalias. unalias runs before
# fogBuiltinNames is defined. So this order stops a simple alias from
# rewriting it. A step that can fail (a readonly function or variable) runs
# in a subshell first. In POSIX mode the failure ends the shell.
# contentShellSafe() repeats the POSIX entry and unset -f in a subshell,
# checks that enable -n and alias print nothing, and changes nothing in the
# caller. HTTPS stays off when it fails. The guard is not a boundary. The
# kernel line still runs commands here; see the boundary in the HTTPS section.
#
# BASHOPTS is a variable, so no function or alias can change what it reads.
# Entering and leaving POSIX mode changes shopt options. In bash 5.2 and
# later, inherit_errexit stays on. interactive_comments and sourcepath stay
# on. shift_verbose and expand_aliases go off. The restore below puts back
# each of these options except expand_aliases. A post-download script with
# set -e then sees the shell it saw before this block.
fogShellOpts="$BASHOPTS"
( POSIXLY_CORRECT=1 ) 2>/dev/null && POSIXLY_CORRECT=1
( \unset -f unalias ) 2>/dev/null && \unset -f unalias
( \unset -f enable ) 2>/dev/null && \unset -f enable
\enable unalias 2>/dev/null
\unalias -a 2>/dev/null
#
# $@ is the command to run with every bash builtin name as its arguments
fogBuiltinNames() {
    "$@" . : [ alias bg bind break builtin caller cd command compgen complete \
        compopt continue declare dirs disown echo enable eval exec exit export \
        false fc fg getopts hash help history jobs kill let local logout \
        mapfile popd printf pushd pwd read readarray readonly return set shift \
        shopt source suspend test times trap true type typeset ulimit umask \
        unalias unset wait
}
( fogBuiltinNames \unset -f ) 2>/dev/null && fogBuiltinNames \unset -f
fogBuiltinNames \enable 2>/dev/null
( \unset POSIXLY_CORRECT ) 2>/dev/null && \unset POSIXLY_CORRECT
# POSIX mode changes these options without updating BASHOPTS, so the value
# saved above is the value before the guard. Leaving POSIX mode turns
# expand_aliases off in a script. When the guard enters POSIX mode, it leaves
# it, and expand_aliases is off. Otherwise expand_aliases keeps the value it
# had. If unalias could not run (enable and unalias both turned off), an alias
# is left. With expand_aliases on, that alias could rewrite contentShellSafe()
# below.
for fogOpt in inherit_errexit interactive_comments shift_verbose sourcepath; do
    if [[ :$fogShellOpts: == *:"$fogOpt":* ]]; then
        shopt -s "$fogOpt"
    else
        shopt -u "$fogOpt"
    fi
done 2>/dev/null
unset fogOpt fogShellOpts 2>/dev/null
# The winuser= of the kernel line as the loop above decoded it, before a reply of
# the server can change $winuser. The server codes some account names as $'...'
# (kernelWord()). kernelLineTask() reads this.
fogLineWinuser="${winuser-}"
# Only a reply of the server names the task of this boot, never the kernel line.
# The two files below hold the reply. See taskIdField().
[[ " $(cat /proc/cmdline 2>/dev/null)" == *[[:space:]]fogtaskid=* ]] && unset -v fogtaskid || :
### If USB Boot device we need a way to get the kernel args properly
[[ $boottype == usb && -f /tmp/hinfo.txt ]] && . /tmp/hinfo.txt
# continueIntoTask() writes this file when a registration runs straight into its
# deploy. It is read here, after the kernel arguments above, so it overrides them
# (mode=manreg would otherwise send the deploy back into registration). Every
# script sources this file again, so the override reaches each of them.
[[ -f /tmp/hinfo.continue ]] && . /tmp/hinfo.continue
# hostless=1: the server has no registered host for this machine, so FOS skips
# the steps that need one (a check-in with no boot token, the hostname change).
# FOG 1.8 and older send the same flag as capone=1, and fog.capone exports it.
if [[ $capone == 1 ]]; then
    export hostless=1
fi
# Unsets the four fogcontent* names that the kernel-line loop above can export
# (fogcontenttoken=x). FOS reads the HTTPS content values only from
# /tmp/fogcontent.vars (readContentVars()), so a kernel-line value is never
# read. This keeps it out of every child of a shell that sources this file,
# such as the post-download scripts. The server's strip of these names from the
# kernel line is hygiene, not the boundary.
# -n first: a nameref then loses only its name, and the variable it points at
# keeps its value (the pattern of contentCleanup()). Each unset runs in a
# subshell first: unset fails on a readonly name, and under set -e or in POSIX
# mode (unset is a special builtin) that failure ends the shell. A readonly name
# stays set, and nothing reads it. A readonly nameref keeps its name, and
# unset -v would then unset the variable it points at, so -v is skipped while
# the name is still a nameref ([[ -R ]]). Always returns 0.
# The lines are unrolled: a kernel-line "readonly n" would break a for n loop.
clearCmdlineContentNames() {
    ( \unset -n fogcontenturl ) 2>/dev/null && \unset -n fogcontenturl
    [[ -R fogcontenturl ]] || { ( \unset -v fogcontenturl ) 2>/dev/null && \unset -v fogcontenturl; }
    ( \unset -n fogcontentpin ) 2>/dev/null && \unset -n fogcontentpin
    [[ -R fogcontentpin ]] || { ( \unset -v fogcontentpin ) 2>/dev/null && \unset -v fogcontentpin; }
    ( \unset -n fogcontenttoken ) 2>/dev/null && \unset -n fogcontenttoken
    [[ -R fogcontenttoken ]] || { ( \unset -v fogcontenttoken ) 2>/dev/null && \unset -v fogcontenttoken; }
    ( \unset -n fogcontentmanifest ) 2>/dev/null && \unset -n fogcontentmanifest
    [[ -R fogcontentmanifest ]] || { ( \unset -v fogcontentmanifest ) 2>/dev/null && \unset -v fogcontentmanifest; }
    return 0
}
# After the kernel-line loop, the builtin guard and the two files above, so
# unset is the real builtin. Every script that sources this file reaches it.
clearCmdlineContentNames
# Below Are non parameterized functions
# These functions will run without any arguments
#
# Clears thes creen unless its a debug task
clearScreen() {
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            clear
            ;;
    esac
}
# Displays the nice banner along with the running version
displayBanner() {
    # Cosmetic -- the banner just shows a blank version when this fails, and a
    # banner is no place to raise an error -- but it goes through callServer so
    # there is exactly one way FOS talks to the server.
    callServer "${web}service/getversion.php"
    version="$serverBody"
    echo "   =================================="
    echo "   ===        ====    =====      ===="
    echo "   ===  =========  ==  ===   ==   ==="
    echo "   ===  ========  ====  ==  ====  ==="
    echo "   ===  ========  ====  ==  ========="
    echo "   ===      ====  ====  ==  ========="
    echo "   ===  ========  ====  ==  ===   ==="
    echo "   ===  ========  ====  ==  ====  ==="
    echo "   ===  =========  ==  ===   ==   ==="
    echo "   ===  ==========    =====      ===="
    echo "   =================================="
    echo "   ===== Free Opensource Ghost ======"
    echo "   =================================="
    echo "   ============ Credits ============="
    echo "   = https://fogproject.org/Credits ="
    echo "   =================================="
    echo "   == Released under GPL Version 3 =="
    echo "   =================================="
    echo "   Version: $version"
    echo "   Init Version: $initversion"
    echo "   Kernel Version: $(uname -r)"
    printClientAddresses
}
# Prints the global addresses of one interface, or of all of them, with commas
# and without the prefix length.
interfaceAddresses() {
    ip -o addr show ${1:+dev} ${1:+"$1"} 2>/dev/null | awk '
        ($3 == "inet" || $3 == "inet6") && / scope global / {
            split($4, a, "/")
            if (a[1] !~ /^(127\.|169\.254\.|fe80:|::1$)/) list = list (list == "" ? "" : ", ") a[1]
        }
        END {if (list != "") print list}' || :
}
# Prints the addresses a technician can read to somebody on the phone
# (fogproject#4012): those of the interface that reaches the server, else of
# every interface. No address prints nothing. It runs on the error screens, so
# no failed command may end the script, also with "set -e".
# Only a numeric web= host picks the interface. A host name needs a DNS lookup,
# and that can block.
clientAddresses() {
    local server="${web-}" iface="" found=""
    server=${server#*://}
    server=${server%%/*}
    if [[ $server =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3})(:[0-9]+)?$ || $server =~ ^\[([0-9A-Fa-f:.]+)\](:[0-9]+)?$ ]]; then
        iface=$(ip -o route get "${BASH_REMATCH[1]}" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}') || :
        [[ -z $iface ]] || found=$(interfaceAddresses "$iface") || :
    fi
    # A client that has the server's own address by mistake gets "dev lo" here.
    # That is when a technician needs the address most, so list them all.
    [[ -n $found ]] || found=$(interfaceAddresses) || :
    [[ -z $found ]] || echo "$found"
}
# The screen line for clientAddresses(). No address, no line.
printClientAddresses() {
    local addresses=""
    addresses=$(clientAddresses) || :
    [[ -z $addresses ]] || echo "   IP Address: $addresses"
}
# Gets all system mac addresses except for loopback
#getMACAddresses() {
#    read ifaces <<< $(/usr/sbin/lshw -c network -json | jq -s '.[] | .logicalname' | tr -d '"' | tr '[:space:]' '|' | sed 's/[|]$//g')
#    read mac_addresses <<< $(/usr/sbin/lshw -c network -json | jq -s '.[] | .serial' | tr -d '"' | tr '[:space:]' '|' | sed 's/[|]$//g')
#    echo $mac_addresses
#}
# Gets all system mac addresses except for loopback
getMACAddresses() {
    # The interfaces with a global IPv4 address, as always. S40network falls
    # back to IPv6 when IPv4 fails, so with no IPv4 address look at both
    # families. An empty list would match every interface below.
    read ifaces <<< $(/sbin/ip -4 -o addr | awk -F'([ /])+' '/global/ {print $2}' | tr '[:space:]' '|' | sed -e 's/^[|]//g' -e 's/[|]$//g')
    [[ -z $ifaces ]] && read ifaces <<< $(/sbin/ip -o addr | awk -F'([ /])+' '/global/ {print $2}' | tr '[:space:]' '|' | sed -e 's/^[|]//g' -e 's/[|]$//g')
    read mac_addresses <<< $(/sbin/ip -0 addr | awk 'ORS=NR%2?FS:RS' | awk "/$ifaces/ {print \$11}" | tr '[:space:]' '|' | sed -e 's/^[|]//g' -e 's/[|]$//g')
    echo $mac_addresses
}
# A server that sent no mac= is not a machine with no MAC. Ask the NICs.
#
# $mac is how FOS names itself to the server for the whole run: it is what
# reportToServer() posts to service/taskerror.php, what fog.statusreporter
# posts to service/progress.php, and what secureboot-funcs.sh reports with.
# Empty, every one of those is rejected or ignored -- and taskerror.php acks
# identically whatever happens, so nothing says the channel is dead.
#
# FOG 1.5 servers do send it empty, on every task started from the iPXE menu
# for a machine with no host row: BootMenu::falseTasking() builds the kernel
# line with "mac=$mac" and never assigns $mac (FOGProject/fogproject#1767).
# FOS runs against servers older than itself as a matter of course, so this
# has to be recoverable here rather than only on the server.
#
# The reason nothing already recovers it: falseTasking() emits capone=1 but
# also type=down, and bin/fog switches on $mode, which is unset -- so the run
# is fog.download and fog.capone's own getMACAddresses call never happens.
# fog.download borrows a real MAC for the inventory call and then puts the
# empty one back.
#
# Here rather than beside the kernel-argument import above, which is where it
# belongs, only because getMACAddresses has to be defined first. It is after
# the usb /tmp/hinfo.txt source, so a USB boot still gets its own answer in
# preference to this one. Guarded on empty, so a normal tasking pays nothing.
if [[ -z $mac ]]; then
    export mac=$(getMACAddresses)
fi
# Prints the MAC of the host that the boot menu selected (fos#377). The menu can
# find the host by its hardware, and a shared network adapter then belongs to
# another host. It reads the kernel line, because a sourced reply can change $mac.
#
# An administrator can put a mac= on the line too, before the one of the server
# and after it (FOG_KERNEL_ARGS, the arguments of the host). Only the server
# writes ftp= or fosscripts= directly after its mac=. If more than one is like
# that, the iPXE line decides: there the server writes its mac= directly after
# setmacto= (and ipv6boot=1). A U-Boot line has no setmacto=.
#
# Prints "none" on the task boot of a registered host (taskinfo=1) whose line does
# not name one MAC: the one of the server is empty or not valid, or two are
# possible. On any other boot it then prints nothing.
bootMenuMac() {
    local i before mac all="" first="" menu=0
    local -a words=()
    [[ $boottype == usb ]] && return 0
    read -ra words < /proc/cmdline || :
    for i in "${!words[@]}"; do
        [[ ${words[i]} == taskinfo=1 ]] && menu=1
        [[ ${words[i]} == mac=* && ${words[i+1]-} == @(ftp|fosscripts)=* ]] || continue
        mac="${words[i]#mac=}"
        [[ $mac =~ ^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$ ]] || mac=none
        mac="${mac,,}"
        [[ -z $all || $all == "$mac" ]] && all="$mac" || all=several
        before=""
        [[ $i -gt 0 ]] && before="${words[i-1]}"
        [[ $i -gt 1 && $before == ipv6boot=1 ]] && before="${words[i-2]}"
        [[ $before == setmacto=* ]] || continue
        [[ -z $first || $first == "$mac" ]] && first="$mac" || first=several
    done
    [[ $all == several ]] && all="${first:-none}"
    [[ $all == several || -z $all ]] && all=none
    [[ $all == none && $menu -eq 0 ]] && all=""
    printf '%s' "$all"
}
# Prints how this computer names itself to the server: the MAC of bootMenuMac(),
# "none" included, or else the MACs of the network cards. The answer of
# confirmHostByCards() or keepRegisteredMac() comes first.
hostMacs() {
    local macs=""
    [[ -f /tmp/foghost.mac ]] && read -r macs < /tmp/foghost.mac
    [[ -n $macs ]] || macs=$(bootMenuMac)
    [[ -n $macs ]] || macs=$(getMACAddresses)
    echo "$macs"
}
# Keeps the MAC by which the server named the host of this registration
# (fogproject#4550). Call it directly after the request that registers, because
# the next request empties $serverHostMac. A network card can belong to another
# host, and with its MAC FOS got the task of that one. "none" means that the
# server named no host. A file, because fog.download and S99fog read it too.
#
# An older server sends no header. FOS then asks with the MACs of the cards.
keepRegisteredMac() {
    [[ -z $serverHostMac ]] || printf '%s\n' "$serverHostMac" > /tmp/foghost.mac
}
# On the task boot of a registered host, $mac is the MAC of the host that the menu
# selected, so each post names the host that the report token belongs to. The
# loop at the top gives $mac the last mac= of the line, and a sourced reply does
# the same. That one can be of an administrator. Empty when no host is known: the
# server then refuses the post. On any other boot $mac stays as it is.
setTaskMac() {
    # The kernel line, not $taskinfo: a reply after a registration sets it too
    [[ $boottype != usb && " $(< /proc/cmdline) " == *" taskinfo=1 "* ]] || return 0
    export mac=$(hostMacs)
    [[ $mac != none ]] || mac=""
}
setTaskMac
# Gets all macs and types.
getMACTypes() {
    read macandtypes <<< $(/usr/sbin/lshw -c network -json | jq -s '.[] | .serial + " " + .handle' | tr -d '"' | tr '\n' '|' | sed 's/[|]$//g')
    echo $macandtypes
}
# Verifies that there is a network interface
verifyNetworkConnection() {
    dots "Verifying network interface configuration"
    local count=$(/sbin/ip addr | awk -F'[ /]+' '/global/{print $3}' | wc -l)
    if [[ -z $count || $count -lt 1 ]]; then
        echo "Failed"
        debugPause
        handleError "No network interfaces found (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    echo "Done"
    debugPause
}
# Verifies that the OS is valid for resizing
validResizeOS() {
    [[ $osClass != @(xp|vista|winother|win7|winmodern|linux) ]] && handleError " * Invalid operating system id: $osname ($osid) (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Gets the graphics information from the system
getGraphics() {
    local graphics_info=$(lshw -json -C display | jq -r '.[] | select(.vendor != null) | "\(.vendor)\u001f\(.product)"')

    graphics_vendors_array=()
    graphics_products_array=()
    # A vendor name can hold a comma ("Red Hat, Inc."), so the unit separator
    # splits the two names. Unlike a tab, it keeps an empty name.
    while IFS=$'\x1f' read -r vendor product; do
        graphics_vendors_array+=("$vendor")
        graphics_products_array+=("$product")
    done <<< "$graphics_info"

    inventory_graphics_vendor=$(IFS=,; echo "${graphics_vendors_array[*]}")
    inventory_graphics_product=$(IFS=,; echo "${graphics_products_array[*]}")

    inventory_graphics_vendor64=$(echo "$inventory_graphics_vendor" | base64)
    inventory_graphics_product64=$(echo "$inventory_graphics_product" | base64)
}
# Gets the information from the system for inventory
doInventory() {
    getGraphics
    # Uniform "dmidecode -s <keyword>" lookups, driven from a var:keyword list.
    local dmifield
    for dmifield in \
        sysman:system-manufacturer \
        sysproduct:system-product-name \
        sysversion:system-version \
        sysserial:system-serial-number \
        sysuuid:system-uuid \
        biosversion:bios-version \
        biosvendor:bios-vendor \
        biosdate:bios-release-date \
        mbman:baseboard-manufacturer \
        mbproductname:baseboard-product-name \
        mbversion:baseboard-version \
        mbserial:baseboard-serial-number \
        mbasset:baseboard-asset-tag \
        cpuman:processor-manufacturer \
        cpuversion:processor-version \
        caseman:chassis-manufacturer \
        casever:chassis-version \
        caseserial:chassis-serial-number \
        caseasset:chassis-asset-tag; do
        printf -v "${dmifield%%:*}" '%s' "$(dmidecode -s "${dmifield#*:}")"
    done
    # Non-uniform inventory items kept explicit (different tools/parsing).
    sysuuid=${sysuuid,,}
    systype=$(dmidecode -t 3 | grep Type:)
    cpucurrent=$(dmidecode -t 4 | grep 'Current Speed:' | head -n1)
    cpumax=$(dmidecode -t 4 | grep 'Max Speed:' | head -n1)
    mem=$(cat /proc/meminfo | grep MemTotal | tr -d \\0)
    hdinfo=$(hdparm -i $hd 2>/dev/null | grep Model= || smartctl -i $hd | grep -A2 "Model Number" | awk -F ":" '/Model Number:/{gsub(/ /,""); modelno=$NF};/Serial Number:/{gsub(/ /,""); serialno=$NF};/Firmware Version:/{gsub(/ /,""); fwrev=$NF; print "model="modelno", fwrev="fwrev", serialno="serialno}')
    # base64-encode each inventory field into its <name>64 counterpart.
    local invfield
    for invfield in sysman sysproduct sysversion sysserial sysuuid systype \
        biosversion biosvendor biosdate mbman mbproductname mbversion mbserial \
        mbasset cpuman cpuversion cpucurrent cpumax mem hdinfo caseman casever \
        caseserial caseasset; do
        printf -v "${invfield}64" '%s' "$(echo ${!invfield} | base64)"
    done
    memserials64=$(getMemSerials64)
}
# Prints the serial number of each SMBIOS type 17 memory device, one per
# line, in table order (fogproject#2329). iPXE sends the same values as
# ${smbios/N.17.24.0} and the server fingerprints them, so the order and
# the empty slots must stay: the server counts the first 8 lines, empty
# ones included. Placeholders are dropped by the server.
#
# It reads the raw structures, not dmidecode's text, because it must read
# what iPXE reads: the string the byte at offset 0x18 points to. dmidecode
# hides the serial of an empty slot and prints "<BAD INDEX>" for a bad
# index, where iPXE reads the string or nothing. The kernel numbers the
# 17-N entries in table order, as iPXE's instance N. A byte outside
# 0x20-0x7E becomes '.', as the server maps it.
getMemSerials() {
    local entry
    for entry in $(ls -d /sys/firmware/dmi/entries/17-* 2>/dev/null | sort -t- -k2 -n); do
        od -An -v -tu1 "$entry/raw" 2>/dev/null | awk '
            { for (i = 1; i <= NF; i++) b[n++] = $i }
            END {
                len = b[1]; idx = (len > 24) ? b[24] : 0; k = 1; s = ""
                for (p = len; idx && p < n; p++) {
                    if (b[p] == 0) {
                        if (k == idx) { print s; exit }
                        if (s == "") break
                        k++; s = ""
                    } else {
                        s = s ((b[p] < 32 || b[p] > 126) ? "." : sprintf("%c", b[p]))
                    }
                }
                print ""
            }'
    done
}
# The memory serials as one base64 line for a POST. Quoted, so the lines
# survive (an unquoted echo would join them with spaces and change the
# fingerprint). The tr joins base64's 76-column wrap. $(...) drops trailing
# empty lines, which are the last slots, so no entry in the first 8 moves.
getMemSerials64() {
    printf '%s' "$(getMemSerials)" | base64 | tr -d '\n'
}
# Gets the location of the SAM registry if found
getSAMLoc() {
    local path=""
    local mntpnt="${1:-/ntfs}"
    local paths="$mntpnt/WINDOWS/system32/config/SAM $mntpnt/Windows/System32/config/SAM"
    sam=""
    for path in $paths; do
        [[ ! -f $path ]] && continue
        sam="$path" && break
    done
}
# Appends dots to the end of string up to 50 characters.
# Makes the output more aligned and organized.
#
# $1 String to append dots to
dots() {
    local str="$*"
    [[ -z $str ]] && handleError "No string passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local pad=$(printf "%0.1s" "."{1..50})
    # A label of 50 characters or more gets one dot. printf reads a negative
    # precision as no precision. So a label over 50 got all 50 dots, and a
    # label of exactly 50 got none.
    local n=$((50-${#str}))
    [[ $n -lt 1 ]] && n=1
    printf " * %s%*.*s" "$str" 0 $n "$pad"
    # Record which stream the line went to (device:inode of stdout), so echo can
    # tell a redirected echo from one that ends the line. Only the identity is
    # kept: a duplicated fd would be inherited by every child started later
    # (partclone, a FIFO stage, a background job) and hold a pipe open.
    local p=$BASHPID
    dotsOut=$(stat -L -c %d:%i "/proc/$p/fd/1" 2>/dev/null)
    # The line stays open until the next echo to that stream ends it (see echo below).
    dotsOpen=1
}
# echo, wrapped: an echo without -n ends the current console line, so it also ends
# an open dots() line, whatever it prints (Done, Failed, a value). An echo that
# is redirected to a file (echo x > file) does not end it: it does not write to
# the line's stream. handleError and handleWarning read dotsOpen to close a line
# that no caller closed, so their banner starts on its own line. Callers keep
# using plain echo. Without a recorded stream (dotsOut empty), every echo ends
# the line.
#
# $@ are the arguments of the builtin echo
echo() {
    if [[ ${dotsOpen:-0} -eq 1 && ! ${1-} =~ ^-[eE]*n[neE]*$ ]]; then
        local p=$BASHPID
        if [[ -z ${dotsOut-} || $(stat -L -c %d:%i "/proc/$p/fd/1" 2>/dev/null) == "$dotsOut" ]]; then
            dotsOpen=0
        fi
    fi
    builtin echo "$@"
}
# Enables write caching on the disk passed
# If the disk does not support write caching this does nothing
#
# $1 is the drive
enableWriteCache()  {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    wcache=$(hdparm -W $disk 2>/dev/null | tr -d '[[:space:]]' | awk -F= '/.*write-caching=/{print $2}')
    if [[ -z $wcache || $wcache == notsupported ]]; then
        echo " * Write caching not supported"
        debugPause
        return
    fi
    dots "Enabling write cache"
    hdparm -W1 $disk >/dev/null 2>&1
    case $? in
        0)
            echo "Enabled"
            ;;
        *)
            echo "Failed"
            debugPause
            handleWarning "Could not set caching status (${FUNCNAME[0]})"
            return
            ;;
    esac
    debugPause
}
# Deploy only. Grows a file system that must be mounted for that to the size of its
# device. Harmless when it has that size already. A failure is one warning and not
# an error: the image is complete, and the admin can grow it later.
#
# $1 is the device
# $2 is its type, xfs or btrfs
growMounted() {
    local dev="$1"
    local fstype="$2"
    # nouuid: a clone can be in this computer too
    local option="-o nouuid"
    local grow="xfs_growfs"
    local failed=0
    local text=""
    [[ $fstype == btrfs ]] && option="" && grow="btrfs filesystem resize max"
    dots "Resizing $fstype volume ($dev)"
    mkdir -p /tmp/grow
    if mount -t $fstype $option "$dev" /tmp/grow >/tmp/growlog.txt 2>&1; then
        $grow /tmp/grow 2>>/tmp/growlog.txt >/dev/null || failed=1
        umount /tmp/grow >>/tmp/growlog.txt 2>&1 || failed=1
    else
        failed=1
    fi
    if [[ $failed -eq 0 ]]; then
        echo "Done"
        return
    fi
    echo "Failed"
    text="FOS could not finish growing the $fstype file system on $dev. If it is smaller than its partition or volume, start the computer and run: sudo $grow / (for a file system that is not mounted on /, give its folder). Reason: $(cat /tmp/growlog.txt)"
    echo " * Warning: $text"
    # Not handleWarning: it holds the deploy for a minute.
    reportToServer warning "${text//\\/\\\\}"
}
# Expands partitions, as needed/capable
#
# $1 is the partition
# $2 is the fixed size partitions (can be empty)
expandPartition() {
    local part="$1"
    local fixed="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    local part_number=0
    getDiskFromPartition "$part"
    getPartitionNumber "$part"
    local is_fixed=$(echo $fixed | awk "/(^$part_number:|:$part_number:|:$part_number$|^$part_number$)/{print 1}")
    if [[ $is_fixed -eq 1 ]]; then
        echo " * Not expanding ($part) fixed size"
        debugPause
        return
    fi
    if isReadOnlyPart "$part"; then
        echo " * Not expanding ($part) FOS only reads it"
        debugPause
        return
    fi
    local fstype=""
    fsTypeSetting $part
    case $fstype in
        ntfs)
            dots "Resizing $fstype volume ($part)"
            yes | ntfsresize $part -fbP >/tmp/tmpoutput.txt 2>&1
            checkStatus $? "done" "Could not resize $part (${FUNCNAME[0]})\n   Info: $(cat /tmp/tmpoutput.txt)\n   Args Passed: $*"
            debugPause
            resetFlag "$part"
            ;;
        extfs)
            dots "Resizing $fstype volume ($part)"
            checkExtfs "$part"
            checkStatus $? "silent" "Could not check before resize (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
            resize2fs $part >/tmp/resize2fs.txt 2>&1
            checkStatus $? "silent" "Could not resize $part (${FUNCNAME[0]})\n   Info: $(cat /tmp/resize2fs.txt)\n   Args Passed: $*"
            checkExtfs "$part"
            checkStatus $? "done" "Could not check after resize (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
            ;;
        btrfs)
            # Based on info from @mstabrin on forums.fogproject.org
            dots "Resizing $fstype volume ($part)"
            if [[ ! -d /tmp/btrfs ]]; then
                mkdir /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
                if [[ $? -gt 0 ]]; then
                    echo "Failed"
                    debugPause
                    handleError "Could not create /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*"
                fi
            fi
            mount -t btrfs $part /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not mount $part to /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*"
            fi
            btrfs filesystem resize max /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not resize btrfs partition (${FUNCNAME[0]})\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*"
            fi
            umount /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not unmount $part from /tmp/btrfs (${FUNCNAME[0]}\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*)"
            fi
            echo "Done"
            ;;
        f2fs)
            if [[ $type == "down" ]]; then
                dots "Resizing $fstype volume ($part)"
                resize.f2fs $part >>/tmp/resize.f2fs.txt 2>&1
                if [[ $? -gt 0 ]]; then
                    echo "Failed"
                    debugPause
                    handleError "Could not expand f2fs partition (${FUNCNAME[0]})\n   Info: $(cat /tmp/resize.f2fs.txt)\n  Args Passed: $*"
                fi
                echo "Done"
            fi
            ;;
        xfs)
            [[ $type == "down" ]] && growMounted "$part" "$fstype"
            ;;
        lvm)
            expandLVMPartition "$part"
            ;;
        *)
            echo " * Not expanding ($part -- $fstype)"
            debugPause
            ;;
    esac
    # It is as large as its partition again, so growSourceBackOnError has no
    # work here. expandLVMPartition does nothing on a layout it does not support.
    [[ $fstype == lvm && -n $lvm_unsupported ]] || shrunkParts="${shrunkParts/ $part:$fstype/}"
    debugPause
    runPartprobe "$disk"
}
# Check if partition is bitlocked
#
# Bitlocker To Go GUIDs (we probably never need those but as I spend time
# to understand those are in RAW mode I'll leave them in the code for now):
# 3bd66749292ed84a8399f6a339e3d001 - INFORMATION_OFFSET_GUID
# 3b4da89280dd0e4d9e4eb1e3284eaed8 - EOW_INFORMATION_OFFSET_GUID
#
# $1 is the partition
isBitlockedPartition() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if hasBitlockerSignature "$part"; then
        handleError "Found bitlocker signature in partition $part header. Please disable BITLOCKER before capturing an image. (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
}
# Succeeds when sector 0 of the partition has the bitlocker signature. Stops when
# the read fails: "no signature" would let a raw copy of an encrypted partition
# into the image.
#
# $1 is the partition
hasBitlockerSignature() {
    dd if=$1 bs=512 count=1 2>/tmp/sector0.txt >/tmp/sector0.bin || handleError "Could not read the first sector of $1, so FOS cannot tell if BitLocker is on it. Check the disk. (${FUNCNAME[0]})\n   Info: $(cat /tmp/sector0.txt)\n   Args Passed: $*"
    grep -qie '-FVE-FS-' /tmp/sector0.bin
}
# Clear key BitLocker partitions (fogproject#3764). Windows leaves the key of a
# prepared or suspended BitLocker volume on the disk, unprotected. A capture
# reads such a partition through a read-only mapping and never writes to it.
#
# clearKeyParts: the partitions checkCaptureBitlocker accepted
# clearKeyOpen:  the name of the mapping that is open now, empty for none
clearKeyParts=""
clearKeyOpen=""
# Succeeds when the capture reads the partition through a clear key mapping
#
# $1 is the partition
isClearKeyPart() {
    [[ " $clearKeyParts " == *" $1 "* ]]
}
# Opens the read-only mapping of a partition and sets clearKeyMap to its device.
# Asks for no key: stdin is empty, so cryptsetup fails without a clear key. Its
# messages go to /tmp/cryptsetup.txt.
# The mapping keeps the disk busy. Close it before the partition table changes.
#
# $1 is the partition
openClearKeyPart() {
    local name="fogbitlk-${1##*/}"
    clearKeyMap="/dev/mapper/$name"
    # Left over from an earlier try
    [[ -e $clearKeyMap ]] && cryptsetup close "$name" >/dev/null 2>&1
    cryptsetup open --type bitlk --readonly "$1" "$name" </dev/null >/tmp/cryptsetup.txt 2>&1 || return 1
    clearKeyOpen="$name"
}
# Closes the open mapping, if any. It also runs from handleError, so it must not
# call handleError.
closeClearKeyPart() {
    [[ -z $clearKeyOpen ]] && return 0
    cryptsetup close "$clearKeyOpen" >/tmp/cryptsetup.txt 2>&1 || return 1
    clearKeyOpen=""
}
# Closes every mapping that an earlier capture left open, for example after
# Ctrl-C in a debug task. It must run before the first runPartprobe, which fails
# while the disk is busy.
closeStaleClearKeyParts() {
    local map=""
    for map in /dev/mapper/fogbitlk-*; do
        [[ -e $map ]] || continue
        cryptsetup close "${map##*/}" >/tmp/cryptsetup.txt 2>&1 || handleError "Could not close ${map##*/}, which an earlier capture left open (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    done
}
# A temporary layer in memory (ADR-0029). FOS changes the data of a disk through
# a dm-snapshot: every write goes to a file in memory, and the disk is only read.
#
#   the disk or partition -> foglayer-origin (read-only) \
#   $layerDir/cow -> a loop device                       -> foglayer-snap -> foglayer-cut
#
# One layer is open at a time and its names never change, so closeLayer finds
# what an earlier capture left, also after Ctrl-C in a debug task.
# The kernel variable layermax=<MiB> makes the layer smaller, for a test.
#
# layerDir:    exists while a layer is open
# layerSnap:   the device with the changes
# layerDevice: the device that partclone reads, empty until it is ready
# layerReason: why there is no layer, for the screen
# layerSizes:  the partitions that are stored from a layer, "<partition> <bytes>"
layerDir="/foglayer"
layerSnap="/dev/mapper/foglayer-snap"
layerDevice=""
layerReason=""
layerSizes="/tmp/foglayer.sizes"
# Succeeds when the partition is stored already, from a layer
#
# $1 is the partition
isLayeredPart() {
    [[ -s $layerSizes ]] && awk -v p="$1" '$1 == p {found = 1} END {exit !found}' "$layerSizes"
}
# Sets layerRoom to the size in MiB that a layer can have. 1 GiB stays free for
# partclone and the compression.
getLayerRoom() {
    layerRoom=$(awk '/^MemAvailable:/ {printf "%d", $2 / 1024 - 1024}' /proc/meminfo)
    [[ $layerRoom =~ ^[0-9]+$ ]] || layerRoom=0
    [[ $layermax =~ ^[0-9]+$ && $layermax -lt $layerRoom ]] && layerRoom=$layermax
}
# Makes one device of the layer. dmsetup works without udev here, so the node may
# be missing (as measured in FOS).
#
# $1 is the name
# $2 is the table
# $3 is optional: --readonly
makeLayerDevice() {
    dmsetup create "$1" --noudevsync $3 <<< "$2" >>/tmp/foglayer.txt 2>&1 || return 1
    udevadm settle
    [[ -e /dev/mapper/$1 ]] || dmsetup mknodes "$1" >>/tmp/foglayer.txt 2>&1
    [[ -e /dev/mapper/$1 ]]
}
# Opens a layer over a device and sets layerReason when that does not work.
#
# $1 is the device. The mapping of a clear key partition is read-only already.
# $2 is the size of the layer in MiB
openLayer() {
    local origin="$1"
    local mib="$2"
    local sectors=0
    local cow=""
    : > /tmp/foglayer.txt
    layerDevice=""
    layerReason="this FOS kernel has no layer support"
    dmsetup targets 2>/dev/null | awk '$1 == "snapshot" {found = 1} END {exit !found}' || return 1
    [[ -e /dev/loop-control ]] || return 1
    layerReason="the temporary layer could not be made"
    mkdir -p "$layerDir" >>/tmp/foglayer.txt 2>&1 || return 1
    # Larger than the file, so the snapshot is full first. It reports that.
    mount -t tmpfs -o size=$((mib + 16))m,mode=700 tmpfs "$layerDir" >>/tmp/foglayer.txt 2>&1 || return 1
    truncate -s ${mib}M "$layerDir/cow" >>/tmp/foglayer.txt 2>&1 || return 1
    cow=$(losetup -f 2>>/tmp/foglayer.txt)
    [[ -n $cow ]] || return 1
    losetup "$cow" "$layerDir/cow" >>/tmp/foglayer.txt 2>&1 || return 1
    sectors=$(blockdev --getsz "$origin" 2>>/tmp/foglayer.txt)
    [[ $sectors -gt 0 ]] || return 1
    if [[ $origin != "$clearKeyMap" ]]; then
        makeLayerDevice foglayer-origin "0 $sectors linear $origin 0" --readonly || return 1
        origin="/dev/mapper/foglayer-origin"
    fi
    # N: nothing of the layer survives. 8: it copies pieces of 4096 bytes.
    makeLayerDevice foglayer-snap "0 $sectors snapshot $origin $cow N 8" || return 1
    layerReason=""
}
# Writes everything to the layer and fails when a write was lost. A full layer
# reports "Invalid" and not its numbers. Sets layerUsed and layerTotal, in
# sectors of 512 bytes.
layerStatus() {
    local status=""
    blockdev --flushbufs "$layerSnap" >>/tmp/foglayer.txt 2>&1 || return 1
    status=$(dmsetup status foglayer-snap 2>&1)
    echo "$status" >> /tmp/foglayer.txt
    [[ $status =~ ^[0-9]+\ [0-9]+\ snapshot\ ([0-9]+)/([0-9]+)(\ |$) ]] || return 1
    layerUsed=${BASH_REMATCH[1]}
    layerTotal=${BASH_REMATCH[2]}
}
# Closes the layer, if there is one, also one that is only half made. handleError
# runs it, so it must not call handleError. Without a layer it runs no command.
# When a part does not close, it fails and the folder stays, so that the next
# capture finds the rest.
#
# $1 is optional: anything, to look for the devices without the folder too
closeLayer() {
    layerDevice=""
    [[ -d $layerDir || -n $1 ]] || return 0
    local failed=0
    local name=""
    local dev=""
    local try=0
    umount /ntfs >/dev/null 2>&1
    udevadm settle
    for name in foglayer-cut foglayer-snap foglayer-origin; do
        dmsetup ls 2>/dev/null | awk -v n="$name" '$1 == n {found = 1} END {exit !found}' || continue
        dmsetup remove --retry "$name" >>/tmp/foglayer.txt 2>&1 || failed=1
    done
    [[ $failed -eq 0 ]] || return 1
    # "/dev/loop0: 0 /foglayer/cow"
    for dev in $(losetup -a 2>/dev/null | awk -v f="$layerDir/cow" '$3 == f {sub(/:$/, "", $1); print $1}'); do
        losetup -d "$dev" >>/tmp/foglayer.txt 2>&1
    done
    # The kernel can hold the file for a moment longer
    while mountpoint -q "$layerDir"; do
        umount "$layerDir" >>/tmp/foglayer.txt 2>&1 && continue
        [[ $((++try)) -lt 20 ]] || return 1
        usleep 250000
    done
    [[ ! -d $layerDir ]] || rmdir "$layerDir" >>/tmp/foglayer.txt 2>&1
}
# Capture only, at the start. A layer that an earlier capture left open keeps
# the disk busy, and its sizes belong to that capture.
closeStaleLayer() {
    local node=""
    local stale=""
    # A mount that a stopped capture left keeps the disk or its mapping busy
    umount /ntfs >/dev/null 2>&1
    rm -f "$layerSizes"
    for node in /dev/mapper/foglayer-*; do
        [[ -e $node ]] && stale=1
    done
    closeLayer "$stale" || handleError "Could not close the temporary layer that an earlier capture left open. Restart the computer, then capture again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
}
# The first step of shrinkOnLayer: leaves a volume on the layer that ntfsresize can
# work on. One from cachedParts is cleaned, as after a full shutdown. Any other one
# only has to be clean already. Sets layerReason when that does not work.
#
# $1 is the partition
cleanOnLayer() {
    local cached=""
    local file=""
    isCachedPart "$1" && cached=1
    if [[ -n $cached ]]; then
        # Windows wrote its data to the disk before it went off. It empties the
        # journal, so that ntfs-3g takes the volume. For a hibernated Windows it
        # exits 1 and does that all the same (as measured). The mount is the test.
        ntfsfix "$layerSnap" >>/tmp/foglayer.txt 2>&1
    else
        # ntfsresize does not look at the journal. Changes that only the journal
        # holds would be lost, so a volume that needs it keeps its size.
        layerReason="Windows did not shut it down cleanly, or it has errors"
        ntfs-3g.probe --readwrite "$layerSnap" >>/tmp/foglayer.txt 2>&1 || return 1
    fi
    # Not removePageFile: it stops the capture when the mount fails, and here the
    # partition can still be stored with its whole size.
    if [[ $ignorepg -eq 1 || -n $cached ]]; then
        layerReason="it could not be mounted"
        mkdir -p /ntfs >/dev/null 2>&1
        umount /ntfs >/dev/null 2>&1
        ntfs-3g -o remove_hiberfile,rw "$layerSnap" /ntfs >>/tmp/foglayer.txt 2>&1 || return 1
        for file in pagefile.sys hiberfil.sys; do
            [[ -f /ntfs/$file ]] || continue
            [[ $file == pagefile.sys && ! $ignorepg -eq 1 ]] && continue
            rm -f "/ntfs/$file" >/dev/null 2>&1 || echo " * Could not delete $file"
        done
        # A computer with this image must not go on from the source's memory
        if [[ -n $cached && -e /ntfs/hiberfil.sys ]]; then
            layerReason="hiberfil.sys could not be deleted"
            return 1
        fi
        layerReason="it could not be unmounted"
        umount /ntfs >>/tmp/foglayer.txt 2>&1 || return 1
        udevadm settle
    fi
    layerReason=""
}
# Shrinks the NTFS of a partition on a layer, and makes the device that partclone
# reads. One from cachedParts is cleaned first, as after a full shutdown. The
# partition is not changed. Sets layerBytes to the new size, or layerReason when
# that does not work. Then nothing is stored yet, so the caller can still store
# the whole partition.
#
# $1 is the partition
# $2 is the device to read it from
# $3 is optional: anything, to keep the size
shrinkOnLayer() {
    local part="$1"
    local origin="$2"
    local whole="$3"
    local needed=0
    getLayerRoom
    if [[ $layerRoom -lt 256 ]]; then
        layerReason="not enough memory for a temporary layer (256 MiB needed, $layerRoom MiB free)"
        return 1
    fi
    openLayer "$origin" "$layerRoom" || return 1
    cleanOnLayer "$part" || return 1
    layerReason="the temporary layer failed"
    [[ -n $whole ]] || layerReason="the shrink failed"
    layerStatus || return 1
    if [[ -n $whole ]]; then
        # The journal is gone, so nothing but this check shows a damaged volume. A
        # full volume passed the check: ntfsresize exits 1 for it after that.
        if ! ntfsresize -fivP "$layerSnap" >>/tmp/foglayer.txt 2>&1 && ! grep -q 'Volume is full' /tmp/foglayer.txt; then
            layerReason="the volume check failed"
            return 1
        fi
        layerBytes=$(blockdev --getsize64 "$layerSnap")
        cutLayer
        return
    fi
    ntfsShrinkTarget "$layerSnap" "$part"
    case $? in
        0) ;;
        1)
            layerReason="the volume check failed"
            grep -q 'Volume is full' /tmp/tmpoutput.txt && layerReason="it cannot get smaller"
            return 1
            ;;
        *) return 1 ;;
    esac
    case $ntfsShrinkResult in
        endedsuccessfully|volumesizeisalreadyOK) ;;
        badclust|biggerthanthedevicesize|outofroom) layerReason="it cannot get smaller"; return 1 ;;
        *) return 1 ;;
    esac
    # One size for the file system, for the device that partclone reads and for
    # the table entry. 4096 bytes fit every sector size.
    ntfsShrinkKiB=$(( (ntfsShrinkKiB + 3) / 4 * 4 ))
    layerBytes=$((ntfsShrinkKiB * 1024))
    if [[ $((layerBytes / 512)) -ge $(blockdev --getsz "$layerSnap") ]]; then
        layerReason="it cannot get smaller"
        return 1
    fi
    if [[ $ntfsShrinkResult == endedsuccessfully ]]; then
        # The shrink writes the data that it moves, and 64 MiB for the journal
        # (as measured). "Needed relocations : 8129 (34 MB)", MB is 1000000.
        needed=$(sed -n 's/^Needed relocations : [0-9]* (\([0-9]*\) MB).*/\1/p' <<< "$ntfsShrinkOutput" | tail -1)
        [[ -n $needed ]] || return 1
        needed=$(( (needed * 1000000 + 64 * 1048576) / 10 * 11 ))
        if [[ $needed -gt $(( (layerTotal - layerUsed) * 512 )) ]]; then
            layerReason="not enough memory for a temporary layer ($(( (needed + layerUsed * 512 + 1048575) / 1048576 )) MiB needed, $layerRoom MiB free)"
            return 1
        fi
        dots "Resizing filesystem on the temporary layer"
        yes | ntfsresize -fs ${ntfsShrinkKiB}ki "$layerSnap" >>/tmp/foglayer.txt 2>&1 || { echo "Failed"; return 1; }
        echo "Done"
        debugPause
    fi
    cutLayer
}
# The last step of shrinkOnLayer: clears the flags of the volume and makes the
# device of layerBytes bytes that partclone reads.
cutLayer() {
    # As resetFlag does. partclone refuses a volume that is marked for a check.
    ntfsfix -b -d "$layerSnap" >>/tmp/foglayer.txt 2>&1 || return 1
    layerStatus || return 1
    # partclone must see the end of the volume at the end of its device: an image
    # of the whole device does not fit into the smaller partition.
    layerReason="the temporary layer could not be made"
    makeLayerDevice foglayer-cut "0 $((layerBytes / 512)) linear $layerSnap 0" --readonly || return 1
    layerReason=""
    layerDevice="/dev/mapper/foglayer-cut"
}
# Resizable capture only. Shrinks an NTFS that FOS only reads on a layer, stores it
# and notes its new size. When it cannot shrink, it says why and stores nothing: the
# partition is stored later, with its whole size. One from cachedParts is stored
# here in any case, clean and with its whole size, or the capture stops.
#
# $1 is the partition
# $2 is the disk number of the image
# $3 is the path to the image
# $4 is the list of fixed size partitions
storeOnLayer() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    local fixed="$4"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    isReadOnlyPart "$part" || return 0
    local fstype=""
    fsTypeSetting "$part"
    [[ $fstype == ntfs ]] || return 0
    local part_number=0
    local chosen=1
    getPartitionNumber "$part"
    [[ $imgPartitionType != all && $imgPartitionType != $part_number ]] && chosen=""
    layerReason=""
    if [[ ":$fixed:" == *":$part_number:"* ]]; then
        layerReason="it is a fixed size partition"
    elif [[ -z $chosen ]]; then
        layerReason="it is not part of this capture"
    else
        storeFromLayer "$part" "$disk_number" "$imagePath"
    fi
    if [[ -n $layerReason ]]; then
        echo " * $part keeps its size in this capture: $layerReason."
        debugPause
        [[ -n $chosen ]] && isCachedPart "$part" || return 0
        # A new layer: the first one can be full or half changed
        storeFromLayer "$part" "$disk_number" "$imagePath" whole
        [[ -z $layerReason ]] || handleError "FOS could not clean the copy of $part in memory: $layerReason.$(windowsCacheText) (${FUNCNAME[0]})\n   Info: $(tail -n 5 /tmp/foglayer.txt 2>/dev/null)\n   Args Passed: $*"
    fi
    echo "$part $layerBytes" >> "$layerSizes"
    isLayeredPart "$part" || handleError "Could not note the new size of $part (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Opens a layer for a partition, stores the partition from it and closes it. When
# the layer does not work, it sets layerReason and stores nothing.
#
# $1 is the partition
# $2 is the disk number of the image
# $3 is the path to the image
# $4 is optional: anything, to keep the size
storeFromLayer() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    local dev=""
    local did="shrunk"
    [[ -z $4 ]] || did="cleaned"
    openNtfsVolume "$part"
    if shrinkOnLayer "$part" "$dev" "$4"; then
        echo " * $part is $did on a temporary layer in memory. The disk is not changed."
        debugPause
        savePartition "$part" "$disk_number" "$imagePath" "$imgPartitionType"
        # After a lost write partclone may have read old data
        layerStatus || handleError "The temporary layer of $part failed while the partition was stored, so the image is not valid (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
    fi
    closeLayer || handleError "Could not close the temporary layer of $part (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
    closeNtfsVolume "$part"
}
# Capture only. Lets a partition with no BitLocker pass, accepts one that opens
# with its clear key, and stops the capture for any other.
#
# $1 is the partition
checkCaptureBitlocker() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    hasBitlockerSignature "$part" || return 0
    local found="Found bitlocker signature in partition $part header."
    local reason=""
    if ! openClearKeyPart "$part"; then
        reason=$(cat /tmp/cryptsetup.txt)
        case $reason in
            *dm-zero*)
                reason="This FOS kernel has no dm-zero support, which FOS needs to read the partition. Update the FOS kernel, or turn BitLocker off in Windows."
                ;;
            *"cannot be activated"*)
                reason="Windows is still encrypting or decrypting it. Wait until Windows is done, then capture again."
                ;;
            *"Nothing to read on input"*)
                reason="BitLocker is active. Please disable BITLOCKER, or suspend it, before capturing an image."
                ;;
            *)
                reason="FOS cannot open it. Please disable BITLOCKER before capturing an image.\n   Info: $reason"
                ;;
        esac
        handleError "$found $reason (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    local fstype=""
    fsTypeSetting "$clearKeyMap"
    [[ $fstype != ntfs ]] && handleError "$found It opens without a key, but it holds no NTFS. Please disable BITLOCKER before capturing an image. (${FUNCNAME[0]})\n   Args Passed: $*"
    # A read-only mount does not check for hibernation. ntfscat reads the volume
    # without a mount, and refuses one that is marked dirty, as partclone does.
    # A hibernation file in use has its start (isHiberStart), or is shorter than its
    # 4096 byte header on a non-system partition (as ntfs-3g.probe decides).
    local hibernated=$(ntfscat "$clearKeyMap" hiberfil.sys 2>/tmp/ntfscat.txt | head -c 4096 | od -An -v -tx1 | tr -d ' \n')
    if [[ -z $hibernated ]]; then
        grep -q "Couldn't open inode: No such file" /tmp/ntfscat.txt || handleError "$found FOS cannot check that Windows on it is shut down. Shut Windows down fully (shutdown /s /t 0), then capture again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/ntfscat.txt)\n   Args Passed: $*"
    elif [[ $imgType == [Nn] ]] && isHiberStart "$hibernated" && isCachedVolume "$clearKeyMap"; then
        # checkFastStartup decides it for the whole disk
        :
    elif isHiberStart "$hibernated" || [[ ${#hibernated} -lt 8192 ]]; then
        handleError "$found Windows on it is hibernated or used Fast Startup. Shut Windows down fully (shutdown /s /t 0), then capture again. (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    closeClearKeyPart || handleError "$found FOS could not close it again (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    clearKeyParts="$clearKeyParts $part"
    echo " * BitLocker is not active on $part. FOS captures it without a key. The image is not encrypted."
    debugPause
}
# A Windows that was shut down with Fast Startup (ADR-0029). It is hibernated with
# nobody signed in, and goes on from there at its next start. Until then it counts
# on each NTFS of the disk as it left it, so FOS only reads the disk. The image
# gets a clean volume: FOS cleans it on a layer in memory.
#
# cachedParts: the partitions that have to be cleaned. Not empty means that the
# Windows on this disk goes on later, and that FOS writes to no part of the disk
cachedParts=""
# Succeeds when FOS only reads the partition in this capture
#
# $1 is the partition
isReadOnlyPart() {
    [[ -n $cachedParts ]] || isClearKeyPart "$1"
}
# Succeeds when FOS must not repair the partition table of a disk or change its
# disk ID in this capture. FOS still shrinks the other partitions of a disk with a
# clear key partition, and puts its table back (ADR-0028). Sets readOnlyReason, and
# readOnlyHelp to what the admin can do.
#
# $1 is the disk
isReadOnlyDisk() {
    local want="$1"
    local disk=""
    local part=""
    local keyparts=""
    readOnlyReason=""
    readOnlyHelp=""
    for part in $cachedParts; do
        getDiskFromPartition "$part"
        [[ $disk == "$want" ]] || continue
        readOnlyReason="Windows on it was shut down with Fast Startup and FOS only reads the disk"
        readOnlyHelp="Start Windows, restart it or run \"shutdown /s /t 0\""
        return 0
    done
    for part in $clearKeyParts; do
        getDiskFromPartition "$part"
        [[ $disk == "$want" ]] && keyparts="$keyparts $part"
    done
    [[ -n $keyparts ]] || return 1
    readOnlyReason="the disk has a BitLocker partition (${keyparts# }) that FOS only reads"
    readOnlyHelp="Repair the table with gdisk (GPT) or fixparts (MBR) from a debug task or another OS, or turn BitLocker off in Windows"
}
# Succeeds when the partition has to be cleaned
#
# $1 is the partition
isCachedPart() {
    [[ " $cachedParts " == *" $1 "* ]]
}
# Succeeds for the start of a hiberfil.sys that is in use: "hibr" or "HIBR"
#
# $1 is the start of the file as hex
isHiberStart() {
    [[ $1 == @(68696272|48494252)* ]]
}
# Compares the two sequence numbers of a registry file, at bytes 4 and 8. They are
# equal after Windows closed the file. Until then it has newer changes in the log
# files next to it.
# Returns 0 for equal, 1 for different, and 2 for no registry file.
#
# $1 is the file
isHiveClosed() {
    local start=$(od -An -v -tx1 -N 12 "$1" 2>/dev/null | tr -d ' \n')
    [[ ${#start} -eq 24 && ${start:0:8} == 72656766 ]] || return 2
    [[ ${start:8:8} == "${start:16:8}" ]]
}
# Returns 0 when Windows keeps changes for an NTFS volume in its cache, 1 when it
# does not, and 2 when FOS cannot read that. Such a volume has a $LogFile (inode 2)
# of version 2.0. One of its two restart pages is enough. A page has "RSTR" at its
# start and the major version at byte 28. A log that a tool emptied has no page.
#
# $1 is the device
isCachedVolume() {
    local pages=$(ntfscat -f -i 2 "$1" 2>/tmp/ntfscat.txt | head -c 8192 | od -An -v -tx1 | tr -d ' \n')
    local page=""
    [[ ${#pages} -eq 16384 ]] || return 2
    for page in "${pages:0:8192}" "${pages:8192}"; do
        [[ ${page:0:8} == 52535452 && ${page:56:4} == 0200 ]] && return 0
    done
    return 1
}
# Decides if a hibernated Windows was shut down with Fast Startup, which signs
# every user out, or if it holds the session of a user. The open files of a user
# would be lost in the image. Reads only.
# Returns 0 for nobody signed in, 1 for a user who is signed in, and 2 when FOS
# cannot tell.
#
# $1 is the folder where the volume is mounted
windowsSession() {
    local root="$1"
    local header=$(od -An -v -tx1 -N 1280 "$1/hiberfil.sys" 2>/dev/null | tr -d ' \n')
    local length=""
    local offset=""
    local mask=0xFF
    local users=""
    local links=""
    local hives=""
    local hive=""
    local signedOut=""
    # "HIBR", then the length of the header at byte 12
    [[ ${#header} -eq 2560 && ${header:0:8} == 48494252 ]] || return 2
    length="${header:30:2}${header:28:2}${header:26:2}${header:24:2}"
    # Where the header has its Hiberboot field: 1 for Fast Startup, 0 for a
    # hibernation. From Windows 11 24H2 on it is the lowest bit of a byte with other
    # flags. The offsets are those of PO_MEMORY_IMAGE in Microsoft's public symbols.
    case $length in
        000003b0) offset=0x34C ;;
        000003c8) offset=0x354 ;;
        000003d8|000003e0) offset=0x364 ;;
        00000448) offset=0x3CC ;;
        000004d8|000004e0) offset=0x464 mask=1 ;;
        000004f0|000004f8|00000500) offset=0x47C mask=1 ;;
        *) return 2 ;;
    esac
    case $((16#${header:offset * 2:2} & mask)) in
        0) return 1 ;;
        1) ;;
        *) return 2 ;;
    esac
    # The registry of a user is closed after the sign-out. Default is no user.
    users=$(find "$root" -mindepth 1 -maxdepth 1 -type d -iname users 2>/dev/null) || return 2
    [[ -d $users ]] || return 2
    # A profile behind a link would be missed. Windows itself makes only these two.
    links=$(find "$users" -mindepth 1 -maxdepth 1 -type l ! -iname 'all users' ! -iname 'default user' 2>/dev/null) || return 2
    [[ -z $links ]] || return 2
    # Goes down only on the way to UsrClass.dat, and also prints a link on that way
    hives=$(find "$users" -mindepth 2 -maxdepth 6 \
        -type d ! -iname appdata ! -iname local ! -iname microsoft ! -iname windows -prune -o \
        ! -type d -iname ntuser.dat -print -o ! -type d -iname usrclass.dat -print -o \
        -type l -iname appdata -print -o -type l -iname local -print -o \
        -type l -iname microsoft -print -o -type l -iname windows -print 2>/dev/null) || return 2
    while IFS= read -r -u 3 hive; do
        [[ ! -L $hive ]] && isHiveClosed "$hive" || return 2
        hive="${hive#"$users/"}"
        [[ ${hive,,} == */ntuser.dat && ${hive,,} != default/* ]] && signedOut=1
    done 3<<< "$hives"
    [[ -n $signedOut ]] || return 2
}
# Stops the capture unless nobody is signed in to the hibernated Windows on a
# partition. Mounts it read-only.
#
# $1 is the partition
# $2 is the device to read it from
checkWindowsSession() {
    local part="$1"
    local session=2
    mkdir -p /ntfs >/dev/null 2>&1
    umount /ntfs >/dev/null 2>&1
    if ntfs-3g -o ro "$2" /ntfs >/tmp/ntfs-mount-output 2>&1; then
        windowsSession /ntfs
        session=$?
        umount /ntfs >/dev/null 2>&1 || session=2
        udevadm settle
    fi
    case $session in
        0) ;;
        1) handleError "Windows is hibernated with a signed-in user. Start it, sign out or restart, then capture again. (${FUNCNAME[0]})\n   Windows is on: $part\n   Args Passed: $*" ;;
        *) handleError "FOS cannot tell if a user is signed in to the hibernated Windows on $part.$(windowsCacheText) (${FUNCNAME[0]})\n   Args Passed: $*" ;;
    esac
}
# Resizable capture only, and before anything is written or stored. Finds out if
# Windows on this disk was shut down with Fast Startup. A disk with no changes in
# the cache of Windows is captured as always. When FOS is not sure that nobody is
# signed in, it stops.
#
# $@ are the partitions of $hd
checkFastStartup() {
    local part=""
    local dev=""
    local fstype=""
    local cached=""
    local windows=""
    local blocked=""
    local table_type=""
    for part in "$@"; do
        fsTypeSetting "$part"
        [[ $fstype == ntfs ]] || continue
        openNtfsVolume "$part"
        isCachedVolume "$dev"
        case $? in
            0)
                cached="$cached $part"
                isClearKeyPart "$part" || blocked="$blocked $part"
                ;;
            2) handleError "FOS cannot read the NTFS journal of $part, so it cannot tell if Windows was shut down. Check the disk in Windows (chkdsk), shut Windows down, then capture again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/ntfscat.txt)\n   Args Passed: $*" ;;
        esac
        closeNtfsVolume "$part"
    done
    [[ -z $cached ]] && return 0
    for part in "$@"; do
        fsTypeSetting "$part"
        [[ $fstype == ntfs ]] || continue
        openNtfsVolume "$part"
        if isHiberStart "$(ntfscat -f "$dev" hiberfil.sys 2>/dev/null | head -c 4 | od -An -v -tx1 | tr -d ' \n')"; then
            checkWindowsSession "$part" "$dev"
            windows="$windows $part"
            # Also an older hibernation, whose volume has no other sign
            [[ " $cached " == *" $part "* ]] || cached="$cached $part"
        fi
        closeNtfsVolume "$part"
    done
    if [[ -z $windows ]]; then
        # Only clear key partitions: they are stored whole, from their mapping (ADR-0028)
        [[ -n $blocked ]] || return 0
        handleError "Windows still has changes for$blocked in its cache, and this disk has no Windows that was shut down with Fast Startup.$(windowsCacheText) (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    cachedParts="$cached"
    # saveOriginalPartitions would write another MBR to the disk for a while
    getPartitionTableType "$hd"
    [[ $table_type != GPT-HYBRID ]] || handleError "Windows was shut down with Fast Startup, and $hd has a hybrid MBR, which FOS cannot capture without a change to the disk.$(windowsCacheText) (${FUNCNAME[0]})\n   Args Passed: $*"
    echo " * Windows on${windows} was shut down with Fast Startup. FOS only reads this disk, and cleans the copy of Windows in memory."
    debugPause
}
# Sets dev to the device that has the NTFS of a partition: the partition, or its
# clear key mapping. closeNtfsVolume ends that.
#
# $1 is the partition
openNtfsVolume() {
    dev="$1"
    isClearKeyPart "$1" || return 0
    openClearKeyPart "$1" || handleError "Could not open the BitLocker partition $1 (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    dev="$clearKeyMap"
}
# $1 is the partition
closeNtfsVolume() {
    closeClearKeyPart || handleError "Could not close the BitLocker partition $1 (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
}
# LUKS partitions (fogproject#4023, ADR-0032). With the passphrase, a capture stores
# what is inside a LUKS2 partition, and a deploy makes a new container with a new
# volume key and a new passphrase. The LUKS partition of the source is only read.
#
# The passphrase is in luksPass (by partition) and luksTyped only. cryptsetup gets it
# from the printf builtin. It never goes into an argument, a file or a here-string, and
# handleError prints the arguments of a function, so it is not one of those either.
#
# Secret, from startLuksPass to forgetLuksPass:
# luksPass:      the passphrase of each partition (capture), or [new] for the first of
#                the two new ones (deploy)
# luksTyped:     what askLuksPass read last. openLuks and formatLuks use it
# luksKey:       the last key
#
# Not secret:
# luksInfo:      the first lines of the sidecar of each partition (capture)
# luksReady:     startLuksPass ran, so the names above are safe to use
# luksShell:     the options of the shell that startLuksPass turned off
# luksTty:       the modes of the terminal before startLuksPrompt, empty when it shows keys
# luksOldTrap:   the INT trap before startLuksPrompt
# luksOpen:      the name of the mapping that is open now, empty for none
# luksMap:       the device of the mapping that openLuks opened last
# luksOptions:   options of cryptsetup, from luksFlagOptions
# luksParts:     the partitions that are stored by what is inside: /dev/sda3 at a
#                capture, d1p3 at a deploy
# luksCrypttabs: the text of each crypttab in them (capture)
# luksAsked:     the partitions with a question for the passphrase, such as sda3 (capture)
# readLuksSidecar sets luksUuid, luksOffset, luksSector, luksInner, luksLabel, luksOther,
# luksTabState, luksFs, luksImage and luksSwap
luksReady=""
luksShell=""
luksTty=""
luksOpen=""
luksParts=""
luksCrypttabs=""
luksAsked=""
# Makes the names of the passphrase empty and local to this shell. A kernel argument
# exports its name, and set -a exports each name. Then each child process would get the
# passphrase.
startLuksPass() {
    [[ -n $luksReady ]] && return 0
    local name=""
    [[ $- == *x* ]] && luksShell="x"
    [[ $- == *a* ]] && luksShell="a$luksShell"
    set +xa
    for name in luksPass luksTyped luksKey luksInfo; do
        contentNamePlain "$name" allowx || handleError "A kernel argument locks the name $name, so FOS cannot keep a passphrase secret. Remove that argument, then try again. (${FUNCNAME[0]})\n   Args Passed: $*"
        unset "$name"
    done
    declare -gA luksPass=() luksInfo=()
    luksReady=1
}
# Forgets each passphrase. handleError runs it, so it must not call handleError.
forgetLuksPass() {
    endLuksPrompt
    [[ -z $luksReady$luksShell ]] && return 0
    unset luksPass luksTyped luksKey 2>/dev/null
    luksReady=""
    [[ -n $luksShell ]] && set "-$luksShell"
    luksShell=""
}
# Drops what is typed already, so no key of a passphrase reaches the next reader. Returns
# 1 when keys still come after 20 seconds: a key is stuck, or something lies on it. It
# also runs without startLuksPass, so it does not use luksKey.
#
# After a key it waits for 1 second without one, so it drops the whole word. The Enter at
# the end of a word would otherwise be Enter alone at the prompt: a raw copy.
drainLuksKeys() {
    local key=""
    local gap=0.05
    local end=$((${EPOCHREALTIME/[.,]/} + 20000000))
    while IFS= read -rsN1 -t "$gap" key; do
        gap=1
        [[ ${EPOCHREALTIME/[.,]/} -lt $end ]] || return 1
    done
    return 0
}
# Hides each key until endLuksPrompt, not only at a prompt: somebody can type the
# passphrase early, or while cryptsetup works. Returns 1 when there is no terminal.
startLuksPrompt() {
    [[ -n $luksTty ]] && return 0
    luksOldTrap=$(trap -p INT)
    luksTty=$(stty -g 2>/dev/null) || return 1
    trap 'endLuksPrompt; echo; kill -INT $BASHPID' INT
    stty -echo -icanon min 1 time 0
}
# Drops what is typed, and puts the terminal and the old INT trap back
endLuksPrompt() {
    [[ -z $luksTty ]] && return 0
    drainLuksKeys
    stty "$luksTty" 2>/dev/null
    luksTty=""
    trap - INT
    eval "$luksOldTrap"
}
# Reads a passphrase into luksTyped. The keys stay hidden until endLuksPrompt.
# Returns 0 for a passphrase, 1 for Enter alone, 2 when nobody is there (no key in time,
# or no console), 3 when somebody started to type and did not finish, and 4 when a key
# was stuck before the prompt.
#
# A key that gets stuck later must end too. So there are at most 512 bytes, the limit of
# cryptsetup itself, and 10 minutes for one prompt.
#
# It reads key by key: in line mode, a read that ends by its limit loses the text and
# turns the echo on again. So it also handles Backspace and Ctrl-U itself.
#
# $1 is the text of the prompt
# $2 is the limit in seconds for the first key
# $3 is the limit for each key after it
askLuksPass() {
    # One byte at a time, also with a UTF-8 locale
    local LC_ALL=C
    local limit="$2"
    local begun=""
    local status=0
    local end=$((SECONDS + 600))
    local left=0
    luksTyped=""
    # No terminal, no person. After Ctrl-C with an old trap, this hides the keys again
    startLuksPrompt || return 2
    drainLuksKeys || return 4
    echo -n "$1"
    while :; do
        left=$((end - SECONDS))
        # A limit of 0 would read nothing and succeed
        [[ $left -gt 0 ]] || { status=1; break; }
        [[ ${limit%.*} -lt $left ]] || limit="$left"
        IFS= read -rsN1 -t "$limit" luksKey
        status=$?
        # Ctrl-C ended the prompt, and the old trap did not end FOS
        [[ -z $luksTty ]] && status=1 && begun=1
        [[ $status -eq 0 ]] || break
        begun=1
        limit="$3"
        case $luksKey in
            $'\n'|$'\r')
                break
                ;;
            $'\x7f'|$'\b')
                # The bytes of one UTF-8 character
                while [[ $luksTyped == *[$'\x80'-$'\xbf'] ]]; do
                    luksTyped="${luksTyped%?}"
                done
                luksTyped="${luksTyped%?}"
                ;;
            $'\x15')
                luksTyped=""
                ;;
            *)
                [[ ${#luksTyped} -lt 512 ]] || { status=1; break; }
                luksTyped+="$luksKey"
                ;;
        esac
    done
    echo
    if [[ $status -ne 0 ]]; then
        luksTyped=""
        [[ -n $begun ]] && return 3
        return 2
    fi
    [[ -n $luksTyped ]]
}
# Opens a LUKS partition with luksTyped and sets luksMap to its device. The messages of
# cryptsetup go to /tmp/cryptsetup.txt. Status 2 is a wrong passphrase.
#
# --disable-locks is for the source: without it, each cryptsetup command repairs a
# damaged header copy, so it writes to the partition, also with --readonly.
#
# $1 is the partition
# $2 and more are options for cryptsetup
openLuks() {
    local part="$1"
    local name="fogluks-${part##*/}"
    shift
    luksMap="/dev/mapper/$name"
    printf '%s' "$luksTyped" | LC_ALL=C cryptsetup -v open --type luks2 --disable-locks "$@" --key-file=- "$part" "$name" >/tmp/cryptsetup.txt 2>&1 || return
    luksOpen="$name"
    udevadm settle
}
# Closes the open mapping, if any, and what FOS opened on top of it. It also runs from
# handleError, so it must not call handleError.
closeLuks() {
    [[ -z $luksOpen ]] && return 0
    local group=""
    umount /tmp/fogluks >/dev/null 2>&1
    group=$(trim "$(pvs --noheadings -o vg_name "/dev/mapper/$luksOpen" 2>/dev/null)")
    [[ -n $group ]] && vgchange -an "$group" >/dev/null 2>&1
    udevadm settle
    cryptsetup close --disable-locks "$luksOpen" >/tmp/cryptsetup.txt 2>&1
    # It can print "busy" and close it all the same
    dmsetup info "$luksOpen" >/dev/null 2>&1 && return 1
    luksOpen=""
}
# Closes each mapping that an earlier task left open, for example after Ctrl-C in a
# debug task. It keeps the disk busy.
closeStaleLuks() {
    local map=""
    for map in /dev/mapper/fogluks-*; do
        [[ -e $map ]] || continue
        luksOpen="${map##*/}"
        closeLuks || handleError "Could not close ${map##*/}, which an earlier task left open. Restart the computer, then try again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    done
}
# Shows a line, and puts it into the task log too
#
# $1 is the text
luksNote() {
    echo " * $1"
    reportToServer warning "$1"
    debugPause
}
# Says that a partition is copied whole, and why
#
# $1 is the partition
# $2 is the reason
luksRaw() {
    luksNote "The encrypted partition $1 is copied whole, so each clone has the encryption key and the passphrase of this computer. Reason: $2."
    rawFact "$1" "$2"
}
# Prints how to get a raw copy of a partition. When the passphrase of another partition
# opened it, there was no question for it.
#
# $1 is the partition, or its mapping
luksRawHint() {
    local name="${1##*/}"
    if [[ " $luksAsked " == *" ${name#fogluks-} "* ]]; then
        echo -n "press Enter at the passphrase for a raw copy"
    else
        echo -n "press Enter at each passphrase question for a raw copy"
    fi
}
# The same line at the capture and at the deploy: FOS found no crypttab, no line for the
# partition, or could not read it
#
# $1 is the partition
luksTabNote() {
    luksNote "FOS could not find in /etc/crypttab how Linux opens $1. If it uses a key file, a clone does not start."
}
# Stops a deploy whose image is not the one that prepareLuksDeploy checked. With $nombr,
# the partition table and the other partitions stay, so the disk is not erased.
#
# $1 is the partition
luksChanged() {
    local erased="The disk is erased already. "
    [[ $nombr -eq 1 ]] && erased=""
    handleError "The description of the encrypted partition $1 changed during the deploy. ${erased}Deploy again when no capture or replication of this image runs. (${FUNCNAME[1]})"
}
# Sets luksOptions to the options of cryptsetup open for the flags in a LUKS header.
# Returns 1 for a flag that FOS does not know.
#
# $1 is the list, with commas
luksFlagOptions() {
    local flag=""
    luksOptions=()
    for flag in ${1//,/ }; do
        case $flag in
            allow-discards) luksOptions+=(--allow-discards) ;;
            same-cpu-crypt) luksOptions+=(--perf-same_cpu_crypt) ;;
            submit-from-crypt-cpus) luksOptions+=(--perf-submit_from_crypt_cpus) ;;
            no-read-workqueue) luksOptions+=(--perf-no_read_workqueue) ;;
            no-write-workqueue) luksOptions+=(--perf-no_write_workqueue) ;;
            high_priority) luksOptions+=(--perf-high_priority) ;;
            *) return 1 ;;
        esac
    done
}
# Reads the JSON header of a LUKS2 partition on stdin. Prints why it can only be copied
# whole (or nothing), the data offset in sectors, the sector size, the flags, the
# number of key slots and the types of its tokens, with | between them.
luksHeader() {
    jq -r '
        .segments["0"] as $data | [.keyslots[].kdf.type] as $kdf
        | ($data.offset | tonumber) as $offset
        | [ if $data.type != "crypt" then "the disk encrypts it itself (OPAL)"
            elif $data.integrity then "it uses dm-integrity"
            elif (.segments | length) != 1 or (.config.requirements.mandatory // [] | length) > 0 then "a change of its encryption (cryptsetup reencrypt) is not finished"
            elif $data.encryption != "aes-xts-plain64" then "it uses the cipher \($data.encryption)"
            elif ($kdf | any(. == "argon2id") | not) then "none of its key slots uses argon2id"
            elif $offset % 4096 != 0 or $offset < 1048576 or $offset > 67108864 then "its data starts at an unusual place"
            else "" end,
            ($offset / 512 | tostring), ($data.sector_size | tostring), (.config.flags // [] | join(",")),
            ($kdf | length | tostring), ([.tokens[].type] | unique | join(", ")) ]
        | join("|")'
}
# Capture only. Asks for the passphrase of each LUKS2 partition that is stored, and
# checks what is inside, before anything is stored. A partition whose passphrase nobody
# types, or that FOS cannot make again, is copied whole, as before.
#
# $@ are the partitions
checkSourceLuks() {
    local part=""
    local part_number=0
    # Why FOS does not ask any more. checkLuksPart sets it
    local luksNobody=""
    local found=""
    for part in "$@"; do
        getPartitionNumber "$part"
        [[ $imgPartitionType != all && $imgPartitionType != $part_number ]] && continue
        blkid -po udev "$part" 2>/dev/null | grep -q '^ID_FS_TYPE=crypto_LUKS$' || continue
        found=1
        # Before the first text, which names a passphrase
        startLuksPrompt
        checkLuksPart "$part"
    done
    # A crypttab in one partition can name another one, so this comes last
    for part in $luksParts; do
        checkLuksCrypttab "$part"
    done
    # Only when no partition stops the capture
    for part in $luksParts; do
        luksNote "FOS stores the files of the encrypted partition $part. The image is NOT encrypted on the server."
        contentUpOn || luksNote "The files also cross the network to the storage node without encryption (NFS)."
    done
    # Each partition gave a line, here or as a raw copy, and partclone clears the screen
    [[ -z $found ]] || usleep 5000000
    # After the wait: somebody who comes too late for the question can still type
    endLuksPrompt
}
# Asks for one partition, looks inside, and notes it in luksParts and luksInfo when
# FOS can store what is inside
#
# $1 is the partition
checkLuksPart() {
    local part="$1"
    local reason="" header="" offset="" sector="" flags="" slots="" tokens=""
    local key="" status=0 try=0 slot="" label=""
    if blkid -po udev "$part" | grep -q '^ID_FS_VERSION=1$'; then
        reason="it is LUKS version 1"
    else
        header=$(cryptsetup luksDump --disable-locks --dump-json-metadata "$part" 2>/dev/null)
        IFS='|' read -r reason offset sector flags slots tokens < <(luksHeader 2>/dev/null <<< "$header")
        if [[ -z $slots ]]; then
            reason="FOS cannot read its header"
        elif [[ -z $reason ]] && ! luksFlagOptions "$flags"; then
            reason="its header has an option that FOS does not know ($flags)"
        fi
    fi
    if [[ -n $reason ]]; then
        luksRaw "$part" "$reason"
        return 0
    fi
    # Only when FOS can ask: a locked name must not stop a raw copy
    startLuksPass
    # Often one passphrase is for all of them
    for key in "${!luksPass[@]}"; do
        luksTyped="${luksPass[$key]}"
        openLuks "$part" --readonly
        status=$?
        [[ $status -eq 0 ]] && break
        [[ $status -eq 2 ]] || luksOpenFailed "$part" "$status"
    done
    while [[ -z $luksOpen ]]; do
        try=$((try + 1))
        status=2
        if [[ -z $luksNobody ]]; then
            luksAsked="$luksAsked ${part##*/}"
            [[ $try -eq 1 ]] && echo " * Type the passphrase to store the files of $part, not the whole partition. Keyboard layout: ${keymap:-us}"
            # After the first try somebody is there, so only Enter makes a raw copy
            if [[ $try -eq 1 ]]; then
                askLuksPass "   Passphrase for the encrypted partition $part (Enter: raw copy, 60 seconds): " 60 300
            else
                askLuksPass "   Passphrase for the encrypted partition $part (Enter: raw copy): " 300 300
            fi
            status=$?
        fi
        if [[ $status -eq 3 || $status -ge 2 && $try -gt 1 ]]; then
            handleError "Nobody finished typing the passphrase for $part, for example 5 minutes without a key, so the capture stops. Check that no key of the keyboard is stuck, then capture again. For a raw copy, press Enter at the passphrase, or type nothing. (${FUNCNAME[0]})\n   Args Passed: $*"
        elif [[ $status -ge 2 ]]; then
            [[ $status -eq 4 ]] && luksNobody="a key of the keyboard is stuck"
            luksNobody="${luksNobody:-nobody typed its passphrase}"
            luksRaw "$part" "$luksNobody"
            return 0
        elif [[ $status -eq 1 ]]; then
            luksRaw "$part" "Enter was pressed without a passphrase"
            return 0
        fi
        openLuks "$part" --readonly
        status=$?
        [[ $status -eq 0 || $status -eq 2 ]] || luksOpenFailed "$part" "$status"
        [[ $status -eq 0 ]] && break
        [[ $try -ge 3 ]] && handleError "Three wrong passphrases for $part, so the capture stops. Capture again. For a raw copy, press Enter at the passphrase, or type nothing. (${FUNCNAME[0]})\n   Args Passed: $*"
        echo " * This passphrase does not open $part. Check the keyboard layout (${keymap:-us}) and Caps Lock."
    done
    luksPass[$part]="$luksTyped"
    slot=$(sed -n 's/^Key slot \([0-9]*\) unlocked.*/\1/p' /tmp/cryptsetup.txt)
    [[ $(jq -r --arg slot "$slot" '.keyslots[$slot].kdf.type' <<< "$header") == argon2id ]] || reason="the passphrase opens a key slot without argon2id, as GRUB needs it"
    # Before a reason to copy it raw: a clone of a hibernated Linux does not start
    checkHibernatedLinux "$luksMap"
    [[ -n $reason ]] || lookInsideLuks "$part"
    label=$(blkid -p -s LABEL -o value "$part")
    label=$(printf '%s' "$label" | base64 -w 0)
    luksInfo[$part]="LUKS 2 $(blkid -p -s UUID -o value "$part") $offset $sector $(blockdev --getsz "$luksMap")
LABEL ${label:--}
FLAGS ${flags:--}
OTHERKEYS $((slots - 1))"
    closeLuks || handleError "Could not close the encrypted partition $part. Restart the computer, then capture again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    if [[ -n $reason ]]; then
        luksRaw "$part" "$reason"
        return 0
    fi
    luksParts="$luksParts $part"
    [[ $slots -gt 1 ]] && luksNote "Other key slots of $part: $((slots - 1))${tokens:+ (${tokens//[^A-Za-z0-9 ,_-]/})}. They are not in the image. Set up TPM, FIDO2 and recovery keys again on each clone."
    return 0
}
# cryptsetup failed, and not because of the passphrase
#
# $1 is the partition
# $2 is the exit code
luksOpenFailed() {
    handleError "FOS could not open the encrypted partition $1. This is not a wrong passphrase (cryptsetup exit code $2). Restart the computer, then capture again. If it fails again, $(luksRawHint "$1"). (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
}
# Looks into the open mapping. Sets reason when FOS cannot make the inside again, adds
# each crypttab to luksCrypttabs, and stops when Linux was not shut down cleanly.
#
# $1 is the partition
lookInsideLuks() {
    local part="$1"
    local volume="" fstype="" type="" dirty=""
    openSourceVolumes "$luksMap"
    if [[ -n $lvm_unsupported ]]; then
        reason="$lvm_unsupported"
    elif [[ -n $sourceGroup && $(wc -w <<< "$sourceVolumes") -ne $(lvs --noheadings -o lv_name -S "$sourceGroup" 2>/dev/null | wc -l) ]]; then
        reason="FOS cannot read each volume in it"
    elif [[ -z ${sourceVolumes// } ]]; then
        reason="the volume group in it is empty"
    fi
    for volume in $sourceVolumes; do
        fsTypeSetting "$volume"
        case $fstype in
            extfs|xfs|swap)
                ;;
            btrfs)
                [[ $(btrfs inspect-internal dump-super "$volume" 2>/dev/null | awk '$1 == "num_devices" {print $2}') == 1 ]] || reason="the btrfs in it uses more than one device"
                ;;
            *)
                type=$(blkid -p -s TYPE -o value "$volume" 2>/dev/null)
                reason="FOS cannot store what is in it by its files (${volume##*/}: ${type:-not known})"
                # FOS sees that it is LVM only after the passphrase
                [[ $type == LVM2_member && $skiplvm -eq 1 ]] && reason="the kernel argument skiplvm=1 is set, so FOS does not store the LVM volumes in it"
                ;;
        esac
    done
    if [[ -z $reason ]]; then
        for volume in $sourceVolumes; do
            fsTypeSetting "$volume"
            hasOpenJournal "$volume" "$fstype" && dirty="$volume"
        done
        [[ -z $dirty ]] || handleError "Linux on $part was not shut down cleanly ($dirty). Start Linux, shut it down with: systemctl poweroff, then capture again. Or $(luksRawHint "$part"). (${FUNCNAME[0]})\n   Args Passed: $*"
        for volume in $sourceVolumes; do
            fsTypeSetting "$volume"
            case $fstype in
                extfs)
                    readLuksRoot "$volume" ext4 ro,noload
                    ;;
                xfs)
                    readLuksRoot "$volume" xfs ro,norecovery,nouuid
                    ;;
                btrfs)
                    readLuksRoot "$volume" btrfs ro,rescue=nologreplay
                    # Fedora has its root in the subvolume root, Ubuntu in @
                    readLuksRoot "$volume" btrfs ro,rescue=nologreplay,subvolid=5 '/*'
                    ;;
            esac
        done
    fi
    closeSourceVolumes
}
# Mounts a file system of the source read-only. Adds its crypttab to luksCrypttabs, and
# sets reason when GRUB starts from it. When it does not mount, nothing is known, and the
# capture warns later. No symlink is followed: it would lead into FOS.
#
# $1 is the device
# $2 is its type for mount
# $3 has the options that keep mount from a write
# $4 is optional: a pattern for the folders to look into
readLuksRoot() {
    local dir=""
    local grub=""
    mkdir -p /tmp/fogluks
    mount -t "$2" -o "$3,nodev,nosuid,noexec" "$1" /tmp/fogluks >/dev/null 2>&1 || return 0
    for dir in /tmp/fogluks$4; do
        [[ -d $dir && ! -L $dir ]] || continue
        [[ -f $dir/etc/crypttab && ! -L $dir/etc/crypttab && ! -L $dir/etc ]] && luksCrypttabs="$luksCrypttabs$(head -c 65536 "$dir/etc/crypttab" | tr -d '\0')"$'\n'
        # The second pattern is for a volume that is /boot itself
        for grub in "$dir"/boot/grub*/grub.cfg "$dir"/grub*/grub.cfg; do
            [[ -f $grub && ! -L $grub && ! -L ${grub%/*} && ! -L $dir/boot ]] && reason="GRUB opens it to start Linux"
        done
    done
    umount /tmp/fogluks >/dev/null 2>&1 || handleError "Could not unmount $1. Restart the computer, then capture again. (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Stops the capture when a clone would not start: Linux opens the partition with a key
# file, a script, one fixed volume key or another key slot than 0. The clone has a new
# key, and only in slot 0. Adds the result to luksInfo.
#
# $1 is the partition
checkLuksCrypttab() {
    local part="$1"
    local name="" source="" key="" options="" state="unknown"
    local uuid=$(blkid -p -s UUID -o value "$part")
    local label=$(blkid -p -s LABEL -o value "$part")
    local partuuid=$(blkid -p -s PART_ENTRY_UUID -o value "$part")
    local again="rebuild the initramfs (update-initramfs -u -k all or dracut -f --regenerate-all) and capture again, or $(luksRawHint "$part")."
    # Not on stdin: the pause of handleError in a debug task reads the keyboard
    while read -r -u 3 name source key options _; do
        [[ -z $source || $name == \#* ]] && continue
        source="${source//\"/}"
        case $source in
            UUID=*|*/by-uuid/*)
                source="${source##*[=/]}"
                [[ ${source,,} == "${uuid,,}" ]] || continue
                ;;
            PARTUUID=*|*/by-partuuid/*)
                source="${source##*[=/]}"
                [[ ${source,,} == "${partuuid,,}" ]] || continue
                ;;
            LABEL=*)
                [[ ${source#LABEL=} == "$label" ]] || continue
                ;;
            */by-label/*)
                [[ ${source##*/} == "$label" ]] || continue
                ;;
            *)
                [[ $(readlink -f "$source") == "$part" ]] || continue
                ;;
        esac
        state="ok"
        options=",$options,"
        [[ $options == *,fixate-volume-key=* ]] && handleError "Linux opens $part only with its present key (fixate-volume-key= in /etc/crypttab), so a clone would not start. Remove that option from /etc/crypttab, $again (${FUNCNAME[0]})\n   Args Passed: $*"
        # systemd writes key-slot=, Debian keyslot=
        [[ $options == *,key?(-)slot=!(0|*,*),* ]] && handleError "Linux opens $part only with one key slot (key-slot= or keyslot= in /etc/crypttab), but a clone has its passphrase in slot 0 and would not start. Remove that option from /etc/crypttab, $again (${FUNCNAME[0]})\n   Args Passed: $*"
        # decrypt_keyctl asks for the passphrase, and the key is only a name for it
        [[ $options == *,keyscript=!(?(*/)decrypt_keyctl|*,*),* ]] && handleError "Linux opens $part with a script (keyscript= in /etc/crypttab), so a clone would not start. Remove that option and set the key to none in /etc/crypttab, $again (${FUNCNAME[0]})\n   Args Passed: $*"
        [[ $key == @(""|none|-) || $options == *,keyscript=* ]] || handleError "Linux opens $part with the key file ${key//\\/}, so a clone would not start. Set the key to none in /etc/crypttab, $again (${FUNCNAME[0]})\n   Args Passed: $*"
    done 3<<< "$luksCrypttabs"
    luksInfo[$part]="${luksInfo[$part]}
CRYPTTAB $state"
    [[ $state == ok ]] || luksTabNote "$part"
}
# Stores what is inside a LUKS partition, and the sidecar for the deploy. Its format is
# in ADR-0032. Nothing of the header that protects the source is in it.
#
# $1 is the partition
# $2 is the disk number of the image
# $3 is the path to the image
saveLuksPartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    local part_number=0
    local lvmfilename=""
    local lvmvgcfgfilename=""
    local luksimagefilename=""
    local fstype=""
    local uuid=""
    getPartitionNumber "$part"
    lvmFileName "$imagePath" "$disk_number" "$part_number"
    lvmVgcfgFileName "$imagePath" "$disk_number" "$part_number"
    luksImageFileName "$imagePath" "$disk_number" "$part_number"
    luksTyped="${luksPass[$part]}"
    openLuks "$part" --readonly || luksOpenFailed "$part" $?
    echo "LUKSFORMAT 1
${luksInfo[$part]}" > "$lvmfilename"
    # An older FOS reads this file instead, and its deploy fails. Without the file it
    # would leave the partition empty and report a success.
    echo "This image needs a newer FOS" > "$imagePath/d${disk_number}p${part_number}.img"
    # An older FOS stops with a wrong message when this file is missing. LVM fills it
    : > "$lvmvgcfgfilename"
    fsTypeSetting "$luksMap"
    case $fstype in
        lvm)
            saveLVMPartition "$luksMap" "$disk_number" "$imagePath"
            ;;
        swap)
            uuid=$(blkid -p -s UUID -o value "$luksMap")
            echo "FS swap - ${uuid:--}" >> "$lvmfilename"
            ;;
        *)
            echo "FS $fstype ${luksimagefilename##*/} -" >> "$lvmfilename"
            savePartclone "$luksMap" "$luksimagefilename" "$fstype"
            ;;
    esac
    # On a full share it is empty or cut
    readLuksSidecar "$lvmfilename" || handleError "Could not store the description of the encrypted partition $part. Restart the computer, then capture again. (${FUNCNAME[0]})\n   Args Passed: $*"
    addCaptureFact "$part" "$disk_number" "$luksMap" "$fstype"
    closeLuks || handleError "Could not close the encrypted partition $part. Restart the computer, then capture again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
}
# Reads the sidecar of a LUKS partition into the variables luks*. Returns 1 when a field
# is not exactly as expected: any computer can write to the share, and the values
# become arguments. It reads the file once, so these variables have the text that it
# checked. The PV, VG and LV lines are only checked here: restoreLVMPartition reads them
# from the share again.
#
# $1 is the sidecar
readLuksSidecar() {
    local LC_ALL=C
    local number="[1-9][0-9]{0,14}"
    local uuid="[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
    local lvmid="[A-Za-z0-9]{6}(-[A-Za-z0-9]{4}){5}-[A-Za-z0-9]{6}"
    local name="[A-Za-z0-9_+.][A-Za-z0-9_+.-]*"
    local text=$(tr -d '\0' 2>/dev/null < "$1")
    local tags=$(awk '{printf "%s ", $1}' <<< "$text")
    local label=""
    local flags=""
    [[ $tags =~ ^"LUKSFORMAT LUKS LABEL FLAGS OTHERKEYS CRYPTTAB "("FS "|"PV VG "("LV ")+)$ ]] || return 1
    ! grep -qvxE "LUKSFORMAT 1|LUKS 2 $uuid $number (512|1024|2048|4096) $number|LABEL (-|[A-Za-z0-9+/]+={0,2})|FLAGS (-|[a-z_,-]+)|OTHERKEYS [0-9]{1,2}|CRYPTTAB (ok|unknown)|FS ((extfs|xfs|btrfs) d[0-9]+p[0-9]+\.luks\.img -|swap - (-|$uuid))|PV $lvmid /dev/mapper/fogluks-[a-z0-9]+ $number $number|VG $name $lvmid $number|LV $name $lvmid $number $number ((extfs|xfs|btrfs) d[0-9]+p[0-9]+\.$name\.img -|swap - (-|$uuid))" <<< "$text" || return 1
    read -r _ _ luksUuid luksOffset luksSector luksInner < <(grep '^LUKS ' <<< "$text")
    read -r _ label < <(grep '^LABEL ' <<< "$text")
    read -r _ flags < <(grep '^FLAGS ' <<< "$text")
    read -r _ luksOther < <(grep '^OTHERKEYS ' <<< "$text")
    read -r _ luksTabState < <(grep '^CRYPTTAB ' <<< "$text")
    read -r _ luksFs luksImage luksSwap < <(grep '^FS ' <<< "$text")
    [[ $luksOffset -ge 2048 && $luksOffset -le 131072 && $((luksOffset % 8)) -eq 0 ]] || return 1
    [[ $((luksInner * 512 % luksSector)) -eq 0 ]] || return 1
    luksLabel=""
    [[ $label == - ]] || luksLabel=$(base64 -d <<< "$label" 2>/dev/null | tr -d '\0')
    luksFlagOptions "${flags#-}"
}
# Makes a LUKS container for the sidecar that readLuksSidecar read, with luksTyped. The
# key settings are fixed and are not from the image: a computer that can write to the
# share could make them weak. They are the defaults of cryptsetup.
#
# $1 is the partition, or a file
formatLuks() {
    printf '%s' "$luksTyped" | LC_ALL=C cryptsetup luksFormat -q --type luks2 --uuid "$luksUuid" --offset "$luksOffset" --sector-size "$luksSector" ${luksLabel:+--label "$luksLabel"} --cipher aes-xts-plain64 --key-size 512 --hash sha256 --pbkdf argon2id --key-file=- "$1" >/tmp/cryptsetup.txt 2>&1
}
# Deploy only. Before the first write: checks each LUKS partition that this deploy makes
# again, and asks for the new passphrase. Stops when one of them would fail later, or
# when nobody types.
#
# It reads $disks, $hd, $imagePath, $imgType, $imgPartitionType, $nombr and $mc
prepareLuksDeploy() {
    [[ $imgPartitionType == mbr || $imgType == dd || ! -d $imagePath ]] && return 0
    # Not "nothing was written": a firmware update can write the ESP before this
    local nothing="No disk was erased."
    local targets="$hd"
    local disk="" file="" format="" room="" status=0 try=0 memory=0
    local disk_number=0
    local number=0
    local sidecars=()
    [[ $imgType == mpa ]] && targets="$disks"
    for disk in $targets; do
        disk_number=$((disk_number + 1))
        for file in "$imagePath/d${disk_number}p"*.lvm; do
            format=$(head -n 1 "$file" 2>/dev/null)
            [[ $format == LUKSFORMAT* ]] || continue
            number="${file##*p}"
            number="${number%.lvm}"
            [[ $imgPartitionType != all && $imgPartitionType != "$number" ]] && continue
            [[ $mc == yes ]] && handleError "Multicast cannot deploy this image. Cancel the session, then deploy it with unicast. $nothing (${FUNCNAME[0]})"
            [[ $format == "LUKSFORMAT 1" ]] || handleError "A newer FOS captured the encrypted partition $number of this image. Update FOS, then deploy again. $nothing (${FUNCNAME[0]})"
            readLuksSidecar "$file" || handleError "The description of the encrypted partition $number (${file##*/}) is not valid. Capture the image again. $nothing (${FUNCNAME[0]})"
            [[ $nombr -eq 1 ]] || validateImageSectorSize "$disk" "$disk_number" "$imagePath" check
            room=$(luksPartRoom "$disk" "$disk_number" "$number")
            [[ $room =~ ^[0-9]+$ ]] || handleError "FOS cannot tell how large partition $number is on $disk, or the image does not fit. Use a disk as large as the one of the image. $nothing (${FUNCNAME[0]})"
            [[ $room -ge $((luksOffset + luksInner)) ]] || handleError "The encrypted partition $number needs $(((luksOffset + luksInner + 2047) / 2048)) MiB, but it has only $((room / 2048)) MiB on $disk. Use a larger partition or disk. $nothing (${FUNCNAME[0]})"
            # cryptsetup refuses to open it otherwise, and that is after the erase
            [[ $(((room - luksOffset) * 512 % luksSector)) -eq 0 ]] || handleError "The size of partition $number on $disk is not a multiple of $luksSector bytes, as its encryption needs. Change the size of the partition, then deploy again. $nothing (${FUNCNAME[0]})"
            sidecars+=("$file")
            luksParts="$luksParts d${disk_number}p$number"
        done
    done
    [[ ${#sidecars[@]} -eq 0 ]] && return 0
    startLuksPass
    startLuksPrompt
    echo " * This image has encrypted partitions: ${#sidecars[@]}. Type a new passphrase for this computer. Keyboard layout: ${keymap:-us}"
    contentOn || luksNote "The files of the encrypted partitions cross the network from the storage node without encryption (NFS)."
    while :; do
        try=$((try + 1))
        askLuksPass "   New passphrase: " 300 300
        status=$?
        if [[ $status -eq 0 ]]; then
            luksPass[new]="$luksTyped"
            askLuksPass "   Type it again: " 300 300
            status=$?
            [[ $status -eq 0 && $luksTyped == "${luksPass[new]}" ]] && break
            [[ $status -le 1 ]] && echo " * The two passphrases are not the same."
        elif [[ $status -eq 1 ]]; then
            echo " * An empty passphrase is not possible."
        fi
        [[ $status -eq 4 ]] && handleError "A key of the keyboard is stuck, so nobody can type the new passphrase. Check the keyboard, then deploy again. $nothing (${FUNCNAME[0]})"
        [[ $status -eq 3 ]] && handleError "Nobody finished typing the new passphrase, for example 5 minutes without a key. Check that no key of the keyboard is stuck, then deploy again. $nothing (${FUNCNAME[0]})"
        [[ $status -eq 2 ]] && handleError "Nobody typed the new passphrase. An image with an encrypted partition needs a person at the computer. $nothing (${FUNCNAME[0]})"
        [[ $try -ge 3 ]] && handleError "Three tries without the same passphrase twice. $nothing Deploy again. (${FUNCNAME[0]})"
    done
    # The same command on a file: what fails here would fail after the erase
    dots "Testing the encryption"
    for file in "${sidecars[@]}"; do
        rm -f /tmp/fogluks.trial
        readLuksSidecar "$file" && truncate -s $((luksOffset * 512 + 1048576)) /tmp/fogluks.trial && formatLuks /tmp/fogluks.trial || handleError "This computer cannot make the encrypted partition. $nothing Restart the computer, then deploy again. If it fails again, the text below says why. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)"
        memory=$(cryptsetup luksDump --dump-json-metadata /tmp/fogluks.trial 2>/dev/null | jq -r '.keyslots["0"].kdf.memory')
        rm -f /tmp/fogluks.trial
        [[ $memory =~ ^[0-9]+$ && $memory -ge 65536 ]] || handleError "This computer has too little free memory to protect the passphrase well. $nothing Use a computer with more memory, or an image without an encrypted partition. (${FUNCNAME[0]})"
    done
    endLuksPrompt
    echo "Done"
    [[ $memory -lt 524288 ]] && echo " * The passphrase protection uses $((memory / 1024)) MiB of memory, less than normal."
    debugPause
}
# Prints how many sectors of 512 bytes a partition of the image gets on a disk, and
# nothing when that is not known. Reads only.
#
# $1 is the disk
# $2 is the disk number of the image
# $3 is the partition number
luksPartRoom() {
    local disk="$1"
    local part="" parts=""
    local part_number=0
    local table="" end=""
    if [[ $nombr -eq 1 ]]; then
        getPartitions "$disk"
        for part in $parts; do
            getPartitionNumber "$part"
            [[ $part_number == "$3" ]] && blockdev --getsz "$part"
        done
        return
    fi
    table=$(deployTable "$disk" "$2") || return
    # The kernel cuts an MBR partition at the end of the disk
    [[ $imgType == mps ]] && end=$(blockdev --getsz "$disk")
    awk -v number="$3" -v end="$end" '
        BEGIN { sector = 512 }
        $1 == "sector-size:" { sector = $2 }
        /start=/ {
            part = $1
            sub(/.*[^0-9]/, "", part)
            if (part != number || !match($0, /size=[ ]*[0-9]+/)) next
            room = substr($0, RSTART + 5, RLENGTH - 5) * sector / 512
            match($0, /start=[ ]*[0-9]+/)
            start = substr($0, RSTART + 6, RLENGTH - 6) * sector / 512
            if (end && start + room > end) room = end - start
            printf "%.0f\n", room
        }' <<< "$table"
}
# Makes a LUKS partition again: a new container with luksTyped, then what was inside
#
# $1 is the partition
# $2 is the disk number of the image
# $3 is the path to the image
# $4 is the multicast flag
restoreLuksPartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    local mc="$4"
    local part_number=0
    local lvmfilename=""
    local split=""
    local option=""
    [[ $imgFormat -eq 6 || $imgFormat -eq 4 || $imgFormat -eq 2 ]] && split='*'
    getPartitionNumber "$part"
    lvmFileName "$imagePath" "$disk_number" "$part_number"
    # Read again: the share can change after prepareLuksDeploy
    [[ -n $luksReady && -n $luksTyped ]] && readLuksSidecar "$lvmfilename" || luksChanged "$part"
    dots "Encrypting partition ($part)"
    formatLuks "$part"
    checkStatus $? "silent" "Could not make the encrypted partition $part. Restart the computer, then deploy again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    openLuks "$part" "${luksOptions[@]}" ${luksOptions:+--persistent}
    checkStatus $? "done" "Could not open the encrypted partition $part. Restart the computer, then deploy again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    debugPause
    case $luksFs in
        "")
            restoreLVMPartition "$luksMap" "$disk_number" "$imagePath" "$mc"
            ;;
        swap)
            dots "Recreating swap ($part)"
            [[ $luksSwap != - ]] && option="-U $luksSwap"
            mkswap $option "$luksMap" >/dev/null 2>&1
            checkStatus $? "done" "Could not create swap on $part. Restart the computer, then deploy again. (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
        *)
            wipefs -a "$luksMap" >/dev/null 2>&1
            ls $imagePath/$luksImage$split >/dev/null 2>&1 || handleError "The image has no file $luksImage. Capture the image again. (${FUNCNAME[0]})\n   Args Passed: $*"
            writeImage "$imagePath/$luksImage$split" "$luksMap" "$mc"
            ;;
    esac
    closeLuks || handleError "Could not close the encrypted partition $part. Restart the computer, then deploy again. (${FUNCNAME[0]})\n   Info: $(cat /tmp/cryptsetup.txt)\n   Args Passed: $*"
    [[ $luksOther -gt 0 ]] && luksNote "Other key slots of $part on the captured computer: $luksOther. They are not in the image. Set up TPM, FIDO2 and recovery keys again on this computer."
    [[ $luksTabState == ok ]] || luksTabNote "$part"
    return 0
}
# Sets lvmReadOnly to the option that activates the volumes of a group read-only when
# they are in a LUKS partition of the source. The kernel lets a writable volume write
# through a read-only mapping.
#
# $1 is the volume group
setLvmReadOnly() {
    lvmReadOnly=()
    [[ -z $luksOpen ]] || lvmReadOnly=(--config "activation{read_only_volume_list=[\"$1\"]}")
}
# Sets sourceVolumes to the devices of a partition that can hold a file system or
# swap: the partition, or for LVM each linear volume of its group. It activates
# those volumes and no other kind: a thin pool can change when it is activated.
# closeSourceVolumes ends that. A volume that cannot be activated is left out.
#
# $1 is the partition
openSourceVolumes() {
    local part="$1"
    local fstype=""
    local lvname=""
    local lvnames=""
    sourceVolumes="$part"
    sourceGroup=""
    lvm_unsupported=""
    fsTypeSetting "$part"
    [[ $fstype != lvm ]] && return 0
    sourceVolumes=""
    probeLVMPartition "$part"
    [[ -z $lvm_vggroup ]] && return 0
    # By UUID: two disks can have groups of the same name, and then LVM refuses the
    # name
    sourceGroup="vg_uuid=\"$(trim "$(pvs --noheadings -o vg_uuid "$part" 2>/dev/null)")\""
    # The layout of a snapshot and of its origin is linear too, only the role differs
    lvnames=$(lvs --noheadings -o lv_name,lv_layout,lv_role -S "$sourceGroup" 2>/dev/null | awk '$2 == "linear" && $3 !~ /snapshot|origin/ {print $1}')
    setLvmReadOnly "$lvm_vggroup"
    for lvname in $lvnames; do
        lvchange -ay "${lvmReadOnly[@]}" -S "$sourceGroup && lv_name=\"$lvname\"" >/dev/null 2>&1
    done
    udevadm settle >/dev/null 2>&1
    for lvname in $lvnames; do
        [[ -e /dev/$lvm_vggroup/$lvname ]] && sourceVolumes="$sourceVolumes /dev/$lvm_vggroup/$lvname"
    done
    return 0
}
closeSourceVolumes() {
    [[ -z $sourceGroup ]] && return 0
    vgchange -an -S "$sourceGroup" >/dev/null 2>&1 || echo " * Warning: could not deactivate volume group $lvm_vggroup"
    sourceGroup=""
}
# Capture only. Stops when a Linux is hibernated: its memory is in a swap area,
# and it still counts on every file system as it was. A shrink or a journal replay
# would damage this computer when it resumes, and a clone would resume on other
# hardware. blkid has one name, swsuspend, for each way to hibernate, TuxOnIce
# included. A resume image in a swap FILE cannot be found this way, and neither can
# one in an encrypted swap area.
#
# $1 is the partition, or a disk that has none
checkHibernatedLinux() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local volume=""
    local found=""
    # Look into LVM also when the capture copies it raw
    local skiplvm=0
    openSourceVolumes "$part"
    for volume in $sourceVolumes; do
        blkid -po udev "$volume" 2>/dev/null | grep -q '^ID_FS_TYPE=swsuspend$' && found="$volume"
    done
    closeSourceVolumes
    [[ -z $found ]] || handleError "Linux on this computer is hibernated (its memory is saved on $found). A capture now can damage this computer, and the image would not start correctly. Start Linux, shut it down with: systemctl poweroff, then capture again.\n   If this message comes back, the swap area has an old mark that no Linux removes. Only when no Linux on this computer is hibernated: start Linux, find the swap area with: sudo blkid -t TYPE=swsuspend, then remove the mark with: sudo swapon DEVICE. It keeps the UUID and the label. (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Capture of one disk only. The swap area of its Linux can be on another disk. A
# Windows does not use one, so for it the other disks do not count.
#
# It reads $parts, $hd and $allDisks
checkHibernatedOtherDisks() {
    local disk=""
    local part=""
    local linux=""
    local fstype=""
    # With skiplvm=1, fsTypeSetting would not say that a partition is LVM
    local skiplvm=0
    for part in $parts; do
        fsTypeSetting "$part"
        [[ $fstype == @(extfs|xfs|btrfs|f2fs|lvm) ]] && linux=1
    done
    [[ -z $linux ]] && return 0
    local parts=""
    for disk in $allDisks; do
        [[ $disk == "$hd" || $disk =~ mmcblk[0-9]+boot[0-9]+ ]] && continue
        getPartitions "$disk"
        # Swap can also fill a disk that has no partitions
        for part in ${parts:-$disk}; do
            checkHibernatedLinux "$part"
        done
    done
}
# Whether a file system has changes that are only in its journal, and that the next
# mount would write. Reads only. When the tool cannot read it, a warning says so and
# the capture goes on: partclone decides then, as before.
#
# $1 is the device
# $2 is its type, from fsTypeSetting
hasOpenJournal() {
    local dev="$1"
    local fstype="$2"
    local state=""
    local unknown="FOS cannot read the state of the $fstype file system on $dev. If it was not shut down cleanly, the image can have old files."
    [[ -z $dev ]] && handleError "No device passed (${FUNCNAME[0]})\n   Args Passed: $*"
    case $fstype in
        extfs)
            if state=$(dumpe2fs -h "$dev" 2>/dev/null); then
                grep -qw needs_recovery <<< "$state"
                return
            fi
            ;;
        xfs)
            # Not clean, or a log that xfs_logprint cannot read. partclone.xfs
            # refuses a log on another device and says so.
            [[ $(xfsLogState "$dev") != @(*'<CLEAN>'*|*'external log'*) ]]
            return
            ;;
        btrfs)
            if state=$(btrfs inspect-internal dump-super "$dev" 2>/dev/null); then
                # The tree of changes that fsync wrote and no commit has yet
                [[ $(awk '$1 == "log_root" {print $2}' <<< "$state") == *[1-9]* ]]
                return
            fi
            ;;
        *)
            return 1
            ;;
    esac
    echo " * Warning: $unknown"
    reportToServer warning "$unknown"
    return 1
}
# Prints the line of xfs_logprint that has the state of the log. Reads only.
#
# $1 is the device
xfsLogState() {
    xfs_logprint -t "$1" 2>&1 | awk '/state: <|external log/ {print; exit}'
}
# Capture only. partclone reads a file system without its journal, and warns
# nobody. After a power cut the image then has old or damaged files. So write the
# open changes to their place first, as the next start of the computer would. A
# file system without open changes is not written to. Call it after
# checkHibernatedLinux: a replay damages a hibernated Linux.
#
# $1 is the partition
replaySourceJournal() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    local fstype=""
    local volume=""
    getPartitionNumber "$part"
    [[ $imgPartitionType != all && $imgPartitionType != $part_number ]] && return 0
    # Captured raw, and dm-verity needs each block as it is
    isChromeOSPart "$part" && return 0
    openSourceVolumes "$part"
    # A volume group that is copied raw keeps its journals for the next start
    [[ -n $lvm_unsupported ]] && sourceVolumes=""
    for volume in $sourceVolumes; do
        fsTypeSetting "$volume"
        # A resizable capture runs a full e2fsck on each ext file system
        [[ $fstype == extfs && $imgType == [Nn] ]] && ! isReadOnlyPart "$part" && continue
        hasOpenJournal "$volume" "$fstype" || continue
        if isReadOnlyPart "$part"; then
            closeSourceVolumes
            handleError "Linux was not shut down cleanly: it has open changes on $volume. FOS cannot finish them, because Windows on this disk used Fast Startup and FOS only reads the disk. Start Linux, shut it down with: systemctl poweroff, then capture again. (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        dots "Finishing the last writes on ${volume##*/}"
        if replayJournal "$volume" "$fstype" >/tmp/replay.txt 2>&1; then
            echo "Done"
            debugPause
            continue
        fi
        echo "Failed"
        debugPause
        closeSourceVolumes
        handleError "Linux was not shut down cleanly, and FOS cannot finish the last writes on $volume. An image of it could have damaged files. Start Linux, shut it down with: systemctl poweroff, then capture again. (${FUNCNAME[0]})\n   Info: $(tail -n 5 /tmp/replay.txt)\n   Args Passed: $*"
    done
    closeSourceVolumes
}
# Writes the open changes of a file system to their place. Returns 1 when that
# fails, or when changes are still open afterward.
#
# $1 is the device
# $2 is its type, from fsTypeSetting
replayJournal() {
    local dev="$1"
    local fstype="$2"
    case $fstype in
        extfs)
            # What Linux runs at its start. Not only the journal: the superblock keeps old
            # free counts until e2fsck corrects them, and partclone refuses to copy then.
            # Below 4 is clean or corrected, see checkExtfs
            e2fsck -p "$dev"
            [[ $? -lt 4 ]] || return 1
            ;;
        xfs)
            # Only the kernel can replay it. nouuid: a clone can be in this computer too
            mountAndUnmount "$dev" xfs -o nouuid || return 1
            # The kernel took a log that xfs_logprint cannot read
            [[ $(xfsLogState "$dev") != *'<DIRTY>'* ]]
            return
            ;;
        btrfs)
            # For a file system on more than one device
            btrfs device scan
            # skip_balance: a balance that was interrupted would go on, and move data
            mountAndUnmount "$dev" btrfs -o skip_balance || return 1
            ;;
    esac
    ! hasOpenJournal "$dev" "$fstype"
}
# Mounts a file system and unmounts it, so that the kernel replays its journal.
# Returns 1 when one of the two fails.
#
# $1 is the device
# $2 is its type for mount
# $3 and more are other arguments of mount
mountAndUnmount() {
    local dev="$1"
    local fstype="$2"
    shift 2
    mkdir -p /tmp/replay
    mount -t "$fstype" "$@" "$dev" /tmp/replay && umount /tmp/replay
}
# Gets the filesystem type of the partition passed
#
# $1 is the partition
fsTypeSetting() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # The image of a clear key partition holds the plain NTFS
    if isClearKeyPart "$part"; then
        fstype="ntfs"
        return
    fi
    local blk_fs=$(blkid -po udev $part | awk -F= '/FS_TYPE=/{print $2}')
    case $blk_fs in
        apfs)
            fstype="apfs"
            ;;
        btrfs)
            fstype="btrfs"
            ;;
        ext[2-4])
            fstype="extfs"
            ;;
        f2fs)
            fstype="f2fs"
            ;;
        hfsplus)
            fstype="hfsp"
            ;;
        LVM2_member)
            # An LVM2 physical volume; captured per-LV (see docs/adr/0004).
            # skiplvm=1 on the kernel command line reverts to the raw blob.
            [[ $skiplvm -eq 1 ]] && fstype="imager" || fstype="lvm"
            ;;
        ntfs)
            fstype="ntfs"
            ;;
        swap)
            fstype="swap"
            ;;
        vfat)
            fstype="fat"
            ;;
        xfs)
            fstype="xfs"
            ;;
        *)
            fstype="imager"
            ;;
    esac
}
# Gets the partition entry name
#
# $1 is the partition
getPartName() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    partname=$(blkid -po udev $part | awk -F= '/PART_ENTRY_NAME=/{print $2}')
}
# Gets the partition entry type
#
# $1 is the partition
getPartType() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    parttype=$(blkid -po udev $part | awk -F= '/PART_ENTRY_TYPE=/{print $2}')
}
# Succeeds when the partition has the ChromeOS kernel or rootfs GPT type GUID
# (fos#288). Both hold a dm-verity hash tree after the end of the filesystem,
# which a filesystem-aware partclone does not copy and a resize would break, so
# they are fixed size and captured raw. The GUID compare ignores case.
#
# $1 is the partition
isChromeOSPart() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local parttype=""
    getPartType "$part"
    case ${parttype,,} in
        fe3a2a5d-4f32-41a7-b725-accc3285a309|3cb8e202-3b7e-47dd-8a3c-7ff2a13cfcec)
            return 0
            ;;
    esac
    return 1
}
# Gets the entry schemed (dos, gpt, etc...)
#
# $1 is the partition
getPartitionEntryScheme() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    scheme=$(blkid -po udev $part | awk -F= '/PART_ENTRY_SCHEME=/{print $2}')
}
# Checks if the partition is dos extended (mbr with logical parts)
#
# $1 is the partition
partitionIsDosExtended() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local scheme=""
    getPartitionEntryScheme "$part"
    debugEcho "scheme = $scheme" 1>&2
    case $scheme in
        dos)
            echo "no"
            ;;
        *)
            local parttype=""
            getPartType "$part"
            debugEcho "parttype = $parttype" 1>&2
            [[ $parttype == +(0x5|0xf) ]] && echo "yes" || echo "no"
            ;;
    esac
    debugPause
}
# Returns the block size of a partition
#
# $1 is the partition
# $2 is the variable to set
getPartBlockSize() {
    local part="$1"
    local varVar="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $varVar ]] && handleError "No variable to set passed (${FUNCNAME[0]})\n   Args Passed: $*"
    printf -v "$varVar" $(blockdev --getpbsz $part)
}
# Retrieve available space from NFS share
# Should only be used when the share is mounted to `/images`
getServerDiskSpaceAvailable() {
    local space=$(df -h | grep "/images" | sed -n '/dev/{s/  */ /gp}' | cut -d ' ' -f4)
    [[ $space == "0" ]] && local space="0M"
    echo $space
}
# The "Server Disk Space Available" line of a failed capture, with its leading
# \n for handleError. It prints nothing for an HTTPS upload: no share is mounted.
captureSpaceLine() {
    contentUpOn && return 0
    printf '\\n    Server Disk Space Available: %s' "$(getServerDiskSpaceAvailable)"
}
# Prepares location info for uploads
#
# $1 is the image path
prepareUploadLocation() {
    local imagePath="$1"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if contentUpOn; then
        # The capture goes to the node over HTTPS (fogproject#3028). The image
        # path is a local staging folder in /tmp, for the small files. reset
        # empties the node's staging folder. No NFS fallback after it.
        dots "Preparing backup location"
        rm -rf "$imagePath"
        mkdir -p "$imagePath" >/dev/null 2>&1
        checkStatus $? "silent" "Failed to create the staging folder (${FUNCNAME[0]})\n   Args Passed: $*"
        contentUpWriteHeader
        contentUpSend POST "$cuUrl?op=reset" --data ''
        contentUpCheck "the staging folder" $?
        echo "Done"
        debugPause
        return 0
    fi
    dots "Preparing backup location"
    if [[ ! -d $imagePath ]]; then
        mkdir -p $imagePath >/dev/null 2>&1
        case $? in
            0)
                ;;
            *)
                echo "Failed"
                debugPause
                local spaceAvailable=$(getServerDiskSpaceAvailable)
                handleError "Failed to create image capture path (${FUNCNAME[0]})\nServer Disk Space Available: $spaceAvailable\n   Args Passed: $*"
                ;;
        esac
    fi
    echo "Done"
    debugPause
    dots "Setting permission on $imagePath"
    chmod -R 775 $imagePath >/dev/null 2>&1
    checkStatus $? "done" "Failed to set permissions (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
    dots "Removing any pre-existing files"
    rm -Rf $imagePath/* >/dev/null 2>&1
    checkStatus $? "done" "Could not clean files (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
}
# Moves partitions if possible for upload (resizable images only)
#
# $1 is the partition
# $2 is the previous partition
movePartition() {
    local part="$1"
    local prevPart="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # Skip if we don't know about the previous partition, e.g. call on the very first partition
    [[ -z $prevPart ]] && return
    # Its table entry never moves: an error or a power loss before the table is
    # put back would leave Windows unable to find the volume (ADR-0028).
    isReadOnlyPart "$part" && return
    local disk=""
    getDiskFromPartition "$part"
    local tmp_file1="/tmp/move1.$$"
    local tmp_file2="/tmp/move2.$$"
    rm -f /tmp/move{1,2}.*
    saveSfdiskPartitions "$disk" "$tmp_file1"
    movePartitionInTable "$part" "$prevPart" "$tmp_file1" "$tmp_file2" || return 0
    if [[ $ismajordebug -gt 0 ]]; then
        majorDebugEcho "Partition table *before* moving $part:"
        cat $tmp_file1
        majorDebugPause
        majorDebugEcho "Partition table *after* moving $part - will be applied when you hit ENTER:"
        cat $tmp_file2
        majorDebugPause
    fi
    applySfdiskPartitions "$disk" "$tmp_file2"
}
# Computes the table in which a partition starts right behind the previous one.
# It reads and writes files only, never a disk. Returns 1 when the partition
# stays where it is.
#
# $1 is the partition
# $2 is the previous partition
# $3 is the file with the table (sfdisk -d)
# $4 is the file for the new table
# $disk is the disk of the table. processSfdisk reads its size.
movePartitionInTable() {
    local part="$1"
    local prevPart="$2"
    local tmp_file1="$3"
    local tmp_file2="$4"
    # Match the device name exactly in the first field. A substring grep for
    # /dev/sda1 also matches /dev/sda14 and /dev/sda15 (Debian/Ubuntu cloud
    # images), which turns each value below into several lines (fos#189).
    prevPartStart=$(awk -v p="$prevPart" '$1 == p' $tmp_file1 | cut -d',' -f1 | awk -F'=' '{print $2}' | tr -d ' ')
    prevPartSize=$(awk -v p="$prevPart" '$1 == p' $tmp_file1 | cut -d',' -f2 | awk -F'=' '{print $2}' | tr -d ' ')
    newStart=$(calculate "${prevPartStart}+${prevPartSize}")
    currPartStart=$(awk -v p="$part" '$1 == p' $tmp_file1 | cut -d',' -f1 | awk -F'=' '{print $2}' | tr -d ' ')
    [[ $currPartStart -gt $newStart ]] || return 1
    echo " * Moving $part forward to close gap between end of $prevPart and start of $part."
    debugPause
    processSfdisk "$tmp_file1" move "$part" "$newStart" > "$tmp_file2"
    # procsfdisk.awk refuses a move that would overlap another partition. It
    # prints an ERROR line into the table and leaves the partition where it
    # was, so a table with that line must not reach sfdisk. Keep the
    # partition in place and carry on with the capture.
    if grep -q '^ERROR' "$tmp_file2"; then
        echo " * Not moving $part: it would overlap another partition. Leaving it in place."
        return 1
    fi
    return 0
}
# True when an NTFS volume that cannot shrink may grow on a deploy. A volume below
# 4 GiB is a recovery or system partition. With 500 MB of slack nearly every one
# is "too small", also when it is not full, so it keeps its size. Uses
# ntfsVolumeBytes of ntfsShrinkTarget.
fullNtfsCanGrow() {
    [[ $ntfsVolumeBytes -ge $((4 * 1024 * 1024 * 1024)) ]]
}
# Finds the size that an NTFS volume can shrink to and tests it with a dry run.
# It writes nothing to the volume and never calls handleError: shrinkPartition
# stops the capture on a failure, and a layer falls back to the full size.
# It sets:
#   ntfsShrinkKiB     the target size
#   ntfsShrinkResult  endedsuccessfully, volumesizeisalreadyOK,
#                     biggerthanthedevicesize, outofroom or badclust
#   ntfsShrinkOutput  the text of the last ntfsresize
#   ntfsVolumeBytes   the present size of the volume, empty when not known
# Returns 1 when the volume check failed, 2 when ntfsresize named no size, 3 when
# there is no target size, and 4 when the dry run failed.
#
# $1 is the device that holds the volume
# $2 is the name for the screen (default: the device)
ntfsShrinkTarget() {
    local part="$1"
    local name="${2:-$1}"
    ntfsShrinkKiB=0
    ntfsShrinkResult=""
    ntfsVolumeBytes=""
    local checked=0
    ntfsresize -fivP $part >/tmp/tmpoutput.txt 2>&1 || checked=1
    # It is the ceiling for the retry loop below: a target at or past it is no
    # shrink at all.
    ntfsVolumeBytes=$(cat /tmp/tmpoutput.txt | tr -d \\0 | sed -n 's/^Current volume size:\s\+\([0-9]\+\) bytes.*$/\1/pi')
    [[ $checked -eq 0 ]] || return 1
    ntfsShrinkOutput=$(cat /tmp/tmpoutput.txt | tr -d \\0)
    local size=$(cat /tmp/tmpoutput.txt | tr -d \\0 | sed -n 's/.*you might resize at\s\+\([0-9]\+\).*$/\1/pi')
    [[ -z $size ]] && return 2
    local min_slack_bytes=$((500 * 1024 * 1024))

    # percent-based slack, in bytes (integer math)
    # NOTE: relies on your calculate() handling basic math; if calculate uses bc, this is fine too.
    local sizeadd_bytes
    sizeadd_bytes=$(calculate "${percent}/100*${size}")
    [[ -z $sizeadd_bytes ]] && sizeadd_bytes=0

    # ensure at least 500MB slack
    local slack_bytes="$sizeadd_bytes"
    if [[ $slack_bytes -lt $min_slack_bytes ]]; then
        slack_bytes=$min_slack_bytes
    fi

    # target size in KiB for ntfsresize
    # (bytes -> KiB), and add slack (also bytes -> KiB)
    rm /tmp/tmpoutput.txt >/dev/null 2>&1
    ntfsShrinkKiB=$(calculate "(${size}+${slack_bytes})/1024")
    [[ -z $ntfsShrinkKiB || $ntfsShrinkKiB -lt 1 ]] && return 3

    echo " * Possible resize partition size (includes >=500MB slack): ${ntfsShrinkKiB}k"
    echo " * Possible resize partition size: ${ntfsShrinkKiB}k"
    dots "Running resize test $name"
    local ntfsstatus=1
    local grown_from=0
    while true; do
        # "ki" is 1024 bytes, "k" is 1000. The partition is cut at 1024 too, so
        # the filesystem fills it.
        yes | ntfsresize -fns ${ntfsShrinkKiB}ki ${part} >/tmp/tmpoutput.txt 2>&1
        ntfsstatus="$?"
        ntfsShrinkOutput=$(cat /tmp/tmpoutput.txt | tr -d \\0)
        ntfsShrinkResult=$(cat /tmp/tmpoutput.txt | egrep -io "(ended successfully|bigger than the device size|volume size is already OK)" | tr -d '[[:space:]]' | tr -d \\0)
        [[ $ntfsstatus -eq 0 || -n $ntfsShrinkResult ]] && break
        # ntfsresize shrinks $BadClus:$Bad, the sparse file that spans
        # the whole volume, as part of every resize, and on some
        # Windows 11 volumes (fogproject issue #762) that truncate
        # fails while chkdsk finds nothing wrong. The real resize
        # would fail the same way, so treat the partition as one that
        # cannot shrink and capture it at its present size, which is
        # the "not resizable" image type applied to one partition
        # instead of the whole image.
        if grep -q "Could not adjust the bad sector list" /tmp/tmpoutput.txt; then
            ntfsShrinkResult="badclust"
            break
        fi
        # ntfsresize relocates every cluster that lies past the new end
        # into the space before it, and on a Windows 11 volume the file
        # holding those relocations can run out of runlist room before
        # the data runs out of clusters (ntfs-3g issue #142, fogproject
        # issue #789). It reports that as ENOSPC even though the target
        # has hundreds of MB free. More room means fewer relocations and
        # less fragmentation, so double the slack and ask again, up to
        # the volume's present size. Any other failure is a failure.
        grep -qi "no space left on device" /tmp/tmpoutput.txt || break
        grown_from=$ntfsShrinkKiB
        slack_bytes=$(calculate "${slack_bytes}*2")
        ntfsShrinkKiB=$(calculate "(${size}+${slack_bytes})/1024")
        if [[ -z $ntfsVolumeBytes || $(calculate "${ntfsShrinkKiB}*1024") -ge $ntfsVolumeBytes ]]; then
            # No target below the current size fits, so the partition
            # keeps its size: same outcome as "bigger than the device
            # size", chosen here instead of asking ntfsresize.
            ntfsShrinkResult="outofroom"
            break
        fi
        echo
        echo " * ntfsresize ran out of room relocating data at ${grown_from}k, retrying at ${ntfsShrinkKiB}k"
        debugPause
    done
    echo "Done"
    debugPause
    rm /tmp/tmpoutput.txt >/dev/null 2>&1
    [[ $ntfsstatus -eq 0 || -n $ntfsShrinkResult ]] || return 4
}
# Shrinks partitions for upload (resizable images only)
#
# $1 is the partition
# $2 is the fstypes file location
# $3 is the fixed partition numbers empty ok
shrinkPartition() {
    local part="$1"
    local fstypefile="$2"
    local fixed="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $fstypefile ]] && handleError "No type file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    local part_number=0
    getDiskFromPartition "$part"
    getPartitionNumber "$part"
    local is_fixed=$(echo $fixed | awk "/(^$part_number:|:$part_number:|:$part_number$|^$part_number$)/{print 1}")
    # A ChromeOS kernel/root partition is never shrunk, listed as fixed or not (fos#288)
    if isChromeOSPart "$part"; then
        echo " * Not shrinking ($part) as it is a ChromeOS kernel/root partition (captured raw)"
        debugPause
        return
    fi
    if [[ $is_fixed -eq 1 ]]; then
        echo " * Not shrinking ($part) as it is detected as fixed size"
        debugPause
        return
    fi
    local fstype=""
    fsTypeSetting "$part"
    echo "$part $fstype" >> $fstypefile
    if isLayeredPart "$part"; then
        echo " * Not shrinking ($part) again: it is stored already"
        debugPause
        return
    fi
    if isReadOnlyPart "$part"; then
        echo " * Not shrinking ($part) FOS only reads it"
        debugPause
        return
    fi
    local size=0
    local tmpoutput=""
    local sizentfsresize=0
    local sizeextresize=0
    local tmp_success=""
    local test_string=""
    local do_resizefs=0
    local do_resizepart=0
    local extminsize=0
    local block_size=0
    local sizeextresize=0
    local adjustedfdsize=0
    local part_block_size=0
    case $fstype in
        ntfs)
            local ntfsstatus=0
            ntfsShrinkTarget "$part"
            case $? in
                1)
                    # A volume with no free cluster passes the check, and then
                    # ntfsresize exits 1. It is healthy, so it can still grow.
                    if grep -q 'Volume is full' /tmp/tmpoutput.txt && fullNtfsCanGrow; then
                        echo " * Not resizing filesystem $part (no free space; a deploy can still expand it)"
                        debugPause
                        return
                    fi
                    echo " * Not shrinking ($part) trying fixed size"
                    debugPause
                    echo "$(cat "$imagePath/d1.fixed_size_partitions" | tr -d \\0):${part_number}" > "$imagePath/d1.fixed_size_partitions"
                    return
                    #handleError " * (${FUNCNAME[0]})\n    Args Passed: $*\n\nFatal Error, unable to find size data out on $part. Cmd: ntfsresize -f -i -v -P $part"
                    ;;
                2)
                    handleError " * (${FUNCNAME[0]})\n   Args Passed: $*\n\nFatal Error, Unable to determine possible ntfs size\n * To better help you debug we will run the ntfs resize\n\t but this time with full output, please wait!\n\t $ntfsShrinkOutput"
                    ;;
                3)
                    handleError " * (${FUNCNAME[0]})\n   Args Passed: $*\n\nFatal Error, Unable to determine NTFS target size with 500MB minimum slack"
                    ;;
                4)
                    ntfsstatus=1
                    ;;
            esac
            sizentfsresize="$ntfsShrinkKiB"
            tmpoutput="$ntfsShrinkOutput"
            test_string="$ntfsShrinkResult"
            case $test_string in
                endedsuccessfully)
                    echo " * Resize test was successful"
                    do_resizefs=1
                    do_resizepart=1
                    ntfsstatus=0
                    ;;
                badclust)
                    echo " * Not resizing filesystem $part (ntfsresize cannot adjust its bad sector list; capturing at present size)"
                    echo "$(cat ${imagePath}/d1.fixed_size_partitions | tr -d \\0):${part_number}" > "$imagePath/d1.fixed_size_partitions"
                    ntfsstatus=0
                    ;;
                biggerthanthedevicesize|outofroom)
                    # Too full to get smaller. That says nothing about getting
                    # larger, so it is not a fixed size partition: a deploy to a
                    # larger disk expands it (fogproject#4451).
                    if fullNtfsCanGrow; then
                        echo " * Not resizing filesystem $part (part too small to shrink; a deploy can still expand it)"
                    else
                        echo " * Not resizing filesystem $part (part too small)"
                        echo "$(cat ${imagePath}/d1.fixed_size_partitions | tr -d \\0):${part_number}" > "$imagePath/d1.fixed_size_partitions"
                    fi
                    ntfsstatus=0
                    ;;
                volumesizeisalreadyOK)
                    echo " * Not resizing filesystem $part (already OK)"
                    do_resizepart=1
                    ntfsstatus=0
                    ;;
            esac
            [[ ! $ntfsstatus -eq 0 ]] && handleError "Resize test failed!\n    Info: $tmpoutput\n    (${FUNCNAME[0]})\n    Args Passed: $*"
            # For growSourceBackOnError. Also when the volume is small already: an
            # earlier capture that stopped can have left it so.
            [[ $do_resizepart -eq 1 ]] && noteShrunkPart "$part:$fstype"
            if [[ $do_resizefs -eq 1 ]]; then
                debugPause
                dots "Resizing filesystem"
                yes | ntfsresize -fs ${sizentfsresize}ki ${part} >/tmp/output.txt 2>&1
                checkStatus $? "done" "Could not resize disk (${FUNCNAME[0]})\n   Info: $(cat /tmp/output.txt)\n   Args Passed: $*"
            fi
            if [[ $do_resizepart -eq 1 ]]; then
                debugPause
                dots "Resizing partition $part"
                getPartBlockSize "$part" "part_block_size"
                case $osClass in
                    xp|vista|winother)
                        resizePartition "$part" "$(calculate "$sizentfsresize*1024")" "$imagePath"
                        # As in fog.upload
                        [[ $osClass == vista ]] && ! isReadOnlyDisk "$disk" && correctVistaMBR "$disk"
                        ;;
                    win7|winmodern)
                        [[ $part_number -eq $win7partcnt ]] && part_start=$(blkid -po udev $part 2>/dev/null | awk -F= '/PART_ENTRY_OFFSET=/{printf("%.0f\n",$2*'$part_block_size'/1000)}') || part_start=1048576
                        if [[ -z $part_start || $part_start -lt 1 ]]; then
                            echo "Failed"
                            debugPause
                            handleError "Unable to determine disk start location (${FUNCNAME[0]})\n   Args Passed: $*"
                        fi
                        adjustedfdsize=$(calculate "${sizentfsresize}*1024")
                        resizePartition "$part" "$adjustedfdsize" "$imagePath"
                        ;;
                esac
                echo "Done"
            fi
            resetFlag "$part"
            ;;
        extfs)
            dots "Checking $fstype volume ($part)"
            checkExtfs "$part"
            checkStatus $? "done" "e2fsck failed to check $part (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
            debugPause
            extminsize=$(resize2fs -P $part 2>/dev/null | awk -F': ' '{print $2}')
            block_size=$(dumpe2fs -h $part 2>/dev/null | awk '/^Block[ ]size:/{print $3}')
            size=$(calculate "${extminsize}*${block_size}")
            local sizeadd=$(calculate "${percent}/100*${size}")
            sizeextresize=$(calculate "${size}+${sizeadd}")
            [[ -z $sizeextresize || $sizeextresize -lt 1 ]] && handleError "Error calculating the new size of extfs ($part) (${FUNCNAME[0]})\n   Args Passed: $*"
            noteShrunkPart "$part:$fstype"
            dots "Shrinking $fstype volume ($part)"
            resize2fs $part -M >/tmp/resize2fs.txt 2>&1
            checkStatus $? "done" "Could not shrink $fstype volume ($part) (${FUNCNAME[0]})\n   Info: $(cat /tmp/resize2fs.txt)\n   Args Passed: $*"
            debugPause
            dots "Shrinking $part partition"
            resizePartition "$part" "$sizeextresize" "$imagePath"
            echo "Done"
            debugPause
            dots "Checking $fstype volume ($part)"
            checkExtfs "$part"
            checkStatus $? "done" "Could not check expanded volume ($part) (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
            ;;
        btrfs)
            # Based on info from @mstabrin on forums.fogproject.org
            # https://forums.fogproject.org/topic/15159/btrfs-postdownloadscript/3
            dots "Shrinking $part partition"
            if [[ ! -d /tmp/btrfs ]]; then
                mkdir /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
                if [[ $? -gt 0 ]]; then
                    echo "Failed"
                    debugPause
                    handleError "Could not create /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*"
                fi
            fi
            mount -t btrfs $part /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not mount $part to /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*"
            fi
            local free_size_original=$(btrfs filesystem usage -b /tmp/btrfs | grep unallocated | grep -Eo '[0-9]+')
            local fsize_pct=$(calculate_float "${percent}/100")
            local mult_val=$(calculate_float "1-${fsize_pct}")
            local free_size=$(calculate "${mult_val}*${free_size_original}")
            noteShrunkPart "$part:$fstype"
            while ! btrfs filesystem resize -${free_size} /tmp/btrfs >>/tmp/btrfslog.txt 2>&1; do
                [[ $(echo "${mult_val} <= 0" | bc -l) -gt 0 ]] && break || mult_val=$(calculate_float "${mult_val} - 0.05")
                free_size=$(calculate "${mult_val}*${free_size_original}")
            done
            umount /tmp/btrfs >>/tmp/btrfslog.txt 2>&1
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not unmount $part from /tmp/btrfs (${FUNCNAME[0]}\n   Info: $(cat /tmp/btrfslog.txt)\n   Args Passed: $*)"
            fi
            echo "Done"
            ;;
        f2fs)
            echo " * Cannot shrink F2FS partitions"
            ;;
        xfs)
            echo " * Cannot shrink XFS partitions"
            ;;
        lvm)
            shrinkLVMPartition "$part"
            ;;
        *)
            echo " * Not shrinking ($part $fstype)"
            ;;
    esac
    debugPause
}
# Resets the dirty bits on a partition
#
# $1 is the part
resetFlag() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    isReadOnlyPart "$part" && return
    local fstype=""
    fsTypeSetting "$part"
    case $fstype in
        ntfs)
            dots "Clearing ntfs flag"
            ntfsfix -b -d $part >/dev/null 2>&1
            case $? in
                0)
                    echo "Done"
                    ;;
                *)
                    echo "Failed"
                    ;;
            esac
            ;;
    esac
}
# Counts the partitions containing the fs type as passed
#
# $1 is the disk
# $2 is the part type to look for
# $3 is the variable to store the count into. This is
#    a variable variable
countPartTypes() {
    local disk="$1"
    local parttype="$2"
    local varVar="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $parttype ]] && handleError "No partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $varVar ]] && handleError "No variable to set passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local count=0
    local fstype=""
    local parts=""
    local part=""
    getPartitions "$disk"
    for part in $parts; do
        fsTypeSetting "$part"
        case $fstype in
            $parttype)
                let count+=1
                ;;
        esac
    done
    printf -v "$varVar" "$count"
}
# Writes the image to the disk
#
# $1 = Source File
# $2 = Target
# $3 = mc task or not (not required)
# Answers whether this server prefixes each multicast stream with an
#    identity header, caching the probe in $mcstreamidcap. A server that
#    does not must not have 128 bytes stripped off its payload, so the
#    question has to be settled before the first receiver's bytes are read.
#
#    The CALL is checked before its answer is interpreted: reading the body
#    straight out of $( ) would turn an unreachable server into "no header",
#    which is a claim about the server's VERSION drawn from a dead network.
#    Same shape as fogproject GH-1266, same handling as the mclvm probe.
mcStreamIdSupported() {
    [[ -n ${mcstreamidcap:-} ]] && return 0
    local servercaps=""
    if ! callServer "${web}service/getversion.php?caps=1"; then
        handleError "Cannot confirm how the FOG server frames multicast streams: ${serverReason} (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
    fi
    servercaps="$serverBody"
    if [[ $servercaps == *mcstreamid* ]]; then
        mcstreamidcap="yes"
    else
        mcstreamidcap="no"
    fi
    return 0
}
# Prints the seconds a multicast receiver may wait for a sender, or nothing.
#
#    Without --start-timeout udp-receiver waits forever. A host that boots
#    after its sender started, or after the sender gave up, then sits at
#    "waiting" until someone notices (fos#48). The server sends
#    mcastMaxWait=<minutes> on the kernel command line, which S40network
#    exports. Its sender waits mcastMaxWait*60 s for the first partition
#    stream and max(600, mcastMaxWait*60) s for each later one, so the
#    receiver must outwait both: the larger of the two plus 120 s of slack.
#    udp-receiver applies the timeout only before the first data packet, so
#    it never cuts a running transfer short.
#
#    An older server sends no mcastMaxWait. Nothing is printed for that, or
#    for a value that is not a positive integer, and the receiver keeps its
#    old behavior of waiting without a limit.
mcStartTimeout() {
    [[ ${mcastMaxWait:-} =~ ^[0-9]+$ ]] || return 0
    local mins=$((10#$mcastMaxWait))
    [[ $mins -gt 0 ]] || return 0
    local secs=$((mins * 60))
    [[ $secs -lt 600 ]] && secs=600
    echo $((secs + 120))
}
# Ends the task because no multicast data came. The caller's name goes into the
#    message.
#
# $1 = the receiver's start timeout in seconds, or empty
# $2 = the caller's arguments, for the message
mcNoSender() {
    handleError "No multicast sender answered on port $port${1:+ within $1 seconds}. The session may have started without this host or been canceled (${FUNCNAME[1]})${mcUntouched:-}\n   Args Passed: ${2:-}"
}
# Reads the identity header off the front of a multicast stream and refuses
#    the stream if it is not the image file this partition asked for.
#
#    udpcast carries no metadata, so a stream is bound to a partition by
#    nothing but its position in the sequence. A client that reboots
#    mid-session, or whose receiver opens after a sender has already given up
#    waiting for it, lands one stream out of step and every partition after
#    that is restored from the wrong image. partclone objects only when the
#    target partition is smaller than the source; when it is larger the wrong
#    filesystem is written and the deploy reports success. fogproject #1742.
#
#    Reads on fd 9, which the caller has open on the receiver, and reads a
#    byte at a time: a pipe may return a short read, and over-reading would
#    eat payload.
#
# $1 = the image file this partition expects (may be a glob)
# $2 = the receiver's start timeout in seconds, if it was given one (optional)
# $3 = "first" when mcConnectFirst asks, before the disk is written (optional).
#      The header then stays in $mcFirstHdr, so writeImage can check it again
#      against the file it really restores. An error then also carries
#      $mcUntouched, which mcConnectFirst sets for the functions it calls.
checkStreamIdentity() {
    local wanted="$1"
    [[ -z $wanted ]] && handleError "No expected image file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # The server names a concatenated stream by the stem its chunks share,
    #    which is what the client's own glob collapses to: d1p4.img* and
    #    sys.img.* both become the stem. A plain filename is used verbatim,
    #    so rec.img.000 and rec.img.001 stay distinguishable -- under the
    #    legacy layouts those are whole partitions, not chunks.
    wanted="$(basename "$wanted")"
    wanted="${wanted%\*}"
    wanted="${wanted%.}"
    # The width belongs to the record VERSION, not to the reader. A FOGMC1
    #    record is 128 bytes on both sides, and nothing on the wire tells
    #    this client otherwise -- so a server that changes the width must
    #    change the magic with it. An old client then fails the tag test
    #    below and names the version it cannot read, instead of mis-framing
    #    the stream. fogproject holds the same pair as
    #    MulticastTask::STREAM_HEADER_FORMAT and ::STREAM_HEADER_BYTES.
    local mcHeaderMagic="FOGMC1"
    local mcHeaderBytes=128
    # mcConnectFirst has already taken the first stream's header off fd 9.
    local hdr="${mcFirstHdr:-}"
    [[ -z $hdr ]] && hdr=$(dd bs=1 count=$mcHeaderBytes status=none <&9)
    # An empty read means the receiver ended without a single byte: it gave
    #    up waiting (--start-timeout), or no sender answered. Reporting that
    #    as a stream mismatch against '' would point at the wrong problem.
    [[ -z $hdr ]] && mcNoSender "${2:-}" "$*"
    local tag="${hdr%% *}"
    if [[ $tag != "$mcHeaderMagic" ]]; then
        # A stream that carries a record version this client does not read
        #    is a version skew, and saying which version turns "the deploy
        #    failed" into "update FOS". Only a well formed magic is echoed;
        #    an unheadered stream starts with image bytes.
        if [[ $tag =~ ^FOGMC[0-9]+$ ]]; then
            handleError "Multicast stream for $wanted carries $tag records and this client reads $mcHeaderMagic; update FOS to match the FOG server (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
        fi
        handleError "Multicast stream for $wanted did not start with a stream header; the server and this client disagree about the stream format (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
    fi
    local got="${hdr#"$mcHeaderMagic" }"
    got="${got%%[[:space:]]*}"
    # Quoted: an unquoted right side of [[ != ]] is a PATTERN, so a $wanted
    #    still carrying its glob would match the stem it was supposed to be
    #    compared against, and the star-strip above would be doing the work
    #    by accident. Names with [ or ? would be worse.
    if [[ $got != "$wanted" ]]; then
        # Nothing is written yet, so the usual cause is a computer that came late.
        if [[ ${3:-} == first ]]; then
            handleError "This computer joined the multicast session too late: the server is already sending $got, and this deploy starts with $wanted. Start a new deploy for this computer (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
        fi
        handleError "Multicast stream mismatch: expected $wanted but the server is sending $got. The receiver is out of step with the sender, which would restore this image onto the wrong partition (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
    fi
    [[ ${3:-} == first ]] && mcFirstHdr="$hdr"
    echo " * Multicast stream $got"
}
# Sets $rdvaddress and $mcsto, the two values every multicast receiver needs.
#    The caller declares both local.
mcReceiverSettings() {
    rdvaddress="$storageip"
    [[ -n $mcastrdv ]] && rdvaddress="$mcastrdv"
    # udpcast needs a bare address: strip the brackets of an IPv6 [addr].
    [[ $rdvaddress == \[*\] ]] && rdvaddress="${rdvaddress:1:-1}"
    # Empty unless the server sent mcastMaxWait; see mcStartTimeout.
    mcsto="$(mcStartTimeout)"
}
# Starts a multicast receiver and opens its output on fd 9.
#
# $1 = the rendezvous address
# $2 = the receiver's start timeout in seconds (optional)
mcOpenStream() {
    rm -f /tmp/mcraw
    mkfifo /tmp/mcraw
    udp-receiver --nokbd --portbase $port --ttl 32 --mcast-rdv-address $1 ${2:+--start-timeout $2} 2>/dev/null >/tmp/mcraw &
    exec 9</tmp/mcraw
}
# Succeeds when the image's saved partition table lists the partition of disk 1
#    as extended (type 5 or f). restorePartition never restores such a
#    partition, even when an old image holds a file for it (fos#150). The disk
#    has no table yet, so the type comes from the saved one.
#
# $1 = the image path
# $2 = the partition number
mcSavedPartIsExtended() {
    local sfdiskoriginalpartitionfilename=""
    local sfdisklegacyoriginalpartitionfilename=""
    sfdiskPartitionFileName "$1" 1
    sfdiskLegacyOriginalPartitionFileName "$1" 1
    local table="$sfdiskoriginalpartitionfilename"
    [[ ! -r $table ]] && table="$sfdisklegacyoriginalpartitionfilename"
    [[ ! -r $table ]] && return 1
    grep -qiE "^[^ ]*[^0-9 ]$2 *:.*(type|Id)= *(5|f) *(,|\$)" "$table"
}
# Finds the image file this computer restores first, and sets $mcfirstfile to
#    it (it may be a glob, as writeImage takes it).
#
#    The disk is not written yet, so its partitions say nothing. The answer
#    comes from the image folder. It follows getValidRestorePartitions,
#    restorePartition and restoreLVMPartition: disk 1 first, then the lowest
#    partition number that has a file, then the order of the LVM sidecar. The
#    server sends in the same order (MulticastTask::getCMD()). A change to the
#    restore order in those functions must be made here too.
#
#    Returns 1 when this deploy restores no stream at all. The caller then
#    leaves everything to the restore, as before.
#
# $1 = the image path
mcFindFirstFile() {
    local imagePath="$1"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local split=''
    local numbers=""
    local number=""
    local file=""
    local lvmfilename=""
    local lvmformat=""
    local field=0
    local lvimage=""
    local nostream=0
    local -a files=()
    mcfirstfile=""
    if [[ $imgFormat -eq 6 || $imgFormat -eq 4 || $imgFormat -eq 2 ]]; then
        split='*'
    fi
    case $imgType in
        dd)
            # restorePartition skips a raw image when one partition is chosen.
            [[ -n $imgPartitionType && $imgPartitionType != all ]] && return 1
            files=("$imagePath/${img}*")
            ;;
        n|mps|mpa)
            [[ -z $imgPartitionType ]] && return 1
            if [[ $osClass == @(xp|vista) && $imgType == n && $nombr -ne 1 && -f $imagePath/$img ]]; then
                # preparePartitions makes this file the image path.
                files=("$imagePath/$img")
            elif [[ $osClass == @(xp|vista) && -f $imagePath ]]; then
                files=("$imagePath")
            elif [[ $osClass == @(win7|winmodern) && -f $imagePath/sys.img.000 ]]; then
                # The legacy layout: rec.img.000 and rec.img.001 are one
                # partition each, and sys.img.* is the last one.
                [[ -r $imagePath/rec.img.000 || -r $imagePath/rec.img.001 ]] && files+=("$imagePath/rec.img.000")
                [[ -r $imagePath/rec.img.001 ]] && files+=("$imagePath/rec.img.001")
                files+=("$imagePath/sys.img.*")
                [[ $imgPartitionType != all ]] && files=("${files[$((10#$imgPartitionType - 1))]}")
            else
                numbers="$imgPartitionType"
                [[ $numbers == all ]] && numbers=$(ls "$imagePath" 2>/dev/null | sed -nE 's/^d1p([0-9]+)\.(img|lvm).*$/\1/p' | sort -nu)
                for number in $numbers; do
                    if mcSavedPartIsExtended "$imagePath" "$number"; then
                        nostream=1
                        continue
                    fi
                    lvmFileName "$imagePath" 1 "$number"
                    if [[ ! -r $lvmfilename ]]; then
                        files+=("$imagePath/d1p${number}.img${split}")
                        continue
                    fi
                    lvmformat=$(head -n 1 "$lvmfilename")
                    case $lvmformat in
                        "LVMFORMAT 1")
                            field=6
                            ;;
                        "LVMFORMAT 2")
                            field=7
                            ;;
                        *)
                            # Only an error when nothing comes before it: the
                            # restore of this partition reports it otherwise.
                            for file in "${files[@]}"; do
                                ls $file >/dev/null 2>&1 && break 2
                            done
                            handleError "Image was captured with a newer LVM format ($lvmformat), update FOS (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
                            ;;
                    esac
                    # The same volumes restoreLVMPartition skips: swap, and
                    # a volume with no image file.
                    lvimage=$(awk -v f=$field '$1 == "LV" && $(f - 1) != "swap" && $f != "" && $f != "-" { print $f; exit }' "$lvmfilename")
                    if [[ -z $lvimage ]]; then
                        nostream=1
                        continue
                    fi
                    files+=("$imagePath/${lvimage}${split}")
                done
            fi
            ;;
        *)
            return 1
            ;;
    esac
    for file in "${files[@]}"; do
        # Unquoted: the name may be a glob. It is empty for a partition number
        # the legacy layout does not have.
        if [[ -n $file ]] && ls $file >/dev/null 2>&1; then
            mcfirstfile="$file"
            return 0
        fi
    done
    [[ $nostream -eq 1 ]] && return 1
    handleError "No image file(s) found that would match the partition(s) to be restored (${FUNCNAME[0]})${mcUntouched:-}\n   Args Passed: $*"
}
# Joins the multicast session before the disk is written (fogproject#3538).
#
#    The receiver used to start in writeImage, after the new partition table was
#    on the disk. A computer that missed the start of the session had lost its
#    disk by then. So the first stream is opened here, and this returns only
#    when its first data is here. No data, or the stream of another file, ends
#    the task with the disk untouched.
#
#    The stream stays open on fd 9 while the partitions are written, and
#    writeImage takes it from there. The sender waits for a computer that takes
#    no data, but not without end: measured with udpcast v20250223-fog.1, a wait
#    of 150 seconds is safe and the sender drops the computer before 260
#    seconds. Every other computer of the session waits too. So add nothing
#    slow, and no prompt, between this call and the first writeImage. One slow
#    step is there: the NVMe reformat (nvmeReformatToSectorSize) gives a person
#    60 seconds to stop it. It counts down once for all disks while the stream
#    is open.
#
#    Every child process started from here to writeImage inherits fd 9. None of
#    them stays alive or reads it: fog.statusreporter and udevd start earlier.
#
# $1 = the image path
mcConnectFirst() {
    local rdvaddress=""
    local mcsto=""
    local mcfirstfile=""
    # Every error up to the end of this function carries this sentence.
    local mcUntouched="\n   This deploy wrote nothing to the disk."
    mcFirstOpen=""
    mcFirstHdr=""
    nvmeWarned=""
    mcFindFirstFile "$1" || return 0
    mcReceiverSettings
    mcStreamIdSupported
    echo " * Waiting for the multicast session to start"
    # The wait that putDataBack does before a later connect. It gives the server
    # time to start the sender, and it must come before the receiver starts: the
    # receiver asks to join once, and a receiver that asks before the sender
    # runs never joins (measured with real udpcast).
    usleep 10000000
    mcOpenStream "$rdvaddress" "$mcsto"
    : > /tmp/mcfirst
    if [[ $mcstreamidcap == yes ]]; then
        checkStreamIdentity "$mcfirstfile" "$mcsto" first
    else
        # An older server sends no header. The first byte proves that the
        # session runs. It is kept in a file, because a shell variable cannot
        # hold a NUL byte, and writeImage puts it back in front.
        dd bs=1 count=1 status=none <&9 > /tmp/mcfirst
        [[ ! -s /tmp/mcfirst ]] && mcNoSender "$mcsto" "$*"
    fi
    mcFirstOpen="yes"
}
# ---- Image data over HTTPS (fos#126, fogproject ADR 0046 step 1) ----------------
#
# When the hostinfo reply carries a content URL, a pin, a token and a manifest
# digest, fog.download streams each partition image from the storage node over
# HTTPS and checks it against the manifest. Any value empty means NFS, as before.
#
# The four values never reach the shell environment. writeHostInfoOverride()
# puts them in /tmp/fogcontent.vars, which no script sources. readContentVars()
# parses that file as text into ctUrl, ctPin, ctToken and ctManifest, which are
# never exported. FOS never reads the fogcontent* names from the environment.
#
# The boundary: the kernel line already runs commands in FOS through the eval
# loop at the top of this file, so whoever can write the kernel line (an admin
# who edits a host, a task type or FOG_KERNEL_ARGS) already controls the boot.
# This is the same trust the installDebugSshKeys() comment states for web=. The
# text parse makes sure no value from the kernel line, stale or mistyped,
# reaches the download. It is not a defense against that admin.

# True when the builtin guard after the kernel line (top of this file)
# holds in this shell: POSIX mode can be entered, no function named for a
# builtin is left (a readonly one cannot be removed), no builtin is turned off,
# and no alias is defined. It repeats the POSIX entry and unset -f in a
# subshell, and checks that enable -n and alias print nothing. So it changes
# nothing here. False keeps HTTPS off.
contentShellSafe() {
    (
        POSIXLY_CORRECT=1
        [[ -o posix ]] || exit 1
        fogBuiltinNames unset -f || exit 1
        d=$(enable -n) && [[ -z $d ]] || exit 1
        d=$(alias) && [[ -z $d ]]
    ) 2>/dev/null
}
# True when a ct* name is a plain global or unset: `declare -p` shows
# `declare --`. A kernel argument can give a name any other attribute (readonly,
# nameref, integer, exported, ...). A nameref would send an assignment to
# another variable, so such a name is never assigned, exported or unset by name.
# With "allowx" an exported name is accepted too: readContentVars() clears that
# attribute with export -n.
#
# $1 is the name
# $2 is "allowx" (optional)
contentNamePlain() {
    local d="" flags=""
    d=$(declare -p "$1" 2>/dev/null) || return 0
    # Parameter expansion, not a regex: a kernel argument can make BASH_REMATCH
    # readonly, and then every capture reads the same text.
    [[ $d == "declare -"* ]] || return 1
    d="${d#declare }"
    flags="${d%% *}"
    [[ $flags == -- ]] && return 0
    [[ $2 == allowx && $flags == -x ]] && return 0
    return 1
}
# Clear only plain variables, including exported ones. Never assign to a
# nameref or to a variable with another attribute such as readonly.
contentClearValues() {
    local n=""
    for n in "$@"; do
        contentNamePlain "$n" allowx || continue
        declare -g "$n=" 2>/dev/null
        export -n "$n" 2>/dev/null
    done
}
clearContentVars() {
    contentClearValues ctUrl ctPin ctToken ctManifest
}
# The builtin guard must hold, and each name must be plain before any of the
# values are read. In particular, do not dereference a nameref.
contentValuesOn() {
    local n=""
    contentShellSafe || return 1
    for n in "$@"; do
        contentNamePlain "$n" || return 1
    done
    for n in "$@"; do
        [[ -n ${!n} ]] || return 1
    done
}
contentOn() {
    contentValuesOn ctUrl ctPin ctToken ctManifest
}
# Read the deploy offer as text. Missing or invalid values leave HTTPS off
# and allow the caller to use NFS.
readContentVars() {
    readContentValues deploy /tmp/fogcontent.vars fogcontent ctUrl ctPin ctToken ctManifest
}
# Shared reader. The wrappers supply the reply prefix and destination names.
# Only a capture must stop if the server may already hold an upload token.
readContentValues() {
    local LC_ALL=C
    local mode="$1" file="$2" prefix="$3"
    shift 3
    local reLine="^export (${prefix}[a-z]+)='([^']*)'\$"
    local reUrl='^https://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]+)?/([A-Za-z0-9._~-]+/)*service/content\.php$'
    local rePin='^[A-Za-z0-9+/]{43}=$'
    local reHex='^[0-9a-f]{64}$'
    local name="" n="" q="'"
    # +x: see contentRefetch().
    local +x line="" val="" token=""
    local url="" pin="" digest=""
    local nurl=0 npin=0 ntoken=0 ndigest=0 nempty=0 bad=0 present=0
    local expectedDigest=$(($# - 3))
    local shellError="The shell cannot hold the server's HTTPS upload values, and the server may hold an upload token. The capture stops."
    if [[ $mode == upload && $boottype != usb ]]; then
        if [[ -e /tmp/fogcontentup.asked ]]; then
            contentClearValues "$@"
            handleError "Could not read the capture upload settings from the server. The server may hold an upload token for this task, so the capture does not fall back to NFS. Start the task again."
        fi
        [[ -e $file ]] && present=1
    fi
    if ! contentShellSafe; then
        [[ $mode == upload && $present -eq 1 ]] && handleError "$shellError"
        return 1
    fi
    for n in "$@"; do
        if ! contentNamePlain "$n" allowx; then
            contentClearValues "$@"
            [[ $mode == upload && $present -eq 1 ]] && handleError "$shellError"
            return 1
        fi
    done
    if [[ $mode == deploy && $boottype != usb && -f $file ]]; then
        present=1
    fi
    if [[ $present -eq 1 && ! -L $file ]]; then
        while IFS= read -r line || [[ -n $line ]]; do
            if [[ ! $line =~ $reLine ]]; then
                bad=1
                continue
            fi
            # Use parameter expansion for the captures: a kernel argument
            # can make BASH_REMATCH readonly.
            name="${line#export }"
            name="${name%%=*}"
            val="${line#*=$q}"
            val="${val%$q}"
            [[ -z $val ]] && nempty=$((nempty + 1))
            case $name in
                "${prefix}url")
                    nurl=$((nurl + 1))
                    # The server never builds a . or .. component.
                    [[ -z $val || ( $val =~ $reUrl && $val != */./* && $val != */../* ) ]] && url="$val" || bad=1
                    ;;
                "${prefix}pin")
                    npin=$((npin + 1))
                    [[ -z $val || $val =~ $rePin ]] && pin="$val" || bad=1
                    ;;
                "${prefix}token")
                    ntoken=$((ntoken + 1))
                    [[ -z $val || $val =~ $reHex ]] && token="$val" || bad=1
                    ;;
                fogcontentmanifest)
                    ndigest=$((ndigest + 1))
                    [[ -z $val || $val =~ $reHex ]] && digest="$val" || bad=1
                    ;;
                *)
                    bad=1
                    ;;
            esac
        done < "$file"
    fi
    if [[ $bad -ne 0 || $nurl -ne 1 || $npin -ne 1 || $ntoken -ne 1 || $ndigest -ne $expectedDigest ]]; then
        bad=1
    fi
    if [[ $mode == upload && $present -eq 1 &&
        ( $bad -ne 0 || ( $nempty -ne 0 && $nempty -ne 3 ) ) ]]; then
        contentClearValues "$@"
        handleError "The server's HTTPS upload values are not usable, and the server may hold an upload token. The capture stops."
    fi
    if [[ $bad -ne 0 || $nempty -ne 0 ]]; then
        url="" pin="" token="" digest=""
    fi
    # A failed assignment must not leave the other values set.
    if ! {
        if [[ $mode == upload ]]; then
            declare -g cuUrl="$url" &&
                declare -g cuPin="$pin" &&
                declare -g cuToken="$token"
        else
            declare -g ctUrl="$url" &&
                declare -g ctPin="$pin" &&
                declare -g ctToken="$token" &&
                declare -g ctManifest="$digest"
        fi
    } 2>/dev/null; then
        contentClearValues "$@"
        return 1
    fi
    # A bare declare +x would make a local and leave the global exported.
    # curl, partclone and every child process must never inherit these.
    export -n "$@" 2>/dev/null
    contentValuesOn "$@"
}
# Removes everything HTTPS content left in /tmp, empties and unsets the ct*
# variables, and puts imagePath back to its NFS form. Runs before the
# post-download scripts and in handleError. A kernel argument that defines a
# function named unset cannot keep the token alive: the builtin guard at the top
# of this file removed it.
contentCleanup() {
    rm -rf /tmp/fogcontent.vars /tmp/fogcontent.hdr /tmp/fogcontent.manifest /tmp/fogcontent.img
    rm -f /tmp/fogcontent.sum.*
    # The capture upload (fogproject#3028): its values file, its staging folder
    # and the header file that holds its token. The server can still hold the
    # token, and then it takes the capture only from the HTTPS staging folder.
    # The marker makes a later fog.upload of this boot ask again
    # (contentUpAskAgain()), because without the values it would use NFS. It is
    # written first, so an interrupt between the two lines cannot lose it. It
    # holds no secret. A boot without taskinfo=1 (an older server) never asked, so
    # there is no token and no marker.
    [[ $taskinfo == 1 ]] && contentUpWanted && : > /tmp/fogcontentup.ended
    rm -rf /tmp/fogcontentup.vars /tmp/fogcontentup.asked "$contentUpDir"
    contentUnsetVars
    contentUnsetUpVars
    if [[ $imagePath == /tmp/fogcontent.img || $imagePath == /tmp/fogcontent.img/* ]]; then
        imagePath="/images/$img"
    fi
    return 0
}
# Empties and unsets the four ct* variables. contentCleanup() runs it.
contentUnsetVars() {
    contentClearValues ctUrl ctPin ctToken ctManifest
    # -n: if a kernel argument made a name a nameref, unset the nameref and not
    # the variable it points at. Per name, probed in a subshell, as in
    # clearCmdlineContentNames(): a readonly name makes unset fail, and under
    # set -e or in POSIX mode that ends the shell. A readonly nameref keeps its
    # name, so -v is skipped while the name is still a nameref.
    # The unset lines are unrolled: a kernel-line "readonly n" breaks the for n
    # loop in contentClearValues(), so the values may stay set until these run.
    ( \unset -n ctUrl ) 2>/dev/null && \unset -n ctUrl
    [[ -R ctUrl ]] || { ( \unset -v ctUrl ) 2>/dev/null && \unset -v ctUrl; }
    ( \unset -n ctPin ) 2>/dev/null && \unset -n ctPin
    [[ -R ctPin ]] || { ( \unset -v ctPin ) 2>/dev/null && \unset -v ctPin; }
    ( \unset -n ctToken ) 2>/dev/null && \unset -n ctToken
    [[ -R ctToken ]] || { ( \unset -v ctToken ) 2>/dev/null && \unset -v ctToken; }
    ( \unset -n ctManifest ) 2>/dev/null && \unset -n ctManifest
    [[ -R ctManifest ]] || { ( \unset -v ctManifest ) 2>/dev/null && \unset -v ctManifest; }
    return 0
}
# ---- Capture upload over HTTPS (fogproject#3028, ADR 0046 amended) -------------
#
# When the hostinfo reply to a contentup=1 request names an upload URL, a
# pin and a token, a capture writes to the storage node over pinned HTTPS and
# never mounts NFS. An empty offer can use NFS.
#
# The three values follow the pattern of the deploy values above, in their own
# file. hostInfoStatements() puts them in /tmp/fogcontentup.vars, which no
# script sources, and never in /tmp/hinfo.continue or /tmp/fogcontent.vars.
# readContentUpVars() parses that file as text into cuUrl, cuPin and cuToken,
# which are never exported.

# The local staging folder of a capture upload: the small files wait here, and
# the request header file (the token), the piece and the error file live here.
# fog.upload and every function below read this one value.
contentUpDir="/tmp/fogup"
export -n contentUpDir

# True when this boot may ask for an upload token: a capture, not a USB boot, an
# https:// web= and a fogpin=. loadTaskInfo() asks at boot, and
# contentUpAskAgain() asks before a later capture of the same boot. Every
# hostinfo.php call that carries contentup=1 replaces the task's token and ends
# the one in use, so no other call sends it.
contentUpWanted() {
    [[ $type == up && $boottype != usb && ${web,,} == https://* && -n $fogpin ]]
}
clearContentUpVars() {
    contentClearValues cuUrl cuPin cuToken
}
contentUpOn() {
    contentValuesOn cuUrl cuPin cuToken
}
# A missing reply, USB boot or a complete empty offer permits NFS. Malformed
# settings or evidence of an unanswered request stop capture, because the
# server might expect to move the capture from the HTTPS staging folder.
readContentUpVars() {
    readContentValues upload /tmp/fogcontentup.vars fogcontentup cuUrl cuPin cuToken
}
# Empties and unsets the three cu* variables. contentCleanup() runs it. The
# unrolled form is the one of contentUnsetVars().
contentUnsetUpVars() {
    contentClearValues cuUrl cuPin cuToken
    ( \unset -n cuUrl ) 2>/dev/null && \unset -n cuUrl
    [[ -R cuUrl ]] || { ( \unset -v cuUrl ) 2>/dev/null && \unset -v cuUrl; }
    ( \unset -n cuPin ) 2>/dev/null && \unset -n cuPin
    [[ -R cuPin ]] || { ( \unset -v cuPin ) 2>/dev/null && \unset -v cuPin; }
    ( \unset -n cuToken ) 2>/dev/null && \unset -n cuToken
    [[ -R cuToken ]] || { ( \unset -v cuToken ) 2>/dev/null && \unset -v cuToken; }
    return 0
}
# The request header file. The token never goes on a command line: curl reads
# the header from this file (-H @file), and nothing prints it.
contentUpWriteHeader() {
    rm -f "$contentUpDir/.hdr"
    (
        umask 077
        printf 'Authorization: Bearer %s\n' "$cuToken" > "$contentUpDir/.hdr"
    )
}
# One request to the storage node. Sets $contentUpCode to the HTTP code and
# returns curl's exit status. No -f, so the code is visible.
#
# $1 is the method
# $2 is the URL
# $3... are more curl arguments
contentUpSend() {
    local method="$1"
    local url="$2"
    local rc=0
    shift 2
    contentUpCode=$(fog.curl --node-pin "$cuPin" -s -X "$method" -H @"$contentUpDir/.hdr" "$@" -o /dev/null -w '%{http_code}' "$url")
    rc=$?
    return $rc
}
# Fails the task unless the last contentUpSend answered 200. There is no NFS
# fallback after this: reset already emptied the node's staging folder.
#
# $1 is the file name (or "the staging folder")
# $2 is curl's exit status
contentUpCheck() {
    [[ $2 -eq 0 && $contentUpCode == 200 ]] && return 0
    contentUpFail "Capture upload of $1 to storage node ${cuUrl#https://} failed: HTTP ${contentUpCode:-000} (curl exit $2)"
}
# Fails the upload with one message. In the background pipeline of
# uploadFormatContent() (contentUpInPipe is 1) it must not call handleError: the
# capture path calls it once when the pipeline ends. There it writes the message
# to the error file in the staging folder and ends the pipeline step with 1.
# Anywhere else it calls handleError.
#
# $1 is the message
contentUpFail() {
    if [[ $contentUpInPipe == 1 ]]; then
        # The first error stays: a later one is only a result of it.
        [[ -e $contentUpDir/.error ]] || printf '%s\n' "$1" > "$contentUpDir/.error"
        exit 1
    fi
    handleError "$1"
}
# Calls handleError with the message the pipeline wrote, when it wrote one.
# The capture paths run it first when a capture fails. Returns 1 when there is
# no message (every NFS capture).
contentUpReportError() {
    local msg=""
    [[ -s $contentUpDir/.error ]] || return 1
    msg=$(cat "$contentUpDir/.error")
    handleError "$msg"
}
# URL-encodes one value of the query string, as contentFileUrl() does.
#
# $1 is the value
contentUpEncode() {
    jq -rn --arg p "$1" '$p | @uri'
}
# Sends one stream on stdin to the node as <name>. It reads pieces of at most
# 32 MiB into the staging folder (.piece) and sends each with PUT, with a
# Content-Length and the byte count so far as offset=, and hashes the whole
# stream through tee into sha256sum. Then it sends commit (POST) with the total
# size and hash. A stream of no bytes is one PUT of zero bytes at offset 0, then
# commit. A name the node would refuse (^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$) fails
# before any request. Every failure goes through contentUpFail().
#
# Sets $contentPutEof to 1 when stdin ended, and 0 when it stopped at $2 bytes.
#
# $1 is the file name
# $2 is the most bytes to send (0 or empty: no limit)
# $3 is "skipempty" to send nothing at all for a stream of no bytes
contentPut() {
    local LC_ALL=C
    local name="$1"
    local limit="${2:-0}"
    local skip="$3"
    local piece="$contentUpDir/.piece"
    local fifo="$contentUpDir/.sumfifo"
    local sums="$contentUpDir/.sum"
    local max=33554432
    local want=0 got=0 size=0 puts=0 rc=0
    local sumfd="" sumpid="" hash="" enc=""
    local reName='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'
    contentPutEof=0
    contentUpOn || contentUpFail "The HTTPS upload is not on (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ $name =~ $reName ]] || contentUpFail "Capture upload of '$name' refused: the storage node does not accept that file name"
    enc=$(contentUpEncode "$name")
    rm -f "$fifo" "$sums"
    mkfifo "$fifo" || contentUpFail "Could not create a pipe for the hash of $name (${FUNCNAME[0]})\n   Args Passed: $*"
    sha256sum < "$fifo" > "$sums" &
    sumpid=$!
    exec {sumfd}> "$fifo"
    while :; do
        want=$max
        if [[ $limit -gt 0 ]]; then
            [[ $size -ge $limit ]] && break
            [[ $((limit - size)) -lt $want ]] && want=$((limit - size))
        fi
        head -c "$want" | tee "$piece" >&$sumfd
        got=$(wc -c < "$piece")
        [[ $got -lt $want ]] && contentPutEof=1
        # The end of the stream after at least one piece, or a skipped empty one.
        [[ $got -eq 0 && ( $size -gt 0 || $skip == skipempty ) ]] && break
        contentUpSend PUT "$cuUrl?op=put&path=$enc&offset=$size" --data-binary @"$piece"
        rc=$?
        contentUpCheck "$name" $rc
        puts=$((puts + 1))
        size=$((size + got))
        [[ $contentPutEof -eq 1 ]] && break
    done
    exec {sumfd}>&-
    wait "$sumpid"
    if [[ $puts -gt 0 ]]; then
        read -r hash _ < "$sums"
        contentUpSend POST "$cuUrl?op=commit&path=$enc&size=$size&sha256=$hash" --data ''
        rc=$?
        contentUpCheck "$name" $rc
    fi
    rm -f "$piece" "$fifo" "$sums"
    return 0
}
# Sends one capture stream on stdin as a series of files, the way split -b did
# on NFS: <name>.000, <name>.001 and so on, or just the one <name>.000 with no
# limit. With "bare" the first file is <name> itself, because savePartition()
# and savePartclone() renamed <name>.000 to <name> on NFS and the node has no
# rename. A trailing file of no bytes is never sent.
#
# $1 is the base name
# $2 is "bare" or empty
# $3 is the most bytes in one file (0 or empty: no limit)
contentPutStream() {
    local base="$1"
    local bare="$2"
    local limit="${3:-0}"
    local n=0
    local nm=""
    while :; do
        if [[ $n -eq 0 && $bare == bare ]]; then
            nm="$base"
        else
            nm=$(printf '%s.%03d' "$base" "$n")
        fi
        if [[ $n -eq 0 ]]; then
            contentPut "$nm" "$limit"
        else
            contentPut "$nm" "$limit" skipempty
        fi
        [[ $contentPutEof -eq 1 ]] && break
        n=$((n + 1))
    done
}
# Sends every small file the capture staged in the staging folder (d1.mbr,
# d1.partitions, ...), each with contentPut, and removes it. It runs outside the
# pipeline, so a failure calls handleError.
contentPutStaged() {
    local f=""
    for f in "$contentUpDir"/*; do
        [[ -f $f && ! -L $f ]] || continue
        contentPut "${f##*/}" < "$f"
        rm -f "$f"
    done
}
# One line, then NFS for the whole deploy.
#
# $1 is the reason
#
# Only the FOG server decides this, by sending the four values empty. Nothing a
# storage node answers may move a deploy to NFS: see contentFail().
contentFallback() {
    echo " * Reading the image over NFS: $1"
    contentCleanup
}
# Fails the task when HTTPS is on and the storage node cannot serve the image.
# Fail closed (fos#126): the deploy never moves to NFS because of what a storage
# node did. The admin's way back to NFS is to uncheck "Serve images over HTTPS"
# on the node. $ctNode is the host of the content URL, the only name of the node
# FOS has.
#
# $1 is the reason
contentFail() {
    handleError "* HTTPS image read from storage node ${ctNode:-unknown} failed ($1). Fix the node's web service, or uncheck \"Serve images over HTTPS\" on it to deploy over NFS."
}
# One GET to the storage node, with the bearer token read from the header file.
# Sets $contentCode to the HTTP code and returns curl's exit status. No -f, so
# the code is visible.
#
# $1 is the file to write
# $2 is the URL
# $3 is the most bytes curl may write (optional). A node cannot fill /tmp (RAM)
#    by sending more than it named.
contentGet() {
    local rc=0
    contentCode=$(fog.curl --node-pin "$ctPin" -s -H @/tmp/fogcontent.hdr ${3:+--max-filesize "$3"} -o "$1" -w '%{http_code}' "$2")
    rc=$?
    return $rc
}
# The request header file. The token never goes on a command line: curl reads
# the header from this file (-H @file), and nothing prints it.
contentWriteHeader() {
    rm -f /tmp/fogcontent.hdr
    (
        umask 077
        printf 'Authorization: Bearer %s\n' "$ctToken" > /tmp/fogcontent.hdr
    )
}
# The URL of one image file on the storage node.
#
# $1 is the path relative to the image folder
contentFileUrl() {
    local enc=""
    enc=$(jq -rn --arg p "$1" '$p | @uri')
    printf '%s?op=file&imageid=%s&path=%s' "$ctUrl" "$imgid" "$enc"
}
# Prints one field (sha256 or size) the manifest lists for a path. Prints
# nothing when the path is not in the manifest.
#
# $1 is the path relative to the image folder
# $2 is the field
contentManifestField() {
    jq -r --arg p "$1" --arg f "$2" 'first(.files[] | select(.path == $p) | .[$f] | tostring) // empty' /tmp/fogcontent.manifest 2>/dev/null
}
# True when a manifest path is a partition stream, which is not staged but
# streamed into partclone. Every other file is metadata and is staged in /tmp.
# Only a name in the image folder itself can be a stream. The ${img}* rule
# applies only to a dd image or the xp/vista single-file layout, where
# $contentWide is 1: applied to every type, it would turn d1.mbr into a
# placeholder for an image named d1.
#
# $1 is the path relative to the image folder
contentIsStream() {
    local rel="$1"
    [[ $rel == */* ]] && return 1
    case $rel in
        d*p*.img*|sys.img.*|rec.img.*)
            return 0
            ;;
    esac
    [[ $contentWide -eq 1 && -n $img && $rel == "$img"* ]] && return 0
    return 1
}
# Asks the server again for the four values, once, after a 401 on the manifest
# or a manifest that does not match its digest.
# taskinfo=1 keeps the node the boot recorded. The reply is split with
# /dev/null as the hinfo.continue side, so only /tmp/fogcontent.vars is written
# and /tmp/hinfo.continue (it carries export mode= after a registration) is not
# touched.
# The task number keeps the reply for this task when the host has two active
# tasks (fogproject#4587). When the task is gone, the reply has no values. A
# debug task asks for a deploy instead, see taskIdField().
#
# Returns 0 with new values, 1 when the re-fetch itself failed, 2 when the
# server sends the four values empty (it offers nothing, so NFS), and 3 when
# the values are set but not usable (fail closed: only four empty values mean
# NFS).
contentRefetch() {
    # +x: a kernel-line variable of this name is exported, and a local keeps
    # that. This one holds the token.
    local +x firmwareContent=""
    [[ $fwContentAdmission == 1 ]] && firmwareContent="&firmwarecontent=1$(reportTokenField)"
    rm -f /tmp/fogcontent.vars /tmp/fogcontent.hdr
    clearContentVars
    if ! fetchHostInfo strict "&taskinfo=1&content=1$firmwareContent$(taskIdField down)"; then
        rm -f /tmp/hinfo.txt
        return 1
    fi
    splitHostInfoReply /tmp/hinfo.txt /dev/null
    # The reply holds hostadpass.
    rm -f /tmp/hinfo.txt
    if ! readContentVars; then
        # The four lines the server prints when it offers nothing, sorted.
        [[ $(LC_ALL=C sort /tmp/fogcontent.vars 2>/dev/null) == "$(printf "export fogcontent%s=''\n" manifest pin token url)" ]] && return 2
        return 3
    fi
    contentSetNode
    contentWriteHeader
}
# Sets $ctNode, the storage node's host and port from the content URL.
contentSetNode() {
    ctNode="${ctUrl#https://}"
    ctNode="${ctNode%%/*}"
}
# True when every .files[].path in a JSON file (an image manifest or a script
# listing) is a plain relative path: not empty, no leading /, no control
# character, and no empty, . or .. segment. Used by stageContentImage() and
# fetchFosScripts().
#
# $1 is the JSON file
contentPathsOk() {
    jq -e 'all(.files[].path; length > 0 and (startswith("/") | not) and (test("[[:cntrl:]]") | not) and (split("/") | all(.[]; . != "" and . != "." and . != "..")))' "$1" >/dev/null 2>&1
}
# Decides HTTPS or NFS for this deploy, before any disk is written, and on HTTPS
# builds /tmp/fogcontent.img as a mirror of /images/$img and points imagePath at
# it. Called once by bin/fog.download.
#
# The manifest comes from the storage node, and its sha256 must equal the digest
# the FOG server put in the hostinfo reply, so no storage node is trusted for
# integrity. A mismatch (like a 401) runs one hostinfo re-fetch and one retry; a
# mismatch that survives it is fatal. A first 401 on a staged metadata file
# shares that one re-fetch. When the new digest equals the accepted manifest's
# sha256, that file is fetched once more. When it differs, the image changed on
# the server: no disk is written yet, so the mirror is removed and the manifest
# and every file are staged again, with the re-fetch spent. Fail closed: once
# the four values are set, every failure fails the task (contentFail). Only the
# FOG server sending the values empty, and the 16 MiB metadata cap, deploy over
# NFS. Every file hash after that comes from the manifest. Metadata files are
# fetched into the mirror and hashed. Partition streams get an empty
# placeholder, so the existence checks and the globs see them, and writeImage()
# streams them.
stageContentImage() {
    local code=""
    local rc=0
    local refetched=0
    local restage=0
    local why=""
    local got=""
    local records=""
    local b64="" size="" sha="" rel="" have=""
    local mirror="/tmp/fogcontent.img"
    # The most bytes FOS stages in /tmp (RAM) for one file: the manifest, or one
    # metadata file.
    local capBytes=16777216
    local okparse='(.files | type == "array") and all(.files[]; type == "object" and (.path | type == "string") and (.size | type == "number" and . >= 0 and . == floor) and (.sha256 | type == "string" and test("^[0-9a-f]{64}$")))'
    contentWide=0
    readContentVars || { contentFallback "the server offered no usable HTTPS content"; return 0; }
    if [[ $mc == yes ]]; then
        contentFallback "multicast"
        return 0
    fi
    contentSetNode
    contentWriteHeader
    # The outer loop runs a second time only when a 401 on a staged file led to
    # a re-fetch that names a new manifest digest (restage=1).
    while :; do
        restage=0
        # The new manifest decides this again: it may no longer list $img.
        contentWide=0
        while :; do
            rm -f /tmp/fogcontent.manifest
            # The manifest is capped at 16 MiB. A node cannot fill /tmp with more.
            contentGet /tmp/fogcontent.manifest "$ctUrl?op=manifest&imageid=$imgid" "$capBytes"
            rc=$?
            code="$contentCode"
            if [[ $rc -eq 0 && $code == 200 ]]; then
                read -r got _ <<< "$(sha256sum /tmp/fogcontent.manifest)"
                [[ $got == "$ctManifest" ]] && break
                # The manifest is not the one the server named. An image recaptured
                # between the boot's hostinfo.php call and this request makes the
                # first digest stale, so the one re-fetch (shared with a 401) asks
                # for the current one. A mismatch that survives it is fatal: the
                # node serves a manifest the FOG server did not name, and NFS on
                # that node is not to be trusted either.
                if [[ $refetched -eq 1 ]]; then
                    handleError "The storage node ${ctNode} served a manifest that is not the one the FOG server named (${FUNCNAME[0]})\n   Args Passed: $*"
                fi
                why="the manifest differs from the one the server named"
            elif [[ $rc -eq 0 && $code == 401 && $refetched -eq 0 ]]; then
                why="the node refused the token"
            elif [[ $rc -eq 0 && $code == 401 ]]; then
                contentFail "the node refused the new token (HTTP 401)"
            elif [[ $rc -eq 90 ]]; then
                contentFail "the node's TLS key does not match the pin the server sent (curl exit 90)"
            elif [[ $rc -ne 0 ]]; then
                contentFail "the manifest request failed (curl exit $rc)"
            else
                contentFail "the manifest request answered HTTP $code"
            fi
            # Only a first 401 or a first manifest mismatch reaches this point:
            # every other answer failed the task above. They share the one
            # re-fetch, so a boot never runs it twice.
            refetched=1
            contentRefetch
            case $? in
                0) ;;
                1) contentFail "$why, and the server could not be asked again" ;;
                2) contentFallback "the server now offers no HTTPS content"; return 0 ;;
                *) contentFail "$why, and the server's new values are not valid" ;;
            esac
        done
        if ! jq -e "$okparse" /tmp/fogcontent.manifest >/dev/null 2>&1; then
            contentFail "the manifest did not parse"
        fi
        if ! contentPathsOk /tmp/fogcontent.manifest; then
            handleError "The manifest from storage node ${ctNode} lists a path that is not a plain relative path (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        if [[ $imgType == dd ]]; then
            contentWide=1
        elif [[ $osClass == @(xp|vista) ]] && jq -e --arg p "$img" 'any(.files[]; .path == $p)' /tmp/fogcontent.manifest >/dev/null 2>&1; then
            contentWide=1
        fi
        records=$(jq -r '.files[] | [(.path | @base64), (.size | tostring), .sha256] | join(" ")' /tmp/fogcontent.manifest)
        rm -rf "$mirror"
        mkdir -p "$mirror" || contentFail "could not create $mirror"
        # Not on stdin: the pause of handleError in a debug task reads the keyboard
        while read -r -u 3 b64 size sha; do
            [[ -z $b64 ]] && continue
            rel=$(printf '%s' "$b64" | base64 -d)
            mkdir -p "$(dirname "$mirror/$rel")" 2>/dev/null || contentFail "could not stage $rel"
            if contentIsStream "$rel"; then
                : > "$mirror/$rel" || contentFail "could not stage $rel"
                continue
            fi
            # /tmp is RAM, and the manifest lists every regular file in the folder.
            # The size comes from the manifest the FOG server named, so a node
            # cannot trigger this fall back to NFS.
            if [[ $size -gt $capBytes ]]; then
                contentFallback "$rel is larger than 16 MiB"
                return 0
            fi
            if [[ $size -eq 0 ]]; then
                # curl reads --max-filesize 0 as no limit, so an empty file is not
                # fetched. It is created here, and its hash is still checked below.
                : > "$mirror/$rel" || contentFail "could not stage $rel"
            else
                contentGet "$mirror/$rel" "$(contentFileUrl "$rel")" "$size"
                rc=$?
                code="$contentCode"
                # A first 401 shares the one re-fetch with the manifest. curl
                # exits 63 with the code 401 when the error body is larger than
                # the file's manifest size (--max-filesize), so that is a 401
                # too. Any other exit code or code fails the task below.
                if [[ $code == 401 && ( $rc -eq 0 || $rc -eq 63 ) && $refetched -eq 0 ]]; then
                    why="the node refused the token for $rel"
                    refetched=1
                    # Nothing in the re-fetch may read the keyboard.
                    contentRefetch </dev/null
                    # Keep these arms the same as the manifest loop's case above.
                    case $? in
                        0) ;;
                        1) contentFail "$why, and the server could not be asked again" ;;
                        2) contentFallback "the server now offers no HTTPS content"; return 0 ;;
                        *) contentFail "$why, and the server's new values are not valid" ;;
                    esac
                    # The manifest is already accepted. The same digest means
                    # the same image: retry this file once with the new header.
                    # A new digest means the image changed on the server during
                    # the deploy. No disk is written yet, so stage it all again.
                    read -r got _ <<< "$(sha256sum /tmp/fogcontent.manifest)"
                    if [[ $got != "$ctManifest" ]]; then
                        restage=1
                        break
                    fi
                    contentGet "$mirror/$rel" "$(contentFileUrl "$rel")" "$size"
                    rc=$?
                    code="$contentCode"
                fi
                if [[ $rc -ne 0 || $code != 200 ]]; then
                    contentFail "could not fetch $rel (curl exit $rc, HTTP $code)"
                fi
            fi
            read -r got _ <<< "$(sha256sum "$mirror/$rel")"
            have=$(wc -c < "$mirror/$rel")
            if [[ $got != "$sha" || $((have)) -ne $size ]]; then
                handleError "The storage node ${ctNode} holds $rel with different content from its own manifest (${FUNCNAME[0]})\n   Args Passed: $*"
            fi
        done 3<<< "$records"
        [[ $restage -eq 0 ]] && break
        # The re-fetch is spent: a 401 or a digest mismatch on the new manifest
        # fails the task in the loop above. The mirror is removed again before
        # the new staging starts.
    done
    imagePath="$mirror"
    echo " * Reading the image from the storage node over HTTPS"
    return 0
}
# Decides where the scripts FOS runs as root come from. Returns 0 when the FOG
# server serves them ($fosscripts is the storage group, sent by the server on
# the kernel line or in the hostinfo.php reply), and 1 when the share is read
# as before. The share is read only when the FOG server sent no $fosscripts
# (an older server). An http web= fetches from the FOG server too, over plain
# HTTP with the same size and sha256 checks: an HTTP netboot already trusts
# the network for the kernel and the init, and the script editor writes only
# to the FOG server's store.
#
# $fosscripts is accepted only as a plain global (the kernel line exports it,
# so an exported name is fine) that holds 1 to 10 digits. Any other value, and
# any other attribute (readonly, nameref, integer), fails the boot.
fosScriptsFromServer() {
    contentNamePlain fosscripts allowx || handleError "The kernel line gave the variable fosscripts an attribute (readonly, nameref, ...). Remove fosscripts from the kernel arguments (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -v fosscripts ]] || return 1
    if [[ $fosscripts != +([0-9]) || ${#fosscripts} -gt 10 ]]; then
        handleError "The FOG server sent a storage group for the scripts that is not a number (fosscripts=$fosscripts). Fix the FOG server or remove fosscripts from the kernel arguments (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    case $web in
        https://*|http://*)
            return 0
            ;;
    esac
    handleError "web= is not an http or https URL (${web:-empty}), so FOS cannot fetch the scripts from the FOG server (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Fails the task for a script fetch. The reason says what went wrong, and the
# fix says what to do.
#
# $1 is the tree
# $2 is the reason
# $3 is the fix
fosScriptsFail() {
    handleError "* The $1 scripts from the FOG server failed: $2. $3"
}
# Fetches one script tree from the FOG server ($web: HTTPS, or HTTP on an
# HTTP netboot) and stages it in
# <base>/<dir>. <dir> is the folder the listing names:
# postinitscripts or postdownloadscripts. Sets $fosScriptsDir to <base>/<dir>.
# Each staged file is mode 755, as a script that runs a bundled helper needs.
#
# The request goes through fog.curl --strict: on HTTPS, pinned by fogpin=, or
# the chain verified, and never -k without a pin. On HTTP there is no TLS. The listing must name the folder of the
# tree, plain relative paths, and stay inside the caps (1000 files, 16 MiB per
# file, 64 MiB per tree; /tmp is RAM). Each file must match the size and the
# sha256 it lists. A 200 with no files stages an empty folder, and nothing
# runs. Every other answer, and every failed check, fails the task. A share is
# never read and no script is written into a folder that exists.
#
# $1 is the tree: postdownload or postinit
# $2 is the folder to stage it under
fetchFosScripts() {
    local tree="$1"
    local base="$2"
    local list="/tmp/fosscripts.list"
    local url="${web}service/fosscripts.php"
    local owner=""
    local rc=0
    local code=""
    local want=""
    local records=""
    local b64="" size="" sha="" rel="" got="" have="" enc=""
    local okparse='(.dir | type == "string") and (.files | type == "array") and all(.files[]; type == "object" and (.path | type == "string") and (.size | type == "number" and . >= 0 and . == floor) and (.sha256 | type == "string" and test("^[0-9a-f]{64}$")))'
    local okcaps='(.files | length) <= 1000 and all(.files[]; .size <= 16777216) and ([.files[].size] | add // 0) <= 67108864'
    local fixserver="Check the FOG server's web service and the script store (/opt/fog/fos-scripts)."
    local fixtls="Make the FOG server send fogpin=, or give it a certificate the init trusts."
    case $tree in
        postinit) want=postinitscripts ;;
        postdownload) want=postdownloadscripts ;;
        *) handleError "Unknown script tree $tree (${FUNCNAME[0]})\n   Args Passed: $*" ;;
    esac
    [[ $tree != postdownload || ${imagePostDownloadStaging:-0} != 1 ]] || owner="&owner=$imagePostDownloadOwner"
    fosScriptsDir=""
    rm -f "$list"
    # The listing is capped at 1 MiB.
    code=$(fog.curl --strict -s --max-filesize 1048576 -o "$list" -w '%{http_code}' "$url?op=scripts&tree=$tree&group=$fosscripts$owner")
    rc=$?
    if [[ $rc -eq 2 ]]; then
        fosScriptsFail "$tree" "no request was sent: the TLS key of the FOG server cannot be checked" "$fixtls"
    elif [[ $rc -eq 90 ]]; then
        fosScriptsFail "$tree" "the FOG server's TLS key does not match fogpin= (curl exit 90)" "$fixtls"
    elif [[ $rc -ne 0 ]]; then
        fosScriptsFail "$tree" "the listing request failed (curl exit $rc)" "$fixserver"
    elif [[ $code == 404 ]]; then
        fosScriptsFail "$tree" "the listing request answered HTTP 404, an unknown tree or storage group $fosscripts" "Check the storage group of the storage node, and update the FOG server."
    elif [[ $code == 503 ]]; then
        fosScriptsFail "$tree" "the listing request answered HTTP 503, the script set of storage group $fosscripts is not imported" "Import it with the Import from the master node button of the script editor, or run the installer again."
    elif [[ $code == 413 ]]; then
        fosScriptsFail "$tree" "the listing request answered HTTP 413, the scripts are over a cap (1000 files, 16 MiB per file, 64 MiB in total)" "Remove files from the script set."
    elif [[ $code != 200 ]]; then
        fosScriptsFail "$tree" "the listing request answered HTTP $code" "$fixserver"
    fi
    jq -e "$okparse" "$list" >/dev/null 2>&1 || fosScriptsFail "$tree" "the listing did not parse" "$fixserver"
    jq -e --arg w "$want" '.dir == $w' "$list" >/dev/null 2>&1 || fosScriptsFail "$tree" "the listing names a folder that is not the $tree scripts folder" "$fixserver"
    contentPathsOk "$list" || fosScriptsFail "$tree" "the listing names a path that is not a plain relative path" "$fixserver"
    jq -e "$okcaps" "$list" >/dev/null 2>&1 || fosScriptsFail "$tree" "the scripts are over a cap (1000 files, 16 MiB per file, 64 MiB in total)" "Remove files from the script set."
    if [[ $tree == postdownload && ${imagePostDownloadStaging:-0} == 1 ]]; then
        imagePostDownloadFiles "$list"
    fi
    records=$(jq -r '.files[] | [(.path | @base64), (.size | tostring), .sha256] | join(" ")' "$list")
    rm -f "$list"
    fosScriptsDir="$base/$want"
    # A kernel argument can make the name readonly. Its value then is not the
    # folder staged here.
    [[ $fosScriptsDir == "$base/$want" ]] || fosScriptsFail "$tree" "the variable fosScriptsDir did not keep its value" "Remove fosScriptsDir from the kernel arguments."
    # A folder that is already there can be a share that is still mounted.
    # Nothing is written into it.
    if [[ -e $fosScriptsDir || -L $fosScriptsDir ]]; then
        fosScriptsFail "$tree" "$fosScriptsDir already exists" "Restart the task."
    fi
    mkdir -p "$fosScriptsDir" 2>/dev/null || fosScriptsFail "$tree" "could not create $fosScriptsDir" "Restart the task."
    # Not on stdin: the pause of handleError in a debug task reads the keyboard
    while read -r -u 3 b64 size sha; do
        [[ -z $b64 ]] && continue
        rel=$(printf '%s' "$b64" | base64 -d)
        mkdir -p "$(dirname "$fosScriptsDir/$rel")" 2>/dev/null || fosScriptsFail "$tree" "could not stage the script $rel" "Restart the task."
        if [[ $size -eq 0 ]]; then
            # curl reads --max-filesize 0 as no limit, so an empty file is not
            # fetched. Its hash is still checked below.
            : > "$fosScriptsDir/$rel" || fosScriptsFail "$tree" "could not stage the script $rel" "Restart the task."
        else
            enc=$(jq -rn --arg p "$rel" '$p | @uri')
            code=$(fog.curl --strict -s --max-filesize "$size" -o "$fosScriptsDir/$rel" -w '%{http_code}' "$url?op=script&tree=$tree&group=$fosscripts$owner&path=$enc")
            rc=$?
            if [[ $rc -ne 0 || $code != 200 ]]; then
                fosScriptsFail "$tree" "could not fetch the script $rel (curl exit $rc, HTTP $code)" "$fixserver"
            fi
        fi
        read -r got _ <<< "$(sha256sum "$fosScriptsDir/$rel")"
        have=$(wc -c < "$fosScriptsDir/$rel")
        if [[ $got != "$sha" || $((have)) -ne $size ]]; then
            fosScriptsFail "$tree" "the script $rel differs from the listing" "Check the script store of the FOG server, and restart the task."
        fi
        chmod 755 "$fosScriptsDir/$rel" || fosScriptsFail "$tree" "could not set the mode of the script $rel" "Restart the task."
    done 3<<< "$records"
    return 0
}

# The plan fixes names and order. The existing tree listing supplies the sizes
# and hashes for this boot, both for staging and for the check after the dispatcher.
imagePostDownloadFiles() {
    local listing="$1"
    local file="/tmp/fog-image-post-download/files"
    local name=""
    while IFS= read -r name; do
        jq -er --arg name "$name" '
            [.files[] | select(.path == $name)] |
            if length == 1 then .[0] | [.path, .size, .sha256] | @tsv else error("missing script") end
        ' "$listing" >> "$file" || handleError "Required image script $name is unavailable in storage group $fosscripts"
    done < /tmp/fog-image-post-download/names
}

prepareImagePostDownload() {
    contentNamePlain imagePostDownloadReady &&
        contentNamePlain imagePostDownloadStaging &&
        contentNamePlain imagePostDownloadOwner &&
        contentNamePlain imagepostdownload allowx ||
        handleError "Invalid image post-download settings"
    imagePostDownloadReady=0
    imagePostDownloadStaging=0
    [[ -v imagepostdownload ]] || return 0
    [[ $imagepostdownload == 1 ]] || handleError "Unsupported image post-download protocol. Update FOS."
    fosScriptsFromServer || handleError "Image post-download scripts require the server script store"

    local dir="/tmp/fog-image-post-download"
    local +x request="" proof=""
    local code=""
    (umask 077; mkdir "$dir") || handleError "Could not create the image post-download staging directory"
    proof="$(reportTokenField)"
    if [[ -n ${fogtoken:-} ]]; then
        [[ $fogtoken =~ ^[0-9a-f]{64}$ ]] || handleError "Invalid image deployment boot token"
        proof="${proof}&fogtoken=$fogtoken"
    fi
    [[ -n $proof ]] || handleError "Image post-download scripts require an authorized deployment task"
    request="mac=$mac$(taskIdField down)$proof"
    code=$(printf '%s' "$request" | fog.curl --strict -s --max-filesize 1048576 \
        -o "$dir/plan" -w '%{http_code}' --data-binary @- "${web}service/imagepostdownload.php") ||
        handleError "Could not fetch the image post-download plan"
    [[ $code == 200 ]] || handleError "The server refused the image post-download plan (HTTP $code)"
    jq -e --arg group "$fosscripts" '
        .version == 1 and (.group | tostring) == $group and
        (.owner | type == "number" and . > 0 and . == floor and . <= 2147483647) and
        (.names | type == "array" and length > 0 and length <= 1000 and
            length == (unique | length) and
            all(.[]; type == "string" and test("^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}\\z") and
                (contains("..") | not) and . != "fog.postdownload"))
    ' "$dir/plan" >/dev/null || handleError "Invalid image post-download plan for storage group $fosscripts"
    imagePostDownloadOwner=$(jq -er '.owner' "$dir/plan") || handleError "Could not read the image script owner"
    jq -r '.names[]' "$dir/plan" > "$dir/names" || handleError "Could not stage the image script list"
    imagePostDownloadStaging=1
    fetchFosScripts postdownload /tmp/fogscripts
    imagePostDownloadStaging=0
    imagePostDownloadReady=1
}

imagePostDownloadField() {
    [[ ${imagePostDownloadReady:-0} == 1 ]] || return 0
    printf '&imagepostdownload=1&imagepostdownloadgroup=%s&imagepostdownloadowner=%s%s' \
        "$fosscripts" "$imagePostDownloadOwner" "$(reportTokenField)"
}

runImagePostDownload() {
    [[ ${imagePostDownloadReady:-0} == 1 ]] || return 0
    local name="" size="" sha="" actual="" bytes="" script="" rc=0
    local stage="/tmp/fog-image-post-download/files"
    [[ -s $stage && ! -L $stage ]] || handleError "The staged image post-download list is missing after restore"
    while IFS=$'\t' read -r -u 3 name size sha; do
        script="/tmp/fogscripts/postdownloadscripts/$name"
        [[ -f $script && ! -L $script ]] || handleError "Image script $name is missing after restore"
        read -r actual _ <<< "$(sha256sum "$script")"
        bytes=$(wc -c < "$script")
        [[ $actual == "$sha" && $bytes -eq $size ]] ||
            handleError "Image script $name differs from the verified listing after restore"
        echo " * Running image post-download script $name"
        rc=0
        # A separate Bash keeps exits and shell variables local to the script.
        # Root scripts have the same trust as the group dispatcher.
        env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root \
            "postdownpath=/tmp/fogscripts/postdownloadscripts/" \
            "img=$img" "imgid=$imgid" "hostname=$hostname" "hd=$hd" "disks=$disks" \
            "restoredParts=$restoredParts" "osid=$osid" "osfamily=$osfamily" \
            /bin/bash "$script" </dev/null 3<&- || rc=$?
        [[ $rc -eq 0 ]] || handleError "Image post-download script $name failed (exit $rc); the image was already restored"
    done 3< "$stage"
}
# Prepares the post-init scripts for bin/fog, which sources
# ${postinitpath}fog.postinit at its top level when this returns 0. A source
# inside a function would make a declare, typeset or local in a script
# function-local. finishPostInitScripts() runs after the source.
#
# When the FOG server sent $fosscripts (fosScriptsFromServer), the tree comes
# from the FOG server over HTTPS: nothing is mounted, the tree is
# staged in /imagesinit, and $postinitpath names the staged folder. Any
# failure fails the task. Returns 0 only when the staged tree holds a
# fog.postinit.
#
# Without it (an older FOG server) the share is mounted over
# NFS as before. Returns 0 when the share mounted, holds .mntcheck, and holds
# a fog.postinit.
#
# Sets $postinitFrom to server, nfs (the share is mounted) or none.
preparePostInitScripts() {
    postinitFrom=none
    dots "Running post init scripts"
    [[ ! -d /imagesinit ]] && mkdir /imagesinit >/dev/null 2>&1
    umount /imagesinit >/dev/null 2>&1
    if fosScriptsFromServer; then
        fetchFosScripts postinit /imagesinit
        postinitFrom=server
        postinitpath="$fosScriptsDir/"
        [[ -f ${postinitpath}fog.postinit ]]
        return
    fi
    ensureStorageFamily
    # -t nfs is load-bearing, and proto= must stay out. See the comments in fog.mount.
    mount -t nfs -o nolock,rsize=32768,wsize=32768,noatime "$storage" /imagesinit >/tmp/mount-output 2>&1
    [[ $? -eq 0 ]] || return 1
    postinitFrom=nfs
    [[ -f /imagesinit/.mntcheck ]] || return 1
    if [[ -f /imagesinit/postinitscripts/fog.postinit ]]; then
        postinitpath="/imagesinit/postinitscripts/"
    elif [[ -f /imagesinit/dev/postinitscripts/fog.postinit ]]; then
        postinitpath="/imagesinit/dev/postinitscripts/"
    else
        # No fog.postinit in either folder: nothing to source. Before, bin/fog
        # sourced a relative fog.postinit with an empty $postinitpath.
        return 1
    fi
    return 0
}
# Ends the post-init step after bin/fog sourced the scripts: removes the
# staged tree (HTTPS) or unmounts the share (NFS), and prints the result.
finishPostInitScripts() {
    local top=""
    case $postinitFrom in
        server)
            # Only a staged folder under /imagesinit is removed, never
            # /imagesinit itself.
            top="${fosScriptsDir#/imagesinit/}"
            top="${top%%/*}"
            [[ $fosScriptsDir == /imagesinit/?* && -n $top ]] && rm -rf "/imagesinit/$top"
            echo "Done"
            ;;
        nfs)
            umount /imagesinit >/dev/null 2>&1
            echo "Done"
            ;;
        *)
            echo "Skipped"
            ;;
    esac
    debugPause
}
# A failed HTTPS stream leaves nothing bootable (fos#126). partclone writes a
# stream to the disk before its sha256 can be checked, so a transfer error, a
# short stream or a hash mismatch erases the target's signatures (wipefs -a)
# before the task fails. Otherwise the next local boot could start a
# half-written or altered system. The error line says whether the erase worked.
#
# $1 is the target (the partition or LV being restored)
# $2 is the reason
# $3 is the rest of the error line (Info:, Args Passed:)
contentWipeFail() {
    local erased="$1 was erased (wipefs -a), so it cannot boot what was written"
    wipefs -a "$1" >/dev/null 2>&1 || erased="erasing $1 (wipefs -a) failed, so it may still hold what was written"
    handleError "$2; $erased (${FUNCNAME[1]})$3"
}
writeImage()  {
    local file="$1"
    local target="$2"
    local mc="$3"
    local ctWriter=""
    local -a ctRels=()
    local ctRel=""
    local ctFile=""
    local ctN=0
    local ctGot=""
    local ctWant=""
    local ctRc=0
    [[ -z $target ]] && handleError "No target to place image passed (${FUNCNAME[0]})\n   Args Passed: $*"
    mkfifo /tmp/pigz1
    case $mc in
        yes)
            [[ -z $file ]] && handleError "No source file passed (${FUNCNAME[0]})\n   Args Passed: $*"
            local rdvaddress=""
            local mcsto=""
            mcReceiverSettings
            mcStreamIdSupported
            if [[ ${mcFirstOpen:-} == yes ]]; then
                # The first stream: mcConnectFirst opened it on fd 9 before the
                #    disk was written. A second receiver would wait for the
                #    next stream. Check the header again, now against the file
                #    this partition really restores.
                [[ $mcstreamidcap == yes ]] && checkStreamIdentity "$file"
                mcFirstOpen=""
                mcFirstHdr=""
                # /tmp/mcfirst holds the byte that was read to see the stream
                #    start. It is empty when the stream has a header.
                cat /tmp/mcfirst - <&9 >/tmp/pigz1 &
                exec 9<&-
            elif [[ $mcstreamidcap == yes ]]; then
                # The receiver's own output is read here first, so that the
                #    header can be checked before anything reaches partclone
                #    and the target partition is still untouched on a refusal.
                mcOpenStream "$rdvaddress" "$mcsto"
                checkStreamIdentity "$file" "$mcsto"
                cat <&9 >/tmp/pigz1 &
                exec 9<&-
            else
                udp-receiver --nokbd --portbase $port --ttl 32 --mcast-rdv-address $rdvaddress ${mcsto:+--start-timeout $mcsto} 2>/dev/null >/tmp/pigz1 &
            fi
            ;;
        *)
            [[ -z $file ]] && handleError "No source file passed (${FUNCNAME[0]})\n   Args Passed: $*"
            if contentOn; then
                # $file is a glob over the mirror's placeholders. Each match is
                # streamed from its manifest path, in the order the shell
                # expands them.
                for ctFile in $file; do
                    [[ $ctFile == /tmp/fogcontent.img/* && -e $ctFile ]] || handleError "No staged image file from storage node ${ctNode} matches $file (${FUNCNAME[0]})\n   Args Passed: $*"
                    ctRel="${ctFile#/tmp/fogcontent.img/}"
                    [[ -n $(contentManifestField "$ctRel" sha256) ]] || handleError "$ctRel is not in the manifest from storage node ${ctNode} (${FUNCNAME[0]})\n   Args Passed: $*"
                    ctRels+=("$ctRel")
                done
                rm -f /tmp/fogcontent.sum.*
                # One writer, one open of the FIFO, so the reader sees a single
                # stream across split files. Each pipeline runs in the foreground
                # of this subshell, so wait returns only after every hash file is
                # written. The first failure ends the subshell non-zero.
                (
                    set -o pipefail
                    exec 3>/tmp/pigz1
                    ctN=0
                    for ctRel in "${ctRels[@]}"; do
                        fog.curl --node-pin "$ctPin" -sf -H @/tmp/fogcontent.hdr "$(contentFileUrl "$ctRel")" | tee /dev/fd/3 | sha256sum > "/tmp/fogcontent.sum.$ctN" || exit 1
                        ctN=$((ctN + 1))
                    done
                ) &
                ctWriter=$!
            else
                cat $file >/tmp/pigz1 &
            fi
            ;;
    esac
    local format=$imgLegacy
    [[ -z $format ]] && format=$imgFormat
    # imagePartNeeds makes the same choice before the erase. Change both
    set -o pipefail
    case $format in
        5|6)
            # ZSTD Compressed image.
            echo " * Imaging using Partclone (zstd)"
            zstdmt -dc </tmp/pigz1 | partclone.restore --json-status=/tmp/partclone.json -n "Storage Location $storage, Image name $img" --ignore_crc -O ${target} -Nf 1
            ;;
        3|4)
            # Uncompressed partclone
            echo " * Imaging using Partclone (uncompressed)"
            cat </tmp/pigz1 | partclone.restore --json-status=/tmp/partclone.json -n "Storage Location $storage, Image name $img" --ignore_crc -O ${target} -Nf 1
            # If this fails, try from compressed form.
            #[[ ! $? -eq 0 ]] && zstdmt -dc </tmp/pigz1 | partclone.restore --ignore_crc -O ${target} -N -f 1 || true
            ;;
        1)
            # Partimage
            echo " * Imaging using Partimage (gzip)"
            #zstdmt -dc </tmp/pigz1 | partimage restore ${target} stdin -f3 -b 2>/tmp/status.fog
            pigz -dc </tmp/pigz1 | partimage restore ${target} stdin -f3 -b 2>/tmp/status.fog
            ;;
        0|2)
            # GZIP Compressed partclone
            echo " * Imaging using Partclone (gzip)"
            #zstdmt -dc </tmp/pigz1 | partclone.restore -n "Storage Location $storage, Image name $img" --ignore_crc -O ${target} -N -f 1
            pigz -dc </tmp/pigz1 | partclone.restore --json-status=/tmp/partclone.json -n "Storage Location $storage, Image name $img" --ignore_crc -O ${target} -N -f 1
            # If this fails, try uncompressed form.
            #[[ ! $? -eq 0 ]] && cat </tmp/pigz1 | partclone.restore -O ${target} --ignore_crc -N -f 1 || true
            ;;
        *)
            # No reader opened the FIFO, so nothing was written, and the HTTPS
            # writer is blocked on its open: a wait would hang the task forever.
            [[ -n $ctWriter ]] && kill "$ctWriter" 2>/dev/null
            handleError "Unknown image format $format (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    exitcode=$?
    set +o pipefail
    if [[ ! $exitcode -eq 0 && -n $ctWriter ]]; then
        # The writer may be blocked on the FIFO. Do not leave it behind.
        kill "$ctWriter" 2>/dev/null
        # A short stream from the node ends the restore here, after part of
        # it reached the target.
        contentWipeFail "$target" "Image failed to restore over HTTPS from storage node ${ctNode} and exited with exit code $exitcode" "\n   Info: $(cat /tmp/partclone.log)\n   Args Passed: $*"
    fi
    [[ ! $exitcode -eq 0 ]] && handleError "Image failed to restore and exited with exit code $exitcode (${FUNCNAME[0]})\n   Info: $(cat /tmp/partclone.log)\n   Args Passed: $*"
    if [[ -n $ctWriter ]]; then
        # The writer's status was never read before. A curl failure, a code
        # other than 200 or a pin mismatch is fatal, and so is a hash that
        # differs from the manifest. The disk is written, so there is no NFS
        # fallback here, and the target is erased first.
        wait "$ctWriter"
        ctRc=$?
        [[ $ctRc -ne 0 ]] && contentWipeFail "$target" "The image transfer over HTTPS from storage node ${ctNode} failed (exit $ctRc)" "\n   Args Passed: $*"
        ctN=0
        for ctRel in "${ctRels[@]}"; do
            read -r ctGot _ < "/tmp/fogcontent.sum.$ctN" 2>/dev/null
            ctWant=$(contentManifestField "$ctRel" sha256)
            [[ $ctGot == "$ctWant" ]] || contentWipeFail "$target" "The image data for $ctRel from storage node ${ctNode} differs from the manifest" "\n   Args Passed: $*"
            ctN=$((ctN + 1))
        done
        rm -f /tmp/fogcontent.sum.*
    fi
    rm -rf /tmp/pigz1 /tmp/mcraw /tmp/mcfirst >/dev/null 2>&1
}
# Gets the valid restore parts. They're only
#    valid if the partition data exists for
#    the partitions on the server
#
# $1 = Disk  (e.g. /dev/sdb)
# $2 = Disk number  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
getValidRestorePartitions() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local setrestoreparts="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local valid_parts=""
    local parts=""
    local part=""
    local imgpart=""
    local part_number=0
    local lvmfilename=""
    local split=''
    if [[ $imgFormat -eq 6 || $imgFormat -eq 4 || $imgFormat -eq 2 ]]; then
        split='*'
    fi
    getPartitions "$disk"
    for part in $parts; do
        getPartitionNumber "$part"
        [[ $imgPartitionType != all && $imgPartitionType != $part_number ]] && continue
        # A partition captured as LVM has a sidecar instead of a dNpM.img.
        if [[ -d $imagePath ]]; then
            lvmFileName "$imagePath" "$disk_number" "$part_number"
            if [[ -r $lvmfilename ]]; then
                valid_parts="$valid_parts $part"
                continue
            fi
        fi
        case $osClass in
            xp|vista)
                [[ ! -f $imagePath ]] && imgpart="$imagePath/d${disk_number}p${part_number}.img${split}" || imgpart="$imagePath"
                ;;
            winother|win7|winmodern)
                [[ ! -f $imagePath/sys.img.000 ]] && imgpart="$imagePath/d${disk_number}p${part_number}.img${split}"
                if [[ -z $imgpart ]]; then
                    case $win7partcnt in
                        1)
                            [[ $part_number -eq 1 ]] && imgpart="$imagePath/sys.img.*"
                            ;;
                        2)
                            [[ $part_number -eq 1 ]] && imgpart="$imagePath/rec.img.000"
                            [[ $part_number -eq 2 ]] && imgpart="$imagePath/sys.img.*"
                            ;;
                        3)
                            [[ $part_number -eq 1 ]] && imgpart="$imagePath/rec.img.000"
                            [[ $part_number -eq 2 ]] && imgpart="$imagePath/rec.img.001"
                            [[ $part_number -eq 3 ]] && imgpart="$imagePath/sys.img.*"
                            ;;
                    esac
                fi
                ;;
            *)
                imgpart="$imagePath/d${disk_number}p${part_number}.img${split}"
                ;;
        esac
        ls $imgpart >/dev/null 2>&1
        [[ $? -eq 0 ]] && valid_parts="$valid_parts $part"
    done
    [[ -z $setrestoreparts ]] && restoreparts=$(echo $valid_parts | uniq | sort -V) || restoreparts="$(echo $setrestoreparts | uniq | sort -V)"
}
# Makes all swap partitions and sets uuid's in linux setups
#
# $1 = Disk  (e.g. /dev/sdb)
# $2 = Disk number  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
# $4 = ImagePartitionType  (e.g. all, mbr, 1, 2, 3, etc.)
makeAllSwapSystems() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local imgPartitionType="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No image partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local swapuuidfilename=""
    swapUUIDFileName "$imagePath" "$disk_number"
    [[ -r "$swapuuidfilename" ]] || return
    local parts=""
    local part=""
    local part_number=0
    getPartitions "$disk"
    for part in $parts; do
        getPartitionNumber "$part"
        [[ $imgPartitionType == all || $imgPartitionType -eq $part_number ]] && makeSwapSystem "$swapuuidfilename" "$part"
    done
    runPartprobe "$disk"
}
# Changes the hostname on windows systems
#
# The image is on the disk already. So a failure here is a line on the console
# and in the task log, and the deploy goes on.
#
# $1 = Partition
changeHostname() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $hostname || $hostearly -eq 0 ]] && return
    local regfile="" failed="" open=""
    dots "Mounting directory"
    mkdir -p /ntfs >/dev/null 2>&1
    umount /ntfs >/dev/null 2>&1
    if ! ntfs-3g -o remove_hiberfile,rw "$part" /ntfs >/tmp/ntfs-mount-output 2>&1; then
        echo "Failed"
        debugPause
        failed="Could not mount $part: $(tr -d '\0' < /tmp/ntfs-mount-output)"
        echo " * Failed to change hostname. $failed"
        reportToServer warning "Failed to change hostname. ${failed//\\/\\\\}"
        return 0
    fi
    echo "Done"
    debugPause
    case $osClass in
        xp)
            regfile="$REG_LOCAL_MACHINE_XP"
            ;;
        vista|winother|win7|winmodern)
            regfile="$REG_LOCAL_MACHINE_7"
            ;;
    esac
    if [[ -e $regfile ]]; then
        dots "Changing hostname"
        isHiveClosed "$regfile"
        [[ $? -eq 1 ]] && open=1
        if ! setHostnameInHive "$regfile" "$hostname"; then
            echo "Failed"
            failed=1
        elif [[ -n $open ]]; then
            echo "Warning"
            openHiveWarn "$part" "the new computer name" ", or let the FOG agent set the name"
        else
            echo "Done"
        fi
        debugPause
    fi
    umount /ntfs >/dev/null 2>&1
    if [[ -n $failed ]]; then
        echo " * Failed to change hostname"
        reportToServer warning "Failed to change hostname on $part"
    fi
    return 0
}
# Says that Windows can undo a change in its registry, on the console and in the
# task log. Its registry was open when the image was captured (isHiveClosed), and it
# writes the changes from the log files over ours. FOS never touches the log files or
# the sequence numbers (ADR-0029).
#
# $1 is the partition, $2 the change, $3 optional: more advice
openHiveWarn() {
    local str="Windows on $1 was not fully shut down when this image was captured. At its first start it can undo $2. Capture the image again after a restart or a full shutdown of Windows$3."
    echo " * $str"
    reportToServer warning "$str"
}
# Runs reged commands on a registry hive.
#
# Sets regOut to the text that reged printed. Returns the exit status of reged:
# 2 when it wrote the hive, 0 when it wrote nothing, 1 when it could not open
# the hive. Another status is a run that did not end by itself.
#
# The commands must hold a q. At the end of its input reged runs the last
# command again, without end. The limits on the time and on the output are for
# a hive that makes it loop all the same.
#
# $1 is the hive, the rest are the commands
regedRun() {
    local hive="$1"
    shift
    regOut=$(
        printf '%s\n' "$@" 2>/dev/null | timeout -k 2 30 reged -e "$hive" 2>/dev/null | head -c 65536
        exit "${PIPESTATUS[1]}"
    )
}
# Reads a DWORD from regOut, where the reged command "hex <name>" printed it.
# Not "cat <name>": it prints only the low 16 bits.
#
# Sets regValue to the number, or to nothing when there is no such DWORD.
#
# $1 is the name of the value
regedDword() {
    local re="Value <$1> of type REG_DWORD \(4\), data length 4 \[0x4\]"$'\n'":00000  ([0-9A-F]{2}) ([0-9A-F]{2}) ([0-9A-F]{2}) ([0-9A-F]{2}) "
    regValue=""
    [[ $regOut =~ $re ]] && regValue=$((16#${BASH_REMATCH[4]}${BASH_REMATCH[3]}${BASH_REMATCH[2]}${BASH_REMATCH[1]}))
    return 0
}
# Reads a string value from regOut, where the reged command "hex <name>" printed
# it.
#
# Sets regValue to its bytes as hex, with no blanks, and returns 0. An empty
# value has no bytes. Returns 1 when there is no such value, and 2 when it is
# not a string.
#
# $1 is the name of the value
regedString() {
    local line="" on=0
    regValue=""
    [[ $regOut == *"No such value <$1>"* ]] && return 1
    [[ $regOut == *"Value <$1> has zero length"* ]] && return 0
    [[ $regOut == *"Value <$1> of type REG_SZ (1),"* || $regOut == *"Value <$1> of type REG_EXPAND_SZ (2),"* ]] || return 2
    while IFS= read -r line; do
        if [[ $line == *"Value <$1> of type"* ]]; then
            on=1
        elif [[ $on -eq 1 && $line == :* ]]; then
            # ":00000  " and 16 bytes of 3 characters, then the same as text
            line="${line:8:48}"
            regValue+="${line// /}"
        else
            on=0
        fi
    done <<< "$regOut"
}
# Returns 0 when "cd <key>" from the root key reached that key.
#
# Test it before a write. After a cd that fails, reged stays in the key where it
# was, and a write goes there. The prompt names the current key. cd also takes
# the start of a name, so the whole name counts. In a long path the prompt shows
# "(...)" for the first name.
#
# $1 is the key, from the root
regedAt() {
    [[ $regOut == *$'\n'"$1> "* || $regOut == *$'\n'"(...)\\${1#\\*\\}> "* ]]
}
# Sets controlSet to the control set that this Windows starts with, such as
# ControlSet001. It is 001 when the hive does not say. Returns 1 when reged
# cannot read the hive.
#
# $1 is the hive
regedControlSet() {
    regedRun "$1" 'cd \Select' 'hex Current' q || return 1
    regedDword Current
    printf -v controlSet 'ControlSet%03d' "${regValue:-1}"
}
# Sets the host name in a SYSTEM hive, in the control set that this Windows
# starts with and in ControlSet001.
#
# It changes only a value that is there. Returns 0 only when each of them reads
# back as the new name, and the first of the two sets has at least one. Names that
# are right already need no write.
#
# $1 is the hive, $2 the host name
setHostnameInHive() {
    local hive="$1" name="$2"
    local regOut="" regValue="" controlSet="" want=""
    local hostnameEdits=() hostnameFound=0
    # A string in a hive is UTF-16 with a zero at the end.
    want=$(printf '%s\0' "$name" | od -An -v -tx1 | tr -d ' \n' | sed 's/../&00/g')
    regedControlSet "$hive" || return 1
    hostnameReadHive "$hive" "$name" "${want^^}" || return 1
    if [[ ${#hostnameEdits[@]} -gt 0 ]]; then
        regedRun "$hive" "${hostnameEdits[@]}" q y
        [[ $? -eq 2 ]] || return 1
        hostnameReadHive "$hive" "$name" "${want^^}" || return 1
    fi
    [[ $hostnameFound -gt 0 && ${#hostnameEdits[@]} -eq 0 ]]
}
# Compares the host name values of a SYSTEM hive with the new name.
#
# Sets hostnameFound to the number of values in the control set that this Windows
# starts with, and hostnameEdits to the reged commands for the values that
# differ, in both sets. Returns 1 when it cannot tell.
#
# $1 is the hive, $2 the host name, $3 the bytes of its value as hex
hostnameReadHive() {
    local hive="$1" name="$2" want="$3"
    local set="" key="" value="" keyEdits=() values=()
    hostnameEdits=()
    hostnameFound=0
    for set in $(printf '%s\n' "$controlSet" ControlSet001 | uniq); do
        # Key names in reged are case sensitive, and Windows has used both.
        for key in 'Services\Tcpip\Parameters' 'services\Tcpip\Parameters' \
            'Control\ComputerName\ActiveComputerName' 'Control\ComputerName\ComputerName'; do
            key="\\$set\\$key"
            values=(ComputerName)
            [[ $key == *Parameters ]] && values=('NV Hostname' Hostname 'NV HostName' HostName)
            regedRun "$hive" "cd $key" "${values[@]/#/hex }" q || return 1
            regedAt "$key" || continue
            keyEdits=()
            for value in "${values[@]}"; do
                regedString "$value"
                case $? in
                    1)
                        continue
                        ;;
                    2)
                        # ed asks other questions for another type.
                        return 1
                        ;;
                esac
                [[ $set == "$controlSet" ]] && hostnameFound=$((hostnameFound + 1))
                [[ $regValue == "$want" ]] || keyEdits+=("ed $value" "$name")
            done
            # ed takes the next line as the new string only when the value is
            # there. Without the value, the host name is the next command.
            [[ ${#keyEdits[@]} -gt 0 ]] && hostnameEdits+=("cd $key" "${keyEdits[@]}")
        done
    done
    return 0
}
# Sets HiberbootEnabled to 0 in a SYSTEM hive.
#
# Returns 0 only when the value reads back as 0. A value that is 0 already
# needs no write.
#
# $1 is the hive
setHiberbootOff() {
    local hive="$1"
    local key="" regOut="" regValue="" controlSet=""
    regedControlSet "$hive" || return 1
    key="\\$controlSet\\Control\\Session Manager\\Power"
    regedRun "$hive" "cd $key" 'hex HiberbootEnabled' q || return 1
    regedAt "$key" || return 1
    regedDword HiberbootEnabled
    [[ $regValue == 0 ]] && return 0
    # A value of another type: ed asks other questions for it.
    [[ -z $regValue && $regOut != *"No such value <HiberbootEnabled>"* ]] && return 1
    # nv makes the value. When it is there, nv only says so.
    regedRun "$hive" "cd $key" 'nv 4 HiberbootEnabled' 'ed HiberbootEnabled' 0 q y
    [[ $? -eq 2 ]] || return 1
    regedRun "$hive" "cd $key" 'hex HiberbootEnabled' q || return 1
    regedDword HiberbootEnabled
    [[ $regValue == 0 ]]
}
# Sets parts to the partitions that this deploy wrote. After an MBR only deploy
# there are none.
#
# A step after the restore mounts only these. The mount removes a hibernation
# file, and another partition can hold a Windows that this deploy did not write.
# A raw image is the whole of $hd, so restoredParts names the disk. $disks can
# name more disks than that.
deployedPartitions() {
    parts=""
    if [[ $imgType != dd ]]; then
        parts="$restoredParts"
    elif [[ -n $hd && " $restoredParts " == *" $hd "* ]]; then
        getPartitions "$hd"
    fi
    return 0
}
# Turns off Fast Startup in the Windows that this deploy wrote, so that its
# shutdown is a full shutdown. Only with faststartupoff=1. The WinPE script does
# the same for a WIM image (fogproject#3790).
#
# Nothing here calls checkStatus, handleError or handleWarning: a failure is a
# line on the console and in the task log, never a failed or a held deploy.
turnOffFastStartup() {
    [[ $faststartupoff == 1 ]] || return 0
    [[ $osClass == @(vista|winother|win7|winmodern) ]] || return 0
    [[ $imgPartitionType == mbr ]] && return 0
    local parts="" part="" fstype=""
    local found=0 failed="" unmounted="" open=""
    deployedPartitions
    mkdir -p /ntfs >/dev/null 2>&1
    for part in $parts; do
        fsTypeSetting "$part"
        [[ $fstype == ntfs ]] || continue
        umount /ntfs >/dev/null 2>&1
        if ! ntfs-3g -o remove_hiberfile,rw "$part" /ntfs >/dev/null 2>&1; then
            unmounted="$unmounted $part"
            continue
        fi
        if [[ -f $REG_LOCAL_MACHINE_7 ]]; then
            found=1
            dots "Turning off Fast Startup ($part)"
            open=""
            isHiveClosed "$REG_LOCAL_MACHINE_7"
            [[ $? -eq 1 ]] && open=1
            if ! setHiberbootOff "$REG_LOCAL_MACHINE_7"; then
                echo "Failed"
                failed="$failed $part"
            elif [[ -n $open ]]; then
                echo "Warning"
                openHiveWarn "$part" "the Fast Startup setting"
            else
                echo "Done"
            fi
            debugPause
        fi
        umount /ntfs >/dev/null 2>&1
    done
    [[ -n $failed ]] && fastStartupWarn "The registry could not be changed:$failed"
    [[ $found -eq 0 ]] && fastStartupWarn "No Windows found on the deployed partitions${unmounted:+. Could not mount:$unmounted}"
    return 0
}
# Says that Fast Startup was not turned off, on the console and in the task log.
#
# $1 is the reason
fastStartupWarn() {
    local str="Fast Startup was not turned off. $1"
    echo " * $str"
    reportToServer warning "$str"
}
# Fixes windows 7/8 boot, though may need
#    to be updated to only impact windows 7
#    in which case we need a more dynamic method
#
# $1 is the partition
fixWin7boot() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ $osClass != win7 ]] && return
    local fstype=""
    fsTypeSetting "$part"
    [[ $fstype != ntfs ]] && return
    dots "Mounting partition"
    if [[ ! -d /bcdstore ]]; then
        mkdir -p /bcdstore >/dev/null 2>&1
        checkStatus $? "silent" " * Could not create mount location (${FUNCNAME[0]})\n    Args Passed: $*"
    fi
    ntfs-3g -o remove_hiberfile,rw $part /bcdstore >/tmp/ntfs-mount-output 2>&1
    checkStatus $? "done-pause" " * Could not mount $part (${FUNCNAME[0]})\n    Args Passed: $*\n    Reason: $(cat /tmp/ntfs-mount-output | tr -d \\0)"
    if [[ ! -f /bcdstore/Boot/BCD ]]; then
        umount /bcdstore >/dev/null 2>&1
        return
    fi
    dots "Backing up and replacing BCD"
    mv /bcdstore/Boot/BCD{,.bak} >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            umount /bcdstore >/dev/null 2>&1
            echo " * Could not create backup"
            return
            ;;
    esac
    cp /usr/share/fog/BCD /bcdstore/Boot/BCD >/dev/null 2>&1
    case $? in
        0)
            echo "Done"
            debugPause
            umount /bcdstore >/dev/null 2>&1
            ;;
        *)
            echo "Failed"
            debugPause
            umount /bcdstore >/dev/null 2>&1
            echo " * Could not copy our bcd file"
            return
            ;;
    esac
    umount /bcdstore >/dev/null 2>&1
}
# Clears out windows hiber and page files
#
# $1 is the partition
clearMountedDevices() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    isReadOnlyPart "$part" && return
    if [[ ! -d /ntfs ]]; then
        mkdir -p /ntfs >/dev/null 2>&1
        case $? in
            0)
                umount /ntfs >/dev/null 2>&1
                ;;
            *)
                handleError "Could not create mount point /ntfs (${FUNCNAME[0]})\n   Args Passed: $*"
                ;;
        esac
    fi
    case $osClass in
        winother|win7|winmodern)
            local fstype=""
            fsTypeSetting "$part"
            REG_HOSTNAME_MOUNTED_DEVICES_7="\MountedDevices"
            if [[ ! -f /usr/share/fog/lib/EOFMOUNT ]]; then
                echo "cd $REG_HOSTNAME_MOUNTED_DEVICES_7" >/usr/share/fog/lib/EOFMOUNT
                echo "dellallv" >>/usr/share/fog/lib/EOFMOUNT
                echo "q" >>/usr/share/fog/lib/EOFMOUNT
                echo "y" >>/usr/share/fog/lib/EOFMOUNT
                echo >> /usr/share/fog/lib/EOFMOUNT
            fi
            case $fstype in
                ntfs)
                    dots "Clearing part ($part)"
                    ntfs-3g -o remove_hiberfile,rw $part /ntfs >/tmp/ntfs-mount-output 2>&1
                    checkStatus $? "silent" " * Could not mount $part (${FUNCNAME[0]})\n    Args Passed: $*\n    Reason: $(cat /tmp/ntfs-mount-output | tr -d \\0)"
                    if [[ ! -f $REG_LOCAL_MACHINE_7 ]]; then
                        echo "Reg file not found"
                        debugPause
                        umount /ntfs >/dev/null 2>&1
                        return
                    fi
                    # reged exits 2 when it wrote the hive, 0 when it wrote nothing,
                    # and 1 when it could not open the hive. Today it always
                    # writes nothing: its command is delallv, not dellallv. This
                    # is the source computer, so the right name would delete its
                    # drive letters. That needs a decision, not a typo fix.
                    reged -e $REG_LOCAL_MACHINE_7 </usr/share/fog/lib/EOFMOUNT >/dev/null 2>&1
                    case $? in
                        0)
                            echo "Nothing changed"
                            debugPause
                            umount /ntfs >/dev/null 2>&1
                            ;;
                        2)
                            echo "Done"
                            debugPause
                            umount /ntfs >/dev/null 2>&1
                            ;;
                        *)
                            echo "Failed"
                            debugPause
                            umount /ntfs >/dev/null 2>&1
                            echo " * Could not clear partition $part"
                            return
                            ;;
                    esac
                    ;;
            esac
            ;;
    esac
}
# Only removes the page file
#
# $1 is the device name of the windows system partition
removePageFile() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    isReadOnlyPart "$part" && return
    local fstype=""
    fsTypeSetting "$part"
    [[ ! $ignorepg -eq 1 ]] && return
    case $osClass in
        xp|vista|winother|win7|winmodern|linux)
            case $fstype in
                ntfs)
                    dots "Mounting partition ($part)"
                    if [[ ! -d /ntfs ]]; then
                        mkdir -p /ntfs >/dev/null 2>&1
                        checkStatus $? "silent" " * Could not create mount location (${FUNCNAME[0]})\n    Args Passed: $*"
                    fi
                    umount /ntfs >/dev/null 2>&1
                    ntfs-3g -o remove_hiberfile,rw $part /ntfs >/tmp/ntfs-mount-output 2>&1
                    checkStatus $? "done-pause" " * Could not mount $part (${FUNCNAME[0]})\n    Args Passed: $*\n    Reason: $(cat /tmp/ntfs-mount-output | tr -d \\0)"
                    if [[ -f /ntfs/pagefile.sys ]]; then
                        dots "Removing page file"
                        rm -rf /ntfs/pagefile.sys >/dev/null 2>&1
                        case $? in
                            0)
                                echo "Done"
                                debugPause
                                ;;
                            *)
                                echo "Failed"
                                debugPause
                                echo " * Could not delete the page file"
                                ;;
                        esac
                    fi
                    if [[ -f /ntfs/hiberfil.sys ]]; then
                        dots "Removing hibernate file"
                        rm -rf /ntfs/hiberfil.sys >/dev/null 2>&1
                        case $? in
                            0)
                                echo "Done"
                                debugPause
                                ;;
                            *)
                                echo "Failed"
                                debugPause
                                umount /ntfs >/dev/null 2>&1
                                echo " * Could not delete the hibernate file"
                                ;;
                        esac
                    fi
                    umount /ntfs >/dev/null 2>&1
                    ;;
            esac
            ;;
    esac
}
# Prints what to do in Windows when it still has changes in its cache
windowsCacheText() {
    printf '%s' '\n\n   Windows was shut down with Fast Startup, is hibernated, or did not shut down cleanly.\n   Start Windows, then restart it or run "shutdown /s /t 0", and capture again.\n   To avoid this, turn off Fast Startup in Windows.'
}
# Prints windowsCacheText when ntfs-3g refused a partition because Windows still
# has changes for it in its cache. remove_hiberfile does not help there. Prints
# nothing for any other error.
#
# $1 is the file with the messages of ntfs-3g
windowsCacheHelp() {
    grep -qi "kept in Windows cache" "$1" 2>/dev/null || return 0
    windowsCacheText
}
# Sets OS mbr, as needed, and returns the Name
#    based on the OS id passed.
#    Also sets osClass, the one value every other site branches on (ADR-0022).
#
# $1 the osid to determine the os and mbr
# $2 the OS family from the server (windows|linux|macos|other), optional
determineOS() {
    local osid="$1"
    local family="$2"
    local fallback=""
    local label=""
    [[ -z $osid ]] && handleError "No os id passed (${FUNCNAME[0]})\n   Args Passed: $*"
    osClass=""
    # Ids 1-7 are frozen: they keep their own class and ignore the family.
    # Every other id takes its class from the family. The fallback is the
    # family FOS assumes for an id it knows, when the server sends none.
    case $osid in
        1)
            osClass="xp"
            osname="Windows XP"
            mbrfile="/usr/share/fog/mbr/xp.mbr"
            ;;
        2)
            osClass="vista"
            osname="Windows Vista"
            mbrfile="/usr/share/fog/mbr/vista.mbr"
            ;;
        3)
            osClass="win98"
            osname="Windows 98"
            mbrfile=""
            ;;
        4)
            osClass="winother"
            osname="Windows (Other)"
            mbrfile=""
            ;;
        5)
            osClass="win7"
            osname="Windows 7"
            mbrfile="/usr/share/fog/mbr/win7.mbr"
            defaultpart2start="206848s"
            ;;
        6)
            osClass="win7"
            osname="Windows 8"
            mbrfile="/usr/share/fog/mbr/win8.mbr"
            defaultpart2start="718848s"
            ;;
        7)
            osClass="win7"
            osname="Windows 8.1"
            mbrfile="/usr/share/fog/mbr/win8.mbr"
            defaultpart2start="718848s"
            ;;
        8)
            fallback="macos"
            osname="Apple Mac OS"
            mbrfile=""
            ;;
        9)
            fallback="windows"
            osname="Windows 10"
            mbrfile=""
            ;;
        10)
            fallback="windows"
            osname="Windows 11"
            mbrfile=""
            ;;
        11)
            fallback="windows"
            osname="Windows Server"
            mbrfile=""
            ;;
        50)
            fallback="linux"
            osname="Linux"
            mbrfile=""
            ;;
        51)
            fallback="linux"
            osname="Chromium OS"
            mbrfile=""
            ;;
        99)
            fallback="other"
            osname="Other OS"
            mbrfile=""
            ;;
        *)
            osname=""
            mbrfile=""
            ;;
    esac
    [[ -n $osClass ]] && return
    # A non-empty family from the server wins over the fallback.
    [[ -z $family ]] && family="$fallback"
    [[ -z $family ]] && handleError " * Invalid OS ID ($osid) (${FUNCNAME[0]})\n   Args Passed: $*"
    case $family in
        windows)
            osClass="winmodern"
            label="Windows"
            ;;
        linux)
            osClass="linux"
            label="Linux"
            ;;
        macos)
            osClass="mac"
            label="macOS"
            ;;
        other)
            osClass="other"
            label="Other OS"
            ;;
        *)
            handleError " * Invalid OS family ($family) for OS ID ($osid) (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    [[ -z $osname ]] && osname="$label (osid $osid)"
}
# Prints a number of seconds with units, for example "1 h 5 min" or "0 s".
#
# $1 the seconds to convert
sec2string() {
    local T="$1"
    [[ -z $T ]] && handleError "No string passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local d=$((T/60/60/24)) H=$((T/60/60%24)) i=$((T/60%60)) s=$((T%60))
    local text=""
    [[ $d -gt 0 ]] && text+=" $d d"
    [[ $H -gt 0 ]] && text+=" $H h"
    [[ $i -gt 0 ]] && text+=" $i min"
    [[ $s -gt 0 || -z $text ]] && text+=" $s s"
    printf '%s' "${text# }"
}
# One wait on a ##@WAIT hold (fogproject#2457): the server keeps a firmware-first
# task outside its firmware window or over its limit of running updates. Prints
# the server's text and how long the host has waited, sleeps 30 seconds, and adds
# 30 to the caller's wait counter. The caller prints the next "dots" label.
#
# $1 the check-in reply, which starts with ##@WAIT
# $2 the NAME of the caller's variable that counts the seconds waited
fwHold() {
    local reply="$1"
    echo "Waiting"
    debugPause
    echo -n " * ${reply#\#\#@WAIT } (waiting "
    sec2string "${!2}"
    echo ")"
    printf -v "$2" '%s' "$((${!2} + 30))"
    usleep 30000000
}
# Returns the disk based off the partition passed
#
# $1 is the partition to grab the disk from
getDiskFromPartition() {
    local part="$1"
    local israw="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ $israw -eq 1 ]]; then
        disk=$part
        return
    fi
    part=${part#/dev/}
    disk=$(readlink /sys/class/block/$part)
    disk=${disk%/*}
    disk=/dev/${disk##*/}
}
# Returns the number of the partition passed
#
# $1 is the partition to get the partition number for
getPartitionNumber() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    part_number=$(echo $part | grep -o '[0-9]*$')
}
# $1 is the partition to search for.
getPartitions() {
    local disk="$1"
    [[ -z $disk ]] && disk="$hd"
    [[ -z $disk ]] && handleError "No disk found (${FUNCNAME[0]})\n   Args Passed: $*"
    parts=$(lsblk -I 3,8,9,179,202,253,259 -lpno KNAME,TYPE $disk | awk '{if ($2 ~ /part/ || $2 ~ /md/) print $1}' | sort -V | uniq)
}
normalize() {
    local input="$*"

    # If no arguments, read from stdin
    if [[ $# -eq 0 ]]; then
        input=$(cat)
    fi

    echo $(trim "$input" | xargs | tr '[:upper:]' '[:lower:]')
}
resolve_path() {
    local input="$*"

    # If no arguments, read from stdin
    if [[ $# -eq 0 ]]; then
        input=$(cat)
    fi

    echo $(readlink -f "$input" 2>/dev/null || echo "$input")
}
# Assembles Intel firmware RAID (IMSM) arrays without mdraid=true
# (fogproject#2269). S99fog calls it when mdraid is not true or false.
#
# Only IMSM, and only when the platform has Intel RAID enabled. The BIOS
# creates an IMSM array and boots from it, so imaging one member disk breaks
# the array. Native Linux md stays behind mdraid=true: assembling it took
# member partitions away from a capture (forums topic 18202). The platform
# check keeps stale IMSM metadata on a machine switched to AHCI from being
# assembled. DDF is left out: it has no platform check, so stale metadata on
# a disk moved from another controller would assemble.
#
# --no-degraded: a degraded or incomplete volume stays stopped, and
# getHardDisk() then refuses its member disks.
assembleFirmwareRaid() {
    mdadm --detail-platform -e imsm >/dev/null 2>&1 || return 0
    local conf=/tmp/mdadm.imsm.conf
    # Keep the IMSM containers and the volumes inside them. mdadm prints a
    # container line before its volumes.
    mdadm --examine --scan 2>/dev/null | awk '
        / metadata=imsm/ {
            for (i = 1; i <= NF; i++) if ($i ~ /^UUID=/) imsm[substr($i, 6)] = 1
            print; next
        }
        {
            for (i = 1; i <= NF; i++)
                if ($i ~ /^container=/ && substr($i, 11) in imsm) { print; next }
        }' > "$conf"
    [[ -s $conf ]] || return 0
    dots "Assembling Intel RAID array"
    if mdadm --assemble --scan --no-degraded --config="$conf" >/dev/null 2>&1; then
        echo "Done"
    else
        echo "Failed"
    fi
}
# Show the kernel's current md state for each selected RAID data volume.
reportRaidState() {
    local phase=$1 disk md level state action progress completed line degraded warning tries
    shift
    for disk in "$@"; do
        md="/sys/block/${disk##*/}/md"
        [[ -d $md ]] || continue
        level=$(cat "$md/level" 2>/dev/null) || continue
        [[ $level == raid[0-9]* ]] || continue
        state=$(cat "$md/array_state" 2>/dev/null) || state=unknown
        # The kernel marks an array clean a moment after its last write, so a
        # good deploy reads active here. For an Intel volume that takes 4 to 8
        # seconds, and --wait-clean ends it early. It ignores a native array,
        # which needs about 0.2 seconds. A synchronization has its own line.
        if [[ $phase == "after deployment" && $state == @(active|active-idle|write-pending) &&
            $(cat "$md/sync_action" 2>/dev/null) != @(resync|recover|reshape|check|repair) ]]; then
            sync "$disk" 2>/dev/null
            mdadm --wait-clean "$disk" >/dev/null 2>&1
            for ((tries = 0; tries < 4; tries++)); do
                state=$(cat "$md/array_state" 2>/dev/null) || state=unknown
                [[ $state == @(active|active-idle|write-pending) ]] || break
                [[ $tries -eq 3 ]] || sleep 0.5
            done
        fi
        case $state in
            active|active-idle|write-pending) state=dirty ;;
            # Not written to since its start. mdadm leaves a clean Intel volume in
            # read-auto. A number in resync_start is a synchronization that waits.
            readonly|read-auto)
                state=clean
                [[ $(cat "$md/resync_start" 2>/dev/null) == [0-9]* ]] && state=dirty
                ;;
            '') state=unknown ;;
        esac
        action=$(cat "$md/sync_action" 2>/dev/null) || action=
        case $action in
            resync|recover|reshape|check|repair)
                state="synchronizing ($action)"
                completed=$(cat "$md/sync_completed" 2>/dev/null) || completed=
                progress=$(awk '$1 ~ /^[0-9]+$/ && $2 == "/" && $3 ~ /^[0-9]+$/ &&
                    NF == 3 && $3 > 0 && $1 <= $3 {printf "%d%%", 100 * $1 / $3}' <<< "$completed")
                if [[ -n $progress && $(cat "$md/sync_action" 2>/dev/null) == "$action" ]]; then
                    state="$state $progress"
                fi
                ;;
        esac
        line=" * RAID $phase for $disk: $state"
        printf '%s\n' "$line"
        if [[ $phase == "after deployment" ]]; then
            warning=
            degraded=$(cat "$md/degraded" 2>/dev/null) || degraded=
            if [[ $degraded =~ ^[1-9][0-9]*$ ]]; then
                warning=" * WARNING: RAID array $disk is degraded after deployment ($degraded missing or failed members)."
                printf '%s\n' "$warning"
            fi
            {
                printf '%s\n' "$line"
                if [[ -n $warning ]]; then printf '%s\n' "$warning"; fi
            } 2>/dev/null >> /tmp/fog-raid.log || :
        fi
    done
}
# Prints the member disks of an md array, one /dev name per line. A member can be
# a partition (sda1); it is printed as its whole disk (sda), each disk once.
#
# $1 is the array, /dev/md0. SYSFS_ROOT (default /sys) lets a test supply its
# own sysfs tree.
mdMembers() {
    local s p
    for s in "${SYSFS_ROOT:-/sys}"/block/"${1##*/}"/slaves/*; do
        [[ -e $s ]] || continue
        s="${s##*/}"
        p=$(lsblk -dno PKNAME "/dev/$s" 2>/dev/null | head -1)
        echo "/dev/${p:-$s}"
    done | awk '!seen[$0]++'
}
# Prints the md devices that hold the disk passed, one per line.
# A disk held by an md device is an array member, not an imaging target.
mdHolders() {
    local h
    for h in /sys/block/"${1##*/}"/holders/md*; do
        [[ -e $h ]] && echo "${h##*/}"
    done
}
# An external metadata volume names its container as /mdN/member, or
# -mdN/member when the metadata handler must leave the volume read-only.
# Only IMSM containers need this deploy check.
verifyRaidMdmon() {
    local disk metadata container pid mdmon
    for disk in "$@"; do
        metadata=$(cat "/sys/block/${disk##*/}/md/metadata_version" 2>/dev/null) || continue
        [[ $metadata =~ ^external:[/-](md[0-9]+)/[0-9]+$ ]] || continue
        container=${BASH_REMATCH[1]}
        # mdadm starts no mdmon for a RAID0 volume: it has no copy to repair.
        [[ $(cat "/sys/block/${disk##*/}/md/level" 2>/dev/null) == raid0 ]] && continue
        [[ $(cat "/sys/block/$container/md/metadata_version" 2>/dev/null) == external:imsm ]] || continue

        # Use the PID mdmon publishes for this container, like mdadm does.
        mdmon=$(type -P mdmon) || mdmon=
        pid=$(cat "/run/mdadm/$container.pid" 2>/dev/null) || pid=
        if [[ ! $pid =~ ^[1-9][0-9]{0,9}$ ||
              -z $mdmon || ! /proc/$pid/exe -ef $mdmon ]] || ! kill -0 "$pid" 2>/dev/null; then
            handleError "Cannot deploy to Intel IMSM RAID volume $disk: mdmon is not running for container /dev/$container. Imaging has not written to the target. Restart FOS and check the RAID assembly before retrying."
        fi
    done
}
# Prints the PCI address of each Intel controller in RAID mode (PCI class
# 0x0104, "RAID bus controller"), one per line. Intel RST "RAID On" and VMD
# both show this class.
intelRaidControllers() {
    local d
    for d in /sys/bus/pci/devices/*; do
        [[ -r $d/vendor && -r $d/class ]] || continue
        [[ $(<"$d/vendor") == 0x8086 && $(<"$d/class") == 0x0104* ]] && echo "${d##*/}"
    done
}
# Prints the hint a no-disk error appends, or nothing. An Intel controller
# in RAID mode can hide every disk behind it. A Precision 3640 in "RAID On"
# hid its NVMe (fogproject#2269). The BIOS fix is one setting away.
raidModeHint() {
    local raidctl
    raidctl=$(intelRaidControllers | xargs)
    [[ -z $raidctl ]] && return
    printf '%s' "\n   The Intel storage controller ($raidctl) is in RAID mode, which can hide the disks behind it.\n   Set the BIOS storage mode (on Dell: SATA Operation) to AHCI, then boot again."
}
# Matches each Host Primary Disk spec ($fdrive, comma separated) against a pool
# of disks. A spec matches a device by its path, size, WWN, serial or UUID. The
# first device that matches a spec wins and leaves the pool, so no disk is named
# twice (fogproject #743). A spec that matches nothing is warned about.
#
# Sets $matchedDisks (the matches, in spec order, one line of words),
# $unmatchedDisks (the rest of the pool, one disk per line), $unmatchedSpecs (the
# specs that matched nothing) and $missingSpecs (those of them that are not a second
# name for a disk that is named already). Returns 1 when no spec matched anything. The
# caller raises the error: getHardDisk() and getAllHardDisks() each do, with the
# same text.
#
# $1 is the pool, one disk per line. It also reads $fdrive (the specs) and
# $isdebug.
matchDiskSpecs() {
    local devs="$1" spec dev found_match=0 matched
    local spec_resolved spec_normalized size uuid serial wwn kv serial_raw wwn_raw
    matchedDisks=""
    unmatchedDisks=""
    unmatchedSpecs=""
    missingSpecs=""
    for spec in ${fdrive//,/ }; do
        spec_resolved=$(resolve_path "$spec")
        spec_normalized=$(normalize "$spec")
        matched=0

        for dev in $devs $matchedDisks; do
            size=$(blockdev --getsize64 "$dev" | normalize)
            uuid=$(blkid -s UUID -o value "$dev" 2>/dev/null | normalize)
            # Grab SERIAL and WWN safely (handles blanks and spacing)
            kv="$(lsblk -pdPno SERIAL,WWN "$dev" 2>/dev/null)" || kv=""
            serial_raw="$(sed -n 's/.*SERIAL="\([^"]*\)".*/\1/p' <<<"$kv")"
            wwn_raw="$(sed -n 's/.*WWN="\([^"]*\)".*/\1/p' <<<"$kv")"

            serial="$(normalize "$serial_raw")"
            wwn="$(normalize "$wwn_raw")"

            [[ -n $isdebug ]] && {
                echo "Comparing spec='$spec' (resolved: '$spec_resolved') with dev=$dev"
                echo "  size=$size serial=$serial wwn=$wwn uuid=$uuid"
            }
            if [[ "x$spec_resolved" == "x$dev" || \
                  "x$spec_normalized" == "x$size" || \
                  "x$spec_normalized" == "x$wwn" || \
                  "x$spec_normalized" == "x$serial" || \
                  "x$spec_normalized" == "x$uuid" ]]; then
                # A second name for a disk that is named already
                [[ " $matchedDisks " == *" $dev "* ]] && matched=2 && break
                [[ -n $isdebug ]] && echo "Matched spec '$spec' to device '$dev' (size=$size, serial=$serial, wwn=$wwn, uuid=$uuid)"
                matched=1
                found_match=1
                matchedDisks="$matchedDisks $dev"
                # Remove the matched dev from the pool. $devs is one
                # device per LINE, so match whole lines -- a space-padded
                # sed never matched, the device stayed in the pool, and
                # the "add unmatched devices" step appended it a
                # second time (fogproject #743: /dev/sda captured twice).
                devs="$(grep -vx -- "$dev" <<<"$devs")"
                break
            fi
        done

        [[ $matched -eq 0 ]] && missingSpecs="$missingSpecs $spec"
        [[ $matched -ne 1 ]] && unmatchedSpecs="$unmatchedSpecs $spec" && echo "WARNING: Drive spec '$spec' does not match any available device." >&2
    done
    unmatchedDisks="$devs"
    matchedDisks=$(echo "$matchedDisks" | xargs)
    [[ $found_match -eq 1 ]]
}
# All disks only. The disks after a name that is for no disk move up by one, and nobody
# sees the warning of matchDiskSpecs. So say it on the screen and in the task log.
warnDiskNames() {
    [[ -z $fdrive || -z $unmatchedSpecs ]] && return 0
    local text="The Host Primary Disk field of the host names ${unmatchedSpecs# }, but this computer has no such disk, or another name in the field is for the same disk. FOS does not use that name."
    echo " * Warning: $text"
    reportToServer warning "$text"
}
# Prints one field from a line that lsblk -P printed, for example
# lsblkValue WWN "$kv". Prints nothing when the field is empty or absent.
# Surrounding blanks are trimmed, so the same disk always gives the same text
# (fogproject#2419). $1 is the field name. $2 is the line.
lsblkValue() {
    trim "$(sed -n "s/.* $1=\"\([^\"]*\)\".*/\1/p" <<<" $2")"
}
# Prints the identity of a disk: its WWN, else its serial, else its path. The
# identity names one disk even when the device path changes between boots, so
# selectTargetDisk() and verifySelectedDisk() both use it (fogproject#2419).
# $1 is the device.
diskIdentity() {
    local kv id
    kv=$(lsblk -dPno WWN,SERIAL "$1" 2>/dev/null) || kv=""
    id=$(lsblkValue WWN "$kv")
    [[ -z $id ]] && id=$(lsblkValue SERIAL "$kv")
    echo "${id:-$1}"
}
# Lets the person at the client choose the disk to deploy to (fogproject#2419).
# The server sends diskselect=1 when the admin ticked "Choose the target disk
# at the client" on the deploy task: getHardDisk() then always shows the menu.
# It sends diskselect=multi from the iPXE Deploy Image paths: getHardDisk()
# then shows the menu only when two or more disks are in the pool and no Host
# Primary Disk is set (fos#270). Nothing is written to any disk or to the
# server here: the choice lives in memory for this boot only.
#
# Shows a numbered menu of the pool, reads the number (5 minute timeout) and
# asks for a typed "yes" when the disk is USB or removable. A timeout, a
# cancel, or three invalid answers stop the task before any write. The choice
# sets $fdrive to the disk's identity, so getHardDisk() resolves it with the
# same matchDiskSpecs() as Host Primary Disk. It also sets $diskselectid and
# $diskselectdev, which verifySelectedDisk() checks again before the first
# write.
#
# $1 is the pool, one device per line.
selectTargetDisk() {
    local pool="$1" dev n=0 choice tries=0 ext confirm
    local -a devlist=() extlist=()
    local size model serial wwn tran removed kv label
    echo
    echo "Select the target disk for this deploy"
    [[ -n $img ]] && echo "Image: $img"
    echo
    for dev in $pool; do
        n=$((n+1))
        kv=$(lsblk -dPno SIZE,MODEL,SERIAL,WWN,TRAN,RM "$dev" 2>/dev/null) || kv=""
        size=$(lsblkValue SIZE "$kv")
        model=$(lsblkValue MODEL "$kv")
        serial=$(lsblkValue SERIAL "$kv")
        wwn=$(lsblkValue WWN "$kv")
        tran=$(lsblkValue TRAN "$kv")
        removed=$(lsblkValue RM "$kv")
        ext=0
        label="${tran^^}"
        if [[ $tran == usb ]]; then
            ext=1
            label="External USB"
        elif [[ $removed == 1 ]]; then
            ext=1
            label="Removable"
        fi
        devlist[n]="$dev"
        extlist[n]="$ext"
        printf '  %d) %s  %s  %s  %s  %s\n' "$n" "$dev" "${size:--}" "${model:--}" "${serial:-${wwn:--}}" "${label:--}"
    done
    echo
    echo "WARNING: Everything on the selected disk will be erased."
    while :; do
        printf 'Type the number of the disk, or c to cancel (5 minute timeout): '
        if ! read -r -t 300 choice; then
            echo
            handleError "No target disk was selected (timeout)\n   No change was made to any disk."
        fi
        if [[ $choice == c || $choice == C ]]; then
            handleError "Target disk selection canceled\n   No change was made to any disk."
        fi
        # Digits only, no leading zero, within the menu. Anything else asks again.
        if [[ $choice =~ ^[1-9][0-9]*$ ]] && (( choice <= n )); then
            break
        fi
        tries=$((tries+1))
        if (( tries >= 3 )); then
            handleError "Invalid selection: '$choice'\n   No change was made to any disk."
        fi
        echo "Invalid selection: '$choice'"
    done
    dev="${devlist[choice]}"
    if [[ ${extlist[choice]} == 1 ]]; then
        printf 'This is an external/removable disk. Type yes to deploy to it: '
        if ! read -r -t 300 confirm || [[ $confirm != yes ]]; then
            echo
            handleError "Deploy to external disk not confirmed\n   No change was made to any disk."
        fi
    fi
    diskselectdev="$dev"
    diskselectid=$(diskIdentity "$dev")
    # In memory only. getHardDisk() resolves it with matchDiskSpecs().
    fdrive="$diskselectid"
    echo " * Target disk selected: $dev ($diskselectid)"
}
# Confirms, just before the first write, that the disk chosen with
# selectTargetDisk() is still the disk in $hd (fogproject#2419). A no-op when no
# disk was chosen. A device path can move if a disk drops out or a USB device
# enumerates late, so the WWN or serial is read again. $hd is the target.
verifySelectedDisk() {
    [[ -z $diskselectid ]] && return 0
    if [[ ! -b $hd ]] || [[ $(diskIdentity "$hd") != "$diskselectid" ]]; then
        handleError "The selected disk changed or disappeared before the deploy: expected $diskselectid on $diskselectdev\n   No change was made to any disk."
    fi
    echo " * Target disk confirmed: $hd ($diskselectid)"
}
# Gets the hard drive on the host
# Note: This function makes a best guess
getHardDisk() {
    hd=""
    disks=""

    # checkImageDisks has decided. A post-download script of a site can call this again
    if [[ $type == down && $imgType == mpa && -n $imageDisks ]]; then
        disks="$imageDisks"
        hd="${disks%% *}"
        return 0
    fi

    # Get valid devices (filter out 0B disks) once, keeping lsblk enumeration order
    local devs
    devs=$(lsblk -dpno KNAME,SIZE -I 3,8,9,179,202,253,259 | awk '$2 != "0B" && !seen[$1]++ { print $1 }')

    # USB and removable devices go to the back of the pool, and the automatic
    # choice below only considers them when nothing else is present. A USB
    # audio interface that exposes its driver files as a tiny disk enumerated
    # as /dev/sda ahead of the NVMe and was deployed to (fogproject #778).
    # Host Primary Disk still matches them by name, so a deliberate USB
    # target keeps working, and a machine whose only disk is USB or an SD
    # card still images.
    #
    # A whole disk held by an md array is a member, never a target. The
    # array's own md device is in the pool instead. Before this, the first
    # enumerated disk won even when it was a member (fogproject#2269).
    local internal="" removable="" held="" d holders
    for d in $devs; do
        holders=$(mdHolders "$d")
        if [[ -n $holders ]]; then
            [[ -n $isdebug ]] && echo "Skipping RAID member disk $d (held by $(xargs <<<"$holders"))"
            held="$held$d"$'\n'
            continue
        fi
        if isRemovableDisk "$d"; then
            removable="$removable$d"$'\n'
        else
            internal="$internal$d"$'\n'
        fi
    done
    # Members were skipped. A running array goes to the front of the internal
    # disks: S99fog assembles it after udev settles, so lsblk lists it after
    # every physical disk, and the first plain disk would win. No running
    # array means the volume did not start (degraded or incomplete). Then a
    # capture or a deploy stops, and never falls back to a member or to some
    # other disk, a USB stick included. Any other task (inventory,
    # registration, wipe) still gets a disk, the members if nothing else.
    if [[ -n $held ]]; then
        local arrays others
        arrays=$(grep '^/dev/md' <<<"$internal")
        others=$(grep -v '^/dev/md' <<<"$internal")
        if [[ -n $arrays ]]; then
            internal="$arrays"$'\n'
            [[ -n $others ]] && internal="$internal$others"$'\n'
        elif [[ $type == up || $type == down ]]; then
            handleError "These disks are members of a RAID array that is not running: $(xargs <<<"$held")\n   Repair the array in the BIOS RAID utility, or add the kernel argument mdraid=false to image the disks one at a time."
        elif [[ -z $internal ]]; then
            # Members before any USB stick, so a wipe never picks the stick.
            internal="$held"
        fi
    fi
    devs=$(printf '%s%s' "$internal" "$removable")
    # For checkHibernatedOtherDisks
    allDisks="$devs"
    local autodevs="$internal"
    [[ -z $autodevs ]] && autodevs="$devs"

    # The admin asked to choose the disk at the client (fogproject#2419). It
    # sets $fdrive, so the branch below resolves the choice. Once per boot:
    # getHardDisk() can run again, and $diskselectid is set after the first.
    # diskselect=1 always asks, and overrides Host Primary Disk. diskselect=multi
    # asks only when the pool holds two or more disks and no Host Primary Disk
    # is set; otherwise the automatic choice below runs (fos#270).
    if [[ $type == down && $imgType != mpa && -z $diskselectid ]]; then
        if [[ $diskselect == 1 ]] ||
           [[ $diskselect == multi && -z $fdrive && $(wc -w <<<"$devs") -ge 2 ]]; then
            selectTargetDisk "$devs"
        fi
    fi

    if [[ -n $fdrive ]]; then
        matchDiskSpecs "$devs" || handleError "Fatal: No valid drives found for 'Host Primary Disk'='$fdrive'.$(raidModeHint)"
        # Two disks can share a serial. The choice must resolve to the disk
        # the person picked, never to its twin (fogproject#2419).
        if [[ -n $diskselectid && ${matchedDisks%% *} != "$diskselectdev" ]]; then
            handleError "The selected disk could not be identified unambiguously\n   No change was made to any disk."
        fi
        disks=$(echo "$matchedDisks $unmatchedDisks" | xargs)   # add unmatched devices for completeness

    elif [[ "x$imgType" == "xmpa" ]]; then
        # Multi-disk image: keep enumeration order. For a deploy, checkImageDisks
        # decides which disk gets which disk of the image (ADR-0030).
        disks="$devs"
    else
        if [[ -n $largesize || -n $smallsize ]]; then
            # Kernel arguments largesize=1 / smallsize=1 pick the largest or
            # the smallest disk by capacity, for fleets where the target disk
            # sits at a different bus position on every machine but is
            # always the biggest or (fogproject #817) the smallest one.
            # Ties keep enumeration order.
            local order="-k1,1nr"
            [[ -n $smallsize ]] && order="-k1,1n"
            hd=$(
                for d in $autodevs; do
                    echo "$(blockdev --getsize64 "$d") $d"
                done | sort $order -k2,2 | head -1 | cut -d' ' -f2
            )
        else
            for d in $autodevs; do
                hd="$d"
                break
            done
        fi
        [[ -z $hd ]] && handleError "Could not determine a suitable disk automatically.$(raidModeHint)"
        disks="$hd"
    fi

    # Set primary hard disk
    hd=$(awk '{print $1}' <<< "$disks")
}

# Sets $disks to the disks a whole-host task works on, and $hd to the first one:
# the disks Host Primary Disk (fdrive) names, else every disk the pool holds.
# $1 is "logical" for the logical pool, and nothing for the physical one.
#
# With fdrive set, the named disks are matched against every disk lsblk lists
# (0B disks left out), md members and /dev/md* arrays included, with the matcher
# getHardDisk() uses (matchDiskSpecs). So fdrive overrides the pool rules below,
# with one exception: the physical pool replaces a named /dev/mdN with its member
# disks. No match raises the error getHardDisk() raises.
#
# Without fdrive it builds the candidate pool that getHardDisk() builds before it
# narrows to one disk: the same lsblk majors and 0B filter, internal disks first
# and USB or removable ones after. It does not apply largesize, smallsize or the
# single-disk choice. Without fdrive it never raises an error.
#
# Two pools, because the tasks need different things on a host with md software
# RAID:
#   physical  members in, /dev/md* out. SMART lives on the member disks, and an
#             md device always reads unknown. The Disk Diagnostics task and
#             fog.surfacetest (a surface scan of each physical disk) use it.
#   logical   /dev/md* arrays in and first, the member disks of a running array
#             out. fog.testdisk and fog.photorec use it, because they read the
#             partitions (getPartitions), and those are on the array.
# The logical pool differs from getHardDisk() on purpose, for a member whose
# array is not running. getHardDisk() then falls back to the members only when no
# other internal disk exists. This pool keeps every such member in, because a
# check task should check all the disks it can. The rest of the pool rules stay
# in step with getHardDisk().
getAllHardDisks() {
    if [[ -n ${fdrive:-} ]]; then
        local pool d m named=""
        pool=$(lsblk -dpno KNAME,SIZE -I 3,8,9,179,202,253,259 | awk '$2 != "0B" && !seen[$1]++ { print $1 }')
        matchDiskSpecs "$pool" || handleError "Fatal: No valid drives found for 'Host Primary Disk'='$fdrive'.$(raidModeHint)"
        for d in $matchedDisks; do
            if [[ $d == /dev/md* && ${1:-} != logical ]]; then
                named="$named $(mdMembers "$d" | xargs)"
            else
                named="$named $d"
            fi
        done
        # Each disk once, in the order named.
        disks=""
        for m in $named; do
            [[ " $disks " == *" $m "* ]] || disks="$disks $m"
        done
        disks=$(echo "$disks" | xargs)
        hd="${disks%% *}"
        return 0
    fi
    hd=""
    disks=""
    local devs d h internal="" removable="" arrays="" running
    devs=$(lsblk -dpno KNAME,SIZE -I 3,8,9,179,202,253,259 | awk '$2 != "0B" && !seen[$1]++ { print $1 }')
    for d in $devs; do
        if [[ $d == /dev/md* ]]; then
            [[ ${1:-} == logical ]] && arrays="$arrays$d"$'\n'
            continue
        fi
        if [[ ${1:-} == logical ]]; then
            # Out when a holder of this disk is a running array in the pool.
            running=""
            for h in $(mdHolders "$d"); do
                grep -qx "/dev/$h" <<< "$devs" && running=1
            done
            [[ -n $running ]] && continue
        fi
        if isRemovableDisk "$d"; then
            removable="$removable$d"$'\n'
        else
            internal="$internal$d"$'\n'
        fi
    done
    disks=$(printf '%s%s%s' "$arrays" "$internal" "$removable" | xargs)
    hd="${disks%% *}"
}
# Runs a command under coreutils timeout, so a disk that hangs smartctl or nvme
# cannot hang the caller. It sends TERM at the limit and KILL 2 seconds later,
# and the status is then 124 or 137. Without timeout the command runs unbounded.
#
# $1 is the limit in seconds, the rest is the command
diskTimeout() {
    local secs="$1"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout -k 2 "$secs" "$@"
    else
        "$@"
    fi
}
# The SMART verdict for one disk (fogproject#2354). It prints one word: passed,
# hot (NVMe, only the temperature bit set), failing or unknown. diskHealthCheck()
# and the Disk Diagnostics task both call it, so the two cannot disagree. Each
# call to smartctl or nvme is limited to 15 seconds; a call that hits the limit
# is unknown.
#
# SATA and SAS disks use smartctl. Its exit status is a bitmask. Bit 3 (8) is
# "disk failing" and bit 4 (16) is "a prefail attribute is at or below its
# threshold". Both mean the disk fails now. Bits 0-2 mean smartctl could not ask
# (no SMART, cannot open the device, command failed), which is common behind
# Intel RST/VMD or a RAID controller. That is "Unknown": it never blocks and
# raises no warning. Bits 5-7 are history, not a current failure, so they are ignored.
#
# NVMe disks do not use smartctl. It sets "disk failing" on any nonzero Critical
# Warning byte, and that includes bit 1, the temperature warning. A hot but
# healthy drive would block. So this reads the byte from `nvme smart-log`. The
# bits are 0 spare below threshold, 1 temperature, 2 reliability degraded,
# 3 media read-only, 4 volatile backup failed, 5 persistent memory region
# read-only. Bit 1 is ignored: it clears when the drive cools and says nothing
# about the media. Any other bit fails the disk. No value is "Unknown".
#
# $1 is the disk
diskHealthVerdict() {
    local disk="$1" rc cw
    if [[ $disk == /dev/nvme* ]]; then
        cw=$(diskTimeout 15 nvme smart-log "$disk" -o json 2>/dev/null | jq -r '.critical_warning | if type == "object" then .value else . end // empty' 2>/dev/null)
        if [[ ! $cw =~ ^[0-9]+$ ]]; then
            echo "unknown"
        elif ((cw & ~2)); then
            echo "failing"
        elif ((cw & 2)); then
            echo "hot"
        else
            echo "passed"
        fi
        return 0
    fi
    diskTimeout 15 smartctl -H "$disk" >/dev/null 2>&1
    rc=$?
    # The limit was hit. 124 and 137 would read as failing bits below.
    if ((rc == 124 || rc == 137)); then
        echo "unknown"
    elif ((rc & 24)); then
        echo "failing"
    elif ((rc & 7)); then
        echo "unknown"
    else
        echo "passed"
    fi
    return 0
}
# Percent-encodes $1 for a form body, byte by byte (jq's @uri works on UTF-8).
urlEncode() {
    jq -rn --arg v "$1" '$v | @uri' 2>/dev/null
}
# Reads the firmware of the devices fwupd knows about (fogproject#2457). It
# never writes to a device: get-devices only reads, and it works offline,
# because it reads only the metadata that is already on disk.
#
# Sets fwScan to the device list as compact JSON ({"Devices":[...]}), with each
# device's Releases when a metadata remote is enabled, and returns 0. When there
# is no list, sets fwScanWhy to one clause that says why and returns 1. Globals
# rather than output, as with callServer, because a caller needs both.
firmwareScan() {
    local rc
    fwScan=""
    fwScanWhy=""
    if ! command -v fwupdtool >/dev/null 2>&1; then
        fwScanWhy="this FOS build has no fwupdtool"
        return 1
    fi
    # --json prints the device list on stdout and most warnings on stderr.
    # Not all of them: on a machine without UEFI capsule support, fwupd 2.0.4
    # prints a "See https://github.com/fwupd/fwupd/wiki/PluginFlag:..." line
    # on stdout before the JSON. So jq reads from the first line that opens
    # the object. timeout stops a plugin that waits on a device that never
    # answers (exit 124).
    fwScan=$(timeout 90 fwupdtool get-devices --json 2>/tmp/fwupdtool.err)
    rc=$?
    if [[ $rc -eq 124 ]]; then
        fwScanWhy="fwupdtool did not finish in 90 seconds"
    elif [[ $rc -ne 0 ]]; then
        fwScanWhy="fwupdtool exited with status $rc: $(tail -n 1 /tmp/fwupdtool.err 2>/dev/null)"
    elif ! fwScan=$(printf '%s\n' "$fwScan" | sed -n '/^{/,$p' | jq -ce '.Devices | arrays | {Devices: .}' 2>/dev/null) || [[ -z $fwScan ]]; then
        # jq -c also drops the pretty-print whitespace, which keeps the POST body small.
        fwScanWhy="fwupdtool did not return a device list"
    fi
    [[ -z $fwScanWhy ]] && return 0
    fwScan=""
    return 1
}
# The scan-and-post of the Firmware Inventory task (fogproject#2457). The
# Firmware Update task runs it too, after its installs, so the server stores
# the new versions. It shows one line per device and sends the list to
# service/firmware.php. A scan or a post that fails prints one reason line; it
# never ends the task. Returns 1 when the scan failed.
#
# The whole scan, with Releases, is left in /tmp/fog.firmware.scan.json for the
# caller, and fwScanFile names it. When the scan failed, the file is absent and
# fwScanFile is empty. So a caller never reads an older scan as this one.
#
# The post drops every Releases key. With a metadata remote enabled, each
# device carries every release the metadata has for it. The server caps the
# body at 1 MiB (HostFirmware::MAX_BODY in fogproject). With no remote there
# are no Releases, and the post is unchanged.
firmwareScanPost() {
    local scanfile=/tmp/fog.firmware.scan.json
    local fw devcount
    fwScanFile=""
    rm -f "$scanfile"
    dots "Collecting firmware inventory"
    if ! firmwareScan; then
        echo "Skipped"
        debugPause
        echo " * No firmware inventory: $fwScanWhy"
        return 1
    fi
    echo "Done"
    debugPause
    printf '%s' "$fwScan" > "$scanfile" && fwScanFile=$scanfile
    fw=$(printf '%s' "$fwScan" | jq -c 'del(.Devices[].Releases)')
    # The summary lists only the devices the server can store: the server
    # skips a device with no Name or DeviceId (HostFirmware::parse() in
    # fogproject). fwupd also reports devices with neither, and listing them
    # here showed more devices than the host's Firmware tab. The post still
    # sends the whole list; the server decides what it keeps.
    devcount=$(printf '%s' "$fw" | jq -r '[.Devices[] | select(.Name and .DeviceId)] | length')
    echo
    echo "   +-----------------------------------------+"
    echo "   |           Firmware Inventory            |"
    echo "   +-----------------------------------------+"
    if [[ $devcount -eq 0 ]]; then
        echo "   No device reported firmware."
    else
        printf '%s' "$fw" | jq -r '.Devices[] | select(.Name and .DeviceId) | "\(.Name)\t\(.Version // "no version")"' | while IFS=$'\t' read -r devname devversion; do
            printf '   %-44s %s\n' "${devname//[[:cntrl:]]/}" "${devversion//[[:cntrl:]]/}"
        done
    fi
    echo
    if [[ ${fwmaintenance-} == availability && ${fwMaintenanceStatus-} == metadata-verified ]]; then
        firmwareOfferPost
    else
        dots "Sending firmware inventory"
        firmwareSend "$fw"
    fi
    return 0
}
# Sends the device list $1 (compact JSON) to service/firmware.php, with the
# report token (fogproject#2549) as a third field beside mac. firmwareScanPost
# and firmwareOfferPost both send through it, and one Firmware Update task posts
# twice with the same token. Prints Done, or Skipped and one reason line; a post
# that fails never ends the task. A 403 (no valid token) takes the same line.
firmwareSend() {
    if _firmwarePost "$1"; then
        echo "Done"
    else
        echo "Skipped"
        echo " * The server did not record the firmware inventory: ${serverReason:-the reply was \"${serverBody:0:60}\"}"
    fi
    debugPause
}
# Report a fresh read-only scan after Core prepared the deployment and FOS
# finished any firmware update or reboot. The caller still needs admission. When
# it returns 1, serverReason or else fwScanWhy says why.
firmwareVerificationPost() {
    local fw
    serverStatus=000
    # An earlier call can have left one, and it would hide the scan's reason.
    serverReason=""
    firmwareScan || return 1
    if ! fw=$(printf '%s' "$fwScan" | jq -ce 'del(.Devices[].Releases) | select(.Devices | length > 0)'); then
        fwScanWhy="fwupd found no device with firmware"
        return 1
    fi
    _firmwarePost "$fw" final && return 0
    fwScanWhy="the server's reply was \"${serverBody:0:60}\""
    return 1
}
# Post either the advisory inventory or a final deployment observation.
_firmwarePost() {
    local fwpost=/tmp/fog.firmware.post
    local expected='##'
    if [[ ${2:-} == final ]]; then
        expected='##@OBSERVED'
    fi
    # The body goes through a file, never an argument. Linux caps one
    # argument at 128 KB, and a host with many devices (a dock, Thunderbolt)
    # can pass that. urlEncode hands its value to jq as an argument, so it
    # would fail. jq -sR reads stdin instead, and curl reads "--data @file"
    # from the file. It holds a token, so only root may read it.
    rm -f "$fwpost"
    (umask 077; : > "$fwpost")
    {
        printf 'mac=%s&firmware=' "$(urlEncode "$mac")"
        printf '%s' "$1" | base64 -w0 | jq -sRj '@uri'
        if [[ -n ${fwmaintenance-} ]]; then
            firmwareMaintenanceProof
            [[ -z ${fwMaintenanceStatus-} ]] || printf '&maintenance_status=%s' "$fwMaintenanceStatus"
        else
            reportTokenField
        fi
        if [[ ${2:-} == final ]]; then
            printf '&firmware_verification=final'
        fi
    } > "$fwpost"
    # One attempt, no retry: callServer returns non-zero on a 404 (a server
    # without service/firmware.php) and on a network error, and neither stops
    # the task.
    callServer "${web}service/firmware.php" "@$fwpost" && [[ $serverBody == "$expected" ]]
}
# Sends the releases that fwupd offers, from the scan in $fwScan, before any
# install (fogproject#2457 phase 3). Each device keeps its fields and carries a
# Releases array of its is-upgrade releases, each trimmed to Version, FogCab (the
# basename of the first https location) and FogSha256 (the 64-hex Checksum,
# lowercased; "" when there is none, and the server drops that entry). Both come
# from the fogrel projection of fwupd-funcs.sh ($jqrelease), which fog.fwupdate
# sources too. The caller runs this only after the metadata loaded, so a device
# fwupd left no Releases key for, or gave a value that is not an array, gets [].
# A host with no release left then replaces its offer rows with none, instead of
# the server keeping stale ones. Run it before the installs: the end-of-task
# post (firmwareScanPost) deletes every Releases key.
firmwareOfferPost() {
    local fw
    fw=$(printf '%s' "$fwScan" | jq -c "$jqrelease"'.Devices |= map(.Releases = [if (.Releases | type) == "array" then .Releases[] else empty end | select(any(.Flags[]?; . == "is-upgrade")) | fogrel | {Version, FogCab: (.Url | split("/") | last), FogSha256: .Sha}])' 2>/dev/null) || return 0
    [[ -n $fw ]] || return 0
    dots "Sending offered firmware releases"
    firmwareSend "$fw"
    return 0
}

# The temporary firmware attempt uses the native fogtoken on every request.
# Printed as it is, not through urlEncode, which would show it in the arguments
# of jq. Only the 64 hex digits of a boot token are sent.
firmwareMaintenanceProof() {
    if [[ -n ${fwmaintenance-} && ${fogtoken-} =~ ^[0-9a-f]{64}$ ]]; then
        printf '&fogtoken=%s' "$fogtoken"
    fi
}
# Reads the detail fields of one disk from `smartctl -j -a` (fogproject#2354)
# and sets them in globals, because a caller needs all of them and a subshell
# would lose them. Everything is empty when smartctl cannot read the disk or the
# disk does not have the field. Values are plain: control characters are removed.
#
#   dh_disk dh_model dh_serial dh_firmware dh_wwn dh_protocol dh_sizebytes
#   dh_tempc dh_wearpct dh_mediaerrors dh_reallocated dh_pending dh_poweronhours
#
# The key names are the ones smartctl 7.x writes (ataprint.cpp, nvmeprint.cpp,
# scsiprint.cpp, smartctl.cpp in smartmontools). Wear is the NVMe
# percentage_used, or for ATA the "Percentage Used Endurance Indicator" of the
# device statistics log. An ATA vendor attribute (231, 233) is not read: its
# meaning is not the same on every drive.
#
# $1 is the disk
diskHealthDetail() {
    local disk="$1" json rc devstat="" naa oui wid
    local -a f=()
    dh_disk="$disk"
    dh_model="" dh_serial="" dh_firmware="" dh_wwn="" dh_protocol="" dh_sizebytes=""
    dh_tempc="" dh_wearpct="" dh_mediaerrors="" dh_reallocated="" dh_pending="" dh_poweronhours=""
    # Bounded: a disk that hangs smartctl must not hang a deploy. Each call is
    # limited to 15 seconds (diskTimeout).
    json=$(diskTimeout 15 smartctl -j -a "$disk" 2>/dev/null)
    rc=$?
    # 124 and 137: timeout gave up on smartctl, so whatever it printed is partial.
    ((rc == 124 || rc == 137)) && return 0
    # Bits 0 and 1: the command line was bad or the device could not be opened.
    ((rc & 3)) && return 0
    mapfile -t f < <(jq -r '
        def clean: if type == "string" then (explode | map(select(. >= 32 and . != 127)) | implode) else "" end;
        def num: if type == "number" and . >= 0 then (tostring | if (explode | all(. >= 48 and . <= 57)) then . else "" end) else "" end;
        def attr($id): ((.ata_smart_attributes.table // []) | map(select(.id == $id)) | first | .raw.value) | num;
        (.model_name | clean),
        (.serial_number | clean),
        (.firmware_version | clean),
        (.wwn.naa | num), (.wwn.oui | num), (.wwn.id | num),
        (.device.protocol | if . == "ATA" or . == "NVMe" or . == "SCSI" then . else "" end),
        ([.user_capacity.bytes, .nvme_total_capacity, .nvme_namespaces[0].size.bytes]
            | map(select(type == "number" and . > 0)) | first | num),
        (.temperature.current | num),
        (.power_on_time.hours | num),
        (.nvme_smart_health_information_log.percentage_used | num),
        (.nvme_smart_health_information_log.media_errors | num),
        attr(5),
        attr(197)' <<< "$json" 2>/dev/null)
    # The jq program above prints one value per line, in this order:
    #   f[0] model, f[1] serial, f[2] firmware, f[3] wwn naa, f[4] wwn oui,
    #   f[5] wwn id, f[6] protocol, f[7] size in bytes, f[8] temperature,
    #   f[9] power-on hours, f[10] NVMe percentage used, f[11] NVMe media errors,
    #   f[12] ATA attribute 5 raw, f[13] ATA attribute 197 raw.
    # An empty line is an empty field, so the indexes never shift.
    dh_model="${f[0]}" dh_serial="${f[1]}" dh_firmware="${f[2]}"
    naa="${f[3]}" oui="${f[4]}" wid="${f[5]}"
    if [[ -n $naa && -n $oui && -n $wid ]]; then
        dh_wwn=$(printf '%x.%06x.%09x' "$naa" "$oui" "$wid" 2>/dev/null)
    fi
    dh_protocol="${f[6]}" dh_sizebytes="${f[7]}" dh_tempc="${f[8]}" dh_poweronhours="${f[9]}"
    dh_wearpct="${f[10]}" dh_mediaerrors="${f[11]}" dh_reallocated="${f[12]}" dh_pending="${f[13]}"
    if [[ $dh_protocol == ATA && -z $dh_wearpct ]]; then
        devstat=$(diskTimeout 15 smartctl -j -l devstat "$disk" 2>/dev/null)
        dh_wearpct=$(jq -r '
            [.ata_device_statistics.pages[]?.table[]?
                | select(.name == "Percentage Used Endurance Indicator" and (.flags.valid // true) != false)
                | .value] | first
            | if type == "number" and . >= 0 then tostring else "" end' <<< "$devstat" 2>/dev/null)
    fi
    return 0
}
# Runs a short SMART self-test on one disk and prints one word: passed, failed,
# aborted, unsupported or timeout. It reads only: smartctl -t short writes
# nothing to the disk's data. Only ATA and NVMe are driven (the protocol that
# diskHealthDetail found); anything else is unsupported, because its self-test
# log has another shape.
#
# The wait is bounded. DISKDIAG_SELFTEST_CAP seconds (600) in steps of
# DISKDIAG_POLL_SECS (10), and every smartctl call is limited to 30 seconds.
#
# An NVMe disk is asked first whether it has the self-test command
# (nvme_optional_admin_commands.self_test, nvmeprint.cpp:281, the OACS bit 4). If
# not, the answer is unsupported and no test starts. An NVMe result counts only
# when it is new: the log keeps old results, so a log that is the same as before
# the start, with no "running" seen, is no result. The whole log is compared, not
# its newest entry: a test that passes twice in the same hour writes an entry
# identical to the last one, but the log still gains a line, or rotates one once
# it holds its 20 entries. Only a log of 20 identical entries cannot show a new
# one; that needs 20 short tests in one power-on hour. Three polls in a
# row with no readable result also end as unsupported, not as a ten minute wait.
#
# The result codes are from smartmontools, nvmeprint.cpp:711-720 (NVMe,
# self_test_result.value: 0 passed, 5-7 failed, 1-4 and 8-9 aborted) and
# ataprint.cpp:962-989 (ATA, high nibble of ata_smart_data.self_test.status.value:
# 0 passed, 1-3 aborted, 4-8 failed, 15 in progress). smartctl itself gives
# 1-3 no pass or fail (ataprint.cpp:984); 3 is "a fatal or unknown error", which
# does not say the disk is bad. A code outside those is aborted.
#
# $1 is the disk. $2 is its protocol, from diskHealthDetail
diskSelfTest() {
    local disk="$1" proto="$2"
    local cap="${DISKDIAG_SELFTEST_CAP:-600}" step="${DISKDIAG_POLL_SECS:-10}"
    local polls i sup before="null" seen=0 none=0
    local -a r=()
    [[ $proto == ATA || $proto == NVMe ]] || { echo "unsupported"; return 0; }
    [[ $step =~ ^[1-9][0-9]*$ ]] || step=10
    [[ $cap =~ ^[0-9]+$ ]] || cap=600
    if [[ $proto == NVMe ]]; then
        sup=$(diskTimeout 30 smartctl -j -c "$disk" 2>/dev/null | jq -r '.nvme_optional_admin_commands.self_test // false' 2>/dev/null)
        [[ $sup == true ]] || { echo "unsupported"; return 0; }
        before=$(diskTimeout 30 smartctl -j -l selftest "$disk" 2>/dev/null | jq -c '.nvme_self_test_log.table // null' 2>/dev/null)
        [[ -n $before ]] || before="null"
    fi
    diskTimeout 30 smartctl -t short "$disk" >/dev/null 2>&1
    # Bits 0-2: the command was refused or could not be sent. 124 is the limit.
    (($? & 7)) && { echo "unsupported"; return 0; }
    polls=$((cap / step))
    for ((i = 0; i < polls; i++)); do
        usleep $((step * 1000000))
        # Line 1 is the state, line 2 the whole NVMe log (null for ATA).
        mapfile -t r < <(diskTimeout 30 smartctl -j -c -l selftest "$disk" 2>/dev/null | jq -r '
            if (.nvme_self_test_log | type) == "object" then
                .nvme_self_test_log as $l | ($l.table[0] // null) as $e
                | ((if ($l.current_self_test_operation.value // 0) != 0 then "running"
                    elif ($e.self_test_result.value | type) == "number" then
                        ($e.self_test_result.value as $v
                         | if $v == 0 then "passed"
                           elif $v == 5 or $v == 6 or $v == 7 then "failed"
                           else "aborted" end)
                    else "none" end), ($l.table // null | tojson))
            elif (.ata_smart_data.self_test.status | type) == "object" then
                .ata_smart_data.self_test.status as $s
                | ((if ($s.remaining_percent | type) == "number" then "running"
                    elif ($s.value | type) == "number" then
                        (($s.value / 16 | floor) as $h
                         | if $h == 0 then "passed"
                           elif $h == 15 then "running"
                           elif $h >= 4 and $h <= 8 then "failed"
                           else "aborted" end)
                    else "none" end), "null")
            else ("none", "null") end' 2>/dev/null)
        case ${r[0]} in
            running) seen=1 none=0 ;;
            passed|failed|aborted)
                # An NVMe entry that is the old one is not this test's result.
                if [[ $proto == NVMe && $seen -eq 0 && ${r[1]} == "$before" ]]; then
                    let none+=1
                else
                    echo "${r[0]}"
                    return 0
                fi
                ;;
            *) let none+=1 ;;
        esac
        ((none >= 3)) && { echo "unsupported"; return 0; }
    done
    echo "timeout"
    return 0
}
# Sends one disk's record to service/diskhealth.php (fogproject#2354), one POST
# per disk. The detail comes from the dh_* globals when diskHealthDetail ran for
# this same disk, and is empty otherwise. This never stops the caller.
#
# The deploy and capture sources try once, and the POST has --max-time 5 (the
# same limit as reportToServer): a deploy or capture must not wait for a report.
# Worst case on the deploy or capture path, per disk: 17 s for the verdict
# (15 s limit plus 2 s to kill), 17 s for smartctl -j -a, 17 s more for the ATA
# statistics log, and 5 s for the POST, so
# 56 s for an ATA disk and 39 s for an NVMe disk. Normally it is under 2 s.
# The diagnostics source has no one waiting on it: --max-time 10 on each POST,
# and up to three tries, 2 s apart. A 404 (a server older than the endpoint)
# is never retried. A one-line note says what failed.
#
# $1 is the disk, $2 the source (deploy, capture or diagnostics), $3 the verdict
# (passed, hot, failing, unknown), $4 the self-test result, when there is one
reportDiskHealth() {
    local disk="$1" source="$2" verdict="$3" selftest="${4-}"
    # +x: see contentRefetch().
    local +x body=""
    local have_detail="" tries=0 maxtries=3 maxtime=10 raw="" status="" reply="" why=""
    [[ -z $web ]] && return 0
    [[ $source == deploy || $source == capture ]] && { maxtries=1; maxtime=5; }
    [[ ${dh_disk-} == "$disk" ]] && have_detail=1
    body="mac=$(urlEncode "$mac")"
    [[ -n ${fogtoken-} ]] && body+="&fogtoken=$(urlEncode "$fogtoken")"
    body+="&disk=$(urlEncode "$disk")&source=$(urlEncode "$source")&result=$(urlEncode "$verdict")"
    body+="&model=$(urlEncode "${have_detail:+$dh_model}")&serial=$(urlEncode "${have_detail:+$dh_serial}")"
    body+="&firmware=$(urlEncode "${have_detail:+$dh_firmware}")&wwn=$(urlEncode "${have_detail:+$dh_wwn}")"
    body+="&protocol=$(urlEncode "${have_detail:+$dh_protocol}")&sizebytes=${have_detail:+$dh_sizebytes}"
    body+="&tempc=${have_detail:+$dh_tempc}&wearpct=${have_detail:+$dh_wearpct}&mediaerrors=${have_detail:+$dh_mediaerrors}"
    body+="&reallocated=${have_detail:+$dh_reallocated}&pending=${have_detail:+$dh_pending}&poweronhours=${have_detail:+$dh_poweronhours}"
    body+="&selftest=$(urlEncode "$selftest")$(reportTokenField)"
    while ((tries < maxtries)); do
        # Not callServer: it sets no time limit on the request. The body holds the
        # tokens, so it goes in on stdin too.
        raw=$(printf '%s' "$body" | fog.curl -Ls --max-time "$maxtime" -w $'\n%{http_code}' --data-binary @- "${web}service/diskhealth.php" 2>/dev/null)
        status="${raw##*$'\n'}"
        reply="${raw%$'\n'*}"
        while [[ $reply == *$'\n' ]]; do reply="${reply%$'\n'}"; done
        [[ $reply == "##" ]] && return 0
        why="HTTP ${status:-000}, reply \"${reply:0:60}\""
        # A 404 will not change in two seconds. The server is older than the endpoint.
        [[ $status == 404 ]] && break
        let tries+=1
        ((tries < maxtries)) && usleep 2000000
    done
    echo " * Could not send the disk health record for $disk: $why"
    return 0
}

# Records the SMART health of the disks passed, before a deploy writes anything
# or a capture reads them (fogproject#2354). The rules for one disk are on diskHealthVerdict().
#
# It always runs, whatever diskcheck says. For every disk it reads the verdict
# and the detail (diskHealthDetail) and sends a record to
# service/diskhealth.php, Unknown and passed disks included. The source is
# capture when $type is up, and deploy otherwise. The record goes out before
# handleError or handleWarning, so a disk that blocks the deploy still has its
# record. A failed report never changes the outcome.
#
# The server sends diskcheck=warn or diskcheck=block on the kernel command line
# (FOG_DISK_HEALTH_CHECK). S40network exports every key=value pair, so nothing
# else reads it. Only on a deploy, and only for warn or block, do failing disks
# then warn (warn) or stop the deploy (block). Any other value, or none, is off:
# the disks are reported and nothing warns or blocks. A capture never warns and
# never blocks, whatever diskcheck says.
#
# $@ is one or more disks
diskHealthCheck() {
    local disk verdict failing="" source=deploy
    [[ ${type:-} == up ]] && source=capture
    for disk in "$@"; do
        dots "Checking disk health ($disk)"
        verdict=$(diskHealthVerdict "$disk")
        case $verdict in
            failing) echo "Failing"; failing="$failing $disk" ;;
            hot) echo "Passed (hot)" ;;
            passed) echo "Passed" ;;
            *) echo "Unknown" ;;
        esac
        # Reported before handleError below, so a blocked disk still has its record.
        diskHealthDetail "$disk"
        reportDiskHealth "$disk" "$source" "$verdict"
    done
    [[ -z $failing || $source == capture ]] && return 0
    case ${diskcheck:-} in
        warn|block) ;;
        *) return 0 ;;
    esac
    if [[ $diskcheck == block ]]; then
        handleError "Disk health check failed: SMART reports a failing disk:$failing\n   No change was made to the disk.\n   Replace the disk, or set FOG_DISK_HEALTH_CHECK to warn or off to deploy anyway (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    handleWarning "Disk health check: SMART reports a failing disk:$failing\n   Deploying anyway because FOG_DISK_HEALTH_CHECK is warn (${FUNCNAME[0]})"
}

# Prints a disk with its size and model, for a person: /dev/sda (465.8G, Model)
#
# $1 is the disk
diskLabel() {
    local kv=$(lsblk -dPno SIZE,MODEL "$1" 2>/dev/null)
    local model=$(lsblkValue MODEL "$kv")
    echo "$1 ($(lsblkValue SIZE "$kv")${model:+, $model})"
}
# Decides which disk of the computer gets which disk of an all disks image, before
# anything is written (ADR-0030). Sets disks, in the order of the image, and hd.
# It stops when that is not certain, or when a file that a disk needs is missing.
#
# Each internal disk is a possible target. In this order:
#   1. Host Primary Disk names disks: they are the first disks of the image.
#   2. The sizes to the byte, when they give each disk of the image that is left a disk.
#   3. The order, when there are as many possible targets as disks in the image. With
#      fewer, a warning names the disks of the image that are not deployed.
#   4. With more, it stops: a disk that is not in the image could be erased. So it
#      also stops when a name is for no disk then, or when a USB disk was meant.
# A disk that is too small stops the deploy. It never helps to choose: the disk that is
# large enough can be the one with the data of the user.
checkImageDisks() {
    local count=$(ls "$imagePath" 2>/dev/null | sed -n 's/^d\([0-9]\+\)[.p].*/\1/p' | sort -n | tail -n 1)
    local pool="" open="" possible="" internal="" named=0
    local target=() size=() need=() same=() i="" d=""
    [[ -z $count ]] && handleError "The image $img has no files of a disk in $imagePath. No change was made to any disk. (${FUNCNAME[0]})"
    for ((i = 1; i <= count; i++)); do
        size[i]=$(awk -F: '{gsub(/[[:space:]]/, "", $2); print $2}' "$imagePath/d$i.size" 2>/dev/null)
        need[i]=$(imageDiskNeed "$i")
        open="$open $i"
    done
    # The boot areas of an eMMC are not disks. A capture skips them too.
    for d in $disks; do
        [[ $d =~ mmcblk[0-9]+boot[0-9]+ ]] || pool="$pool $d"
    done
    # A USB or removable disk is a target only by name, or when there is no other
    # disk. getHardDisk has the same rule for one disk.
    for d in $pool; do
        isRemovableDisk "$d" || internal="$internal $d"
    done
    possible="${internal:-$pool}"
    if [[ -n $fdrive ]]; then
        # A named disk is a target too, also a USB disk. Each disk counts once
        [[ -n $missingSpecs && $(printf '%s\n' $possible $matchedDisks | sort -u | wc -l) -gt $count ]] && handleError "The Host Primary Disk field of the host names ${missingSpecs# }, but this computer has no such disk. It has more disks than the image $img, so FOS could erase a disk that is not in the image. No change was made to any disk. Correct the field, or empty it. (${FUNCNAME[0]})"
        # With no more disks than the image, each of them is written in any case
        warnDiskNames
        for d in $matchedDisks; do
            named=$((named + 1))
            [[ $named -gt $count ]] && break
            giveDisk "$named" "$d"
        done
    fi
    if allSameSize; then
        giveDisksBySize
    elif [[ $(wc -w <<< "$possible") -le $(wc -w <<< "$open") ]] && ! usbIsMeant; then
        for i in $open; do
            read -r d _ <<< "$possible"
            [[ -n $d ]] && giveDisk "$i" "$d"
        done
    else
        # Only for the list in the error
        giveDisksBySize
        imageDisksError
    fi
    [[ ${#target[@]} -eq 0 ]] && imageDisksError
    for ((i = 1; i <= ${#target[@]}; i++)); do
        diskFits "$i" "${target[i]}" || imageDisksError
    done
    checkImageDiskFiles
    # Each disk gets this check again at its own erase. For the second disk that is
    # too late: the first one is erased by then. Without a new table it does not count.
    for ((i = 1; i <= ${#target[@]}; i++)); do
        [[ $nombr -eq 1 ]] || validateImageSectorSize "${target[i]}" "$i" "$imagePath" check
    done
    [[ -n ${open// } ]] && fewerDisksWarning
    # For verifyImageDisks
    imageDiskIds=()
    for d in "${target[@]}"; do
        imageDiskIds[${#imageDiskIds[@]}]="$(diskIdentity "$d") $(blockdev --getsize64 "$d" 2>/dev/null)"
    done
    # For getHardDisk, also in a script that a post-download script starts
    export imageDisks="${target[*]}"
    [[ $disks == "$imageDisks" ]] && return 0
    disks="$imageDisks"
    hd="${target[1]}"
    echo " * Using Hard Disks: $disks"
}
# Confirms, just before the first write, that each disk that checkImageDisks chose
# is still the same one. A device path can move when a disk drops out.
verifyImageDisks() {
    local d=""
    local i=0
    for d in $disks; do
        [[ "$(diskIdentity "$d") $(blockdev --getsize64 "$d" 2>/dev/null)" == "${imageDiskIds[i]}" ]] || handleError "The disk $d changed or disappeared before the deploy: expected ${imageDiskIds[i]% *}\n   No change was made to any disk. Deploy again. (${FUNCNAME[0]})"
        i=$((i + 1))
    done
}
isRemovableDisk() {
    [[ $(lsblk -dPno TRAN,RM "$1" 2>/dev/null) == @(*'TRAN="usb"'*|*'RM="1"'*) ]]
}
# The next functions share the variables of checkImageDisks
#
# Gives each disk of the image a possible target of the same size, when the image
# and the computer have the same number of disks of that size. The order decides
# within one size.
giveDisksBySize() {
    local i=""
    for i in $open; do
        findSameSize "$i" && giveDisk "$i" "${same[0]}"
    done
}
# Whether giveDisksBySize would give each disk of the image that is left a disk
allSameSize() {
    local i=""
    for i in $open; do
        findSameSize "$i" || return 1
    done
}
# Sets same to the possible targets with the size of a disk of the image. Returns 1
# when there are not as many as disks of that size are left in the image.
#
# $1 is the disk number
findSameSize() {
    local other=""
    local group=0
    same=($(disksOfSize "$1" "$possible"))
    for other in $open; do
        [[ ${size[other]} == "${size[$1]}" ]] && group=$((group + 1))
    done
    [[ ${#same[@]} -eq $group ]]
}
# Prints the disks of a list that have the size of a disk of the image
#
# $1 is the disk number
# $2 is the list
disksOfSize() {
    local d=""
    for d in $2; do
        [[ -n ${size[$1]} && $(blockdev --getsize64 "$d" 2>/dev/null) == "${size[$1]}" ]] && echo "$d"
    done
}
# Whether an internal disk would get, by order, a disk of the image that was meant for
# a USB disk: the image can be of that USB disk, and the internal disk full of data.
usbIsMeant() {
    local i="" d="" rest="$possible" seen="" fewer=""
    if [[ $(wc -w <<< "$possible") -lt $(wc -w <<< "$open") ]]; then
        # Here FOS always went by order, unless each disk of the image had just one
        # match by size, USB disks included
        [[ -n $fdrive ]] && return 1
        for i in $open; do
            [[ $(disksOfSize "$i" "$pool" | wc -l) -eq 1 && " $seen " != *" ${size[i]} "* ]] || return 1
            seen="$seen ${size[i]}"
        done
        fewer=1
    fi
    for i in $open; do
        read -r d rest <<< "$rest"
        [[ -z $d ]] && return 1
        [[ -n $(disksOfSize "$i" "$d") ]] && continue
        [[ -n $fewer ]] && return 0
        for d in $(disksOfSize "$i" "$pool"); do
            [[ " $possible " == *" $d "* ]] || return 0
        done
    done
    return 1
}
# diskFits <disk number of the image> <disk of the computer>. A size that cannot be
# read is no reason to refuse.
diskFits() {
    local bytes=$(blockdev --getsize64 "$2" 2>/dev/null)
    [[ -z $bytes || $bytes == "${size[$1]}" || $bytes -ge ${need[$1]} ]]
}
# giveDisk <disk number of the image> <disk of the computer>
giveDisk() {
    target[$1]="$2"
    open=$(dropWord "$1" "$open")
    pool=$(dropWord "$2" "$pool")
    possible=$(dropWord "$2" "$possible")
}
# Says which disks of the image are not deployed. The deploy goes on.
fewerDisksWarning() {
    local text="This computer has fewer disks than the image $img. Not deployed:"
    local usb=""
    for i in $open; do
        text="$text disk $i ($(imageDiskSize "$i")),"
    done
    text="${text%,}."
    for d in $pool; do
        usb="$usb $(diskLabel "$d"),"
    done
    [[ -n $usb ]] && text="$text FOS does not write to a USB or removable disk by itself:${usb%,}. To deploy to it, name the disks in the Host Primary Disk field of the host, in the order of the image and with commas between them."
    echo " * Warning: $text"
    reportToServer warning "$text"
}
# $1 is the disk number of the image
imageDiskSize() {
    numfmt --to=iec --round=nearest --format=%.1f "${size[$1]}" 2>/dev/null || echo "size not known"
}
# Prints a list of words without one of them
#
# $1 is the word
# $2 is the list
dropWord() {
    local word=""
    for word in $2; do
        [[ $word == "$1" ]] || echo -n "$word "
    done
}
# Prints how many bytes a disk must have so that a disk of the image can go to it.
# With less, the deploy always fails, or loses a partition. 0 when that is not known.
#   GPT  sgdisk refuses a table when the last partition ends behind the last usable
#        sector, which it sets to the size of the disk less first-lba. It does not
#        check that on a disk of the old size, so see diskFits.
#   MBR  the kernel cuts a partition at the end of the disk, and what is on it can
#        still fit. A partition that starts behind the end does not exist.
#
# $1 is the disk number
# $2 is a file with the table, when it is not the original one
imageDiskNeed() {
    local sfdiskoriginalpartitionfilename=""
    local files=""
    sfdiskPartitionFileName "$imagePath" "$1"
    [[ -n $2 ]] && sfdiskoriginalpartitionfilename="$2"
    # Without a new table, the partitions on the disk decide. Without its own MBR
    # file, the disk gets the default one of FOS.
    if [[ $nombr -eq 1 || ! -r $sfdiskoriginalpartitionfilename || ! -f $imagePath/d$1.mbr ]]; then
        echo 0
        return
    fi
    [[ $imgPartitionType == mbr ]] || files=$(ls "$imagePath" | sed -n "s/^d$1p\([0-9]\+\)\.\(img\|lvm\).*/\1/p" | xargs)
    awk -F'[=, ]+' -v files=" $files " -v known="${size[$1]}" '
        /^sector-size:/ { sector = $2 }
        /^first-lba:/ { first = $2 }
        /^label: gpt/ { gpt = 1 }
        /start=/ {
            part = $1
            sub(/.*[^0-9]/, "", part)
            for (i = 1; i < NF; i++) {
                if ($i == "start") start = $(i + 1)
                if ($i == "size" && start + $(i + 1) > end) end = start + $(i + 1)
            }
            if (index(files, " " part " ") && start + 1 > last) last = start + 1
        }
        END {
            if (gpt) last = end + (known && first ? first - 1 : 0)
            printf "%.0f\n", last * (sector ? sector : 512)
        }
    ' "$sfdiskoriginalpartitionfilename"
}
# Stops when an image of one disk does not fit on $hd, before anything is written
# (fos#340). It runs the steps of the deploy without the disk: see imageFits.
#
# It never stops a deploy that can work. When the size of the disk is not known, or the
# image is of an old format, the deploy goes on. Without the sector size of the disk
# validateImageSectorSize stops it. A raw image needs no check: partclone compares the
# sizes before it writes.
#
# It warns when a disk has little free space for Windows, and the deploy goes on.
#
# Sets smallerGPT, the file that restorePartitionTablesAndBootLoaders restores in place of
# d1.mbr when the disk needs smaller LVM partitions (fos#342), or empties it.
checkImageFits() {
    smallerGPT=""
    [[ $nombr -eq 1 || ! -f $imagePath/d1.mbr ]] && return 0
    # The old formats have these files, and a layout of their own
    [[ -f $imagePath/$img || -f $imagePath/sys.img.000 ]] && return 0
    local sfdiskoriginalpartitionfilename=""
    local sfdiskminimumpartitionfilename=""
    local table_type=""
    local size=() table="" need=0 needs="" last=128
    local smaller="" smallerNeed=0
    local bytes=0 sector="" low=0 high=0 middle=0 lost="" text="" files="" room=""
    sfdiskPartitionFileName "$imagePath" 1
    sfdiskMinimumPartitionFileName "$imagePath" 1
    [[ -r $sfdiskoriginalpartitionfilename ]] || return 0
    case $imgType in
        [Nn])
            # preparePartitions writes no table for another class
            [[ -r $sfdiskminimumpartitionfilename && $osClass == @(xp|vista|win7|winmodern|winother|linux) ]] || return 0
            ;;
        mps)
            ;;
        *)
            return 0
            ;;
    esac
    validateImageSectorSize "$hd" 1 "$imagePath" check
    bytes=$(blockdev --getsize64 "$hd" 2>/dev/null)
    [[ $bytes =~ ^[1-9][0-9]*$ ]] || return 0
    # An NVMe disk gets the sector size of the image before its table
    sector=$(imageSectorSize "$imagePath" 1)
    [[ -n $sector ]] || sector=$(blockdev --getss "$hd" 2>/dev/null)
    [[ -n $sector ]] || sector=512
    getDesiredPartitionTableType "$imagePath" 1
    if [[ $table_type == GPT ]]; then
        # sgdisk restores d1.mbr. In a resizable image it has the smaller partitions, but
        # an LVM one at its old size: applyLVMMinimumSizes changes only the minimum table
        table=$(gptBackupTable "$imagePath/d1.mbr")
        size[1]=$(awk '$1 == "old-size:" { print $2 }' <<< "$table")
        need=$(imageDiskNeed 1 <(echo "$table"))
        if [[ $imgType == [Nn] ]]; then
            smaller=$(smallerLVMTable)
            smallerNeed=$(imageDiskNeed 1 <(echo "$smaller"))
        fi
    elif [[ $imgType == mps ]]; then
        # sfdisk writes no table that is larger than the disk. Then the disk has only d1.mbr,
        # and the EBR of the extended partition, with the first logical partition. An older
        # install can have left the next EBRs on the disk, so no one knows about the others
        last=4
        [[ $imgPartitionType == all ]] && ls "$imagePath"/d1p[1-4].ebr >/dev/null 2>&1 && last=5
        # The deploy of an encrypted partition fails when the disk does not have it
        grep -qs '^LUKSFORMAT' "$imagePath"/d1p*.lvm && need=$(imageDiskNeed 1)
    fi
    if [[ $imgPartitionType != mbr ]]; then
        files=$(imagePartNumbers | xargs)
        needs=$(imagePartNeeds)
    fi
    if imageFits "$bytes"; then
        if needsSmallerGPT "$bytes"; then
            smallerGPT="/tmp/d1.smaller.mbr"
            writeSmallerGPT || handleError "Could not make a partition table with smaller LVM partitions for the disk $hd. No disk was erased. (${FUNCNAME[0]})"
        fi
        lost=$(lostParts "$bytes")
        text="The disk $hd is too small for all partitions of the image $img.$lost"
        if [[ -z $lost ]]; then
            # Windows makes hiberfil.sys (40% of the memory) and its page file again at its
            # first start. It did not start on a disk with only the room of the image
            [[ $imgType == [Nn] && $imgPartitionType == all && $osClass == @(vista|win7|winmodern|winother) ]] || return 0
            # Windows ran with the captured sizes, also when its partition was not made smaller
            [[ $bytes -ge $(imageDiskNeed 1) ]] && return 0
            room=$(awk '/^MemTotal:/ { printf "%.0f", $2 * 512; exit }' /proc/meminfo)
            [[ $room =~ ^[1-9][0-9]*$ ]] || return 0
            [[ $bytes -gt $room ]] && imageFits $((bytes - room)) && return 0
            text="The disk $hd is only just large enough for the image $img. Windows needs about $((room / 1048576)) MiB of free space for its page file and its hibernation file, and may not start. Use a larger disk if it does not."
        fi
        echo " * Warning: $text"
        reportToServer warning "$text"
        return 0
    fi
    # The smallest disk that fits, with all partitions, in MiB. None: the size is not the
    # problem
    low=$((bytes / 1048576))
    high=$((low + 1))
    until imageFits $((high * 1048576)) && [[ -z $(lostParts $((high * 1048576))) ]]; do
        high=$((high * 2))
        [[ $high -gt 1073741824 ]] && return 0
    done
    while [[ $((high - low)) -gt 1 ]]; do
        middle=$(((low + high) / 2))
        imageFits $((middle * 1048576)) && [[ -z $(lostParts $((middle * 1048576))) ]] && high=$middle || low=$middle
    done
    # Resizable: the files fit on that size with little room. Windows makes its page file and
    # hiberfil.sys again at its first start, and did not start on a disk of exactly that size
    [[ $imgType == [Nn] ]] && text=" The operating system needs free space on top of that to start."
    handleError "The disk $hd is too small for the image. It has $((bytes / 1048576)) MiB, and the image needs at least $high MiB.$text Use a larger disk. No disk was erased. (${FUNCNAME[0]})"
}
# The next functions share the variables of checkImageFits
#
# Whether the deploy of the image can work on a disk of a size. The steps are:
#   1. The table of the image goes on the disk. GPT: sgdisk refuses it when the disk is
#      too small, also with the smaller LVM partitions of needsSmallerGPT. MBR: see
#      lostParts. A resizable MBR image gets its table in step 2.
#   2. Resizable: the partitions are fitted to the disk (fillDiskWithPartitions).
#   3. partclone refuses a partition that is smaller than the one that it captured. The
#      kernel cuts an MBR partition at the end of the disk. FOS writes nothing to an
#      extended partition: an old image can have a file for it.
#   4. A deploy that restores no partition is an error.
#
# $1 is the size in bytes
imageFits() {
    local made=""
    [[ $1 -ge $need || $1 == "${size[1]}" ]] || needsSmallerGPT "$1" || return 1
    if [[ $imgType == mps && $table_type == GPT ]]; then
        # Not d1.partitions: it has the old sizes when the image was Resizable at the capture
        made="$table"
    else
        made=$(deployTable "$hd" 1 "$1") || return 1
    fi
    awk -F'[=, ]+' -v needs="$needs" -v sector="$sector" -v sectors="$(($1 / sector))" -v type="$imgType" -v last="$last" -v files=" $files " '
        BEGIN {
            none = files ~ /[0-9]/
            count = split(needs, list, /[ :\n]+/)
            for (i = 1; i < count; i += 2) least[list[i]] = list[i + 1]
        }
        /start=/ {
            # The name of a partition can have any word in it
            sub(/, name=.*/, "")
            part = $1
            sub(/.*[^0-9]/, "", part)
            kind = ""
            for (i = 1; i < NF; i++) {
                if ($i == "start") start = $(i + 1)
                if ($i == "size") end = start + $(i + 1)
                if ($i == "type") kind = $(i + 1)
            }
            restored = index(files, " " part " ")
            # It can be anywhere in the extended partition, see last
            if (extended && restored && part + 0 > last) none = 0
            if (start >= sectors) {
                if (type != "mps") small = 1
                next
            }
            if (end > sectors) end = sectors
            if (kind == "5" || kind == "f" || kind == "85") {
                extended = 1
                next
            }
            if (restored) none = 0
            if (part + 0 > last) next
            if (part in least && (end - start) * sector < least[part]) small = 1
        }
        END { exit small || none }' <<< "$made"
}
# Whether a disk is too small for the GPT in d1.mbr, and large enough for the one with the
# smaller LVM partitions
#
# $1 is the size in bytes
needsSmallerGPT() {
    [[ $1 -lt $need && $1 != "${size[1]}" && $smallerNeed -gt 0 && $1 -ge $smallerNeed ]]
}
# Prints $table, in which each LVM partition has the size of the minimum table when that is
# smaller. A LUKS partition, and one without a sidecar, keep their size.
smallerLVMTable() {
    local number="" lvm=""
    for number in $(imagePartNumbers); do
        [[ $(head -n 1 "$imagePath/d1p$number.lvm" 2>/dev/null) == LVMFORMAT* ]] && lvm="$lvm $number"
    done
    awk -F'[=, ]+' -v lvm="$lvm " '
        /start=/ {
            text = $0
            # The name of a partition can have any word in it
            sub(/, name=.*/, "")
            part = $1
            sub(/.*[^0-9]/, "", part)
            for (i = 1; i < NF; i++) if ($i == "size") sectors = $(i + 1) + 0
            $0 = text
            if (FILENAME == ARGV[1]) least[part] = sectors
            else if (index(lvm, " " part " ") && least[part] > 0 && least[part] < sectors) sub(/size=.*/, "size=" least[part])
        }
        FILENAME != ARGV[1]
    ' "$sfdiskminimumpartitionfilename" <(echo "$table")
}
# Writes $smallerGPT: d1.mbr with the partition sizes of $smaller. For the layout, see
# gptBackupTable. The rest of the file stays as it is. Not with sgdisk: in a file it knows
# only sectors of 512 bytes, and these are only numbers of sectors.
writeSmallerGPT() {
    local part="" start="" sectors="" entries="" sum="" header="" length="" own=""
    cp "$imagePath/d1.mbr" "$smallerGPT" || return 1
    while read -r part start sectors; do
        writeNumber "$smallerGPT" $((1536 + (part - 1) * 128 + 40)) 8 $((start + sectors - 1)) || return 1
    done < <(sed -n 's#^/dev/sda\([0-9]*\) : start=\([0-9]*\), size=\([0-9]*\)$#\1 \2 \3#p' <<< "$smaller")
    entries=$(od -An -tu4 -j592 -N4 "$smallerGPT")
    sum=$(tail -c +1537 "$smallerGPT" | head -c $((entries * 128)) | crcNumber)
    [[ -n $sum ]] || return 1
    # The header and its copy have the checksum of the entries, and one of their own, which
    # counts as 0 in it
    for header in 512 1024; do
        writeNumber "$smallerGPT" $((header + 88)) 4 "$sum" && writeNumber "$smallerGPT" $((header + 16)) 4 0 || return 1
        length=$(od -An -tu4 -j$((header + 12)) -N4 "$smallerGPT")
        own=$(tail -c +$((header + 1)) "$smallerGPT" | head -c $((length)) | crcNumber)
        [[ -n $own ]] && writeNumber "$smallerGPT" $((header + 16)) 4 "$own" || return 1
    done
    [[ $(gptBackupTable "$smallerGPT") == "$smaller" ]]
}
# Prints the CRC32 of stdin as a number. gzip has it in the last 8 bytes of its output
crcNumber() {
    gzip -c | tail -c 8 | od -An -tu4 -N4
}
# Writes a number into a file, the lowest byte first
#
# $1 is the file
# $2 is the offset
# $3 is how many bytes it has
# $4 is the number
writeNumber() {
    local text="" byte="" i=0
    for ((i = 0; i < $3; i++)); do
        printf -v byte '\\x%02x' $(($4 >> 8 * i & 255))
        text="$text$byte"
    done
    printf '%b' "$text" | dd of="$1" bs=1 seek="$2" conv=notrunc >/dev/null 2>&1
    return ${PIPESTATUS[1]}
}
# Prints a sentence with the partitions that a disk does not get because it is too small,
# and one with those that it perhaps does not get, see last. The deploy goes on without
# them. Only an MBR image that is not resizable can lose one: the kernel leaves out a
# partition that starts behind the end of the disk.
#
# $1 is the size in bytes
lostParts() {
    [[ $imgType == mps && $table_type == MBR ]] || return 0
    awk -F'[=, ]+' -v sectors="$(($1 / sector))" -v last="$last" '
        /start=/ {
            part = $1
            sub(/.*[^0-9]/, "", part)
            for (i = 1; i < NF; i++) {
                if ($i == "start") start = $(i + 1)
                if ($i == "size" && start + $(i + 1) > sectors) cut = 1
                if ($i == "type" && $(i + 1) ~ /^(5|f|85)$/ && start < sectors) extended = 1
            }
            parts[++count] = part
            behind[count] = start >= sectors
        }
        END {
            for (i = 1; i <= count; i++) {
                if (cut && extended && parts[i] + 0 > last) perhaps = perhaps ", partition " parts[i]
                else if (behind[i]) lost = lost ", partition " parts[i]
            }
            if (lost) printf " These will not exist on it: %s.", substr(lost, 3)
            if (perhaps) printf " These may not exist on it: %s.", substr(perhaps, 3)
        }' "$sfdiskoriginalpartitionfilename"
}
# Prints the partition table that a deploy makes on a disk. Returns non-zero when the
# partitions do not fit. Reads only.
#
# $1 is the disk
# $2 is the disk number of the image
# $3 is the size of the disk in bytes, when it is not the real one
deployTable() {
    local disk="$1" # processSfdisk reads it
    local bytes="$3"
    local sector="" fixed="" fixed_size_file=""
    local sfdiskminimumpartitionfilename=""
    local sfdiskoriginalpartitionfilename=""
    sfdiskOriginalPartitionFileName "$imagePath" "$2"
    if [[ $imgType != [Nn] ]]; then
        cat "$sfdiskoriginalpartitionfilename" 2>/dev/null
        return
    fi
    [[ -n $bytes ]] || bytes=$(blockdev --getsize64 "$disk")
    sector=$(imageSectorSize "$imagePath" "$2")
    # The same choice of files as in fillDiskWithPartitions, which runs after the erase
    fixedSizePartitionsFileName "$imagePath" "$2"
    [[ -r $fixed_size_file ]] && fixed=$(tr -d '\0' < "$fixed_size_file")
    sfdiskMinimumPartitionFileName "$imagePath" "$2"
    [[ -r $sfdiskminimumpartitionfilename ]] || sfdiskminimumpartitionfilename="$sfdiskoriginalpartitionfilename"
    (
        # processSfdisk asks for the disk as it is after the erase. An NVMe disk can get
        # the sector size of the image then
        blockdev() {
            case $1 in
                --getsz) echo $((bytes / 512)) ;;
                --getss) echo "${sector:-$(command blockdev "$@")}" ;;
                *) command blockdev "$@" ;;
            esac
        }
        processSfdisk "$sfdiskminimumpartitionfilename" filldisk "$disk" "$((bytes / 512))" "$fixed" "$sfdiskoriginalpartitionfilename"
    )
}
# Prints the GPT in d1.mbr as sfdisk does, and the size of the captured disk. The file has
# the MBR, the header and its copy, a sector of 512 bytes each, and then the entries of 128
# bytes. An entry without a type is not in use, whatever else it has. It prints nothing for
# another kind of file, so that the need is 0.
#
# $1 is d1.mbr, or its copy
gptBackupTable() {
    od -An -v -tu8 -w8 -j512 "$1" | awk -v sector="$sector" '
        NR == 5 { old = $1 + 1 }
        NR == 6 { first = $1 }
        # The number of entries and the size of one, 4 bytes each
        NR == 11 { count = $1 % 2 ^ 32; if (int($1 / 2 ^ 32) != 128) exit }
        NR > 11 && NR > 128 + count * 16 { exit }
        NR > 128 {
            word = (NR - 129) % 16
            if (word == 0) used = $1 != 0
            if (word == 1 && $1 != 0) used = 1
            if (word == 4) start = $1
            if (word == 5 && used) parts = parts sprintf("/dev/sda%d : start=%.0f, size=%.0f\n", (NR - 129) / 16 + 1, start, $1 + 1 - start)
        }
        END {
            if (parts) printf "label: gpt\nold-size: %.0f\nsector-size: %d\nfirst-lba: %.0f\n%s", old * sector, sector, first, parts
        }'
}
# Prints the numbers of the partitions that the image has a file for
imagePartNumbers() {
    ls "$imagePath" | sed -n 's/^d1p\([0-9]\+\)\.\(img\|lvm\).*/\1/p' | sort -un
}
# Prints <partition number>:<bytes> for each partition of the image whose smallest size
# is known: from the sidecar of LVM, or from the header of partclone. A partition that is
# not in the list has no known size.
imagePartNeeds() {
    local number="" bytes="" split="" begin=$SECONDS left=0
    local files=() reader=()
    # As in writeImage. Partimage has no such header
    case ${imgLegacy:-$imgFormat} in
        5|6) reader=(zstdmt -dc) ;;
        3|4) reader=(cat) ;;
        0|2) reader=(pigz -dc) ;;
    esac
    # As in restorePartition, which decides on the files
    [[ $imgFormat -eq 6 || $imgFormat -eq 4 || $imgFormat -eq 2 ]] && split='*'
    for number in $(imagePartNumbers); do
        bytes=""
        # The nodes have 10 seconds for all partitions together
        left=$((10 - SECONDS + begin))
        [[ $left -gt 0 ]] || ! contentOn || reader=()
        files=("$imagePath/d1p$number.img"$split)
        if [[ -r $imagePath/d1p$number.lvm ]]; then
            [[ $(head -n 1 "$imagePath/d1p$number.lvm") == LVMFORMAT* ]] && bytes=$(lvmMinSectors "$imagePath/d1p$number.lvm")
            [[ -n $bytes ]] && bytes=$((bytes * 512))
        elif [[ -e ${files[0]} && ${#reader[@]} -gt 0 ]]; then
            bytes=$(imageStart "${files[@]}" 2>/dev/null | "${reader[@]}" 2>/dev/null | partcloneSize)
            # A node that did not answer gets no other request
            [[ -z $bytes ]] && contentOn && reader=()
        fi
        [[ -n $bytes ]] && echo "$number:$bytes"
    done
}
# Writes the image of a partition to stdout. The reader needs only the start and closes the
# pipe. Over HTTPS the files are not here, so the node sends the first one. The token
# allows any number of requests, and the deploy asks for the file again. It uses $left of
# imagePartNeeds.
#
# $@ are the files
imageStart() {
    if contentOn; then
        fog.curl --node-pin "$ctPin" -sf --max-time "$left" -H @/tmp/fogcontent.hdr "$(contentFileUrl "${1##*/}")"
    else
        cat "$@"
    fi
}
# Prints the size in bytes that partclone wants for the image on stdin. Not from
# partclone.info: it rounds up to a whole block, and the last block of an NTFS partition
# is often not whole. The header has the size at byte 52. In the old version 1 it is at
# byte 40. partclone lowers it there to the blocks: their size, at byte 36, times their
# number, at byte 48.
partcloneSize() {
    od -An -v -tu1 -w64 -N64 | awk '
        function number(at, count,    value) {
            for (value = 0; count > 0; count--) value = value * 256 + $(at + count)
            return value
        }
        NF == 64 {
            for (i = 1; i <= 34; i++) text = text ($i ? sprintf("%c", $i) : " ")
            if (substr(text, 1, 15) != "partclone-image") exit
            if (substr(text, 31) == "0002") printf "%.0f\n", number(52, 8)
            if (substr(text, 31) == "0001") {
                size = number(40, 8)
                blocks = number(36, 4) * number(48, 8)
                printf "%.0f\n", (size && size < blocks ? size : blocks)
            }
        }'
}
# Whether the image has a file with a partition for the deploy to restore
#
# $1 is the disk number
hasImageFile() {
    local parts="*"
    local lvmfilename=""
    [[ $imgPartitionType != all ]] && parts="$imgPartitionType"
    lvmFileName "$imagePath" "$1" "$parts"
    ls "$imagePath"/d$1p$parts.img* "$imagePath"/${lvmfilename##*/} 2>/dev/null | grep -q .
}
# Whether the image has a swap area for the deploy to make again. It has no file with
# the partition, only the UUID.
#
# $1 is the disk number
hasImageSwap() {
    local swapuuidfilename=""
    swapUUIDFileName "$imagePath" "$1"
    awk -v part="$imgPartitionType" 'part == "all" || $1 == part { found = 1 } END { exit !found }' "$swapuuidfilename" 2>/dev/null
}
# Stops when the image has nothing for a disk that the deploy would erase
checkImageDiskFiles() {
    local number=""
    local mbr=""
    local found=""
    for ((number = 1; number <= ${#target[@]}; number++)); do
        # It stops when there is no file and FOS has no default MBR
        [[ $nombr -eq 1 ]] || MBRFileName "$imagePath" "$number" mbr
        [[ $imgPartitionType == mbr ]] && continue
        if hasImageFile "$number"; then
            found=1
        elif hasImageSwap "$number"; then
            continue
        elif [[ $imgPartitionType == all ]]; then
            handleError "The image $img has no file with any partition of disk $number. No change was made to any disk. Capture the image again. (${FUNCNAME[0]})"
        else
            echo " * Disk $number of the image has no partition $imgPartitionType. FOS writes nothing to ${target[number]}."
        fi
    done
    [[ -n $found || $imgPartitionType == mbr ]] && return 0
    [[ $imgPartitionType == all ]] && found="a partition" || found="partition $imgPartitionType"
    handleError "The image $img has no file with $found for the disks of this computer. No change was made to any disk. (${FUNCNAME[0]})"
}
# Stops the deploy, with a list of the disks and what to do. handleError prints about
# 14 more lines, so only four disks: the first line stays on a console of 25 lines.
# The disks that are the reason come first.
imageDisksError() {
    local text="FOS cannot tell which disk is for which disk of the image $img."
    local help="Disconnect the disks that are not in the image. Or name"
    local list="" state="" word="\n   Image:" reasons=() others=()
    for ((i = 1; i <= count && i <= 4; i++)); do
        list="$list$word disk $i $(imageDiskSize "$i") (${target[i]:-no match})"
        word=","
    done
    [[ $count -gt 4 ]] && list="$list, and $((count - 4)) more"
    for d in $disks; do
        [[ $d =~ mmcblk[0-9]+boot[0-9]+ ]] && continue
        state="no match"
        [[ -n $internal ]] && isRemovableDisk "$d" && state="USB or removable, not used"
        for ((i = 1; i <= count; i++)); do
            [[ $state == USB* && -n $(disksOfSize "$i" "$d") ]] && state="USB or removable, the same size as disk $i"
            [[ ${target[i]} == "$d" ]] || continue
            state="for disk $i"
            diskFits "$i" "$d" && continue
            state="too small for disk $i"
            text="A disk of this computer is too small for its disk of the image $img."
            help="Connect a larger disk. Or name"
        done
        if [[ $state == @("no match"|"too small"*|*"the same size"*) ]]; then
            reasons[${#reasons[@]}]="$(diskLabel "$d"): $state"
        else
            others[${#others[@]}]="$(diskLabel "$d"): $state"
        fi
    done
    reasons=("${reasons[@]}" "${others[@]}")
    list="$list$(printf '\\n   %s' "${reasons[@]:0:4}")"
    [[ ${#reasons[@]} -gt 4 ]] && list="$list\n   and $((${#reasons[@]} - 4)) more"
    handleError "$text No change was made to any disk.$list\n   $help the right disks in order, with commas, in the Host Primary Disk field of the host."
}
# Finds the hard drive info and set's up the type
findHDDInfo() {
    dots "Looking for Hard Disk(s)"
    getHardDisk
    if [[ -z $hd || -z $disks ]]; then
        echo "Failed"
        debugPause
        handleError "Could not find hard disk ($0)\n   Args Passed: $*$(raidModeHint)"
    fi
    echo "Done"
    debugPause
    case $imgType in
        [Nn]|mps|dd)
            case $type in
                down)
                    diskSize=$(lsblk --bytes -dplno SIZE -I 3,8,9,179,259 $hd)
                    [[ $diskSize -gt 2199023255552 ]] && layPartSize="2tB"
                    echo " * Using Disk: $hd"
                    [[ $imgType == +([nN]) ]] && validResizeOS
                    enableWriteCache "$hd"
                    ;;
                up)
                    dots "Reading Partition Tables"
                    if [[ $imgType == "dd" ]]; then
                        echo "Skipped"
                    else
                        runPartprobe "$hd"
                        getPartitions "$hd"
                        if [[ -z $parts ]]; then
                            echo "Failed"
                            debugPause
                            handleError "Could not find partitions ($0)\n    Args Passed: $*"
                        fi
                        echo "Done"
                    fi
                    debugPause
                    ;;
            esac
            echo " * Using Hard Disk: $hd"
            ;;
        mpa)
            case $type in
                up)
                    for disk in $disks; do
                        dots "Reading Partition Tables on $disk"
                        getPartitions "$disk"
                        if [[ -z $parts ]]; then
                            echo "Failed"
                            debugPause
                            echo " * No partitions for disk $disk"
                            debugPause
                            continue
                        fi
                        echo "Done"
                        debugPause
                    done
                    ;;
            esac
            echo " * Using Hard Disks: $disks"
            ;;
    esac
}

# Imaging complete
completeTasking() {
    case $type in
        up)
            # Not for the staging folder of an HTTPS upload: chmod -R would make
            # the 0600 header file (the upload token) readable by everyone.
            contentUpOn || chmod -R 775 "$imagePath" >/dev/null 2>&1
            killStatusReporter
            removeFosSecrets
            # The capture upload token ends with the upload (fogproject#3028).
            contentCleanup
            . /bin/fog.imgcomplete
            ;;
        down)
            killStatusReporter
            # The report token (fogproject#2549) must not reach the
            # post-download scripts. No report post runs after this point.
            rm -f /tmp/fogreport.vars
            if fosScriptsFromServer; then
                # The FOG server serves the scripts: only the copy
                # that fetchFosScripts checked, never a path under /images.
                # The share is writable by any host. bin/fog.download holds
                # the same /tmp/fogscripts literal (its fetchFosScripts
                # call): change both together.
                postdownpath="/tmp/fogscripts/postdownloadscripts/"
                [[ $postdownpath == "$fosScriptsDir/" ]] || handleError "The staged post-download scripts are not in $postdownpath (${FUNCNAME[0]})\n   Args Passed: $*"
                if [[ -f ${postdownpath}fog.postdownload ]]; then
                    setFosSecrets
                    . ${postdownpath}fog.postdownload
                    unsetFosSecrets
                fi
            elif [[ -f /images/postdownloadscripts/fog.postdownload ]]; then
                # The share is writable by any host: no secret may exist
                # while its script runs.
                removeFosSecrets
                postdownpath="/images/postdownloadscripts/"
                . ${postdownpath}fog.postdownload
            fi
            removeFosSecrets
            runImagePostDownload
            # A hostless run with a boot token is a real task on the server, so
            # it still has to complete there. Without a token there is nothing
            # to complete against.
            if [[ $hostless -eq 1 ]]; then
                # After the post-download scripts, and before the completion
                # post: the server drops a report with no active task.
                turnOffFastStartup || :
                # Dead UEFI boot entries (fogproject#3567). fog.download loads
                # the function only with cleanbootentries=1. It comes before the
                # completion post: the server drops a report with no active task.
                declare -F beCleanBootEntries >/dev/null && { beCleanBootEntries || :; }
                [[ -n $fogtoken ]] && . /bin/fog.imgcomplete
                exit 0
            fi
            # `other` keeps osid 99, which the old +( ) pattern matched as "9" "9".
            # changeHostname() has no 99/other arm, so no registry is written
            # for 99, on the base or now. What 99 keeps is the NTFS mount with
            # remove_hiberfile (it removes hiberfil.sys). Osid 51 shares the
            # linux class with 50 and loses that mount. See ADR-0022.
            if [[ $osClass == @(xp|vista|winother|win7|winmodern|other) ]]; then
                deployedPartitions
                for part in $parts; do
                    fsTypeSetting "$part"
                    [[ $fstype == ntfs ]] && changeHostname "$part"
                done
            fi
            # As in the hostless arm above.
            turnOffFastStartup || :
            declare -F beCleanBootEntries >/dev/null && { beCleanBootEntries || :; }
            . /bin/fog.imgcomplete
            ;;
    esac
}
# Corrects mbr layout for Vista OS
#
# $1 is the disk to correct for
correctVistaMBR() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # The correction is for the partition entry of an MBR disk. On a GPT disk
    # that entry is the protective one (type ee) and must stay as it is.
    [[ $(xxd -s 450 -l 1 -p "$disk" 2>/dev/null) == ee ]] && return 0
    dots "Correcting Vista MBR"
    dd if=$disk of=/tmp.mbr count=1 bs=512 >/dev/null 2>&1
    checkStatus $? "silent" "Could not create backup (${FUNCNAME[0]})\n   Args Passed: $*"
    # fogmbrfix counts characters and expects 7 digits before the colon. xxd
    # prints 8 since vim 8, which moved every change to the wrong byte.
    xxd /tmp.mbr 2>/dev/null | sed 's/^0\([0-9a-f]\{7\}:\)/\1/' > /tmp.mbr.txt
    checkStatus "${PIPESTATUS[0]}" "silent" "xxd command failed (${FUNCNAME[0]})\n   Args Passed: $*"
    rm /tmp.mbr >/dev/null 2>&1
    checkStatus $? "silent" "Couldn't remove /tmp.mbr file (${FUNCNAME[0]})\n   Args Passed: $*"
    fogmbrfix /tmp.mbr.txt /tmp.mbr.fix.txt >/dev/null 2>&1
    checkStatus $? "silent" "fogmbrfix failed to operate (${FUNCNAME[0]})\n   Args Passed: $*"
    rm /tmp.mbr.txt >/dev/null 2>&1
    checkStatus $? "silent" "Could not remove the text file (${FUNCNAME[0]})\n   Args Passed: $*"
    xxd -r /tmp.mbr.fix.txt /mbr.mbr >/dev/null 2>&1
    checkStatus $? "silent" "Could not run second xxd command (${FUNCNAME[0]})\n   Args Passed: $*"
    rm /tmp.mbr.fix.txt >/dev/null 2>&1
    checkStatus $? "silent" "Could not remove the fix file (${FUNCNAME[0]})\n   Args Passed: $*"
    dd if=/mbr.mbr of="$disk" count=1 bs=512 >/dev/null 2>&1
    checkStatus $? "done" "Could not apply fixed MBR (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
}
# Tells the FOG server that something went wrong, and carries on regardless
#
# Until fogproject#1206 neither handleError nor handleWarning reported anything
# at all -- they printed a banner and, for an error, exited -- so a real
# imaging failure (bad image, mount failure, partition error) was invisible to
# FOG. The task simply stopped progressing, HOST_IMAGE_FAIL could not fire, and
# the notification plugins registered for it had never run on any server. The
# only failure FOG ever heard about was a storage node problem, through
# fog.checkmount -> blame.php, and that re-queues rather than fails.
#
# The server records both types against the task in `taskLog` and in its own
# log; only an error fires the failure event, because a warning means this
# machine carried on.
#
# Best effort, and deliberately so. This must not change anything the person
# standing in front of the machine sees or waits for: it is time bounded, its
# output is discarded, and its exit status is ignored. A server that predates
# the endpoint answers 404 and nothing happens here.
#
# $1 is the report type, error or warning
# $2 is the message, as it was passed to the handler
#
# The report names its task, so that the server does not take it for a newer task
# of the same host (fogproject#4576).
reportToServer() {
    local type="$1"
    local str="$2"
    local report=""
    local tokenArg=()
    [[ -z $web ]] && return 0
    # An unregistered or pending host has a hostless task that the server finds
    # by its boot token, so the report names the task the same way.
    # curl reads the token from the pipe below, so that it is no argument.
    [[ -n $fogtoken ]] && tokenArg=(--data-urlencode fogtoken@-)
    local taskField=""
    taskField=$(taskIdField)
    [[ -n $taskField ]] && tokenArg+=(--data-urlencode "${taskField#&}")
    local -a transport=()
    serverTransport
    # printf %b first so the "\n" the callers embed in their message becomes a
    # real newline; the server flattens control characters back to spaces, and
    # would otherwise be handed the two literal characters.
    report=$(printf '%b' "$str" 2>/dev/null) || report="$str"
    printf '%s' "${fogtoken-}" | fog.curl "${transport[@]}" --max-time 5 \
        --data-urlencode "mac=$mac" \
        --data-urlencode "sysuuid=$sysuuid" \
        --data-urlencode "type=$type" \
        --data-urlencode "text=$report" \
        --data-urlencode "script=${0##*/}" \
        "${tokenArg[@]}" \
        "${web}service/taskerror.php" &>/dev/null || :
    return 0
}
# Sets the caller's array transport: how curl may reach the FOG server. A
# temporary firmware task sends its boot proof with every request, so it follows
# no redirect. One that can write firmware, or that confirms a write, also needs
# HTTPS with a certificate that verifies. Every other task is as before.
serverTransport() {
    case ${fwmaintenance-} in
        '')
            if [[ ${imagePostDownloadReady:-0} == 1 ]]; then
                transport=(--strict -s)
            else
                transport=(-Ls)
            fi
            ;;
        update|verify) transport=(--strict --proto '=https' -s) ;;
        *) transport=(-s) ;;
    esac
}
# Calls a FOG service endpoint and says what actually came back.
#
# Every FOS script used to do this by hand:
#
#     res=$(curl -Lks --data "$poststring" ${web}service/whatever.php 2>/dev/null)
#
# which collapses four very different outcomes into one empty string: curl could
# not connect, the server refused, the server accepted and returned nothing, or
# the server genuinely replied with nothing. Callers then reported the empty
# string as the error, so the console said "Error returned:" with nothing after
# it -- or, more often, said nothing at all and retried until it gave up. That
# is how fogproject GH-1380 presented, and the same shape was in every other
# call site (GH-1380 follow-up sweep).
#
# Sets three variables and answers with THREE outcomes, because "the call
# failed" and "the call worked and the answer was empty" are different questions
# and some callers legitimately treat an empty answer as a no:
#
#   return 0  a body came back           serverBody set, serverReason empty
#   return 1  the call failed            transport, or HTTP >= 400
#   return 2  answered 2xx, empty body   for PHP this means a fatal error, but a
#                                        few endpoints answer empty on purpose,
#                                        so the caller decides which it is
#
#   serverBody    the response body, empty if there was none
#   serverStatus  the HTTP status, 000 when curl never connected
#   serverReason  a human-readable description, empty only on return 0
#   serverCurlRc  the exit code of curl
#   serverShutdown  0 or 1 from the X-FOG-Shutdown response header, "" when the
#                   header is absent or not 0/1 (fogproject#2286)
#   serverNext    "firmware" from the X-FOG-Next response header, "" when the
#                 header is absent or names anything else (fogproject#3147)
#   serverTask    "none" from the X-FOG-Task response header: the server has
#                 no active task for this computer. "" for any other value,
#                 and for a failed call
#   serverHostMac  the MAC in the X-FOG-Host-MAC response header, "none" when it
#                  holds anything else, "" when the header is absent
#                  (fogproject#4550)
#
# GET when $2 is omitted or empty, POST otherwise -- the two are the same
# exchange and splitting them would duplicate all of the parsing below.
#
# It sets variables rather than echoing them because a caller needs BOTH the
# body and the description, and `x=$(callServer ...)` runs in a subshell where
# every variable it set is discarded. Call it directly and read the three.
#
# The data goes to curl on stdin, because any program can read the arguments of
# another one in /proc, and the data can hold a token or a password. Data that
# starts with "@" names a file, which curl reads.
#
# $1 is the URL
# $2 is the already-encoded post data, "@<file>", or empty for a GET
# $3 optionally bounds the curl transfer in seconds
callServer() {
    local url="$1"
    # +x and export -n: see contentRefetch(). The data and the reply can hold a
    # token or a password.
    local +x data="${2-}"
    local -a limits=()
    [[ -z ${3-} ]] || limits=(--max-time "$3")
    local +x raw=""
    local rc=0
    [[ -z $url ]] && handleError "No url passed (${FUNCNAME[0]})\n   Args Passed: $*"
    export -n serverBody
    serverBody=""
    serverStatus="000"
    serverReason=""
    local -a transport=()
    serverTransport
    # The task's CURRENT shutdown flag, from the X-FOG-Shutdown response header
    # (fogproject#2286). "" when the server sent none (an old server) or sent
    # anything but 0 or 1. fog.imgcomplete hands it to S99fog.
    serverShutdown=""
    # The task that the server queued behind the one that just completed.
    serverNext=""
    # A missing task, as the server names it. checkin() counts these.
    serverTask=""
    # The host that a registration made or found. keepRegisteredMac() reads it.
    serverHostMac=""
    # The write-out appends five lines after the body: four header values, then
    # the status. %header{} prints nothing when the header is absent, so the line
    # is still there, empty, and the status stays the last field.
    if [[ $data == @* ]]; then
        raw=$(fog.curl "${transport[@]}" "${limits[@]}" -w $'\n%header{x-fog-host-mac}\n%header{x-fog-task}\n%header{x-fog-next}\n%header{x-fog-shutdown}\n%{http_code}' --data "$data" "$url" 2>/dev/null)
    elif [[ -n $data ]]; then
        raw=$(printf '%s' "$data" | fog.curl "${transport[@]}" "${limits[@]}" -w $'\n%header{x-fog-host-mac}\n%header{x-fog-task}\n%header{x-fog-next}\n%header{x-fog-shutdown}\n%{http_code}' --data-binary @- "$url" 2>/dev/null)
    else
        raw=$(fog.curl "${transport[@]}" "${limits[@]}" -w $'\n%header{x-fog-host-mac}\n%header{x-fog-task}\n%header{x-fog-next}\n%header{x-fog-shutdown}\n%{http_code}' "$url" 2>/dev/null)
    fi
    rc=$?
    serverCurlRc=$rc
    if [[ $rc -eq 90 ]]; then
        # fog.curl's pinned mode: the server answered with a different key.
        serverReason="the TLS key of $url does not match fogpin= on the kernel command line (curl exit 90)"
        return 1
    fi
    if [[ $rc -ne 0 ]]; then
        serverReason="could not reach $url (curl exit $rc)"
        return 1
    fi
    serverStatus="${raw##*$'\n'}"
    serverBody="${raw%$'\n'*}"
    # The header values are the last four lines left of the body; the body itself
    # may hold newlines, so peel from the end only.
    serverShutdown="${serverBody##*$'\n'}"
    serverBody="${serverBody%$'\n'*}"
    serverNext="${serverBody##*$'\n'}"
    serverBody="${serverBody%$'\n'*}"
    serverTask="${serverBody##*$'\n'}"
    serverBody="${serverBody%$'\n'*}"
    serverHostMac="${serverBody##*$'\n'}"
    serverBody="${serverBody%$'\n'*}"
    # Any other value than one MAC names no host. An absent header stays "".
    [[ -z $serverHostMac || $serverHostMac =~ ^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$ ]] || serverHostMac=none
    serverHostMac="${serverHostMac,,}"
    # The server sets the header before it looks the task up, so an error reply
    # can carry it. That is not a missing task.
    [[ $serverTask == none && $serverStatus -lt 400 ]] || serverTask=""
    # Only 0 and 1 mean anything. Whitespace or a CR from the header is dropped
    # by the match failing, which leaves "" (no change to the shutdown choice).
    [[ $serverShutdown == [01] ]] || serverShutdown=""
    [[ $serverNext == firmware ]] || serverNext=""
    # Trailing newlines are stripped to match what every caller had before, when
    # the body came straight out of `res=$(curl ...)` -- command substitution
    # strips them, and the callers compare the result against a bare sentinel
    # ("##", "##@GO", "#!ok"). Without this a server that ends its reply with a
    # newline yields "##\n", every == "##" test fails, and a run that actually
    # SUCCEEDED retries until it gives up. Only the -w status line is guaranteed
    # to be newline-separated; anything before it belongs to the body.
    while [[ ${serverBody} == *$'\n' ]]; do
        serverBody="${serverBody%$'\n'}"
    done
    if [[ $serverStatus -ge 400 || $serverStatus -eq 0 ]]; then
        serverReason="HTTP $serverStatus from $url"
        return 1
    fi
    if [[ -z ${serverBody//[[:space:]]/} ]]; then
        serverReason="HTTP $serverStatus from $url with an EMPTY body -- the server accepted the request and answered with nothing. That is what a PHP fatal error looks like from here; the reason is in the web server's PHP error log, not on this screen."
        return 2
    fi
    return 0
}
# Decides whether the host powers off or reboots when the task ends, and sets
# $shutdown to 1 or 0 (fogproject#2286).
#
# shutdown= on the kernel command line is fixed at PXE boot, so a change made
# in the web UI while the task runs never reached FOS. fog.imgcomplete now
# writes the task's current flag, from the server's completion reply, to
# /tmp/shutdown.fog. That file wins, unless shutdownforced=1 is on the command
# line: the server sets it when something other than the task flag (the task
# type's, a menu's, FOG_KERNEL_ARGS or the host's kernel args) asked for the
# shutdown, and the task flag cannot cancel those. With no file (an old server,
# a task that is not a capture or deploy) shutdown= stands, as it always did.
#
# $1 is the file to read, /tmp/shutdown.fog when omitted
resolveShutdown() {
    local file="${1:-/tmp/shutdown.fog}"
    local fromserver=""
    [[ -f $file ]] && read -r fromserver < "$file"
    if [[ $fromserver == [01] && $shutdownforced != 1 ]]; then
        shutdown=$fromserver
    fi
    return 0
}

# Returns 0 when S99fog powers the computer off at the end of this boot, for a
# message that says so before the end (fogproject#4616).
#
# S99fog leaves its own two values in the environment. The shutdown= of a script
# can be another one: the script also reads the reply of a USB boot, or of a task
# that began later in this boot. usbEndSettings() and deployEndSettings() set the
# two again when S99fog will read other values from /tmp/hinfo.end.
powersOffAtEnd() {
    local shutdown="${endShutdown:-$shutdown}" shutdownforced="${endForced:-$shutdownforced}"
    resolveShutdown
    [[ $shutdown -eq 1 ]]
}
# A USB boot, and a deploy after a registration, get their task in a child process
# of S99fog, so S99fog does not have its shutdown and debug settings. The next
# functions give them to it in /tmp/hinfo.end (fos#388, ADR-0023).
#
# The file holds only the lines shutdown=0 or 1, shutdownforced=0 or 1 and
# isdebug=1. It is read line by line and never sourced. S99fog removes an old one
# before it starts fog.
#
# Prints shutdown, shutdownforced and isdebug, each on a line, when the reply asks
# for it. The reply is read as data: any other value counts as not there.
#
# $1 is the reply file
endSettingsIn() {
    local line
    while IFS= read -r line; do
        case $line in
            "export shutdown='1'") echo shutdown ;;
            "export shutdownforced='1'") echo shutdownforced ;;
            "export isdebug='"[Yy]"'"|"export isdebug='"[Yy][Ee][Ss]"'") echo isdebug ;;
        esac
    done < <(hostInfoStatements split /dev/null "$1")
}
# Writes the lines on stdin to /tmp/hinfo.end, in place of an older file.
writeEndSettings() {
    rm -f /tmp/hinfo.end
    (umask 077; cat > /tmp/hinfo.end)
}
# Returns 0 when the task of this USB boot is a debug task. The line stays until
# the computer restarts, so it also tells bin/fog that a person typed "fog" in the
# debug shell.
usbDebugTask() {
    grep -Fxqs 'isdebug=1' /tmp/hinfo.end
}
# Keeps what the reply of a USB boot asks for. bin/fog runs it before it sources
# the reply, so a name that is set here is on the kernel line. The kernel line
# wins, as it does when the reply is sourced.
usbEndSettings() {
    local name lines=""
    export endShutdown="${shutdown:-0}" endForced="${shutdownforced:-0}"
    for name in $(endSettingsIn /tmp/hinfo.txt); do
        [[ -z ${!name} ]] || continue
        lines+="$name=1"$'\n'
        case $name in
            shutdown) endShutdown=1 ;;
            shutdownforced) endForced=1 ;;
        esac
    done
    [[ -z $lines ]] || printf '%s' "$lines" | writeEndSettings
}
# Keeps the shutdown settings of a deploy that starts after a registration. Both
# lines are always there, so nothing older counts: not the kernel line, and not an
# older file.
deployEndSettings() {
    local name
    export endShutdown=0 endForced=0
    for name in $(endSettingsIn /tmp/hinfo.txt); do
        case $name in
            shutdown) endShutdown=1 ;;
            shutdownforced) endForced=1 ;;
        esac
    done
    # In the debug shell S99fog has ended, and the isdebug line has to stay
    usbDebugTask && return 0
    printf 'shutdown=%s\nshutdownforced=%s\n' "$endShutdown" "$endForced" | writeEndSettings
}
# Sets $shutdown and $shutdownforced from /tmp/hinfo.end. A name with no line keeps
# its value.
readEndSettings() {
    local line
    [[ -f /tmp/hinfo.end ]] || return 0
    while IFS= read -r line; do
        case $line in
            shutdown=[01]) shutdown="${line#*=}" ;;
            shutdownforced=[01]) shutdownforced="${line#*=}" ;;
        esac
    done < /tmp/hinfo.end
}

rebootConfirmationPrompt() {
    local answer
    [[ -t 0 && -t 1 ]] || return 1
    # Discard input queued before the prompt appeared, such as a second
    # Enter from a previous screen.
    while IFS= read -rs -t 0.1 answer; do :; done
    printf '\033[H\033[2J%s\n\nPress Enter to reboot: ' "$1"
    IFS= read -rs answer && [[ -z $answer ]]
}

# Enter requests only a reboot. There is no task check-in or completion
# here: the server may have canceled or replaced the task during the wait.
# The next boot gets its own task from the server. Nothing returns to the
# caller to resume imaging, write firmware or reach an automatic reboot.
confirmIntermediateReboot() {
    while :; do
        if rebootConfirmationPrompt "$1"; then
            sync
            if reboot -f; then
                while :; do sleep 60; done
            fi
            echo " * Reboot failed. Confirm to try again."
        fi
        sleep 1
    done
}
# Prints a text of the server as one line of 300 characters at most. Print the
# result with printf and never with echo -e: anybody can answer in place of the
# server.
#
# A text with 32 hexadecimal digits in a row can hold a key or a token, for
# example a key with one digit too many. It is not shown. This looks at the whole
# text: after the cut, only the first digits of a key can be left.
#
# $1 is the text
serverTextLine() {
    # +x: see contentRefetch()
    local +x text="${1//[^[:print:]]/ }"
    [[ ! $text =~ [[:xdigit:]]{32} ]] || text="an answer that FOS does not know"
    text="${text:0:300}"
    [[ -n ${text// /} ]] || text="nothing"
    printf '%s\n' "$text"
}
# Says why no task starts after a registration, and waits so that a person can
# read it (fos#390).
#
# The server refuses the key with one text for two causes: the computer has no
# task, or FOG_HOSTKEY_ALLOWED_SOURCES does not include its address. FOS cannot
# know which one it is, so "refused" names both.
#
# $1 is the rest of the first line
# $2 is "refused" when the server refused the key, else empty
noTaskStarts() {
    local end="restarts"
    powersOffAtEnd && end="powers off"
    printf ' * No task starts in this boot%s\n' "$1"
    if [[ $2 == refused ]]; then
        echo " * This is normal when FOG has no task for this computer."
        echo " * If FOG has a task for it, the boot menu starts it at the next network boot."
        echo " * To start a task in the same boot, FOG_HOSTKEY_ALLOWED_SOURCES in the FOG settings must be empty or include the address of this computer."
        printClientAddresses
    else
        echo " * If FOG has a task for this computer, the boot menu starts it at the next network boot."
    fi
    echo " * This computer $end now."
    # Not read: a key that was pressed earlier would end the wait at once
    usleep 10000000
}
# Runs the deploy in this session after a registration that asked for one.
#
# Registration used to end with a reboot, and the next PXE boot started the
# deploy. When the server says that boot would be the same as this one
# (samebootok=1 in service/hostinfo.php: the host and the task type add no
# kernel, init or kernel arguments), the reboot only costs time, so this goes
# straight to fog.download.
#
# Every other outcome returns and leaves registration to end as it always did:
# an old server (no samebootok line), samebootok=0, a key or hostinfo call that
# fails, and a Secure Boot enrollment that wrote firmware state this boot
# (sbEnrollWrote=1, set in secureboot-funcs.sh), which only takes effect after a
# reboot. It always returns 0 so it can never fail a registration. The screen says
# why no task starts, also after a quick registration that asked for no deploy: FOS
# cannot tell the two apart (fos#390).
#
# The same when the server named no host for this registration (hostMacs()). FOS
# then asks for nothing, because the cards can belong to another host.
#
# The host's values go to /tmp/hinfo.continue through writeHostInfoOverride(),
# which also drops hostadpass and hostproductkey. Here mode is cleared as well, so
# the sub-script does not re-enter registration. Every sub-script reads the file.
continueIntoTask() {
    local ok=0 why="" noSettingsText=": the FOG server did not send the task settings."
    [[ -z $web ]] && return 0
    # A USB boot can have left a reply in hinfo.txt, with the join password
    rm -f /tmp/hinfo.txt /tmp/hinfo.continue /tmp/fogcontent.vars
    if [[ $(hostMacs) == none ]]; then
        echo " * No task starts in this boot: the FOG server named no host for this registration."
        if powersOffAtEnd; then
            echo " * This computer powers off now. If FOG has a task for it, the boot menu starts the task at the next network boot."
        else
            echo " * This computer restarts now. If FOG has a task for it, the boot menu starts the task."
        fi
        echo " * Read the message above. If there is none, check the MAC addresses and the serial number of the host in FOG."
        usleep 5000000
        return 0
    fi
    # "strict": a reply that is not a key ends it here. content=1 asks for the
    # HTTPS content values; this reply goes through writeHostInfoOverride().
    if ! fetchHostInfo strict "&content=1"; then
        # Not read: a reply that was cut off can hold the join password.
        rm -f /tmp/hinfo.txt
        if [[ $serverBody =~ ^[0-9a-f]{128}$ ]]; then
            noTaskStarts "$noSettingsText"
        elif [[ -n $serverReason ]]; then
            noTaskStarts ": $serverReason"
        else
            noTaskStarts ". The FOG server answered: $(serverTextLine "$serverBody")" refused
        fi
        return 0
    fi
    # Matched as a whole line and never sourced: an error body is not shell.
    if grep -Fxq "[[ -z \$samebootok ]] && export samebootok='1'" /tmp/hinfo.txt \
        && [[ ${sbEnrollWrote:-0} -eq 0 ]]; then
        writeHostInfoOverride
        echo "export mode=" >> /tmp/hinfo.continue
        deployEndSettings
        ok=1
    elif grep -q '^\[\[ -z \$mac \]\] && export mac=' /tmp/hinfo.txt; then
        echo " * FOG has a task for this computer. It starts at the next network boot."
    elif grep -Fq ']] && export ' /tmp/hinfo.txt; then
        # Settings, so the text can hold the join password
        why="$noSettingsText"
    else
        why=". The FOG server answered: $(serverTextLine "$(tr -d '\0' < /tmp/hinfo.txt)")"
    fi
    # The reply is no longer needed, and it can hold the join password.
    rm -f /tmp/hinfo.txt
    [[ -z $why ]] || noTaskStarts "$why"
    # A registration that runs on into a deploy has a task now, so it fetches
    # the secrets here (fogproject#2607); bin/fog ran before it had one.
    [[ $ok -eq 1 ]] && { fetchFosSecrets; fog.download; }
    return 0
}
# Runs the Firmware Update task that the server queued behind a deploy, in this
# boot and before the final reboot or shutdown (fogproject#3147).
#
# fog.imgcomplete leaves /tmp/next.fog when the completion reply carried
# X-FOG-Next: firmware. The server sends it only when the firmware task needs no
# kernel, init or kernel argument of its own. The deploy is complete by now, and
# fog.fwupdate is a task of its own: its result never changes the deploy's.
#
# The host's variables are fetched again, because the approval list and the
# storage node belong to the new task. The kernel line still says type=down, so
# type and mode are set over it. fwafter=1 tells fog.fwupdate that nobody waits
# at its prompt.
#
# A failure here changes nothing: the server answered shutdown 0 for the deploy,
# so the host reboots and network-boots into the waiting task.
#
# $1 is the marker file, /tmp/next.fog when omitted
continueIntoFirmware() {
    local marker="${1:-/tmp/next.fog}"
    [[ -f $marker ]] || return 0
    rm -f "$marker" /tmp/hinfo.continue /tmp/fogcontent.vars
    # The number of the deploy. A reply without one must not leave it in place.
    unset -v fogtaskid
    if [[ -z $web ]] || ! fetchHostInfo strict; then
        rm -f /tmp/hinfo.txt
        echo " * The firmware update runs at the next network boot"
        return 0
    fi
    writeHostInfoOverride
    printf 'export type=\nexport mode=fwupdate\nexport fwafter=1\n' >> /tmp/hinfo.continue
    # The reply can hold the join password.
    # /tmp/shutdown.fog still holds the 0 of the deploy. fog.fwupdate writes its
    # own answer when it completes. When it fails, there is none, and the
    # shutdown=1 of the task counts.
    rm -f /tmp/hinfo.txt /tmp/shutdown.fog
    fog.fwupdate
    return 0
}
# Turns the hostinfo reply in /tmp/hinfo.txt into /tmp/hinfo.continue.
#
# hostinfo.php prints "[[ -z $x ]] && export x=..." statements, which keep a
# kernel argument from being overwritten. The task settings have to win over the
# kernel arguments, so the prefix is stripped. Only statements of exactly that
# shape are kept, so an error body or a stray statement never reaches the shell
# that sources the file. The AD join password and the product key are dropped: FOS never needs
# them. The file is 0600 because the reply can hold other secrets.
#
# The reply is split into shell statements, not lines, because a value is passed
# through escapeshellarg() and can hold a newline (hostdesc is free text). The awk
# follows the quoting rules across lines: outside quotes a single quote opens one
# and a backslash escapes the next character; inside quotes everything is literal
# up to the next single quote. A statement ends at a newline outside quotes. A
# statement still open at the end of the file is incomplete and is dropped.
#
# The four fogcontent* statements (ADR 0046, fos#126) go to /tmp/fogcontent.vars and
# never to /tmp/hinfo.continue. hinfo.continue is sourced by every script, so a
# token written there would reach the post-download scripts and every child
# process. fogcontent.vars is sourced by nothing: readContentVars() parses it as
# text. A line inside another statement's quoted value is part of that statement,
# so it never reaches fogcontent.vars.
#
# The three fogcontentup* statements (the capture upload, fogproject#3028) never
# reach this split. moveReportToken() takes them out of the reply, in
# fetchHostInfo(), and writes them to /tmp/fogcontentup.vars only for the call
# that carried contentup=1. The server sends the three names with every reply,
# empty unless asked, and a call that does not ask leaves its token alone. So a
# reply to any other call must not replace the file. This split drops any that
# are left.
writeHostInfoOverride() {
    splitHostInfoReply /tmp/hinfo.txt /tmp/hinfo.continue
}
# The awk shared by writeHostInfoOverride() and the re-fetch in
# contentRefetch(), which passes /dev/null as $2 so it writes only
# /tmp/fogcontent.vars and never touches /tmp/hinfo.continue.
#
# $1 is the reply file
# $2 is the file for every statement except the fogcontent* and fogcontentup* ones
splitHostInfoReply() {
    rm -f /tmp/fogcontent.vars
    (
        umask 077
        hostInfoStatements split /tmp/fogcontent.vars "$1" > "$2"
    )
}
# The one quote-aware statement split of a hostinfo.php reply, shared by
# splitHostInfoReply() and moveReportToken(), so the two cannot disagree on
# where a statement ends. A line inside another value's quotes is part of that
# value, never a statement of its own.
#
# split: prints each well-formed statement without its "[[ -z ]] &&" prefix,
# drops hostadpass, hostproductkey and an unfinished statement, and writes the
# four fogcontent* statements to $2.
# token: prints every statement as it came, writes the fogreporttoken
# statement (prefix stripped) to $2, and drops an unfinished token statement.
#
# The three fogcontentup* statements (the capture upload, fogproject#3028) go to
# $4, which is /dev/null unless a caller passes a file. They never go to stdout
# (so never back into hinfo.txt or hinfo.txt.new) and never to $2. In token
# mode, the call that asked for them passes /tmp/fogcontentup.vars.
#
# $1 is "split" or "token"
# $2 is the file for the statements taken out
# $3 is the reply file
# $4 is the file for the three fogcontentup* statements (optional)
hostInfoStatements() {
    awk -v mode="$1" -v varsfile="$2" -v upfile="${4:-/dev/null}" '
        # True when v is one escapeshellarg() token: single-quoted segments joined
        # only by \047, and nothing else (no ; and no unquoted text).
        function oneToken(v,    i, j, n) {
            n = length(v)
            if (substr(v, 1, 1) != q) return 0
            i = 1
            while (1) {
                j = index(substr(v, i + 1), q)
                if (!j) return 0
                i += j
                if (i == n) return 1
                if (substr(v, i + 1, 3) != "\\" q q) return 0
                i += 3
            }
        }
        function emit(s,    p, n1, n2) {
            if (!match(s, /^\[\[ -z \$[A-Za-z_][A-Za-z0-9_]* \]\] && export [A-Za-z_][A-Za-z0-9_]*=/))
                return
            split(substr(s, 1, RLENGTH), p, " ")
            n1 = substr(p[3], 2)
            n2 = substr(p[7], 1, length(p[7]) - 1)
            if (n1 != n2 || n1 == "hostadpass" || n1 == "hostproductkey")
                return
            if (!oneToken(substr(s, RLENGTH + 1))) return
            if (n1 == "fogcontenturl" || n1 == "fogcontentpin" || n1 == "fogcontenttoken" || n1 == "fogcontentmanifest") {
                print substr(s, index(s, "&& ") + 3) > varsfile
                return
            }
            if (n1 == "fogcontentupurl" || n1 == "fogcontentuppin" || n1 == "fogcontentuptoken") {
                print substr(s, index(s, "&& ") + 3) > upfile
                return
            }
            print substr(s, index(s, "&& ") + 3)
        }
        function isToken(s) {
            return s ~ /^\[\[ -z \$fogreporttoken \]\] && export fogreporttoken=/
        }
        function isUp(s) {
            return s ~ /^\[\[ -z \$fogcontentup(url|pin|token) \]\] && export fogcontentup(url|pin|token)=/
        }
        BEGIN { q = "\047" }
        {
            stmt = stmt $0
            cont = 0
            for (i = 1; i <= length($0); i++) {
                c = substr($0, i, 1)
                if (inq) {
                    if (c == q) inq = 0
                } else if (c == q) {
                    inq = 1
                } else if (c == "\\") {
                    if (i == length($0)) cont = 1
                    i++
                }
            }
            if (inq || cont) { stmt = stmt "\n"; next }
            if (mode != "token")
                emit(stmt)
            else if (isToken(stmt))
                print substr(stmt, index(stmt, "&& ") + 3) > varsfile
            else if (isUp(stmt))
                print substr(stmt, index(stmt, "&& ") + 3) > upfile
            else
                print stmt
            stmt = ""
        }
        END { if (mode == "token" && stmt != "" && !isToken(stmt) && !isUp(stmt)) printf "%s", stmt }
    ' "$3"
}
# Moves the fogreporttoken statement out of /tmp/hinfo.txt into
# /tmp/fogreport.vars (fogproject#2549). fetchHostInfo() runs it right after
# its curl, inside its umask 077 subshell, so every caller (the USB path, which
# sources hinfo.txt, included) sees a reply with no token. The token never
# reaches hinfo.txt, hinfo.continue or the environment. reportTokenField()
# reads the file as text. Every other statement is written back unchanged.
#
# Fail closed: when the rewrite fails, the reply and the token file are both
# removed, so the token cannot stay in hinfo.txt. The caller then has no reply.
#
# The three fogcontentup* statements (the capture upload token, fogproject#3028)
# leave the reply the same way: with "up" they go to /tmp/fogcontentup.vars,
# without it they are dropped. Either way they never reach hinfo.txt or
# hinfo.txt.new.
#
# $1 is "up" when the call carried contentup=1 (optional)
moveReportToken() {
    local upfile="/dev/null"
    [[ -f /tmp/hinfo.txt ]] || return 0
    [[ $1 == up ]] && upfile="/tmp/fogcontentup.vars"
    # The files hold tokens, so the subshell makes them 0600 whatever the caller's umask.
    if (umask 077; hostInfoStatements token /tmp/fogreport.vars /tmp/hinfo.txt "$upfile" > /tmp/hinfo.txt.new) \
        && mv -f /tmp/hinfo.txt.new /tmp/hinfo.txt; then
        return 0
    fi
    rm -f /tmp/hinfo.txt /tmp/hinfo.txt.new /tmp/fogreport.vars /tmp/fogcontentup.vars
    return 1
}
# Prints "&sbstate=<word>" for a check-in or inventory post, or nothing
# (fogproject#3176). The word is sbState()'s, so the host's reported Secure
# Boot state updates on every FOS run, not only on the enrollment task. Every
# check-in and the inventory post carry it: fog.checkin, fog.inventory,
# fwCheckIn() (fwupdate, fwdbx), and the five tasks that check in to
# Pre_Stage1.php themselves (diskdiag, firmware, netdiscovery, perftest,
# surfacetest). tests/checks/sbstate-reporting.sh sweeps for a post without it.
#
# secureboot-funcs.sh is loaded here, on first use, and not at the top of this
# file: every test harness that loads funcs.sh copies that source list into
# its sandbox. Call it in $( ), as every caller does, so the load stays in the
# subshell. If the file cannot be loaded, it prints nothing, and the server
# treats a post without the field as "not reported". The word goes plain, not
# base64: the server reads it raw. sbState() reads two flags from efivarfs,
# which /etc/fstab already mounts, so it adds no firmware call.
sbStateField() {
    declare -F sbState >/dev/null 2>&1 \
        || . /usr/share/fog/lib/secureboot-funcs.sh 2>/dev/null \
        || return 0
    declare -F sbState >/dev/null 2>&1 || return 0
    echo "&sbstate=$(sbState strict)"
}
# Prints "&fogreporttoken=<token>" for a report post, or nothing
# (fogproject#2549). The six report endpoints write only when the post carries
# the token hostinfo.php minted for the task. It reads /tmp/fogreport.vars as
# text at each post, so a re-fetch by contentRefetch() is picked up. The file
# must be a regular file, not a symlink, holding exactly one line
# export fogreporttoken='<64 lowercase hex>'. Anything else prints nothing, and
# the post goes without the field: an older server sends no token and accepts
# the post as before. The token is never read from the environment, so a
# kernel-line fogreporttoken= is ignored.
reportTokenField() {
    local LC_ALL=C
    local file="/tmp/fogreport.vars"
    local re="^export fogreporttoken='[0-9a-f]{64}'\$"
    local +x line="" val=""
    local n=0
    [[ -f $file && ! -L $file ]] || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        val="$line"
    done < "$file"
    [[ $n -eq 1 && $val =~ $re ]] || return 0
    val="${val#*\'}"
    printf '&fogreporttoken=%s' "${val%\'}"
}
# Prints "&taskid=<number>", or nothing (fogproject#4576). The number is the task
# that hostinfo.php answered for in this boot. With it the server refuses the
# request when another task of the host took its place.
#
# Nothing without a number: an older server sends none. Also nothing in a debug
# task: a person can make a new task in FOG and type "fog" again in the same boot,
# and the number is then the one of the old task.
#
# $1 is "debug" for a request that needs the number in a debug task too, or "up"
# or "down" for one that sends this type there, as the check-in does (optional)
taskIdField() {
    if [[ ${1-} != debug && ( ${isdebug-} == [Yy]?([Ee][Ss]) || ${mode-} == *debug* ) ]]; then
        [[ ${1-} == up || ${1-} == down ]] && printf '&type=%s' "$1"
        return 0
    fi
    [[ ${fogtaskid-} =~ ^[1-9][0-9]*$ ]] || return 0
    printf '&taskid=%s' "$fogtaskid"
}
# Stops FOS when the last answer of the server says that the task of this boot is
# gone (fogproject#4576). It does nothing for every other answer, and nothing for
# a request that carried no number.
#
# No report: a server that does not read its task ID would end the task that took
# its place.
#
# $1 is what that means for this computer
stopIfTaskGone() {
    [[ $serverTask == none && -n $serverBody && -n $(taskIdField) ]] || return 0
    handleError "This task is no longer active in FOG: it was canceled, or FOG has another task for this computer now. $1 If FOG has another task, it starts at the next network boot. The server answered: $serverBody" noreport
}
# Reads the task settings from the server when the kernel line has taskinfo=1.
#
# The server adds taskinfo=1 to a registered host's task boot (ADR-0023). The
# settings then come from service/hostinfo.php, and /tmp/hinfo.continue, which
# every script sources after the kernel arguments, overrides them. Nothing here
# can fail the boot: on any problem the kernel arguments stand, as before. An
# error body has no mac line (hostinfo always sends one), so it is a failure too.
# It runs from etc/init.d/S99fog, once per boot, before anything reads a task
# variable. A USB boot already reads hostinfo.php in bin/fog.
loadTaskInfo() {
    [[ $taskinfo == 1 && $boottype != usb && -n $web ]] || return 0
    local up=""
    rm -f /tmp/hinfo.continue /tmp/fogcontent.vars /tmp/fogcontentup.vars /tmp/fogcontentup.asked /tmp/fogcontentup.ended
    contentUpWanted && up="up"
    if readTaskInfo "$up"; then
        echo " * Task settings read from the server"
    elif [[ ! -e /tmp/fog.nohost ]]; then
        # Else bin/fog says why the task does not run
        echo " * Could not read the task settings from the server; using the boot settings"
        # Nothing was posted, so this boot got no token. But an earlier boot of
        # the task can have left one, and then an NFS capture would be lost. So
        # fog.upload asks again (contentUpAskAgain()).
        [[ -n $up && ! -e /tmp/fogcontentup.asked ]] && echo "boot" > /tmp/fogcontentup.ended
    fi
    return 0
}
# Asks hostinfo.php for the task settings and installs a good reply in
# /tmp/hinfo.continue. Shared by loadTaskInfo() and contentUpAskAgain(), so a
# later capture handles the reply as the boot does. Returns 1 without a good
# reply, and leaves /tmp/hinfo.continue as it was.
#
# $1 is "up" to ask for the capture upload token too (optional)
# $2 names the task, as taskIdField() prints it (optional)
readTaskInfo() {
    local up=""
    local rc=1
    # taskinfo=1 tells hostinfo.php that this boot came through the boot menu.
    # It then answers with the storage node that boot recorded, and does not
    # ask the plugins again. A same-boot registration does not send it.
    # content=1 asks for the HTTPS content values (ADR-0023 amendment). The
    # server sends them empty without it. This reply goes through
    # writeHostInfoOverride(), which keeps them out of hinfo.continue.
    # contentup=1 asks for the capture upload token (fogproject#3028). This is
    # the only line that sends it: each send mints a new token and ends the one
    # in use, and when the server minted one, it moves the capture only from
    # the HTTPS staging folder. So it is sent once at boot and once before each
    # later capture of the boot, with no repeat. A call that failed after the
    # post leaves /tmp/fogcontentup.asked, and fog.upload then stops the task:
    # the server may have minted a token, and an NFS capture would never be
    # moved into place. The stop is not here, because handleError() at the
    # level of loadTaskInfo() ends S99fog before its reboot.
    [[ $1 == up ]] && up="&contentup=1"
    if fetchHostInfo strict "&taskinfo=1&content=1$up${2-}" && grep -q '^\[\[ -z \$mac \]\] && export mac=' /tmp/hinfo.txt; then
        writeHostInfoOverride
        rm -f /tmp/fogcontentup.asked
        rc=0
    else
        # A reply that failed halfway never leaves an upload token behind.
        rm -f /tmp/fogcontentup.vars
    fi
    rm -f /tmp/hinfo.txt
    return $rc
}
# Gets new upload settings for a capture that is started again in the same boot
# (a debug task). contentCleanup() removed the old ones, and the server can
# still hold their token: an NFS capture would be lost, or a partial HTTPS
# capture would replace the good image. The new request makes the server mint a
# new token, or clear the old one, so HTTPS with an offer and NFS without one
# are both right after it. fog.upload runs it before readContentUpVars().
#
# A first capture has a marker only when the request at boot failed before its
# post; the marker then holds "boot". When the second request fails there too,
# the capture uses NFS as before: a key failure never stops a first capture.
# A request that fails after the post stops it in readContentUpVars().
#
# The task number keeps the reply for this task when the host has two active
# tasks (fogproject#4587). A debug task asks for a capture instead, so the token
# goes to the task that its check-in and checkout use, see taskIdField().
#
# The marker goes last: a failed or interrupted request leaves it, and the next
# run asks again.
contentUpAskAgain() {
    [[ -e /tmp/fogcontentup.ended ]] || return 0
    readTaskInfo up "$(taskIdField up)" || [[ $(< /tmp/fogcontentup.ended) == boot ]] || handleError "FOG could not get new upload settings from the server, so nothing was captured. Check the network and that the task is still active, then start the capture again."
    rm -f /tmp/fogcontentup.ended
}
# True when storage= starts with a dotted IPv4 address, <address>:/images/...
storageIsIPv4() {
    [[ $storage =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}: ]]
}
# The IPv4 address of storage=.
storageIPv4Address() {
    printf '%s' "${storage%%:*}"
}
# Gives an IPv6-booted PC an IPv4 address when the NFS server is an IPv4 address.
# Returns 0 at once when a route to the server exists. Otherwise it asks for a
# lease up to twice. Only the interface that holds the IPv6 address is touched,
# and its IPv6 address and routes stay. A failure prints one line plus the
# network state (storageNetworkReport) and returns 0.
ensureStorageIPv4() {
    local addr iface try
    addr=$(storageIPv4Address)
    /sbin/ip -4 route get "$addr" >/dev/null 2>&1 && return 0
    iface=$(/sbin/ip -6 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    [[ -z $iface ]] && iface=$(/sbin/ip -6 -o addr show scope global 2>/dev/null | awk '{print $2; exit}')
    if [[ -z $iface ]]; then
        echo "IPv4 is not available for the IPv4 storage address: no route to $addr and no network interface is up."
        storageNetworkReport "$addr"
        return 0
    fi
    for try in 1 2; do
        /sbin/udhcpc -i "$iface" --now >/dev/null 2>&1
        /sbin/ip -4 route get "$addr" >/dev/null 2>&1 && return 0
        sleep 2
    done
    echo "IPv4 is not available for the IPv4 storage address on $iface: no route to $addr."
    storageNetworkReport "$addr"
    return 0
}
# Prints the network state for an error report: links, addresses, routes, the
# route to the storage address, DHCP clients and the last kernel network
# messages. $1 = the storage address (optional).
storageNetworkReport() {
    echo "Network state:"
    /sbin/ip -o link show 2>&1
    /sbin/ip -o addr show 2>&1
    /sbin/ip -4 route show 2>&1
    /sbin/ip -6 route show 2>&1
    [[ -n $1 && $1 != \[* ]] && echo "Route to $1: $(/sbin/ip -4 route get "$1" 2>&1)"
    echo "DHCP clients: $(pidof udhcpc udhcpc6 2>/dev/null || echo none)"
    dmesg 2>/dev/null | grep -i -E 'eth|link|nfs|r8169|e1000|igc|bnx|ixgb|tg3' | tail -n 15
}
# True when storage= is the bracketed IPv6 form, [<address>]:/images/...
storageIsIPv6() {
    [[ $storage == \[*\]* ]]
}
# Give the PC an IPv6 address when the NFS server is an IPv6 address.
# A PC that booted over IPv4 has IPv6 off.
# A dual-stack storage node can still serve the task over IPv6.
# Then the server sends storage=[<IPv6 address>]:/images/...
# The kernel line, loadTaskInfo and continueIntoTask can each set storage.
# So each NFS mount calls this function just before it mounts.
# IPv6 comes up on the interface of the IPv4 default route. IPv4 stays.
# With no default route, the interface with a global IPv4 address is used.
# An IPv4 or host name storage value changes nothing.
# A PC that already has a global IPv6 address changes nothing.
# A failure prints one line and returns 0. The mount then reports its own error.
#
# The other direction is the same: a PC that booted over IPv6 (ipv6boot=1) has
# no IPv4 address, and an IPv4 storage address then fails with "Network is
# unreachable". For storage= with an IPv4 address, ensureStorageFamily asks for
# an IPv4 lease on the interface of the IPv6 default route, or else on the
# interface with a global IPv6 address. IPv6 stays. Nothing runs when the PC
# already has a route to the storage address.
ensureStorageFamily() {
    if storageIsIPv4; then
        ensureStorageIPv4
        return 0
    fi
    storageIsIPv6 || return 0
    local iface
    iface=$(/sbin/ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    # An IPv4 lease with no router option gives no default route.
    [[ -z $iface ]] && iface=$(/sbin/ip -4 -o addr show scope global 2>/dev/null | awk '{print $2; exit}')
    if [[ -z $iface ]]; then
        echo "IPv6 is not available for the IPv6 storage address: no network interface is up."
        return 0
    fi
    hasIPv6Address $iface global && return 0
    getIPv6Address $iface >/dev/null 2>&1 \
        || echo "IPv6 is not available for the IPv6 storage address on $iface."
    return 0
}
# Installs the SSH public keys the server sends for a debug task, so an
# administrator can reach this shell over SSH (fogproject#2193). S50sshd starts
# sshd at boot; root only lacks a credential.
#
# The keys come only from the stored hostinfo.php reply, never from a variable
# a kernel argument could set: a debugsshkeys= on the kernel line is ignored.
# The server sends debugsshkeys with every reply, empty unless the task is a
# debug task, as the base64 of one key per line. The reply comes from the
# server that web= names. A kernel argument can change web= too, but that
# already gives the named server the whole boot (it can also change
# storage=, whose postinit scripts run as root), so it adds no new access.
# Only lines that start with an OpenSSH public key type are kept, so no
# authorized_keys option (command=, from=) is ever written.
#
# Runs at the start of bin/fog.debug, before its first debugPause, so nobody
# has to press a key at the console first. Always returns 0: a problem here
# must not stop the debug shell.
#
# $1 = root's home (default /root), for tests/checks/debug-ssh-keys.sh.
installDebugSshKeys() {
    local hinfo="/tmp/hinfo.continue"
    local home="${1:-/root}"
    local encoded=""
    local keys=""
    local addrs=""
    local addr=""
    [[ -f $hinfo ]] || return 0
    # A subshell, with the inherited value cleared first, so only the line in
    # the file can set it.
    encoded=$(unset debugsshkeys; . "$hinfo" >/dev/null 2>&1; printf '%s' "$debugsshkeys")
    [[ -z $encoded ]] && return 0
    keys=$(printf '%s' "$encoded" | base64 -d 2>/dev/null | grep -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) ')
    if [[ -z $keys ]]; then
        echo " * The server sent debug SSH keys, but none could be read"
        return 0
    fi
    mkdir -p "$home/.ssh"
    # sshd refuses the keys (StrictModes) when the home or .ssh is writable by
    # anyone but root.
    chmod go-w "$home"
    chmod 700 "$home/.ssh"
    (umask 077; printf '%s\n' "$keys" > "$home/.ssh/authorized_keys")
    chmod 600 "$home/.ssh/authorized_keys"
    # S50sshd started it at boot. Start it again only if it is not running,
    # for example if it failed then, so the command printed below works.
    pidof sshd >/dev/null 2>&1 || /etc/init.d/S50sshd start >/dev/null 2>&1
    echo " * SSH keys installed for root. Connect with:"
    # Global addresses only: loopback and link-local cannot be reached from
    # the administrator's machine.
    addrs=$(ip -o addr show 2>/dev/null | awk '($3 == "inet" || $3 == "inet6") && / scope global / {split($4, a, "/"); print a[1]}')
    if [[ -z $addrs ]]; then
        echo "     (no global address yet; run ip addr to find one)"
        return 0
    fi
    while read -r addr; do
        echo "     ssh root@$addr"
    done <<< "$addrs"
    return 0
}
# Prints the host and the task of the settings: a host name is unique in FOG
hostTask() {
    taskKind "${hostname-}|${type-}|${img-}|${imgid-}|${osid-}|"
}
# Prints the hostTask() of the kernel line. Returns 1 when the line does not name
# one host. The server writes hostname= after irqpoll, or after mcastrdv= behind
# it. With a second hostname= on the line, from an administrator, the reply does
# not show the name of the host.
#
# mode=debug and mode=onlydebug are no kind of task. The server writes them as
# isdebug=yes in its reply (BootMenuBase::flattenKernelArgs()).
kernelLineTask() {
    local i found=0
    local hostname="" type="" img="" imgid="" osid="" mode="" wipemode="" winuser=""
    local -a words=()
    read -ra words < /proc/cmdline || :
    for i in "${!words[@]}"; do
        [[ ${words[i],,} == mode=@(debug|onlydebug) ]] && continue
        case ${words[i]} in
            hostname=*)
                found=$((found + 1))
                [[ $i -gt 0 && ${words[i-1]} == @(irqpoll|mcastrdv=*) ]] && hostname="${words[i]#hostname=}"
                ;;
            type=*|img=*|imgid=*|osid=*|mode=*|wipemode=*)
                printf -v "${words[i]%%=*}" '%s' "${words[i]#*=}"
                ;;
            # The word is coded, the reply of the server is not
            winuser=*) winuser="${fogLineWinuser-}" ;;
        esac
    done
    [[ $found -eq 1 && -n $hostname ]] || return 1
    hostTask
}
# Prints the name in the reply of man.hostexists.php. The sentence is in the
# language of the server. The name is its last word, but not in Japanese. A name
# has no space in it.
registeredName() {
    local name="${serverBody%% として*}"
    printf '%s' "${name##*[[:space:]]}"
}
# Prints the MACs of the network cards that the server knows as the host $1,
# separated with "|". man.hostexists.php changes nothing, and it looks at the
# first MAC of a request before the others, so each card is a request of its own.
# When registration is off, the server sends no text, and all cards count.
# Returns 1 when the server gives no answer.
cardsOfHost() {
    local card try rc own=""
    local -a cards=()
    IFS='|' read -ra cards <<< "$(getMACAddresses)"
    for card in "${cards[@]}"; do
        for try in {1..26}; do
            [[ $try -eq 1 ]] || usleep 5000000
            callServer "${web}service/man.hostexists.php" "mac=$(echo "$card" | base64)" 30
            rc=$?
            [[ $rc -eq 1 ]] || break
        done
        [[ $rc -ne 1 ]] || return 1
        # 2 is an empty reply: registration is off
        [[ $rc -eq 2 || $(registeredName) == "$1" ]] && own+="${own:+|}$card"
    done
    printf '%s' "$own"
}
# Finds out if the server knows this computer by its network cards, on a task
# boot whose kernel line has no valid MAC (fos#377). The boot menu found the host
# by its hardware, or by an additional MAC, and an older server then writes an
# empty mac=. The cards can also belong to another host, with a task of its own.
#
# So FOS asks with the MACs of the cards and compares the reply with the kernel
# line. If the host and the task are the same, /tmp/foghost.mac names the computer
# from here on, and the result is 0. If not, /tmp/fog.nohost holds the reason and
# what the administrator does, bin/fog does not run the task, and the result is 1.
#
# Each hostinfo.php request ends the tokens of the task. So FOS first asks which
# cards are of the host (cardsOfHost()), and a task that runs on another host
# keeps its tokens. When registration is off, the reply of hostinfo.php alone
# decides.
#
# The server refuses a key for some time while an earlier one is not used: 120
# seconds after a lost key. Its text is in the language of the server, so each
# answer without settings counts the same, and FOS asks for longer than that.
# This loop and the one of goIsForThisTask() are apart, because the tests list
# each caller of hostinfo.php.
confirmHostByCards() {
    local want got="" name cards why next text="" try
    local +x key=""
    [[ -e /tmp/fog.nohost ]] && return 1
    next="Give the host a primary MAC address in FOG, then boot this computer from the network again."
    if [[ $(grep -oE '(^| )mac=[^ ]* (ftp|fosscripts)=' /proc/cmdline | sort -u | wc -l) -gt 1 ]]; then
        next="Remove mac= from the kernel arguments of the host and from FOG_KERNEL_ARGS in the FOG Settings, then boot this computer from the network again."
    fi
    if ! want=$(kernelLineTask); then
        why="The kernel line has no hostname= of the FOG server."
        if [[ $(grep -oE '(^| )hostname=' /proc/cmdline | wc -l) -gt 1 ]]; then
            why="The kernel line has more than one hostname=."
            next="Remove hostname= from the kernel arguments of the host and from FOG_KERNEL_ARGS in the FOG Settings, then boot this computer from the network again."
        fi
    else
        name="${want%%|*}"
        echo " * Asking the FOG server if the task is for this computer. Without an answer this takes some minutes."
        if ! cards=$(cardsOfHost "$name"); then
            why="The FOG server did not answer."
            next="Check the network and the FOG server, then boot this computer from the network again."
        elif [[ -z $cards ]]; then
            why="No network card of this computer has a MAC address of the host $name."
        else
            sysuuid=$(dmidecode -s system-uuid)
            sysuuid=${sysuuid,,}
            for try in {1..26}; do
                [[ $try -eq 1 ]] || usleep 5000000
                text=""
                callServer "${web}status/hostgetkey.php" "mac=$(echo "$cards" | base64)" 30 || continue
                key="$serverBody"
                if [[ ! $key =~ ^[0-9a-f]{128}$ ]]; then
                    text="${key//[^[:print:]]/ }"
                    continue
                fi
                callServer "${web}service/hostinfo.php" "sysuuid=${sysuuid}&mac=$cards&hosttoken=$key&taskinfo=1" 30 || continue
                grep -q '^\[\[ -z \$mac \]\] && export mac=' <<< "$serverBody" || continue
                got=$(taskKindIn <(hostInfoStatements split /dev/null <(printf '%s\n' "$serverBody")) hostTask)
                break
            done
            # The reply can hold the join password
            serverBody=""
            if [[ -n $got ]]; then
                if [[ $got == "$want" ]]; then
                    printf '%s\n' "$cards" > /tmp/foghost.mac
                    return 0
                fi
                why="No network card of this computer has a MAC address of the host $name."
                if [[ ${got%%|*} == "$name" ]]; then
                    why="FOG has another task for the host $name now."
                    next="Boot this computer from the network again. The boot menu then starts the new task."
                fi
            else
                why="The FOG server gave no task settings for the host $name${text:+: ${text:0:100}}"
                next="Check the task and the MAC addresses of the host in FOG, then boot this computer from the network again."
                if [[ $serverCurlRc -ne 0 ]]; then
                    why="The FOG server did not answer."
                    next="Check the network and the FOG server, then boot this computer from the network again."
                fi
            fi
        fi
    fi
    printf ' * %s\n' "$why" "$next" > /tmp/fog.nohost
    touch /tmp/fog.unfinished
    return 1
}
# Writes the reason for hostNotConfirmed() when the server gave a USB boot no task
# settings (fogproject#4547). Call it directly after fetchHostInfo(). The text of
# the key page goes first: without a key, hostinfo.php only names the bad key.
noTaskSettings() {
    local text="" why next
    [[ -e /tmp/fog.nohost ]] && return 0
    [[ $serverBody =~ ^[0-9a-f]{128}$ ]] || text="$serverBody"
    [[ -z $text && -f /tmp/hinfo.txt ]] && text=$(tr -d '\0' < /tmp/hinfo.txt)
    text="${text//[^[:print:]]/ }"
    why="The FOG server gave no task settings for this computer${text:+: ${text:0:300}}"
    next="Check in FOG that this computer is registered and has a task, then boot it again."
    if [[ -z $text && ! -e /tmp/hinfo.txt ]]; then
        why="The FOG server did not answer."
        next="Check the network and the FOG server, then boot this computer again."
    fi
    printf ' * %s\n' "$why" "$next" > /tmp/fog.nohost
    touch /tmp/fog.unfinished
}
# Says why the task does not run. Returns 1 when it can run.
hostNotConfirmed() {
    [[ -e /tmp/fog.nohost ]] || return 1
    echo -e "\n * This task does not run, and nothing was changed on this computer."
    # Not echo -e: the file can hold a text of the server
    printf '%s\n\n' "$(< /tmp/fog.nohost)"
}
# Prints the hardware identity of this computer as post fields, on a boot from
# USB (fogproject#4645). Such a boot has no boot menu, so the server needs the
# fields to find the host as the menu does: a network card can belong to another
# computer. The encoding is the one of the inventory. A network boot prints
# nothing: the menu has decided its host, on the kernel line. An older server
# ignores the fields.
usbIdentity() {
    [[ ${boottype-} == usb ]] || return 0
    local field value out=""
    for field in sysuuid:system-uuid sysserial:system-serial-number \
        mbserial:baseboard-serial-number caseasset:chassis-asset-tag; do
        value=$(dmidecode -s "${field#*:}")
        out+="&${field%%:*}=$(echo ${value,,} | base64 | tr -d '\n')"
    done
    printf '%s&memserials=%s' "$out" "$(getMemSerials64)"
}
# Fetches this host's key and then its hostinfo reply into /tmp/hinfo.txt.
#
# A boot from USB sends usbIdentity() with both requests. When the server finds
# the host by it, the key reply names the MAC of that host, as after a
# registration (keepRegisteredMac()), and FOS asks with that one from then on.
#
# Shared by the USB boot path in bin/fog and by continueIntoTask(), so the two
# cannot drift. Leaves the MAC in $hostInfoMac and the system UUID in $sysuuid.
# That is the one of hostMacs(), and both requests send it. When it is "none",
# confirmHostByCards() decides, and the result is 1 when it finds no host.
#
# status/hostgetkey.php answers its refusals ("Invalid Tasking", "Host Invalid",
# "Host token is currently in use") as a 200 with text, so a body is a key only
# when it has the shape FOGCore::createSecToken() makes: bin2hex of 64 random
# bytes, 128 hex digits. The shape is checked rather than the refusal strings,
# so a new refusal text needs no change here.
#
# Without "strict" a missing key only prints a message and the request is still
# made, which is what the USB boot has always done. With "strict" a reply that
# is not a key returns 1 before hostinfo is asked. The reply is created 0600
# because it can hold the AD join password; an older file is removed first so it
# cannot keep a looser mode.
#
# With "&firmwarecontent=1" in $2 (a deploy whose firmware the server has just
# verified) the post carries the report token of this boot, and only a reply
# replaces it. So /tmp/fogreport.vars stays until a complete one arrives, and a
# request with no complete reply is made again, four times in all: a reply that
# was cut off counts as none. Every complete reply is final, also an HTTP error:
# 409 is the server's refusal.
#
# $1 is "strict" or empty
# $2 is extra post data for hostinfo.php, starting with "&" (optional)
# $3 is the most seconds for each request, no limit when empty
fetchHostInfo() {
    local -a limits=()
    [[ -z ${3-} ]] || limits=(--max-time "$3")
    # +x: see contentRefetch(). The key is the host's token.
    local +x key="" lastkey=""
    local keyrc=0
    local up="" tries=1 try=0 rc=0 admission=0
    local identity="" head=""
    [[ $2 == *'&firmwarecontent=1'* ]] && admission=1 tries=4
    hostInfoMac=$(hostMacs)
    if [[ $hostInfoMac == none ]]; then
        hostInfoMac=""
        rm -f /tmp/hinfo.txt
        confirmHostByCards || return 1
        hostInfoMac=$(hostMacs)
    fi
    sysuuid=$(dmidecode -s system-uuid)
    sysuuid=${sysuuid,,}
    identity=$(usbIdentity)
    head="sysuuid=${sysuuid}"
    [[ -z $identity ]] || head="${identity#&}"
    while [[ $try -lt $tries ]]; do
        try=$((try + 1))
        [[ $try -gt 1 ]] && usleep 2000000
        callServer "${web}status/hostgetkey.php" "mac=$(echo $hostInfoMac | base64)$identity" "${3-}"
        keyrc=$?
        key="$serverBody"
        if [[ -n $identity && -n ${serverHostMac-} ]]; then
            keepRegisteredMac
            hostInfoMac=$(hostMacs)
        fi
        if [[ $admission -eq 1 ]]; then
            hostInfoReplied "$serverCurlRc" || continue
            # A key that reached no hostinfo.php is still locked, and the server
            # gives no second one. So the key of the failed try is still good.
            if [[ $key =~ ^[0-9a-f]{128}$ ]]; then
                lastkey="$key"
            elif [[ -n $lastkey ]]; then
                key="$lastkey"
                keyrc=0
            fi
        fi
        # Said nothing at all when the key could not be fetched. The next call then
        # posts an empty hosttoken, and whatever comes back is written to
        # /tmp/hinfo.txt and SOURCED -- so a failure here surfaced much later, as
        # missing kernel arguments rather than as a failed request.
        [[ -z $key && $1 != strict ]] && echo " * Could not get this host's key: ${serverReason:-the server returned no key}"
        [[ $1 == strict && ( $keyrc -ne 0 || ! $key =~ ^[0-9a-f]{128}$ ) ]] && return 1
        rm -f /tmp/hinfo.txt
        [[ $admission -eq 1 ]] || rm -f /tmp/fogreport.vars
        # Left as a raw curl deliberately: -o writes a file rather than returning a
        # body, which is not what callServer is for.
        # report=1 asks for the report token (fogproject#2549). Every call sends
        # it: each hostinfo.php call replaces the task's token on the server,
        # except the image offer after a firmware check, which keeps it.
        # moveReportToken() takes it out of the reply before any caller reads it.
        # The call that asks for an upload token (contentup=1) has its token taken
        # out of the reply by moveReportToken(), into /tmp/fogcontentup.vars.
        if [[ $2 == *"&contentup=1"* ]]; then
            up="up"
            rm -f /tmp/fogcontentup.vars
            # Set before the post: from here on the server may mint a token.
            # readTaskInfo() removes it once the reply is read; fog.upload stops
            # the task while it is left (readContentUpVars()).
            : > /tmp/fogcontentup.asked
        fi
        (
            umask 077
            # +x: a kernel-line variable of this name is exported, and a local
            # keeps that. This one can hold the token.
            local +x post="${head}&mac=$hostInfoMac&hosttoken=${key}$2&report=1"
            local flags=-Ls
            [[ $admission -eq 1 ]] && flags=-fLs
            # On stdin, so the tokens are in no argument list
            fog.curl "$flags" "${limits[@]}" -o /tmp/hinfo.txt --data-binary @- "${web}service/hostinfo.php" -A '' < <(printf '%s' "$post")
            rc=$?
            if [[ $admission -eq 1 ]]; then
                hostInfoReplied $rc || exit $rc
                rm -f /tmp/fogreport.vars
            fi
            moveReportToken $up
            exit $rc
        )
        rc=$?
        [[ $admission -eq 1 ]] && ! hostInfoReplied $rc && continue
        # With "strict", a transfer that curl reports as failed is a failure even
        # when it left a file: a reply cut off mid-stream can still carry the mac
        # line and end inside a value.
        [[ $rc -ne 0 && $1 == strict ]] && return 1
        [[ -f /tmp/hinfo.txt ]]
        return
    done
    rm -f /tmp/hinfo.txt
    return 1
}
# True when curl's exit code $1 means that another try changes nothing: a
# complete reply (0, or 22 for an HTTP error with -f), or 90 (fog.curl: not the
# pinned TLS key).
hostInfoReplied() {
    [[ $1 -eq 0 || $1 -eq 22 || $1 -eq 90 ]]
}
# Fetches the secrets of the post-init and post-download scripts
# (fogproject#2607). One POST to service/fossecrets.php, once per task, before
# the post-init scripts. The token and the MAC travel in the POST body, never in
# the query string, and the body goes in on stdin, not on the command line. The
# reply is one NAME=BASE64 line for each secret. Only lines of that shape are
# kept, in /tmp/fogsecrets.vars with mode 0600. The file is never sourced.
#
# Nothing here can fail the task. A refusal (200 with an empty body), a 404 (an
# older FOG server) or any other failure leaves no file, and the scripts see no
# FOGSECRET_ variable. A registered task posts its report token; a hostless
# boot posts the boot token from the kernel line.
# The NAME shape a secret may have, for the grep in fetchFosSecrets() and the
# check in setFosSecrets().
fosSecretNameRe='[A-Z][A-Z0-9_]{0,63}'
fetchFosSecrets() {
    # +x: see contentRefetch().
    local +x body="" tok=""
    local code="" m="${hostInfoMac:-${mac-}}"
    rm -f /tmp/fogsecrets.vars /tmp/fogsecrets.raw
    [[ -n ${web-} && -n $m ]] || return 0
    # HTTPS only: over http:// the token and every secret would cross the
    # network in cleartext. An http-only server gives its scripts no secrets.
    [[ ${web,,} == https://* ]] || return 0
    tok="$(reportTokenField)"
    if [[ -n $tok ]]; then
        body="mac=$(urlEncode "$m")$tok"
    elif [[ -n ${fogtoken-} ]]; then
        body="mac=$(urlEncode "$m")&fogtoken=$(urlEncode "$fogtoken")"
    else
        return 0
    fi
    code=$(
        umask 077
        # --strict, like fetchFosScripts(): the request carries a token and
        # returns secrets, so it never falls back to -k. No -L: a redirect
        # must not carry the POST body to another host. --proto =https keeps
        # curl itself on https if a later change adds -L or rewrites web=.
        fog.curl --strict --proto =https -s --max-time 10 -o /tmp/fogsecrets.raw -w '%{http_code}' --data @- "${web}service/fossecrets.php" 2>/dev/null <<< "$body"
    )
    if [[ $code == 200 && -f /tmp/fogsecrets.raw ]]; then
        (
            umask 077
            LC_ALL=C grep -E "^${fosSecretNameRe}=[A-Za-z0-9+/]*={0,2}\$" /tmp/fogsecrets.raw > /tmp/fogsecrets.vars
        )
        [[ -s /tmp/fogsecrets.vars ]] || rm -f /tmp/fogsecrets.vars
    fi
    rm -f /tmp/fogsecrets.raw
    return 0
}
# Sets each secret as a plain shell variable FOGSECRET_<NAME>, not exported, so
# no child process sees it. The caller sources the scripts next and then runs
# unsetFosSecrets. It must stay a function that sets globals: the source stays
# at the top level of bin/fog and completeTasking(), where a script's declare is
# global. A value is decoded byte for byte, with its trailing newlines (the
# sentinel keeps $(...) from stripping them); bash cannot hold a NUL byte, so
# one is dropped. A value is never printed.
setFosSecrets() {
    # +x: see contentRefetch().
    local +x line="" val=""
    local name=""
    fosSecretNames=()
    [[ -f /tmp/fogsecrets.vars && ! -L /tmp/fogsecrets.vars ]] || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        name="${line%%=*}"
        [[ $name =~ ^${fosSecretNameRe}$ ]] || continue
        val="$(printf '%s' "${line#*=}" | base64 -d 2>/dev/null; printf x)"
        # The kernel-line loop exports every word, so a name may already carry
        # the export attribute or be a nameref. Drop both first.
        unset -n "FOGSECRET_$name" 2>/dev/null
        unset -v "FOGSECRET_$name"
        printf -v "FOGSECRET_$name" '%s' "${val%x}"
        fosSecretNames+=("FOGSECRET_$name")
    done < /tmp/fogsecrets.vars
    return 0
}
# Unsets the variables setFosSecrets set. Runs right after each source.
unsetFosSecrets() {
    local n=""
    for n in "${fosSecretNames[@]}"; do
        unset "$n"
    done
    fosSecretNames=()
    return 0
}
# Removes the secrets file. The task end and handleError both call it.
removeFosSecrets() {
    rm -f /tmp/fogsecrets.vars /tmp/fogsecrets.raw
    return 0
}
# Puts the terminal back in its normal modes. partclone turns off onlcr, icanon
# and echo, and leaves them off when a broken pipe ends it. The lines of the
# error screen then start where the line before them ended. stdin can be a pipe
# (the loops over logical volumes), so the console gets it too. No terminal is
# not an error.
resetTerminal() {
    { stty sane; stty sane </dev/console; } >/dev/null 2>&1 || :
}
# Prints an error with visible information
#
# $1 is the string to inform what went wrong
# $2 is "noreport" when the task is gone: a server that does not read the task ID
#    of a report would end the task that took its place (optional)
handleError() {
    local str="$1"
    local parts=""
    local part=""
    # First of all, so nothing below can show or send a passphrase
    forgetLuksPass
    # S99fog reads it for its last line
    touch /tmp/fog.error 2>/dev/null || :
    resetTerminal
    # A dots() line is still open: close it so the banner starts on its own line.
    [[ ${dotsOpen:-0} -eq 1 ]] && echo "Failed"
    # An open layer or mapping keeps the disk busy
    closeLayer
    closeClearKeyPart
    closeLuks
    # Before the hybrid MBR: sfdisk writes the MBR of a GPT disk too.
    restoreSourceTableOnError
    # fos#283: put back a hybrid MBR that a resizable capture made protective
    restoreHybridSourceOnError
    # The token must not outlive the task, report or no report.
    contentCleanup
    removeFosSecrets
    echo "##############################################################################"
    echo "#                                                                            #"
    echo "#                         An error has been detected!                        #"
    echo "#                                                                            #"
    echo "##############################################################################"
    echo "Init Version: $initversion"
    echo -e "$str\n"
    # The task list keeps this screen (fogproject#4012). Before the report, which
    # ends the task, and before the kernel variables below.
    [[ -n $isdebug || ${2-} == noreport ]] || timeout 12 fog.screenreporter "$mac" "$web" last </dev/null >/dev/null 2>&1 || :
    # The report token (fogproject#2549) ends with the task too.
    rm -f /tmp/fogreport.vars
    [[ ${2-} == noreport ]] || reportToServer error "$str"
    echo "Kernel variables and settings:"
    # The boot token is a credential for one active task, so it is masked here.
    cat /proc/cmdline | sed -e 's/fogtoken=[^ ]*/fogtoken=[hidden]/' -e 's/ad.*=.* //g'
    # The source of a resizable capture: after the message, because it is slow
    growSourceBackOnError
    finishSourceRecordOnError
    # Last, so it is still on the screen while the computer waits (fogproject#4012).
    printClientAddresses
    if [[ -z $isdebug ]]; then
        echo "##############################################################################"
        echo "#                                                                            #"
        if powersOffAtEnd; then
            echo "#                    Computer will power off in 1 minute                     #"
        else
            echo "#                      Computer will reboot in 1 minute                      #"
        fi
        echo "#                                                                            #"
        echo "##############################################################################"
        usleep 60000000
    else
        debugPause
    fi
    exit 1
}
# Prints a visible banner describing an issue but not breaking
#
# $1 The string to inform the user what the problem is
handleWarning() {
    local str="$1"
    resetTerminal
    # A dots() line is still open: close it so the banner starts on its own line.
    # The task goes on after a warning, so the line reads Warning, not Failed.
    [[ ${dotsOpen:-0} -eq 1 ]] && echo "Warning"
    echo "##############################################################################"
    echo "#                                                                            #"
    echo "#                        A warning has been detected!                        #"
    echo "#                                                                            #"
    echo "##############################################################################"
    echo -e "$str"
    reportToServer warning "$str"
    # For the screen only, so it is not part of the report (fogproject#4012).
    printClientAddresses
    echo "##############################################################################"
    echo "#                                                                            #"
    echo "#                          Will continue in 1 minute                         #"
    echo "#                                                                            #"
    echo "##############################################################################"
    usleep 60000000
    debugPause
}
# Re-reads the partition table of the disk passed
#
# $1 is the disk
runPartprobe() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    umount /ntfs /bcdstore >/dev/null 2>&1
    udevadm settle
    blockdev --rereadpt $disk >/dev/null 2>&1
    [[ ! $? -eq 0 ]] && handleError "Failed to read back partitions (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Sends a command list to a file for use when debugging
#
# $1 The string of the command needed to run.
debugCommand() {
    local str="$1"
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            echo -e "$str" >> /tmp/cmdlist
            ;;
    esac
}
# Escapes the passed item where needed
#
# $1 the item that needs to be escaped
escapeItem() {
    local item="$1"
    echo $item | sed -r 's%/%\\/%g'
}
# uploadFormat
# Description:
# Tells the system what format to upload in, whether split or not.
# Expects first argument to be the fifo to send to.
# Expects part of the filename in the case of resizable
#    will append 000 001 002 automatically
#
# $1 The fifo name (file in file out)
# $2 The file to upload into on the server
# $3 "bare" when the caller renames <file>.000 to <file> later. Only the
#    HTTPS upload reads it: the node has no rename, so the first piece goes to
#    the node as <file> (fogproject#3028).
uploadFormat() {
    local fifo="$1"
    local file="$2"
    [[ -z $fifo ]] && handleError "Missing file in file out (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "Missing file name to store (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ ! -e $fifo ]] && mkfifo $fifo >/dev/null 2>&1
    if contentUpOn; then
        uploadFormatContent "$fifo" "${file##*/}" "$3"
        return 0
    fi
    local cores=$(nproc)
    cores=$((cores - 1))
    [[ $cores -lt 1 ]] && cores=1
    case $imgFormat in
        # Formats 5 and 6 use fogzchunk: one zstd frame per content-defined chunk, so a recapture shares most frames with the last one (FOGProject/fogproject#2331).
        6)
            # ZSTD Split files compressed.
            ( set -o pipefail; fogzchunk --ultra $PIGZ_COMP < $fifo | split -a 3 -d -b 200m - ${file}. ) &
            ;;
        5)
            # ZSTD compressed.
            fogzchunk --ultra $PIGZ_COMP < $fifo > ${file}.000 &
            ;;
        4)
            # Split files uncompressed.
            ( set -o pipefail; cat $fifo | split -a 3 -d -b 200m - ${file}. ) &
            ;;
        3)
            # Uncompressed.
            cat $fifo > ${file}.000 &
            ;;
        2)
            # GZip/piGZ Split file compressed.
            ( set -o pipefail; pigz $PIGZ_COMP < $fifo | split -a 3 -d -b 200m - ${file}. ) &
            ;;
        *)
            # GZip/piGZ Compressed.
            pigz $PIGZ_COMP < $fifo > ${file}.000 &
        ;;
    esac
    formatPID=$!
}
# uploadFormat() for the HTTPS upload (fogproject#3028). The compressor and the
# split choice of each format are the same, but every output file goes to the
# node through contentPutStream() and never to disk. The 200 MiB split (209715200
# bytes, as split -b 200m) is a read loop in contentPut(), because each part is
# uploaded as it is cut. This subshell runs in the background, so a failure
# there writes the error file (contentUpFail()) and the capture path reports it
# once. Sets $formatPID, as uploadFormat() does.
#
# $1 is the fifo
# $2 is the file name, without a folder
# $3 is "bare" or empty (see uploadFormat())
uploadFormatContent() {
    local fifo="$1"
    local name="$2"
    local bare="$3"
    rm -f "$contentUpDir/.error"
    (
        set -o pipefail
        contentUpInPipe=1
        case $imgFormat in
            6) fogzchunk --ultra $PIGZ_COMP < $fifo | contentPutStream "$name" "$bare" 209715200 ;;
            5) fogzchunk --ultra $PIGZ_COMP < $fifo | contentPutStream "$name" "$bare" ;;
            4) cat $fifo | contentPutStream "$name" "$bare" 209715200 ;;
            3) cat $fifo | contentPutStream "$name" "$bare" ;;
            2) pigz $PIGZ_COMP < $fifo | contentPutStream "$name" "$bare" 209715200 ;;
            *) pigz $PIGZ_COMP < $fifo | contentPutStream "$name" "$bare" ;;
        esac
    ) &
    formatPID=$!
}
# Prints a number of logical sectors, as sfdisk counts them, in blocks of 512
# bytes, as dd counts them here. Returns 1 when the sector size is not known.
#
# $1 is the number of sectors
# $2 is the size of a logical sector in bytes
sectorsToBlocks() {
    [[ $2 =~ ^[1-9][0-9]*$ ]] || return 1
    echo $(($1 * $2 / 512))
}
# Thank you, fractal13 Code Base
#
# Save enough MBR and embedding area to capture all of GRUB
# Strategy is to capture EVERYTHING before the first partition.
# Then, leave a marker that this is a GRUB MBR for restoration.
# We could get away with less storage, but more details are required
# to parse the information correctly.  It would make the process
# more complicated.
#
# See the discussion about the diskboot.img and the sector list
# here: http://banane-krumm.de/bootloader/grub2.html
#
# Expects:
# the device name (e.g. /dev/sda) as the first parameter,
# the disk number (e.g. 1) as the second parameter
# the directory to store images in (e.g. /image/dev/xyz) as the third parameter
#
# $1 is the disk
# $2 is the disk number
# $3 is the image path to save the file to.
# $4 is the determinator of sgdisk use or not
#
# Leaves the table in $sfdiskTable, for a caller that saves it too. It is empty
# for a disk on which the kernel has no partitions.
saveGRUB() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local sgdisk="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # A failed read must not look like a disk without partitions: the image would
    # not have the boot loader
    local parts=""
    local table=""
    sfdiskTable=""
    getPartitions "$disk"
    if [[ -n $parts ]]; then
        readSfdiskTable "$disk"
        table="$sfdiskTable"
    else
        table=$(flock $disk sfdisk -d $disk 2>/dev/null)
    fi
    # Determine the number of sectors to copy
    # Hack Note: print $4+0 causes the column to be interpretted as a number
    #            so the comma is tossed
    local count=$(echo "$table" | awk '/start=[ ]*[1-9]/{print $4+0}' | sort -n | head -n1)
    local has_grub=$(dd if=$disk bs=512 count=1 2>&1 | grep -i 'grub')
    local hasgrubfilename=""
    if [[ -n $has_grub ]]; then
        hasGrubFileName "$imagePath" "$disk_number" "$sgdisk"
        touch $hasgrubfilename >/dev/null 2>&1 || captureFileFailed "the GRUB marker" "$disk" "$hasgrubfilename"
    fi
    if [[ -n $count ]]; then
        # An sfdisk before 2.35 does not print the size
        local sectorsize=$(echo "$table" | awk '/^sector-size:/{print $2}')
        [[ -n $sectorsize ]] || sectorsize=$(blockdev --getss $disk 2>/dev/null)
        count=$(sectorsToBlocks "$count" "$sectorsize")
        if [[ -z $count ]]; then
            echo "Failed"
            debugPause
            handleError "Could not read the sector size of $disk. Check this disk, or capture with the Raw image type. (${FUNCNAME[0]})"
        fi
    fi
    # Ensure that no more than 1MiB of data is copied (already have this size used elsewhere)
    [[ $count -gt 2048 ]] && count=2048
    local mbrfilename=""
    MBRFileName "$imagePath" "$disk_number" "mbrfilename" "$sgdisk"
    # Without a count the disk has no partitions, and there is nothing to save
    local dderror=""
    dderror=$(dd if=$disk of=$mbrfilename count=$count bs=512 2>&1 >/dev/null)
    local ddstatus=$?
    # The recovery record belongs to this disk, not to the image
    local record=$(sourceRecordPlace <<< "$table")
    [[ -z $count || -z $record || ! -s $mbrfilename ]] || clearSourceRecord "$mbrfilename" "$record" || captureFileFailed "the boot loader" "$disk" "$mbrfilename"
    [[ $ddstatus -eq 0 || -z $count ]] && return 0
    # dd names the side that failed. A source with a bad sector here does not
    # stop the capture, as before, but says so.
    [[ $dderror == *"$disk"* ]] || captureFileFailed "the boot loader" "$disk" "$mbrfilename"
    echo
    echo " * Could not read all of the boot loader of $disk, so the image does not have all of it. Check this disk."
}
# Clears the text "EFI PART" of an old GPT in d<N>.mbr of an MBR disk. The disk
# keeps it. A deploy of an older FOS takes an image with that text for a GPT one,
# erases the disk and stops. fixparts removes an
# old GPT, but it does not run when only this header is left and it is damaged.
#
# $1 is the disk
# $2 is the file
clearOldGPTText() {
    [[ $(dd if=$2 bs=1 skip=512 count=8 2>/dev/null | tr -d '\0') == "EFI PART" ]] || return 0
    dd if=/dev/zero of=$2 bs=1 seek=512 count=8 conv=notrunc,fsync >/dev/null 2>&1 || captureFileFailed "the boot loader" "$1" "$2"
}
# Stops a capture that could not write one of the small files of the image
#
# $1 is what the file holds
# $2 is the disk
# $3 is the file
captureFileFailed() {
    echo "Failed"
    debugPause
    handleError "Could not save $1 of $2 to $3. Check the free space and the permissions of the image folder. (${FUNCNAME[1]})"
}
# Checks for the existence of the grub embedding area in the image directory.
# Echos 1 for true, and 0 for false.
#
# Expects:
# the device name (e.g. /dev/sda) as the first parameter,
# the disk number (e.g. 1) as the second parameter
# the directory images stored in (e.g. /image/xyz) as the third parameter
# $1 is the disk
# $2 is the disk number
# $3 is the image path
# $4 is the sgdisk determinator
hasGRUB() {
    local disk_number="$1"
    local imagePath="$2"
    local sgdisk="$3"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local hasgrubfilename=""
    hasGrubFileName "$imagePath" "$disk_number" "$sgdisk"
    hasGRUB=0
    [[ -e $hasgrubfilename ]] && hasGRUB=1
}
# Restore the grub boot record and all of the embedding area data
# necessary for grub2.
#
# Expects:
# the device name (e.g. /dev/sda) as the first parameter,
# the disk number (e.g. 1) as the second parameter
# the directory images stored in (e.g. /image/xyz) as the third parameter
# $1 is the disk
# $2 is the disk number
# $3 is the image path
# $4 is the sgdisk determinator
restoreGRUB() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local sgdisk="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local tmpMBR=""
    MBRFileName "$imagePath" "$disk_number" "tmpMBR" "$sgdisk"
    # The size of the file, not the blocks that it uses: a sparse or compressed
    # file on the share uses fewer, and a file of 512 bytes uses 8.
    local count=$(stat -c %s $tmpMBR 2>/dev/null)
    count=$(((count + 511) / 512))
    # Never into the first partition: a deploy of the MBR only does not write its
    # data again. The GPT backup in d<N>.mbr has 35 blocks, and a partition can
    # start at 34. sgdisk reads that backup from the file, not from the disk.
    local first=$(imageFirstStart "$imagePath" "$disk_number")
    if [[ -n $first ]]; then
        first=$(sectorsToBlocks "$first" "$(blockdev --getss $disk 2>/dev/null)")
        if [[ -z $first ]]; then
            echo "Failed"
            debugPause
            handleError "Could not read the sector size of $disk, so FOS did not write the boot loader. Check this disk. (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        [[ $count -gt $first ]] && count=$first
    fi
    dd if=$tmpMBR of=$disk bs=512 count=$count >/dev/null 2>&1
    runPartprobe "$disk"
}
# Waits for enter if system is debug type
debugPause() {
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            echo " * Press [Enter] key to continue"
            read  -p "$*"
            ;;
        *)
            return
            ;;
    esac
}
# Leaves the results of a task on the screen before the task ends. A debug task
# waits for a person. Any other one goes on by itself after 10 seconds, so a room
# of computers needs nobody at the keyboard (fogproject#4438).
resultPause() {
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            debugPause
            ;;
        *)
            echo " * Press [Enter] key to continue, or wait 10 seconds"
            read -t 10 -p "" || :
            ;;
    esac
}
# Tells the server that this task runs, and asks if the task is still there
# (fogproject#4443). The task then shows as "in progress".
#
# Returns
#   0 the server says go. Also when this boot had no task: a boot menu entry runs
#     as before. A task boot has taskinfo=1 on the kernel line, or a report
#     token (USB).
#   1 the server says three times in a row that the task is gone, so somebody
#     canceled it.
#   2 the server did not say go: it gave no answer, or 12 other answers. FOS
#     cannot know if the task was canceled.
#
# $1 is how many requests in a row may get no answer, 3 when empty. One lost
# answer does not count for a canceled task: FOS asks again.
#
# $fogtaskid comes from hostinfo.php of a newer server. With it the server also
# answers "gone" when another task replaced this one. A debug task sends it too:
# goIsForThisTask() trusts the go for this ID, and the disk is changed after it.
taskStarted() {
    local try gone=0 silent=0
    local maxSilent="${1:-3}"
    dots "Attempting to checkin"
    sysuuid=$(dmidecode -s system-uuid)
    sysuuid=${sysuuid,,}
    for try in {1..12}; do
        [[ $try -eq 1 ]] || usleep 5000000
        # 30 seconds at most: a server that takes the request and never answers
        # must not hold the task.
        callServer "${web}service/Pre_Stage1.php" "sysuuid=${sysuuid}&mac=$mac$(sbStateField)$(taskIdField debug)" 30
        if [[ $serverBody == "##@GO" ]]; then
            echo "Done"
            debugPause
            return 0
        fi
        if [[ $serverTask == none && -n $serverBody ]]; then
            gone=$((gone + 1))
            silent=0
        elif [[ -z $serverBody ]]; then
            silent=$((silent + 1))
        else
            gone=0
            silent=0
        fi
        [[ $gone -lt 3 && $silent -lt $maxSilent ]] || break
    done
    echo "Failed"
    echo " * The server answered: ${serverReason:-$serverBody}"
    debugPause
    [[ ${taskinfo-} == 1 || -n $(reportTokenField) ]] || return 0
    [[ $gone -lt 3 ]] || return 1
    return 2
}
# Prints what a wipe or a password reset does: the mode, the kind of wipe and the
# account. The kernel line and the server can write one value in two ways.
#
# $1 is more text to write in the one way, before it (optional)
taskKind() {
    local kind="${1-}${mode-}|${wipemode-}|${winuser-}"
    kind="${kind//\\/}"
    kind="${kind//"+_+"/ }"
    printf '%s' "${kind/|fastwipe|/|fast|}"
}
# Prints the taskKind() of the settings in file $1, without the current ones. $2
# is the function that prints, taskKind when empty
taskKindIn() {
    (unset hostname type img imgid osid mode wipemode winuser; . "$1" >/dev/null 2>&1; "${2:-taskKind}")
}
# Checks that the go of taskStarted is for this task. Returns 0 when it is, 1 when
# the server has another task now, 2 when the server gives no task settings.
#
# With a task ID the server checks the ID. The ID came with the settings that FOS
# read at boot, so those must be for this kind of task too: the task can have
# changed after the boot menu. Without an ID (an older server, or a boot that
# could not read its settings) the server says go for any task of the host, so
# also for a capture that replaced this wipe. FOS then reads the settings again.
#
# It runs after the go, so that no change between the two goes unseen. A key that
# got lost blocks the request for 120 seconds, so FOS tries for longer than that.
goIsForThisTask() {
    local try now=""
    [[ ${taskinfo-} == 1 || -n $(reportTokenField) ]] || return 0
    if [[ -n ${fogtaskid-} ]]; then
        [[ $boottype == usb || $(taskKindIn /tmp/hinfo.continue) == "$(taskKind)" ]]
        return
    fi
    for try in {1..26}; do
        [[ $try -eq 1 ]] || usleep 5000000
        if fetchHostInfo strict "&taskinfo=1" 30 && grep -q '^\[\[ -z \$mac \]\] && export mac=' /tmp/hinfo.txt; then
            now=$(taskKindIn <(hostInfoStatements split /dev/null /tmp/hinfo.txt))
            rm -f /tmp/hinfo.txt
            [[ $now == "$(taskKind)" ]]
            return
        fi
        rm -f /tmp/hinfo.txt
    done
    return 2
}
# Lets a task change the disk only when the server says go. Without an answer
# somebody may have canceled the task, so FOS changes nothing (fogproject#4450).
# It asks for at least 55 seconds, so a short network problem stops no task.
#
# Not handleError: a server that does not read the task ID of its report would
# fail the task that replaced this one. A task with no answer stays in FOG, and starts again
# at the next network boot.
#
# $1 is what FOS did not do
startOrStop() {
    local status=0
    local kind=0
    # Somebody typed the command in the shell of another debug task. No task in
    # FOG asked for it, so there is nothing to confirm.
    [[ ${isdebug-} == [Yy]?([Ee][Ss]) && ${mode-} != wipe && ${mode-} != winpassreset && ${mode-} != enrollsb && ${mode-} != enrollsbforce ]] && return 0
    echo " * Asking the FOG server if this task may start. Without an answer this takes some minutes."
    taskStarted 12 || status=$?
    [[ $status -ne 0 ]] || goIsForThisTask || kind=$?
    [[ $kind -eq 0 ]] || status=$((kind + 2))
    [[ $status -ne 0 ]] || return 0
    # S99fog then does not say that the task is complete.
    touch /tmp/fog.unfinished 2>/dev/null
    contentCleanup
    rm -f /tmp/fogreport.vars
    removeFosSecrets
    case $status in
        1)
            echo -e "\n * This task was canceled in FOG, so $1.\n"
            ;;
        3)
            echo -e "\n * FOG has another task for this computer now, so $1.\n"
            ;;
        4)
            echo -e "\n * The FOG server did not give this computer its task settings, so $1."
            echo " * If FOG_HOSTKEY_ALLOWED_SOURCES is set in the FOG Settings, it must include the address of this computer."
            echo " * If it is empty, leave it empty."
            echo -e " * The task stays in FOG, and starts again at the next network boot.\n"
            ;;
        *)
            echo -e "\n * The FOG server did not confirm this task, so $1."
            echo -e " * If the task is still in FOG, it starts again at the next network boot.\n"
            ;;
    esac
    resultPause
    exit 1
}
# Check an ext2/3/4 volume.
#
# $1 is the partition
# e2fsck's exit code is a bitmask: 0 = clean, 1 = errors corrected, 2 = errors
# corrected and a reboot is advised (moot on an unmounted volume), 4 and up =
# errors left uncorrected or an operational error. So under 4 is a pass. Exit 1
# after -p or -y means the volume is now good, for example quota usage that e2fsck
# repaired after an unclean shutdown. Treating any non-zero code as a failure
# stopped a capture of a volume that e2fsck had just fixed. Preen first; if that
# leaves errors, run once more with -y. Output goes to /tmp/e2fsck.txt for the
# caller's error message. Returns 0 when the volume is clean, 1 when it is not.
checkExtfs() {
    local dev="$1"
    [[ -z $dev ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    e2fsck -fp "$dev" >/tmp/e2fsck.txt 2>&1
    [[ $? -lt 4 ]] && return 0
    e2fsck -fy "$dev" >>/tmp/e2fsck.txt 2>&1
    [[ $? -lt 4 ]] && return 0
    return 1
}
# Handle the exit status of the immediately-preceding command using the shared
# Done/Failed idiom. Usage:
#   checkStatus <status> <success-mode> <error-message> [extra handleError args...]
# <success-mode> controls what is emitted when <status> is 0:
#   done        -> echo "Done"
#   done-pause  -> echo "Done"; debugPause
#   silent      -> emit nothing
# On any non-zero status: echo "Failed"; debugPause; handleError <message> <extra...>.
# The caller expands ${FUNCNAME[0]} and $* into <error-message> itself, so the
# function name and args shown match the original inline case block exactly.
checkStatus() {
    local status="$1" mode="$2" msg="$3"
    shift 3
    case $status in
        0)
            case $mode in
                done)
                    echo "Done"
                    ;;
                done-pause)
                    echo "Done"
                    debugPause
                    ;;
                silent)
                    ;;
            esac
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "$msg" "$@"
            ;;
    esac
}
debugEcho() {
    local str="$*"
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            echo "$str"
            ;;
        *)
            return
            ;;
    esac
}
majorDebugEcho() {
    [[ $ismajordebug -ge 1 ]] && echo "$*"
}
majorDebugPause() {
    [[ ! $ismajordebug -gt 0 ]] && return
    echo " * Press [Enter] key to continue"
    read -p "$*"
}
# Build "$imagePath/d<disk_number>.<suffix>" into the named variable. Validation
# errors report the calling helper (FUNCNAME[1]), not this generator.
partitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local suffix="$3"
    local __outvar="$4"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[1]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[1]})\n   Args Passed: $*"
    printf -v "$__outvar" '%s' "$imagePath/d${disk_number}.${suffix}"
}
swapUUIDFileName() { partitionFileName "$1" "$2" "original.swapuuids" swapuuidfilename; }
sfdiskPartitionFileName() { partitionFileName "$1" "$2" "partitions" sfdiskoriginalpartitionfilename; }
sfdiskLegacyOriginalPartitionFileName() { partitionFileName "$1" "$2" "original.partitions" sfdisklegacyoriginalpartitionfilename; }
sfdiskMinimumPartitionFileName() { partitionFileName "$1" "$2" "minimum.partitions" sfdiskminimumpartitionfilename; }
fixedSizePartitionsFileName() { partitionFileName "$1" "$2" "fixed_size_partitions" fixed_size_file; }
hybridMBRFileName() { partitionFileName "$1" "$2" "hybrid" hybridmbrfilename; }
sfdiskOriginalPartitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sfdiskPartitionFileName "$imagePath" "$disk_number"
}
hasGrubFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local sgdisk="$3"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    hasgrubfilename="$imagePath/d${disk_number}.has_grub"
    [[ -n $sgdisk ]] && hasgrubfilename="$imagePath/d${disk_number}.grub.mbr"
}
MBRFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local varVar="$3"
    local sgdisk="$4"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $varVar ]] && handleError "No variable to set passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local mbr=""
    local hasGRUB=0
    hasGRUB "$disk_number" "$imagePath" "$sgdisk"
    [[ -n $sgdisk && $hasGRUB -eq 1 ]] && mbr="$imagePath/d${disk_number}.grub.mbr" || mbr="$imagePath/d${disk_number}.mbr"
    case $type in
        down)
            [[ ! -f $mbr && -n $mbrfile ]] && mbr="$mbrfile"
            printf -v "$varVar" "$mbr"
            [[ -z $mbr ]] && handleError "Image store corrupt, unable to locate MBR, no default file specified (${FUNCNAME[0]})\n    Args Passed: $*\n    $varVar Variable set to: ${!varVar}"
            [[ ! -f $mbr ]] && handleError "Image store corrupt, unable to locate MBR, no file found (${FUNCNAME[0]})\n    Args Passed: $*\n    Variable set to: ${!varVar}\n    $varVar Variable set to: ${!varVar}"
            ;;
        up)
            printf -v "$varVar" "$mbr"
            ;;
    esac
}
EBRFileName() {
    local path="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local part_number="$3"    # e.g. 5
    [[ -z $path ]] && handleError "No path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part_number ]] && ebrfilename="" || ebrfilename="$path/d${disk_number}p${part_number}.ebr"
}
tmpEBRFileName() {
    local disk_number="$1"
    local part_number="$2"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part_number ]] && handleError "No partition number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local ebrfilename=""
    EBRFileName "/tmp" "$disk_number" "$part_number"
    tmpebrfilename="$ebrfilename"
}
lvmFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local part_number="$3"    # e.g. 2
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part_number ]] && handleError "No partition number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    lvmfilename="$imagePath/d${disk_number}p${part_number}.lvm"
}
lvmVgcfgFileName() {
    local lvmfilename=""
    lvmFileName "$1" "$2" "$3"
    lvmvgcfgfilename="${lvmfilename}.vgcfg"
}
# The file system in a LUKS partition
luksImageFileName() {
    local lvmfilename=""
    lvmFileName "$1" "$2" "$3"
    luksimagefilename="${lvmfilename%.lvm}.luks.img"
}
lvmLVImageFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local part_number="$3"    # e.g. 2
    local lv_name="$4"    # e.g. root
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part_number ]] && handleError "No partition number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $lv_name ]] && handleError "No logical volume name passed (${FUNCNAME[0]})\n   Args Passed: $*"
    lvmlvimagefilename="$imagePath/d${disk_number}p${part_number}.${lv_name}.img"
}
# Saves the partition table of the disk to a file of the image, and reads the
# file back: on a full share it is empty or cut, and that is no image. A capture
# of all disks can have a disk without partitions, and its table can be empty.
#
# $1 is the disk
# $2 is the file
# $3 is the table, when this step has read it already (readSfdiskTable)
saveImageTable() {
    local sfdiskTable="$3"
    local parts=""
    getPartitions "$1"
    if [[ -n $sfdiskTable || -n $parts ]]; then
        [[ -n $sfdiskTable ]] || readSfdiskTable "$1"
        writeSfdiskTable "$2" || captureFileFailed "the partition table" "$1" "$2"
        return 0
    fi
    flock $1 sfdisk -d $1 2>/dev/null > $2
    [[ $(flock $1 sfdisk -d $1 2>/dev/null) == "$(cat $2 2>/dev/null)" ]] || captureFileFailed "the partition table" "$1" "$2"
}
# Writes the backup of a GPT over the start of d<N>.mbr. The rest of that file
# must stay: without GRUB, saveGRUB put the sectors before the first partition in
# it, and a deploy writes them all back (restoreGRUB). sgdisk exits 0 when it
# cannot write or when a full disk cuts its file, so it writes to RAM first.
#
# $1 is the disk
# $2 is the file
saveGPTBackup() {
    local disk="$1"
    local file="$2"
    local backup="/tmp/gpt.backup"
    local entries=""
    local size=0
    rm -f $backup >/dev/null 2>&1
    if sgdisk -b $backup $disk >/dev/null 2>&1; then
        # Three sectors (the MBR and both headers), then the entries of 128
        # bytes. The first header has their number at byte 80.
        entries=$(od -An -tu4 -j592 -N4 $backup 2>/dev/null)
        size=$(stat -c %s $backup 2>/dev/null)
    fi
    if [[ -z $entries || $size -lt $((1536 + entries * 128)) ]]; then
        echo "Failed"
        debugPause
        handleError "Error trying to save GPT partition tables: sgdisk could not read $disk or could not write $backup. (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    # fsync: a full share can report the error late
    dd if=$backup of=$file bs=512 conv=notrunc,fsync >/dev/null 2>&1
    [[ $? -eq 0 && $(head -c $size $file 2>/dev/null | md5sum) == "$(md5sum < $backup)" ]] || captureFileFailed "the GPT" "$disk" "$file"
    rm -f $backup >/dev/null 2>&1
}
#
# Works for MBR/DOS or GPT style partition tables
# Only saves PT information if the type is "all" or "mbr"
#
# For MBR/DOS style PT
#   Saves the MBR as everything before the start of the first partition (512+ bytes)
#      This includes the DOS MBR or GRUB.  Don't know about other bootloaders
#      This includes the 4 primary partitions
#   The EBR of extended and logical partitions is actually the first 512 bytes of
#      the partition, so we don't need to save/restore them here.
#
#
savePartitionTablesAndBootLoaders() {
    local disk="$1"                    # e.g. /dev/sda
    local disk_number="$2"                 # e.g. 1
    local imagePath="$3"               # e.g. /net/dev/foo
    local osid="$4"                    # e.g. 50
    local imgPartitionType="$5"
    local sfdiskfilename="$6"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $osid ]] && handleError "No osid passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No img part type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ -z $sfdiskfilename ]]; then
        sfdiskPartitionFileName "$imagePath" "$disk_number"
        sfdiskfilename="$sfdiskoriginalpartitionfilename"
    fi
    local hasgpt=0
    hasGPT "$disk"
    local have_extended_partition=0  # e.g. 0 or 1-n (extended partition count)
    local sfdiskTable=""               # saveGRUB reads it, saveImageTable saves it
    local strdots=""
    [[ $hasgpt -eq 0 ]] && have_extended_partition=$(flock $disk sfdisk -l $disk 2>/dev/null | egrep "^${disk}.* (Extended|W95 Ext'd \(LBA\))$" | wc -l)
    runPartprobe "$disk"
    case $hasgpt in
        0)
            strdots="Saving Partition Tables (MBR)"
            case $osClass in
                winother|linux)
                    [[ $disk_number -eq 1 ]] && strdots="Saving Partition Tables and GRUB (MBR)"
                    ;;
            esac
            dots "$strdots"
            saveGRUB "$disk" "$disk_number" "$imagePath"
            clearOldGPTText "$disk" "$imagePath/d${disk_number}.mbr"
            saveImageTable "$disk" "$sfdiskfilename" "$sfdiskTable"
            echo "Done"
            debugPause
            [[ $have_extended_partition -ge 1 ]] && saveAllEBRs "$disk" "$disk_number" "$imagePath"
            echo "Done"
            ;;
        1)
            dots "Saving Partition Tables (GPT)"
            saveGRUB "$disk" "$disk_number" "$imagePath" "true"
            saveGPTBackup "$disk" "$imagePath/d${disk_number}.mbr"
            # fos#283: a hybrid MBR is recorded in d<N>.hybrid, and d<N>.mbr
            # keeps a protective one so a deploy never writes the source's
            # hybrid LBAs. A resizable capture recorded it already.
            local table_type=""
            local hybridmbrfilename=""
            getPartitionTableType "$disk"
            hybridMBRFileName "$imagePath" "$disk_number"
            [[ ! -f $hybridmbrfilename && $table_type == GPT-HYBRID ]] && saveHybridMBR "$disk" "$imagePath" "$disk_number"
            if [[ -f $hybridmbrfilename || $table_type == GPT-HYBRID ]]; then
                writeMBRTable "$imagePath/d${disk_number}.mbr" "$(protectiveTableHex "$(getDiskSectorCount "$disk")")" || captureFileFailed "the protective MBR" "$disk" "$imagePath/d${disk_number}.mbr"
            fi
            saveImageTable "$disk" "$sfdiskfilename" "$sfdiskTable"
            echo "Done"
            ;;
    esac
    runPartprobe "$disk"
    debugPause
}
clearPartitionTables() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ $nombr -eq 1 ]] && return
    dots "Erasing current MBR/GPT Tables"
    sgdisk -Z $disk >/dev/null 2>&1
    case $? in
        0)
            echo "Done"
            ;;
        2)
            echo "Done, but cleared corrupted partition."
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Error trying to erase partition tables (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    runPartprobe "$disk"
    debugPause
}
# Prints the number of the LBA format that gives an NVMe disk the wanted logical
# sector size, or nothing: not an NVMe disk, or no metadata-free match.
#
# $1 is the disk (e.g. /dev/nvme0n1)
# $2 is the wanted logical sector size in bytes
nvmeMatchingLbaf() {
    local disk="$1"
    local wantsize="$2"
    [[ $disk == *[Nn][Vv][Mm][Ee]* ]] || return 0
    # `nvme id-ns` prints one line per LBA format, e.g.
    #   lbaf  1 : ms:0   lbads:12 rp:0x2 (in use)
    # where the logical block size is 2^lbads bytes. Pick the first metadata-free
    # (ms:0) format whose size equals the image's sector size.
    nvme id-ns "$disk" 2>/dev/null | awk -v want="$wantsize" '
        $1 == "lbaf" {
            idx = $2; sub(/:$/, "", idx); ms = ""; lbads = ""
            for (i = 3; i <= NF; i++) {
                if ($i ~ /^ms:/)    ms = substr($i, 4)
                if ($i ~ /^lbads:/) lbads = substr($i, 7)
            }
            if (ms == 0 && lbads != "" && 2 ^ lbads == want) { print idx; exit }
        }'
}
# Low-level reformats an NVMe namespace to a target logical sector size when the
# device exposes a matching LBA format, so an image captured at that sector size
# can deploy to it. Returns 0 only after the reformat is confirmed to have taken
# effect; returns non-zero (leaving the disk untouched) for a non-NVMe device, a
# device with no matching metadata-free LBA format, or any reformat failure, so
# the caller can fall back to refusing the deploy.
#
# Each disk has its own warning and countdown of 60 seconds. The exception is a
# multicast deploy with its first stream open (mcConnectFirst). The whole
# session waits then, and the sender drops this computer when it waits too long.
# So the first warning names every disk of an mpa deploy that needs a reformat,
# and one countdown serves them all. $nvmeWarned holds the disks it named. A
# disk that is not in it gets its own warning and countdown, because no disk may
# be formatted before a person could stop it.
#
# $1 is the disk (e.g. /dev/nvme0n1)
# $2 is the wanted logical sector size in bytes (the image's sector size)
nvmeReformatToSectorSize() {
    local disk="$1"
    local wantsize="$2"
    local lbaf=$(nvmeMatchingLbaf "$disk" "$wantsize")
    [[ -z $lbaf ]] && return 1
    if [[ ${mcFirstOpen:-} != yes || " ${nvmeWarned:-} " != *" $disk "* ]]; then
        local names="$disk"
        local label="$disk"
        local other=""
        local othernumber=0
        local othersize=""
        local otherwant=""
        echo ""
        echo " *** Logical sector-size mismatch on $disk ***"
        echo "   This image was captured with ${wantsize}-byte logical sectors."
        echo "   $disk is an NVMe device that exposes a matching ${wantsize}-byte LBA format (lbaf $lbaf)."
        echo "   FOS will LOW-LEVEL REFORMAT this namespace to ${wantsize}-byte sectors so the image can deploy."
        echo "   This ERASES the drive (the deploy would erase it regardless) and cannot be undone."
        if [[ ${mcFirstOpen:-} == yes && $imgType == mpa ]]; then
            # preparePartitions numbers $disks from 1 in this order, and
            # validateImageSectorSize makes the same comparison for each.
            for other in $disks; do
                let othernumber+=1
                [[ $other == "$disk" ]] && continue
                othersize=$(blockdev --getss $other 2>/dev/null)
                otherwant=$(imageSectorSize "$imagePath" "$othernumber")
                [[ -z $othersize || -z $otherwant || $otherwant -eq $othersize ]] && continue
                [[ -z $(nvmeMatchingLbaf "$other" "$otherwant") ]] && continue
                echo "   FOS will also REFORMAT and ERASE $other, to ${otherwant}-byte sectors."
                names="$names $other"
                # The countdown rewrites one line. A list of disks could wrap
                # there, and each second would push the warning off the screen.
                label="all disks named above"
            done
            nvmeWarned="${nvmeWarned:-} $names"
        fi
        echo ""
        echo " You have 60 seconds to power off this computer to cancel!"
        local s=""
        for ((s = 60; s > 0; s--)); do
            printf "\r   Reformatting %s in %2d second(s)...  " "$label" "$s"
            usleep 1000000
        done
        printf "\n"
    fi
    dots "Reformatting $disk to ${wantsize}-byte sectors"
    nvme format "$disk" --lbaf="$lbaf" --force >/dev/null 2>&1
    local fmtexit=$?
    if [[ $fmtexit -ne 0 ]]; then
        echo "Failed"
        return 1
    fi
    runPartprobe "$disk"
    local newsize=$(blockdev --getss "$disk" 2>/dev/null)
    if [[ $newsize -ne $wantsize ]]; then
        echo "Failed"
        return 1
    fi
    echo "Done"
    return 0
}
# Reports (on stdout) the wipe-relevant class of the disk passed: "nvme" for an
# NVMe namespace, "ssd" for a non-rotational (flash) device, "hdd" for a
# rotational one, or "unknown" when the kernel does not say. The class selects
# the wipe primitive in wipeDisk(); overwriting is only a real erase on "hdd".
# See docs/adr/0008-secure-wipe-by-device-class.md
#
# $1 is the disk (e.g. /dev/nvme0n1)
diskClass() {
    local disk="$1"
    local name="${disk##*/}"
    [[ $disk == *[Nn][Vv][Mm][Ee]* ]] && { echo "nvme"; return 0; }
    local rotational=$(cat "/sys/block/$name/queue/rotational" 2>/dev/null)
    case "$rotational" in
        0) echo "ssd" ;;
        1) echo "hdd" ;;
        *) echo "unknown" ;;
    esac
    return 0
}
# Reports (on stdout) the NVMe controller device for the namespace passed, e.g.
# /dev/nvme0n1 -> /dev/nvme0. Sanitize and id-ctrl act on the controller, not on
# a namespace.
#
# $1 is the disk (e.g. /dev/nvme0n1)
nvmeCtrlOf() {
    local name="${1##*/}"
    echo "/dev/${name%%n[0-9]*}"
}
# Returns 0 if the NVMe controller behind the namespace passed advertises the
# sanitize action given, non-zero otherwise (including when SANICAP cannot be
# read, so the caller falls back to a format-based erase rather than issuing a
# sanitize the drive may not support).
#
# SANICAP (id-ctrl) bit 0 is crypto erase, bit 1 is block erase, bit 2 is
# overwrite. sanact 2 is block erase, 4 is crypto erase.
#
# $1 is the disk (e.g. /dev/nvme0n1)
# $2 is the sanact value (2 or 4)
nvmeSanitizeSupported() {
    local disk="$1" sanact="$2"
    local bit=""
    case "$sanact" in
        2) bit=2 ;;
        4) bit=1 ;;
        *) return 1 ;;
    esac
    local sanicap=$(nvme id-ctrl "$(nvmeCtrlOf "$disk")" -o json 2>/dev/null | jq -r '.sanicap // empty' 2>/dev/null)
    [[ -z $sanicap || $sanicap != +([0-9]) ]] && return 1
    [[ $((sanicap & bit)) -ne 0 ]]
}
# Reports (on stdout) the SSTAT status code of the most recent sanitize on the
# controller passed, or nothing if the log cannot be read or parsed.
#
# The sanitize log JSON is NOT flat. nvme-cli nests the whole payload under a
# device-name key, makes sstat an object, and renders its status as a string with
# the code in parentheses:
#
#   {"/dev/nvme0":{"sprog":32768,"sstat":{"global_erased":0,"no_cmplted_passes":0,
#                                         "status":"(2) Sanitize in Progress."}}}
#
# Hence the `.[]` (the device key is not knowable up front) and the leading-int
# extraction. The status value is already masked to SSTAT bits 2:0 by nvme-cli, so
# it needs no further masking here.
#
# $1 is the sanitize log JSON
nvmeSanitizeStatus() {
    local status=$(echo "$1" | jq -r '.[] | .sstat.status // empty' 2>/dev/null)
    [[ $status =~ ^\(([0-9]+)\) ]] && echo "${BASH_REMATCH[1]}"
}
# Runs an NVMe sanitize of the action given against the controller behind the
# namespace passed and blocks until it finishes.
#
# Returns:
#   0 - the sanitize log confirms the erase completed
#   1 - the sanitize is NOT running and the drive accepts other commands, so the
#       caller may safely fall back to a format-based erase. Either the controller
#       rejected the sanitize outright, or it failed and was recovered below.
#   2 - the sanitize STARTED but its outcome cannot be confirmed. The caller must
#       NOT fall back to format and must NOT tell the operator the data survived.
#       Neither claim is safe: see nvmeSecureErase().
#
# Sanitize is asynchronous and, unlike format, is NOT cancelable: once started it
# persists across power cycles and the drive stays busy until it completes. The
# caller must therefore do its power-off-to-cancel countdown BEFORE calling this.
# SSTAT status: 0 = never sanitized, 1 = completed, 2 = in progress, 3 = failed,
# 4 = completed with forced deallocation. SPROG is progress out of 65536.
#
# $1 is the disk (e.g. /dev/nvme0n1)
# $2 is the sanact value (2 = block erase, 4 = crypto erase)
nvmeSanitize() {
    local disk="$1" sanact="$2"
    local ctrl=$(nvmeCtrlOf "$disk")
    local err=""
    if ! err=$(nvme sanitize "$ctrl" --sanact="$sanact" 2>&1 >/dev/null); then
        echo " * $ctrl rejected the sanitize command: ${err:-no error reported}"
        return 1
    fi
    local log="" code="" sprog="" zeros=0
    while :; do
        log=$(nvme sanitize-log "$ctrl" -o json 2>/dev/null)
        code=$(nvmeSanitizeStatus "$log")
        if [[ -z $code ]]; then
            printf "\n"
            echo " * Could not read the sanitize log of $ctrl; the sanitize is still running."
            return 2
        fi
        case $code in
            1|4)
                printf "\r * Sanitizing %s ... 100%%%-10s\n" "$disk" " "
                return 0
                ;;
            0|2)
                # 0 is "never sanitized". The log can still read that way in the
                # gap between the controller accepting the command and starting
                # work, so tolerate it briefly -- but not forever, which would
                # spin for good on a drive that took the command and did nothing.
                if [[ $code -eq 0 ]]; then
                    zeros=$((zeros + 1))
                    if [[ $zeros -gt 12 ]]; then
                        printf "\n"
                        echo " * $ctrl accepted the sanitize but never started it"
                        return 2
                    fi
                else
                    zeros=0
                fi
                sprog=$(echo "$log" | jq -r '.[] | .sprog // 0' 2>/dev/null)
                [[ $sprog != +([0-9]) ]] && sprog=0
                printf "\r * Sanitizing %s ... %3d%%" "$disk" $((sprog * 100 / 65536))
                usleep 5000000
                ;;
            3)
                # A failed sanitize leaves the controller aborting commands with
                # "Sanitize Failed" (0x1c) until a recovery action completes, so a
                # format fallback would be rejected too. Exit Failure Mode
                # (sanact=1) is that recovery; it is not itself an erase.
                printf "\n"
                echo " * The sanitize of $disk failed; clearing the drive's failure mode"
                if ! err=$(nvme sanitize "$ctrl" --sanact=1 2>&1 >/dev/null); then
                    echo " * Could not clear the failure mode of $ctrl: ${err:-no error reported}"
                    return 2
                fi
                return 1
                ;;
            *)
                printf "\n"
                echo " * $ctrl reported an unknown sanitize status ($code)"
                return 2
                ;;
        esac
    done
}
# Securely erases an NVMe namespace using the drive's own erase engine, which is
# the only way to reach the over-provisioned and remapped blocks that an
# LBA-level overwrite can never touch. Returns 0 only when the erase is confirmed,
# non-zero otherwise, so the caller can fail loudly instead of reporting a wipe
# that did not happen.
#
# Preference order, strongest first, per the mode passed:
#   full   - sanitize block erase (sanact 2), covering unmapped/spare blocks too
#   fast   - format with a cryptographic erase (--ses=2), near-instant, but only
#            meaningful on a drive that advertises crypto erase in FNA bit 2
#   normal - format with a user data erase (--ses=1)
# Each falls back to `format --ses=1`, which every compliant drive supports and
# which NIST SP 800-88r1 counts as Purge for NVMe. A bare `nvme format` with no
# --ses is NOT an erase (SES defaults to 0, "no secure erase requested") and is
# never used here. See docs/adr/0008-secure-wipe-by-device-class.md
#
# $1 is the disk (e.g. /dev/nvme0n1)
# $2 is the wipe mode (fast|normal|full)
nvmeSecureErase() {
    local disk="$1" mode="$2"
    if [[ $mode == "full" ]] && nvmeSanitizeSupported "$disk" 2; then
        echo " * Erasing $disk with an NVMe sanitize block erase (sanact 2)"
        echo "   Sanitize cannot be canceled once started; it will resume after a power cycle."
        nvmeSanitize "$disk" 2
        local rc=$?
        [[ $rc -eq 0 ]] && return 0
        if [[ $rc -eq 2 ]]; then
            # The sanitize started and we cannot see how it ended. Falling back to
            # format here is pointless -- the controller prohibits it while a
            # sanitize runs ("Sanitize In Progress", 0x1d) -- and reporting "the
            # data is still there" would be a lie: the erase is most likely still
            # going. Report the one honest thing, which is that we do not know.
            echo ""
            echo " *** The sanitize of $disk started but could not be confirmed ***"
            echo "   Do NOT assume this disk is erased. Do NOT assume it still holds its"
            echo "   data either. A sanitize cannot be canceled and resumes across power"
            echo "   cycles, so it may still be running, or may already have finished."
            echo "   Check the drive itself before trusting or reusing it:"
            echo "       nvme sanitize-log $(nvmeCtrlOf "$disk")"
            echo "   Status 1 or 4 means it completed and the disk is erased."
            echo ""
            return 1
        fi
        echo " * Falling back to a format user data erase"
    fi
    local ses=1 what="user data erase"
    # FNA (id-ctrl) bit 2 set means the controller supports cryptographic erase.
    if [[ $mode == "fast" ]]; then
        local fna=$(nvme id-ctrl "$(nvmeCtrlOf "$disk")" -o json 2>/dev/null | jq -r '.fna // empty' 2>/dev/null)
        if [[ -n $fna && $fna == +([0-9]) && $((fna & 4)) -ne 0 ]]; then
            ses=2
            what="cryptographic erase"
        else
            echo " * $disk does not advertise cryptographic erase; using a user data erase instead"
        fi
    fi
    dots "Erasing $disk (nvme format --ses=$ses, $what)"
    local err=""
    if ! err=$(nvme format "$disk" --ses="$ses" --force 2>&1 >/dev/null); then
        echo "Failed"
        echo " * nvme format failed: ${err:-no error reported}"
        return 1
    fi
    echo "Done"
    return 0
}
# Wipes the disk passed according to the wipe mode passed, choosing the primitive
# that actually erases that class of device. Returns 0 only when the wipe is
# confirmed to have run; non-zero otherwise, so the caller must never report
# success without checking. See docs/adr/0008-secure-wipe-by-device-class.md
#
#   nvme        - always the drive's own erase engine (nvmeSecureErase)
#   ssd/unknown - overwrite, with a loud warning that wear levelling and
#                 over-provisioning make this NOT a guaranteed erase
#   hdd         - overwrite, which is a real erase on rotational media
#
# fast is a metadata-only wipe on every non-NVMe class: it destroys the partition
# table so the disk looks blank, and does not pretend to be a secure erase.
#
# $1 is the disk (e.g. /dev/sda)
# $2 is the wipe mode (fast|normal|full)
wipeDisk() {
    local disk="$1" mode="$2"
    # Validate the mode before dispatching anywhere: an unknown or empty mode is
    # a malformed task, and guessing a destructive action on one is its own
    # hazard. Must stay ahead of the nvme branch below, which would otherwise
    # erase on any mode it doesn't recognize.
    case $mode in
        fast|normal|full) ;;
        *)
            echo " * Refusing to wipe $disk: unknown wipe mode \"$mode\""
            return 1
            ;;
    esac
    local class=$(diskClass "$disk")
    [[ $class == "nvme" ]] && { nvmeSecureErase "$disk" "$mode"; return $?; }
    if [[ $class != "hdd" && $mode != "fast" ]]; then
        echo ""
        echo " *** WARNING: $disk is a solid-state device (class: $class) ***"
        echo "   Overwriting an SSD is NOT a guaranteed erase: wear levelling and"
        echo "   over-provisioning keep copies of your data in blocks that no"
        echo "   overwrite can address. Data may remain recoverable afterward."
        echo "   Use the drive's own secure erase (ATA sanitize/secure erase) for a"
        echo "   guaranteed wipe of this device."
        echo ""
    fi
    case $mode in
        full)
            echo " * Starting full disk wipe of $disk using shred (3 passes, then zeros)"
            shred -f -v -z -n 3 "$disk" || return 1
            ;;
        normal)
            echo " * Starting normal disk wipe of $disk using shred (1 pass)"
            shred -f -v -n 1 "$disk" || return 1
            ;;
        fast)
            echo " * Writing zeros to the start of $disk (metadata only, NOT a secure erase)"
            dd if=/dev/zero of="$disk" bs=512 count=100000 || return 1
            ;;
    esac
    return 0
}
# Emits (on stdout) one device-class-specific line for the sector-size-mismatch
# refusal, telling the operator whether this class of target could ever match the
# image's sector size and where the fix lives if so. Emits nothing for classes
# with no useful class-specific advice (plain SATA/SAS/USB targets); the generic
# remedy in the refusal message covers those. The per-class reasoning — why only
# NVMe gets an automatic reformat — is docs/adr/0005-non-nvme-sector-size-mismatch-stays-refusal-only.md
#
# $1 is the disk (e.g. /dev/mmcblk0)
# $2 is the image's sector size in bytes
# $3 is the target disk's sector size in bytes
sectorSizeMismatchHint() {
    local disk="$1"
    local wantsize="$2"
    local havesize="$3"
    local name="${disk##*/}"
    case "$name" in
        mmcblk*)
            echo "$disk is an eMMC/SD device; its ${havesize}-byte logical sector size is fixed by the MMC/SD specification and cannot be changed. Only an image captured on ${havesize}-byte-sector hardware can deploy to it."
            ;;
        nvme*)
            echo "$disk is an NVMe device but exposes no metadata-free ${wantsize}-byte LBA format, so it cannot be low-level reformatted to match this image."
            ;;
        vd*|xvd*)
            echo "$disk is a virtual disk; its logical sector size is set by the hypervisor (e.g. the disk's logical_block_size property in QEMU/libvirt) and can only be changed in the VM configuration."
            ;;
        sd*)
            # UFS modules surface as plain SCSI disks; the transport only shows in
            # the SCSI host driver's name (ufshcd), so classify via sysfs.
            local host=$(readlink -f "/sys/block/$name/device" 2>/dev/null | grep -o 'host[0-9][0-9]*' | head -1)
            local hostdriver=""
            [[ -n $host ]] && hostdriver=$(cat "/sys/class/scsi_host/$host/proc_name" 2>/dev/null)
            [[ $hostdriver == ufshcd* ]] && echo "$disk is a UFS device; its ${havesize}-byte logical sector size is fixed when the module is provisioned at the factory and cannot be changed in the field. Only an image captured on ${havesize}-byte-sector hardware can deploy to it."
            ;;
    esac
}
# Sets $tableFiles to the names of the stored partition tables of a disk: the
# minimum, the original and the legacy one
#
# $1 is the image path
# $2 is the disk number
storedTableFiles() {
    local sfdiskminimumpartitionfilename=""
    local sfdiskoriginalpartitionfilename=""
    local sfdisklegacyoriginalpartitionfilename=""
    sfdiskMinimumPartitionFileName "$1" "$2"
    sfdiskPartitionFileName "$1" "$2"
    sfdiskLegacyOriginalPartitionFileName "$1" "$2"
    tableFiles=("$sfdiskminimumpartitionfilename" "$sfdiskoriginalpartitionfilename" "$sfdisklegacyoriginalpartitionfilename")
}
# Prints the logical sector size the image's stored partition table records for a
# disk, or nothing when it records none.
#
# $1 is the image path
# $2 is the disk number
imageSectorSize() {
    local tableFiles=()
    storedTableFiles "$1" "$2"
    local candidate=""
    for candidate in "${tableFiles[@]}"; do
        [[ -r $candidate ]] || continue
        awk '/^sector-size:/{print $2; exit}' "$candidate"
        return
    done
}
# Prints the stored partition tables of a disk. A resizable image has two, and the
# deploy uses both. The legacy file counts only without them, as in the deploy.
#
# $1 is the image path
# $2 is the disk number
storedTables() {
    local tableFiles=()
    storedTableFiles "$1" "$2"
    local tables=$(cat "${tableFiles[0]}" "${tableFiles[1]}" 2>/dev/null)
    [[ -n $tables ]] || tables=$(cat "${tableFiles[2]}" 2>/dev/null)
    echo "$tables"
}
# Prints the first start of a partition in the stored tables of a disk, in logical
# sectors, or nothing when they have none.
#
# $1 is the image path
# $2 is the disk number
imageFirstStart() {
    storedTables "$1" "$2" | sed -n 's/^[^,]*start=[ ]*\([1-9][0-9]*\).*$/\1/p' | sort -n | head -n1
}
# Refuses a deploy when the target disk's logical sector size does not match the
# sector size the image was captured with. Partition-table LBA units and
# filesystem metadata bake in the source disk's logical sector size at capture
# and are not rewritten on restore, so a mismatch yields an unmountable/
# unbootable result. The source size is read from the stored sfdisk dump's
# "sector-size:" line and the target size comes from `blockdev --getss`; we
# refuse when both are known and differ, and when the target size is not known
# but the image has a stored partition. sfdisk did not emit "sector-size:"
# until util-linux 2.35 (~2020), so an older dump (including a genuine 4Kn one)
# records no source size; there we allow the deploy rather than guess 512 and
# wrongly refuse a matching 4Kn->4Kn deploy that works today. See
# docs/adr/0001-sector-size-geometry-match-or-refuse.md
#
# When both sizes are known and differ, we first try to make the target match by
# low-level reformatting an NVMe namespace to the image's sector size
# (nvmeReformatToSectorSize); only if that is impossible do we refuse. See
# docs/adr/0002-nvme-reformat-target-to-match-image.md
#
# $1 is the disk (e.g. /dev/sda)
# $2 is the disk number
# $3 is the image path
# $4 is "check" to write nothing: an NVMe drive that can be reformatted passes
validateImageSectorSize() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local check="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local targetsectorsize=$(blockdev --getss $disk 2>/dev/null)
    if [[ ! $targetsectorsize =~ ^[1-9][0-9]*$ ]]; then
        # restoreGRUB needs the size for the end of the boot loader, and after the
        # erase it is too late to stop. Without a stored partition it does not.
        [[ -z $(imageFirstStart "$imagePath" "$disk_number") ]] && return 0
        handleError "Could not read the sector size of $disk, so FOS did not write to it. Check this disk.${check:+ No disk was erased.} (${FUNCNAME[0]})"
    fi
    # The source size is only known if the dump recorded it. With no dump, or a
    # pre-util-linux-2.35 dump that has no "sector-size:" line, the source size
    # is unknown; allow the deploy rather than guess and risk a wrong refusal.
    local imagesectorsize=$(imageSectorSize "$imagePath" "$disk_number")
    [[ -z $imagesectorsize ]] && return 0
    if [[ $imagesectorsize -ne $targetsectorsize ]]; then
        if [[ $check == check ]]; then
            [[ -n $(nvmeMatchingLbaf "$disk" "$imagesectorsize") ]] && return 0
        else
            nvmeReformatToSectorSize "$disk" "$imagesectorsize" && return 0
        fi
        local hint=$(sectorSizeMismatchHint "$disk" "$imagesectorsize" "$targetsectorsize")
        [[ -n $hint ]] && hint="\n   ${hint}"
        handleError "Sector size mismatch (${FUNCNAME[0]})\n   Image was captured on a disk with ${imagesectorsize}-byte logical sectors, but $disk uses ${targetsectorsize}-byte logical sectors.\n   Partition-table and filesystem geometry cannot be translated between logical sector sizes, so this image cannot be deployed to this disk.${hint}\n   Deploy this image only to a disk with ${imagesectorsize}-byte logical sectors, or capture a new image on a disk with ${targetsectorsize}-byte logical sectors.${check:+ No disk was erased.}"
    fi
}
# Ends the line of a table that sfdisk did not write. sfdisk refuses a table that
# ends past the end of the disk, which is normal on a disk that is smaller than the
# one of the image.
#
# $1 is the disk
# $2 is the file with the table
tableNotInserted() {
    local bytes=$(blockdev --getsize64 "$1" 2>/dev/null)
    local need=$(awk -F'[=, ]+' '
        /^sector-size:/ { sector = $2 }
        /start=/ {
            for (i = 1; i < NF; i++) {
                if ($i == "start") start = $(i + 1)
                if ($i == "size" && start + $(i + 1) > end) end = start + $(i + 1)
            }
        }
        END { printf "%.0f\n", end * (sector ? sector : 512) }
    ' "$2" 2>/dev/null)
    if [[ $bytes =~ ^[1-9][0-9]*$ && ${need:-0} -gt $bytes ]]; then
        echo "Skipped"
        echo " * The table of the image ends past the end of this disk."
    else
        echo "Failed"
    fi
}
# Restores the partition tables and boot loaders
#
# $1 is the disk
# $2 is the disk number
# $3 is the image path
# $4 is the osid
# $5 is the image partition type
restorePartitionTablesAndBootLoaders() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local osid="$4"
    local imgPartitionType="$5"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $osid ]] && handleError "No osid passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No image part type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local tmpMBR=""
    local strdots=""
    if [[ $nombr -eq 1 ]]; then
        echo " * Skipping partition tables and MBR"
        debugPause
        return
    fi
    validateImageSectorSize "$disk" "$disk_number" "$imagePath"
    # The record of a capture that was cut off is about the old partitions
    dropSourceRecord "$disk"
    clearPartitionTables "$disk"
    majorDebugEcho "Partition table should be empty now."
    majorDebugShowCurrentPartitionTable "$disk" "$disk_number"
    majorDebugPause
    MBRFileName "$imagePath" "$disk_number" "tmpMBR"
    [[ ! -f $tmpMBR ]] && handleError "Image Store Corrupt: Unable to locate MBR (${FUNCNAME[0]})\n   Args Passed: $*"
    local table_type=""
    getDesiredPartitionTableType "$imagePath" "$disk_number"
    majorDebugEcho "Trying to restore to $table_type partition table."
    if [[ $table_type == GPT ]]; then
        dots "Restoring Partition Tables (GPT)"
        restoreGRUB "$disk" "$disk_number" "$imagePath" "true"
        sgdisk -z $disk >/dev/null 2>&1
        # Only for an LVM image on a smaller disk, see checkImageFits
        [[ -n $smallerGPT ]] && tmpMBR="$smallerGPT"
        sgdisk -gl $tmpMBR $disk >/tmp/sgdisk-gl.err 2>&1
        sgdiskexit="$?"
        if [[ ! $sgdiskexit -eq 0 ]]; then
            echo "Failed"
            debugPause
            [[ -r /tmp/sgdisk-gl.err ]] && cat /tmp/sgdisk-gl.err
            echo "Find the detailed error message above this line. Use Shift-PageUp to scroll upwards."
            handleError "Error trying to restore GPT partition tables (${FUNCNAME[0]})\n   Args Passed: $*\n    CMD Tried: sgdisk -gl $tmpMBR $disk\n    Exit returned code: $sgdiskexit"
        fi
        rm -f /tmp/sgdisk-gl.err
        global_gptcheck="yes"
        echo "Done"
    else
        case $osClass in
            linux)
                strdots="Restoring Partition Tables and GRUB (MBR)"
                ;;
            *)
                strdots="Restoring Partition Tables (MBR)"
                ;;
        esac
        dots "$strdots"
        restoreGRUB "$disk" "$disk_number" "$imagePath"
        echo "Done"
        debugPause
        majorDebugShowCurrentPartitionTable "$disk" "$disk_number"
        majorDebugPause
        ebrcount=$(ls -1 $imagePath/*.ebr 2>/dev/null | wc -l)
        [[ $ebrcount -gt 0 ]] && restoreAllEBRs "$disk" "$disk_number" "$imagePath" "$imgPartitionType"
        local sfdiskoriginalpartitionfilename=""
        local sfdisklegacyoriginalpartitionfilename=""
        sfdiskPartitionFileName "$imagePath" "$disk_number"
        sfdiskLegacyOriginalPartitionFileName "$imagePath" "$disk_number"
        if [[ -r $sfdiskoriginalpartitionfilename ]]; then
            dots "Inserting Extended partitions (Original)"
            flock $disk sfdisk $disk < $sfdiskoriginalpartitionfilename >/dev/null 2>&1
            case $? in
                0)
                    echo "Done"
                    ;;
                *)
                    tableNotInserted "$disk" "$sfdiskoriginalpartitionfilename"
                    ;;
            esac
        elif [[ -e $sfdisklegacyoriginalpartitionfilename ]]; then
            dots "Inserting Extended partitions (Legacy)"
            flock $disk sfdisk $disk < $sfdisklegacyoriginalpartitionfilename >/dev/null 2>&1
            case $? in
                0)
                    echo "Done"
                    ;;
                *)
                    tableNotInserted "$disk" "$sfdisklegacyoriginalpartitionfilename"
                    ;;
            esac
        else
            echo " * No extended partitions"
        fi
    fi
    debugPause
    runPartprobe "$disk"
    majorDebugShowCurrentPartitionTable "$disk" "$disk_number"
    majorDebugPause
}
# Capture facts (fogproject#4025): what this capture stored for each partition, for the
# FOG server to show. Facts are lost before a capture is. So nothing here calls
# handleError, writes to the image or to a disk, or changes a variable of the capture:
# the functions with ( ) run in a subshell. The caller does not look at their status.
#
# captureFacts has one line for each fact, with a tab between the fields:
#   disk <number> <bytes>
#   size <partition> <bytes>
#   reason <partition> <why it is copied raw>
#   volume <device of the LVM> <name> <type> <how>
#   stored <partition> <disk number> <number> <type> <device read> <its type> <how>
# <type> is that of blkid. <how> is the type of partclone (imager is raw), swap or lvm.
# The file is there only while no line was lost: a part of the facts would be wrong.
# captureFacts.post is the field that fog.imgcomplete sends.
captureFacts="/tmp/capturefacts"
# At the start of a capture, before the first reason. A debug task can capture again
resetCaptureFacts() {
    rm -f "$captureFacts" "$captureFacts.post"
    : > "$captureFacts"
} 2>/dev/null
# Adds one line
#
# $@ are the fields
noteCaptureFact() (
    [[ -f $captureFacts ]] || exit 0
    IFS=$'\t'
    printf '%s\n' "$*" >> "$captureFacts" || rm -f "$captureFacts"
) 2>/dev/null
# Prints the type of what is on a device, or nothing
#
# $1 is the device
captureFactType() {
    blkid -p -s TYPE -o value "$1" 2>/dev/null
}
# Notes the size of a disk and of each partition in $parts. Call it before the shrink.
#
# $1 is the disk
# $2 is the disk number of the image
startCaptureFacts() (
    [[ -f $captureFacts ]] || exit 0
    noteCaptureFact disk "$2" "$(blockdev --getsize64 "$1")"
    for part in $parts; do
        noteCaptureFact size "$part" "$(blockdev --getsize64 "$part")"
    done
) 2>/dev/null
# Notes why a partition is copied raw. The first reason counts.
#
# $1 is the partition
# $2 is the reason
rawFact() {
    noteCaptureFact reason "$1" "${2//[[:cntrl:]]/ }"
}
# Notes a partition that is stored. Call it while the device that was read is open.
#
# $1 is the partition
# $2 is the disk number of the image
# $3 is the device that was read
# $4 is how: the type of partclone, swap or lvm
addCaptureFact() (
    [[ -f $captureFacts ]] || exit 0
    how="$4"
    found=$(captureFactType "$1")
    getPartitionNumber "$1"
    [[ $how == lvm && -n $lvm_unsupported ]] && how="imager"
    [[ $found == LVM2_member && $skiplvm -eq 1 ]] && rawFact "$1" "the kernel argument skiplvm=1 is set"
    noteCaptureFact stored "$1" "$2" "$part_number" "$found" "$3" "$(captureFactType "$3")" "$how"
) 2>/dev/null
# Makes the field for the server. Call it while d1.fixed_size_partitions is still there.
finishCaptureFacts() (
    [[ -f $captureFacts ]] || exit 0
    resizable="no"
    fixed=""
    if [[ $imgType == [Nn] ]]; then
        # Without the list, nobody knows which partition keeps its size
        fixed=$(tr -d '\0' < "$imagePath/d1.fixed_size_partitions") && resizable="yes" || resizable="unknown"
    fi
    jq -Rnr --arg resizable "$resizable" --arg fixed "$fixed" '
        def encryption:
            if . == "BitLocker" then "bitlocker"
            elif . == "crypto_LUKS" then "luks"
            elif IN("ext2", "ext3", "ext4", "xfs", "btrfs", "f2fs", "ntfs", "exfat", "vfat", "hfsplus", "swap") then "none"
            else "unknown" end;
        def bytes: (tonumber? // 0) | if . > 0 then . else null end;
        [inputs | split("\t")] as $lines
        | def lines($kind; $key): $lines[] | select(.[0] == $kind and .[1] == $key);
        {v: 1, disks: [$lines[] | select(.[0] == "disk") | .[1] as $disk | {
            number: ($disk | tonumber),
            size: (.[2] | bytes),
            partitions: ([$lines[] | select(.[0] == "stored" and .[2] == $disk)
                | . as [$kind, $part, $on, $number, $type, $device, $read, $how]
                | [lines("volume"; $device)] as $volumes
                | [$volumes[] | select(.[4] == "imager") | .[2]] as $raw
                | (if $how == "imager" then "raw"
                    elif $how == "swap" then "uuid"
                    elif $how != "lvm" or ($raw | length) == 0 then "used"
                    elif ($raw | length) == ($volumes | length) then "raw"
                    else "mixed" end) as $method
                | (if $type != "LVM2_member" or $how != "lvm" then $type | encryption
                    else [$volumes[][3] | encryption]
                        | if any(. == "luks") then "luks"
                        elif length > 0 and all(. == "none") then "none"
                        else "unknown" end
                    end) as $encryption
                | {
                    number: ($number | tonumber),
                    size: ((first(lines("size"; $part) | .[2]) // "") | bytes),
                    fs: (if $read | IN("", "crypto_LUKS", "BitLocker") then null else $read end),
                    encryption: $encryption,
                    method: $method,
                    reason: (if $method | IN("raw", "mixed") | not then ""
                        else (first(lines("reason"; $part) | .[2])
                            // if ($raw | length) > 0 then "these volumes were copied raw: " + ($raw | join(", "))
                            elif $type == "" then "FOS found no file system that it knows"
                            else "FOS copies \($type) only raw" end)[0:300]
                        end),
                    resize: (if $resizable == "unknown" then null
                        else $resizable == "yes" and ($fixed | split(":") | any(. == $number) | not) end),
                    encrypted: (if $encryption == "unknown" then null
                        else $encryption != "none" and ($method | IN("raw", "mixed")) end)
                }] | sort_by(.number))
        }]}
        | select(.disks | length > 0) | tojson | @base64
        # The server reads no more than this
        | select(length <= 65536) | @uri' < "$captureFacts" > "$captureFacts.post" || rm -f "$captureFacts.post"
) 2>/dev/null
# Prints the facts and the report token for the last post, or nothing: the server takes
# the facts only with the token.
captureFactsField() {
    local +x token=""
    [[ -s $captureFacts.post ]] || return 0
    token=$(reportTokenField)
    [[ -z $token ]] || printf '&capturefacts=%s%s' "$(cat "$captureFacts.post")" "$token"
}
savePartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    getPartitionNumber "$part"
    local fstype=""
    local parttype=""
    local imgpart=""
    local fifoname="/tmp/pigz1"
    if [[ $imgPartitionType != all && $imgPartitionType != $part_number ]]; then
        echo " * Skipping partition $part ($part_number)"
        debugPause
        return
    fi
    if isLayeredPart "$part"; then
        echo " * Partition $part ($part_number) is stored already"
        debugPause
        return
    fi
    echo " * Processing Partition: $part ($part_number)"
    debugPause
    fsTypeSetting "$part"
    getPartType "$part"
    # ChromeOS KERN-x/ROOT-x are captured raw so the dm-verity hash tree after
    # the filesystem end is kept (fos#288). Deploy restores them like any
    # partclone.imager image.
    if isChromeOSPart "$part"; then
        fstype="imager"
        rawFact "$part" "it is a ChromeOS kernel or root partition"
    fi
    local ebrfilename=""
    local swapuuidfilename=""
    # An extended partition is a container, not a filesystem. Its whole content
    # is the EBR chain describing the logical partitions inside it, and that
    # chain is rebuilt from the partition table at deploy -- so all this image
    # needs is the sidecar marking "there was an extended partition here".
    #
    # This has to be tested before the $fstype dispatch below. An extended
    # partition has no FS_TYPE, so fsTypeSetting always resolves it to "imager",
    # which matches its own branch first and left the extended-partition case
    # further down unreachable. The result was a d<disk>p<part>.img holding the
    # 1 KB EBR window Linux exposes for the container; deploy then wrote it back
    # over the chain sfdisk had just built, and every logical partition after
    # the first vanished mid-restore (FOS issue #150).
    if [[ $parttype == +(0x5|0xf) ]]; then
        echo " * Not capturing content of extended partition"
        debugPause
        EBRFileName "$imagePath" "$disk_number" "$part_number"
        touch "$ebrfilename"
        return
    fi
    if [[ " $luksParts " == *" $part "* ]]; then
        saveLuksPartition "$part" "$disk_number" "$imagePath"
        return
    fi
    local src="$layerDevice"
    local dev=""
    # storeOnLayer opened a layer, and closes it
    if [[ -z $src ]]; then
        openNtfsVolume "$part"
        src="$dev"
    fi
    case $fstype in
        swap)
            echo " * Saving swap partition UUID"
            swapUUIDFileName "$imagePath" "$disk_number"
            saveSwapUUID "$swapuuidfilename" "$part"
            ;;
        lvm)
            saveLVMPartition "$part" "$disk_number" "$imagePath"
            ;;
        imager)
            echo " * Using partclone.$fstype"
            debugPause
            imgpart="$imagePath/d${disk_number}p${part_number}.img"
            uploadFormat "$fifoname" "$imgpart" bare
            partclone.$fstype --json-status=/tmp/partclone.json -n "Storage Location $storage, Image name $img" -cs $src -O $fifoname -Nf 1
            exitcode=$?
            wait $formatPID 2>/dev/null
            formatexit=$?
            [[ $exitcode -eq 0 && ! $formatexit -eq 0 ]] && exitcode=$formatexit
            case $exitcode in
                0)
                    # The HTTPS upload sent the first piece as $imgpart already.
                    contentUpOn || mv ${imgpart}.000 $imgpart >/dev/null 2>&1
                    echo " * Image Captured"
                    debugPause
                    ;;
                *)
                    # An HTTPS upload that failed leaves its own message (fogproject#3028).
                    contentUpReportError
                    handleError "Failed to complete capture (${FUNCNAME[0]})\n    Args Passed: $*\n    CMD: partclone.$fstype -n \"Storage Location $storage, Image name $img\" -s -O $fifoname -Nf 1\n    Exit code: $exitcode$(captureSpaceLine)"
                    ;;
            esac
            ;;
        *)
            echo " * Using partclone.$fstype"
            debugPause
            imgpart="$imagePath/d${disk_number}p${part_number}.img"
            uploadFormat "$fifoname" "$imgpart" bare
            partclone.$fstype --json-status=/tmp/partclone.json -n "Storage Location $storage, Image name $img" -cs $src -O $fifoname -Nf 1 -a0
            exitcode=$?
            wait $formatPID 2>/dev/null
            formatexit=$?
            [[ $exitcode -eq 0 && ! $formatexit -eq 0 ]] && exitcode=$formatexit
            case $exitcode in
                0)
                    # The HTTPS upload sent the first piece as $imgpart already.
                    contentUpOn || mv ${imgpart}.000 $imgpart >/dev/null 2>&1
                    echo " * Image Captured"
                    debugPause
                    ;;
                *)
                    # An HTTPS upload that failed leaves its own message (fogproject#3028).
                    contentUpReportError
                    handleError "Failed to complete capture (${FUNCNAME[0]})\n    Args Passed: $*\n    CMD: partclone.$fstype -n \"Storage Location $storage, Image name $img\" -cs -O $fifoname -Nf 1 -a0\n    Exit code: $exitcode$(captureSpaceLine)"
                    ;;
            esac
            ;;
    esac
    rm -rf $fifoname >/dev/null 2>&1
    addCaptureFact "$part" "$disk_number" "$src" "$fstype"
    [[ -n $layerDevice ]] && return 0
    closeNtfsVolume "$part"
}
restorePartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    local mc="$4"
    local split=''
    if [[ $imgFormat -eq 6 || $imgFormat -eq 4 || $imgFormat -eq 2 ]]; then
        split='*'
    fi
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ $imgPartitionType != all && $imgPartitionType != $part_number ]]; then
        echo " * Skipping partition: $part ($part_number)"
        debugPause
        return
    fi
    local imgpart=""
    local ebrfilename=""
    local disk=""
    local part_number=0
    local israw=0
    if [[ $imgType == "dd" ]]; then
        israw=1
    fi
    getDiskFromPartition "$part" "$israw"
    getPartitionNumber "$part"
    echo " * Processing Partition: $part ($part_number)"
    debugPause
    # Never write an image into an extended partition, whatever the image
    # happens to contain for it. The device Linux exposes for the container is
    # just the 1 KB EBR window at its front, so writing anything there destroys
    # the EBR chain restoreOriginalPartitions/fillDiskWithPartitions has already
    # rebuilt, and every logical partition after the first disappears -- the
    # next writeImage then fails with "open /dev/sdaN error(2)".
    #
    # Keyed off the partition type rather than off the absence of a
    # d<disk>p<part>.img, because every image captured before FOS issue #150 was
    # fixed still carries one. Those are exactly the images that break, so the
    # check has to override the file (see the ebrfilename fallback below, which
    # only ever fires when no .img exists).
    local parttype=""
    getPartType "$part"
    if [[ $parttype == +(0x5|0xf) ]]; then
        echo " * Not deploying content of extended partition"
        debugPause
        runPartprobe "$disk"
        return
    fi
    case $imgType in
        dd)
            imgpart="$imagePath"
            ;;
        n|mps|mpa)
            case $osClass in
                xp|vista)
                    [[ -f $imagePath ]] && imgpart="$imagePath" || imgpart="$imagePath/d${disk_number}p${part_number}.img${split}"
                    ;;
                winother|mac|linux|other)
                    imgpart="$imagePath/d${disk_number}p${part_number}.img${split}"
                    ;;
                win7|winmodern)
                    [[ ! -f $imagePath/sys.img.000 ]] && imgpart="$imagePath/d${disk_number}p${part_number}.img${split}"
                    if [[ -z $imgpart ]] ;then
                        [[ -r $imagePath/sys.img.000 ]] && win7partcnt=1
                        [[ -r $imagePath/rec.img.000 ]] && win7partcnt=2
                        [[ -r $imagePath/rec.img.001 ]] && win7partcnt=3
                        case $win7partcnt in
                            1)
                                imgpart="$imagePath/sys.img.*"
                                ;;
                            2)
                                case $part_number in
                                    1)
                                        imgpart="$imagePath/rec.img.000"
                                        ;;
                                    2)
                                        imgpart="$imagePath/sys.img.*"
                                        ;;
                                esac
                                ;;
                            3)
                                case $part_number in
                                    1)
                                        imgpart="$imagePath/rec.img.000"
                                        ;;
                                    2)
                                        imgpart="$imagePath/rec.img.001"
                                        ;;
                                    3)
                                        imgpart="$imagePath/sys.img.*"
                                        ;;
                                esac
                                ;;
                        esac
                    fi
                    ;;
            esac
            ;;
        *)
            handleError "Invalid Image Type $imgType (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    # A partition captured as LVM has a sidecar instead of a dNpM.img.
    local lvmfilename=""
    local isluks=""
    local wasluks=""
    [[ -d $imagePath ]] && lvmFileName "$imagePath" "$disk_number" "$part_number"
    [[ -n $lvmfilename && $(head -n 1 "$lvmfilename" 2>/dev/null) == LUKSFORMAT* ]] && isluks=1
    [[ " $luksParts " == *" d${disk_number}p$part_number "* ]] && wasluks=1
    # Else a change on the share would deploy it without encryption, or without a check
    [[ $isluks == "$wasluks" ]] || luksChanged "$part"
    if [[ -n $lvmfilename && -r $lvmfilename ]]; then
        if [[ -n $isluks ]]; then
            restoreLuksPartition "$part" "$disk_number" "$imagePath" "$mc"
        else
            restoreLVMPartition "$part" "$disk_number" "$imagePath" "$mc"
        fi
        restoredParts="$restoredParts $part"
        runPartprobe "$disk"
        return
    fi
    ls $imgpart >/dev/null 2>&1
    if [[ ! $? -eq 0 ]]; then
        # With one partition chosen, there is nothing else to restore.
        [[ $imgPartitionType =~ ^[0-9]+$ ]] && handleError "The image has no file for the chosen partition $part_number ($part): $imgpart (${FUNCNAME[0]})\n   Args Passed: $*"
        EBRFileName "$imagePath" "$disk_number" "$part_number"
        [[ -e $ebrfilename ]] && echo " * Not deploying content of extended partition" || echo " * Partition File Missing: $imgpart"
        runPartprobe "$disk"
        return
    fi
    writeImage "$imgpart" "$part" "$mc"
    # What this deploy wrote, for deployedPartitions() and for the check in
    # fog.download that something was written. fog.download empties it first.
    restoredParts="$restoredParts $part"
    runPartprobe "$disk"
    resetFlag "$part"
}
# True unless the kernel argument captureautorepair is exactly 0 (fos#283).
captureAutoRepairEnabled() {
    [[ $captureautorepair != 0 ]]
}
# $1 is the disk. $2 is optional: why the table needs repair, for the Task Log
# warning on a capture. The default is the sgdisk -v check that most callers make.
runFixparts() {
    local disk="$1"
    local reason="${2:-sgdisk -v failed}"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # A deploy of one partition writes only that partition (fogproject#4683)
    [[ $type == down && $nombr -eq 1 ]] && return 0
    local repairedcapture=0
    if [[ $type == up ]]; then
        # fos#283 follow-up: repairing the source disk during a capture is the
        # default again, as it was before fos#284. The FOG server setting
        # FOG_CAPTURE_AUTO_REPAIR sends captureautorepair=0 to turn it off. An
        # older FOG server sends no argument, so FOS repairs. A disk with a clear
        # key BitLocker partition (ADR-0028) or a Windows that was shut down with
        # Fast Startup (ADR-0029) is never repaired.
        if isReadOnlyDisk "$disk"; then
            handleError "The partition table on $disk needs a repair ($reason). FOS does not repair it, because $readOnlyReason. $readOnlyHelp, then capture again. (${FUNCNAME[0]})\n   Args Passed: $*"
            return 1
        fi
        if ! captureAutoRepairEnabled; then
            handleError "The partition table on $disk failed the check (sgdisk -v). FOS does not repair the source disk during a capture. Repair it with gdisk (GPT) or fixparts (MBR) from a debug task or another OS, or capture with the Raw image type. (${FUNCNAME[0]})\n   Args Passed: $*"
            return 1
        fi
        repairedcapture=1
    fi
    echo
    dots "Attempting fixparts"
    fixparts $disk </usr/share/fog/lib/EOFFIXPARTS >/dev/null 2>&1
    checkStatus $? "done" "Could not fix partition layout (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
    runPartprobe "$disk"
    # The repair changed the source disk. handleWarning reports it to the server,
    # so it lands in the Task Log.
    [[ $repairedcapture -eq 1 ]] && handleWarning "FOS repaired the partition table on $disk with fixparts before the capture ($reason). The source disk was changed. Set captureautorepair=0 to stop the capture instead."
}
killStatusReporter() {
    dots "Stopping FOG Status Reporter"
    kill -9 $statusReporter >/dev/null 2>&1
    case $? in
        0)
            echo "Done"
            ;;
        *)
            echo "Failed"
            ;;
    esac
    debugPause
}
prepareResizeDownloadPartitions() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local osid="$4"
    local imgPartitionType="$5"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $osid ]] && handleError "No osid passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No image partition type  passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ $nombr -eq 1 ]]; then
        echo -e " * Skipping partition preperation\n"
        debugPause
        return
    fi
    restorePartitionTablesAndBootLoaders "$disk" "$disk_number" "$imagePath" "$osid" "$imgPartitionType"
    local do_fill=0
    fillDiskWithPartitionsIsOK "$disk" "$imagePath" "$disk_number"
    majorDebugEcho "Filling disk = $do_fill"
    dots "Attempting to expand/fill partitions"
    if [[ $do_fill -eq 0 ]]; then
        echo "Failed"
        debugPause
        handleError "Fatal Error: Could not resize partitions (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    fillDiskWithPartitions "$disk" "$imagePath" "$disk_number"
    echo "Done"
    debugPause
    runPartprobe "$disk"
}
# $1 is the disks
# $2 is the image path
# $3 is the image partition type (either all or partition number)
# $4 is the flag to say whether this is multicast or not
performRestore() {
    local disks="$1"
    local disk=""
    local imagePath="$2"
    local imgPartitionType="$3"
    local mc="$4"
    [[ -z $disks ]] && handleError "No disks passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk_number=1
    local part_number=0
    local restoreparts=""
    local part=""
    local listed=""
    local sfdiskoriginalpartitionfilename=""
    [[ $imgType =~ [Nn] ]] && local tmpebrfilename=""
    for disk in $disks; do
        sfdiskoriginalpartitionfilename=""
        sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
        getValidRestorePartitions "$disk" "$disk_number" "$imagePath" "$restoreparts"
        # Without its files, a partition is not in the list, and nothing else would notice
        listed=" "
        for restorepart in $restoreparts; do
            getPartitionNumber "$restorepart"
            listed="${listed}d${disk_number}p$part_number "
        done
        for part in $luksParts; do
            [[ $part != d${disk_number}p* || $listed == *" $part "* ]] || luksChanged "${part##*p} on $disk"
        done
        if [[ -z $restoreparts && $imgType == mpa ]] && ! hasImageFile "$disk_number"; then
            # See checkImageDiskFiles: the disk does not have the chosen partition.
            # Or it has only swap, which is made below.
            if ! hasImageSwap "$disk_number"; then
                disk_number=$((disk_number + 1))
                continue
            fi
        elif [[ -z $restoreparts ]]; then
            handleError "No image file(s) found that would match the partition(s) to be restored (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        for restorepart in $restoreparts; do
            getPartitionNumber "$restorepart"
            [[ $imgType =~ [Nn] ]] && tmpEBRFileName "$disk_number" "$part_number"
            restorePartition "$restorepart" "$disk_number" "$imagePath" "$mc"
            [[ $imgType =~ [Nn] ]] && restoreEBR "$restorepart" "$tmpebrfilename"
            [[ $imgType =~ [Nn] ]] && expandPartition "$restorepart" "$fixed_size_partitions"
            [[ $osClass == win7 && $imgType =~ [Nn] ]] && fixWin7boot "$restorepart"
        done
        restoreparts=""
        # With one partition chosen, the table on the disk stays, and the other
        # partitions keep their types and identifiers (fogproject#4683).
        if [[ $nombr -ne 1 ]]; then
            echo " * Resetting UUIDs for $disk"
            debugPause
            restoreUUIDInformation "$disk" "$sfdiskoriginalpartitionfilename" "$disk_number" "$imagePath"
        fi
        echo " * Resetting swap systems"
        debugPause
        makeAllSwapSystems "$disk" "$disk_number" "$imagePath" "$imgPartitionType"
        # fos#283: after the sgdisk writes above, rebuild a recorded hybrid MBR
        restoreHybridMBR "$disk" "$disk_number" "$imagePath"
        let disk_number+=1
    done
}
# Gets the file system identifier.
# $1 is the partition to get.
getFSID() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk
    getDiskFromPartition "$part"
    fsid="$(flock $disk sfdisk -d "$disk" |  grep "$part" | sed -n 's/.*Id=\([0-9]\+\).*\(,\|\).*/\1/p')"
}
# Gets any lvm layouts.
# $1 is the partition to search within.
getLVM() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    vgscan >/dev/null 2>&1
    local vggroup
    getVolumeGroup "${part}"
    [[ -z $vggroup ]] && return
    changeVolumeGroup "${vggroup}"
    read lvmGUID lvmSIZE <<< $(vgs --noheadings -v ${vggroup} --units s 2>/dev/null | awk '{printf("%s %s", $9, gensub(/[Ss]/,"","g",$7))}')
}
# Gets the volume group name/label.
# $1 The partition to check on.
getVolumeGroup() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    vggroup=$(pvs --noheadings ${part} | sed -n "s|.*${part}[[:space:]]\+\([A-Za-z0-9_-]\+\)[[:space:]]\+.*|\1|p")
}
# Changes to volume group
# $1 The group name to change to.
changeVolumeGroup() {
    local vggroup="$1"
    [[ -z $vggroup ]] && handleError "No group name passed (${FUNCNAME[0]})\n   Args Passed: $*"
    vgchange -a y "$vggroup"
}
# Get's volume labels from volume group.
# $1 The group to get logical volumes from.
getLogicalVolumes() {
    local vggroup="$1"
    [[ -z $vggroup ]] && handleError "No group name passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local lvs
    local lgvol
    lgvols=""
    lvs=$(lvs --noheadings ${vggroup} | sed -n 's|[[:space:]]\+\([A-Za-z0-9_-]\+\)[[:space:]]\+.*|\1|p')
    for lgvol in ${lvs}; do
        lgvols=(${lgvols} ${lgvol})
    done
}
# Get's volume device mapper.
# $1 The volume to get
# $2 The group to get
getLGDevice() {
    local lgvol="$1"
    local lggroup="$2"
    [[ -z $lgvol ]] && handleError "No volume device passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $lggroup ]] && handleError "No volume group passed (${FUNCNAME[0]})\n   Args Passed: $*"
    lgdev="/dev/mapper/${lggroup}-${lgvol}"
    read lgvUUID lgvSIZE <<< $(lvs --noheadings -v ${lggroup} --units s 2>/dev/null | awk '/'${lgvol}'/ {printf("%s %s", $5, gensub(/[Ss]/,"","g",$10))}')
}
# --- LVM per-LV capture and deploy (docs/adr/0004, resize docs/adr/0006) ----
#
# A partition holding an LVM2 physical volume is not sector-imaged. Capture
# writes sidecar files next to the usual dNpM ones plus one partclone image
# per logical volume:
#   dNpM.lvm        versioned schema: PV/VG identity and one line per LV
#   dNpM.lvm.vgcfg  vgcfgbackup output (complete LVM metadata, all UUIDs)
#   dNpM.<lv>.img   partclone image per non-swap LV
# Resizable captures first shrink the ext filesystems inside the LVs and
# record per-LV minimum sizes (LVMFORMAT 2), letting the deploy fill engine
# scale the PV partition. Deploy dispatches on the target partition size:
# same size or larger restores with pvcreate --restorefile + vgcfgrestore
# (all UUIDs preserved; extra space goes to the LVs proportionally), smaller
# rebuilds the stack with vgcreate/lvcreate at the recorded minimums plus a
# proportional share (VG/LV UUIDs regenerate; PV, filesystem, and swap UUIDs
# survive). LV devices are addressed as /dev/<vg>/<lv> and never enter the
# partition-name machinery.
#
# Streams one block device through partclone into the image store, the same
# way savePartition's inline capture does for a plain partition.
#
# $1 = source block device
# $2 = destination image file
# $3 = partclone type (extfs, ntfs, imager, ...)
savePartclone() {
    local src="$1"
    local imgfile="$2"
    local pctype="$3"
    [[ -z $src ]] && handleError "No source device passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgfile ]] && handleError "No image file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $pctype ]] && handleError "No partclone type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local fifoname="/tmp/pigz1"
    local checksum="-a0"
    [[ $pctype == imager ]] && checksum=""
    echo " * Using partclone.$pctype"
    debugPause
    uploadFormat "$fifoname" "$imgfile" bare
    partclone.$pctype --json-status=/tmp/partclone.json -n "Storage Location $storage, Image name $img" -cs $src -O $fifoname -Nf 1 $checksum
    exitcode=$?
    wait $formatPID 2>/dev/null
    formatexit=$?
    [[ $exitcode -eq 0 && ! $formatexit -eq 0 ]] && exitcode=$formatexit
    case $exitcode in
        0)
            # The HTTPS upload sent the first piece as $imgfile already.
            contentUpOn || mv ${imgfile}.000 $imgfile >/dev/null 2>&1
            echo " * Image Captured"
            debugPause
            ;;
        *)
            # An HTTPS upload that failed leaves its own message (fogproject#3028).
            contentUpReportError
            handleError "Failed to complete capture (${FUNCNAME[0]})\n    Args Passed: $*\n    CMD: partclone.$pctype -n \"Storage Location $storage, Image name $img\" -cs $src -O $fifoname -Nf 1 $checksum\n    Exit code: $exitcode$(captureSpaceLine)"
            ;;
    esac
    rm -rf $fifoname >/dev/null 2>&1
}
# Interrogates the LVM stack on a PV partition. Sets:
#   lvm_vggroup      volume group name (empty if none)
#   lvm_pvuuid       PV UUID
#   lvm_pvsize       PV size in 512-byte sectors
#   lvm_unsupported  why per-LV handling cannot apply (empty if supported)
#
# $1 = partition device holding the PV
probeLVMPartition() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    vgscan >/dev/null 2>&1
    lvm_vggroup=$(trim "$(pvs --noheadings -o vg_name "$part" 2>/dev/null)")
    lvm_pvuuid=$(trim "$(pvs --noheadings -o pv_uuid "$part" 2>/dev/null)")
    lvm_pvsize=$(pvs --noheadings --units s --nosuffix -o pv_size "$part" 2>/dev/null | awk '{printf("%d",$1)}')
    local pvcount=$(vgs --noheadings -o pv_count "$lvm_vggroup" 2>/dev/null | awk '{printf("%d",$1)}')
    lvm_unsupported=""
    if [[ -z $lvm_vggroup ]]; then
        lvm_unsupported="no volume group found on the physical volume"
    elif [[ $pvcount -ne 1 ]]; then
        lvm_unsupported="volume group $lvm_vggroup spans $pvcount physical volumes"
    # The layout of a snapshot and of its origin is linear too, only the role differs
    elif lvs --noheadings -o lv_layout,lv_role "$lvm_vggroup" 2>/dev/null | awk '$1 != "linear" || $2 ~ /snapshot|origin/' | grep -q .; then
        lvm_unsupported="volume group $lvm_vggroup contains non-linear volumes (thin/RAID/cache/snapshot)"
    fi
}
# Shrinks the ext filesystems inside a supported LVM stack ahead of capture
# and records how small each LV — and the whole PV partition — could be
# rebuilt on a deploy target. The LVs themselves are not reduced; partclone
# only captures the shrunken filesystem's used blocks either way. Layouts
# probeLVMPartition rejects are demoted to fixed size, which is exactly the
# Phase 1 behavior.
# Writes /tmp/<part>.lvmmin: one "LV <name> <minsectors>" line per LV plus
# "PARTMIN <sectors>", consumed by saveLVMPartition and
# applyLVMMinimumSizes.
#
# $1 = partition device holding the PV
shrinkLVMPartition() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    getPartitionNumber "$part"
    probeLVMPartition "$part"
    if [[ -n $lvm_unsupported ]]; then
        echo " * LVM layout is not supported for per-LV capture: $lvm_unsupported"
        echo " * Not shrinking ($part) trying fixed size"
        debugPause
        echo "$(cat "$imagePath/d1.fixed_size_partitions" | tr -d \\0):${part_number}" > "$imagePath/d1.fixed_size_partitions"
        return
    fi
    local vggroup="$lvm_vggroup"
    dots "Activating volume group ($vggroup)"
    vgchange -ay "$vggroup" >/dev/null 2>&1
    checkStatus $? "done" "Could not activate volume group $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    udevadm settle >/dev/null 2>&1
    debugPause
    local extentsize=$(vgs --noheadings --units s --nosuffix -o vg_extent_size "$vggroup" 2>/dev/null | awk '{printf("%d",$1)}')
    local pestart=$(pvs --noheadings --units s --nosuffix -o pe_start "$part" 2>/dev/null | awk '{printf("%d",$1)}')
    [[ -z $extentsize || $extentsize -lt 1 ]] && handleError "Could not read extent size of $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    local minfile="/tmp/${part##*/}.lvmmin"
    echo -n "" > "$minfile"
    local totalextents=0
    local lvname=""
    local lvsize=""
    local minsectors=0
    # Not on stdin: debugPause reads the keyboard, and would take the next volume
    while read -r -u 3 lvname lvsize; do
        [[ -z $lvname ]] && continue
        lvsize=${lvsize%.*}
        local lvdev="/dev/${vggroup}/${lvname}"
        [[ ! -e $lvdev ]] && handleError "Logical volume device missing: $lvdev (${FUNCNAME[0]})\n   Args Passed: $*"
        local fstype=""
        fsTypeSetting "$lvdev"
        minsectors=$lvsize
        if [[ $fstype == extfs ]]; then
            dots "Checking $fstype volume ($lvdev)"
            checkExtfs "$lvdev"
            checkStatus $? "done" "e2fsck failed to check $lvdev (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
            debugPause
            local extminsize=$(resize2fs -P $lvdev 2>/dev/null | awk -F': ' '{print $2}')
            local block_size=$(dumpe2fs -h $lvdev 2>/dev/null | awk '/^Block[ ]size:/{print $3}')
            local size=$(calculate "${extminsize}*${block_size}")
            local sizeadd=$(calculate "${percent}/100*${size}")
            local sizeextresize=$(calculate "${size}+${sizeadd}")
            [[ -z $sizeextresize || $sizeextresize -lt 1 ]] && handleError "Error calculating the minimum size of extfs ($lvdev) (${FUNCNAME[0]})\n   Args Passed: $*"
            # One entry for the partition: expandLVMPartition grows all its volumes
            noteShrunkPart "$part:lvm"
            dots "Shrinking $fstype volume ($lvdev)"
            resize2fs $lvdev -M >/tmp/resize2fs.txt 2>&1
            checkStatus $? "done" "Could not shrink $fstype volume ($lvdev) (${FUNCNAME[0]})\n   Info: $(cat /tmp/resize2fs.txt)\n   Args Passed: $*"
            debugPause
            dots "Checking $fstype volume ($lvdev)"
            checkExtfs "$lvdev"
            checkStatus $? "done" "Could not check shrunken volume ($lvdev) (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
            debugPause
            # ceil to sectors; calculate() rounds, which could go under
            minsectors=$(( (sizeextresize + 511) / 512 ))
            [[ $minsectors -gt $lvsize ]] && minsectors=$lvsize
        else
            echo " * Not shrinking ($lvdev $fstype)"
            debugPause
        fi
        echo "LV $lvname $minsectors" >> "$minfile"
        totalextents=$(( totalextents + (minsectors + extentsize - 1) / extentsize ))
    done 3< <(lvs --noheadings --units s --nosuffix -o lv_name,lv_size "$vggroup" 2>/dev/null)
    # one spare extent absorbs metadata rounding on the rebuilt target
    local pvminsectors=$(( pestart + (totalextents + 1) * extentsize ))
    [[ $pvminsectors -gt $lvm_pvsize ]] && pvminsectors=$lvm_pvsize
    echo "PARTMIN $pvminsectors" >> "$minfile"
    vgchange -an "$vggroup" >/dev/null 2>&1 || echo " * Warning: could not deactivate volume group $vggroup"
}
# Grows the ext filesystems inside a supported LVM stack out to their LV
# boundaries. Runs on the source after capture (undoing shrinkLVMPartition)
# and on the deploy target (claiming space the restore added to the LVs).
# XFS and btrfs grow on the deploy target only: a capture does not shrink them.
# Layouts probeLVMPartition rejects were captured raw and are skipped.
#
# $1 = partition device holding the PV
expandLVMPartition() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    probeLVMPartition "$part"
    if [[ -n $lvm_unsupported ]]; then
        echo " * Not expanding ($part) $lvm_unsupported"
        debugPause
        return
    fi
    local vggroup="$lvm_vggroup"
    dots "Activating volume group ($vggroup)"
    vgchange -ay "$vggroup" >/dev/null 2>&1
    checkStatus $? "done" "Could not activate volume group $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    udevadm settle >/dev/null 2>&1
    debugPause
    local lvname=""
    # Not on stdin: see shrinkLVMPartition
    while read -r -u 3 lvname; do
        [[ -z $lvname ]] && continue
        local lvdev="/dev/${vggroup}/${lvname}"
        local fstype=""
        fsTypeSetting "$lvdev"
        [[ $type == down && $fstype == @(xfs|btrfs) ]] && growMounted "$lvdev" "$fstype"
        [[ $fstype != extfs ]] && continue
        dots "Resizing $fstype volume ($lvdev)"
        checkExtfs "$lvdev"
        checkStatus $? "silent" "Could not check before resize (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
        resize2fs $lvdev >/tmp/resize2fs.txt 2>&1
        checkStatus $? "silent" "Could not resize $lvdev (${FUNCNAME[0]})\n   Info: $(cat /tmp/resize2fs.txt)\n   Args Passed: $*"
        checkExtfs "$lvdev"
        checkStatus $? "done" "Could not check after resize (${FUNCNAME[0]})\n   Info: $(cat /tmp/e2fsck.txt)\n   Args Passed: $*"
        debugPause
    done 3< <(lvs --noheadings -o lv_name "$vggroup" 2>/dev/null | awk '{print $1}')
    vgchange -an "$vggroup" >/dev/null 2>&1 || echo " * Warning: could not deactivate volume group $vggroup"
}
# Prints the partition lines of an sfdisk dump by number, without the device
# names. The name of a partition is left out too: sfdisk drops one that is not
# valid UTF-16 (see sameSfdiskPartitions).
#
# $1 is the file with the dump
sfdiskEntries() {
    sed -nE 's/, name="[^"]*"//; s/^[^ ]*[^0-9]([0-9]+) : (start=.*)/\1 \2/p' "$1" | tr -d ' ' | sort
}
# Saves the tables of a disk from which storeOnLayer stored a partition. It
# replaces the move, the save and the move back of an ordinary capture.
# The image gets the table in which the stored partitions have their new size and
# no gap is left. FOS writes that table to a copy of the disk in memory, so on
# the disk itself no entry moves.
#
# $1 is the disk
# $2 is the disk number of the image
# $3 is the path to the image
# $4 is the osid
# $5 is imgPartitionType
saveLayeredTables() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local want="/tmp/layer-table.want"
    local next="/tmp/layer-table.next"
    local got="/tmp/layer-table.got"
    local sfdiskminimumpartitionfilename=""
    local hybridmbrfilename=""
    local hasgpt=0
    local part=""
    local prevPart=""
    local bytes=0
    local parts=""
    getPartitions "$disk"
    sfdiskMinimumPartitionFileName "$imagePath" "$disk_number"
    # Everything that comes from the disk itself: GRUB, and a hybrid MBR
    savePartitionTablesAndBootLoaders "$disk" "$disk_number" "$imagePath" "$4" "$5" "$sfdiskminimumpartitionfilename"
    saveLocalTableCopy "$disk" "$want"
    hasGPT "$disk"
    dots "Recording the new partition sizes"
    # Not on stdin: the pause of handleError in a debug task reads the keyboard
    while read -r -u 3 part bytes; do
        if [[ $hasgpt -eq 1 ]]; then
            processSfdisk "$want" resize "$part" "$bytes" > "$next"
        else
            # An ordinary capture moves nothing on an MBR disk. Only the size
            # changes, in the unit of the table.
            awk -v p="$part" -v b="$bytes" '$1 == "sector-size:" {s = $2} $1 == p {sub(/size=[ ]*[0-9]+/, "size=" b / (s ? s : 512))} {print}' "$want" > "$next"
        fi
        # processSfdisk prints an ERROR line and leaves the size as it was
        if grep -q '^ERROR' "$next" || ! awk -v p="$part" -v b="$bytes" '$1 == "sector-size:" {s = $2} $1 == p && match($0, /size=[ ]*[0-9]+/) {ok = substr($0, RSTART + 5, RLENGTH - 5) + 0 == b / (s ? s : 512)} END {exit !ok}' "$next"; then
            handleError "Could not give $part its new size of $bytes bytes in the partition table (${FUNCNAME[0]})\n   Info: $(cat "$next")\n   Args Passed: $*"
        fi
        mv "$next" "$want"
    done 3< "$layerSizes"
    echo "Done"
    debugPause
    if [[ $hasgpt -eq 1 ]]; then
        for part in $parts; do
            if [[ -n $prevPart ]] && movePartitionInTable "$part" "$prevPart" "$want" "$next"; then
                mv "$next" "$want"
            fi
            prevPart="$part"
        done
        dots "Saving the smaller partition table"
        # 16 MiB: the two tables of a GPT disk need less than 1 MiB
        openLayer "$disk" 16 || handleError "Could not make a temporary copy of the partition table: $layerReason (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
        sfdisk --no-reread --no-tell-kernel "$layerSnap" < "$want" >>/tmp/foglayer.txt 2>&1 || handleError "sfdisk could not write the smaller partition table to the temporary copy (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
        layerStatus || handleError "The temporary copy of the partition table failed (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
        # The table as sfdisk reads it back, with the device names of the disk
        sfdisk -d "$layerSnap" 2>>/tmp/foglayer.txt | awk '
            function number(name) { return match(name, /[0-9]+$/) ? substr(name, RSTART) + 0 : 0 }
            NR == FNR { if ($1 == "device:") disk = $2; if ($2 == ":") names[number($1)] = $1; next }
            $1 == "device:" { print "device: " disk; next }
            $2 == ":" { n = number($1); sub(/^[^ ]+/, ""); print names[n] $0; next }
            { print }' "$want" - > "$got"
        [[ -n $(sfdiskEntries "$got") && $(sfdiskEntries "$got") == "$(sfdiskEntries "$want")" ]] || handleError "The temporary copy does not have the smaller partition table (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
        saveGPTBackup "$layerSnap" "$imagePath/d${disk_number}.mbr"
        layerStatus || handleError "The temporary copy of the partition table failed (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
        closeLayer || handleError "Could not close the temporary copy of the partition table (${FUNCNAME[0]})\n   Info: $(cat /tmp/foglayer.txt)\n   Args Passed: $*"
        # fos#283: savePartitionTablesAndBootLoaders recorded a hybrid MBR, and
        # d<N>.mbr keeps a protective one
        hybridMBRFileName "$imagePath" "$disk_number"
        [[ -f $hybridmbrfilename ]] && writeMBRTable "$imagePath/d${disk_number}.mbr" "$(protectiveTableHex "$(getDiskSectorCount "$disk")")"
        mv "$got" "$want"
        echo "Done"
        debugPause
    fi
    cat "$want" > "$sfdiskminimumpartitionfilename" && cmp -s "$want" "$sfdiskminimumpartitionfilename" || captureFileFailed "the smaller partition table" "$disk" "$sfdiskminimumpartitionfilename"
    rm -f "$want"
}
# Rewrites each shrunken PV partition's size in the minimum-size sfdisk dump
# to the PARTMIN shrinkLVMPartition recorded, so the deploy fill engine may
# scale the partition down to it. Starts are left alone — the fill engine
# repacks them. A no-op for disks without a shrunken LVM stack.
#
# $1 = disk
# $2 = disk number
# $3 = image path
applyLVMMinimumSizes() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local sfdiskminimumpartitionfilename=""
    sfdiskMinimumPartitionFileName "$imagePath" "$disk_number"
    local parts=""
    local part=""
    getPartitions "$disk"
    for part in $parts; do
        local minfile="/tmp/${part##*/}.lvmmin"
        [[ ! -r $minfile ]] && continue
        local pvminsectors=$(awk '$1=="PARTMIN"{print $2; exit}' "$minfile")
        [[ -z $pvminsectors ]] && continue
        # the dump's size= values are in its own logical sectors, PARTMIN
        # is 512-byte sectors
        local secsize=$(awk '$1=="sector-size:"{print $2; exit}' "$sfdiskminimumpartitionfilename")
        [[ -z $secsize ]] && secsize=512
        local minsize=$(( (pvminsectors * 512 + secsize - 1) / secsize ))
        dots "Recording LVM minimum size for ($part)"
        awk -v part="$part" -v newsize="$minsize" '$1 == part {sub(/size=[[:space:]]*[0-9]+/, "size=" newsize)} {print}' "$sfdiskminimumpartitionfilename" > /tmp/lvmmindump.tmp
        checkStatus $? "silent" "Could not rewrite minimum partition dump (${FUNCNAME[0]})\n   Args Passed: $*"
        # Not mv: it warns when it cannot keep the owner on the image folder
        cat /tmp/lvmmindump.tmp 2>/dev/null > "$sfdiskminimumpartitionfilename" && cmp -s /tmp/lvmmindump.tmp "$sfdiskminimumpartitionfilename" || captureFileFailed "the smaller partition table" "$disk" "$sfdiskminimumpartitionfilename"
        rm -f /tmp/lvmmindump.tmp
        echo "Done"
        debugPause
    done
}
# Captures an LVM2 PV partition: sidecar metadata plus one image per LV.
# Unsupported topologies (multi-PV VG, non-linear LVs) fall back to the
# raw partclone.imager blob — the pre-LVM behavior — with a loud notice.
# On resizable captures shrinkLVMPartition has already run; its recorded
# minimums go into the sidecar so a smaller target can rebuild the stack.
#
# $1 = partition device holding the PV
# $2 = disk number
# $3 = image path
saveLVMPartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    getPartitionNumber "$part"
    probeLVMPartition "$part"
    local vggroup="$lvm_vggroup"
    local pvuuid="$lvm_pvuuid"
    local pvsize="$lvm_pvsize"
    if [[ -n $lvm_unsupported ]]; then
        # Raw would be the open data of a LUKS partition, as if it had no encryption
        [[ -n $luksOpen ]] && handleError "FOS cannot read the LVM volumes in the encrypted partition any more: $lvm_unsupported. Capture again. If it fails again, $(luksRawHint "$part"). (${FUNCNAME[0]})\n   Args Passed: $*"
        echo " * LVM layout is not supported for per-LV capture: $lvm_unsupported"
        echo " * Falling back to raw capture of the whole physical volume"
        debugPause
        savePartclone "$part" "$imagePath/d${disk_number}p${part_number}.img" "imager"
        rawFact "$part" "$lvm_unsupported"
        return
    fi
    setLvmReadOnly "$vggroup"
    dots "Activating volume group ($vggroup)"
    vgchange -ay "${lvmReadOnly[@]}" "$vggroup" >/dev/null 2>&1
    checkStatus $? "done" "Could not activate volume group $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    udevadm settle >/dev/null 2>&1
    debugPause
    local lvmfilename=""
    local lvmvgcfgfilename=""
    lvmFileName "$imagePath" "$disk_number" "$part_number"
    lvmVgcfgFileName "$imagePath" "$disk_number" "$part_number"
    dots "Saving LVM metadata"
    vgcfgbackup -f "$lvmvgcfgfilename" "$vggroup" >/dev/null 2>&1
    checkStatus $? "done" "Could not back up LVM metadata of $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
    local vguuid=$(trim "$(vgs --noheadings -o vg_uuid "$vggroup" 2>/dev/null)")
    local extentsize=$(vgs --noheadings --units s --nosuffix -o vg_extent_size "$vggroup" 2>/dev/null | awk '{printf("%d",$1)}')
    # non-resizable captures have no minfile: minimums default to the sizes
    local minfile="/tmp/${part##*/}.lvmmin"
    local pvminsize=""
    [[ -r $minfile ]] && pvminsize=$(awk '$1=="PARTMIN"{print $2; exit}' "$minfile")
    [[ -z $pvminsize ]] && pvminsize=$pvsize
    # saveLuksPartition has written the first lines already
    [[ -n $luksOpen ]] || echo "LVMFORMAT 2" > "$lvmfilename"
    echo "PV $pvuuid $part $pvsize $pvminsize" >> "$lvmfilename"
    echo "VG $vggroup $vguuid $extentsize" >> "$lvmfilename"
    local lvname=""
    local lvuuid=""
    local lvsize=""
    local lvminsize=""
    # Not on stdin: see shrinkLVMPartition
    while read -r -u 3 lvname lvuuid lvsize; do
        [[ -z $lvname ]] && continue
        local lvdev="/dev/${vggroup}/${lvname}"
        [[ ! -e $lvdev ]] && handleError "Logical volume device missing: $lvdev (${FUNCNAME[0]})\n   Args Passed: $*"
        local fstype=""
        fsTypeSetting "$lvdev"
        # A PV nested inside an LV is out of scope; capture that LV raw.
        [[ $fstype == lvm ]] && fstype="imager"
        # Here, because after the loop the volumes cannot be read
        noteCaptureFact volume "$part" "$lvname" "$(captureFactType "$lvdev")" "$fstype"
        lvminsize=""
        [[ -r $minfile ]] && lvminsize=$(awk -v lv="$lvname" '$1=="LV" && $2==lv {print $3; exit}' "$minfile")
        [[ -z $lvminsize ]] && lvminsize=${lvsize%.*}
        if [[ $fstype == swap ]]; then
            local swapuuid=$(blkid -po udev "$lvdev" | awk -F= '/FS_UUID=/{print $2}')
            echo "LV $lvname $lvuuid ${lvsize%.*} $lvminsize $fstype - ${swapuuid:--}" >> "$lvmfilename"
            echo " * Saving swap volume UUID ($lvdev)"
            debugPause
            continue
        fi
        local lvmlvimagefilename=""
        lvmLVImageFileName "$imagePath" "$disk_number" "$part_number" "$lvname"
        echo "LV $lvname $lvuuid ${lvsize%.*} $lvminsize $fstype ${lvmlvimagefilename##*/} -" >> "$lvmfilename"
        echo " * Processing Logical Volume: $lvdev ($fstype)"
        debugPause
        savePartclone "$lvdev" "$lvmlvimagefilename" "$fstype"
    done 3< <(lvs --noheadings --units s --nosuffix -o lv_name,lv_uuid,lv_size "$vggroup" 2>/dev/null)
    vgchange -an "$vggroup" >/dev/null 2>&1 || echo " * Warning: could not deactivate volume group $vggroup"
}
# Grows a restored volume group into a target partition larger than the
# original PV: pvresize claims the new space, then the free extents are
# spread across the non-swap LVs proportionally to their original sizes —
# the same policy the fill engine applies to partitions. Swap LVs keep
# their original size. Filesystems grow later, in expandLVMPartition.
# Format-2 sidecars only.
#
# $1 = partition device holding the PV
# $2 = volume group
# $3 = sidecar file
growLVMPartition() {
    local part="$1"
    local vggroup="$2"
    local lvmfilename="$3"
    [[ -z $lvmfilename ]] && handleError "No sidecar file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    dots "Growing physical volume ($part)"
    pvresize "$part" >/dev/null 2>&1
    checkStatus $? "done" "Could not grow physical volume on $part (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
    local freeextents=$(vgs --noheadings -o vg_free_count "$vggroup" 2>/dev/null | awk '{printf("%d",$1)}')
    [[ $freeextents -lt 1 ]] && return
    local tag=""
    local lvname=""
    local lvuuid=""
    local lvsize=""
    local lvminsize=""
    local lvfstype=""
    local lvimage=""
    local swapuuid=""
    local totalorig=0
    local lastlv=""
    while read -r tag lvname lvuuid lvsize lvminsize lvfstype lvimage swapuuid; do
        [[ $tag != LV || $lvfstype == swap ]] && continue
        totalorig=$(( totalorig + lvsize ))
        lastlv=$lvname
    done < "$lvmfilename"
    [[ $totalorig -lt 1 ]] && return
    local usedextents=0
    local share=0
    # Not on stdin: see shrinkLVMPartition
    while read -r -u 3 tag lvname lvuuid lvsize lvminsize lvfstype lvimage swapuuid; do
        [[ $tag != LV || $lvfstype == swap ]] && continue
        if [[ $lvname == $lastlv ]]; then
            share=$(( freeextents - usedextents ))
        else
            share=$(( freeextents * lvsize / totalorig ))
        fi
        usedextents=$(( usedextents + share ))
        [[ $share -lt 1 ]] && continue
        dots "Growing logical volume ($lvname)"
        lvextend -l +${share} "/dev/${vggroup}/${lvname}" >/dev/null 2>&1
        checkStatus $? "done" "Could not grow logical volume $lvname (${FUNCNAME[0]})\n   Args Passed: $*"
        debugPause
    done 3< "$lvmfilename"
}
# Rebuilds an LVM stack in a target partition smaller than the original PV.
# vgcfgrestore cannot apply metadata describing more extents than the PV
# holds, so the stack is recreated with the standard tools instead: each
# non-swap LV gets its recorded minimum plus a share of the surplus
# proportional to its original size; swap LVs keep their original size.
# The PV UUID, VG/LV names, filesystem UUIDs, and swap UUIDs all survive;
# the VG and LV UUIDs regenerate (docs/adr/0006). Format-2 sidecars only.
#
# $1 = partition device to hold the PV
# $2 = PV UUID to recreate
# $3 = volume group name
# $4 = extent size in 512-byte sectors
# $5 = sidecar file
rebuildLVMPartition() {
    local part="$1"
    local pvuuid="$2"
    local vggroup="$3"
    local extentsize="$4"
    local lvmfilename="$5"
    [[ -z $lvmfilename ]] && handleError "No sidecar file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $extentsize || $extentsize -lt 1 ]] && handleError "No extent size in LVM sidecar (${FUNCNAME[0]})\n   Args Passed: $*"
    dots "Recreating physical volume"
    pvcreate -ff -y --norestorefile --uuid "$pvuuid" "$part" >/dev/null 2>&1
    checkStatus $? "done" "Could not recreate physical volume on $part (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
    dots "Recreating volume group ($vggroup)"
    vgcreate -y -s "${extentsize}s" "$vggroup" "$part" >/dev/null 2>&1
    checkStatus $? "done" "Could not recreate volume group $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
    local freeextents=$(vgs --noheadings -o vg_free_count "$vggroup" 2>/dev/null | awk '{printf("%d",$1)}')
    local tag=""
    local lvname=""
    local lvuuid=""
    local lvsize=""
    local lvminsize=""
    local lvfstype=""
    local lvimage=""
    local swapuuid=""
    local totalminextents=0
    local totalorig=0
    local lastlv=""
    while read -r tag lvname lvuuid lvsize lvminsize lvfstype lvimage swapuuid; do
        [[ $tag != LV ]] && continue
        if [[ $lvfstype == swap ]]; then
            totalminextents=$(( totalminextents + (lvsize + extentsize - 1) / extentsize ))
        else
            totalminextents=$(( totalminextents + (lvminsize + extentsize - 1) / extentsize ))
            totalorig=$(( totalorig + lvsize ))
            lastlv=$lvname
        fi
    done < "$lvmfilename"
    local surplus=$(( freeextents - totalminextents ))
    [[ $surplus -lt 0 ]] && handleError "Partition $part is too small for the minimum LVM layout ($freeextents extents available, $totalminextents needed) (${FUNCNAME[0]})\n   Args Passed: $*"
    local usedsurplus=0
    local share=0
    local extents=0
    # Not on stdin: see shrinkLVMPartition
    while read -r -u 3 tag lvname lvuuid lvsize lvminsize lvfstype lvimage swapuuid; do
        [[ $tag != LV ]] && continue
        if [[ $lvfstype == swap ]]; then
            extents=$(( (lvsize + extentsize - 1) / extentsize ))
        else
            if [[ $lvname == $lastlv ]]; then
                share=$(( surplus - usedsurplus ))
            else
                share=$(( surplus * lvsize / totalorig ))
            fi
            usedsurplus=$(( usedsurplus + share ))
            extents=$(( (lvminsize + extentsize - 1) / extentsize + share ))
        fi
        dots "Recreating logical volume ($lvname)"
        lvcreate -y -Wn -Zn -l "$extents" -n "$lvname" "$vggroup" >/dev/null 2>&1
        checkStatus $? "done" "Could not recreate logical volume $lvname (${FUNCNAME[0]})\n   Args Passed: $*"
        debugPause
    done 3< "$lvmfilename"
    dots "Activating volume group ($vggroup)"
    vgchange -ay "$vggroup" >/dev/null 2>&1
    checkStatus $? "done" "Could not activate volume group $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
    udevadm settle >/dev/null 2>&1
    debugPause
}
# Prints the smallest partition on which the captured metadata of an LVM image can be
# restored, in sectors of 512 bytes. The sidecar has only the size of the extents. The
# space before them (pe_start) is in the metadata backup beside it, normally 2048.
#
# $1 is the sidecar
lvmFullSectors() {
    local pestart=$(awk '$1 == "pe_start" && $3 ~ /^[0-9]+$/ { print $3; exit }' "$1.vgcfg" 2>/dev/null)
    awk -v pestart="${pestart:-2048}" '$1 == "PV" && $4 != "" { printf "%.0f\n", $4 + pestart; exit }' "$1"
}
# Prints the smallest partition that an LVM image can go to, in sectors of 512 bytes:
# the recorded minimum. Without one (format 1), or when the capture could not make the
# volume group smaller, it is the size of lvmFullSectors.
#
# $1 is the sidecar
lvmMinSectors() {
    awk -v full="$(lvmFullSectors "$1")" '$1 == "PV" { print ($5 == "" || $5 + 0 >= $4 + 0 ? full : $5); exit }' "$1"
}
# Recreates and restores an LVM2 stack captured by saveLVMPartition,
# dispatching on the target partition's size. Same size or larger runs
# LVM's own disaster-recovery procedure — pvcreate --restorefile plus
# vgcfgrestore — so the PV, VG, and every LV come back with their original
# UUIDs and exact segment layout; a larger target then grows the stack
# (growLVMPartition). A smaller target rebuilds the stack at the recorded
# minimums (rebuildLVMPartition) or refuses if it cannot fit. Failures are
# fatal (docs/adr/0003).
#
# $1 = partition device to hold the PV
# $2 = disk number
# $3 = image path
# $4 = multicast flag
restoreLVMPartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    local mc="$4"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ $mc == yes ]]; then
        # The sender must emit this partition's LV files in sidecar order
        # (docs/adr/0007); against an older server the receivers would join
        # the wrong file's session, so refuse before the target is touched.
        # The CALL is checked before its answer is interpreted. This used to
        # read the body straight out of $( ), so a server that could not be
        # reached produced an empty $servercaps, which does not contain "mclvm",
        # and the operator was told their server was too old to multicast LVM --
        # a claim about the server's VERSION drawn from what may have been a
        # dead network. Same shape as fogproject GH-1266. The refusal itself is
        # unchanged: without a positive mclvm we still stop before touching the
        # target, because joining the wrong file's session is worse.
        local servercaps=""
        if ! callServer "${web}service/getversion.php?caps=1"; then
            handleError "Cannot confirm the FOG server supports multicast deploy of LVM images: ${serverReason} (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        servercaps="$serverBody"
        [[ $servercaps != *mclvm* ]] && handleError "The FOG server does not support multicast deploy of LVM images; update the server or deploy unicast (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    local part_number=0
    getPartitionNumber "$part"
    local lvmfilename=""
    local lvmvgcfgfilename=""
    lvmFileName "$imagePath" "$disk_number" "$part_number"
    lvmVgcfgFileName "$imagePath" "$disk_number" "$part_number"
    [[ ! -r $lvmvgcfgfilename ]] && handleError "LVM metadata backup missing: $lvmvgcfgfilename (${FUNCNAME[0]})\n   Args Passed: $*"
    local lvmformat=$(head -n 1 "$lvmfilename")
    # In a LUKS partition the lines about LVM are those of format 2
    [[ -n $luksOpen && $lvmformat == "LUKSFORMAT 1" ]] && lvmformat="LVMFORMAT 2"
    case $lvmformat in
        "LVMFORMAT 1"|"LVMFORMAT 2")
            ;;
        *)
            handleError "Image was captured with a newer LVM format ($lvmformat), update FOS (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    local pvuuid=$(awk '$1=="PV"{print $2; exit}' "$lvmfilename")
    local pvsize=$(awk '$1=="PV"{print $4; exit}' "$lvmfilename")
    local pvfullsize=$(lvmFullSectors "$lvmfilename")
    local pvminsize=$(lvmMinSectors "$lvmfilename")
    local vggroup=$(awk '$1=="VG"{print $2; exit}' "$lvmfilename")
    local extentsize=$(awk '$1=="VG"{print $4; exit}' "$lvmfilename")
    [[ -z $pvuuid || -z $vggroup || -z $pvsize ]] && handleError "Incomplete LVM sidecar: $lvmfilename (${FUNCNAME[0]})\n   Args Passed: $*"
    local targetsize=$(blockdev --getsz "$part" 2>/dev/null)
    [[ -z $targetsize || $targetsize -lt 1 ]] && handleError "Could not read the size of $part (${FUNCNAME[0]})\n   Args Passed: $*"
    # Refuse before the target is touched.
    if [[ $targetsize -lt $pvfullsize ]]; then
        [[ $lvmformat == "LVMFORMAT 1" ]] && handleError "Target partition $part is smaller than the original physical volume and the image records no LVM minimum sizes; recapture with a current FOS or deploy to a same-size-or-larger disk (${FUNCNAME[0]})\n   Args Passed: $*"
        [[ $targetsize -lt $pvminsize ]] && handleError "Target partition $part ($targetsize sectors) is smaller than the minimum this image can shrink to ($pvminsize sectors) (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    local split=''
    if [[ $imgFormat -eq 6 || $imgFormat -eq 4 || $imgFormat -eq 2 ]]; then
        split='*'
    fi
    echo " * Restoring LVM volume group ($vggroup) to $part"
    debugPause
    # A previous life of this target may have left volume groups active;
    # stale device mappings would collide with the names being restored.
    vgchange -an >/dev/null 2>&1
    wipefs -a "$part" >/dev/null 2>&1
    if [[ $targetsize -ge $pvfullsize ]]; then
        dots "Recreating physical volume"
        pvcreate -ff -y --uuid "$pvuuid" --restorefile "$lvmvgcfgfilename" "$part" >/dev/null 2>&1
        checkStatus $? "done" "Could not recreate physical volume on $part (${FUNCNAME[0]})\n   Args Passed: $*"
        debugPause
        dots "Restoring volume group metadata"
        vgcfgrestore -f "$lvmvgcfgfilename" "$vggroup" >/dev/null 2>&1
        checkStatus $? "done" "Could not restore volume group metadata of $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
        debugPause
        dots "Activating volume group ($vggroup)"
        vgchange -ay "$vggroup" >/dev/null 2>&1
        checkStatus $? "done" "Could not activate volume group $vggroup (${FUNCNAME[0]})\n   Args Passed: $*"
        udevadm settle >/dev/null 2>&1
        debugPause
        # format 1 recorded no per-LV originals to distribute by; its extra
        # space stays unallocated in the VG, exactly as Phase 1 left it
        if [[ $targetsize -gt $pvsize && $lvmformat == "LVMFORMAT 2" ]]; then
            growLVMPartition "$part" "$vggroup" "$lvmfilename"
        fi
    else
        rebuildLVMPartition "$part" "$pvuuid" "$vggroup" "$extentsize" "$lvmfilename"
    fi
    local tag=""
    local lvname=""
    local lvuuid=""
    local lvsize=""
    local lvminsize=""
    local lvfstype=""
    local lvimage=""
    local swapuuid=""
    # Not on stdin: see shrinkLVMPartition
    while read -r -u 3 tag lvname lvuuid lvsize lvminsize lvfstype lvimage swapuuid; do
        [[ $tag != LV ]] && continue
        if [[ $lvmformat == "LVMFORMAT 1" ]]; then
            # format 1 has no minimum-size column; shift the trailing fields
            swapuuid=$lvimage
            lvimage=$lvfstype
            lvfstype=$lvminsize
            lvminsize=$lvsize
        fi
        local lvdev="/dev/${vggroup}/${lvname}"
        [[ ! -e $lvdev ]] && handleError "Logical volume missing after restore: $lvdev (${FUNCNAME[0]})\n   Args Passed: $*"
        if [[ $lvfstype == swap ]]; then
            dots "Recreating swap volume ($lvname)"
            local option=""
            [[ -n $swapuuid && $swapuuid != - ]] && option="-U $swapuuid"
            mkswap $option "$lvdev" >/dev/null 2>&1
            checkStatus $? "done" "Could not create swap on $lvdev (${FUNCNAME[0]})\n   Args Passed: $*"
            debugPause
            continue
        fi
        [[ -z $lvimage || $lvimage == - ]] && continue
        local imgfile="$imagePath/${lvimage}${split}"
        ls $imgfile >/dev/null 2>&1
        [[ ! $? -eq 0 ]] && handleError "Logical volume image missing: $imgfile (${FUNCNAME[0]})\n   Args Passed: $*"
        echo " * Processing Logical Volume: $lvdev"
        debugPause
        writeImage "$imgfile" "$lvdev" "$mc"
    done 3< "$lvmfilename"
    # Leave the stack inactive so the deployed OS boots from a clean state.
    vgchange -an "$vggroup" >/dev/null 2>&1 || echo " * Warning: could not deactivate volume group $vggroup"
}
# Trims character from string
# $1 The variable to trim
trim() {
    local var="$1"
    var="${var#${var%%[![:space:]]*}}"
    var="${var%${var##*[![:space:]]}}"
    echo -n "$var"
}
# Calculates information
calculate() {
    echo $(awk 'BEGIN{printf "%.0f\n", '$*'}')
}
# Calculates information and returns full float
calculate_float() {
    echo $(awk 'BEGIN{printf "%f\n", '$*'}');
}
