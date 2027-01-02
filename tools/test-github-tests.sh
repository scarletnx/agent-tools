#!/bin/bash
# Gate test of tools/github-tests.py and of shared-test.py's "github" hosts, with a fake gh whose workflow is the workflow's own script, given by
# RUN_LIST (a copy of the public repository's run-list.py below when it is unset): what is sent, what is refused (a commit that is not public, this
# machine's name in the list), ctil built only when it is new, results in the JUnit form, a part that dies, a test that fails there and passes here.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/github-tests-test.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "${out:-}" | tail -15 | sed "s/^/     | /"; fails=$((fails + 1)); fi; }
has() { grep -qF -- "$1" <<<"$2"; }
CMAKE=$(command -v cmake)
export XDG_STATE_HOME=$T/state AGENT_BOARD_FILE=$T/state/board.jsonl CLAUDE_LOCK_DIR=$T/locks FAKE=$T GITHUB_TESTS_GH=$T/bin/gh GITHUB_TESTS_LOOK=0.2 GITHUB_TESTS_PUBLIC_TTL=0 GITHUB_TESTS_SHA_TTL=0
export TMPDIR=$T/tmp # run-list.py leaves its folder of outputs there, as on a machine that ends with the job
mkdir -p "$T/tmp" "$T/bin" "$T/build/tools/ctil" "$T/build/opts" "$T/xspe/tests/golden" "$T/xspe/tools/ci" "$T/xspe/tools/ctil"
R=$T/xspe
# the fake xspe: golden.cmake's outline, a ctil that says its files
cat > "$R/tests/golden.cmake" <<'S'
string(SUBSTRING "${CTIL_OPTS}" 1 -1 opts)
execute_process(COMMAND ${CTIL} ${opts} ${INPUT} OUTPUT_VARIABLE out ERROR_VARIABLE out RESULT_VARIABLE rc)
string(REPLACE "${SRC}" "<src>" text "${out}")
file(READ "${EXPECTED}" want)
if(NOT text STREQUAL want)
    file(WRITE "${BIN}/tests/golden/${GOT}.got" "${text}")
    message(FATAL_ERROR "output differs")
endif()
S
for t in good odd wrong; do echo "$t" > "$R/tests/$t.lisp"; echo "<src>/tests/$t.lisp" > "$R/tests/golden/$t.out"; done
echo other > "$R/tests/golden/wrong.out"; echo 'src/core/a.lisp' > "$R/tools/ctil/CMakeLists.txt"
# ctil says "odd" otherwise where ODD is set: a machine there that differs from this one
printf '#!/bin/bash\ngrep -q home "$1" && echo opts; for f in "${@:2}"; do echo "$f"; [ -z "${ODD:-}" ] || [[ $f != *odd* ]] || echo odd; done\n' > "$T/ctil"; chmod +x "$T/ctil"; cp "$T/ctil" "$T/build/tools/ctil/ctil"
gitc() { git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
cat > "$R/tools/ci/run-tests.py" <<'S'
import os, sys, time, types
class Refused(Exception): pass
at = types.SimpleNamespace(GATE_FIXTURES=set())
if __name__ == '__main__':
    b = sys.argv[sys.argv.index('--build') + 1]; os.path.exists(b + '/dies') and sys.exit(3); os.makedirs(b + '/Testing/run-tests', exist_ok=True)
    names = [x for x in sys.argv[1:] if not x.startswith('-') and x != b and not x.isdigit()]
    for i in range(600 if os.path.exists(b + '/slow') else 0):  # this machine is slower than GitHub's answer about the commit
        if 'graphql' in open(b + '/../gh.log').read(): time.sleep(2); break
        time.sleep(0.1)
    open(b + '/Testing/run-tests/pc.xml', 'w').write('<testsuite>%s</testsuite>' % ''.join(
        '<testcase name="%s" time="1" status="run"/>' % n if n != 'wrong' else
        '<testcase name="wrong" time="1" status="fail"><failure message="Failed"/></testcase>' for n in names))
S
gitc init -q; gitc add -A; gitc commit -qm one; SHA=$(gitc rev-parse HEAD)
printf 'CMAKE_HOME_DIRECTORY:INTERNAL=%s\nXSPE_SEARCH_CACHE:PATH=/pc/search\n' "$R" > "$T/build/CMakeCache.txt"
printf -- '--set "search-cache=/pc/search"\n--set "cal=%s/tests/good.lisp"\n' "$R" > "$T/build/opts/a.rsp"
python3 - "$T" "$R" "$CMAKE" <<'E'
import json, sys
T, R, cmake = sys.argv[1:]
def t(name, **p):
    return {'name': name, 'properties': [{'name': k, 'value': v} for k, v in p.items()], 'command': [cmake, '-DCTIL=%s/build/tools/ctil/ctil' % T,
        '-DCTIL_OPTS=@%s/build/opts/a.rsp' % T, '-DMODE=--eval', '-DINPUT=%s/tests/%s.lisp' % (R, name), '-DEXPECTED=%s/tests/golden/%s.out' % (R, name),
        '-DGOT=%s.out' % name, '-DSRC=' + R, '-DBIN=%s/build' % T, '-P', R + '/tests/golden.cmake']}
def pc(name, **p):  # a test that needs a build tree
    return {'name': name, 'command': ['/bin/true'], 'properties': [{'name': k, 'value': v} for k, v in p.items()]}
json.dump({'tests': [t('good'), t('odd'), t('wrong'), pc('pc'), pc('card_hw', RUN_SERIAL=True), pc('screen', RUN_SERIAL=True), pc('nodevice'),
    pc('make', FIXTURES_SETUP=['fix']), pc('use1', FIXTURES_REQUIRED=['fix']), pc('use2', FIXTURES_REQUIRED=['fix'])]}, open(T + '/build/tests.json', 'w'))
E
printf '#!/bin/sh\ncat "$2/tests.json"\n' > "$T/bin/ctest"
cat > "$T/run-list.py" <<'S'
#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""run-list.py --part K --out FILE [--src DIR] [--ctil BIN]: part K of $LIST, golden tests of the xspe tree DIR (here) with BIN (ctil-bin/ctil).

$LIST is base64 of xz of json: {"files": [path...], "tests": {name: [options, mode, ranges, expected, got, seconds, wide]}, "parts": [[N...]...]}, the
Nth of the tests (or its name).
Paths are the tree's own; "@S@" in an option is the tree. RANGES are [first, last] of "files": what ctil reads, in order. Each test is what xspe
registers: `cmake -DCTIL=... -P tests/golden.cmake`, which compares. As many at once as there are CPUs; a WIDE one (a search over ctil's workers)
first and alone, with a worker for each CPU.

FILE: {"cpu": model, "cpus": N, "tests": {name: [pass|fail|timeout, seconds, words, output]}}; words and output (what ctil said, when it is not
the golden's) only for a test that did not pass. Exit 0 when every test ran, whatever became of it: the caller judges."""
import argparse, base64, concurrent.futures, difflib, json, lzma, os, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument('--part', type=int, required=True)
ap.add_argument('--out', required=True)
ap.add_argument('--src', default=os.getcwd())
ap.add_argument('--ctil', default='ctil-bin/ctil')
a = ap.parse_args()
src, ctil, n = os.path.abspath(a.src), os.path.abspath(a.ctil), os.cpu_count()
job = json.loads(lzma.decompress(base64.b64decode(os.environ['LIST'])))
every = list(job['tests'])
names = [every[i] if isinstance(i, int) else i for i in job['parts'][a.part]]
BIN = tempfile.mkdtemp(prefix='golden-')
os.makedirs(os.path.join(BIN, 'tests', 'golden'))


def one(name):
    opts, mode, ranges, expected, got, seconds, wide = job['tests'][name]
    out, skip = [], False
    for w in opts:
        out.append(str(n) if skip and wide else w.replace('@S@', src))  # any other test's own count is part of what it tests
        skip = w == '--workers'
    rsp = os.path.join(BIN, name + '.opts')
    with open(rsp, 'w') as f:
        f.writelines('"%s"\n' % w.replace('"', '"\'"\'"') for w in out)
    files = [os.path.join(src, job['files'][i]) for x, y in ranges for i in range(x, y + 1)]
    want = os.path.join(src, expected)
    cmd = ['cmake', '-DCTIL=' + ctil, '-DRUN_CACHE=OFF', '-DCTIL_OPTS=@' + rsp, '-DMODE=' + mode, '-DINPUT=' + ';'.join(files),
           '-DEXPECTED=' + want, '-DGOT=' + got, '-DACCEPT=OFF', '-DSRC=' + src, '-DBIN=' + BIN, '-P', os.path.join(src, 'tests/golden.cmake')]
    t = time.time()
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, errors='replace', timeout=seconds, cwd=BIN)
    except subprocess.TimeoutExpired:
        return name, ['timeout', time.time() - t, 'past %d s' % seconds, '']
    if r.returncode == 0:
        return name, ['pass', time.time() - t, '', '']
    said = os.path.join(BIN, 'tests', 'golden', got + '.got')
    said = open(said, errors='replace').read() if os.path.isfile(said) else ''
    gold = open(want, errors='replace').read() if os.path.isfile(want) else ''
    diff = ''.join(list(difflib.unified_diff(gold.splitlines(True), said.splitlines(True), 'golden', 'github', n=0))[:60]) if said else ''
    return name, ['fail', time.time() - t, diff + (r.stdout + r.stderr)[-3000:], said[:400000]]


res = {}
wide = [x for x in names if job['tests'][x][6]]
for lanes, group in ((1, wide), (n, [x for x in names if x not in wide])):
    with concurrent.futures.ThreadPoolExecutor(lanes) as ex:
        for name, r in ex.map(one, group):
            res[name] = r
            print('%-7s %8.2f s  %s' % (r[0], r[1], name), flush=True)
            if r[0] != 'pass':
                print('\n'.join('    ' + l for l in r[2].splitlines()[:30]), flush=True)
cpu = next((l.split(':', 1)[1].strip() for l in open('/proc/cpuinfo') if l.startswith('model name')), '?')
json.dump({'cpu': cpu, 'cpus': n, 'tests': res}, open(a.out, 'w'))
bad = [x for x in res if res[x][0] != 'pass']
line = 'part %d: %d tests, %d pass, %d not%s; %s' % (a.part, len(res), len(res) - len(bad), len(bad), (': ' + ' '.join(bad)) if bad else '', cpu)
print(line)
if os.environ.get('GITHUB_STEP_SUMMARY'):
    open(os.environ['GITHUB_STEP_SUMMARY'], 'a').write(line + '\n')
sys.exit(0)
S
[ -z "${RUN_LIST:-}" ] || cp "$RUN_LIST" "$T/run-list.py"
# the fake gh: a dispatch runs the parts at once; a look says what became of them
cat > "$T/bin/gh" <<'S'
#!/usr/bin/env python3
import json, os, re, shutil, subprocess, sys, time
F, a = os.environ['FAKE'], sys.argv[1:]
open(F + '/gh.log', 'a').write(' '.join(a[:3]) + '\n')
if os.path.exists(F + '/limit') and a[:2] != ['api', 'graphql']:  # the requests are used up: `api -i` says until when, then they are back
    if a[:2] == ['api', '-i']:
        print('HTTP/2.0 403 Forbidden\r\nX-Ratelimit-Remaining: 0\r\nX-Ratelimit-Reset: %d\r\n' % (time.time() + 3)); os.unlink(F + '/limit')
    sys.exit('HTTP 403: API rate limit exceeded for user ID 1. If you reach out to GitHub Support, ...')
if a[:3] == ['workflow', 'run', 'tree.yml']: sys.exit(1 if os.path.exists(F + '/notree') else 0)
elif a[0] == 'api' and '/tree.yml/runs' in a[1]:
    print(json.dumps({'workflow_runs': [{'created_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(time.time() - 3600 * float(os.environ['BEGAN'])))}] if os.environ.get('BEGAN') else []}))
elif a[0] == 'api' and '/machines.yml/runs' in a[1]:  # land: "N TITLE": a landing's check, whose parts have their machines from look N on
    if os.path.exists(F + '/noland'): sys.exit('HTTP 502')
    t = open(F + '/land').read().split(' ', 1)[1].strip() if os.path.exists(F + '/land') else ''
    print(json.dumps({'workflow_runs': [{'status': 'completed', 'display_title': 'machines: main (land 1)', 'html_url': 'https://github.com/o/r/actions/runs/87'}] +
                                       ([{'status': 'in_progress', 'display_title': t, 'html_url': 'https://github.com/o/r/actions/runs/88'}] if t else [])}))
elif a[:2] == ['workflow', 'run']:
    d = json.load(sys.stdin); json.dump(d, open(F + '/sent.json', 'w')); os.makedirs(F + '/results', exist_ok=True)
    for f in os.listdir(F + '/results'): os.unlink(F + '/results/' + f)
    for k in json.loads(d['parts']):
        if os.path.exists(F + '/dies') and k == 0: continue
        subprocess.run([sys.executable, F + '/run-list.py', '--part', str(k), '--out', '%s/results/result-%d.json' % (F, k), '--src', F + '/xspe', '--ctil', F + '/ctil'],
                       env=dict(os.environ, LIST=d['list'], ODD='1'), stdout=subprocess.DEVNULL, check=True)
    import base64, lzma
    tree = json.loads(lzma.decompress(base64.b64decode(d['list'])))['tree']  # run-tree.py's part: every test passes, but one that finds no device
    for k in json.loads(d['trees']):
        json.dump({'cpu': 'x', 'cpus': 4, 'tests': {n: ['skip', 0.1, 'no device', ''] if n == 'nodevice' else ['pass', 0.1, '', ''] for n in tree['parts'][k]}},
                  open(F + '/results/result-tree-%d.json' % k, 'w'))
    print('https://github.com/o/r/actions/runs/77')
elif a[:2] == ['api', 'graphql'] and any(x.endswith('/runs/88') for x in a):
    n, t = open(F + '/land').read().split(' ', 1); open(F + '/land', 'w').write('%d %s' % (int(n) - 1, t))
    parts = [('machines (ctil)', 'COMPLETED')] + ([] if int(n) > 1 else [('machines (rec)', 'QUEUED' if int(n) == 1 else 'IN_PROGRESS')])
    print(json.dumps({'data': {'resource': {'checkSuite': {'status': 'IN_PROGRESS', 'conclusion': None, 'checkRuns': {'nodes': [
        {'name': p, 'status': s, 'conclusion': None} for p, s in parts]}}}}}))
elif a[:2] == ['api', 'graphql']:
    q = ' '.join(a)
    if 'object(oid' in q:
        rules, private = '# a comment\n.*_hw needs a card\n', os.path.exists(F + '/private')
        if os.path.exists(F + '/later'):  # "N RULE": from the second look on (after list), when a round is on its way, the list has RULE too, or the commit is gone
            n, more = open(F + '/later').read().split(' ', 1); open(F + '/later', 'w').write('%d %s' % (int(n) + 1, more))
            if int(n) >= 1: rules, private = rules + more, more.startswith('gone')
        print(json.dumps({'data': {'repository': {'object': None if private else {'oid': 'x'}}, 'there': {'object': None if os.environ.get('NORULES') else {'text': rules}}}}))
    elif 'r0:resource' in q:
        aliases = re.findall(r'(r\d+):resource', q)
        suite = {'status': 'COMPLETED', 'conclusion': 'FAILURE' if os.path.exists(F + '/dies') else 'SUCCESS',
                 'checkRuns': {'nodes': [{'name': 'part (0)', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}]}}
        print(json.dumps({'data': {al: {'checkSuite': suite} for al in aliases}}))
    elif os.path.exists(F + '/hang'): print(json.dumps({'data': {'resource': {'checkSuite': {'status': 'QUEUED', 'conclusion': None, 'checkRuns': {'nodes': []}}}}}))
    elif os.path.exists(F + '/half'):  # two machines: one done at the first look, the other once "done" stands in the file
        both = open(F + '/half').read().strip() == 'done'
        print(json.dumps({'data': {'resource': {'checkSuite': {'status': 'IN_PROGRESS', 'conclusion': None, 'checkRuns': {'nodes': [
            {'name': 'part (0)', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'},
            {'name': 'tree (0)', 'status': 'COMPLETED' if both else 'IN_PROGRESS', 'conclusion': 'SUCCESS' if both else None}]}}}}}))
    elif os.path.exists(F + '/busy'): print(json.dumps({'data': {'resource': {'checkSuite': {'status': 'IN_PROGRESS', 'conclusion': None, 'checkRuns': {'nodes': [
        {'name': 'part (0)', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}, {'name': 'results', 'status': 'QUEUED', 'conclusion': None}]}}}}}))
    else: print(json.dumps({'data': {'resource': {'checkSuite': {'status': 'COMPLETED', 'conclusion': 'FAILURE' if os.path.exists(F + '/dies') else 'SUCCESS',
                                                                'checkRuns': {'nodes': [{'name': 'part (0)', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}]}}}}}))
elif a[:2] == ['run', 'download']: shutil.copytree(F + '/results', a[a.index('-D') + 1], dirs_exist_ok=True)
S
chmod +x "$T/bin/"*; export PATH=$T/bin:$PATH
GT="python3 -I $TOOLS/github-tests.py"; RUN="$GT run --build $T/build --repo o/r --out $T/out"
out=$($GT prepare --build $T/build --repo o/r 2>&1); rc=$?
check "prepare: a public commit, every test but those that the repository's list names, with the reason" '[ $rc = 0 ] &&
    [ "$(sed "1,/@@NAMES/d" <<<"$out" | tr "\n" " ")" = "good make nodevice odd pc screen use1 use2 wrong " ] && has "@@NOT card_hw needs a card" "$out"'
out=$(NORULES=1 $GT prepare --build $T/build --repo o/r 2>&1); rc=$?
check "prepare: a repository without that list is an error, not taken for one that runs all" '[ $rc = 3 ] && has "has no file tests-not-there" "$out"'
touch "$T/private"; out=$($GT prepare --build $T/build --repo o/r 2>&1); rc=$?; out2=$($RUN good 2>&1); rm "$T/private"
check "a commit that is not public is refused, with a word; nothing is sent" '[ $rc = 2 ] && has "push it first" "$out" && has "push it first" "$out2" && [ ! -e "$T/sent.json" ]'
out=$($RUN good wrong 2>&1); rc=$?
check "run: one passes, one fails: exit 1" '[ $rc = 1 ] && has "1 passed, 1 did not: wrong" "$out"'
check "run: the JUnit file has the difference, got/ the output" 'has "+&lt;src&gt;/tests/wrong.lisp" "$(cat "$T/out/github.xml")" && [ -s "$T/out/got/wrong.github" ]'
check "run: a new ctil is built there first" 'grep -q "\"ctil\": \"build\"" "$T/sent.json"'
python3 - "$T" "$SHA" <<'E'
import base64, json, lzma, sys
d = json.load(open(sys.argv[1] + '/sent.json')); t = lzma.decompress(base64.b64decode(d['list'])).decode()
assert d['sha'] == sys.argv[2] and '@S@/tests/good.lisp' in t and sys.argv[1] not in json.dumps(d) + t and 'search' not in t, t
E
rc=$?; check "run: what is sent has the commit whole, no folder of this machine, no cache" '[ $rc = 0 ]'
out=$($RUN good 2>&1); rc=$?
check "run: the same ctil is not built again" '[ $rc = 0 ] && has "ctil kept there" "$out" && grep -q "\"ctil\": \"kept\"" "$T/sent.json"'
check "run: one request to start, one for the results" '[ "$(grep -c "^workflow run" "$T/gh.log")" = 2 ] && [ "$(grep -c "^run download" "$T/gh.log")" = 2 ] && ! grep -q "^run view\|^run list" "$T/gh.log"'
touch "$T/busy"; out=$(timeout 60 $RUN good 2>&1); rc=$?; rm "$T/busy"
check "run: every part is done, and the job that only collects them waits for a machine: its results are there" '[ $rc = 0 ] && has "1 passed, 0 did not" "$out"'
rm "$T/sent.json"; printf -- '--set "who=%s"\n' "$(id -un)-secret" > "$T/build/opts/a.rsp"; out=$($RUN good 2>&1); rc=$?
check "run: a test with this machine's user in its options is left out, said, and with nothing else to run nothing is sent" '[ $rc = 1 ] &&
    has "good is left out: it names this machine" "$out" && [ ! -e "$T/sent.json" ] && grep -q "name=\"good\"[^>]*status=\"notrun\"" "$T/out/github.xml"'
out=$($RUN good pc 2>&1); rc=$?
sent() { python3 -c "import base64, json, lzma; print(lzma.decompress(base64.b64decode(json.load(open('$T/sent.json'))['list'])).decode())"; }
check "run: ... and what is sent for the others does not have it" '[ $rc = 1 ] && has "1 passed, 0 did not, 1 did not run: good" "$out" && ! has "$(id -un)" "$(sent)" && has pc "$(sent)"'
printf -- '--set "search-cache=/pc/search"\n' > "$T/build/opts/a.rsp"
out=$($RUN good pc screen nodevice use1 use2 2>&1); rc=$?
check "run: tests that need a build tree go in parts of their own, beside the others, for the tree's machine" '[ $rc = 1 ] && has "1 tests with ctil alone in 1 parts" "$out" &&
    has "5 in a build tree in 1 parts" "$out" && grep -q "\"machine\": \"ps3\"" "$T/sent.json" && grep -q "\"trees\": \"\[0\]\"" "$T/sent.json"'
TM=$T/state/github-tests/times.json; [ "$(python3 -c "import json; print(json.load(open('$TM'))['pc'])")" = 0.1 ] && echo '{"pc": 900, "screen": 900}' > "$TM"; out2=$($RUN pc screen nodevice 2>&1)
check "run: the seconds that a test took there are kept, and deal the parts of the next run" 'has "3 in a build tree in 3 parts" "$out2" && ! grep -q 900 "$TM"'
check "run: one that finds no device there has not run: no pass, and said" 'has "5 passed, 0 did not, 1 did not run: nodevice" "$out" && grep -q "name=\"nodevice\"[^>]*status=\"notrun\"" "$T/out/github.xml"'
out=$($RUN card_hw good nosuch 2>&1); rc=$?; rm "$TM"
check "run: one that the repository's list names, or that the tree lacks, is left out by name with the reason, and the others run" '[ $rc = 1 ] &&
    has "card_hw is left out: needs a card" "$out" && has "nosuch is left out: the tree has no such test" "$out" && has "1 passed, 0 did not, 2 did not run: card_hw nosuch" "$out" &&
    ! has card_hw "$(sent)" && has "needs a card" "$(cat "$T/out/github.xml")"'
out=$(python3 -I - "$TOOLS" <<'E'
import importlib.util, sys
s = importlib.util.spec_from_file_location('g', sys.argv[1] + '/github-tests.py'); sys.dont_write_bytecode = True; g = importlib.util.module_from_spec(s); s.loader.exec_module(g)
t = lambda **p: {'properties': [{'name': k, 'value': v} for k, v in p.items()]}
tests = {'make': t(FIXTURES_SETUP=['f']), 'a': t(FIXTURES_REQUIRED=['f']), 'b': t(FIXTURES_REQUIRED=['f']), 'c': t(FIXTURES_REQUIRED=['xspe_ctest_scope']),
         'd': t(FIXTURES_REQUIRED=['xspe_ctest_scope']), 'xspe': t(FIXTURES_SETUP=['xspe_ctest_scope'])}
print(sorted(''.join(sorted(p)) for p in g.deal_trees(list('abcd'), tests, {n: 5000 for n in tests}, 10)),
      [''.join(sorted(p)) for p in g.deal_trees(list('abcd'), tests, {n: 5 for n in tests}, 10)])
E
)
check "the tests of one fixture stay in one part, the gate's fixture holds nothing together, little work is one part" 'has "ab" "$out" && [ "$(tr -d "\047 " <<<"$out")" = "[ab,c,d][abcd]" ]'
touch "$T/dies"; out=$(echo '{"good": 900, "wrong": 1}' > "$T/w.json"; $RUN --weights "$T/w.json" good wrong 2>&1); rc=$?; rm "$T/dies"
check "run: a part that died: exit 3, the others' results kept" '[ $rc = 3 ] && has "1 of 2 tests have no result" "$out" && has "\"wrong\"" "$(cat "$T/out/github.xml")"'
out=$($GT watch https://github.com/o/r/actions/runs/77 2>&1); rc=$?
check "watch: the run's end, by looks alone" '[ $rc = 0 ] && [ "$out" = "completed success" ]'
asked() { : > "$T/gh.log"; out=$(BEGAN=$1 $RUN "$2" 2>&1); rc=$?; [ "$(grep -c "^workflow run tree.yml" "$T/gh.log")" = "$3" ]; }
check "run: with tests for a build tree, main's kept build is asked for when the last is old or there is none, and only then" 'asked 1 pc 0 && ! has "kept build" "$out" &&
    asked 3 pc 1 && has "kept build was begun 3 h ago; asked for a new one" "$out" && asked "" pc 1 && has "was never made" "$out" && asked 3 good 0'
touch "$T/notree"; asked 3 pc 1; rm "$T/notree"
check "run: ... and when that cannot be asked for, it is said, and the round goes on" '[ $rc = 0 ] && has "none was asked for" "$out" && has "1 passed, 0 did not" "$out"'

way() { : > "$T/gh.log"; echo "$1" > "$T/land"; out=$(GITHUB_TESTS_WAY=$2 $RUN good 2>&1); rc=$?; left=$(cut -d' ' -f1 "$T/land"); rm "$T/land"; }
way "2 machines: main (land 7 8)" 60
check "run: a landing's check that has not all its machines goes first: with one part named, with one in line, then the round goes" '[ $rc = 0 ] && [ "$left" = -1 ] &&
    [ "$(grep -c "(land 7 8) waits for machines and goes first" <<<"$out")" = 1 ] && has "the landing has its machines after" "$out" && has "1 passed, 0 did not" "$out" &&
    [ "$(grep -n "^workflow run tests.yml" "$T/gh.log" | cut -d: -f1)" -gt "$(grep -n "machines.yml/runs" "$T/gh.log" | tail -1 | cut -d: -f1)" ]'
way "0 machines: main (land 7 8)" 60
check "run: ... one that has them holds nobody, and neither does a check that is no landing" '[ $rc = 0 ] && [ "$left" = -1 ] && ! has "goes first" "$out" && way "9 machines: a branch" 60 &&
    [ $rc = 0 ] && [ "$left" = 9 ] && ! has "goes first" "$out"'
way "999 machines: main (land 7 8)" 1
check "run: ... it is waited for GITHUB_TESTS_WAY seconds at most, and that is said" '[ $rc = 0 ] && has "still waits after" "$out" && has "(GITHUB_TESTS_WAY=1)" "$out" && has "1 passed, 0 did not" "$out"'
touch "$T/noland"; out=$($RUN good 2>&1); rc=$?; rm "$T/noland"
check "run: ... and when GitHub does not say, the round goes, said" '[ $rc = 0 ] && has "whether a landing waits for machines is not known" "$out" && has "1 passed, 0 did not" "$out"'

# a round that is called off (another host gave its results) is cancelled on GitHub
: > "$T/gh.log"; touch "$T/hang"; $RUN good > "$T/off.log" 2>&1 & off=$!
for _ in $(seq 100); do grep -q "actions/runs/" "$T/off.log" && break; sleep 0.1; done; sleep 0.5; kill -TERM $off; wait $off; rc=$?; rm "$T/hang"; out=$(cat "$T/off.log")
check "run: stopped with SIGTERM, its run is cancelled there, exit 143" '[ $rc = 143 ] && grep -q "^run cancel " "$T/gh.log" && has "cancelled" "$out"'
mkdir -p "$T/out/got"; echo old > "$T/out/got/old.github"; : > "$T/gh.log"; touch "$T/limit"; out=$($RUN good 2>&1); rc=$?
check "run: the account's requests are used up: exit 4 and until when, asked for once, and no older output is left" \
    '[ $rc = 4 ] && [[ $(tail -1 <<<"$out") =~ ^@@LATER\ [0-9]+$ ]] && [ "$(grep -c "^workflow run" "$T/gh.log")" = 0 ] && [ "$(grep -c "machines.yml/runs" "$T/gh.log")" = 1 ] && [ ! -e "$T/out/got/old.github" ]'

# ---- shared-test.py
cat > "$T/bin/cmake" <<S
#!/bin/bash
case "\$*" in *-B*) echo "-- Build files have been written" ;; *) exec $CMAKE "\$@" ;; esac
S
printf '#!/bin/sh\ncase $1 in line) echo "cpu free | builds 1/10 | gpu free" ;; build) shift; exec "$@" ;; esac\n' > "$T/lock.sh"; chmod +x "$T/bin/cmake" "$T/lock.sh"
sed -i "s#^CMAKE_HOME.*#CMAKE_HOME_DIRECTORY:INTERNAL=$T/st-src#" "$T/build/CMakeCache.txt"; sed -i "s#$R#$T/st-src#g" "$T/build/tests.json"
echo "0.00 0.00 0.00 1/100 1" > "$T/loadavg"
echo "{\"archive\": \"$T/archive\", \"cost_data\": [], \"slots\": 1, \"hosts\": {
 \"ws\": {\"repo\": \"$R\", \"src\": \"$T/st-src\", \"build\": \"$T/build\", \"cap\": 4, \"lock\": \"$T/lock.sh\"},
 \"gh\": {\"github\": \"o/r\", \"jobs\": 2, \"build\": \"$T/gh-out\", \"speed\": 1.0}}}" > "$T/hosts.json"
ST="env SHARED_TEST_HOSTS=$T/hosts.json SHARED_TEST_LOADAVG=$T/loadavg python3 -I $TOOLS/shared-test.py"
tsv() { cat "$(ls -td "$T"/archive/*/*/ | head -1)report.tsv"; }
out=$($ST HEAD good --hosts gh 2>&1); rc=$?
check "shared-test: GitHub alone runs what it can" '[ $rc = 0 ] && has "$(printf "good\tpass\tgh")" "$(tsv)"'
check "shared-test: all ran and passed: GREEN on the second line and the last" '[[ $(tail -1 <<<"$out") == *"GREEN: 1 of 1 tests ran, 0 failed" ]] && sed -n 2p "$(ls -td "$T"/archive/*/*/ | head -1)report.txt" | grep -q "^GREEN"'
out=$($ST HEAD good card_hw --hosts gh 2>&1); rc=$?
check "shared-test: at the start it says which tests cannot go to GitHub, and why" 'has "gh: 1 of 2 tests cannot go there" "$out" && has "1  needs a card: card_hw" "$out" &&
    [ "$(grep -n "cannot go there" <<<"$out" | cut -d: -f1)" -lt "$(grep -n "gh b1" <<<"$out" | head -1 | cut -d: -f1)" ]'
check "shared-test: a run of which a part did not run is not green, exit 1" '[ $rc = 1 ] && [[ $(tail -1 <<<"$out") == *"NOT PROVED: 1 of 2 tests ran, 0 failed; 1 DID NOT RUN"* ]] && ! has GREEN "$out"'
out=$($ST HEAD screen nodevice good --hosts gh 2>&1); rc=$?
check "shared-test: a RUN_SERIAL test goes to GitHub in the same batch; one that skips itself there has not run" '[ $rc = 1 ] && has "$(printf "screen\tpass\tgh")" "$(tsv)" &&
    has "$(printf "nodevice\tnotrun\tgh")" "$(tsv)" && has "NOT PROVED: 2 of 3" "$out" && has " 1 batches,    3 tests" "$out"'
block() { sed -n '/^did not run, /,$p' <<<"$out"; }
sed -i 's/"jobs": 2,/"jobs": 2, "most": 1,/' "$T/hosts.json"; echo '0 (odd|pc) needs a cycle count' > "$T/later"; out=$($ST HEAD good odd pc --hosts gh 2>&1); rc=$?
check "shared-test: tests that the repository's list takes out while a round is on its way are left out by name; the rest of three batches runs, no strike, exit 1" \
    '[ $rc = 1 ] && has "$(printf "good\tpass\tgh")" "$(tsv)" && ! has "HOST ERROR" "$out" && ! has DEAD "$out" && has "did not run, 2 of 3:" "$out" &&
    has "2  needs a cycle count: odd pc" "$(block)" && [[ $(tail -1 <<<"$out") == *"NOT PROVED: 1 of 3 tests ran, 0 failed; 2 DID NOT RUN"* ]]'
echo '0 gone' > "$T/later"; out=$($ST HEAD good odd wrong --hosts gh 2>&1); rc=$?; rm "$T/later"; sed -i 's/ "most": 1,//' "$T/hosts.json"
check "shared-test: a batch that is refused whole counts no strike either, and the last lines say why" '[ $rc = 4 ] && ! has DEAD "$out" && ! has "HOST ERROR" "$out" &&
    [ "$(grep -c "gh b[123]: refused" <<<"$out")" = 3 ] && has "did not run, 3 of 3:" "$out" && has "push it first" "$(block)" && has "good odd wrong" "$(block)"'
out=$($ST HEAD card_hw --hosts gh 2>&1); rc=$?
check "shared-test: nothing ran at all: exit 4, said" '[ $rc = 4 ] && [[ $(tail -1 <<<"$out") == *"NOTHING RAN: not one of 1 tests"* ]]'
out=$($ST HEAD odd --hosts gh 2>&1); rc=$?
check "shared-test: the output that is not the golden's is kept with the report" 'grep -q "^odd" "$(ls -td "$T"/archive/*/*/ | head -1)got/gh/odd.github"'
check "shared-test: with no host of ours, a failure there is a failure" '[ $rc = 1 ] && has "$(printf "odd\tfail\tgh")" "$(tsv)"'
: > "$T/gh.log"; touch "$T/limit"; out=$($ST HEAD good --hosts gh 2>&1); rc=$?
check "shared-test: GitHub alone, its requests used up: it waits till they are back, then runs, with no error" \
    '[ $rc = 0 ] && has "GitHub takes no request till" "$out" && ! has "HOST ERROR" "$out" && [ "$(grep -c "^workflow run" "$T/gh.log")" = 1 ]'
: > "$T/gh.log"; touch "$T/private" "$T/build/slow"; out=$($ST HEAD good 2>&1); rc=$?; rm "$T/private" "$T/build/slow"
check "shared-test: a commit that is not on GitHub leaves GitHub out, said, and is no error" '[ $rc = 0 ] && has "gh: left out, ${SHA:0:10} is not on GitHub" "$out" && has "$(printf "good\tpass\tws")" "$(tsv)"'
touch "$T/dies"; sed -i 's/"jobs": 2,/"jobs": 2, "most": 1,/' "$T/hosts.json"; out=$($ST HEAD good odd wrong --hosts gh 2>&1); rc=$?
rm "$T/dies"; sed -i 's/ "most": 1,//' "$T/hosts.json"
check "shared-test: when no host is left, the tests that no batch had yet are counted too" '[ $rc = 4 ] && has "3 tests, 3 notrun" "$out"'
sed -i 's/"cap": 4/"cap": 4, "speed": 0.01/' "$T/hosts.json"; echo "99.00 0.00 0.00 99/100 1" > "$T/loadavg"
late() { # the machine here is full until GitHub has been asked
    : > "$T/gh.log"; echo "99.00 0.00 0.00 99/100 1" > "$T/loadavg"
    ( for _ in $(seq 600); do grep -q "^workflow run" "$T/gh.log" && break; sleep 0.1; done; echo "0.00 0.00 0.00 1/100 1" > "$T/loadavg" ) &
}
late
out=$($ST HEAD odd wrong good 2>&1); rc=$?; wait
check "shared-test: what fails on GitHub runs again here; one that passes here is said, with its output there, exit 1" '[ $rc = 1 ] && has "did not pass on GitHub and pass here (1)" "$out" && has "+odd" "$out" && has "$(printf "odd\tpass\tws")" "$(tsv)" && has "$(printf "wrong\tfail\tws")" "$(tsv)"'
echo '0 pc needs a cycle count' > "$T/later"; late; out=$($ST HEAD good pc 2>&1); rc=$?; echo "workflow run" >> "$T/gh.log"; wait; rm "$T/later"
check "shared-test: one that GitHub left out and that passes here has passed: exit 0" '[ $rc = 0 ] && has "pc did not pass there, back to the queue" "$out" && has "$(printf "pc\tpass\tws")" "$(tsv)" && ! has "pass here" "$out"'
touch "$T/build/dies"; sleep 1; late; out=$($ST HEAD odd 2>&1); rc=$?; wait; rm "$T/build/dies"
check "shared-test: one that failed on GitHub and could not run again here is said, not taken for settled" '[ $rc != 0 ] && has "did not run here (1), so whether they pass here is not known: odd" "$out"'
sed -i 's/"jobs": 2,/"jobs": 2, "min_work": 500,/' "$T/hosts.json"; : > "$T/gh.log"; out=$($ST HEAD good 2>&1); rc=$?
check "shared-test: min_work: little work stays here while there is room" '[ $rc = 0 ] && ! grep -q "^workflow run" "$T/gh.log" && has "$(printf "good\tpass\tws")" "$(tsv)"'

# ---- caching, adaptive backoff, and batched multi-slot GraphQL polling
sed -i 's/ "min_work": 500,//' "$T/hosts.json"
rm -f "$T/state/github-tests/public.json" "$T/state/github-tests/watch.json"
: > "$T/gh.log"
out=$(GITHUB_TESTS_PUBLIC_TTL=600 GITHUB_TESTS_SHA_TTL=604800 bash -c "$GT list --build $T/build --repo o/r >/dev/null && $GT prepare --build $T/build --repo o/r >/dev/null && $RUN good" 2>&1); rc=$?
gql_pub=$(grep -c "^api graphql" "$T/gh.log")
check "public() cache: list + prepare + run reuse cached SHA and tests-not-there (1 public + 1 watch = 2 graphql calls)" '[ $rc = 0 ] && [ "$gql_pub" = 2 ]'
rm -f "$T/state/github-tests/public.json"; touch "$T/private"
out=$(GITHUB_TESTS_PUBLIC_TTL=600 GITHUB_TESTS_SHA_TTL=604800 $GT list --build $T/build --repo o/r 2>&1); rc1=$?; rm "$T/private"
out2=$(GITHUB_TESTS_PUBLIC_TTL=600 GITHUB_TESTS_SHA_TTL=604800 $GT list --build $T/build --repo o/r 2>&1); rc2=$?
check "public() cache: negative (unpushed commit) is never cached" '[ $rc1 = 2 ] && [ $rc2 = 0 ]'
: > "$T/gh.log"
out=$(python3 -I - "$TOOLS" "$T" <<'E'
import importlib.util, os, sys, time
os.environ['GITHUB_TESTS_LOOK'] = '30'
s = importlib.util.spec_from_file_location('g', sys.argv[1] + '/github-tests.py'); sys.dont_write_bytecode = True; g = importlib.util.module_from_spec(s); s.loader.exec_module(g)
sched = [g.poll_interval(i) for i in range(1, 10)]
assert sched == [30, 30, 30, 45, 45, 45, 45, 60, 60], sched
u1, u2 = 'https://github.com/o/r/actions/runs/101', 'https://github.com/o/r/actions/runs/102'
with g.watch_state() as d:
    d['active'][u1] = {'pid': os.getpid(), 'at': time.time()}
    d['active'][u2] = {'pid': os.getpid(), 'at': time.time()}
r1 = g.look_shared(u1, 30.0)
r2 = g.look_shared(u2, 30.0)
assert r1[0] == 'completed' and r2[0] == 'completed', (r1, r2)
print('batched-ok')
E
)
check "poll_interval backoff (30->45->60s) and batched multi-slot GraphQL (1 call for 2 runs)" 'has "batched-ok" "$out" && [ "$(grep -c "^api graphql" "$T/gh.log")" = 1 ]'
: > "$T/gh.log"; rm -f "$T/state/github-tests/public.json"
out=$($ST HEAD good --hosts gh 2>&1); rc=$?
check "shared-test: skips redundant prepare() for github host (no double list+prepare)" '[ $rc = 0 ] && [ ! -e "$(ls -td "$T"/archive/*/*/ | head -1)logs/gh-prepare.log" ]'
# two machines, one done: the register says 8 lanes, then 4 while the other works
echo "pc 1 900" > "$T/cost"; sed -i "s#\"cost_data\": \[\]#\"cost_data\": [\"$T/cost\"]#" "$T/hosts.json"  # work for two
touch "$T/half"; python3 -I - "$T" > "$T/held" <<'E' &
import glob, json, sys, time
T, seen = sys.argv[1], []
for _ in range(1200):
    for f in glob.glob(T + '/archive/.slot-*.json'):
        with open(f) as s:
            n = (json.load(s).get('hosts') or {}).get('gh', 0)
        if n and seen[-1:] != [n]:
            seen.append(n)
    if seen[-1:] == [4]:
        break
    time.sleep(0.05)
with open(T + '/half', 'w') as s:
    s.write('done')
print(*seen)
E
out=$(SHARED_TEST_POLL=0.2 $ST HEAD good pc --hosts gh 2>&1); rc=$?; wait; rm "$T/half"
check "shared-test: the lanes of a machine that is done go back while the other still works" '[ $rc = 0 ] && [ "$(cat "$T/held")" = "8 4" ]'
echo; [ $fails = 0 ] && echo "test-github-tests: all passed" || { echo "test-github-tests: $fails FAILED"; exit 1; }
