#!/bin/bash
# test-dup-scan.sh: tools/dup-scan.py on a made-up tree: a copy across machines is found, the same file within one
# area is not, a small file is ignored, --only narrows, a bad argument is refused naming it. Under a second.
set -u; T=$(dirname "$0")/dup-scan.py; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT; fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "     $out"; fails=$((fails + 1)); fi; }
mkdir -p $tmp/src/sys/gba $tmp/src/sys/nds $tmp/src/sys/ps1 $tmp/src/isa/x/gen
body() { for i in $(seq 1 60); do echo "(defun $1-step-$i (cpu) (let ((a (+ (aref regs $i) 1))) (setf (aref regs $i) (logand a #xffff)) (when (> a 9) (incf (cpu-cycles cpu) $i))))"; done; }
body gba > $tmp/src/sys/gba/cpu.lisp; body nds > $tmp/src/sys/nds/cpu.lisp; body nds > $tmp/src/sys/nds/cpu2.lisp
for i in $(seq 1 60); do echo "(defun other-$i (x) (* x $i $i))"; done > $tmp/src/sys/ps1/other.lisp
echo "(defun tiny () 1)" > $tmp/src/sys/ps1/tiny.lisp; body gba > $tmp/src/isa/x/gen/cpu.lisp
out=$(python3 $T $tmp); rc=$?
check "a copy across machines is listed, with the prefix ignored" '[ $rc -eq 0 ] && grep -q "sys/gba/cpu.lisp <-> sys/nds/cpu.lisp" <<<"$out"'
check "two files of one area are not a pair" '! grep -q "sys/nds/cpu.lisp <-> sys/nds/cpu2.lisp" <<<"$out"'
check "different code and gen/ are left out" '! grep -qE "other.lisp|gen/" <<<"$out"'
out=$(python3 $T $tmp --only sys/ps1/other.lisp); check "--only narrows to its files" '[ -z "$out" ]'
# every token prefixed: the two files share 8-grams only once the prefix is read as one
named() { for i in $(seq 1 60); do echo "($1-op-$i ($1-a $1-b) ($1-c $1-d) ($1-e $1-f-$i))"; done; }
mkdir -p $tmp/src/isa/gbsm83 $tmp/src/sys/gb; named gbsm83 > $tmp/src/isa/gbsm83/ops.lisp; named gb > $tmp/src/sys/gb/ops.lisp
out=$(python3 $T $tmp --only isa/gbsm83/ops.lisp)
check "the Game Boy CPU's gbsm83- prefix is read as one" 'grep -q "isa/gbsm83/ops.lisp <-> sys/gb/ops.lisp\|sys/gb/ops.lisp <-> isa/gbsm83/ops.lisp" <<<"$out"'
out=$(python3 $T $tmp/none 2>&1); rc=$?; check "a tree without src/ is refused, named" '[ $rc -eq 2 ] && grep -q "none has no src/" <<<"$out"'
out=$(python3 $T $tmp --min-share 2 2>&1); rc=$?; check "a share outside (0, 1] is refused with its value" '[ $rc -eq 2 ] && grep -q -- "--min-share 2.0" <<<"$out"'
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
