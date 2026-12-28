#!/bin/bash
#
# Assertion harness for choosing the target disk at the client (fogproject#2419).
#
#   tests/checks/disk-select.sh   # run all cases, exit non-zero on any failure
#
# The server sends diskselect=1 on a deploy task when the admin ticks "Choose
# the target disk at the client". It sends diskselect=multi from the iPXE
# Deploy Image paths (fos#270). This harness locks the FOS half:
#
#   1. getHardDisk() shows selectTargetDisk()'s menu only for a unicast deploy
#      (type=down, imgType != mpa), and only once per boot. diskselect=1
#      always asks, even over a Host Primary Disk. diskselect=multi asks only
#      when the pool holds two or more disks (USB included) and no Host
#      Primary Disk is set; else the automatic choice runs. Any other value
#      shows no menu.
#   2. The choice becomes $fdrive (WWN, else serial, else path) in memory, and
#      the existing Host Primary Disk matcher resolves it. A twin that shares
#      the identity is refused rather than guessed.
#   3. A timeout, a cancel, or three invalid answers stop the task with "No
#      change was made to any disk". A USB or removable pick needs a typed yes.
#   4. verifySelectedDisk() re-reads the identity of $hd before the first write.
#
# Mechanism mirrors tests/checks/firmware-raid.sh: source a sandbox copy of the
# library, PATH-shadow lsblk, blockdev and blkid, and replace handleError() with
# one that prints and exits, as the real one does. Each case runs in a subshell
# so the exit ends only that case.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
# [[ -b $hd ]] cannot be stubbed, and the test disks are not real block
# devices: the sandbox copy tests a file under $SANDBOX/dev instead.
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/sys/block/#$SANDBOX/sys/block/#" \
    -e "s#\[\[ ! -b \$hd \]\]#[[ ! -e $SANDBOX\$hd ]]#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
grep -q "\[\[ ! -e $SANDBOX\\\$hd \]\]" "$SANDBOX/funcs.sh" ||
    { echo "ERROR: the -b rewrite did not match verifySelectedDisk()" >&2; exit 2; }

mkdir -p "$SANDBOX/dev"
for d in sda sdb sdc sdd; do : > "$SANDBOX/dev/$d"; done

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"

# lsblk double. FAKE_DISKS lists the disks. FAKE_WWN_B overrides the WWN of sdb
# (a changed disk, or a twin of sda). sdb's model carries trailing blanks, as
# real lsblk output does. sdd has no serial and no WWN. sdc is a USB stick.
cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
case "$*" in
    *KNAME,SIZE*)
        for d in ${FAKE_DISKS:-sda sdb}; do
            case $d in sda) s=500G ;; sdb) s=1T ;; sdc) s=32G ;; sdd) s=250G ;; esac
            printf '/dev/%s %s\n' "$d" "$s"
        done
        exit 0
        ;;
esac
fields="${@: -2:1}"
dev="${@: -1}"
val() { # val <field>
    case $dev:$1 in
        /dev/sda:SIZE) echo 500G ;;  /dev/sda:MODEL) echo "Disk A" ;;
        /dev/sda:SERIAL) echo SERA ;; /dev/sda:WWN) echo 0xaaa ;;
        /dev/sda:TRAN) echo sata ;;  /dev/sda:RM) echo 0 ;;
        /dev/sdb:SIZE) echo 1T ;;    /dev/sdb:MODEL) echo "Disk B   " ;;
        /dev/sdb:SERIAL) echo SERB ;; /dev/sdb:WWN) echo "${FAKE_WWN_B-0xbbb}" ;;
        /dev/sdb:TRAN) echo nvme ;;  /dev/sdb:RM) echo 0 ;;
        /dev/sdc:SIZE) echo 32G ;;   /dev/sdc:MODEL) echo "USB Stick" ;;
        /dev/sdc:SERIAL) echo SERC ;; /dev/sdc:WWN) echo 0xccc ;;
        /dev/sdc:TRAN) echo usb ;;   /dev/sdc:RM) echo 1 ;;
        /dev/sdd:SIZE) echo 250G ;;  /dev/sdd:MODEL) echo Plain ;;
        /dev/sdd:SERIAL|/dev/sdd:WWN) echo "" ;;
        /dev/sdd:TRAN) echo sata ;;  /dev/sdd:RM) echo 0 ;;
        *) echo "" ;;
    esac
}
out=""
for f in ${fields//,/ }; do out="$out$f=\"$(val "$f")\" "; done
echo "${out% }"
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case "${@: -1}" in
    /dev/sda) echo 500000000000 ;;
    /dev/sdb) echo 1000000000000 ;;
    /dev/sdc) echo 32000000000 ;;
    *) echo 250000000000 ;;
esac
STUB
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
exit 2
STUB
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"

# shellcheck disable=SC1090
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
# The real handleError ends the task. This one prints and exits the case's
# subshell, so nothing after it runs, as in FOS.
handleError() { echo "ABORT: $*"; exit 1; }
mdHolders() { :; }

fail=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; [[ -n $2 ]] && echo "      $2"; fail=1; }

# ghd <type> <imgType> <diskselect> [fdrive]: run getHardDisk with the stdin
# passed on the caller's redirect. Prints the menu, then the result line, which
# an abort never reaches. The optional fourth argument is the Host Primary Disk.
ghd() {
    fdrive="${4:-}"; imgType="$2"; type="$1"; diskselect="$3"; img="TestImage"
    largesize=""; smallsize=""; hd=""; disks=""; diskselectid=""; diskselectdev=""
    getHardDisk 2>&1
    echo "RESULT hd=$hd|fdrive=$fdrive|id=$diskselectid"
}
result() { grep '^RESULT' <<<"$1" | tail -1; }
aborted() { grep -m1 '^ABORT' <<<"$1"; }

# (a) diskselect unset: no prompt, the automatic choice.
got=$(ghd down n "" </dev/null)
[[ $got != *"Select the target disk"* && $(result "$got") == "RESULT hd=/dev/sda|fdrive=|id=" ]] &&
    ok "diskselect unset: no prompt, the automatic choice" ||
    bad "diskselect unset: no prompt, the automatic choice" "got: $got"

# (b) two internal disks, pick the second.
got=$(ghd down n 1 <<<"2")
[[ $(result "$got") == "RESULT hd=/dev/sdb|fdrive=0xbbb|id=0xbbb" ]] &&
    ok "two internal disks, input 2: hd is the second disk, fdrive is its WWN" ||
    bad "two internal disks, input 2: hd is the second disk, fdrive is its WWN" "got: $got"
[[ $got == *"Select the target disk for this deploy"* && $got == *"Image: TestImage"* &&
   $got == *"  1) /dev/sda  500G  Disk A  SERA  SATA"* &&
   $got == *"  2) /dev/sdb  1T  Disk B  SERB  NVME"* &&
   $got == *"WARNING: Everything on the selected disk will be erased."* &&
   $got == *"Target disk selected: /dev/sdb (0xbbb)"* ]] &&
    ok "the menu shows the header, the image, one row per disk, the warning" ||
    bad "the menu shows the header, the image, one row per disk, the warning" "got: $got"

# (c) cancel.
for c in c C; do
    got=$(ghd down n 1 <<<"$c")
    [[ $got == *"ABORT: Target disk selection canceled"*"No change was made to any disk."* &&
       -z $(result "$got") ]] &&
        ok "input '$c': handleError, no disk set" ||
        bad "input '$c': handleError, no disk set" "got: $got"
done

# (d) timeout and end of input: read fails.
got=$(ghd down n 1 </dev/null)
[[ $got == *"ABORT: No target disk was selected (timeout)"*"No change was made to any disk."* &&
   -z $(result "$got") ]] &&
    ok "no input (read fails): handleError, no disk set" ||
    bad "no input (read fails): handleError, no disk set" "got: $got"

# Invalid input asks again, up to three times.
got=$(ghd down n 1 <<<$'9\nx\n1')
[[ $(result "$got") == "RESULT hd=/dev/sda|fdrive=0xaaa|id=0xaaa" ]] &&
    ok "two invalid answers then 1: the third try selects the first disk" ||
    bad "two invalid answers then 1: the third try selects the first disk" "got: $got"
got=$(ghd down n 1 <<<$'9\nx\n0')
[[ $got == *"ABORT: Invalid selection: '0'"*"No change was made to any disk."* ]] &&
    ok "three invalid answers: handleError" ||
    bad "three invalid answers: handleError" "got: $got"

# (e) USB disk chosen: a typed yes is required.
got=$(FAKE_DISKS="sda sdc" ghd down n 1 <<<$'2\nyes')
[[ $(result "$got") == "RESULT hd=/dev/sdc|fdrive=0xccc|id=0xccc" &&
   $got == *"  2) /dev/sdc  32G  USB Stick  SERC  External USB"* &&
   $got == *"This is an external/removable disk. Type yes to deploy to it:"* ]] &&
    ok "USB disk chosen, yes: selected, row marked External USB" ||
    bad "USB disk chosen, yes: selected, row marked External USB" "got: $got"
for a in no YES y ""; do
    got=$(FAKE_DISKS="sda sdc" ghd down n 1 <<<$'2\n'"$a")
    [[ $got == *"ABORT: Deploy to external disk not confirmed"*"No change was made to any disk."* &&
       -z $(result "$got") ]] &&
        ok "USB disk chosen, '$a': handleError, no disk set" ||
        bad "USB disk chosen, '$a': handleError, no disk set" "got: $got"
done
got=$(FAKE_DISKS="sda sdc" ghd down n 1 <<<"2")
[[ $got == *"ABORT: Deploy to external disk not confirmed"* ]] &&
    ok "USB disk chosen, no second answer: handleError" ||
    bad "USB disk chosen, no second answer: handleError" "got: $got"
got=$(FAKE_DISKS="sda sdc" ghd down n 1 <<<"1")
[[ $(result "$got") == "RESULT hd=/dev/sda|fdrive=0xaaa|id=0xaaa" && $got != *"Type yes"* ]] &&
    ok "an internal disk with a USB stick present: no second prompt" ||
    bad "an internal disk with a USB stick present: no second prompt" "got: $got"

# (f) a multi-disk image and (g) a capture: no prompt.
got=$(ghd down mpa 1 </dev/null)
[[ $got != *"Select the target disk"* && $got != *ABORT* ]] &&
    ok "imgType=mpa: no prompt" ||
    bad "imgType=mpa: no prompt" "got: $got"
got=$(ghd up n 1 </dev/null)
[[ $got != *"Select the target disk"* && $(result "$got") == "RESULT hd=/dev/sda|fdrive=|id=" ]] &&
    ok "type=up: no prompt, the automatic choice" ||
    bad "type=up: no prompt, the automatic choice" "got: $got"

# (h) verifySelectedDisk.
vsd() { # vsd <hd> <id>
    hd="$1"; diskselectid="$2"; diskselectdev="/dev/sdb"
    verifySelectedDisk 2>&1
    echo "RESULT"
}
got=$(vsd /dev/sdb 0xbbb)
[[ $got == *"Target disk confirmed: /dev/sdb (0xbbb)"* && $got != *ABORT* ]] &&
    ok "verify: a matching identity passes" ||
    bad "verify: a matching identity passes" "got: $got"
got=$(FAKE_WWN_B=0xzzz vsd /dev/sdb 0xbbb)
[[ $got == *"ABORT: The selected disk changed or disappeared before the deploy: expected 0xbbb on /dev/sdb"*"No change was made to any disk."* ]] &&
    ok "verify: a changed WWN stops the deploy" ||
    bad "verify: a changed WWN stops the deploy" "got: $got"
got=$(vsd /dev/sdx 0xbbb)
[[ $got == *"ABORT: The selected disk changed or disappeared"* ]] &&
    ok "verify: a missing device stops the deploy" ||
    bad "verify: a missing device stops the deploy" "got: $got"
got=$(vsd /dev/sdb "")
[[ $got != *ABORT* && $got != *confirmed* ]] &&
    ok "verify: nothing selected is a no-op" ||
    bad "verify: nothing selected is a no-op" "got: $got"

# (i) a disk with no WWN and no serial is identified by its path.
got=$(FAKE_DISKS="sdd" ghd down n 1 <<<"1")
[[ $(result "$got") == "RESULT hd=/dev/sdd|fdrive=/dev/sdd|id=/dev/sdd" ]] &&
    ok "no WWN and no serial: the identity is the path" ||
    bad "no WWN and no serial: the identity is the path" "got: $got"
got=$(vsd /dev/sdd /dev/sdd)
[[ $got == *"Target disk confirmed: /dev/sdd (/dev/sdd)"* ]] &&
    ok "verify: a path identity passes" ||
    bad "verify: a path identity passes" "got: $got"

# Two disks share an identity: the pick of the second must not resolve to the first.
got=$(FAKE_WWN_B=0xaaa ghd down n 1 <<<"2")
[[ $got == *"ABORT: The selected disk could not be identified unambiguously"*"No change was made to any disk."* ]] &&
    ok "twin identities: picking the second is refused, not resolved to the first" ||
    bad "twin identities: picking the second is refused, not resolved to the first" "got: $got"

# The menu shows once per boot: a second getHardDisk() call keeps the choice.
got=$(
    fdrive=""; imgType=n; type=down; diskselect=1; img=""; largesize=""; smallsize=""
    diskselectid=""; diskselectdev=""
    { getHardDisk; getHardDisk; echo "RESULT hd=$hd"; } <<<"2" 2>&1
)
[[ $got == *"RESULT hd=/dev/sdb"* && $(grep -c 'Select the target disk' <<<"$got") -eq 1 ]] &&
    ok "a second getHardDisk() call does not ask again" ||
    bad "a second getHardDisk() call does not ask again" "got: $got"

# diskselect=multi (fos#270): the menu only when two or more disks qualify and
# no Host Primary Disk is set. The pool is the one the menu lists, USB included.
got=$(ghd down n multi <<<"2")
[[ $got == *"Select the target disk for this deploy"* &&
   $(result "$got") == "RESULT hd=/dev/sdb|fdrive=0xbbb|id=0xbbb" ]] &&
    ok "multi, two internal disks: the menu appears, input 2 selects the second" ||
    bad "multi, two internal disks: the menu appears, input 2 selects the second" "got: $got"
got=$(FAKE_DISKS="sda sdb sdc" ghd down n multi <<<"1")
[[ $got == *"  1) /dev/sda "* && $got == *"  2) /dev/sdb "* && $got == *"  3) /dev/sdc "* &&
   $(result "$got") == "RESULT hd=/dev/sda|fdrive=0xaaa|id=0xaaa" ]] &&
    ok "multi, two internal disks and a USB disk: the menu lists three" ||
    bad "multi, two internal disks and a USB disk: the menu lists three" "got: $got"
got=$(FAKE_DISKS="sda sdc" ghd down n multi <<<"1")
[[ $got == *"  1) /dev/sda "* && $got == *"  2) /dev/sdc "* && $got != *"  3) "* &&
   $(result "$got") == "RESULT hd=/dev/sda|fdrive=0xaaa|id=0xaaa" ]] &&
    ok "multi, one internal disk and a USB disk: the menu lists two" ||
    bad "multi, one internal disk and a USB disk: the menu lists two" "got: $got"
got=$(FAKE_DISKS="sda" ghd down n multi </dev/null)
[[ $got != *"Select the target disk"* && $got != *ABORT* &&
   $(result "$got") == "RESULT hd=/dev/sda|fdrive=|id=" ]] &&
    ok "multi, one internal disk: no menu, hd is that disk" ||
    bad "multi, one internal disk: no menu, hd is that disk" "got: $got"
got=$(ghd down n multi SERB </dev/null)
[[ $got != *"Select the target disk"* && $got != *ABORT* &&
   $(result "$got") == "RESULT hd=/dev/sdb|fdrive=SERB|id=" ]] &&
    ok "multi with a Host Primary Disk: no menu, hd resolves from fdrive" ||
    bad "multi with a Host Primary Disk: no menu, hd resolves from fdrive" "got: $got"
got=$(FAKE_DISKS="sdc" ghd down n multi </dev/null)
[[ $got != *"Select the target disk"* && $got != *"Type yes"* && $got != *ABORT* &&
   $(result "$got") == "RESULT hd=/dev/sdc|fdrive=|id=" ]] &&
    ok "multi, one USB disk and no internal disk: no menu, no typed yes" ||
    bad "multi, one USB disk and no internal disk: no menu, no typed yes" "got: $got"
got=$(ghd up n multi </dev/null)
[[ $got != *"Select the target disk"* && $(result "$got") == "RESULT hd=/dev/sda|fdrive=|id=" ]] &&
    ok "multi, type=up: no menu, the automatic choice" ||
    bad "multi, type=up: no menu, the automatic choice" "got: $got"
got=$(ghd down mpa multi </dev/null)
[[ $got != *"Select the target disk"* && $got != *ABORT* ]] &&
    ok "multi, imgType=mpa: no menu" ||
    bad "multi, imgType=mpa: no menu" "got: $got"
for v in 0 yes MULTI 2; do
    got=$(ghd down n "$v" </dev/null)
    [[ $got != *"Select the target disk"* && $(result "$got") == "RESULT hd=/dev/sda|fdrive=|id=" ]] &&
        ok "diskselect='$v': no menu, the automatic choice" ||
        bad "diskselect='$v': no menu, the automatic choice" "got: $got"
done
# diskselect=1 still overrides a Host Primary Disk, as before fos#270.
got=$(ghd down n 1 SERB <<<"1")
[[ $got == *"Select the target disk"* && $(result "$got") == "RESULT hd=/dev/sda|fdrive=0xaaa|id=0xaaa" ]] &&
    ok "diskselect=1 with a Host Primary Disk: the menu still appears and wins" ||
    bad "diskselect=1 with a Host Primary Disk: the menu still appears and wins" "got: $got"

# fog.debug runs getHardDisk() for its variable dump, as its own process, before
# the tech runs `fog`. It must not show the menu, because fog.download asks
# again. The suppression is a temporary assignment, so it must not leak: the
# variable stays set and exported for the `fog` child that follows. fog.debug
# cannot run in the sandbox (it needs the task boot), so the source line is
# pinned and the scoping is run against the real getHardDisk().
dbg="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.debug"
grep -q "^diskselect='' getHardDisk$" "$dbg" &&
    ok "fog.debug suppresses the menu for its getHardDisk call" ||
    bad "fog.debug suppresses the menu for its getHardDisk call"
got=$(
    export diskselect=1
    fdrive=""; imgType=n; type=down; img=""; largesize=""; smallsize=""
    diskselectid=""; diskselectdev=""
    diskselect='' getHardDisk 2>&1 </dev/null
    echo "RESULT hd=$hd|diskselect=$diskselect|child=$(bash -c 'echo $diskselect')"
)
[[ $got != *"Select the target disk"* && $got == *"RESULT hd=/dev/sda|diskselect=1|child=1" ]] &&
    ok "the fog.debug form shows no menu and leaves diskselect set and exported" ||
    bad "the fog.debug form shows no menu and leaves diskselect set and exported" "got: $got"

echo
[[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"
exit $fail
