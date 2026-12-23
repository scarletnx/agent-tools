#!/usr/bin/env python3
"""AogoWimsy for agy: Aogo's bot (its env file, AOGOWIMSY_ keys, /aogo, drawn emojis, state) served to an Antigravity
`agy` session instead of Claude Code, for when Aogo's session runs in agy.

    aogowimsy_agy.py [--env FILE]   FILE: ~/.config/aogowimsy/aogowimsy.env when not given; mode 600 or stricter
    aogowimsy_agy.py --listen       what this session's server has for it, then it ends (agy wakes on a command's end)
    aogowimsy_agy.py --peek         non-blocking JSON snapshot of this session's relay listeners and backlog
    aogowimsy_agy.py --hook         agy lifecycle hook helper (SessionStart, PreInvocation, Stop)

aogowimsy.py's AOGO identity with GENA's client side: no claude/channel, any client but Claude Code, once-delivery
relay, agy's statusline.json pacing. Do not run it beside a Claude Code AogoWimsy that serves the same work; one
session speaks as Aogo at a time. A fix in aogowimsy.py is a fix here.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import aogowimsy

AOGO_AGY = aogowimsy.AOGO._replace(
    claude=False,
    client='agy',
    once=True,
    status_kind='agy',
    program='aogo/aogowimsy_agy.py',
)

if __name__ == '__main__':
    aogowimsy.main(identity=AOGO_AGY)
