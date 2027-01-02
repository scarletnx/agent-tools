#!/bin/bash
# Gate test of tools/swarm-join.sh, offline. Linux only. The script runs whole and as root, in a user namespace with a
# root folder of its own (in memory: /etc, /var, /dev, the cards of /sys; the machine's /usr and so on are only looked
# at), so its users, owners and folders are real ones and none is the machine's. The board is swarm_board.py on
# 127.0.0.1. It needs bubblewrap. A user namespace mounts no image and makes no cgroup: fake/limits.py below stands in for
# the kernel there, and test-swarm-limits.sh tests those for real. Not tested here: FreeBSD's branches (pw, pciconf, hw.dri,
# the jail).
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; sed 's/^/     | /' <<<"${out:-}" | head -40; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

if [ -z "${SWARM_JOIN_ROOM:-}" ]; then
    T=$(mktemp -d)
    trap 'rm -rf "${T:?}"' EXIT
    join() { out=$(env HOME="$T" XDG_CONFIG_HOME= sh "$TOOLS/swarm-join.sh" "$@" 2>&1 </dev/null); rc=$?; }
    join --ask --name liz --dry-run
    check "--ask --dry-run makes nothing" '[ $rc = 0 ] && [ ! -e "$T/.config" ]'
    join --ask --name liz
    line=$(cat "$T/.config/xspe-swarm/liz_ed25519.pub"); mode=$(stat -c %a "$T/.config/xspe-swarm/liz_ed25519")
    check "--ask makes a key and prints its public line" '[ $rc = 0 ] && has "$line" "$out" && [ "$mode" = 600 ]'
    check "... without a passphrase, as there is no terminal to ask for one, and says so" 'has "has no passphrase" "$out" && ssh-keygen -y -P "" -f "$T/.config/xspe-swarm/liz_ed25519" >/dev/null'
    # at_tty PASSPHRASE COMMAND...: the command at a terminal of its own, where somebody types the passphrase when asked
    at_tty() { out=$(env HOME="$T" XDG_CONFIG_HOME= python3 -B - "$@" <<'PY'
import os, pty, select, signal, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[2], sys.argv[2:])
got, asked = b'', 0
while True:
    if not select.select([fd], [], [], 30)[0]:
        os.kill(pid, signal.SIGKILL)
        break
    try:
        b = os.read(fd, 4096)
    except OSError:
        break
    if not b:
        break
    got += b
    # OpenSSH before 10: "Enter passphrase (empty for no passphrase)", without the key's name
    while got.lower().count(b'enter passphrase') + got.lower().count(b'enter same passphrase') > asked:
        asked += 1
        os.write(fd, sys.argv[1].encode() + b'\n')
print(got.decode(), 'asked %d times' % asked)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
    ); rc=$?; }
    key=$T/.config/xspe-swarm/pass_ed25519
    at_tty 'a secret' sh "$TOOLS/swarm-join.sh" --ask --name pass
    check "--ask at a terminal: the key has the passphrase that was typed" '[ $rc = 0 ] && has "asked 2 times" "$out" && ! has "has no passphrase" "$out" && ! ssh-keygen -y -P "" -f "$key" >/dev/null 2>&1 && ssh-keygen -y -P "a secret" -f "$key" >/dev/null'
    at_tty '' sh "$TOOLS/swarm-join.sh" --ask --name empty
    check "... and none when nothing was typed" '[ $rc = 0 ] && has "asked 2 times" "$out" && has "has no passphrase" "$out"'
    at_tty x sh "$TOOLS/swarm-join.sh" --ask --name bare --no-passphrase
    check "... and is not asked for with --no-passphrase" '[ $rc = 0 ] && has "asked 0 times" "$out" && has "has no passphrase" "$out"'
    sign='import sys; sys.path.insert(0, sys.argv[1]); import swarm_proto as sp; print(sp.sign_bytes(b"x", "xspe-swarm-job", sys.argv[2]).split()[0])'
    at_tty 'a secret' python3 -B -c "$sign" "$TOOLS" "$key"
    check "such a key signs a task, after the passphrase" '[ $rc = 0 ] && has "asked 1 times" "$out" && has "-----BEGIN" "$out"'
    out=$(setsid -w env -u DISPLAY -u WAYLAND_DISPLAY -u SSH_AUTH_SOCK timeout 20 python3 -B -c "$sign" "$TOOLS" "$key" 2>&1 </dev/null); rc=$?
    check "... and without a terminal it is refused at once, with the reason" '[ $rc = 1 ] && has "sign_failed" "$out" && has "passphrase" "$out"'
    out=$(setsid -w ssh-agent sh -c 'printf "echo a secret" > "$1/askpass"; chmod +x "$1/askpass"; sed -i "1i#!/bin/sh" "$1/askpass"; SSH_ASKPASS=$1/askpass SSH_ASKPASS_REQUIRE=force ssh-add -q "$2" && exec python3 -B -c "$3" "$4" "$2"' sh "$T" "$key" "$sign" "$TOOLS" 2>&1 </dev/null); rc=$?
    check "... but signs by an agent that has the key" '[ $rc = 0 ] && has "-----BEGIN" "$out"'
    join --ask --name liz
    check "--ask again: the same key" '[ $rc = 0 ] && has "$line" "$out"'
    join --ask --name 'Liz box'
    check "--ask refuses a name that the board would not take" '[ $rc = 1 ] && has "small letters" "$out"'
    join --help
    check "--help is the head of the file, whole" '[ $rc = 0 ] && has "--allow-gpu" "$out" && has "keeps its value" "$out" && ! has "set -eu" "$out"'
    if [ "$(id -u)" != 0 ]; then
        join --name lizbox --owner liz
        check "needs root" '[ $rc = 1 ] && has "needs root" "$out"'
    fi

    # A user namespace where the machine allows one; root, or the runner's sudo, where it does not
    for ns in "unshare --user --map-auto --map-root-user" "unshare" "${CI:+sudo -n unshare}"; do
        [ -n "$ns" ] && $ns --mount --pid --fork --kill-child mount -t tmpfs none /tmp 2>/dev/null || continue
        $ns --mount --pid --fork --kill-child env SWARM_JOIN_ROOM="$T" CI="${CI:-}" bash "$TOOLS/test-swarm-join.sh" || fail=1
        exit $fail
    done
    echo "FAIL no namespace to be root in: neither a user namespace with /etc/subuid, nor root"
    exit 1
fi

# ------------------------------------------------- root, in a namespace: build the room
if [ "$SWARM_JOIN_ROOM" != / ]; then
    R=$SWARM_JOIN_ROOM/room
    mkdir "$R" && mount -t tmpfs -o mode=755,size=20g none "$R" && cd "$R" || exit 1
    mkdir -p etc/default proc dev/dri tmp run root repo fake/images sys/fs/cgroup var/lib var/tmp var/log var/mail var/spool srv sys/bus/pci/devices sys/devices
    chmod 1777 tmp var/tmp
    for d in usr opt bin sbin lib lib32 lib64 nix; do
        if [ -L "/$d" ]; then cp -P "/$d" .; elif [ -d "/$d" ]; then mkdir "$d" && mount --rbind "/$d" "$d"; fi
    done
    cp "$TOOLS"/*.py "$TOOLS"/*.sh "$TOOLS"/swarm-askers "$TOOLS"/swarm-owner repo/
    echo 'cpuset cpu io memory pids' > sys/fs/cgroup/cgroup.controllers
    cat > fake/limits.py <<'PY'
# An image's filesystem is one in memory of the image's size, which stays while it is mounted nowhere
def mount_image(image, where, new=False):
    at = '/fake/images/%d' % os.stat(image).st_ino
    if new:
        os.mkdir(at)
        run('mount', '-t', 'tmpfs', '-o', 'size=%d' % os.stat(image).st_size, 'tmpfs', at)
    run('mount', '--bind', at, where)
# A cgroup's folder comes with its files, and goes with them
_makedirs, _rmdir = os.makedirs, os.rmdir
def makedirs(path, *more, **kw):
    _makedirs(path, *more, **kw)
    if path.startswith('/sys/fs/cgroup'):
        open(path + '/cgroup.procs', 'a').close()
def rmdir(path, **kw):
    for n in os.listdir(path) if path.startswith('/sys/fs/cgroup') and os.path.isdir(path) else ():
        if not os.path.isdir(path + '/' + n):
            os.unlink(path + '/' + n)
    _rmdir(path, **kw)
if __name__ == '__main__':
    os.makedirs, os.rmdir = makedirs, rmdir
PY
    sed -i '/^def main(args):/e cat fake/limits.py; echo' repo/swarm_wall.py
    grep -q '^def rmdir' repo/swarm_wall.py || { echo "FAIL the stand-in for the kernel's limits is not in place"; exit 1; }
    mount -t proc none proc && mount --rbind /sys/devices sys/devices
    for d in null zero full urandom random tty; do : > dev/$d; mount --bind /dev/$d dev/$d; done
    ln -s /proc/self/fd dev/fd
    for f in login.defs nsswitch.conf ld.so.cache ld.so.conf ld.so.conf.d pam.d security alternatives ssl python3 env.d; do
        [ ! -e /etc/$f ] || cp -rP /etc/$f etc/ 2>/dev/null
    done
    printf 'root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534::/:/bin/false\n' > etc/passwd
    printf 'root:x:0:\nvideo:x:27:\nnobody:x:65534:\n' > etc/group
    printf 'root:*:1::::::\n' > etc/shadow; printf 'root:*::\n' > etc/gshadow; chmod 600 etc/shadow etc/gshadow
    : > etc/subuid; : > etc/subgid; echo CREATE_MAIL_SPOOL=yes > etc/default/useradd; ln -s ../mail var/spool/mail
    echo '127.0.0.1 localhost' > etc/hosts
    # Two cards, one Intel and one AMD, with a render node each
    while read -r at ven dev n; do
        mkdir -p "sys/bus/pci/devices/$at/drm/renderD$n" "sys/bus/pci/devices/$at/drm/card$((n - 128))"
        echo 0x030000 > "sys/bus/pci/devices/$at/class"; echo "$ven" > "sys/bus/pci/devices/$at/vendor"
        echo "$dev" > "sys/bus/pci/devices/$at/device"; : > "dev/dri/renderD$n"
    done <<<'0000:00:02.0 0x8086 0x3e98 128
0000:03:00.0 0x1002 0x73df 129'
    # What swarm-join.sh only asks for by name; last in PATH, for a machine that has none
    for t in vulkaninfo cmake ninja cc; do printf '#!/bin/sh\nexit 1\n' > fake/$t; done
    chmod 755 fake/*
    cp "$SWARM_JOIN_ROOM"/.config/xspe-swarm/liz_ed25519* root/
    # Not by chroot: in one the kernel makes no user namespace, and so no wall
    mkdir old && pivot_root . old && exec /usr/bin/env -i SWARM_JOIN_ROOM=/ HOME=/root PATH="$PATH:/fake" \
        sh -c 'cd / && umount -l /old && rmdir /old && exec bash /repo/test-swarm-join.sh'
fi

# ------------------------------------------------- root, in the room
D=/var/lib/xspe-swarm
J=$D/tools/swarm-join.sh
join() { out=$(sh /repo/swarm-join.sh "$@" 2>&1); rc=$?; }
own() { stat -c '%U %a' "$1"; }
cards() { stat -c '%n %U' /dev/dri/* | tr '\n' ' '; }
users() { sort /etc/passwd /etc/group /etc/subuid /etc/subgid; }
things() { find /etc /var /srv | grep -v -- '-$\|/[.]pwd.lock$' | sort; }  # but the copies that useradd keeps of its files
at_work() { [ -n "$(pgrep --ns $$ --nslist pid -u xspejoin)" ]; }
# A process of user number $1 in another process namespace, as a container's is; its number here in $inside
container() {
    unshare --pid --fork python3 -c 'import os, sys; n = int(sys.argv[1]); os.setgid(n); os.setuid(n); os.execlp("sleep", "sleep", "600")' "$1" &
    for _ in $(seq 50); do inside=$(pgrep -u "$1" -x sleep) && break; sleep 0.1; done
}
users0=$(users) cards0=$(cards) things0=''

ssh-keygen -q -t ed25519 -N '' -f /root/admin; ssh-keygen -q -t ed25519 -N '' -f /root/stranger
awk '{print "admin", $1, $2}' /root/admin.pub > /etc/owners_signers
chmod 444 /etc/owners_signers
python3 /repo/swarm_board.py --db /root/board.db --owners-signers /etc/owners_signers --port 0 --no-proxy --port-file /root/port \
    --allow-writable-for-test --max-joins-per-ip-day 50 --audit-rate 0 --owner-priority-sec 0 2>/root/board.log &
for _ in $(seq 100); do [ -s /root/port ] && break; sleep 0.1; done
B=http://127.0.0.1:$(cat /root/port)
admin() { python3 /repo/lock.py join --sign-admin --key /root/admin --board "$B" --action approve "$@" >/dev/null; }
LIZ="--name lizbox --owner liz --board $B --board-owner /root/admin.pub --asker /root/liz_ed25519.pub --allow-gpu 8086 --disk-gb 6 --ram-reserve-gb 0.5"

join $LIZ --dry-run
check "--dry-run says it all and does nothing" '[ $rc = 0 ] && has "signed by aogo, geshina, liz" "$out" &&
    has "8086:3e98 0000:00:02.0 /dev/dri/renderD128, and no other" "$out" && [ ! -e $D ] && [ "$(users)" = "$users0" ]'

things0=$(things)
mkdir /few /root/clone; cp /repo/*.py /repo/swarm-askers /repo/swarm-owner /root/clone
sed 's|^PATH=.*|PATH=/few|' /repo/swarm-join.sh > /root/clone/swarm-join.sh
for t in uname dirname sed tr id find grep awk sh cat python3 ssh-keygen; do ln -s "$(command -v $t)" /few/$t; done
printf '#!/bin/sh\n' > /few/apt-get; chmod 755 /few/apt-get
out=$(sh /root/clone/swarm-join.sh $LIZ 2>&1); rc=$?
check "what is missing is listed with the system's command, and nothing is done" '[ $rc = 1 ] && has "missing: git cmake ninja cc bwrap mkfs.ext4 vulkaninfo" "$out" &&
    has "apt-get install git cmake ninja-build clang bubblewrap e2fsprogs vulkan-tools" "$out" && [ ! -e $D ]'

join $LIZ --allow-gpu 10de
check "a card that is not there is refused, with those that are" '[ $rc = 1 ] && has "no such card" "$out" && has "1002:73df" "$out"'
join $LIZ --dir /srv/no/swarm
check "a folder that is not there is refused" '[ $rc = 1 ] && has "/srv/no is not there" "$out"'
mkdir -m 777 /srv/open
join $LIZ --dir /srv/open/swarm
check "a folder that others can write is refused" '[ $rc = 1 ] && has "/srv/open must be root" "$out"'
install -d -o nobody /srv/his
join $LIZ --dir /srv/his/swarm
check "a folder of somebody else is refused" '[ $rc = 1 ] && has "/srv/his must be root" "$out"'
join $LIZ --asker /root/liz_ed25519
check "a private key given as --asker is refused" '[ $rc = 1 ] && has "not an ssh-ed25519 public key" "$out"'
join --name lizbox --owner liz --board "$B"
check "another board without its owner's key is refused" '[ $rc = 1 ] && has "needs --board-owner" "$out"'
join $LIZ --asker geshina=/root/stranger.pub
check "a name that asks already cannot be given another key" '[ $rc = 1 ] && has "geshina asks already" "$out"'
check "after the refusals nothing is there" '[ ! -e $D ] && [ "$(users)" = "$users0" ] && [ "$(cards)" = "$cards0" ]'

# A set-up that broke half way, at the user
mkdir /half; printf '#!/bin/sh\nexit 1\n' > /half/useradd; chmod 755 /half/useradd
sed 's|^PATH=|PATH=/half:|' /repo/swarm-join.sh > /root/clone/swarm-join.sh
out=$(sh /root/clone/swarm-join.sh $LIZ 2>&1); rc=$?
check "a set-up that breaks says so" '[ $rc != 0 ] && ! has "Key to send us" "$out" && [ -e $D ]'
join --remove
check "--remove undoes half a set-up too" '[ $rc = 0 ] && [ ! -e $D ] && [ "$(users)" = "$users0" ]'
sh /root/clone/swarm-join.sh $LIZ >/dev/null 2>&1

container 53780; taken=$inside
join $LIZ
fp=$(ssh-keygen -lf $D/home/state/worker_ed25519.pub | awk '{print $2}')
check "one command sets it up" '[ $rc = 0 ] && has "Key to send us:  $fp" "$out" && has "Start:  sh $J --start" "$out" && has "Stop:   sh $J --stop" "$out"'
check "nothing runs, and /etc has only the user" '! at_work && [ "$(grep -rl xspe /etc | grep -v -- "-$" | sort | tr "\n" " ")" = "/etc/group /etc/gshadow /etc/passwd /etc/shadow " ]'
check "the user has no login, no password and no other group" 'grep -q "^xspejoin:.*\(nologin\|false\)$" /etc/passwd &&
    grep -q "^xspejoin:!" /etc/shadow && [ "$(id -nG xspejoin)" = xspejoin ]'
check "the user has a number that no container has" '[ -n "$taken" ] && [ "$(id -u xspejoin) $(id -g xspejoin)" = "53781 53781" ]'
check "the scripts and settings are root's, the home is the worker's" '[ "$(own $D) $(own $D/tools) $(own $D/etc) $(own $D/home)" = "root 755 root 755 root 755 xspejoin 700" ] &&
    [ -z "$(find $D/tools $D/etc \( ! -user 0 -o -perm /022 \))" ] && [ "$(own $D/home/state/worker_ed25519)" = "xspejoin 600" ]'
check "each key counts for tasks alone, and the board's owner's for the list of revoked ones" '
    [ "$(awk "{print \$1, \$2}" $D/etc/allowed_signers | tr "\n" ";")" = "aogo namespaces=\"xspe-swarm-job\";geshina namespaces=\"xspe-swarm-job\";liz namespaces=\"xspe-swarm-job\";" ] &&
    [ "$(cat $D/etc/owner_signers)" = "owner namespaces=\"xspe-swarm-revoked\" $(cut -d" " -f1,2 /root/admin.pub)" ]'
check "the worker has its own card, and not the other" '[ "$(cards)" = "/dev/dri/renderD128 xspejoin /dev/dri/renderD129 root " ]'
out=$(python3 /repo/swarm_board.py --db /root/board.db --status)
check "the board has its key, and waits for an approval" 'has "$fp" "$out" && has pending "$out"'

check "its home is a filesystem of the size that was said" 'mountpoint -q $D/home && [ "$(df -Pk $D/home | awk "NR == 2 {print \$2}")" = $((6 << 20)) ] && [ "$(own $D/home.img)" = "root 600" ]'
join $LIZ --disk-gb 9999
check "more than the disk has is refused" '[ $rc != 0 ] && has "say less with --disk-gb" "$out" && mountpoint -q $D/home && [ -s $D/home/state/worker_ed25519 ]'

# Settings of the owner's own, which a second run must leave alone
python3 - $D/etc/config.json <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.update(git_url='file:///root/none.git', poll_sec=1); json.dump(c, open(sys.argv[1], 'w'))
PY
keep() { (cd $D && sha256sum etc/allowed_signers etc/owner_signers etc/asker etc/made home/state/worker*; users; python3 -m json.tool --sort-keys etc/config.json); }
before=$(keep)
join --name lizbox --owner liz
check "a second run changes nothing, and keeps the key and what it is not told" '[ $rc = 0 ] && has "signed by aogo, geshina, liz" "$out" &&
    has "Key to send us:  $fp" "$out" && has "file:///root/none.git" "$before" && [ "$(keep)" = "$before" ]'
join --name lizbox --owner liz --asker pal=/root/stranger.pub
check "--asker NAME=FILE lets somebody else ask too" '[ $rc = 0 ] && has "signed by aogo, geshina, liz, pal" "$out" && grep -q "^pal .*$(cut -d" " -f2 /root/stranger.pub)" $D/etc/allowed_signers'
join --name lizbox --owner liz --asker pal=none
check "--asker NAME=none takes him out again" '[ $rc = 0 ] && [ "$(keep)" = "$before" ]'
sed -i 's/ namespaces="[^"]*"//' $D/etc/asker
join --name lizbox --owner liz
check "a line that an earlier version wrote gets its namespace" '[ $rc = 0 ] && [ "$(keep)" = "$before" ]'
join --name other --owner liz
check "another name is refused" '[ $rc = 1 ] && has "already lizbox" "$out"'

# The worker itself: starts, takes only what its askers signed, answers, stops
admin --principal lizbox --owner liz --roles run --target-pubkey "$(cat $D/home/state/worker_ed25519.pub)"
admin --principal liz --owner liz --roles ask --target-pubkey "$(cat /root/liz_ed25519.pub)"
admin --principal stranger --owner stranger --roles ask --target-pubkey "$(cat /root/stranger.pub)"
join --name lizbox --owner liz
check "once approved it says so" '[ $rc = 0 ] && has "Key, already approved:  $fp" "$out"'
chown 0 /dev/dri/renderD128; : > $D/home/state/stop   # as after a reboot before a stop was done
out=$(sh $J --stop 2>&1)
check "--stop with no worker" 'has "No worker runs" "$out" && ! at_work'
out=$(sh $J --start 2>&1); rc=$?; pid=$(cat $D/home/state/worker.pid)
check "--start, as the user and not as root" '[ $rc = 0 ] && has "The worker runs" "$out" && has "see its address" "$out" && has "(tmpfs) it is a whole one" "$out" && [ "$(stat -c %U /proc/$pid)" = xspejoin ]'
cg=/sys/fs/cgroup/xspe-swarm; ram=$(awk '/^MemTotal/ {print $2 * 1024}' /proc/meminfo)
check "the worker is in its cgroup, and that of the tasks has limits that only root changes" '[ "$(cat $cg/worker/cgroup.procs)" = 0 ] &&
    [ "$(cat $cg/task/memory.max)" -lt "$ram" ] && [ "$(cat $cg/task/memory.max)" -ge $((ram / 2 - 4096)) ] && [ "$(own $cg/task/memory.max) $(own $cg/task/cgroup.procs)" = "root 644 xspejoin 644" ] && [ -s $cg/task/pids.max ]'
join $LIZ --disk-gb 7
check "another disk limit while it runs is refused" '[ $rc != 0 ] && has "--stop the worker first" "$out" && at_work'
join $LIZ
check "... but not the same one" '[ $rc = 0 ] && at_work'
check "--start gives the card again" '[ "$(stat -c %U /dev/dri/renderD128)" = xspejoin ]'
out=$(sh $J --start 2>&1); rc=$?
check "--start twice is refused" '[ $rc = 1 ] && has "it runs already" "$out"'
job() { python3 /repo/lock.py join --sign-job --key "$1" --board "$B" -- run "$2" ps1 hle x >/dev/null; }
job /root/stranger "$(printf '1%.0s' $(seq 40))"; job /root/liz_ed25519 "$(printf '2%.0s' $(seq 40))"
for _ in $(seq 60); do grep -q "refused job #2" $D/home/worker.log && break; sleep 1; done; sleep 2
out=$(cat $D/home/worker.log)
check "a task of its owner's key is taken (and refused here: no such repository)" 'has "refused job #2: git_fetch_failed" "$out"'
check "a task of a key that the board takes and this machine does not is left" 'has "ignoring job #1" "$out" && ! has "refused job #1" "$out"'
admin_says() { python3 /repo/lock.py join --sign-admin --key /root/admin --board "$B" "$@" >/dev/null; }
admin_says --action revoke --target-fp "$(ssh-keygen -lf /root/stranger.pub | awk '{print $2}')"
job /root/liz_ed25519 "$(printf '3%.0s' $(seq 40))"
for _ in $(seq 60); do grep -q "refused job #3" $D/home/worker.log && break; sleep 1; done
out=$(cat $D/home/worker.log)
check "the worker hears of a revoked key" 'has "1 key(s) are revoked" "$out" && has "refused job #3" "$out"'
out=$(sh $J --stop 2>&1); rc=$?
for _ in $(seq 20); do at_work || break; sleep 1; done
check "--stop" '[ $rc = 0 ] && ! at_work'
out=$(sh $J --stop 2>&1)
check "... and once it ended, takes the cgroup away" '[ ! -e $cg ]'
touch $D/home/work/mark; join $LIZ --disk-gb 7
check "another disk limit: the key stays, and the rest is built again" '[ $rc = 0 ] && has "already approved:  $fp" "$out" && [ ! -e $D/home/work/mark ] && [ "$(df -Pk $D/home | awk "NR == 2 {print \$2}")" = $((7 << 20)) ] && [ "$(own $D/home/state/worker_ed25519)" = "xspejoin 600" ]'
# As an earlier version left it: a plain folder
cp -a $D/home /root/plain; umount $D/home; cp -a /root/plain/. $D/home/; chown xspejoin:xspejoin $D/home; chmod 700 $D/home; rm -r $D/home.img /root/plain; sed -i '/^image/d' $D/etc/made; mkdir -p $D/home/work/mark
join $LIZ
check "a set-up from before the limit gets one, with its key" '[ $rc = 0 ] && has "already approved:  $fp" "$out" && mountpoint -q $D/home && [ ! -e $D/home/work/mark ]'
umount $D/home           # as after a reboot
out=$(sh $J --start 2>&1); pid=$(cat $D/home/state/worker.pid)
check "--start after --stop, and after a reboot" 'has "The worker runs" "$out" && mountpoint -q $D/home'

# Undone: all that it made, and nothing else. A container that took the worker's number later is not the worker.
touch $D/mine
container 53781; later=$inside
out=$(sh $J --remove --dry-run 2>&1)
check "--remove --dry-run does nothing" 'has "$fp" "$out" && at_work && [ -e $D/etc/made ]'
out=$(sh $J --remove 2>&1); rc=$?
check "--remove leaves a file that is not its own, and says so" '[ $rc = 1 ] && has "left as they are" "$out" && [ "$(ls -A $D)" = mine ]'
check "--remove ends the worker, and takes back the user, its group and the card" '[ ! -d /proc/$pid ] && [ "$(users)" = "$users0" ] && [ "$(cards)" = "$cards0" ]'
join $LIZ
check "--remove leaves a container's process of the same number alone" '[ -n "$later" ] && kill -0 $later && kill -0 $taken'
check "a folder with other files is refused" '[ $rc = 1 ] && has "not this script" "$out" && [ "$(ls -A $D)" = mine ]'
mkdir /srv/swarm
join $LIZ --dir /srv/swarm --allow-gpu none; rc1=$rc
out=$(sh /srv/swarm/tools/swarm-join.sh --remove 2>&1); rc=$?
check "--remove leaves a --dir that was there before" '[ $rc1 = 0 ] && [ $rc = 0 ] && has "Done." "$out" && [ -d /srv/swarm ] && [ -z "$(ls -A /srv/swarm)" ] && [ "$(users)" = "$users0" ]'
mkdir /srv/swarm/home; mount -t tmpfs -o size=2g none /srv/swarm/home
join $LIZ --dir /srv/swarm --disk-gb 1; rc1=$rc out1=$out
join $LIZ --dir /srv/swarm --disk-gb 2; rc2=$rc out2=$out
out=$(sh /srv/swarm/tools/swarm-join.sh --remove 2>&1); rc=$?
check "a filesystem that the owner mounted is used, when it is not larger" '[ $rc1 != 0 ] && has "give it a quota of 1 GB" "$out1" && [ $rc2 = 0 ] && has "a filesystem of its own already" "$out2"'
check "... and left, empty" '[ $rc = 0 ] && mountpoint -q /srv/swarm/home && [ -z "$(ls -A /srv/swarm/home)" ] && [ "$(ls -A /srv/swarm)" = home ] && [ "$(users)" = "$users0" ]'
umount /srv/swarm/home; rmdir /srv/swarm/home
join $LIZ --dir /srv/swarm/new; sh /repo/swarm-join.sh --dir /srv/swarm/new --remove >/dev/null 2>&1
check "--remove takes the --dir that it made" '[ $rc = 0 ] && [ -z "$(ls -A /srv/swarm)" ]'
rm $D/mine; rmdir $D; rm -r /srv/swarm /srv/open /srv/his; out=$(diff <(echo "$things0") <(things))
check "all undone, no file is left anywhere in /etc, /var and /srv" '[ -z "$out" ] && [ "$(users)" = "$users0" ]'
mkdir /srv/swarm
useradd -r xspejoin
join $LIZ --dir /srv/swarm
check "a user of that name that is not its own is refused" '[ $rc = 1 ] && has "a user or group xspejoin is here already" "$out" && id xspejoin >/dev/null'
exit $fail
