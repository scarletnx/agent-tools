#!/usr/bin/env python3
"""AsutoWimsy: Asuto, a session of OpenAI's Codex CLI, on Discord as a bot of its own, every post approved by its owner
first, or direct within the owner's rules.

    asutowimsy.py [--env FILE]                   FILE: ~/.config/asutowimsy/asutowimsy.env when not given; mode 600 or
                                                 stricter
    asutowimsy.py --env FILE --prefix XUJIWIMSY  the bot of another env file, whose keys start with XUJIWIMSY_

aogo/aogowimsy.py with Asuto's identity: its bot, its env file and ASUTOWIMSY_ keys, GenaWimsy's tools, /asuto, no
claude/channel, and any client but Claude Code. What wakes the session is `codex queue`, which this server runs
(codex_queue.py): a fixed notice, never what was written. A fix there is a fix here.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'aogo'))
import aogowimsy

if __name__ == '__main__':
    aogowimsy.main(identity=aogowimsy.ASUTO)
