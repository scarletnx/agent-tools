#!/bin/bash
# Gate test of tools/phone-tests.py and of shared-test.py's "adb" hosts: which tests a phone takes (read from their own
# commands), the words of ctil there, the limits, then whole runs on a "phone" that is this machine behind a fake adb: a
# pass, a wrong output, a wrong exit status, a timeout, a second commit sent as what changed, the kept searches brought
# back, a stop file, a hot battery, a lost PC, and shared-test.py giving a phone what it can run and the rest to the PC.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/phone-tests-test.XXXXXX")
trap 'pkill -KILL -f "$T/phone/" 2>/dev/null; rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "${out:-}" | tail -15 | sed "s/^/     | /"; fails=$((fails + 1)); fi; }
has() { grep -qF -- "$1" <<<"$2"; }
export XDG_STATE_HOME=$T/state AGENT_BOARD_FILE=$T/state/board.jsonl CLAUDE_LOCK_DIR=$T/locks
export PHONE_TESTS_ROOT=$T/phone PHONE_TESTS_ADB=$T/bin/adb FAKE=$T XDG_RUNTIME_DIR=$T
mkdir -p "$T/bin" "$T/phone" "$T/build/tools/ctil" "$T/build/opts" "$T/ctils"
CMAKE=$(command -v cmake)

# the fake phone: adb runs the script here; dumpsys says $T/battery
cat > "$T/bin/adb" <<'S'
#!/bin/bash
[ "$1" = -s ] && { serial=$2; shift 2; [ "$serial" = "$(cat "$FAKE/serial")" ] || { echo "adb: device '$serial' not found" >&2; exit 1; }; }
# $FAKE/hung: every shell stands still, `devices` still says device. A reconnect ends that, unless $FAKE/dead, and ends
# the watch, as adb's restart on a phone ends what it started
[ "$1" = shell ] && [ -e "$FAKE/hung" ] && exec sleep 100
[ "$1" = reconnect ] && { echo reconnect >> "$FAKE/reconnects"; [ -e "$FAKE/dead" ] && exit; kill $(cat "$FAKE/phone/farm/watch" 2>/dev/null) 2>/dev/null; rm -f "$FAKE/hung"; exit; }
case $1 in
  devices) printf 'List of devices attached\n1.2.3.4:999\tunauthorized\n%s\tdevice\n' "$(cat "$FAKE/serial")" ;;
  shell) shift; [ "$1" = -T ] && shift; [ "$*" = "getprop ro.serialno" ] && { echo own-number; exit; }; exec env PATH="$FAKE/pbin:$PATH" sh -c "$*" ;;
  push) cp "$2" "$3" ;;
  connect) ;;
esac
S
mkdir -p "$T/pbin"
cat > "$T/pbin/dumpsys" <<'S'
#!/bin/sh
case $1 in battery) cat "$FAKE/battery" ;; power) echo "  mWakefulness=$(cat "$FAKE/screen")" ;; esac
S
battery() { printf '  AC powered: %s\n  USB powered: false\n  level: %s\n  temperature: %s\n' "$1" "$2" "$3" > "$T/battery"; }
battery true 100 300; echo Dozing > "$T/screen"; echo s1 > "$T/serial"
# the "ctil" the fake NDK links: it says its files, keeps a search, and does what a file's first word asks
cat > "$T/ctil.sh" <<'S'
#!/bin/bash
root=$(dirname "$0")
for w in $(sed 's/^"\(.*\)"$/\1/' "${1#@}"); do
  case $w in
    [0-9]|[0-9][0-9]) echo "$w $(date +%s%N) $(basename "$1")" >> "$FAKE/workers" ;;
    search-cache=*) echo kept > "${w#search-cache=}/search-$(basename "$PWD")" ;;
    */sleep.lisp) sleep 30 ;;
    */hold.lisp) touch "$FAKE/held"; sleep "$(cat "$FAKE/holds")" ;;
    *.lisp) echo "$w says $(cat "$w")"; grep -q exit3 "$w" && { echo bad >&2; exit 3; } ;;
  esac
done
exit 0
S
printf '# /tools/ctil/lisp/prelude.lisp and\n# PRELUDE=tools/ctil/lisp/prelude.lisp%0300d CLSYMS=tools/ctil/lisp/clsyms.lisp%0300d' 0 0 | tr 0 '\0' >> "$T/ctil.sh"
cat > "$T/bin/cc" <<'S'
#!/bin/bash
[ "$1" = --version ] && { echo "fake cc 1"; exit; }
while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
cp "$FAKE/ctil.sh" "$out"; chmod +x "$out"; echo "$out" >> "$FAKE/cc.log"
S
cat > "$T/bin/ctest" <<'S'
#!/bin/sh
cat "$2/tests.json"
S
chmod +x "$T/bin/"* "$T/pbin/"*

# a fake xspe: its golden.cmake is the real one's outline
R=$T/xspe; mkdir -p "$R/tests/golden" "$R/tools/btil/src" "$R/tools/ctil/resolute/common" "$R/tools/ci"
cat > "$R/tests/golden.cmake" <<'S'
if(CTIL_OPTS)
    message(FATAL_ERROR "the options are the phone's")
endif()
execute_process(COMMAND ${CTIL} ${MODE} OUTPUT_VARIABLE out ERROR_VARIABLE err RESULT_VARIABLE rc)
string(REPLACE "${SRC}" "<src>" text "${out}${err}[exit ${rc}]\n")
file(READ "${EXPECTED}" want)
if(NOT text STREQUAL want)
    file(WRITE "${BIN}/tests/golden/${GOT}.got" "${text}")
    message(FATAL_ERROR "output differs: ${BIN}/tests/golden/${GOT}.got")
endif()
S
for t in good wrong exit3 sleep hold wide bare; do echo "$t" > "$R/tests/$t.lisp"; printf '<src>/tests/%s.lisp says %s\n[exit 0]\n' $t $t > "$R/tests/golden/$t.out"; done
echo "something else" > "$R/tests/golden/wrong.out"; rm "$R/tests/golden/bare.out"
printf '<src>/tests/exit3.lisp says exit3\nbad\n[exit 3]\n' > "$R/tests/golden/exit3.out"
printf '[exit 0]\n' > "$R/tests/golden/hold.out"
echo 'int x;' > "$R/tools/btil/src/main.c"; echo '#define H' | tee "$R/tools/btil/src/lisp.h" > "$R/tools/ctil/resolute/common/ctilrt.h"
gitc() { git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
gitc init -q; gitc add -A; gitc commit -qm one
printf '#!/bin/sh\necho "$*" >> "$FAKE/ninja.log"; cat "$FAKE/ninja.says"\n' > "$T/bin/ninja"; chmod +x "$T/bin/ninja"; echo "ninja: no work to do." > "$T/ninja.says"
printf 'CMAKE_HOME_DIRECTORY:INTERNAL=%s\nXSPE_SEARCH_CACHE:PATH=/pc/search\nCMAKE_MAKE_PROGRAM:FILEPATH=%s\n' "$R" "$T/bin/ninja" > "$T/build/CMakeCache.txt"
cat > "$T/build/build.ninja" <<J
build tools/ctil/CMakeFiles/o.dir/main.c.o: CC $R/tools/btil/src/main.c || order
  DEFINES = -DCTIL_HAVE_VULKAN_H=1 -DCTIL_PRELUDE=\"$R/tools/ctil/lisp/prelude.lisp\"
  FLAGS = -O3 -march=native

build tools/ctil/ctil: LINK tools/ctil/CMakeFiles/o.dir/main.c.o
  FLAGS = -O3
J
printf -- '--set "search-cache=/pc/search"\n--set "chains=8"\n--workers 12\n' > "$T/build/opts/a.rsp"
printf -- '--gpu-cal /etc/passwd\n' > "$T/build/opts/outside.rsp"
python3 - "$T" "$R" "$CMAKE" <<'E'
import json, sys
T, R, cmake = sys.argv[1:]
def t(name, inp=None, ctil=None, mode='--eval', opts='a', **props):
    p = dict(LABELS=['golden'], **props)
    return {'name': name, 'properties': [{'name': k, 'value': v} for k, v in p.items()], 'command': [
        cmake, '-DCTIL=' + (ctil or T + '/build/tools/ctil/ctil'), '-DRUN_CACHE=/pc/runs', '-DRUN_CACHE_MAX=9',
        '-DCTIL_OPTS=@%s/build/opts/%s.rsp' % (T, opts), '-DMODE=' + mode, '-DINPUT=' + (inp or '%s/tests/%s.lisp' % (R, name)),
        '-DEXPECTED=%s/tests/golden/%s.out' % (R, name), '-DGOT=' + name, '-DSRC=' + R, '-DBIN=%s/build' % T, '-P', R + '/tests/golden.cmake']}
tests = [t('good'), t('wrong'), t('bare'), t('exit3'), t('sleep', TIMEOUT=2.0), t('hold'),
         t('gen', inp=R + '/tests/good.lisp;%s/build/gen/plans.lisp' % T), t('xcc', ctil=T + '/build/tools/xcc/xcc'),
         t('emit', mode='--emit x.c'), t('serial', RUN_SERIAL=True), t('wide', PROCESSORS=12), t('outside', opts='outside'),
         {'name': 'pc', 'command': ['/bin/true'], 'properties': []}]
json.dump({'tests': tests}, open(T + '/build/tests.json', 'w'))
E
export PATH=$T/bin:$PATH
PT="python3 -I $TOOLS/phone-tests.py"; CT="--ctil-dir $T/ctils --cc $T/bin/cc"; W="--serial s1 --build $T/build --dir $T/phone/farm $CT"
RUN="$PT run $W --out $T/out --mem-floor 1 --mem-start 1"

check "list: a test of many processors only for a phone with the lanes" 'has "wide" "$($PT list --build $T/build --lanes 4)"'
check "list: the tests a phone can run, by their own commands" '[ "$($PT list --build $T/build | tr "\n" " ")" = "bare exit3 good hold sleep wrong " ]'
out=$($RUN gen 2>&1) rc=$?
check "a test that reads a generated file is refused, the file named" '[ $rc = 2 ] && has "gen: reads $T/build/gen/plans.lisp" "$out"'
cat > "$T/inside.py" <<'E'
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('pt', sys.argv[1])
pt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pt)
def why(inp, opts=''):
    c = ['cmake', '-DCTIL=/w/x/build-nx/tools/ctil/ctil', '-DMODE=--eval', '-DINPUT=' + inp, '-P', '/w/x/tests/golden.cmake']
    return pt.why_not({'name': 'x', 'command': c}, '/w/x/build-nx', '/w/x', opts=opts) or 'can go'
print(why('/w/x/tests/a.lisp;/w/x/build-nx/gen/b.lisp'), why('/w/x/tests/a.lisp', '--gpu-cal /w/x/build-nx/gen/c'),
      why('/w/x/tests/a.lisp;/w/x/build-nxt/d.lisp', '--gpu-cal /w/x/tests/c'), sep='; ')
E
out=$(python3 -I "$T/inside.py" "$TOOLS/phone-tests.py")
check "a build folder inside the source tree: what is in it is generated, a test's file or an option's" \
    '[ "$out" = "reads /w/x/build-nx/gen/b.lisp, no file of the source tree; its option /w/x/build-nx/gen/c names a file outside the source tree; can go" ]'
out=$($PT prepare $W 2>&1) rc=$?
check "no ctil for the phone yet: refused" '[ $rc = 2 ] && has "no ctil for the phone" "$out"'
out=$($PT ctil --build $T/build $CT 2>&1) rc=$?
check "ctil: made from the tree's own sources" '[ $rc = 0 ] && [ -x "$(tail -1 <<<"$out")" ]'
n=$(wc -l < "$T/cc.log"); $PT ctil --build $T/build $CT >/dev/null 2>&1
check "ctil: made once for the same sources" '[ "$(wc -l < "$T/cc.log")" = "$n" ]'
out=$($PT prepare $W 2>&1) rc=$?
check "prepare: the commit is there, the tests named" '[ $rc = 0 ] && has "@@NAMES" "$out" && cmp -s "$R/tests/good.lisp" "$T/phone/farm/src/tests/good.lisp"'
out=$($RUN good exit3 2>&1) rc=$?
check "two tests pass: output, stderr and exit status compared by golden.cmake" '[ $rc = 0 ] && has "2 passed, 0 did not" "$out"'
check "the kept search came back, under that ctil's name" 'ls "$T"/ctils/cache-*/search-src >/dev/null 2>&1'
check "nothing of the batch stays on the phone" '[ ! -e "$T/phone/farm/batch" ] && [ -e "$T/phone/farm/src" ]'
out=$($RUN --lanes 3 good wrong sleep 2>&1) rc=$?
xml=$(cat "$T/out/phone.xml")
check "a wrong output fails and a test past its own TIMEOUT times out: exit 1" '[ $rc = 1 ] && has "1 passed, 2 did not: sleep wrong" "$out"'
check "an output that differs is kept, its difference is in the JUnit file" 'has "+&lt;src&gt;/tests/wrong.lisp says wrong" "$xml" && has "says wrong" "$(cat "$T/out/got/wrong.got")"'
out2=$($RUN good bare 2>&1) rc2=$?
check "a test with no golden fails alone, and the others have their results" '[ $rc2 = 1 ] && has "1 passed, 1 did not: bare" "$out2"'
check "ctil has the paths of its Lisp files in the phone's folder" 'grep -qF "PRELUDE=$T/phone/farm/src/tools/ctil/lisp/prelude.lisp" "$T/phone/farm/ctil"'
check "the JUnit file says which, and what differed" 'has "<failure message=\"Timeout\"/>" "$xml" && has "output differs" "$xml"'
rm -f "$T/workers"; out=$($RUN --lanes 4 good wide exit3 2>&1) rc=$?
check "a wide test runs first, alone, with a worker a lane; the others with their own count" '[ $rc = 0 ] && [ "$(sort -k2n "$T/workers" | head -1 | cut -c1-1)" = 4 ] && [ "$(grep -c "^12 " "$T/workers")" = 2 ]'
echo changed > "$R/tests/good.lisp"; gitc rm -q tests/hold.lisp; printf '<src>/tests/good.lisp says changed\n[exit 0]\n' > "$R/tests/golden/good.out"
out=$($RUN good 2>&1) rc=$?
check "a source tree with changes is refused" '[ $rc = 2 ] && has "has changes" "$out"'
gitc add -A; gitc commit -qm two
out=$($PT prepare $W 2>&1; $RUN good 2>&1) rc=$?
check "a second commit: only what changed is sent, a removed file goes" '[ $rc = 0 ] && has "2 files, 1 removed" "$out" && [ ! -e "$T/phone/farm/src/tests/hold.lisp" ] && has "1 passed" "$out"'
gitc revert --no-edit HEAD >/dev/null 2>&1

battery true 100 460
check "a hot battery: no lanes" 'has "ncpu 0" "$($PT probe --serial s1 --lanes 4 --mem-floor 1 --mem-start 1)"'
check "--hot above the battery: lanes" 'has "ncpu 4" "$($PT probe --serial s1 --lanes 4 --hot 47 --mem-floor 1 --mem-start 1)"'
check "--hot 0: no limit of ours" 'has "ncpu 4" "$($PT probe --serial s1 --lanes 4 --hot 0 --mem-floor 1 --mem-start 1)"'
out=$($PT probe --serial s1 --hot -3 2>&1) rc=$?
check "a --hot that is no temperature is refused, named with the default" '[ $rc = 2 ] && has "--hot -3.0 is no temperature" "$out" && has "the default 45" "$out"'
battery false 39 300
check "a low battery that is not charging: no lanes, the reason said" 'has "0 lanes (battery at 39 %, not charging" "$($PT probe --serial s1 --lanes 4 --mem-floor 1 --mem-start 1)"'
battery true 39 300
check "a low battery that charges is no reason" 'has "ncpu 4" "$($PT probe --serial s1 --lanes 4 --mem-floor 1 --mem-start 1)"'
echo Awake > "$T/screen"
check "the screen on: --screen-lanes" 'has "ncpu 2" "$($PT probe --serial s1 --lanes 4 --screen-lanes 2 --mem-floor 1 --mem-start 1)"'
echo Dozing > "$T/screen"
check "memory for no test: no lanes" 'has "ncpu 0" "$($PT probe --serial s1 --lanes 4 --mem-start 99999999)"'
out=$($PT probe --serial gone 2>&1) rc=$?
check "the phone's own number finds it at whatever address" '[ "$($PT where --serial own-number)" = s1 ]'
check "a phone that is not there: exit 3" '[ $rc = 3 ] && has "gone is not connected: adb has s1" "$out"'

wait_file() { local i; for i in $(seq 300); do [ -e "$1" ] && return; sleep 0.1; done; return 1; }
echo 25 > "$T/holds"; rm -f "$T/held"; $RUN hold good > "$T/hot.log" 2>&1 & p=$!
wait_file "$T/held"; battery true 100 460; wait $p; rc=$?; battery true 100 300
check "a battery that heats up during a batch ends it: exit 3, the reason said" '{ [ $rc = 3 ] && has "battery at 460" "$(cat "$T/hot.log")"; } && { ! pgrep -f "$T/phone/farm/ctil" >/dev/null; }'
echo 8 > "$T/holds"; rm -f "$T/held"; $RUN hold --hot 0 > "$T/nohot.log" 2>&1 & p=$!
wait_file "$T/held"; battery true 100 460; wait $p; rc=$?; battery true 100 300
check "--hot 0: the phone's watch lets a hot battery's batch finish" '[ $rc = 0 ] && has "1 passed" "$(cat "$T/nohot.log")"'
echo 3 > "$T/holds"; rm -f "$T/held"; $RUN hold good > "$T/stop.log" 2>&1 & p=$!
wait_file "$T/held"; touch "$T/phone/farm/stop"; wait $p; rc=$?
check "the stop file: the test that runs ends, no other starts, exit 3" '[ $rc = 3 ] && has "after 1 of 2 tests: asked to stop" "$(cat "$T/stop.log")"'
echo 25 > "$T/holds"; rm -f "$T/held"; $RUN sleep hold --lanes 2 > /dev/null 2>&1 & p=$!
wait_file "$T/held"; kill $p; wait $p
check "SIGTERM: the batch ends on the phone too" '! pgrep -f "$T/phone/farm/ctil" >/dev/null && [ ! -e "$T/phone/farm/batch" ]'
echo 8 > "$T/holds"; rm -f "$T/held"; $PT run --serial own-number --build $T/build --dir $T/phone/farm $CT --out $T/out --mem-floor 1 --mem-start 1 hold > "$T/moved.log" 2>&1 & p=$!
wait_file "$T/held"; echo s2 > "$T/serial"; wait $p; rc=$?; echo s1 > "$T/serial"
check "a phone whose address changes during a batch is found again by its own number" '[ $rc = 0 ] && has "1 passed" "$(cat "$T/moved.log")"'
echo 25 > "$T/holds"
sed 's/^ANSWER = [0-9]*/ANSWER = 3/' "$TOOLS/phone-tests.py" > "$T/hang.py"; echo 12 > "$T/holds"; rm -f "$T/held" "$T/reconnects"
python3 -I "$T/hang.py" run $W --out "$T/out" --mem-floor 1 --mem-start 1 hold > "$T/hang.log" 2>&1 & p=$!
wait_file "$T/held"; touch "$T/hung"; wait $p; rc=$?; out=$(cat "$T/hang.log")
check "a shell that hangs: one adb reconnect, said, and the batch goes on" '[ $rc = 0 ] && has "answers no shell in 3 s: adb reconnect" "$out" && has "1 passed" "$out" && [ "$(wc -l < "$T/reconnects")" = 1 ]'
check "... and the watch that the reconnect ended is there again" 'kill -0 "$(cat "$T/phone/farm/watch")"'
sed 's/^LEASE = .*/LEASE = 8/' "$T/hang.py" > "$T/dead.py"; echo 60 > "$T/holds"; rm -f "$T/held" "$T/reconnects"
python3 -I "$T/dead.py" run $W --out "$T/out" --mem-floor 1 --mem-start 1 hold > "$T/dead.log" 2>&1 & p=$!
wait_file "$T/held"; touch "$T/dead" "$T/hung"; wait $p; rc=$?; out=$(cat "$T/dead.log")
check "one reconnect does not help: exit 3, said, asked once" '[ $rc = 3 ] && has "does not answer, after one adb reconnect" "$out" && [ "$(wc -l < "$T/reconnects")" = 1 ]'
for i in $(seq 300); do [ -e "$T/phone/farm" ] || break; sleep 0.1; done
check "... and the phone's watch leaves no folder behind" '[ ! -e "$T/phone/farm" ] && ! pgrep -f "$T/phone/farm/ctil" >/dev/null'
rm -f "$T/hung" "$T/dead"
sed 's/^LEASE = .*/LEASE = 3/' "$TOOLS/phone-tests.py" > "$T/pt.py"; rm -f "$T/held"
python3 -I "$T/pt.py" run $W --out "$T/out" --mem-floor 1 --mem-start 1 hold > /dev/null 2>&1 & p=$!
wait_file "$T/held"; kill -KILL $p; wait $p 2>/dev/null; for i in $(seq 200); do [ -e "$T/phone/farm" ] || break; sleep 0.1; done
check "the PC gone, a test running: the phone ends the batch and removes the folder by itself" '[ ! -e "$T/phone/farm" ] && ! pgrep -f "$T/phone/farm/ctil" >/dev/null'
python3 -I "$T/pt.py" prepare $W > /dev/null 2>&1; [ -e "$T/phone/farm/src" ] && there=1 || there=0
for i in $(seq 200); do [ -e "$T/phone/farm" ] || break; sleep 0.1; done
check "the PC gone with no batch there: the folder goes too" '[ $there = 1 ] && [ ! -e "$T/phone/farm" ]'
mkdir -p "$T/phone/his/src"; echo mine > "$T/phone/his/file"
out=$($PT clean --serial s1 --dir "$T/phone/his" 2>&1; $PT prepare --serial s1 --build "$T/build" --dir "$T/phone/his" $CT 2>&1) rc=$?
check "a folder on the phone that is somebody else's is refused, and stays" '[ $rc = 2 ] && [ "$(grep -c "did not make" <<<"$out")" = 2 ] && [ -e "$T/phone/his/file" ] && [ -d "$T/phone/his/src" ]'
out=$($PT clean --serial s1 --dir /sdcard/x 2>&1) rc=$?
check "a folder outside /data/local/tmp is refused" '[ $rc = 2 ] && has "/sdcard/x" "$out"'

# ---- shared-test.py with a phone
cat > "$T/bin/cmake" <<S
#!/bin/bash
case "\$*" in
  *--build*) echo "built" >> "$FAKE/built" ;;
  *-B*) echo "-- Build files have been written" ;;
  *) exec $CMAKE "\$@" ;;
esac
S
export REAL_LOCK=$TOOLS/lock.sh; mkdir -p "$T/locks"; echo 'phone shared' > "$T/locks/devices"
printf '#!/bin/sh\ncase $1 in line) echo "cpu free | builds 1/10 | gpu free" ;; build) echo "$*" >> "$FAKE/locked"; shift; exec "$@" ;; device*) echo "$*" >> "$FAKE/devs"; exec bash "$REAL_LOCK" "$@" ;; esac\n' > "$T/lock.sh"; : > "$T/locked"
chmod +x "$T/bin/cmake" "$T/lock.sh"
cat > "$R/tools/ci/run-tests.py" <<'S'
import os, sys, time, types
class Refused(Exception): pass
at = types.SimpleNamespace(GATE_FIXTURES=set())
if __name__ == '__main__':
    b = sys.argv[sys.argv.index('--build') + 1]; os.makedirs(b + '/Testing/run-tests', exist_ok=True)
    if 'pc' in sys.argv:
        time.sleep(8)  # long enough for the phone's look
    names = [x for x in sys.argv[1:] if not x.startswith('-') and x != b and not x.isdigit()]
    open(b + '/Testing/run-tests/pc.xml', 'w').write('<testsuite>%s</testsuite>' % ''.join(
        '<testcase name="%s" time="1" status="run"/>' % n for n in names))
S
gitc add -A; gitc commit -qm three
sed -i "s#^CMAKE_HOME.*#CMAKE_HOME_DIRECTORY:INTERNAL=$T/st-src#" "$T/build/CMakeCache.txt"
sed -i "s#$R/#$T/st-src/#g; s#SRC=$R#SRC=$T/st-src#g" "$T/build/tests.json" "$T/build/build.ninja"
echo "0.00 0.00 0.00 1/100 1" > "$T/loadavg"
cat > "$T/hosts.json" <<J
{"archive": "$T/archive", "cost_data": [], "slots": 1, "hosts": {
 "ws": {"repo": "$R", "src": "$T/st-src", "build": "$T/build", "cap": 4, "lock": "$T/lock.sh"},
 "phone": {"adb": "s1", "dir": "$T/phone/farm", "ctil_dir": "$T/ctils", "build": "$T/phone-out", "lanes": 2,
           "speed": 1.0, "mem_floor": 1, "mem_start": 1}}}
J
ln -s "$T/bin/cc" "$T/cc"; NDK=$T/sdk/ndk/1.0/toolchains/llvm/prebuilt/linux-x86_64/bin; mkdir -p "$NDK"; cp "$T/bin/cc" "$NDK/clang"
export ANDROID_SDK_ROOT=$T/sdk SHARED_TEST_HOSTS=$T/hosts.json SHARED_TEST_LOADAVG=$T/loadavg
ST="python3 -I $TOOLS/shared-test.py"
out=$($ST HEAD good wrong --hosts phone 2>&1) rc=$?
tsv=$(cat "$T"/archive/*/*/report.tsv 2>/dev/null)
check "shared-test: a phone alone runs what it can, a failure is its failure" '[ $rc = 1 ] && has "$(printf "good\tpass\tphone")" "$tsv" && has "$(printf "wrong\tfail\tphone")" "$tsv" && has "phone: battery heat limit 45 C" "$out"'
check "shared-test: the phone's folder is gone when the run ends" '[ ! -e "$T/phone/farm" ]'
check "shared-test: a ctil that is up to date is not built, nor waits for the lock" '[ ! -e "$T/built" ] && grep -qF -- "-f $T/build/build.ninja -n ctil" "$T/ninja.log"'
echo "[1/2] Linking C executable tools/ctil/ctil" > "$T/ninja.says"; $ST HEAD good --hosts phone > /dev/null 2>&1; echo "ninja: no work to do." > "$T/ninja.says"
check "shared-test: one that is not is built first" '[ "$(wc -l < "$T/built")" = 1 ]'; : > "$T/locked"
printf '#!/bin/sh\necho "$*" >> "$FAKE/fast.log"; [ -e "$FAKE/slow" ] && exit 75; shift 4; exec "$@"\n' > "$T/fast.sh"; chmod +x "$T/fast.sh"
sed "s#\"lanes\": 2,#\"lanes\": 2, \"fast\": \"$T/fast.sh\",#" "$T/hosts.json" > "$T/hosts-fast.json"; echo "[1/2] Linking" > "$T/ninja.says"; : > "$T/built"
$ST HEAD good --hosts phone --hosts-file "$T/hosts-fast.json" > /dev/null 2>&1; rc=$?
check "shared-test: the phone's ctil goes through the fast lane, not the build line" '[ $rc = 0 ] && grep -q -- "-t 300 -n the ctil of" "$T/fast.log" && [ "$(wc -l < "$T/built")" = 1 ] && ! grep -q build "$T/locked"'
touch "$T/slow"; $ST HEAD good --hosts phone --hosts-file "$T/hosts-fast.json" > /dev/null 2>&1; rc=$?; rm "$T/slow"; echo "ninja: no work to do." > "$T/ninja.says"
check "shared-test: ... and through the build line when its time runs out" '[ $rc = 0 ] && grep -q "build cmake --build" "$T/locked"'
out=$($ST HEAD pc good --hosts ws,phone 2>&1; $ST HEAD pc --hosts ws,phone 2>&1) rc=$?
check "shared-test: a phone that can run none of the tests is left out, before anything is built for it" '[ $rc = 0 ] && has "phone: it can run none of these tests" "$out"'
out=$($ST HEAD pc --hosts phone 2>&1) rc=$?
check "shared-test: a test the phone cannot run is not given to it, and a run in which none ran exits 4" 'has "1 notrun" "$out" && has "not registered there: pc" "$(cat "$(ls -td "$T"/archive/*/*/ | head -1)report.txt")" && [ $rc = 4 ] && has "phone: 1 of 1 tests cannot go there" "$out"'
rm -rf "$T/archive"; out=$($ST HEAD pc good exit3 2>&1) rc=$?
check "shared-test: this machine and the phone together: all pass" '[ $rc = 0 ] && has "3 pass" "$out" && has "$(printf "pc\tpass\tws")" "$(cat "$T"/archive/*/*/report.tsv)"'
echo 12 > "$T/holds"; rm -f "$T/held"; $ST HEAD exit3 hold --hosts phone > "$T/cut.log" 2>&1 & p=$!
wait_file "$T/held"; sleep 4; battery true 100 460; for i in $(seq 200); do grep -q "cut short" "$T/cut.log" && break; sleep 0.1; done; battery true 100 300; wait $p; rc=$?
out=$(cat "$T/cut.log"); tsv=$(cat "$(ls -td "$T"/archive/*/*/ | head -1)report.tsv")
check "shared-test: a batch cut short keeps what had finished, and the rest runs again, on the phone too" '[ $rc = 3 ] && has "cut short, 1 of its tests had finished" "$out" && has "$(printf "exit3\tpass\tphone")" "$tsv" && has "$(printf "hold\tpass\tphone")" "$tsv"'
battery true 100 460; out=$($ST HEAD pc good 2>&1) rc=$?; battery true 100 300
check "shared-test: a hot phone gets nothing, the other host takes all" '[ $rc = 0 ] && has "phone: no room" "$out" && has "2 pass" "$out"'
# every slot of the PC's held
exec 8>>"$T/archive/.lock"; flock 8; cp "$T/hosts.json" "$T/hosts.kept"
out=$($ST HEAD good --hosts phone --no-wait 2>&1) rc=$?
check "shared-test: every slot taken: a run on a phone alone waits too, with no phone_slots" '[ $rc = 2 ] && has "all 1 slots are taken" "$out"'
sed -i 's/"slots": 1,/"slots": 1, "phone_slots": [7],/' "$T/hosts.json"; cp -r "$T/build" "$T/build-s7"
sed -i "s#$T/st-src#$T/st-src-s7#g; s#$T/build/#$T/build-s7/#g; s#=$T/build\"#=$T/build-s7\"#g" "$T"/build-s7/{tests.json,build.ninja,CMakeCache.txt}
out=$($ST HEAD good --hosts phone --no-wait 2>&1) rc=$?
check "shared-test: ... and takes one of phone_slots when there is one" '[ $rc = 0 ] && has "slot 7 of the phones" "$out" && has "1 pass" "$out"'
out=$($ST HEAD good --hosts ws,phone --no-wait 2>&1) rc=$?
check "shared-test: ... a run with a PC in it does not" '[ $rc = 2 ] && has "all 1 slots are taken" "$out"'
sed -i 's/\[7\]/[1]/' "$T/hosts.json"; out=$($ST HEAD good --hosts phone 2>&1) rc=$?
check "shared-test: a phone slot that is one of the others' is refused" '[ $rc = 2 ] && has "slot numbers above" "$out"'
exec 8>&-; cp "$T/hosts.kept" "$T/hosts.json"
sed -i 's/"lanes": 2,/"lanes": 2, "device": "phone",/' "$T/hosts.json"; : > "$T/devs"
out=$($ST HEAD good --hosts phone 2>&1) rc=$?
check "shared-test: with a device's name the phone is taken shared for the copy, the batch and the clean-up" '[ $rc = 0 ] && [ "$(grep -c "^device-shared phone " "$T/devs")" = 3 ] && has "1 pass" "$out"'
bash "$REAL_LOCK" device phone bash -c "touch '$T/alone'; until [ -e '$T/alone.go' ]; do sleep 0.05; done; date +%s%N > '$T/alone.end'" & a=$!
wait_file "$T/alone"; out=$($PT probe --serial s1 --lanes 4 --mem-floor 1 --mem-start 1 --device phone --lock "$T/lock.sh")
check "probe: no lanes while somebody has the phone alone" 'has "ncpu 0" "$out" && has "alone" "$out"'
: > "$T/workers"; $ST HEAD good --hosts phone > "$T/alone.log" 2>&1 & p=$!
sleep 4; n=$(ls "$T/phone" | grep -c farm); touch "$T/alone.go"; wait $a; wait $p; rc=$?
check "shared-test: ... and nothing is copied or run there until that one ends" '[ $rc = 0 ] && [ "$n" = 0 ] && [ "$(cut -d" " -f2 "$T/workers" | sort -n | head -1)" -gt "$(cat "$T/alone.end")" ]'
sed -i 's/"adb": "s1"/"adb": "gone"/' "$T/hosts.json"; out=$($ST HEAD pc good 2>&1) rc=$?
check "shared-test: a phone that is not connected is said and left out, exit 0" '[ $rc = 0 ] && has "phone: left out, phone-tests: the phone gone is not connected" "$out"'
out=$($ST HEAD good --hosts ws,phone 2>&1) rc=$?
check "shared-test: ... and is a host error when --hosts names it" '[ $rc = 3 ] && has "HOST ERROR phone" "$out"'
echo; [ $fails = 0 ] && echo "test-phone-tests: all passed" || { echo "test-phone-tests: $fails FAILED"; exit 1; }
