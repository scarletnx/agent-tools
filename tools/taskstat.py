#!/usr/bin/env python3
"""taskstat.py PID: one line per thread of PID, "tid<TAB>comm<TAB>utime_s<TAB>stime_s", from /proc/PID/task/*/stat
(user and system CPU seconds since the thread started), after a first line "# <unix time>". Two of them taken around
a perf window give each thread's CPU time inside it, the kernel's share included (perf here samples user mode only).
Exit 0 done, 1 no such process, 2 refused (usage). Gate test tools/test-taskstat.sh."""
import os, sys, time

TICK = os.sysconf("SC_CLK_TCK")


def stat(path):
    with open(path) as f:
        s = f.read()
    # comm may hold spaces and parentheses: it ends at the last ')'
    comm = s[s.index("(") + 1 : s.rindex(")")]
    rest = s[s.rindex(")") + 2 :].split()
    # rest[0] is field 3 (state); utime and stime are fields 14 and 15
    return comm, int(rest[11]) / TICK, int(rest[12]) / TICK


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    if not sys.argv[1].isdigit():
        print(f"taskstat: PID {sys.argv[1]!r} is not a process id", file=sys.stderr)
        sys.exit(2)
    base = f"/proc/{sys.argv[1]}/task"
    try:
        tids = sorted(os.listdir(base), key=int)
    except OSError as e:
        print(f"taskstat: no process {sys.argv[1]}: {base}: {e.strerror}", file=sys.stderr)
        sys.exit(1)
    print(f"# {time.time():.3f}")
    for tid in tids:
        try:
            comm, ut, st = stat(f"{base}/{tid}/stat")
        except FileNotFoundError:  # the thread ended between the listing and the read
            continue
        print(f"{tid}\t{comm}\t{ut:.2f}\t{st:.2f}")


if __name__ == "__main__":
    main()
