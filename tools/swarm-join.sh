#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# swarm-join.sh: makes this machine (FreeBSD or Linux) a worker of xspe's test swarm with one command. As root:
#
#   sh swarm-join.sh --name NAME --owner OWNER [options]   set it up, and send its public key to the board
#   sh swarm-join.sh --start                               start the worker; nothing starts by itself, also not at boot
#   sh swarm-join.sh --stop [--now]                        stop it after its task, or at once
#   sh swarm-join.sh --remove                              undo everything
#
# and as yourself, to ask the swarm for work (that needs no worker):
#
#   sh swarm-join.sh --ask --name OWNER                    make a key to ask with, and print its public line. At a
#                                                          terminal it asks for a passphrase, which may be empty;
#                                                          with --no-passphrase, or without a terminal, it has none
#
#   --dry-run                only say what would be done (also with --remove)
#   --dir DIR                where everything goes (/var/db/xspe-swarm, on Linux /var/lib/xspe-swarm)
#   --disk-gb N              the most that it takes there (60). Another number later keeps the key, and builds the rest anew
#   --ram-reserve-gb N       memory that it leaves free (8; less by itself on a small machine with swap)
#   --allow-gpu CARD|none    the one card that it may use, VENDOR:DEVICE, or VENDOR alone when one card has it (none)
#   --asker FILE.pub         your own asking key, so that this machine does your tasks too
#   --asker NAME=FILE.pub    the same for somebody else's; NAME=none takes it out again
#   --board URL              another board; then also
#   --board-owner FILE.pub   the key of its owner, whose list of revoked keys this machine follows
#
# What it makes, and nothing else:
#   the user xspejoin        no password, no login, no group but its own
#   DIR/tools, DIR/etc       root's, read-only for the worker: these scripts, its settings, and whose tasks it takes
#   DIR/home                 the worker's: its key, its clone of xspe, builds, caches, log. It is a filesystem of --disk-gb in
#                            the file DIR/home.img, so that no task fills the machine's disk; or your own, when you mounted
#                            one there before (a partition, or a dataset with a quota)
#   DIR/wall, a jail         FreeBSD, from --start on: the jail without network where the tasks run, its mounts and its
#                            devfs ruleset (names that were free, noted in DIR/etc/made). The kernel must count memory:
#                            kern.racct.enable=1 in /boot/loader.conf. On Linux bubblewrap makes the same for each task,
#                            without root
#   the cgroup xspe-swarm    Linux, from --start on: the kernel stops a task there that takes more memory than it may
#   the card's render node   with --allow-gpu: xspejoin's until the next reboot (--start gives it again)
#
# The worker opens no port: it asks the board by https, runs only tasks signed by a key in DIR/etc/allowed_signers, and
# only commits of xspe's own branches. What a commit says to run, runs behind that wall: without network, without the
# worker's key, settings and home, and without what another branch's tasks left. Run the same command again after a `git pull` to renew the scripts: the key stays,
# and an option that is left out keeps its value.
set -eu
umask 022
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
export PATH

WHO=xspejoin
FILES='lock.py lock_join.py swarm_proto.py swarm_wall.py swarm_deps.py shared-test.py swarm-join.sh swarm-askers swarm-owner'
SRC=$(cd "$(dirname "$0")" && pwd -P)
OS=$(uname -s)

say() { printf '%s\n' "$*"; }
die() { printf 'swarm-join: %s\n' "$*" >&2; exit 1; }

# One line of sh as the worker, with nothing of root's environment; $2: the cgroup that it goes into before. Python,
# because su differs on the two systems.
as_worker() {
    python3 -I -c '
import os, pwd, sys
p = pwd.getpwnam(sys.argv[1])
if sys.argv[3]: open(sys.argv[3] + "/cgroup.procs", "w").write("0")
os.initgroups(p.pw_name, p.pw_gid); os.setgid(p.pw_gid); os.setuid(p.pw_uid)
os.chdir("/")
os.execve("/bin/sh", ["sh", "-c", sys.argv[2]],
          {"HOME": p.pw_dir, "TMPDIR": p.pw_dir + "/tmp", "LANG": "C.UTF-8", "PATH": os.environ["PATH"]})
' "$WHO" "$1" "${2:-}"
}

# A value of config.json, empty when it has none
conf() {
    [ -f "$DIR/etc/config.json" ] || return 0
    python3 -I -c '
import json, sys
v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
print(",".join(v) if isinstance(v, list) else "%g" % v if isinstance(v, float) else v)' "$DIR/etc/config.json" "$1"
}

# The display cards, one a line: VENDOR:DEVICE, place on the bus, render node (- without one). It reads what the system
# says about the bus, and opens no card.
cards() {
    if [ "$OS" = FreeBSD ]; then
        # hw.dri.N is the Nth card with a driver, and N + 128 its render node, as libdrm has it. That is only sure while
        # every such card has a render node.
        dri=$(sysctl hw.dri 2>/dev/null | sed -n 's/^hw\.dri\.\([0-9]*\)\.busid: *pci:/\1 /p')
        nodes=$(ls /dev/dri 2>/dev/null | grep -c '^renderD' || :)
        pciconf -l | sed -n 's/^[^@]*@pci\([0-9]*\):\([0-9]*\):\([0-9]*\):\([0-9]*\):.*class=0x03.*vendor=0x\(....\) device=0x\(....\).*/\1 \2 \3 \4 \5:\6/p' |
        while read -r dom bus dev fun id; do
            at=$(printf '%04x:%02x:%02x.%d' "$dom" "$bus" "$dev" "$fun")
            n=$(say "$dri" | awk -v at="$at" '$2 == at {print $1}')
            if [ -n "$n" ] && [ "$(say "$dri" | wc -l)" -eq "$nodes" ]; then n=/dev/dri/renderD$((128 + n)); else n=-; fi
            say "$id $at $n"
        done
    else
        for d in /sys/bus/pci/devices/*; do
            case $(cat "$d/class" 2>/dev/null) in 0x03*) ;; *) continue ;; esac
            n=$(ls "$d/drm" 2>/dev/null | grep '^renderD' || :)
            say "$(sed 's/^0x//' "$d/vendor"):$(sed 's/^0x//' "$d/device") ${d##*/} ${n:+/dev/dri/}${n:--}"
        done
    fi
}

# The line of the one card that $1 names
card() {
    found=$(cards | grep "^$1[: ]" || :)
    [ -n "$found" ] || die "--allow-gpu $1: no such card. This machine has: $(cards | tr '\n' ';')"
    [ "$(say "$found" | wc -l)" -eq 1 ] || die "--allow-gpu $1 is more than one card: $(say "$found" | tr '\n' ';')"
    say "$found"
}

# Lets the worker open the render node of its card, and no other card's: as the node's owner, because the group video
# has every card.
give_card() {
    gpu=$(conf allow_gpu)
    [ -n "$gpu" ] || return 0
    line=$(card "$gpu")
    node=${line##* }
    [ -e "$node" ] || die "the card $gpu has no render node: load its driver, or set up again with --allow-gpu none"
    chown "$WHO" "$node"
}

take_card_back() {
    find /dev/dri/ /dev/drm/ -user "$WHO" -exec chown 0 {} + 2>/dev/null || :
}

# The worker's process, when it runs
running() {
    as_worker "p=\$(cat $STATE/worker.pid 2>/dev/null) && kill -0 \"\$p\" 2>/dev/null && echo \"\$p\"" || :
}

# A number for the user that nobody has: a jail's or a container's user of the same number is the same user to the system,
# so the worker could read his files and stop his programs. Hence also far from where those take theirs.
free_id() {
    ps -axo uid,gid | python3 -I -c '
import grp, pwd, sys
used = set(sys.stdin.read().split()) | {str(p.pw_uid) for p in pwd.getpwall()} | {str(g.gr_gid) for g in grp.getgrall()}
print(next(n for n in range(53780, 60000) if str(n) not in used))'
}

# Its group, left when a set-up broke before it had made the user
drop_group() {
    getent group "$WHO" >/dev/null || return 0
    if [ "$OS" = FreeBSD ]; then pw groupdel "$WHO"; else groupdel "$WHO"; fi
}

# The worker's processes on this system itself, never one of that number in a jail or a container
processes() {
    if [ "$OS" = FreeBSD ]; then pgrep -j none -u "$WHO"; else pgrep --ns $$ --nslist pid -u "$WHO"; fi
}

check_tools() {
    lack='' pkgs=''
    need="python3 git cmake ninja ssh-keygen cc"
    [ "$OS" = FreeBSD ] || need="$need bwrap mkfs.ext4"
    [ "$GPU" = none ] || need="$need vulkaninfo"
    for p in 'FreeBSD pkg install' 'apt-get apt-get install' 'dnf dnf install' 'pacman pacman -S' 'emerge emerge' ''; do
        sys=${p%% *}
        if [ "$sys" = "$OS" ] || command -v "$sys" >/dev/null; then break; fi
    done
    for t in $need; do
        command -v "$t" >/dev/null && continue
        case $sys:$t in
            apt-get:ninja|dnf:ninja) k=ninja-build ;;
            apt-get:ssh-keygen) k=openssh-client ;;
            dnf:ssh-keygen) k=openssh-clients ;;
            FreeBSD:ssh-keygen) k=openssh-portable ;;
            *:ssh-keygen) k=openssh ;;
            FreeBSD:cc) k=llvm ;;
            *:cc) k=clang ;;
            *:bwrap) k=bubblewrap ;;
            emerge:mkfs.ext4) k=sys-fs/e2fsprogs ;;
            *:mkfs.ext4) k=e2fsprogs ;;
            *:vulkaninfo) k=vulkan-tools ;;
            *) k=$t ;;
        esac
        lack="$lack $t" pkgs="$pkgs $k"
    done
    [ -z "$lack" ] || die "missing:$lack${sys:+
  install with: ${p#* }$pkgs}"
    python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 9))' || die "python3 is older than 3.9"
}

# DIR as it is on the disk, and every folder above it root's own: whoever can write there owns what root starts from it
check_dir() {
    case $DIR in /?*) ;; *) die "--dir $DIR: not a full path" ;; esac
    case $DIR in *[!A-Za-z0-9._/-]*|*/|*/.|*/..) die "--dir $DIR: only letters, digits, . _ - and /, and a name at the end" ;; esac
    up=$(cd "$(dirname "$DIR")" 2>/dev/null && pwd -P) || die "--dir $DIR: $(dirname "$DIR") is not there"
    DIR=${up%/}/${DIR##*/}
    [ ! -L "$DIR" ] || die "--dir $DIR is a link"
    if [ -d "$DIR" ]; then up=$DIR; fi
    while :; do
        [ -z "$(find "$up" -prune \( ! -user 0 -o ! -perm -001 -o \( -perm -020 -o -perm -002 \) ! -perm -1000 \))" ] ||
            die "--dir $DIR: $up must be root's, writable by root alone, and open to others (chown 0, chmod 755)"
        [ "$up" != / ] || break
        up=$(dirname "$up")
    done
}

ours() { [ -f "$DIR/etc/made" ]; }
made() { ours && grep -qx "$1" "$DIR/etc/made"; }

# What needs root of the wall, and of what a task may take: the jail of a FreeBSD machine, the cgroup of a Linux one, and the
# filesystem of DIR/home. swarm_wall.py makes them and takes them away.
wall() { python3 -I -B "$DIR/tools/swarm_wall.py" "$@"; }
jail_down() {
    ! grep -q '^jail ' "$DIR/etc/made" || wall down "$DIR"
    ! grep -q '^cgroup ' "$DIR/etc/made" || wall cage-down "$DIR"
}
# DIR/home is a filesystem that somebody mounted there himself
his_disk() { ! grep -qs '^image ' "$DIR/etc/made" && python3 -I -c 'import os, sys; sys.exit(not os.path.ismount(sys.argv[1]))' "$DIR/home"; }

# `KIND KEY` of a public key's file
public_key() {
    kind='' key=''
    [ -r "$2" ] || die "$1 $2: cannot read it"
    read -r kind key _ < "$2" || :
    [ "$kind" = ssh-ed25519 ] && [ -n "$key" ] || die "$1 $2: not an ssh-ed25519 public key"
    say "$kind $key"
}

check_word() {
    case $2 in ''|any|[!a-z0-9]*|*[!a-z0-9_-]*) die "$1 '$2': small letters, digits, - and _" ;; esac
    [ ${#2} -le 32 ] || die "$1 '$2': at most 32 letters"
}

check_number() {
    case $2 in ''|.*|*.|*[!0-9.]*|*.*.*) die "$1 '$2': not a number of GB" ;; esac
}

set_up() {
    check_word --name "$NAME"
    check_word --owner "$OWNER"
    old=$(conf worker_id)
    [ -z "$old" ] || [ "$old" = "$NAME" ] || die "this machine is already $old in $DIR: --remove it first for another name"
    : "${DISK:=$(conf disk_cap_gb)}" "${RAM:=$(conf ram_reserve_gb)}" "${GPU:=$(conf allow_gpu)}" "${BOARD:=$(conf board_url)}"
    : "${DISK:=60}" "${GPU:=none}" "${BOARD:=https://swarm.scarletnx.dev}"
    check_number --disk-gb "$DISK"
    [ -z "$RAM" ] || check_number --ram-reserve-gb "$RAM"
    check_tools
    ours || [ -z "$(ls -A "$DIR" 2>/dev/null | { if his_disk; then grep -vx home; else cat; fi; })" ] ||
        die "$DIR has files that are not this script's: choose another --dir"
    made user || ! { id "$WHO" || getent group "$WHO"; } >/dev/null 2>&1 ||
        die "a user or group $WHO is here already, and not from this script (or from another --dir)"
    for f in $FILES; do [ -f "$SRC/$f" ] || die "$SRC/$f is missing: run this from a whole clone of agent-tools"; done

    line=''
    if [ "$GPU" != none ]; then line=$(card "$GPU"); GPU=${line%% *}; fi
    askers=$(grep -v '^#' "$SRC/swarm-askers")
    only='namespaces="xspe-swarm-job"'
    # An earlier version wrote its one line without the namespace
    own=$([ ! -f "$DIR/etc/asker" ] || sed "s/^\([^ ]*\) ssh-ed25519 /\1 $only ssh-ed25519 /" "$DIR/etc/asker")
    while IFS= read -r a; do
        [ -n "$a" ] || continue
        case $a in *=*) who=${a%%=*} ;; *) who=$OWNER ;; esac
        check_word --asker "$who"
        ! say "$askers" | grep -q "^$who " || die "--asker $a: $who asks already, by swarm-askers"
        own=$(say "$own" | grep -v "^$who " || :)
        [ "${a#*=}" = none ] || { line2=$(public_key --asker "${a#*=}"); own="$own
$who $only $line2"; }
    done <<EOF
$ASKER
EOF
    own=$(say "$own" | sed '/^$/d')
    if [ -n "$KING" ]; then k=$(public_key --board-owner "$KING"); k="owner namespaces=\"xspe-swarm-revoked\" $k"
    elif [ -f "$DIR/etc/board-owner" ] && [ "$BOARD" = "$(conf board_url)" ]; then k=$(cat "$DIR/etc/board-owner")
    elif [ "$BOARD" = https://swarm.scarletnx.dev ]; then k=''
    else die "--board $BOARD needs --board-owner FILE.pub: the key of its owner, whose list of revoked keys counts here"
    fi
    near=$DIR; [ -d "$near" ] || near=$(dirname "$DIR")

    say "swarm-join: this machine becomes \"$NAME\", $OWNER's, on $BOARD:"
    say "  user    $WHO, without password or login ($(if id "$WHO" >/dev/null 2>&1; then say "here already"; else say new; fi))"
    say "  files   $DIR/tools and $DIR/etc, root's own and read-only for $WHO"
    say "  wall    each task runs without network and sees only its checkout, one folder to write in, and the system's programs$(
        [ "$OS" != FreeBSD ] || say ": in a jail that --start makes")"
    if his_disk; then say "  disk    $DIR/home, which is a filesystem of its own already"
    else say "  disk    at most $DISK GB, in the file $DIR/home.img, mounted on $DIR/home ($(df -Pk "$near" | awk 'NR == 2 {printf "%.1f", $4 / 1048576}') GB free now)"
    fi
    say "  memory  it leaves ${RAM:-8} GB free$([ -n "$RAM" ] || say ", or less on a small machine with swap"); the kernel stops a task that wants more"
    say "  tasks   signed by $(say "$askers
$own" | awk 'NF {printf "%s%s", s, $1; s = ", "}'), and only commits of xspe's own branches"
    say "  cards   ${line:-none}$([ -z "$line" ] || say ", and no other") (here: $(cards | tr '\n' ';' | sed 's/;$//; s/;/; /g'))"
    say "  board   gets this machine's public key, system, CPU, memory, disk and the cards' numbers"
    say "  start   nothing starts now, or at boot"
    [ -z "$DRY" ] || exit 0

    # Folders and user. etc/made says what --remove may take away, so each line is there before the thing itself.
    if ! ours; then
        new=''; [ -d "$DIR" ] || new=dir
        install -d -o 0 -g 0 -m 755 "$DIR" "$DIR/etc"
        say "$new" > "$DIR/etc/made"
    fi
    made user || say user >> "$DIR/etc/made"
    if ! id "$WHO" >/dev/null 2>&1; then
        nologin=$(command -v nologin || say /bin/false)
        drop_group
        id=$(free_id)
        if [ "$OS" = FreeBSD ]; then
            pw groupadd "$WHO" -g "$id"
            pw useradd "$WHO" -u "$id" -g "$WHO" -c 'xspe swarm worker' -d "$DIR/home" -s "$nologin" -w no
        else
            groupadd -g "$id" "$WHO"
            useradd --system -K SYS_UID_MAX=60000 -u "$id" -g "$WHO" --no-create-home --home-dir "$DIR/home" --shell "$nologin" \
                --comment 'xspe swarm worker' "$WHO"
        fi
    fi
    install -d -o 0 -g 0 -m 755 "$DIR/tools"

    # Scripts, where they write, and settings
    [ "$SRC" = "$DIR/tools" ] || for f in $FILES; do install -o 0 -g 0 -m 444 "$SRC/$f" "$DIR/tools/$f"; done
    wall disk "$DIR" "$WHO" "$DISK" $([ -z "$(running)" ] || say --busy)
    say "$own" > "$DIR/etc/asker"
    say "$askers
$own" > "$DIR/etc/allowed_signers"
    if [ -n "$k" ]; then say "$k" | tee "$DIR/etc/board-owner" > "$DIR/etc/owner_signers"
    else rm -f "$DIR/etc/board-owner"; grep -v '^#' "$SRC/swarm-owner" > "$DIR/etc/owner_signers"; fi
    python3 -I - "$DIR" "$NAME" "$OWNER" "$BOARD" "$DISK" "$RAM" "$GPU" <<'PY'
import json, os, sys
d, name, owner, board, disk, ram, gpu = sys.argv[1:]
path = d + '/etc/config.json'
cfg = json.load(open(path)) if os.path.exists(path) else {}
cfg.update(worker_id=name, owner=owner, board_url=board, work_dir=d + '/home/work', state_dir=d + '/home/state',
           allowed_signers=d + '/etc/allowed_signers', owner_signers=d + '/etc/owner_signers', disk_cap_gb=float(disk), allow_gpu=[] if gpu == 'none' else [gpu])
if ram:
    cfg.update(ram_reserve_gb=float(ram), ram_abort_gb=float(ram) / 2)
with open(path + '.new', 'w') as f:
    json.dump(cfg, f, indent=2)
    f.write('\n')
os.rename(path + '.new', path)
PY

    # Its key, made once, and its place on the board
    take_card_back
    give_card
    as_worker 'mkdir -p ~/tmp'
    [ -f "$STATE/worker_ed25519" ] ||
        as_worker "$JOIN --setup --worker-id $NAME --state-dir $STATE --work-dir $DIR/home/work" > /dev/null
    fp=$(as_worker "ssh-keygen -lf $STATE/worker_ed25519.pub" | awk '{print $2}')
    answer=$(as_worker "$JOIN --probe --register --no-bench --board $BOARD --key $STATE/worker_ed25519 --worker-id $NAME \
        --work-dir $DIR/home/work --disk-cap-gb $DISK $([ "$GPU" = none ] || say "--allow-gpu $GPU")" 2>&1) ||
        die "set up, but $BOARD did not take the key $fp. Run the same command again later. It said:
$answer"

    say ""
    case $answer in
        *'"approved"'*) say "Key, already approved:  $fp" ;;
        *) say "Key to send us:  $fp" ;;
    esac
    say "Start:  sh $DIR/tools/swarm-join.sh --start"
    say "Stop:   sh $DIR/tools/swarm-join.sh --stop"
    [ -z "$(running)" ] || say "The worker that runs now keeps the old files until --stop and --start."
}

start() {
    ours || die "not set up in $DIR"
    pid=$(running)
    [ -z "$pid" ] || die "it runs already (process $pid)"
    wall disk "$DIR" "$WHO" "$(conf disk_cap_gb)"
    give_card
    # A stop that was asked for while nothing ran would end this one at once. What killed tests left in tmp goes too.
    as_worker "cd $DIR/home && rm -rf tmp && rm -f $STATE/stop && mkdir tmp && { [ ! -f worker.log ] || mv worker.log worker.log.old; }"
    if [ "$OS" = FreeBSD ]; then
        set --
        [ -z "$gpu" ] || set -- --card "$node"
        for p in $(conf wall_ro | tr , ' '); do set -- "$@" --ro "$p"; done
        wall up "$DIR" "$WHO" "$DIR/home/work" "$@"
        pid=$(wall launch "$DIR" "$WHO" "$DIR/home/worker.log" -- $JOIN --config "$DIR/etc/config.json")
    else
        wall cage "$DIR" "$WHO"
        pid=$(as_worker "cd $DIR/home && { setsid nohup $JOIN --config $DIR/etc/config.json </dev/null >worker.log 2>&1 & echo \$!; }" "$(sed -n 's/^cgroup //p' "$DIR/etc/made")/worker")
    fi
    n=0
    while [ $n -lt 30 ] && [ "$(running)" != "$pid" ] && kill -0 "$pid" 2>/dev/null; do n=$((n + 1)); sleep 1; done
    [ "$(running)" = "$pid" ] || die "it did not start:
$(as_worker "tail -5 $DIR/home/worker.log")"
    say "The worker runs (process $pid). Its log: $DIR/home/worker.log"
    say "$(as_worker "cd / && python3 -I -B $DIR/tools/swarm_wall.py copies $DIR/home")"
    say "What it cannot hide: a task's commit sees this machine's processor and memory, and the servers that xspe's main
downloads from see its address, so who pushes a commit and has files there can learn it."
}

stop() {
    ours || die "not set up in $DIR"
    if [ -n "$(running)" ]; then
        as_worker "$JOIN --stop $NOW --state-dir $STATE"
        n=0
        while [ -n "$NOW" ] && [ $n -lt 15 ] && [ -n "$(running)" ]; do n=$((n + 1)); sleep 1; done
    else
        say "No worker runs."
    fi
    [ -n "$(running)" ] || jail_down
}

remove() {
    ours || die "nothing of this script in $DIR (set up with another --dir?)"
    say "swarm-join: this stops the worker, and takes away"
    made user && say "  the user $WHO and its group"
    say "  $DIR/tools, $DIR/etc and $DIR/home$(made dir && say ", and $DIR itself")"
    sed -n "s|^jail \(.*\)|  the jail \1, and its mounts in $DIR/wall|p; s|^devfs |  the devfs ruleset |p; s|^cgroup |  the cgroup |p
            s|^image \(.*\)|  \1, the filesystem of $DIR/home|p" "$DIR/etc/made"
    say "Tell us to revoke its key: $(ssh-keygen -lf "$STATE/worker_ed25519.pub" 2>/dev/null | awk '{print $2}')"
    [ -z "$DRY" ] || exit 0
    if made user && id "$WHO" >/dev/null 2>&1; then
        for sig in TERM KILL; do
            n=0
            for p in $(processes); do kill -$sig "$p" 2>/dev/null || :; done
            while [ $n -lt 15 ] && [ -n "$(processes)" ]; do n=$((n + 1)); sleep 1; done
        done
        [ -z "$(processes)" ] || die "these processes of $WHO do not end, so nothing was taken away: $(processes | tr '\n' ' ')"
    fi
    jail_down
    if made user && id "$WHO" >/dev/null 2>&1; then
        take_card_back
        # -f: userdel also counts a container's processes of the same number
        if [ "$OS" = FreeBSD ]; then pw userdel "$WHO"; else userdel -f "$WHO"; fi
    fi
    ! made user || drop_group
    whole=''; made dir && whole=1
    if his_disk; then find "${DIR:?}/home" -xdev -mindepth 1 -delete; whole=''; else ! grep -q '^image ' "$DIR/etc/made" || wall disk-down "$DIR"; rm -rf "${DIR:?}/home"; fi
    rm -rf "${DIR:?}/tools"
    rm -rf "${DIR:?}/etc"
    [ -z "$whole" ] || rmdir "$DIR" || die "$DIR has files that are not this script's: left as they are"
    say "Done."
}

ask() {
    check_word --name "$NAME"
    command -v ssh-keygen >/dev/null || die "missing: ssh-keygen"
    d=${XDG_CONFIG_HOME:-$HOME/.config}/xspe-swarm
    key=$d/${NAME}_ed25519
    if [ ! -f "$key" ]; then
        if [ -n "$DRY" ]; then say "swarm-join: makes the key $key"; exit 0; fi
        mkdir -p "$d"
        chmod 700 "$d"
        if [ -t 0 ] && [ -z "$BARE" ]; then
            say "swarm-join: a passphrase keeps the key yours where others can read your files. Empty: none." >&2
            ssh-keygen -q -t ed25519 -C "xspe-swarm-$NAME" -f "$key"
        else
            ssh-keygen -q -t ed25519 -N '' -C "xspe-swarm-$NAME" -f "$key"
        fi
    fi
    if ssh-keygen -y -P '' -f "$key" >/dev/null 2>&1; then
        say "swarm-join: the key has no passphrase: who can read that file asks in your name. To give it one: ssh-keygen -p -f $key" >&2
    fi
    say "swarm-join: your key is $key, and stays there. Send us this line:" >&2
    cat "$key.pub"
}

main() {
    do=set_up DRY='' NAME='' OWNER='' DIR='' DISK='' RAM='' GPU='' ASKER='' BOARD='' KING='' NOW='' BARE=''
    [ $# -gt 0 ] || set -- --help
    while [ $# -gt 0 ]; do
        case $1 in
            --dry-run) DRY=1 ;;
            --now) NOW=--now ;;
            --no-passphrase) BARE=1 ;;
            --start|--stop|--remove|--ask) do=${1#--} ;;
            -h|--help) sed -n '3,/^set -eu/{/^set -eu/d;s/^# \{0,1\}//p;}' "$0"; exit 0 ;;
            --name|--owner|--dir|--disk-gb|--ram-reserve-gb|--allow-gpu|--asker|--board|--board-owner)
                [ $# -gt 1 ] && [ -n "$2" ] || die "$1 needs a value"
                case $1 in
                    --name) NAME=$2 ;;
                    --owner) OWNER=$2 ;;
                    --dir) DIR=$2 ;;
                    --disk-gb) DISK=$2 ;;
                    --ram-reserve-gb) RAM=$2 ;;
                    --allow-gpu) GPU=$(say "$2" | tr A-F a-f) ;;
                    --asker) ASKER="$ASKER
$2" ;;
                    --board-owner) KING=$2 ;;
                    --board) BOARD=$2 ;;
                esac
                shift ;;
            *) die "what is $1? See --help" ;;
        esac
        shift
    done
    if [ "$do" = ask ]; then ask; return; fi

    case $OS in FreeBSD|Linux) ;; *) die "FreeBSD and Linux only, this is $OS" ;; esac
    [ "$(id -u)" = 0 ] || [ -n "$DRY" ] || die "needs root (--dry-run does not)"
    if [ -z "$DIR" ]; then
        if [ -f "$SRC/../etc/made" ]; then DIR=$(dirname "$SRC")   # the copy of a machine that is set up
        elif [ "$OS" = FreeBSD ]; then DIR=/var/db/xspe-swarm
        else DIR=/var/lib/xspe-swarm
        fi
    fi
    check_dir
    STATE=$DIR/home/state
    JOIN="python3 $DIR/tools/lock.py join"
    "$do"
}
main "$@"; exit
