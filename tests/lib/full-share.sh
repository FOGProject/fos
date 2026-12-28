# What a full share, or a full /tmp, does to a partition table: writeSfdiskTable()
# writes it with printf, and the file is cut. Used by partition-table-read.sh and
# restore-moved-table.sh. Sourced after funcs.sh, never run.
#
# Settings:
#   FAKE_SHARE_FULL  the end of the path of the file that is cut. Empty: none
#   FAKE_SHARE_CUT   the arguments of head for what is left. The default leaves
#                    out the last line
printf() {
    local pid=$BASHPID
    if [[ -n $FAKE_SHARE_FULL && $(readlink /proc/$pid/fd/1) == */$FAKE_SHARE_FULL ]]; then
        builtin printf "$@" | head ${FAKE_SHARE_CUT:--n -1}
    else
        builtin printf "$@"
    fi
}
