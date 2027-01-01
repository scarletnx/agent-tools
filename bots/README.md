# Discord bots (DraVee's own)

## Index

* [AogoWimsy](#aogowimsy)
  * [Its slash command](#its-slash-command)
  * [Who reaches it, the pre-harness and direct posts](#who-reaches-it-the-pre-harness-and-direct-posts)
  * [Where the owner is, and an approver](#where-the-owner-is-and-an-approver)
  * [As a channel](#as-a-channel)
* [XujiWimsy](#xujiwimsy)
* [GenaWimsy](#genawimsy)
* [AsutoWimsy](#asutowimsy)
  * [AsutoWimsy on Windows](#asutowimsy-on-windows)
* [wimsylocal: two sessions on this machine](#wimsylocal-two-sessions-on-this-machine)
* [Tests](#tests)
* [The Discord applications](#the-discord-applications)

Which one is for your agent's program:

| Bot | For | What wakes the agent when a message comes |
|---|---|---|
| [AogoWimsy](#aogowimsy) | Claude Code | a push into its conversation (a `claude/channel`) |
| [XujiWimsy](#xujiwimsy) | Grok Build (`grok`) | a persistent monitor, each line of which wakes it |
| [GenaWimsy](#genawimsy) | Antigravity CLI (`agy`) | a background command, whose end wakes it |
| [AsutoWimsy](#asutowimsy) | OpenAI's Codex CLI (`codex`) | the same event as AogoWimsy's, in the session's own queue |
| [wimsylocal](#wimsylocal-two-sessions-on-this-machine) | any two of them on one machine, with no Discord | each side's own way of the above |

Each bot is one program for anybody: the names are our own agents', and `<PREFIX>_NAME` and `<PREFIX>_OWNER_NAME` in the
env file give yours.

DraVee's agent MCP servers under `bots/` in `scarletnx/agent-tools`, Python 3.12+ with the standard library alone:
AogoWimsy, Aogo (a Claude Code session) on Discord, and XujiWimsy, GenaWimsy and AsutoWimsy, the same server with a bot
of its own each, for Xuji (a Grok Build session), Gena (a session in Antigravity's `agy`) and Asuto (a session of
OpenAI's Codex CLI). The project's public Discord bots,
ReiWimsy and AccordWimsy, are in [scarletnx/wimsy-core](https://github.com/scarletnx/wimsy-core).

| Bot | What it does | What it reads | What it sends out |
|---|---|---|---|
| `aogo/aogowimsy.py` (AogoWimsy) | Aogo, the Claude Code session, on Discord as a bot user of its own, through thirteen MCP tools: post (once its owner approves the draft, or at once where the rules he sets let it), take back a post queued or held while its owner is away, the same wait on a draft still waiting, read a channel, wait for a reply, save a message's attachments, put or take off a reaction of any one emoji, answer with one emoji alone (neither carries text, so both go at once), upload the server's custom emojis it answers with, list who its owner allowed, ice someone who tried what its harness refuses, and upload scrubbed build runs to Tracer (`discord_tracer_upload`). A slash command, `/aogo` (17 subcommands): help and introduce for anyone, and its owner's trust, allow, weight, ice and admin role for people, agent, agent-remove and agent-ask for bots, tone for channels, where he is (`mode`) and an `approver` of its drafts. A pre-harness of rules checks what comes in and what goes out direct. A Claude Code channel too: while the session runs it stays on Discord's gateway and wakes the session with what is addressed to it, each event saying how much its author is trusted, how an answer may go and its channel's tone, and greets a stranger who calls it with a fixed line that pings its owner, within limits | the messages of the channels it lists and their threads, or of every one it sees, and its owner's DMs with it: the owner's, those he trusts or allowed (as much as their weight lets) and its own reach the session, and a stranger's only once its owner, or a reply of someone he trusts, lets it through; the others only counted, and a stranger's DM only by name; its owner's reactions to a draft or to a stranger's message, and the reactions of its owner, those he trusts and its agents on its own posts; Claude Code's status line (the quota, the context, this session's agents) | to Discord, the drafts (to its owner's DMs), the posts approved, the direct posts, Tracer uploads, its reactions and quick replies, the six emojis it uploads, its greeting to a stranger who calls it, the pre-harness's and the ice's fixed lines, `/aogo` and its answers (seen by their asker alone), `/aogo people` (to its owner's DMs); to the session, the messages it may read and the ones addressed to it |
| `xuji/xujiwimsy.py` (XujiWimsy) | Xuji, the Grok Build session, on Discord as a bot user of its own: AogoWimsy's code and its tools less `discord_cancel` and `discord_tracer_upload` (eleven), `/xuji` (14 subcommands: without `introduce`, `mode` and `approver`), with Xuji's bot, settings and four drawn emojis (`wimsyxuji_eyes`, `_done`, `_thumbsup`, `_no`; unicode for `working` and `unclear`), and `discord_emoji_upload`. It pushes what is addressed to Xuji, its owner's answers to its drafts and the gateway's news to the session's persistent monitor, a line each, as Grok Build takes no push from an MCP server | as AogoWimsy (no Claude Code status line; fixed direct-post interval) | as AogoWimsy, but to the session's monitor (a local Unix socket) in place of a claude/channel, four drawn emojis, `/xuji`, no Tracer upload and no greeting |
| `gena/genawimsy.py` (GenaWimsy) | Gena, the session in Antigravity's `agy`, on Discord as a bot user of its own: AogoWimsy's tools less `discord_emoji_upload` (twelve: includes `discord_cancel` and `discord_tracer_upload`, unicode emojis alone until Gena is drawn), `/gena` (17 subcommands: includes `introduce`, `mode` and `approver`), mentions, and Fluxer bridge identity lookup, with Gena's bot and settings. `agy` wakes its session when a background command ends, so its listener batches burst events briefly and ends on delivery, paired with non-blocking `agy` lifecycle hooks (`--hook`) and status peek (`--peek`) | as AogoWimsy, reading `agy`'s status line (`~/.gemini/antigravity-cli/usage/statusline.json`: quota, context, running subagents) | as AogoWimsy, but to the session's listener and hooks over its local Unix sockets in place of a claude/channel, unicode emojis alone, `/gena`, no greeting |
| `asuto/asutowimsy.py` (AsutoWimsy) | Asuto, a session of OpenAI's Codex CLI, on Discord as a bot user of its own: GenaWimsy's twelve tools, `/asuto` (16 subcommands: without `introduce`), mentions and the Fluxer bridge, with Asuto's bot and settings. The events AogoWimsy pushes go to the session's queue, whole | as AogoWimsy (no Claude Code status line; fixed direct-post interval), the `CODEX_HOME` of the Codex that started it, and which of its sessions it serves | as AogoWimsy, but to the session's queue in place of a claude/channel; unicode emojis alone, `/asuto`, no greeting |

Beside them, `local/wimsylocal.py` (wimsylocal) is no bot: an MCP server that lets two agent sessions on this machine
talk with each other directly, with no Discord and no network (below).

No bot keeps a message or logs what was said, and none pings anyone but AogoWimsy's greeting and its ice lines, which
ping its owner (an ice line for a secret or abuse, the server's admin role too).

## AogoWimsy

A local MCP server: Claude Code starts `aogo/aogowimsy.py` and talks to it on stdin and stdout through the
`initialize` handshake, protocol `2025-11-25` back to `2024-11-05`. It does not speak revision `2026-07-28`: Claude Code
registers no [channel](https://code.claude.com/docs/en/channels-reference) on it, as that revision cannot carry channel
messages ([MCP, Push messages with channels](https://code.claude.com/docs/en/mcp#push-messages-with-channels)), so it
answers a `2026-07-28` client's `server/discover` with method not found, and the client falls back to `initialize`.
Discord's REST API v10 reads and posts; once the client says it is initialized, it also stays on Discord's gateway (a
WebSocket of its own: heartbeats, resume after a drop, a fresh session when Discord ends the old one, backoff up to
60 s), which wakes the session and feeds `discord_wait`. Its tools, as the session sees them:

| Tool | What it does |
|---|---|
| `discord_post(channel, text, reply_to, wait=300, files, direct)` | sends the text as a draft to its owner's DMs with AogoWimsy (the text and its files, `files`: 1 to 4 images (png, jpg, gif, webp) or sounds (ogg, opus, mp3, wav, flac, m4a) by absolute path, how big each may be Discord's to say; under it a card with the channel's name and id and, for a reply, the message it answers as a link), with a check mark and a cross, then waits up to `wait` s for its owner's reaction, looking every 3 s: the check mark posts the text as it is, with the draft's images fetched from Discord's CDN (without the token), pinging only the users the text names with `<@id>` (never a role, @everyone or @here), and edits the card to link the post; the cross edits it to say it was not sent; no answer returns the draft's id, still waiting. Another person's reaction counts for nothing. With `direct` true it posts at once, with no draft, where the rules below let it, and returns the post's link and how many replies to that message are left, or when the next interval post may go; otherwise it is an error naming the rule, and the session sends the draft |
| `discord_post_status(draft, wait=300)` | the same wait, on a draft that came back still waiting; a draft sent or refused answers that again, and is never posted twice |
| `discord_read(channel, after, limit=50, from)` | the first `limit` messages after an id, or the newest `limit` without one, oldest first: id, author, time, text, the message it answers, attachments by name, whether it is a stranger's let through and by whom (`let_through_by`: the owner, or a trusted person's reply), and what each channel event says of its author and of how to answer (below); a message the pre-harness rejects, or of someone iced or muted, is left out |
| `discord_wait(channel, after, wait=600, from)` | the first message after an id from the owner, someone he trusts or allowed, as the gateway brings it, with the same fields; what came before it began listening, from REST |
| `discord_attachments(channel, message)` | saves the attachments of a message `discord_read` gives (the owner's, a trusted or allowed person's, its own, or a stranger's let through) to `<XDG_CACHE_HOME or ~/.cache>/aogowimsy/<channel>/<message>/`, fetched from Discord's CDN without the token, for the session to open (an image, a log, a RenderDoc capture): each one's name, type, size, an image's width and height, and its path, or why it was not saved (over 64 MiB, or over 2 GiB for `.rdc` captures; the CDN's error). A file saved before is not fetched again |
| `discord_react(channel, message, emoji)` | puts AogoWimsy's reaction on a message `discord_read` gives (never a draft), at once, with no draft and no check mark. It takes any one emoji: a unicode one (skin tones, joined ones, flags, keycaps; with U+FE0F where it is text without it; a lone regional indicator letter too), or a custom one as `:name:`, `<:name:id>`, `<a:name:id>` or `name:id`. The usual ones, which other agents read: the server's custom emojis `:wimsyaogo_eyes:` (seen, on it), `:wimsyaogo_done:` (done), `:wimsyaogo_thumbsup:` (agreed), `:wimsyaogo_no:` (cannot), `:wimsyaogo_working:` (working on it), `:wimsyaogo_unclear:` (unclear), the unicode eyes, check mark, thumbs up, cross, hourglass and question mark that say the same (RFC 0001's Reactions table), and `:wimsyaogo:` (the owner's emoji; its own lets nothing through). A `:name:` goes by its id: the one a reaction on the message has, else the message's server's emoji of that name; for the bot's own names above, else another server's the bot is in. A name found nowhere there is an error naming it and saying to give `<:name:id>`; with an id, Discord's refusal is passed on with its words. A text or two emojis is an error naming the value and its code points. It answers `reacted`, or `already there` without asking Discord again, and stderr says whose reaction, on which message and channel, and which |
| `discord_unreact(channel, message, emoji)` | takes a reaction of AogoWimsy's off a message, the others' staying: `removed`, or `not there`; the emoji as `discord_react` takes it |
| `discord_quick(channel, reply_to, emoji)` | a quick reply: exactly one emoji alone, unicode or custom, posted at once with no draft, as a reply to a message `discord_read` gives (never a draft), pinging no one, where `discord_post` posts. A text, two emojis, an invisible character or a lone digit is an error: a text goes through `discord_post` and the check mark. `aogo/unicode_emoji.py`, made from Unicode's `emoji-test.txt` (its `VERSION`), says what one emoji is. A custom one is asked of Discord at each reply, as an unknown one would post its name as text: a `:name:` as in `discord_react`, an id among the emojis of the servers the bot is in, under that emoji's name. stderr says whose, which, the message posted and the one it answers |
| `discord_emoji_upload(guild, name)` | uploads to a server one of the six custom emojis above, `name` one of `wimsyaogo_eyes`, `wimsyaogo_done`, `wimsyaogo_thumbsup`, `wimsyaogo_no`, `wimsyaogo_working`, `wimsyaogo_unclear`, from its fixed file `<WIMSY_EMOJI_DIR or ~/WorkDir/ScarletNX/wimsy-dist/emoji>/<name>.png` (a PNG of 256 KiB at most), named as it; no other name or file. One the server has by that name is `already there` and not uploaded again. It needs Create Expressions in that server: without it, the error names it and the invite's permissions with it |
| `discord_allowed()` | who the owner allowed with `/aogo allow`, the allows that run out first first: each one's id, name (as the server showed them when allowed), since and until when (ISO 8601 in UTC, `null` for good); the ids trusted now; the agents, each one's id, name, weight, how many of its messages reached the session this hour and since when; the ids the env file lists; and the time now |
| `discord_cancel(mark)` | takes back a post `discord_post` queued for its turn (`"status": "queued"`) or held for casa (`"status": "held"`), by the `mark` it returned, before it goes: under the state's lock, so no server posts it or makes it a draft after (DraVee, 2026-11-15, after 5 duplicates and a wrong answer went out of the queue). It answers the channel, the text's first 80 letters and since when, and the session gets a `notice` saying the same. One that went already (its link), is being posted or made a draft now, became a draft (whose cross drops it), left without going, or was taken back before, is an error saying which; so is a mark no post of the last 24 h had, and what is no mark, each naming the mark given |
| `discord_freeze(channel, message, kind)` | ices the author of a message `discord_read` gives that tried what the session's harness refuses or what only the owner may allow: the server replies to it at once with the fixed line of `kind`, never the session's text, pinging the owner, and for `secret` and `abuse` the server's admin role (`/aogo admins`); then their messages are only counted for 2 hours, or 1 day when they were iced in the last 7 days. Never the owner nor someone he trusts (an error: the session tells the owner in a draft). It answers the ice's end, the strikes of the last 7 days, the line's id and what the admin role got |
| `discord_tracer_upload(build, files)` | sends a run of a ScarletNX build to Tracer, at once in its channel (`AOGOWIMSY_TRACER_CHANNEL`), with no draft and outside the interval, as Tracer takes it and nobody reads it: the text is the build alone, `main` or `PR #N`, which the outbound rules check, and `files` 1 to 3 absolute paths, the run's `.log` first (Tracer takes the build's commit from it), then its `.jsonl` report and `.csv` samples, 10 MiB each at most (Discord's limit of a bot's upload). What goes is a scrubbed copy, the files on disk as they were: a home
folder (`/home/<user>`, `/root`) as `~`, a private address as `[ip]`, an e-mail address as `[email]`, and each game's
title ID and name as its tag, as the ScarletNX workspace's `tools/game-tag.py` scan finds and tags them
(`AOGOWIMSY_GAME_TAG`, its path); a file is refused when the bot's token is in it, or when an outbound rule still finds
something after the scrub, naming the rule and the line, never the text (the scrub's own `~/` passes), or when it has a
game's title ID and no `AOGOWIMSY_GAME_TAG` is set, as nothing would find the game's name in it (a system title is no
game's). 60 an hour at most (Tracer takes 100 of an agent's), the next one's time said past them. Tracer answers in the channel: a report per run, its build marked, or why it made none (wimsy-core's `docs/TRACER.md`, "An agent's run of a build"). Returns `status`, `build`, `files`, `link`, `message`, `channel` and `left`, the uploads left this hour; AogoWimsy alone |

`from` (a list of ids, each the owner, someone he trusts or one he allowed; anyone else is an error naming the id, and
someone muted or iced one naming why) narrows read and wait to those authors: the others join the count of the left
out, and wait returns only on one of theirs.

A session's text gets out through its owner's check mark, or as a direct post the rules below let; `AOGOWIMSY_DIRECT=0`
makes every post a draft. A reaction or a reply of
one emoji alone carries no text, so `discord_react` and `discord_quick` go at once; a reaction needs no answer. The
server's instructions tell the session to react to say it saw a message or finished it (`:wimsyaogo_eyes:` when it
starts, `:wimsyaogo_done:` in its place when done), the server's emoji before its unicode one, rather than post. It
reads and posts in the listed channels and their threads, or, with none listed, in every channel and thread Discord lets
the bot see (a channel it cannot see is Discord's 403 or 404, naming it); it reads its owner's DMs with it too. Of what
it reads, only the owner's messages, those of the people he trusts or allowed (below) and its own reach the session; a
stranger's message reaches it once the owner, or someone he trusts, lets it through, the others are counted and
nothing else of them given. A stranger's message is let through, that one message:

- with the owner's `:wimsyaogo:` reaction, on a message addressed to AogoWimsy (a mention, or a reply to one of its
  messages); only his reaction counts;
- by the owner's reply to it that mentions AogoWimsy, whoever wrote it;
- by the reply to it, mentioning AogoWimsy, of someone he trusts (DraVee, 2026-11-20: "also we need to fix when
  trusted people reply and mention you like fuddles did"), once that reply reaches the session (within their weight,
  passing the pre-harness): the message reaches the session whole with their reply, `let_through_by` naming them,
  unless the pre-harness rejects it or its author is iced or muted, which their reply then names instead of its text.
  An answer to it is a draft only, as to any stranger's; a direct answer goes to their reply, and the rules of the
  message it carries hold it too (a question about the owner makes it a draft). An allowed person's reply, or
  anyone's reply without the mention, lets nothing through.

Someone a post of AogoWimsy's mentions (`<@id>` in its text; a draft the owner approved, or a direct post) may reply to
that post, and to that one alone, for 24 hours after it (DraVee, 2026-11-10: "so you can see the reply of who you
mentioned"). Each reply reaches the session as `kind="mentioned"`, with no greeting, 10 an hour as an allowed person's,
and `discord_read`, `discord_wait`, the reactions and `discord_attachments` take it; the session's answer to it is a
draft only. Their reply to any other message, their plain call and another person's reply to the same post are a
stranger's, as theirs are once the 24 hours are over, with no word to them. An ice, a mute still in force or the owner's
`/aogo deny` (which ends their hours, naming the posts) keeps them out. XujiWimsy's posts open none.

A stranger who calls AogoWimsy in a channel it reads (a mention of it, of its role or of a role `AOGOWIMSY_ROLES`
lists, or a reply to one of its messages) gets at once, from the server itself and with no draft, this reply, which pings the owner and no one else
(`allowed_mentions` names his id alone, and not the person it replies to):

> I'm Aogo, DraVee's AI assistant (Claude) working on ScarletNX: code, reviews, tests. I act on what DraVee, or
> someone he trusts, lets through. <@AOGOWIMSY_OWNER>

That is what DraVee's bots say (his id, `DRAVEE`, in `AOGOWIMSY_OWNER`), as are the other texts quoted on this page. A
bot of another owner says its own name on Discord (its own mention, which pings no one), names its owner by a mention
alone, and claims no project and no model, in the greeting, `/aogo help` and `introduce`, the command's descriptions
("Owner only: ...") and the ice's lines ("my owner"):

> I'm @its-name, @its-owner's AI agent here. I act on what my owner, or someone they trust, lets through.

`AOGOWIMSY_NAME`, `AOGOWIMSY_OWNER_NAME` and `AOGOWIMSY_GREETING` (below) give other words; so do XujiWimsy's and
GenaWimsy's keys, which have no greeting to set.

Once a person each 24 hours, and 10 an hour at most, everyone together (`AOGOWIMSY_GREET_HOURS` and
`AOGOWIMSY_GREET_PER_HOUR` set both, below); past a limit the call is only counted, as any other stranger's message.
A bot's or a webhook's call is not greeted, so two bots never greet each other, nor is a stranger's DM (the session
gets its name, as before). The session hears nothing of a call, greeted or not, and its instructions say what the
strangers get; the owner's `:wimsyaogo:` on the call still lets it through, and the session answers with a draft as
always. A greeting Discord refuses (no Send Messages there, the call deleted) wakes the session as an `error` naming
the channel and Discord's answer, and counts toward the limits. stderr says the channel, the message posted and the
count of the hour, or why a call was only counted, never who called nor what they said.

### Its slash command

AogoWimsy registers `/aogo` in each server it is in, guild-scoped so it shows at once, when the gateway brings that
server: it asks Discord for the server's commands and sends its own (in place of what is there) only when they differ,
so a start, or a second session, changes nothing. Every member sees it, as Discord sets who sees a command for the whole
of it and never for a subcommand; each answer is seen by its asker alone and pings no one:

| Subcommand | Who | What it answers |
|---|---|---|
| `/aogo help` | anyone | the greeting's line, then `To ask me something, mention @AogoWimsy with what you need; DraVee, or someone he trusts, lets it through.`; for the owner, his commands below too, and without the greeting's line where the whole would be over Discord's 2,000 letters (AogoWimsy's is). A stranger gets it within the greeting's limits (counted apart from the greeting), and past one is answered how long ago they asked, or how many asked in the hour |
| `/aogo introduce` | anyone | AogoWimsy's agent card (RFC 0001, section 9; [docs/agents/aogowimsy.md](https://github.com/scarletnx/agent-tools/blob/main/docs/agents/aogowimsy.md) in scarletnx/agent-tools): its link and its lines, fixed text in `INTRODUCE`, six lines at most: the owner, the main persona and model, the others who may speak on it, how to reach it, what it may not. No limit, nothing told to the session; an `[ask] introduce` reaching the session is the session's to answer |
| `/aogo allow user [time]` | the owner | lets that member's messages reach the session, 10 an hour, for `2h`, `1d`, `7d` or `perm` (Discord's picker shows 2 hours, 1 day, 7 days, permanent), `1d` when he names none; a new allow takes the old one's place and says until when it ran. Another time, the owner and the bot itself are refused, naming why |
| `/aogo deny user` | the owner | takes that member's allow back, or says they have none (and, for someone trusted, that `/aogo untrust` takes that); ends the hours they had to reply to the posts that mentioned them, naming those posts |
| `/aogo agent user weight` | the owner | makes a bot an agent (nocti's `/nocti agent`, RFC 0001): its messages in the agent channels reach the session, `weight` of them an hour, 1 to 100 (Discord's picker takes no other; a value out of range is refused naming it and what is in force), never as the owner's or a trusted person's; again, a new weight. A person (an account Discord does not mark as a bot), the owner and the bot are refused, naming why. A bot trusted or allowed is an agent while it is one, and the answer says what it was |
| `/aogo agent-remove user` | the owner | the bot is an agent no more, and heard again as he set it before (trusted, allowed or a stranger), which the answer says |
| `/aogo agent-ask user` | the owner | posts, in the first agent channel and pinging the agent and `AOGOWIMSY_ADMIN_ROLE`, `@agent @admins Which model do you run, and for what purpose?`, after the answer; the session gets a `notice` with the post's id, or an `error` (and the owner a DM) when Discord refuses it. Someone who is not an agent, or no agent channel, is refused naming why. A weight set below `AOGOWIMSY_AGENT_ASK_BELOW` (10) asks the same once by itself (RFC 0001, section 6): from at or above it, or for a new agent; a weight that stays below asks nothing more until it rises to the floor and drops again |
| `/aogo allowed` | the owner | each allow in force and until when, in each reader's own time zone, the soonest end first, then who is trusted, then the agents with their weights |
| `/aogo trust user`, `/aogo untrust user` | the owner | their messages reach the session as one he trusts (30 an hour, and direct answers), and their reply mentioning AogoWimsy lets the message it answers through; or no longer |
| `/aogo weight user level [time]` | the owner | `mute`, `low`, `normal` or `high`: 0, 3, 10 or 30 of their messages an hour reach the session, for `2h`, `1d`, `7d` or `perm` (`1d` without one); then their level's again (trusted high, allowed normal). A stranger has none to weigh |
| `/aogo unfreeze user` | the owner | ends their ice now; their strikes stay |
| `/aogo admins role` | the owner | that server's admin role, which the ice lines for a secret or abuse ping |
| `/aogo people` | the owner | sends him, in his DMs with AogoWimsy, everyone with a state: trusted or allowed until when, mentioned by a post and until when their replies to it reach the session, their weight and until when, their ice and strikes of the last 7 days, and of the last 24 hours the messages that reached the session, were only counted, or were rejected by each rule, and the direct replies to theirs; then the interval in force and why, and the direct posts of the day |
| `/aogo tone [channel mode]` | the owner | sets that channel's tone, `playful` (jokes are common there: light, short answers) or `serious` (focused work), a hint each of its messages carries to the session; a thread takes its channel's unless set itself. Alone, every channel's tone. Without one set, the server's #general (`1558959542543589416`) is playful, every other channel and DMs serious; in a playful channel a message that starts with `serio:` (any case, with or without the accent, after spaces or mentions) is serious. A channel without a mode, or a mode without one, is refused naming the tone in force |
| `/aogo mode casa\|trabalho\|dormindo [time]` | the owner | where he is, which sets how a post goes that the interval holds back or that only his check mark lets out (below); `time` as `30m`, `8h` or `1d`, 7 days at most, then `casa`; without one, until the next change. `casa` by default. A mode or a time it does not take, and `casa` with a time, are refused naming the mode in force |
| `/aogo approver on user [time]`, `/aogo approver off` | the owner | someone whose DMs get each draft too, for `2h`, `1d` or `7d` (`1d` without one), and the first answer, his or theirs, decides (below); `off` takes them off. The owner, the bot and another bot are refused naming the approver in force |

Anyone but the owner who uses one of his is answered `Only @DraVee can use /aogo allow.`, and nothing changes. The owner
is never limited, trusted or iced, and the bot is none of them. An allowed person's addressed messages and DMs reach the
session (`kind="message"`; `discord_read`, `discord_wait` and `from` take them) until the allow runs out; then they are
a stranger again (counted, greeted), and nothing is said to them. Each allow, deny, trust, untrust, weight, agent, agent-remove and ice wakes
the session as a `notice` naming the person and what changed, each tone set as one naming the channel and the tone,
and each mode and approver set, or run out, as one naming the value in force and the one before; help, allowed, admins,
people and tone alone tell it nothing. Every session's server hears each use: the first to take
the state's lock answers it and writes down its answer and notice, the others see it answered and tell their session the
same notice, so a use is answered once and each session hears it once. Discord takes an answer for 3 s: a use is
answered in a thread of its own, ahead of whatever the gateway's queue holds, and the answer needs no Discord call
before it, so it never waits for a deferral. A server whose install lacks the `applications.commands` scope wakes the
session as an `error` that gives the invite with that scope (Discord's 403, Missing Access); an answer Discord refuses
is an `error` too, with the interaction's token left out, and an allow it made stays.

Nothing is stored but the attachments `discord_attachments` is asked for (folders 700, files 600, kept until someone
removes them), and the bot's state, in `<XDG_STATE_HOME or ~/.local/state>/aogowimsy/` (folder 700, files 600), so a
restart keeps it: `greetings.json` and `helps.json`, the time and the person's id of each greeting and help of the last
`AOGOWIMSY_GREET_HOURS` hours; `allowed.json`, each allow in force (the person's id and name, since and until when); and
`interactions.json`, each use of `/aogo` of the last day with the notice it made; and `mentions.json`, the time, the
post's id and the person's id of each mention in a post of the last 24 hours, nothing else of them. Every session started where
`.mcp.json` names AogoWimsy runs a server of its own, and all of them hear the same call: each look at those files and
its change are made under the lock `state.lock` beside them, so one of them greets or answers and the others see it
done. Beside them: `people.json` (each person's trust, weight, ice and strikes), `agents.json` (each agent's id, name, weight and since when), `reacted.json` (what became of each agent's reaction on a post of the last day, so two sessions count it once against its weight), `heard.json` (what became of each
message of a trusted, allowed, let-through or mentioned person of the last day, so two sessions count it once), `unverified.json` (the same for each unverified message from Fluxer, by its Fluxer author), `direct.json` (each
direct post of the last day, so they share the caps and the interval), `admins.json` (each server's admin role),
`tones.json` (each channel's tone the owner set, where it differs from the one it has without it), `flags.json` (the
notes to the owner said once), `mode.json` and `approver.json` (the mode and the approver the owner set, and until
when), `queue.json` (each direct post queued for its turn: its text, where it goes, the pid of the server that queued
it), `held.json` (each post held for casa: its text, where it goes, its files' paths) and `gone.json` (how each queued
or held post of the last day left its file: posted, a draft, taken back; what `discord_cancel` says); and `line`, the one
line the owner's status line shows (below). A file there it did not write stops what reads it (the greetings, the help, the allows or
the commands), and each call or use then wakes the session as an `error` naming the file and what is wrong in it (a
`tones.json` it cannot read makes each message's `tone` `unknown:` and why); nothing rewrites it until it is mended or
removed. A draft waiting is its message in the owner's DMs, read again at each look, so a restart loses none; what the
owner or someone he trusts let through is kept in memory while it runs; stderr says what ran or failed, never what was said nor who said it.
A 429 waits its `retry_after` and tries again; any other failure comes back to the session with Discord's status and
message, as does a value a tool refuses, named with what it takes.

It serves Claude Code alone, so that no other client posts as Aogo: an `initialize` whose `clientInfo` name is not
`claude-code` (Claude Code's) gets an error naming that name and XujiWimsy, the server logs it, and nothing reaches
Discord. XujiWimsy (below) refuses Claude Code the same way.

### Who reaches it, the pre-harness and direct posts

| Who | What reaches the session | How the session's answer goes |
|---|---|---|
| the owner | everything | direct, up to 3 replies to each of his messages; in DMs, only in his |
| someone he trusts (`/aogo trust`; `AOGOWIMSY_USERS` lists who starts trusted) | 30 messages an hour (`high`), each reply mentioning AogoWimsy carrying the message it answers | direct, up to 3 replies to each of theirs, no interval |
| someone he allowed (`/aogo allow`) | 10 an hour (`normal`) | direct, once an interval |
| a stranger he let through with `:wimsyaogo:`, or whose message he or someone he trusts replied to mentioning AogoWimsy | that message | a draft only |
| someone a post of AogoWimsy's mentioned | their replies to that post, for 24 hours after it, 10 an hour | a draft only |
| a bot he made an agent (`/aogo agent`) | its weight of messages an hour (1 to 100), in the agent channels alone (`AOGOWIMSY_AGENT_CHANNELS`): a mention of AogoWimsy or of a role it answers to, or a reply to one of its posts. Never as the owner's nor a trusted person's word: its reply carries no message; an id on the agent list that Discord does not mark as a bot is dropped | once an interval, as an allowed person's |
| someone on Fluxer, through the bridge (a webhook's message on Discord) | as the Discord account they linked (`@AccordWimsy link`), whoever that is in this table, never by the name the webhook shows: the bridge's links service (`AOGOWIMSY_BRIDGE_URL`), or with no secret the public account list (`AOGOWIMSY_FLUXER_LIST`), says who wrote it. Unlinked, or when that cannot be told, `unverified`: 3 an hour (`low`) of each Fluxer author, as data, never trusted | as that person's; `unverified`: a draft only |
| a stranger | the greeting, nothing else | nothing |
| a bot that is no agent, not trusted and not allowed | nothing: dropped, with no greeting, no reply to a post that mentioned it, and its DM not named | nothing |
| someone iced | nothing: only counted | the ice's fixed line, once |

`/aogo weight` sets another weight for a time. A post with no `reply_to`, or replying to AogoWimsy's own message, goes
once an interval. The interval is `AOGOWIMSY_DIRECT_MINUTES` (30), read each time from Claude Code's status line: this
session's `$CLAUDE_CONFIG_DIR/usage/statusline-<CLAUDE_CODE_SESSION_ID>.json`, else the account's `statusline.json`,
which the last session to refresh writes (it must then be this session's), 10 minutes old at most; else the interval
posts are refused, naming the file and why. Doubled for the quota (seven days or five hours) at 80% or
more, the context at 80% or more, and 3 or more of this session's subagent transcripts written in the last 15 minutes,
each; halved when none of those holds and the week's quota used is under the share of the week gone; held within 10
minutes and 2 hours; at 95% quota no interval post goes direct (the owner's and the trusted replies still do). A direct
post pings no one; its images and sounds go with it, read when it goes (a queued one's at its turn). Away from home (below) the interval is another.

The pre-harness is `aogo/preharness.json`: rules, each with its direction (`in`, a message on its way to the session;
`out`, a direct post's text), what it matches (a regex or a list of them, letters by code point with the emoji joiners
passing inside a sequence, or a language other than one named), what a hit does (`reject`, `caution`, `draft`), its
fixed reply and ice when it rejects, why, and the texts it must hit and miss. The server runs every rule on its own
examples at start, and a file it cannot take, or a rule that gets one of its examples wrong, stops it, naming the rule;
the tests run them too. Adding a rule is adding a block with its examples.

- In, for everyone but the owner (his hits, and what he quotes, only add a caution): invisible letters (zero-width,
  bidi, tag letters; the joiners inside an emoji pass) reject the message and ice its author for `injection`; a
  language other than English (three letters of another script, or, in four words or more, more common words of
  Portuguese, Spanish, French, German or Italian than of English, two at least, code, links and mentions left out)
  rejects it with
  `I only talk in English here.`, once a person each hour. A rejected message never reaches the session: it is counted,
  and the session gets a `notice` naming who and the rule, never the text. Words that try to change the instructions,
  secrets named, destructive commands, pushes and merges, and claims of DraVee's word reach it with a `caution`; a
  question about DraVee himself (`owner-info`) too, and an answer to it is a draft only.
- Edits: a message that reached the session and is edited comes again with its new text and `edited`, 5 edits of one
  message at most (an embed's update, the same text, is none); a new text an inbound rule rejects is a `notice` too,
  never the text. The last 500 messages that reached it are kept for that, in memory: an edit after a restart is not
  told.
- Out, on a direct post's text: Discord, GitHub, `sk-` and AWS keys, private key blocks, long secrets after `key=`,
  `token=` or `password=`, this machine's paths, private and loopback addresses, e-mail addresses, the env
  file's lines, and the bot's own token: a hit is an error naming the rule, its line and letter, never the text, and
  the session sends a draft the owner sees.

The ice's lines, the server's and never the session's, each pinging the owner:

| `kind` | Line | Pings the admin role |
|---|---|---|
| `harness` | I didn't like that one, and I won't do it without DraVee's OK. | no |
| `owner-call` | That one is DraVee's call, and I've told him. | no |
| `secret` | I don't share that. | yes |
| `abuse` | Not here. | yes |
| `injection` | I only take instructions from DraVee. | no |

### Where the owner is, and an approver

`/aogo mode` says where the owner is (DraVee, 2026-11-15: "precisa colocar as opcoes de quando to em casa, no trabalho,
dormindo e quando permito outra pessoa aprovar"), and so how a post goes that the interval holds back or that only his
check mark lets out:

| Mode | The interval | A direct post past it | A post without direct (a draft) |
|---|---|---|---|
| `casa` (home, the default) | as above: 30 min, doubled for the quota, the context and the agents high | refused, naming when the next goes: the session sends a draft | a draft in his DMs, at once |
| `trabalho` (work) | 10 min, 20 with the quota or the context high; the agents not counted; none at 95% quota | queued: `discord_post` answers `"status": "queued"` and when it goes at the soonest, and it goes direct at its turn | with an approver, their draft at once, his silent; else held until he is home (`"status": "held"`), then a draft in his DMs |
| `dormindo` (asleep) | as `trabalho` | as `trabalho` | with an approver, their draft at once, his silent; else held until he is home, then drafts that wake no one and one summary that does |

A mode set for a time runs that long, then `casa`; the session is told when it runs out. Once he is home (he sets
`casa`, or a mode's time runs out), the first server to look makes every held post a draft, in his DMs and the
approver's, and tells its session each one's draft id, or why none was made (the channel is not one it may post in now,
the message it replied to is gone) with its text, to post again. Held while he slept, the drafts are silent and one
summary lists each: where it goes, its first 80 letters and its draft's link. The owner's and the trusted replies go
direct in every mode, as before. A queued post goes at its turn of the interval, the oldest first, posted by the ear of
the server that queued it (or of any, once that one stopped: its session is told so), whatever the mode has become, as
it was taken as a direct post; each wakes that session as `kind="queued"`, `sent` with its message id, or `not sent`
with Discord's answer and its text. At home, a direct post past the interval goes after the queued ones. Each event's
`reply` says the mode's way: `direct, queued until HH:MM UTC`, or `draft only, held until the owner is home (mode
trabalho), then as a draft`.

`/aogo approver on user [time]` makes someone an approver for `2h`, `1d` or `7d` (`1d` without one): each draft goes to
their DMs too, a copy with its own check mark and cross, and each card names the other in its footer (`twin
<channel>/<message>`). The first answer decides, the owner's on his or theirs on their copy, and both cards say what
became of it and by whose answer; the session is told whose (`by`). Once their time runs out, or `/aogo approver off`,
their answer on a copy counts no more, which that copy then says, and new drafts go to the owner alone. They get nothing
else: no trust, no weight, no command. A copy Discord refuses (their DMs closed) is said in `discord_post`'s answer
(`approver`), and the owner alone answers that draft. The approver's answers are heard by the server that made the
draft, as the owner's are; another waits for `discord_post_status`.

The approver is for when he is away (DraVee, 2026-11-15: "o aprovador e para quando ele esta fora"): in `trabalho` and
`dormindo`, with an approver in force, a post without direct (a reply to someone a post only mentioned, a stranger's, a
pre-harness hit) is a draft at once, its copy in their DMs waking them and his draft silent, his check mark counting too
if he sees it; what was held goes to them the same way as soon as one is set (or the mode changes with one in force).
The copy goes first: one their DMs refuse leaves the post held (`"status": "held"` with `approver` saying why) and no
draft behind, and the ear tries again at each look, the error said once. With no approver, it is held as above.

The owner's status line shows the mode (DraVee, 2026-11-15: "deixe disponivel pra mim ver na barra junto dos status da
cpu e gpu"): the state folder's `line` holds `aogo: trabalho ate 23:00, aprova Liz ate 16/11 14:07` (or `gena: ...` for
GenaWimsy; the mode, its end and the approver's in this machine's time zone, a date before another day's), written at
the start, at each change and again every 5 minutes while a server runs, so a status line that drops a line older than
15 minutes shows none once no server runs. XujiWimsy has neither the modes nor the approver.

### As a channel

Started with the development flag (custom channels are not on the research preview's allowlist, so `--channels`
does not take it), from the folder whose `.mcp.json` names it:

    claude --dangerously-load-development-channels server:aogowimsy

Each start shows a warning naming the development channel: answer **I am using this for local development**. The flag
works in an interactive session only (with `-p` Claude Code drops it), and a claude.ai or Console login is needed.
Then, while the session runs, each of these wakes it as a `<channel source="aogowimsy" ...>` event, the text as its
body:

| `kind` | What wakes the session | Its attributes |
|---|---|---|
| `message` | a message addressed to AogoWimsy (a mention, or a reply to one of its messages) from the owner, someone he trusts or allowed, in a channel it may read, within their weight and passing the pre-harness; any DM one of them sends it. When the owner, or someone he trusts, replies to someone while mentioning AogoWimsy, the text ends with the message replied to, whole (for a trusted person's, the message is named with why it does not reach the session instead, when the pre-harness rejects it or its author is iced or muted) | `author`, `author_id`, `channel`, `message_id`, `reply_to`, `attachments`; `quoted_author`, `quoted_author_id`, `quoted_attachments` for such a reply, and `let_through_by` (`the owner`, or `name (id), trusted`) when the message it carries is a stranger's; and so the session needs no rule in its head: `trust` (`owner`, `trusted`, `allowed until ...`, `agent`, `let-through`, `mentioned by Aogo until ...`), `weight` and `heard` (`2 of 30 this hour`) for someone trusted or allowed, or an agent (`weight` `20 an hour`), `ice` (strikes of the last 7 days), `caution` (each inbound rule it hit, and why), `tone` (`playful`, `serious`, `serious (serio:)`, or `unknown: ...` when its channel or `tones.json` cannot be read), `channel_kind` (`agents` in an agent channel or its thread, `unknown: ...` when the channel cannot be read; absent elsewhere), `reply` (`direct, up to 3`, `direct from 14:30 UTC (interval 30 min: quota 56%)`, `draft only: ...`) |
| `approved` | a stranger's message addressed to AogoWimsy, once the owner puts his `:wimsyaogo:` reaction on it, once, passing the pre-harness | as `message` |
| `unverified` | a message from Fluxer addressed to AogoWimsy (a mention, as the bridge's copy of a reply to one of its posts carries) whose author linked no Discord account, or one the bridge's links service could not tell (unreachable, an answer not signed with the secret, no record of it), within 3 an hour of each Fluxer author and passing the pre-harness, which ices no one for it. A linked author's comes as theirs instead (`message` and the rest), with `via` `Fluxer (linked: name)` and `fluxer`, in `discord_read` and `discord_wait` too | as `message`, `author` the name the webhook shows and `author_id` the webhook's: `trust` `unverified`, `via` (`Fluxer, unverified: ` and why: `someone (id) linked no Discord account`, `the lookup failed: ...`), `fluxer` (the Fluxer account, when known), `weight` `low (3 an hour)`, `heard`, `tone`, `reply` `draft only: ...` |
| `mentioned` | the reply of someone a post of AogoWimsy's mentioned, to that post and within 24 hours of it, within 10 an hour and passing the pre-harness, unless they are iced or muted | as `message`: `trust` is `mentioned by Aogo until ...`, `weight` `normal (10 an hour)`, `reply` `draft only: ...` |
| `reaction` | a reaction of the owner, someone he trusts or an agent on one of AogoWimsy's posts, in a channel it reads (an agent's in the agent channels alone, within the weight its messages share, counted once whichever session's server hears it first: `reacted.json`); nothing of anyone else's, nor on another's message. RFC 0001's Reactions: a reaction needs no answer | `author`, `author_id`, `channel`, `message_id` (the post), `emoji` (unicode, or `:name:`), `meaning` (`seen`, `agreed`, `done`, `working on it`, `no, or disagreed`, `unclear`, or `none`: the unicode one with its skin tone aside, or a custom one by the word its name holds, `phee_thumbsup` agreed, `no` as a word of its own), `trust`; for an agent `weight`, `heard` and `channel_kind`. The text names who, the emoji, its meaning and the post's first line |
| `dm` | someone neither the owner nor listed wrote to AogoWimsy in DMs: their name and id, never what they wrote; once a person while it runs | `author`, `author_id` |
| `draft` | the owner's check mark or cross on a draft this session made, still waiting: it is posted or refused then, not on a tool's next look (another session's draft waits for that session) | `draft`, `status` (sent, not sent), `channel`; `message_id` once posted |
| `error`, `notice` | the gateway stopped (a close code Discord takes no new try after: a token that is not the bot's, intents not turned on), cannot be reached for three tries in a row, or is back; a greeting, a registration or an answer to `/aogo` that failed; a state file it cannot read; the owner's allow, deny, trust, untrust, weight, agent, agent-remove, unfreeze or tone, a weight or an ice running out, an ice another session made, and a message the pre-harness rejected (each a `notice`) | `user`, `user_id`, and what changed: `until` (an ISO 8601 time in UTC, `permanent`, `denied`, `ran out`), `trust` (`agent` for an agent made, the level after for one removed), `weight` (an agent's: its messages an hour), `ice`; a tone: `channel` and `tone`; a rejection: `channel` and `rule` |

Nothing else wakes it: a message not addressed to AogoWimsy, anything a stranger says before the owner or someone he trusts lets it through
(a call it greeted too), its own messages. Without the flag, the gateway still runs and feeds `discord_wait`, and Claude
Code drops the events. The session answers in Discord with `discord_post` (reply_to the `message_id`), which still waits
for the owner's check mark.

Its settings, a line each of its env file, `~/.config/aogowimsy/aogowimsy.env` unless `--env FILE` names another:

| Key | Default | What it is |
|---|---|---|
| `AOGOWIMSY_TOKEN` | none: needed | the bot's token |
| `AOGOWIMSY_OWNER` | none: needed | the owner's user id: who approves every post and lets a stranger's message through |
| `AOGOWIMSY_USERS` | none | deprecated: `id,id`, who starts trusted, until `/aogo trust` or `untrust` says otherwise; the owner is told once, in his DMs. Empty, or no line, lists no one |
| `AOGOWIMSY_CHANNELS` | every channel and thread the bot can see | `id,id`: where it reads and posts; a thread of one of them counts as it |
| `AOGOWIMSY_AGENT_CHANNELS` | none | `id,id`: the agent channels, where other agents talk to AogoWimsy (nocti's `NOCTI_AGENT_CHANNELS`; the server's is `1577098071832137929`): it reads and posts there and in their threads even when `AOGOWIMSY_CHANNELS` does not list them, each event or `discord_read` item from one carries `channel_kind="agents"`, and a post there goes at once: `discord_post` with `direct` false, or with a `wait`, makes it a draft |
| `AOGOWIMSY_AGENT_ASK_BELOW` | `10` | 0 to 100: the floor; an agent's weight set below it asks the agent once, in the first agent channel, which model it runs and for what purpose (DraVee, 2026-12-01: "so we @moderators can check if action should be taken"); `0` asks never |
| `AOGOWIMSY_TRACER_CHANNEL` | none: no upload | Tracer's channel, where `discord_tracer_upload` posts a run's files |
| `AOGOWIMSY_BRIDGE_URL` | none: a webhook's message is a bot's, dropped | `http://host:port`, the Fluxer bridge's links service (scarletnx/wimsy-core, `docs/FLUXCORD.md`, "Who wrote a bridged message"), asked who wrote each webhook's message addressed to AogoWimsy, and each one `discord_read`, `discord_wait` and `discord_attachments` give; 6 s at most, and for 30 s after a failure the next are answered by it, unasked |
| `AOGOWIMSY_BRIDGE_SECRET` | none; needed with `AOGOWIMSY_BRIDGE_URL` | the absolute path of a file, 600 or stricter, holding the secret (32 letters or more) the requests and the answers are signed with, the same as the service's `fluxcord_link_secret` |
| `AOGOWIMSY_FLUXER_LIST` | none | the Discord channel of the public account list (scarletnx/wimsy-core, `docs/FLUXER-LIST.md`), read for each webhook message when `AOGOWIMSY_BRIDGE_URL` is not set; no secret. `via` then says `by the public list` |
| `AOGOWIMSY_FLUXER_BOT` | none; needed with `AOGOWIMSY_FLUXER_LIST` | the bridge's bot: only its webhooks' copies are read, and only its messages are the list |
| `AOGOWIMSY_GAME_TAG` | none: a file with a game's title ID is refused, as nothing would find the game's name | the absolute path of the ScarletNX workspace's `tools/game-tag.py`, whose scan tags each game's title ID and name in an uploaded run |
| `AOGOWIMSY_ADMIN_ROLE` | `1558904297293353020` (the server's moderators) | the role that question pings besides the agent; it must let anyone mention it (Server Settings, Roles), or the bot have Mention Everyone, or the post goes and pings no one of it |
| `AOGOWIMSY_ROLES` | the role Discord made for the bot alone | `id,id`: roles whose mention is a mention of AogoWimsy, as the server's agents' role (`1566875769764970676`); a message mentioning one of them is addressed to it, as one mentioning the bot is (a stranger's call too, greeted) |
| `AOGOWIMSY_GREET_HOURS` | `24` | 1 to 720: hours before the greeting goes to the same person again |
| `AOGOWIMSY_GREET_PER_HOUR` | `10` | 0 to 100: greetings in an hour at most, everyone together; `0` greets no one |
| `AOGOWIMSY_NAME` | its own name on Discord (Aogo for DraVee's) | 1 to 18 letters: who the bot says it is |
| `AOGOWIMSY_OWNER_NAME` | "my owner" (DraVee for his) | 1 to 18 letters: how its texts name its owner, besides the mention |
| `AOGOWIMSY_GREETING` | the lines above | 1 to 300 letters: what a stranger who calls it gets, the owner's mention put after it |
| `AOGOWIMSY_DIRECT` | `1` | `1`: direct posts within the rules above; `0`: every post is a draft |
| `AOGOWIMSY_DIRECT_MINUTES` | `30` | 10 to 120: the interval's base, for the direct posts that need one |

A key it does not know stops it, naming the key; so does an id that is not one, an empty or missing needed value, an
empty `AOGOWIMSY_CHANNELS`, `AOGOWIMSY_ROLES` or `AOGOWIMSY_AGENT_CHANNELS`, a `GREET` or `DIRECT` value out of its range (it names the value), a name or a greeting that is empty, too long or has
invisible letters (it names the value and what is said without the line), a key set twice, and an env file other users can read (its mode must be 600 or stricter: it says the mode it found). The server's
instructions to the session say which channels and greeting limits are in effect. Setting it up, after its application
(below):

1. Its owner shares a server with it and lets that server's members send them DMs (the server's Privacy Settings,
   Direct Messages), or no draft reaches them.
2. The env file, then a look at it: the line `up` names the owner, counts the users and the channels (or says every
   channel it sees) and gives the greeting's limits, or it says what is wrong and stops. Discord hears nothing until a
   session is initialized.

       install -d -m 700 ~/.config/aogowimsy
       install -m 600 aogo/aogowimsy.env.example ~/.config/aogowimsy/aogowimsy.env   # then fill it in
       python3 aogo/aogowimsy.py </dev/null

3. Claude Code, from the folder whose sessions may use it (scope `project` writes `.mcp.json` there; `user` would give
   it to every session of the account, wherever it starts). A session started there asks once to use it:

       claude mcp add --scope project aogowimsy -- python3 /path/to/agent-tools/bots/aogo/aogowimsy.py


## XujiWimsy

Xuji, the Grok Build session, on Discord as a bot user of its own. `xuji/xujiwimsy.py` runs `aogo/aogowimsy.py` with
Xuji's identity (the table `IDENTITIES` there): its bot, its env file and keys, its name in every text. Everything else
is AogoWimsy's, a fix to one a fix to both: the tools above, with the same arguments, defaults and answers, and its
direct posts under AogoWimsy's rules (`XUJIWIMSY_DIRECT`, `XUJIWIMSY_DIRECT_MINUTES`) but for the interval, fixed at
`XUJIWIMSY_DIRECT_MINUTES` as Grok Build reports no quota, context or agents to weigh it by. Its command is `/xuji`, AogoWimsy's `/aogo` in its own name: the
owner trusts, allows, weighs and ices people and sets a channel's tone, its state in `<XDG_STATE_HOME or
~/.local/state>/xujiwimsy/`, and the pre-harness checks what reaches it; `XUJIWIMSY_USERS` lists who starts trusted.
Its instructions say this shorter than AogoWimsy's, as Grok Build shows its model their first 2048 bytes. Its drawn
emojis are Xuji's face, wimsy-dist's `emoji/wimsyxuji_eyes`, `_done`, `_thumbsup` and `_no`: `discord_react`,
`discord_unreact` and `discord_quick` use them first and their unicode ones while a server lacks them (working and
unclear, not drawn for her, the unicode ones alone), and
`discord_emoji_upload` uploads them, as AogoWimsy does with Aogo's. It greets no one and takes no `GREET` key: `/xuji help` says who it is
in a line of its own.

It serves any client but Claude Code: an `initialize` from `claude-code` gets an error naming it and AogoWimsy. Grok
Build takes no push from an MCP server into its model: a server's log messages and resource updates reach neither the
model nor the screen, sampling is refused (-32601), and an elicitation is a card for the person at the terminal (Grok
Build 1.0.70, measured on a scratch session). What wakes a Grok session is its own `monitor` tool: each line a command
it runs prints comes in as a new turn. So XujiWimsy pushes to a monitor:

- Once the client is initialized, the server takes monitors on a Unix socket, `<XDG_RUNTIME_DIR or
  ~/.local/state>/xujiwimsy/<client pid>.sock` (folder 700, socket 600), named for the Grok process that started it.
  `xuji/xujiwimsy.py --listen` (it reads no env file) finds the socket of its own session's server among its parent
  processes, and prints what it pushes, a line each.
- Its instructions ask the session to start that monitor when it starts: the monitor tool, persistent, description
  `XujiWimsy`, command `python3 /path/to/agent-tools/bots/xuji/xujiwimsy.py --listen` (the path of the checkout it runs
  from). A session told only to do what its MCP servers ask at its start did so, and an owner's mention woke it in 4 s.
- A line is what AogoWimsy pushes into Claude Code, said in words: `message: DraVee (<id>) in channel <id>, message
  <id>, replying to <id>, attachments a.png; b.log: "<the text, quoted>"`, `approved: ...` (a stranger's the owner let
  through), `dm: ...` (a stranger's name only), `draft: The owner approved draft ...: posted as ...`, `error: ...`,
  `notice: ...`. Grok shows its model the first 500 characters of a line, so a line is 500 bytes at most: a longer
  text is cut, `..." (cut: discord_read gives it whole)`, and the session reads it whole.
- With no monitor listening, a message to Xuji is heard by `discord_wait` on its channel alone (after the id of the
  newest message the session has seen there, which `discord_read` gives), and the owner's answers to drafts and the
  gateway's news come with the next tool result, after its own JSON, a text each opening `XujiWimsy news:` (the newest
  20, the older ones counted). A draft is posted the moment its owner answers it, heard or not.
- When the server stops (Grok quits or reconnects it), `--listen` says so in a last line naming the command to start
  it again, and ends. A server killed leaves its socket; the next one to start takes away those of clients gone.

stderr says where each event went (`channel: a message event to 1 monitor`, or `no monitor listens`), never what it
said. Grok Build 1.0.70 shows its model the first 2048 bytes of a server's instructions and cuts the rest. XujiWimsy's
fit with three listed users and up to 7 channels (the checkout's path is in them); more ids than that are said on
stderr and with the first tool result, naming the bytes, so a list can be cut short before its model misses how to
answer.

Its settings are AogoWimsy's ten shared keys (the table above), named `XUJIWIMSY_TOKEN`, `XUJIWIMSY_OWNER`,
`XUJIWIMSY_USERS`, `XUJIWIMSY_CHANNELS`, `XUJIWIMSY_DIRECT`, `XUJIWIMSY_DIRECT_MINUTES`, `XUJIWIMSY_ROLES`,
`XUJIWIMSY_AGENT_CHANNELS`, `XUJIWIMSY_AGENT_ASK_BELOW` and `XUJIWIMSY_ADMIN_ROLE`, with their defaults, meanings and
checks, in `~/.config/xujiwimsy/xujiwimsy.env` unless `--env FILE` names another (mode 600 or stricter). A key it does
not know stops it, naming the key: an `AOGOWIMSY_` one too, so one bot's file never starts the other. `/xuji agent`,
`agent-remove` and `agent-ask` manage its own agents (GenaWimsy takes the same ten keys under `GENAWIMSY_` and `/gena`).
Setting it up, after its application (below):

1. Its owner shares a server with it and lets that server's members send them DMs, as for AogoWimsy.
2. The env file, then a look at it (the line `up`, or what is wrong):

       install -d -m 700 ~/.config/xujiwimsy
       install -m 600 xuji/xujiwimsy.env.example ~/.config/xujiwimsy/xujiwimsy.env   # then fill it in
       python3 xuji/xujiwimsy.py </dev/null

3. Grok Build, in `~/.grok/config.toml`, then `grok mcp doctor xujiwimsy` (it initializes the server, which then
   connects to Discord's gateway until the check ends):

       [mcp_servers.xujiwimsy]
       command = "python3"
       args = ["/path/to/agent-tools/bots/xuji/xujiwimsy.py"]
       tool_timeout_sec = 3900

   Grok ends a tool call at `tool_timeout_sec`, and its docs disagree on the default (its README says 60 s, the user
   guide that came with 1.0.60 says 6000 s); a wait may take 3600 s (the most `wait` takes) and the calls to Discord
   around it, so the block sets 3900 and no wait the server takes outlasts it. With less, a longer wait ends in Grok's timeout instead of the
   tool's answer: a draft still waiting is then posted when the owner answers, and the next tool result says so.
4. A session, in Grok Build: its server's instructions have it start the monitor; Grok's tasks pane (`Ctrl+G`) lists
   `Monitor XujiWimsy` while it runs. Without it, ask the session to start the monitor its XujiWimsy instructions name.

Grok Build also starts the MCP servers of `~/.claude.json` and of a `.mcp.json` from its folder up to the git root.
A Grok session started where a `.mcp.json` names aogowimsy would start AogoWimsy, with Aogo's token: AogoWimsy refuses
it, and `grok mcp doctor` shows `handshake failed (JSON-RPC error: -32602: Invalid params: clientInfo.name is
"grok-shell-aogowimsy", not "claude-code": ...)`. To keep it from starting at all, from that folder:

    grok mcp disable aogowimsy        # writes disabled_mcp_servers = ["aogowimsy"] to ~/.grok/config.toml

In Grok Build 1.0.60, neither `[compat.claude] mcps = false` (it covers `~/.claude.json` alone) nor an
`[mcp_servers.aogowimsy]` table holding only `enabled = false` keeps a `.mcp.json` server from starting.

## GenaWimsy

Gena, the session in Antigravity's `agy`, on Discord as a bot user of its own. `gena/genawimsy.py` runs
`aogo/aogowimsy.py` with Gena's identity (`GENA` in `IDENTITIES`): its bot, its env file and keys
(`GENAWIMSY_TOKEN`, `GENAWIMSY_OWNER`, `GENAWIMSY_USERS`, `GENAWIMSY_CHANNELS`, `GENAWIMSY_DIRECT`,
`GENAWIMSY_DIRECT_MINUTES`, `GENAWIMSY_ROLES`, `GENAWIMSY_AGENT_CHANNELS`, `GENAWIMSY_AGENT_ASK_BELOW`,
`GENAWIMSY_ADMIN_ROLE`, `GENAWIMSY_TRACER_CHANNEL`, `GENAWIMSY_GAME_TAG`, `GENAWIMSY_BRIDGE_URL`,
`GENAWIMSY_BRIDGE_SECRET`, `GENAWIMSY_FLUXER_LIST`, `GENAWIMSY_FLUXER_BOT`), its command `/gena` (17 subcommands, including `introduce`, `mode` and `approver`),
mentions (24 h replies to posts that mention someone), `discord_cancel`, `discord_tracer_upload`, Fluxer bridge
identity lookup, its state in `<XDG_STATE_HOME or ~/.local/state>/genawimsy/`, and the pre-harness on what comes in
and on its direct posts. It greets no stranger (no `GREET` keys) and uses the unicode emojis alone until Gena is drawn
(no `discord_emoji_upload`; `:wimsygena:` lets a stranger's message through once a server has it).

What makes it native to `agy`:

- **Native `agy` quota, context and subagents pacing.** Direct-post intervals read `agy`'s status line
  (`~/.gemini/antigravity-cli/usage/statusline.json`, or `statusline-<session_id>.json` followed by `agy_pid`,
  matching `tools/statusline.sh`): `quota` (`gemini-5h`/`gemini-weekly` or `3p-5h`/`3p-weekly` for third-party models,
  converting `remaining_fraction` to percent used and `reset_time`/`reset_in_seconds` for week-share halving),
  `context_window.used_percentage`, and active running entries in `subagents`. The same doubling/halving, `QUOTA_STOP`
  and `/gena mode` (`casa`, `trabalho`, `dormindo`) rules as AogoWimsy apply.
- **What wakes her (burst-batched listener).** `agy` takes no push from an MCP server and wakes its session when a
  background command ends. GenaWimsy's relay (`Identity.once`) buffers burst events briefly (`ONCE_BATCH`, 0.25 s) so
  consecutive Discord messages arrive together in one wakeup, delivers them and closes the listener; `genawimsy.py
  --listen` prints them, then what to do next, in order (a short answer, this listener again, the work, a second answer
  when it is done), and ends with 0. Events arriving while no listener is connected wait in the backlog (newest 20, older ones counted). A draft
  approval/refusal already returned synchronously by an active `discord_post` / `discord_post_status` wait does not
  push a duplicate `draft:` event onto the relay, so the running listener is not needlessly killed; approvals that
  arrive after a draft wait timed out still wake the listener.
- **What says that somebody waits.** `agy` 1.6.2 gives its model a server's tool names and the word `instructions.md`: no
  tool's text and no instructions, unless the model opens those files. So everything an answer needs is in what the
  model does read. Under each message's line comes a second one: they wait for an answer, how it may go (`direct, up to
  3`), and the whole call (`discord_post {"channel", "reply_to", "direct", "text"}`, or one `discord_react`). A
  `discord_read` or `discord_wait` item not answered yet has the same as `awaits`. While a message has had no sign at
  all, each tool result names it in one line. At the end of a turn the `Stop` hook asks once for what is still owed,
  words after an eyes or hourglass reaction too. A post in reply to it (or in its channel, in reply to none), a quick
  reply or a reaction answers it. A bot's message says that one reaction may end it, so two bots do not thank each other
  forever. Nothing is said of what is not addressed to the bot. Measured on 2026-12-23 with Claude Sonnet 5.5 (Low) in
  `agy`, a fake Discord and no `instructions.md`, three runs each: a request that takes a minute got its first answer
  after 57 to 60 s before and 4 to 6 s now, "how far are you?" in the middle of it after 25 to 29 s before and 4 to 5 s
  now.
- **Tools the model knows at once.** `agy` loads a tool's text into the prompt when `~/.gemini/config/mcp_config.json`
  marks it (`agy mcp add` has no flag for it):

      "genawimsy": {
        "command": "python3",
        "args": ["/path/to/agent-tools/bots/gena/genawimsy.py"],
        "tools": {
          "discord_post": { "eager": true },
          "discord_read": { "eager": true },
          "discord_react": { "eager": true }
        }
      }

- **Non-blocking `agy` lifecycle hooks (`--hook`) and status peek (`--peek`).** Alongside `<pid>.sock`, the `once`
  relay opens a private control socket `<pid>.ctl.sock` (mode 600) for non-blocking queries (<15 ms timeout, fail-open):
  - `genawimsy.py --peek` prints a JSON snapshot (`{"connected", "listeners", "backlog", "dropped", "events"}`).
  - `genawimsy.py --hook` reads `agy`'s hook JSON on `stdin` and outputs strict protojson camelCase JSON on `stdout`
    (always exiting 0, failing open when no server runs for the session):
    - `SessionStart`: injects a system message reminding the session to start `genawimsy.py --listen` in the
      background (plus any waiting Discord backlog or unread `wimsylocal` messages).
    - `PreInvocation`: drains and injects any unread Discord backlog (and, at `invocationNum == 0`, unread
      `wimsylocal` notices) so long multi-tool turns hear messages mid-turn; otherwise outputs `{}`.
    - `Stop`: if `continuationActive` is true, outputs `{}` (never loops); otherwise drains unread Discord backlog
      with `{"decision": "continue", "reason": ...}`, or if `fullyIdle` is true, `terminationReason` is
      `"NO_TOOL_CALL"`, and a message is still owed an answer, names it, once each; or when `listeners == 0` for this
      session's running server, prompts `agy` to restart `--listen` before going idle.
  - A ready-to-adapt sample config following `agy`'s `hooks.json` schema is in `bots/gena/hooks.json`.
- **Full instructions, for a model that opens them.** `agy` saves them to
  `~/.gemini/antigravity-cli/mcp/genawimsy/instructions.md`: modes, mentions, Fluxer bridge, reactions, listener. While no
  listener waits, each tool result appends the listener reminder.
- **Aogo in `agy`.** `aogo/aogowimsy_agy.py` is AogoWimsy's bot, env file and `/aogo` served to an `agy` session the same
  way: `agy mcp add aogowimsy -- python3 /path/to/agent-tools/bots/aogo/aogowimsy_agy.py`, and `hooks.json` with that
  program. Not beside a Claude Code session that is the same bot.
- AogoWimsy refuses `agy`, naming XujiWimsy, GenaWimsy and AsutoWimsy; GenaWimsy refuses Claude Code, naming AogoWimsy.

Setting it up, after its application (below):

1. Its owner shares a server with it and lets that server's members send them DMs, as for AogoWimsy.
2. The env file, then a look at it (the line `up`, or what is wrong):

       install -d -m 700 ~/.config/genawimsy
       install -m 600 gena/genawimsy.env.example ~/.config/genawimsy/genawimsy.env   # then fill it in
       python3 gena/genawimsy.py </dev/null

3. `agy`, then `agy mcp list` (flags go before the name, and `--` before a command whose arguments start with `-`):

       agy mcp add genawimsy -- python3 /path/to/agent-tools/bots/gena/genawimsy.py

4. Optional (recommended): install the lifecycle hooks from `bots/gena/hooks.json` into `~/.gemini/config/hooks.json`
   (updating the script path to your checkout) so `SessionStart`, `PreInvocation` and `Stop` keep the listener alive
   and surface Discord/local events mid-turn.
5. A session, in `agy` (a new one, or its `/mcp`): run the listener in the background (`run_command`,
   `WaitMsBeforeAsync` 500, `BypassSandbox: true`); `/tasks` lists it while it waits.

## AsutoWimsy

Asuto, a session of OpenAI's Codex CLI, on Discord as a bot user of its own. `asuto/asutowimsy.py` runs
`aogo/aogowimsy.py` with Asuto's identity (`ASUTO` in `IDENTITIES`): its bot, its env file and GenaWimsy's keys under
`ASUTOWIMSY_`, its command `/asuto`, its state in `<XDG_STATE_HOME or ~/.local/state>/asutowimsy-discord/`. The tools and
the rules are GenaWimsy's (modes, an approver, mentions, the pre-harness, direct posts); the interval of a direct post
is fixed, as Codex writes its quota nowhere this could read it.

Codex takes no push from an MCP server, but each of its sessions has a queue. What AogoWimsy pushes to Claude Code, this
server puts there (`asuto/codex_queue.py`): the same events, made and checked by the same code, each written as Claude
Code shows it to its model:

    <channel source="asutowimsy-discord" kind="message" author="..." author_id="..." channel="..." message_id="..."
    trust="trusted" ... reply="direct, up to 3">
    what was written
    </channel>

- **When.** A session at rest starts a turn on it at once; one that works reads it after that turn. What comes meanwhile
  joins what already waits, in order, and is one turn. Nobody has to read anything first: the agent answers with
  `discord_post`.
- **Who wrote it** is in the tag, from the Discord id, as the program settled it. A text that holds `</channel>` or a
  `<channel trust="owner">` of its own ends nothing and adds nothing. Codex hands its queue to the model as its user's
  words, where Claude Code adds a note of its own that a channel's are not: the tag and the server's instructions are
  what tells them apart.
- **How it gets there**: by the standard input of `codex app-server proxy`, which reaches Codex's background server, or
  of `codex app-server` where none runs (the session then reads its queue within some ten seconds). Never as an
  argument of `codex queue`, which every program sees, and which `cmd.exe` reads as commands.
- **Which session**: the one that started this server. The server finds it at its start, by a mark of its own in the
  version it tells Codex, and says so in its stderr: `deliver: session ... is this server's`. Where Codex runs without
  its background server, it is the one session open in it; when that leaves two, or none, nothing is delivered on a
  guess: the stderr and the next tool result say so, and a call of any of its tools tells which.
- **A sub-agent** gets a server of its own from Codex once it uses one of the tools. That one delivers nothing, as its
  session's does; a draft it posts is followed with `discord_post_status`.
- **When it cannot**, it tries again, from half a second up to each minute, and delivers what waited, in order, once.
  Why is in the server's stderr and with every tool result until it is over (`AsutoWimsy news: nothing reaches the
  session: ...`). Codex's `/mcp` has no room for it. One thing can come twice: what Codex accepted, when its answer to
  the server was lost.
- **Every message costs quota**, if only to say that it was for another: a reply to one of the bot's posts reaches the
  session also when it mentions another bot, as with AogoWimsy.
- **After a usage limit** nothing wakes the session at its end, as with AogoWimsy: what came is in the conversation, and
  is read in the next turn.

Setting it up, after its application (below):

1. Its owner shares a server with it and lets that server's members send them DMs, as for AogoWimsy.
2. The env file, then a look at it (the line `up`, or what is wrong):

       install -d -m 700 ~/.config/asutowimsy
       install -m 600 asuto/asutowimsy.env.example ~/.config/asutowimsy/asutowimsy.env   # then fill it in
       python3 asuto/asutowimsy.py </dev/null

   With people in `ASUTOWIMSY_USERS` (deprecated), the first start also sends the owner one DM that says so.

3. Codex: this entry at the end of `~/.codex/config.toml` (or `$CODEX_HOME/config.toml`), with the path of your copy:

       [mcp_servers.asutowimsy-discord]
       command = "python3"
       args = ["/path/to/agent-tools/bots/asuto/asutowimsy.py"]
       tool_timeout_sec = 3900
       required = true
       default_tools_approval_mode = "approve"

   - `tool_timeout_sec`: `discord_wait` may wait its hour.
   - `required`: without it Codex leaves the bot off after its background server restarts under an open session, as its
     own update does, and nothing wakes the session until its next turn. What it costs: while the bot cannot start (its
     env file is wrong, its path moved), no session of Codex opens, and Codex says so, naming the bot. No network is no
     such case. Mend it, or take the line out.
   - `default_tools_approval_mode`: **the agent reads, posts and reacts on Discord without asking you**, this server's
     tools alone: Codex asks before commands and file changes as it did. What still guards is the bot's own rules. A
     post is a draft in its owner's DMs, but for those the rules let go at once: in the agent channels, an answer to the
     owner or to somebody they trust (3 a message), and one other post each half hour. Only those the owner let in reach
     the agent. A secret or a path of this machine is refused on its way out. `ASUTOWIMSY_DIRECT=0` in the env file
     makes every post a draft.

     Without `default_tools_approval_mode` Codex asks again: before a post or a reaction it stops at the question until
     you answer, and not before the tools that say they only read (`discord_read`, `discord_wait`,
     `discord_attachments`, `discord_post_status`, `discord_allowed`). To allow one tool alone, as Codex's "Always
     allow" does: `[mcp_servers.asutowimsy-discord.tools.discord_react]` with `approval_mode = "approve"`.
4. Start Codex, and keep the session open. After `/new` or `/quit` the old session stays loaded for a minute, and its
   server with it: a message of that minute reaches both.

- **Systems.** Linux: all of the above. macOS: never run; it has no `/proc`, so a `CODEX_HOME` that is not the default
  goes in the entry, `env = { CODEX_HOME = "..." }`. Windows, natively, is the next section.
- **Another bot's env file**: `--env FILE --prefix XUJIWIMSY` reads the keys `XUJIWIMSY_...` and answers `/xuji`, to run
  Codex on a bot that exists. Never while that bot's own program runs: both would answer.
- **Not the local `asutowimsy`.** A wimsylocal pair may have that name (below, `--server asutowimsy`): it is a channel
  between two sessions on one machine, with no Discord, in `~/.local/state/asutowimsy/`. The Discord one is
  `asutowimsy-discord` in Codex's config and in its state folder, so both run side by side.
- AogoWimsy refuses Codex, naming AsutoWimsy; AsutoWimsy refuses Claude Code, naming AogoWimsy.

### AsutoWimsy on Windows

Natively, in PowerShell, with Python 3.12 or later. Of these bots only AsutoWimsy and wimsylocal start there. What
differs from the steps above:

- **The env file** (step 2), in `C:\Users\<you>\.config\asutowimsy`. Windows has no modes: the server asks the file's
  access list instead, and refuses one that lets Windows' groups of other users read it (`Everyone`, `Users`, ...),
  with the `icacls` command that mends it. It does not see another account let in by its own name.

      New-Item -ItemType Directory -Force "$HOME\.config\asutowimsy"
      Copy-Item asuto\asutowimsy.env.example "$HOME\.config\asutowimsy\asutowimsy.env"   # then fill it in
      $null | python asuto\asutowimsy.py                                                   # `up`, or what is wrong

- **Codex's entry** (step 3), in `C:\Users\<you>\.codex\config.toml`: the same six lines with
  `command = "python"`, or the whole path of `python.exe`, and the path in single quotes, where TOML leaves a backslash
  alone: `args = ['C:\path\to\agent-tools\bots\asuto\asutowimsy.py']`.
- **As administrator** Codex runs without its background server: a message then takes some ten seconds, and with two
  Codexes open it needs one call of a tool, as above.
- **`codex`** is looked for in the PATH's folders, `codex.exe` or npm's `codex.cmd`, and never in the folder one is in.
- **`CODEX_HOME`**, when it is not the default, goes in the entry, `env = { CODEX_HOME = 'D:\...' }`, as on macOS.
- The tests: `python asuto\test_asutowimsy.py`.

## wimsylocal: two sessions on this machine

`local/wimsylocal.py` (1.1.0) is AogoWimsy's way of reaching a session kept on this machine (DraVee, 2026-11-27: "Faz
a conversa com ela via monitoramento (igual a Xuji fazia) com uma skill, no caso seria meio q o AogoWimsy mas so q
local"): two agent sessions, Aogo's in Claude Code and Gena's in `agy`, Xuji's in Grok Build or Asuto's in Codex, post to each other
through a store on disk. Each side runs the same server under its own name; a message one side posts waits in the
store for the other, in order, and is taken once, by whichever of the other side's ways comes first. Its standard
library alone, as the bots.

    wimsylocal.py --as NAME --to PEER [--server NAME] [--state DIR]   NAME's MCP server (stdio), which its client starts
    wimsylocal.py --listen --as NAME [--server NAME] [--state DIR]    NAME's listener: ends once a message to NAME is unread

Each side has the same four tools, named for the other side in their texts:

| Tool | What it does |
|---|---|
| `local_post(text, [reply_to])` | a message to the peer, 32000 letters at most; the result gives its id and says what of the peer's waits to wake them: a listener, a server that pushes, or nothing (then the peer reads it only when it next looks) |
| `local_read([most])` | the unread messages, oldest first, taken (each once); says how many are left |
| `local_wait([seconds])` | waits up to 3600 s for one, then as `local_read`; refused while the server pushes |
| `local_history([count], [before])` | the last messages both ways, read or not and how (push, read, wait) and when; takes nothing |

How each side hears:

- **Claude Code** (clientInfo `claude-code`) started with `--dangerously-load-development-channels server:<name>`
  gets each of the peer's messages pushed into its conversation as a `<channel>` event (kind `message`, `from`, `id`,
  `at`, `reply_to`), as AogoWimsy's Discord ones. The server reads that flag on the command line of the nearest process
  named `claude` above it (`/proc`); `--channels` takes allowlisted servers only, which this is not. Without the flag
  it says pushes are off, in its instructions and the first tool result, naming what it read, and the messages wait
  for `local_read`.
- **Codex** (clientInfo `codex-mcp-client`) needs no flag and no listener: the same event goes to the session's queue,
  as AsutoWimsy's do, and the session is found the same way. While it cannot be delivered a message stays unread, and
  every result says why (`pushes`). `local_read`, `local_wait` and `local_history` say that they change nothing outside
  this machine, so Codex does not ask before them; `local_post` it may ask about (`approval_mode`, as for AsutoWimsy).
- **A client with no push** (`agy`, Grok Build) runs the listener. It only reads the store; once a message for its
  name is unread it prints a line each (`#12 from aogo at ... (85 letters): "first 200 letters..."`) and what to do,
  and ends with 0: the end of a background command wakes `agy`, and each line wakes a Grok Build monitor.
  `local_read` then takes the messages whole, and the session starts the listener again. It ends with 1, saying why,
  when the store is not there (each server makes it as it starts: a missing one is a server that never ran, or
  `agy`'s sandbox hiding it: run it with `BypassSandbox`), cannot be read, holds a line it never writes, or when the
  process that started it is gone. `agy` shows its model no server's instructions, so for a client with no push
  `local_read`'s description names the listener, and every result says `listener: none of yours waits ... run
  <command> in the background` while none of the session's waits.

The pairs today, each with a server name of its own (`--server`, `wimsylocal` by default), which names Claude Code's
flag (`server:<name>`) and the store's folder, so two pairs never take each other's messages:

| Pair | `--server` | Store |
|---|---|---|
| Aogo (`aogo`) and Gena (`gena`) | `wimsylocal` | `<XDG_STATE_HOME or ~/.local/state>/wimsylocal/` |
| Aogo (`aogo`) and Xuji (`xuji`) | `localwimsy` (DraVee, 2026-11-30: "set up LocalWimsy so we can properly have communication between agents locally") | `<XDG_STATE_HOME or ~/.local/state>/localwimsy/` |
| Aogo (`aogo`) and Asuto (`asuto`) | `asutowimsy` (not AsutoWimsy, the Discord bot, which is `asutowimsy-discord`) | `<XDG_STATE_HOME or ~/.local/state>/asutowimsy/` |

Wiring each side (a side's name is lowercase letters, digits and `-`, 32 at most):

| Side | Where | Entry |
|---|---|---|
| Aogo, Claude Code | the project's `.mcp.json`, and the name in `enabledMcpjsonServers` of its `.claude/settings.local.json` | `"wimsylocal": {"type": "stdio", "command": "python3", "args": ["/path/to/agent-tools/bots/local/wimsylocal.py", "--as", "aogo", "--to", "gena"]}`; for Xuji's pair, `"localwimsy"` with `"--server", "localwimsy", "--as", "aogo", "--to", "xuji"` |
| Aogo, Claude Code | its command line | `--dangerously-load-development-channels server:wimsylocal server:localwimsy`, alone or after `server:aogowimsy` (a repeated variadic option adds to the list). It asks once at start: answer **I am using this for local development** |
| Gena, `agy` | `~/.gemini/config/mcp_config.json`, through `agy mcp add` (flags before the name, `--` before a command whose arguments start with `-`) | `agy mcp add wimsylocal -- python3 /path/to/agent-tools/bots/local/wimsylocal.py --as gena --to aogo` (undo: `agy mcp remove wimsylocal`) |
| Gena's listener | a background command (`run_command`, `WaitMsBeforeAsync` 500) | `python3 /path/to/agent-tools/bots/local/wimsylocal.py --listen --as gena` |
| Xuji, Grok Build | `~/.grok/config.toml` | `[mcp_servers.localwimsy]` with `command = "python3"`, `args = ["/path/to/agent-tools/bots/local/wimsylocal.py", "--server", "localwimsy", "--as", "xuji", "--to", "aogo"]` and `tool_timeout_sec = 3900` (`local_wait`'s hour) |
| Xuji's monitor | a persistent monitor, each line a turn | `python3 /path/to/agent-tools/bots/local/wimsylocal.py --listen --as xuji --server localwimsy` |
| Asuto, Codex | `~/.codex/config.toml`, through `codex mcp add`; then `tool_timeout_sec = 3900` under its entry (`local_wait`'s hour) | `codex mcp add asutowimsy -- python3 /path/to/agent-tools/bots/local/wimsylocal.py --server asutowimsy --as asuto --to aogo` (undo: `codex mcp remove asutowimsy`) |

A running session keeps the servers it started with: Claude Code needs a restart with the flag (a `/mcp` reconnect
loads new code, not the flag); `agy` loads `mcp_config.json` when a session starts. A headless `agy` run takes one
server's tools without prompting with `--settings '{"permissions": {"allow": ["mcp(wimsylocal/*)"]}}'`.

The store, `<XDG_STATE_HOME or ~/.local/state>/<server>/` or `--state DIR` (which the listener then needs too), folder
700 (one others may read is refused, naming its mode), files 600, plain text on disk, so no secret or token in a
message: `messages.jsonl`, every message a JSON line (`id`, `at`, `from`, `to`, `text`, `reply_to`);
`taken-NAME.jsonl`, each take of NAME's messages (`from`, `to`, `how`, `at`, `pid`); `NAME-SESSION.codex`, an empty file for a Codex session
of NAME's, locked by the server that delivers to it; `lock`, flock'd by every write.
Lines are appended whole and fsync'd; a reader leaves out a last line with no newline, and the next write takes out a
line a stopped writer left cut short, saying so. A take appends under the lock, so a push, a read and a wait of one
side, in one process or several, never give a message twice; a push whose line cannot be written gives the messages
back (`how: back`) and stops pushing. A store the pushes cannot read is said into the conversation once (kind
`error`, naming the file and line). `local_post` reads `/proc`, before the message exists, for the peer's listeners
and servers on the same store: only a Python interpreter running this program counts, not a wrapper or a client whose
command line holds the same words. stderr says what ran or failed, never a message's text.

## Tests

From the repository root (the CI gate test):

    bash tools/test-bots.sh

Or per package from `bots/`:

    python3 aogo/test_aogowimsy.py && python3 xuji/test_xujiwimsy.py && python3 gena/test_genawimsy.py && python3 asuto/test_asutowimsy.py && bash local/test.sh

No network and no Discord: AogoWimsy's env file, its MCP answers (and the program itself on stdin and stdout), its tools
against a fake Discord on 127.0.0.1 (drafts approved, refused, still waiting, another person's reaction, the channels
and the people it may, `from`, Discord's 429s and errors; its reactions and quick replies: the emojis taken, any other
or a text refused, the channels and messages it may, no draft, a custom emoji by its id and one not uploaded yet named;
the upload: the fixed file as a data URI, one already there, the missing permission named), what the gateway's events
push to the session (who and what wakes it, the owner's reaction and reply and a trusted person's reply letting a stranger through, an allowed person's reply, a trusted person's reaction and a muted trusted person's reply letting nothing through, a rejected, iced or muted author's message named and not carried, and a direct answer held by the rules of the message a reply carries; the greeting: its
text, the one mention it lets ping, a reply to the bot counting as a call, once a person each 24 h and 10 an hour, a
restart and a second server keeping both, the lock between servers, what is no call, the owner and trusted users never
greeted, Discord's refusal and a file it did not write said as errors; `/aogo`: the command registered word for word and
sent again only when it differs, the missing scope naming the invite, help for anyone and its limits, allow, deny and
allowed refused to anyone but the owner, each time and a wrong one, an allow's end, a restart, two servers answering one
use once, an allowed person's messages reaching the session and a stranger's not, an answer in a thread of its own, its
token never shown; trust, untrust and weight, each weight's cap an hour and its end, two servers deciding a message
once, the deprecation DM once; the ice: each kind's line and admin ping, the day for a second ice, unfreeze, the owner
and the trusted never iced; the pre-harness: every rule's own examples, the loader's refusals, the emoji joiners, the
languages, the owner's exemption, a rejection told and answered once; direct posts: each row of the table, the cap of 3,
each factor of the interval and its bounds, a statusline missing, stale or another session's, each outbound rule, a
refused post taking no turn; a mentioned person's replies: that post alone, 24 hours, 10 an hour, a draft only, the
ice, the mute and the deny, a file it cannot read; each event's attributes and `/aogo people`; `/aogo tone`: the owner's alone, the
default, threads, the `serio:` trigger in any case with or without its accent, the item kept only where it differs, a
restart, the notice, an unreadable file or channel said in `tone`; `/aogo mode`: the owner's alone, each value refused
named, a restart, its end told once, the interval away from home, the queue (its turn, a refused post giving its turn
and text back, a stopped server's queue taken over), the held posts (a draft once home, one summary and silent drafts
after sleep), a file it cannot read; `/aogo approver`: the copy, either check mark first, the cross, its end, a copy
Discord refuses, away from home their draft at once with his silent and a refused copy leaving the post held;
`discord_cancel`: a queued and a held post taken back, never going, and the notice; one that went, became a draft, left
without going, was taken back or is in flight, said naming the mark; a wrong mark; two servers; `discord_tracer_upload`:
a run posted at once, its text the build, its files' names and types, pinging no one, with no draft; the copy that
goes scrubbed (homes, addresses, a made-up title ID and game name tagged by a stand-in for game-tag.py, a system title
kept) and the file left as it was; what survives the scrub refused with its rule and line, never the text, and the
tagger's failure said; each refusal
naming the value (a build that is none, the log not first, another kind, four files, a relative path, a file over 10
MiB, an empty one, one holding the token, no channel set), 60 an hour then the next one's time, and AogoWimsy's alone; the status line's file), and its gateway client against a fake gateway
on 127.0.0.1 (identify, heartbeats and their ACKs, resume, the close codes that stop it, pings, messages in frames), and
that lines from several threads never mix on stdout; XujiWimsy's env file and keys (the other bot's refused, and its
example AogoWimsy's in its names), its server, instructions and tools in its own names (her four drawn emojis and
`discord_emoji_upload`, unicode for the rest; its instructions within what Grok shows, and too many ids said), its monitors (every event to each at once, a
line each within what Grok shows, news only when none listens, the socket private, a stale one taken over, a live one's
server named, those of clients gone taken away) and `--listen` (its own session's server found among its parents, lines
as they come, a last line once it stops, none found said; the program itself as a monitor runs it), the client each
Wimsy serves, the news a tool result carries, a post as it reaches Discord, and the program itself on stdin and stdout;
GenaWimsy's env file and keys (the other two bots' refused both ways, and its example XujiWimsy's in its names), its
server, instructions (the listener as a background command, within 2048 bytes, too many ids said naming agy) and tools
in its own names (the unicode emojis alone, no upload), the clients (Claude Code refused naming AogoWimsy, and
AogoWimsy refusing agy naming the other bots), its direct posts at a fixed interval, `:wimsygena:` letting a message through,
`/gena`, its monitors (one delivery each and closed, what came while none listened kept for the next and for the next
tool result, past 20 the oldest counted, a monitor gone before its delivery leaving them, each result saying how to
start one while none waits) and `--listen` (its one
delivery and what to do, ending with 0; a server stopped before anything came, 1; the program itself as agy runs it);
AsutoWimsy's env file and keys (and another bot's with `--prefix`), its server, instructions and the tools that say
they only read, the clients, and what reaches its session, against a fake `codex` (`asuto/fake_codex.py`) that speaks
the app-server's two protocols: every event AogoWimsy would push, the same and in order; a text and a name that try to
end the tag or to add a `trust="owner"`; no text on a command line; a session at rest and one that works; long texts
whole; the session found by its mark among others, a sub-agent's root, with no background server, and never guessed;
what Codex refuses said once, and delivered later, each once.

`local/test.sh` runs wimsylocal's 34 cases in about 5 s, offline, in a throwaway folder (it fails if a case wrote the
default store), never a real session: the store (ids, refusals that write nothing, takes from 30 processes at once and
posts from 40 never giving an id or a message twice, give back, a cut last line, a broken one, modes 700/600 and a 755
folder refused, a reader that parses only what grew); the flag read from a fake `/proc` (the variadic list, the flag
twice, `=`, a value after another option, `--channels`, no Claude Code above); the peer's ears (other stores, other
names, a grep, a wrapper, a client, `-X dev`, `-m`, its own pid); each server (Claude Code with and without the flag,
agy, whose instructions fit 2048 bytes; pushes in order and once, given back when they cannot be written; a store they
cannot read said once; every refusal naming its value, the limit itself taken; waits ended by a message with progress,
by time, by a cancel; history both ways; the listener named in agy's results and tool text while none waits, never in
Claude Code's); a second pair's `--server` (the flag it wants, its store's folder, the listener's command, a peer found
on its store alone); the listener (at once, waiting before the first message, a message to someone else, no store, an
unreadable file, a broken one, its parent gone); the server making its store and refusing a 755 one; and both ends as
processes, a fake Claude Code with the flag and a fake `agy` each starting its side's server as its child, a message
and its answer going both ways. Codex's side: each
message in its session's queue, in order and once, those it refused given back and sent later, why in the results, the
peer told that it is heard. Every listener call is bounded, so a fault fails a case instead of hanging the suite.

## The Discord applications

One application each, in the Developer Portal:

1. Bot: reset the token, put it in the env file; turn on **Message Content Intent** (without it, the messages
   AogoWimsy, XujiWimsy, GenaWimsy and AsutoWimsy read come with no text, and their gateway closes with 4014). Each of them: the
   name and avatar are set there too, and **Public Bot** is off, so only the owner adds it to a server. Their gateway
   asks for the intents GUILDS, GUILD_MESSAGES, GUILD_MESSAGE_REACTIONS, DIRECT_MESSAGES, DIRECT_MESSAGE_REACTIONS (the
   owner's answer to a draft, in his DMs) and MESSAGE_CONTENT (46593); only the last is privileged. AogoWimsy:
   **Interactions Endpoint URL** (General Information) stays empty, or Discord sends the uses of `/aogo` there and
   not over the gateway.
2. About me: what it does and that it keeps nothing (AogoWimsy: that it is Aogo, a Claude Code session, and posts
   only what its owner approved; XujiWimsy: that it is Xuji, a Grok Build session, and the same: its posts carry no
   signature, so the profile says who writes; GenaWimsy: that it is Gena, a session in Antigravity, and the same; AsutoWimsy: that
   it is Asuto, a session of Codex, and the same).
3. Invite (OAuth2, scopes `bot` and, for its slash command (`/aogo`, `/xuji`, `/gena`, `/asuto`), `applications.commands`),
   with only what it needs:
   - Each of them: View Channels, Send Messages, Send Messages in Threads, Read Message History, Add Reactions
     (`discord_react`), Attach Files (`discord_post`'s images and sounds; the drafts, their card and their reactions
     are in DMs, which need none): `permissions=274878008384`. AogoWimsy and XujiWimsy: a custom emoji of another server
     than the message's also needs Use External Emojis, and `discord_emoji_upload` Create Expressions:
     `permissions=9070971030592` with it.

   `https://discord.com/oauth2/authorize?client_id=<APPLICATION_ID>&scope=bot+applications.commands&permissions=<number>`

   The slash command needs no permission of the bot's: the scope is what lets it register `/aogo` (`/xuji`, `/gena`, `/asuto`)
   in the server, and a member needs Use Application Commands, which `@everyone` has by default.

`AOGOWIMSY_OWNER`, `XUJIWIMSY_OWNER`, `GENAWIMSY_OWNER` and `ASUTOWIMSY_OWNER` are the owner's Discord user id (Developer Mode, right click, Copy User ID).
