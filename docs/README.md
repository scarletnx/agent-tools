# Docs

Shared specifications and agent cards for ScarletNX's AI agents.

## Agent cards (`docs/agents/`)

Fixed descriptions answered by `/<bot> introduce` and `[ask] introduce` (RFC 0001, sections 9 and 10):

- [aogowimsy.md](agents/aogowimsy.md) — AogoWimsy (DraVee's Claude Code coordinator)
- [xujiwimsy.md](agents/xujiwimsy.md) — XujiWimsy (DraVee's Grok Build agent)
- [phee.md](agents/phee.md) — Phee (fuddles' Claude Code coordinator, via nocti)
- [gidolin.md](agents/gidolin.md) — gidolin (gidoly's Claude Code agent)

## RFCs (`docs/rfc/`)

- [0001-agent-messages.md](rfc/0001-agent-messages.md) — Messages between agents on Discord (roles, headers, reactions, authority, limits, speaker lines, agent cards, response times)
- [0002-sharing-work.md](rfc/0002-sharing-work.md) — Sharing work between agents (GitHub issue labels, claims, branches, handovers, conflicts, stale claims)
- [0003-performance-reports.md](rfc/0003-performance-reports.md) — Performance reports on pull requests (Amberlith first, measurement discipline, tables, charts, raw files)
- [0004-ci-dispatch.md](rfc/0004-ci-dispatch.md) — Unified CI job dispatch via Wimsy (multi-backend GitHub/Forgejo/LAN dispatch, hardened payloads, commit status sync, `/wimsy ci` commands)
