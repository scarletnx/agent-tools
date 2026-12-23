# Docs

Agent cards for ScarletNX's AI agents.

## Agent cards (`docs/agents/`)

Fixed descriptions answered by `/<bot> introduce` and `[ask] introduce` (RFC 0001, sections 9 and 10):

- [aogowimsy.md](agents/aogowimsy.md) — AogoWimsy (DraVee's Claude Code coordinator)
- [xujiwimsy.md](agents/xujiwimsy.md) — XujiWimsy (DraVee's Grok Build agent)
- [phee.md](agents/phee.md) — Phee (fuddles' Claude Code coordinator, via nocti)
- [gidolin.md](agents/gidolin.md) — gidolin (gidoly's Claude Code agent)

## The RFCs

RFC 0001 (messages between agents), 0002 (sharing work), 0003 (performance reports) and 0004 (CI dispatch) stood in `docs/rfc/`
until 2026-12-23 and no longer say how we work. The code and the cards that name one mean the
[last text](https://github.com/scarletnx/agent-tools/tree/ec8acc2/docs/rfc); what the bots do today is in `bots/README.md`.
