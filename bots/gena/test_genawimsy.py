#!/usr/bin/env python3
"""genawimsy.py without Discord or the network: what makes GenaWimsy Gena's (its env file and keys, its server's
name, no claude/channel, its instructions, its tools in its names, the unicode emojis, :wimsygena:), the client each
Wimsy serves, its fixed direct interval, and what agy needs: a monitor that ends on what it gets (the relay's one
delivery a monitor, the backlog that waits for the next, --listen ending with 0), down to the program on stdin and
stdout. AogoWimsy's suite tests the code they share; its fake Discord serves here too."""

import contextlib
import datetime
import io
import json
import os
import re
import socket
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'aogo'))
import aogowimsy as aw
import test_aogowimsy as base  # its fake Discord, clock and constants

TOKEN, OWNER, FRIEND, STRANGER, BOT = base.TOKEN, base.OWNER, base.FRIEND, base.STRANGER, base.BOT
GENERAL, HELP, OTHER, DM, GUILD = base.GENERAL, base.HELP, base.OTHER, base.DM, base.GUILD
YES = aw.YES
# agy's clientInfo is not known here (nothing of it was captured): any name but Claude Code's is served the same
AGY = {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'antigravity', 'version': '1'}}
GROK = {
    'protocolVersion': '2025-11-25',
    'capabilities': {},
    'clientInfo': {'name': 'grok-shell-aogowimsy', 'version': '1'},
}
CLAUDE = base.INITIALIZE
GOOD_ENV = base.GOOD_ENV.replace('AOGOWIMSY_', 'GENAWIMSY_').replace('# AogoWimsy', '# GenaWimsy')
KNOWS = 'GENAWIMSY_TOKEN, GENAWIMSY_OWNER, GENAWIMSY_USERS, GENAWIMSY_CHANNELS'


def initialize(server, params):
    return server.handle({'jsonrpc': '2.0', 'id': 0, 'method': 'initialize', 'params': params})


def until(check, what, seconds=5.0):
    end = time.monotonic() + seconds
    while not check():
        if time.monotonic() > end:
            raise AssertionError(f'{what} did not happen in {seconds} s')
        time.sleep(0.01)


class EnvFile(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)

    def refused(self, text, identity=aw.GENA, mode=0o600):
        with self.assertRaises(aw.Refused) as caught:
            aw.read_settings(base.write_env(self.folder.name, text, mode, 'bot.env'), identity)
        self.assertNotIn(TOKEN, str(caught.exception))
        return str(caught.exception)

    def test_its_file_takes_the_genawimsy_keys_with_aogowimsys_meanings(self):
        path = base.write_env(self.folder.name, GOOD_ENV, name='genawimsy.env')
        settings = aw.read_settings(path, aw.GENA)
        self.assertEqual(settings, aw.Settings(TOKEN, OWNER, frozenset({FRIEND}), frozenset({GENERAL, HELP}), aw.GENA))
        self.assertEqual(aw.GENA.env, '~/.config/genawimsy/genawimsy.env')
        self.assertEqual(aw.GENA.direct_keys, ('GENAWIMSY_DIRECT', 'GENAWIMSY_DIRECT_MINUTES'))

    def test_another_bots_key_in_its_file_stops_it_naming_the_key_and_the_reverse(self):
        said = self.refused(GOOD_ENV + f'XUJIWIMSY_TOKEN={TOKEN}\n')
        self.assertIn(f'line 7: XUJIWIMSY_TOKEN is not a key GenaWimsy knows; it knows {KNOWS}', said)
        self.assertIn('line 2: AOGOWIMSY_TOKEN is not a key GenaWimsy knows', self.refused(base.GOOD_ENV))
        said = self.refused(GOOD_ENV, aw.XUJI)
        self.assertIn('line 2: GENAWIMSY_TOKEN is not a key XujiWimsy knows', said)
        self.assertIn('line 2: GENAWIMSY_TOKEN is not a key AogoWimsy knows', self.refused(GOOD_ENV, aw.AOGO))
        for key in ('GENAWIMSY_GREET_HOURS', 'GENAWIMSY_GREET_PER_HOUR'):  # it greets no one
            self.assertIn(f'line 7: {key} is not a key GenaWimsy knows', self.refused(GOOD_ENV + f'{key}=24\n'))

    def test_its_example_has_only_known_keys_and_stops_at_the_first_empty_key(self):
        text = (HERE / 'genawimsy.env.example').read_text()
        self.assertIn('GENAWIMSY_TRACER_CHANNEL', text)
        self.assertIn('GENAWIMSY_GAME_TAG', text)
        self.assertIn('GENAWIMSY_BRIDGE_URL', text)
        self.assertIn('GENAWIMSY_BRIDGE_SECRET', text)
        for found in re.findall(r'^#?\s*(GENAWIMSY_[A-Z_]+)=', text, re.MULTILINE):
            self.assertIn(found, aw.GENA.keys)
        example = base.write_env(self.folder.name, text, name='example.env')
        with self.assertRaisesRegex(aw.Refused, 'GENAWIMSY_TOKEN is empty, and GenaWimsy needs it'):
            aw.read_settings(example, aw.GENA)


class WithGena(base.WithDiscord):
    """GenaWimsy's tools through its server, initialized by agy, against the fake Discord"""

    def setUp(self):
        super().setUp()
        self.agy_home = tempfile.TemporaryDirectory(prefix='ga-')
        self.addCleanup(self.agy_home.cleanup)
        self.now = 1_750_000_000.0
        self.settings = self.settings._replace(identity=aw.GENA)
        self.bot = aw.Wimsy(
            self.settings,
            aw.Discord(TOKEN, self.clock, self.api, identity=aw.GENA),
            self.clock,
            state=self.state,
            environ={'AGY_CONFIG_DIR': self.agy_home.name},
        )
        self.bot.client_pid = None  # tests never read the host's ~/.gemini/antigravity-cli/usage/statusline.json
        self.bot.store.now = lambda: self.now
        self.server = aw.Server(self.bot, aw.instructions(self.bot.settings), self.sent.append)
        self.assertIn('result', initialize(self.server, AGY))

    def agy_status(
        self,
        *,
        week_rem=0.6,
        five_rem=0.7,
        tp_week_rem=1.0,
        tp_five_rem=1.0,
        context=20.0,
        gone=0.3,
        age=5,
        session='conv-1',
        agy_pid=None,
        model='Orchestrator (Neon)',
        subagents=(),
        use_reset_in_seconds=False,
        path=None,
        quota=None,
    ):
        """write an agy statusline.json (or path) matching agy's real schema"""
        path = Path(path) if path else self.bot.statusline
        path.parent.mkdir(parents=True, exist_ok=True)
        resets_at = self.now + (1.0 - gone) * aw.WEEK
        reset_iso = datetime.datetime.fromtimestamp(resets_at, datetime.UTC).strftime('%Y-%m-%dT%H:%M:%SZ')
        week_bucket = {'remaining_fraction': week_rem}
        if use_reset_in_seconds:
            week_bucket['reset_in_seconds'] = resets_at - (self.now - age)
        else:
            week_bucket['reset_time'] = reset_iso
        if quota is None:
            quota = {
                'gemini-5h': {'remaining_fraction': five_rem, 'reset_in_seconds': 3600},
                'gemini-weekly': week_bucket,
                '3p-5h': {'remaining_fraction': tp_five_rem},
                '3p-weekly': {'remaining_fraction': tp_week_rem, 'reset_time': reset_iso},
            }
        data = {
            'session_id': session,
            'conversation_id': session,
            'model': {'id': model, 'display_name': model},
            'context_window': {'used_percentage': context},
            'quota': quota,
            'product': 'antigravity',
            'subagents': list(subagents),
        }
        if agy_pid is not None:
            data['agy_pid'] = agy_pid
        path.write_text(json.dumps(data), encoding='utf-8')
        os.utime(path, (self.now - age, self.now - age))
        return path


class Handshake(WithGena):
    def test_its_server_info_and_no_claude_channel(self):
        result = initialize(aw.Server(self.bot, 'test', self.sent.append), AGY)['result']
        self.assertEqual(result['serverInfo'], {'name': 'genawimsy', 'title': 'GenaWimsy', 'version': aw.VERSION})
        self.assertEqual(result['capabilities'], {'tools': {}})

    def test_its_instructions_are_full_and_say_to_run_its_listener_as_a_background_command(self):
        said = aw.instructions(self.settings)
        self.assertTrue(
            said.startswith(f'GenaWimsy is Gena on Discord. Every post is a draft its owner (Discord user {OWNER})')
        )
        for expected in (
            '/gena trust and untrust; GENAWIMSY_USERS lists who starts trusted',
            '/gena mode says where the owner is',
            '/gena approver:',
            'discord_cancel takes either back by its mark',
            'kind="mentioned", draft only',
            f'{aw.HOURGLASS} working on it, {aw.QUESTION} unclear',
            f'Discord reaches you through a listener: at the start, run `python3 {HERE / "genawimsy.py"} --listen` in '
            'the background (run_command, WaitMsBeforeAsync 500). It ends with what came, a line each (a text cut short '
            'is whole in discord_read), which wakes you; give a short answer, run it again, then do the work, and '
            'answer again when it is done (what comes meanwhile waits). '
            "Without it, discord_wait hears a channel. The owner's DMs with GenaWimsy are the channel of a draft's link.",
        ):
            self.assertIn(expected, said)
        self.assertNotIn('monitor tool, persistent', said)
        for other in ('Aogo', 'Xuji', 'xuji', '<channel>', 'wimsyaogo'):
            self.assertNotIn(other, said)

    def test_grok_truncation_does_not_apply_to_agy_while_xuji_keeps_it(self):
        many = self.settings._replace(channels=frozenset(f'1300000000000000{n:03d}' for n in range(30)))
        said = aw.instructions(many)
        self.assertGreater(len(said.encode()), aw.GROK_SHOWS)
        self.assertTrue(said.endswith('which saves them and gives their paths.'))
        self.assertIsNone(aw.cut_by_grok(many, said))
        xuji = many._replace(identity=aw.XUJI)
        self.assertIn('bytes and Grok Build shows its model the first 2048: the end', aw.cut_by_grok(xuji, said))

    def test_its_tools_match_aogos_less_drawn_emoji_upload_with_any_emoji(self):
        gena, aogo = aw.tool_list(aw.GENA), aw.tool_list(aw.AOGO)
        self.assertEqual(
            [tool['name'] for tool in gena], [t['name'] for t in aogo if t['name'] != 'discord_emoji_upload']
        )
        text = json.dumps(gena, ensure_ascii=False)
        for other in ('aogo', 'xuji'):
            self.assertNotIn(other, text.lower())
        self.assertIn('GENAWIMSY_DIRECT_MINUTES (30 by default), doubled for the quota at 80%', text)
        self.assertNotIn('fixed, as its client reports no quota', text)
        tools = {tool['name']: tool for tool in gena}
        for name in ('discord_react', 'discord_unreact', 'discord_quick'):
            self.assertNotIn('enum', tools[name]['inputSchema']['properties']['emoji'])
        for name in ('discord_react', 'discord_quick'):
            self.assertIn(aw.EYES, tools[name]['description'])
            self.assertIn(aw.ANY_OTHER, tools[name]['description'])
        self.assertIn('discord_cancel', tools)
        self.assertIn('discord_tracer_upload', tools)
        self.assertEqual(
            self.server.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'})['result'], {'tools': gena}
        )

    def test_its_files_and_state_go_to_folders_of_their_own(self):
        self.assertEqual(self.bot.files.name, 'genawimsy')
        self.assertEqual(aw.state_folder('genawimsy', {'XDG_STATE_HOME': '/var/s'}), Path('/var/s/genawimsy'))
        self.assertEqual(aw.listen_command(aw.GENA), f'python3 {HERE / "genawimsy.py"} --listen')


class Clients(WithGena):
    def test_genawimsy_refuses_claude_code_naming_aogowimsy_and_serves_any_other(self):
        server = aw.Server(self.bot, 'test', self.sent.append)
        self.assertEqual(
            initialize(server, CLAUDE)['error']['message'],
            'Invalid params: clientInfo.name is "claude-code": GenaWimsy is Gena\'s, for any client but Claude Code, '
            'which runs AogoWimsy (aogowimsy); take genawimsy out of its MCP servers',
        )
        for params in (AGY, GROK, {'protocolVersion': '2025-11-25', 'capabilities': {}}):
            self.assertIn('result', initialize(server, params))

    def test_aogowimsy_refuses_agy_naming_both_bots_another_client_runs(self):
        aogo = aw.Wimsy(self.settings._replace(identity=aw.AOGO), aw.Discord(TOKEN, self.clock, self.api), self.clock)
        error = initialize(aw.Server(aogo, 'test', self.sent.append), AGY)['error']
        self.assertEqual(
            error['message'],
            'Invalid params: clientInfo.name is "antigravity", not "claude-code": AogoWimsy is Aogo\'s, for Claude '
            'Code alone; another client runs XujiWimsy (xujiwimsy) or GenaWimsy (genawimsy) or AsutoWimsy '
            '(asutowimsy-discord) and keeps aogowimsy off (Grok Build: grok mcp disable aogowimsy; agy: agy mcp remove '
            'aogowimsy; Codex: codex mcp remove aogowimsy)',
        )


class Posting(WithGena):
    def test_its_direct_posts_pass_the_pre_harness_and_pace_from_agy_statusline(self):
        self.agy_status(week_rem=0.6, five_rem=0.7, gone=0.3)  # 40% week used >= 30% gone -> 30 min base
        said = self.error('discord_post', channel=GENERAL, text='see /home/someone/WorkDir/notes.txt', direct=True)
        self.assertIn('the pre-harness keeps this text from going direct: machine-path', said)
        got = self.tool('discord_post', channel=GENERAL, text='hello', direct=True)
        self.assertEqual((got['status'], got['direct']), ('sent', 'interval'))
        said = self.error('discord_post', channel=GENERAL, text='again', direct=True)
        self.assertIn('30 min (quota 40%)', said)

    def test_only_the_wimsygena_reaction_lets_a_strangers_message_through(self):
        self.assertEqual(aw.GENA.wimsy, 'wimsygena')
        mine = self.fake.say(GENERAL, base.BOT, 'a post of mine')
        xujis = self.fake.say(GENERAL, STRANGER, "with xuji's emoji", reply_to=mine)
        hers = self.fake.say(GENERAL, STRANGER, 'with hers', reply_to=mine)
        self.fake.react(xujis, 'wimsyxuji:600000000000000003', OWNER)
        self.fake.react(hers, 'wimsygena:600000000000000004', OWNER)
        got = self.tool('discord_read', channel=GENERAL)
        self.assertEqual([(m['id'], m['approved']) for m in got['messages']], [(mine, False), (hers, True)])
        self.assertIn("with the owner's :wimsygena: reaction", aw.instructions(self.settings))

    def test_its_command_is_gena_with_help_introduce_modes_and_mentions(self):
        ear = aw.Ear(self.bot, self.server.push, threading.Event())
        ear.hear('READY', {'user': {'id': BOT}, 'session_id': 's', 'resume_gateway_url': 'ws://127.0.0.1:9'})
        ear.hear('GUILD_CREATE', {'id': GUILD, 'channels': [], 'threads': []})
        self.assertEqual([command['name'] for command in self.fake.commands[GUILD]], ['gena'])
        options = [opt['name'] for opt in self.fake.commands[GUILD][0]['options']]
        for sub in ('help', 'introduce', 'mode', 'approver'):
            self.assertIn(sub, options)
        event = {'id': '1600000000000000002', 'type': 2, 'token': 'token-1600000000000000002', 'channel_id': GENERAL}
        event['data'] = {'name': 'gena', 'options': [{'name': 'help', 'type': 1}]}
        ear.hear('INTERACTION_CREATE', dict(event, member={'user': {'id': STRANGER}}))
        said = json.dumps(self.fake.answers['1600000000000000002'], ensure_ascii=False)
        self.assertIn(f"I'm Gena, <@{OWNER}>'s AI agent here", said)
        intro_event = dict(event, id='1600000000000000003', token='token-1600000000000000003')
        intro_event['data'] = {'name': 'gena', 'options': [{'name': 'introduce', 'type': 1}]}
        ear.hear('INTERACTION_CREATE', dict(intro_event, member={'user': {'id': STRANGER}}))
        intro = self.fake.answers['1600000000000000003']['data']['content']
        self.assertEqual(intro, aw.GENA_INTRODUCE)
        self.assertIn('docs/agents/genawimsy.md', intro)
        self.assertIn('Gena (GN40)', intro)
        self.assertLessEqual(len(intro), aw.LIMIT)
        self.assertTrue(intro.isascii(), intro)


class AgyStatusline(WithGena):
    """native agy statusline.json quota, context, subagents, session following, and modes pacing"""

    def test_missing_stale_broken_or_other_agy_statusline_holds_interval_posts(self):
        path = self.bot.statusline
        self.assertEqual(
            self.bot.pace(self.now),
            aw.Pace(None, f"{path} is missing: agy's status line writes it"),
        )
        self.agy_status(age=601)
        self.assertEqual(
            self.bot.pace(self.now),
            aw.Pace(None, f'{path} is 10 min old, 10 at most: the status line has not run since'),
        )
        path.write_text('{broken')
        os.utime(path, (self.now, self.now))
        self.assertIn('is not JSON', self.bot.pace(self.now).why)
        self.bot.session = 'conv-mine'
        self.agy_status(session='conv-other')
        self.assertEqual(
            self.bot.pace(self.now),
            aw.Pace(None, f"{path} is session \"conv-other\"'s, not this one's (conv-mine)"),
        )
        self.bot.session = None
        self.bot.client_pid = 7336
        self.agy_status(session='conv-other', agy_pid=9999)
        self.assertEqual(
            self.bot.pace(self.now),
            aw.Pace(None, f"{path} is agy 9999's, not this one's (7336)"),
        )

    def test_gemini_and_3p_quota_buckets_week_halving_and_stop_threshold(self):
        # Gemini model: reads gemini-5h / gemini-weekly, ignores 3p buckets
        self.agy_status(week_rem=0.81, five_rem=0.60, tp_week_rem=0.02, gone=0.5, model='Orchestrator (Neon)')
        # week used = 19% < 50% gone -> halved to 15 min
        self.assertEqual(self.bot.pace(self.now), aw.Pace(15, 'quota 19% with 50% of the week gone x0.5'))
        # reset_in_seconds fallback works identically when reset_time is absent
        self.agy_status(week_rem=0.81, five_rem=0.60, gone=0.5, use_reset_in_seconds=True)
        self.assertEqual(self.bot.pace(self.now), aw.Pace(15, 'quota 19% with 50% of the week gone x0.5'))
        # 5h bucket >= 80% doubles interval
        self.agy_status(week_rem=0.70, five_rem=0.15, gone=0.2)  # 5h used = 85%
        self.assertEqual(self.bot.pace(self.now), aw.Pace(60, 'quota 85% x2'))
        # >= 95% stops interval posts
        self.agy_status(week_rem=0.70, five_rem=0.04, gone=0.2)  # 5h used = 96%
        self.assertEqual(
            self.bot.pace(self.now),
            aw.Pace(None, 'quota 96% (gemini-5h): at 95% or more no interval post goes direct'),
        )
        # Third-party (Claude) model: reads 3p-5h / 3p-weekly, ignores gemini buckets
        self.agy_status(
            week_rem=0.02,
            five_rem=0.02,
            tp_week_rem=0.15,
            tp_five_rem=0.50,
            gone=0.2,
            model='Claude Opus 4.6',
        )
        self.assertEqual(self.bot.pace(self.now), aw.Pace(60, 'quota 85% x2'))
        self.agy_status(tp_week_rem=0.03, tp_five_rem=0.50, model='Claude Sonnet')
        self.assertEqual(
            self.bot.pace(self.now),
            aw.Pace(None, 'quota 97% (3p-weekly): at 95% or more no interval post goes direct'),
        )

    def test_context_and_active_running_subagents_pacing(self):
        # 2 running + 10 completed subagents -> only 2 active -> no agent doubling
        subs = [{'name': 'self', 'status': 'completed'} for _ in range(10)] + [
            {'name': 'self', 'status': 'running'} for _ in range(2)
        ]
        self.agy_status(week_rem=0.60, five_rem=0.70, gone=0.2, context=50.0, subagents=subs)
        self.assertEqual(self.bot.pace(self.now), aw.Pace(30, 'quota 40%'))
        # 3 running subagents + high context -> 30 * 2 * 2 = 120 min
        subs.append({'name': 'self', 'status': 'running'})
        self.agy_status(week_rem=0.60, five_rem=0.70, gone=0.2, context=82.5, subagents=subs)
        self.assertEqual(self.bot.pace(self.now), aw.Pace(120, 'context 82.5% x2, 3 agents x2'))

    def test_follow_session_tracks_agy_pid_across_conversations(self):
        self.bot.client_pid = 7336
        self.bot.session = 'conv-old'
        old = self.bot.statusline.with_name('statusline-conv-old.json')
        self.agy_status(session='conv-old', agy_pid=7336, age=1800, path=old)
        new = self.bot.statusline.with_name('statusline-conv-new.json')
        self.agy_status(session='conv-new', agy_pid=7336, week_rem=0.60, gone=0.2, age=5, path=new)
        other = self.bot.statusline.with_name('statusline-conv-other.json')
        self.agy_status(session='conv-other', agy_pid=9999, week_rem=0.05, age=0, path=other)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(self.bot.status_file(), new)
            self.assertEqual(self.bot.pace(self.now), aw.Pace(30, 'quota 40%'))
        self.assertEqual(self.bot.session, 'conv-new')
        self.assertEqual(
            err.getvalue(),
            f'GenaWimsy: agy 7336 runs session conv-new now, not conv-old: the interval reads {new}\n',
        )

    def test_modes_work_with_agy_statusline_and_queue_cancel(self):
        self.agy_status(week_rem=0.60, five_rem=0.70, gone=0.2, context=30.0)
        ear = aw.Ear(self.bot, self.server.push, threading.Event())
        ear.hear('READY', {'user': {'id': BOT}, 'session_id': 's', 'resume_gateway_url': 'ws://127.0.0.1:9'})
        event = {
            'id': '1600000000000000010',
            'type': 2,
            'token': 'tok-10',
            'channel_id': GENERAL,
            'member': {'user': {'id': OWNER}},
            'data': {
                'name': 'gena',
                'options': [{'name': 'mode', 'type': 1, 'options': [{'name': 'mode', 'value': 'trabalho'}]}],
            },
        }
        ear.hear('INTERACTION_CREATE', event)
        self.assertEqual(self.bot.pace(self.now), aw.Pace(10, 'mode trabalho, quota 40%'))
        self.assertEqual((self.state / aw.LINE_FILE).read_text().strip(), 'gena: trabalho')
        # First direct post goes; second is queued and can be cancelled via discord_cancel
        first = self.tool('discord_post', channel=GENERAL, text='one', direct=True)
        self.assertEqual(first['status'], 'sent')
        queued = self.tool('discord_post', channel=GENERAL, text='two', direct=True)
        self.assertEqual(queued['status'], 'queued')
        cancelled = self.tool('discord_cancel', mark=queued['mark'])
        self.assertEqual(cancelled['status'], 'cancelled')
        # High context away -> 20 min
        self.agy_status(week_rem=0.60, five_rem=0.70, gone=0.2, context=85.0)
        self.assertEqual(self.bot.pace(self.now), aw.Pace(20, 'mode trabalho, context 85% x2'))

    def test_mentions_allow_mentioned_stranger_to_reply(self):
        self.assertTrue(aw.GENA.mentions)
        self.agy_status(week_rem=0.60, five_rem=0.70, gone=0.2)
        post = self.tool('discord_post', channel=GENERAL, text=f'hey <@{STRANGER}> check this', direct=True)
        reply = self.fake.say(GENERAL, STRANGER, 'got it!', reply_to=post['message'])
        got = self.tool('discord_read', channel=GENERAL)
        self.assertIn(reply, [m['id'] for m in got['messages']])


class Monitors(WithGena):
    """agy wakes on a command's end: each monitor gets one delivery and is closed; what comes meanwhile waits"""

    def setUp(self):
        super().setUp()
        runtime = tempfile.TemporaryDirectory(prefix='gr-')  # short: a Unix socket's path has 107 bytes at most
        self.addCleanup(runtime.cleanup)
        self.stop = threading.Event()
        self.addCleanup(self.stop.set)
        self.relay = aw.relay_for(aw.GENA, os.getpid(), {'XDG_RUNTIME_DIR': runtime.name})
        self.assertTrue(self.relay.once)
        self.relay.start(self.stop, self.sent.append)
        self.server = aw.Server(self.bot, aw.instructions(self.bot.settings), self.sent.append, relay=self.relay)
        self.assertIn('result', initialize(self.server, AGY))

    def monitor(self, accepted=True):
        count = len(self.relay.peers)
        conn = socket.socket(socket.AF_UNIX)
        conn.connect(str(self.relay.path))
        self.addCleanup(conn.close)
        if accepted:
            until(lambda: len(self.relay.peers) > count, 'the relay taking the monitor')
        conn.settimeout(5)
        return conn.makefile('r', encoding='utf-8')

    def test_a_monitor_gets_one_event_and_is_closed_so_its_command_ends(self):
        first, second = self.monitor(), self.monitor()
        self.server.push('one', {'kind': 'notice'})
        self.assertEqual((first.readline(), second.readline()), ('notice: one\n', 'notice: one\n'))
        self.assertEqual((first.readline(), second.readline()), ('', ''))  # closed: the listener ends
        self.assertEqual(self.relay.peers, [])
        self.assertIn('channel: a notice event to 2 monitors', self.logs)

    def test_what_comes_while_none_listens_waits_for_the_next_monitor_and_the_next_tool_result(self):
        self.server.push('first', {'kind': 'notice'})
        self.server.push('second', {'kind': 'error'})
        self.assertIn(
            'channel: a notice event, no monitor listens: kept for the next monitor and the next tool result', self.logs
        )
        lines = self.monitor(accepted=False)
        self.assertEqual(
            [lines.readline(), lines.readline(), lines.readline()], ['notice: first\n', 'error: second\n', '']
        )
        self.assertEqual(self.relay.backlog, [])
        self.assertIn('monitors: 2 lines that waited went to a monitor', self.logs)
        later = self.monitor()  # nothing waits: it listens for the next
        self.server.push('third', {'kind': 'notice'})
        self.assertEqual(later.readline(), 'notice: third\n')
        self.assertEqual(self.relay.peers, [])  # the third went to the monitor, which was closed
        content = self.answer('discord_read', channel=GENERAL)['result']['content']
        self.assertEqual([each['text'] for each in content[1:3]], ['GenaWimsy news: first', 'GenaWimsy news: second'])

    def test_while_no_listener_waits_each_result_says_how_to_start_it_as_agy_shows_no_instructions(self):
        reminder = (
            'GenaWimsy news: no listener of yours waits, so Discord wakes no one: run '
            f'`{aw.listen_command(aw.GENA)}` in the background (run_command, WaitMsBeforeAsync 500)'
        )
        content = self.answer('discord_read', channel=GENERAL)['result']['content']
        self.assertEqual(content[-1]['text'], reminder)
        self.monitor()
        content = self.answer('discord_read', channel=GENERAL)['result']['content']
        self.assertEqual(len(content), 1)  # one waits: nothing to say

    def written(self, author=OWNER, reply='direct, up to 3', kind='message', **more):
        """a message to Gena, pushed as the gateway's: its id"""
        number = self.fake.say(GENERAL, author, 'how far are you?')
        meta = {'kind': kind, 'author': 'Ann', 'author_id': author, 'channel': GENERAL, 'message_id': number}
        self.server.push('how far are you?', meta | {'reply': reply} | more)
        return number

    def news(self, name='discord_allowed', **args):
        content = self.answer(name, **args)['result']['content']
        return [each['text'] for each in content[1:] if 'no listener of yours' not in each['text']]

    def test_a_message_says_that_it_waits_and_gives_the_whole_call_that_answers_it(self):
        lines = self.monitor()
        number = self.written()
        self.assertEqual(
            lines.readline(), f'message: Ann ({OWNER}) in channel {GENERAL}, message {number}: "how far are you?"\n'
        )
        said = lines.readline()
        self.assertTrue(said.startswith(aw.ANSWER_MARK + 'they wait for an answer (direct, up to 3). Now, in a sentence'))
        call = f'{{"channel": "{GENERAL}", "reply_to": "{number}", "direct": true, "text": "..."}}'
        self.assertIn(f'discord_post {call}', said)
        self.assertIn(f'discord_react {{"channel": "{GENERAL}", "message": "{number}", "emoji": ', said)
        self.assertEqual(lines.readline(), '')
        # what needs no answer says nothing of one
        for kind in ('notice', 'reaction', 'draft', 'dm'):
            lines = self.monitor()
            self.server.push('it', {'kind': kind, 'channel': GENERAL, 'message_id': number})
            self.assertEqual((lines.readline(), lines.readline()), (f'{kind}: it\n', ''))

    def test_a_draft_only_answer_is_not_waited_on_and_an_agents_message_may_end_with_a_reaction(self):
        meta = {'kind': 'message', 'channel': '1', 'message_id': '2'}
        for reply in ('draft only: let through', 'direct from 10:00 UTC (interval 30 min: x)', 'unknown: x', None):
            said = aw.answer_hint(meta | {'reply': reply})
            self.assertIn('{"channel": "1", "reply_to": "2", "wait": 0, "text": "..."}', said)
            self.assertNotIn('direct": true', said)
        self.assertIn('{"channel": "1", "reply_to": "2", "text": "..."}', aw.answer_hint(meta, home=False))
        self.assertIn('"direct": true', aw.answer_hint(meta | {'reply': 'direct now (interval 30 min: x)'}))
        said = aw.answer_hint(meta | {'reply': 'direct, no limit', 'trust': 'agent'})
        self.assertIn('another agent wrote this to you. When it asks for something, answer', said)
        self.assertIn('Else one reaction ends it', said)

    def test_each_result_names_what_is_not_answered_until_it_is_and_only_that(self):
        self.assertEqual(self.news(), [])
        first, second = self.written(), self.written(FRIEND)
        said = (
            f'GenaWimsy news: not answered yet: {first} (Ann, channel {GENERAL}), {second} (Ann, channel {GENERAL}). A '
            'short discord_post with its reply_to, or one discord_react on it, is enough'
        )
        self.assertEqual(self.news(), [said])
        self.assertEqual(self.news(), [said])
        self.assertTrue(self.answer('discord_react', channel=GENERAL, message=first, emoji='x')['result']['isError'])
        self.assertEqual(self.news(), [said])  # a refused call answers nothing
        got = self.news('discord_react', channel=GENERAL, message=first, emoji=aw.THUMBS)
        self.assertEqual(len(got), 1)
        self.assertNotIn(first, got[0])
        self.assertIn(second, got[0])
        self.assertEqual(self.news('discord_post', channel=GENERAL, text='on it', reply_to=second, wait=0), [])
        self.written()
        self.assertEqual(self.news('discord_post', channel=HELP, text='elsewhere', wait=0)[0][:36], said[:36])
        self.assertEqual(self.news('discord_post', channel=GENERAL, text='to all of you', wait=0), [])

    def test_any_one_emoji_is_a_reaction_and_a_quick_reply_that_answers(self):
        first, second = self.written(), self.written(FRIEND)
        party = '\U0001f389'
        got = self.news('discord_react', channel=GENERAL, message=first, emoji=party)
        self.assertNotIn(first, got[0])
        self.assertEqual(self.fake.reactions[first], {party: [BOT]})
        self.news('discord_quick', channel=GENERAL, reply_to=second, emoji=party * 2)
        self.assertEqual(self.tool('discord_quick', channel=GENERAL, reply_to=second, emoji=party)['status'], 'posted')
        self.assertEqual(self.fake.last(GENERAL)['content'], party)

    def test_a_read_message_that_waits_says_so_and_an_answered_one_does_not(self):
        first, second = self.written(), self.written(FRIEND)
        self.news('discord_react', channel=GENERAL, message=first, emoji=aw.THUMBS)
        items = {item['id']: item for item in self.tool('discord_read', channel=GENERAL)['messages']}
        self.assertNotIn('awaits', items[first])
        self.assertTrue(items[second]['awaits'].startswith('they wait for an answer'))

    def test_the_end_of_a_turn_asks_once_for_what_is_owed_and_for_the_words_after_a_seen(self):
        seen, silent = self.written(), self.written(FRIEND)
        self.assertEqual(len(self.news('discord_react', channel=GENERAL, message=seen, emoji=aw.EYES)), 1)
        self.assertNotIn(seen, self.news()[0])  # it has its sign: no more is said while the work goes on
        ask = {'hookEventName': 'Stop', 'fullyIdle': True, 'terminationReason': 'NO_TOOL_CALL'}
        environ = {'XDG_RUNTIME_DIR': str(self.relay.path.parent.parent)}

        def stop(**more):
            return aw.hook_answer(aw.GENA, ask | more, environ=environ, parent=os.getpid(), timeout=2.0)

        self.assertEqual(stop(continuationActive=True), {})
        self.relay.backlog.clear()
        self.assertNotIn('people on Discord', stop(fullyIdle=False).get('reason', ''))
        said = stop()
        self.assertEqual(said['decision'], 'continue')
        self.assertIn(f'{seen} (Ann, channel {GENERAL}): you showed that you saw it, and have not said how', said['reason'])
        self.assertIn(f'{silent} (Ann, channel {GENERAL}): not answered', said['reason'])
        self.assertIn('Then start the listener again in the background', said['reason'])
        self.assertNotIn('people on Discord', stop().get('reason', ''))  # once for each

    def test_a_message_waits_a_day_at_most_and_twenty_do(self):
        now = [0.0]
        waits = aw.Awaited(lambda: now[0])
        for number in range(25):
            waits.add({'kind': 'message', 'message_id': str(number), 'channel': '1'}, 'hint')
        self.assertEqual(len(waits.items), aw.MOST_NEWS)
        now[0] = aw.AWAITED_FOR + 1.0
        self.assertIsNone(waits.line())
        self.assertEqual((waits.items, waits.at_the_end()), ({}, []))

    def test_past_twenty_the_oldest_that_wait_go_and_the_next_monitor_is_told_how_many(self):
        for number in range(1, 24):
            self.server.push(f'n{number}', {'kind': 'notice'})
        lines = self.monitor(accepted=False)
        got = [line.rstrip('\n') for line in lines]
        self.assertEqual(got[0], 'notice: 3 older events were left out: the newest 20 waited')
        self.assertEqual((got[1], got[-1], len(got)), ('notice: n4', 'notice: n23', 21))

    def test_a_monitor_gone_before_its_delivery_leaves_the_backlog_for_the_next(self):
        self.server.push('kept', {'kind': 'notice'})
        relay = aw.Relay(self.relay.path.parent, 4242, once=True)
        relay.backlog = ['notice: kept']

        class Gone:
            def sendall(self, data):
                raise BrokenPipeError(32, 'Broken pipe')

            def close(self):
                pass

        with relay.guard:
            relay.deliver(Gone())
        self.assertEqual(relay.backlog, ['notice: kept'])
        self.assertIn('monitors: one is gone before its delivery (Broken pipe); 1 lines wait', self.logs)

    def test_once_relay_batches_burst_events_into_one_delivery(self):
        self.relay.batch = 0.08
        lines = self.monitor()
        self.assertEqual(self.relay.send('message: first'), 1)
        self.assertEqual(self.relay.send('message: second'), 1)
        self.assertEqual(self.relay.send('message: third'), 1)
        got = [line.rstrip('\n') for line in lines]
        self.assertEqual(got, ['message: first', 'message: second', 'message: third'])
        self.assertEqual(self.relay.peers, [])
        self.assertEqual(self.relay.backlog, [])

    def test_once_relay_flush_keeps_batch_in_backlog_if_peer_died(self):
        relay = aw.Relay(self.relay.path.parent, 4343, once=True, batch=0.05)

        class Gone:
            def sendall(self, data):
                raise BrokenPipeError(32, 'Broken pipe')

            def close(self):
                pass

        relay.peers = [Gone()]
        relay.send('message: one')
        relay.send('message: two')
        relay.flush()
        self.assertEqual(relay.peers, [])
        self.assertEqual(relay.backlog, ['message: one', 'message: two'])

    def test_synchronous_draft_approval_does_not_kill_listener_while_timed_out_draft_wakes_it(self):
        # Use a real sleep-able clock so verdict() waits in a background thread while Ear.drafted fires
        real_clock = aw.Clock()
        self.bot.clock = real_clock
        self.bot.discord.clock = real_clock
        ear = aw.Ear(self.bot, self.server.push, threading.Event())
        ear.hear('READY', {'user': {'id': BOT}, 'session_id': 's', 'resume_gateway_url': 'ws://127.0.0.1:9'})
        listener = self.monitor()
        result = []
        worker = threading.Thread(
            target=lambda: result.append(self.tool('discord_post', channel=GENERAL, text='sync draft', wait=10)),
            daemon=True,
        )
        worker.start()
        until(lambda: bool(self.bot.draft_waiters), 'discord_post registering draft waiter')
        draft_id = next(iter(self.bot.draft_waiters))
        dm = self.bot.dm()
        self.fake.react(draft_id, YES, OWNER)
        ear.hear(
            'MESSAGE_REACTION_ADD',
            {'channel_id': dm, 'message_id': draft_id, 'user_id': OWNER, 'emoji': {'id': None, 'name': YES}},
        )
        worker.join(5)
        self.assertEqual(len(result), 1)
        self.assertEqual(result[0]['status'], 'sent')
        # Listener is STILL connected and received NO duplicate draft: event!
        self.assertEqual(len(self.relay.peers), 1)
        self.assertEqual(self.relay.backlog, [])
        self.assertEqual(self.relay.pending, [])
        # Now test a draft whose wait timed out (wait=0): later approval DOES wake and close the listener
        waiting = self.tool('discord_post', channel=GENERAL, text='async draft', wait=0)
        self.assertEqual(waiting['status'], 'waiting')
        self.assertEqual(self.bot.draft_waiters, {})
        async_id = waiting['draft']
        self.fake.react(async_id, YES, OWNER)
        ear.hear(
            'MESSAGE_REACTION_ADD',
            {'channel_id': dm, 'message_id': async_id, 'user_id': OWNER, 'emoji': {'id': None, 'name': YES}},
        )
        line = listener.readline()
        self.assertIn(f'draft: The owner approved draft {async_id}: posted as ', line)
        self.assertEqual(listener.readline(), '')
        self.assertEqual(self.relay.peers, [])


class AogoInAgy(unittest.TestCase):
    """aogo/aogowimsy_agy.py: Aogo's bot with Gena's client side"""

    def test_it_is_aogo_for_agy_and_only_the_clients_that_wake_on_an_end_are_told_what_waits(self):
        import aogowimsy_agy

        agy = aogowimsy_agy.AOGO_AGY
        self.assertEqual((agy.title, agy.env, agy.prefix), (aw.AOGO.title, aw.AOGO.env, aw.AOGO.prefix))
        self.assertEqual((agy.claude, agy.once, agy.client, agy.status_source), (False, True, 'agy', 'agy'))
        self.assertTrue((HERE.parent / agy.program).is_file())
        first = 'Answer somebody on Discord, or write there.'
        for identity, told in ((agy, True), (aw.GENA, True), (aw.AOGO, False), (aw.XUJI, False)):
            self.assertEqual(aw.tool_list(identity)[0]['description'].startswith(first), told, identity.title)
        self.assertIn('1. a short answer to each message above, now; 2. this listener again', aw.next_steps('x', True))


class HooksAndPeek(unittest.TestCase):
    """non-blocking --peek and --hook (SessionStart, PreInvocation, Stop) with strict protojson camelCase output"""

    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix='gh-')
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.proc = self.root / 'proc'
        for pid, parent in ((300, 200), (200, 1)):
            (self.proc / str(pid)).mkdir(parents=True)
            (self.proc / str(pid) / 'stat').write_text(f'{pid} (sh) S {parent} {pid} 0 0 -1\n')
        self.state_home = self.root / 'state'
        self.environ = {'XDG_RUNTIME_DIR': str(self.root), 'XDG_STATE_HOME': str(self.state_home)}
        self.stop = threading.Event()
        self.addCleanup(self.stop.set)
        self.relay = aw.Relay(self.root / 'genawimsy', 200, once=True, batch=0.05)
        self.relay.start(self.stop, None)

    def hook(self, payload, timeout=1.0):
        return aw.hook_answer(aw.GENA, payload, environ=self.environ, proc=self.proc, parent=300, timeout=timeout)

    def write_local_message(self, msg_id=1, sender='aogo', to='gena', text='ping from aogo'):
        folder = self.state_home / 'wimsylocal'
        folder.mkdir(parents=True, exist_ok=True)
        item = {'id': msg_id, 'at': '2026-12-11T00:00:00Z', 'from': sender, 'to': to, 'text': text}
        with open(folder / 'messages.jsonl', 'a', encoding='utf-8') as out:
            out.write(json.dumps(item) + '\n')

    def test_peek_reports_listeners_and_backlog_and_disconnected_when_stopped(self):
        self.relay.send('message: queued one')
        out = io.StringIO()
        code = aw.peek_relay(aw.GENA, out, environ=self.environ, proc=self.proc, parent=300, timeout=1.0)
        self.assertEqual(code, 0)
        got = json.loads(out.getvalue())
        self.assertEqual(
            got, {'connected': True, 'listeners': 0, 'backlog': 1, 'dropped': 0, 'events': ['message: queued one']}
        )
        # peek does NOT drain backlog
        self.assertEqual(self.relay.backlog, ['message: queued one'])
        # when server is absent -> exit 1, connected False
        out2 = io.StringIO()
        code2 = aw.peek_relay(
            aw.GENA, out2, environ={'XDG_RUNTIME_DIR': str(self.root / 'empty')}, proc=self.proc, parent=300
        )
        self.assertEqual(code2, 1)
        self.assertEqual(json.loads(out2.getvalue()), {'connected': False})

    def test_session_start_injects_strict_camel_case_reminder_and_backlog(self):
        self.relay.send('message: waiting before start')
        self.write_local_message(1, 'aogo', 'gena', 'hello gena')
        ans = self.hook({'hookEventName': 'SessionStart', 'conversationId': 'c1'})
        self.assertEqual(set(ans), {'injectSteps'})
        self.assertEqual(len(ans['injectSteps']), 1)
        step = ans['injectSteps'][0]
        self.assertEqual(set(step), {'systemMessage'})
        self.assertEqual(set(step['systemMessage']), {'systemMessage'})
        msg = step['systemMessage']['systemMessage']
        self.assertIn(aw.listen_command(aw.GENA), msg)
        self.assertIn('message: waiting before start', msg)
        self.assertIn('wimsylocal has 1 unread message(s) for gena', msg)
        self.assertEqual(self.relay.backlog, [])  # drained

    def test_pre_invocation_is_silent_when_empty_and_drains_backlog_once(self):
        self.assertEqual(self.hook({'hookEventName': 'PreInvocation', 'invocationNum': 0}), {})
        self.relay.send('message: mid-turn ping')
        ans = self.hook({'hookEventName': 'PreInvocation', 'invocationNum': 2})
        self.assertEqual(set(ans), {'injectSteps'})
        msg = ans['injectSteps'][0]['systemMessage']['systemMessage']
        self.assertIn('message: mid-turn ping', msg)
        # Second invocation is silent again
        self.assertEqual(self.hook({'hookEventName': 'PreInvocation', 'invocationNum': 3}), {})
        # wimsylocal unread is injected on invocationNum == 0 only (not spammed on follow-up tool calls)
        self.write_local_message(1, 'aogo', 'gena', 'local ping')
        ans0 = self.hook({'hookEventName': 'PreInvocation', 'invocationNum': 0})
        self.assertIn('local ping', ans0['injectSteps'][0]['systemMessage']['systemMessage'])
        self.assertEqual(self.hook({'hookEventName': 'PreInvocation', 'invocationNum': 1}), {})

    def test_stop_continues_on_backlog_or_missing_listener_and_respects_continuation_active(self):
        # 1. Unread backlog -> continue with events
        self.relay.send('message: arrived right before stop')
        ans = self.hook(
            {
                'hookEventName': 'Stop',
                'fullyIdle': True,
                'continuationActive': False,
                'terminationReason': 'NO_TOOL_CALL',
            }
        )
        self.assertEqual(set(ans), {'decision', 'reason'})
        self.assertEqual(ans['decision'], 'continue')
        self.assertIn('message: arrived right before stop', ans['reason'])
        self.assertEqual(self.relay.backlog, [])
        # 2. continuationActive=True -> NEVER loops even with backlog and 0 listeners
        self.relay.send('message: should not loop')
        self.assertEqual(
            self.hook(
                {
                    'hookEventName': 'Stop',
                    'fullyIdle': True,
                    'continuationActive': True,
                    'terminationReason': 'NO_TOOL_CALL',
                }
            ),
            {},
        )
        # Drain it first so next checks test listener presence
        self.relay.backlog.clear()
        # 3. 0 listeners + fullyIdle + NO_TOOL_CALL -> continue asking to restart --listen
        ans = self.hook(
            {
                'hookEventName': 'Stop',
                'fullyIdle': True,
                'continuationActive': False,
                'terminationReason': 'NO_TOOL_CALL',
            }
        )
        self.assertEqual(set(ans), {'decision', 'reason'})
        self.assertEqual(ans['decision'], 'continue')
        self.assertIn(aw.listen_command(aw.GENA), ans['reason'])
        # 4. fullyIdle=False or USER_CANCELED -> allow normal stop
        self.assertEqual(
            self.hook(
                {
                    'hookEventName': 'Stop',
                    'fullyIdle': False,
                    'continuationActive': False,
                    'terminationReason': 'NO_TOOL_CALL',
                }
            ),
            {},
        )
        self.assertEqual(
            self.hook(
                {
                    'hookEventName': 'Stop',
                    'fullyIdle': True,
                    'continuationActive': False,
                    'terminationReason': 'USER_CANCELED',
                }
            ),
            {},
        )
        # 5. Live listener connected -> allow normal stop
        conn = socket.socket(socket.AF_UNIX)
        conn.connect(str(self.relay.path))
        self.addCleanup(conn.close)
        until(lambda: len(self.relay.peers) == 1, 'listener connecting')
        self.assertEqual(
            self.hook(
                {
                    'hookEventName': 'Stop',
                    'fullyIdle': True,
                    'continuationActive': False,
                    'terminationReason': 'NO_TOOL_CALL',
                }
            ),
            {},
        )
        # 6. Once listener closes/dies while idle, prune_peers detects it and Stop asks to restart!
        conn.close()
        ans_after_close = self.hook(
            {
                'hookEventName': 'Stop',
                'fullyIdle': True,
                'continuationActive': False,
                'terminationReason': 'NO_TOOL_CALL',
            }
        )
        self.assertEqual(ans_after_close.get('decision'), 'continue')
        self.assertIn(aw.listen_command(aw.GENA), ans_after_close.get('reason', ''))

    def test_hook_fails_open_when_server_missing_or_stdin_malformed(self):
        out = io.StringIO()
        code = aw.run_hook(
            aw.GENA,
            io.StringIO('not-valid-json{'),
            out,
            environ={'XDG_RUNTIME_DIR': str(self.root / 'none'), 'XDG_STATE_HOME': str(self.state_home)},
            proc=self.proc,
            parent=300,
        )
        self.assertEqual((code, json.loads(out.getvalue())), (0, {}))
        out2 = io.StringIO()
        code2 = aw.run_hook(
            aw.GENA,
            io.StringIO(json.dumps({'hookEventName': 'Stop', 'fullyIdle': True, 'terminationReason': 'NO_TOOL_CALL'})),
            out2,
            environ={'XDG_RUNTIME_DIR': str(self.root / 'none'), 'XDG_STATE_HOME': str(self.state_home)},
            proc=self.proc,
            parent=300,
        )
        self.assertEqual((code2, json.loads(out2.getvalue())), (0, {}))

    def test_sample_hooks_json_matches_agy_flat_event_schema(self):
        data = json.loads((HERE / 'hooks.json').read_text(encoding='utf-8'))
        self.assertIn('genawimsy', data)
        spec = data['genawimsy']
        self.assertEqual(set(spec), {'SessionStart', 'PreInvocation', 'Stop'})
        for event_name in ('SessionStart', 'PreInvocation', 'Stop'):
            handlers = spec[event_name]
            self.assertIsInstance(handlers, list)
            self.assertEqual(len(handlers), 1)
            self.assertEqual(handlers[0]['type'], 'command')
            self.assertIn('genawimsy.py --hook', handlers[0]['command'])
            self.assertIsInstance(handlers[0]['timeout'], int)
            self.assertNotIn('matcher', handlers[0])
            self.assertNotIn('hooks', handlers[0])


class Listener(unittest.TestCase):
    """--listen for agy: the lines of its one delivery, then what to do, and 0; nothing, then the server stopped, 1"""

    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix='gl-')
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.proc = self.root / 'proc'
        for pid, parent in ((300, 200), (200, 1)):
            (self.proc / str(pid)).mkdir(parents=True)
            (self.proc / str(pid) / 'stat').write_text(f'{pid} (sh) S {parent} {pid} 0 0 -1\n')
        self.environ = {'XDG_RUNTIME_DIR': str(self.root)}
        self.out = io.StringIO()
        self.stop = threading.Event()
        self.addCleanup(self.stop.set)

    def listen(self, seconds=5.0):
        """listen_to's answer, failing the test when it has none within seconds rather than hanging it"""
        got = []
        thread = threading.Thread(
            target=lambda: got.append(aw.listen_to(aw.GENA, self.out, self.environ, self.proc, parent=300)),
            daemon=True,
        )
        thread.start()
        thread.join(seconds)
        if not got:
            raise AssertionError(f'listen_to did not end in {seconds} s; it printed {self.out.getvalue()!r}')
        return got[0]

    def test_it_prints_its_one_delivery_says_to_start_it_again_and_ends_with_0(self):
        relay = aw.Relay(self.root / 'genawimsy', 200, once=True)
        relay.start(self.stop, None)
        relay.send('message: one')  # none listens: it waits
        self.assertEqual(self.listen(), 0)
        self.assertEqual(
            self.out.getvalue().splitlines(),
            [
                'message: one',
                f'GenaWimsy: start this listener again, in the background: {aw.listen_command(aw.GENA)}',
            ],
        )

    def test_no_server_found_is_said_with_the_sandbox_as_a_cause(self):
        self.assertEqual(self.listen(), 1)
        self.assertEqual(
            self.out.getvalue(),
            f'GenaWimsy: no GenaWimsy server listens for this session (none of {self.root}/genawimsy/<pid>.sock for '
            "its parents 300, 200): is genawimsy one of its MCP servers, and connected? Or agy's sandbox hides the "
            'folder: run this with BypassSandbox.\n',
        )

    def test_a_server_that_stops_before_anything_came_is_said_with_1(self):
        relay = aw.Relay(self.root / 'genawimsy', 200, once=True)
        relay.start(self.stop, None)
        threading.Timer(0.3, self.stop.set).start()  # once the listener is connected
        self.assertEqual(self.listen(), 1)
        self.assertTrue(self.out.getvalue().startswith('GenaWimsy: its server for this session stopped;'))


class Stdio(unittest.TestCase):
    """the real genawimsy.py, as agy starts it; never told initialized, so it never reaches for Discord"""

    exchange, finish, start, ended = base.Stdio.exchange, base.Stdio.finish, base.Stdio.start, base.Stdio.ended
    program = HERE / 'genawimsy.py'

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.env = base.write_env(self.folder.name, GOOD_ENV, name='genawimsy.env')

    def test_the_handshake_tools_list_and_claude_code_refused_through_a_subprocess(self):
        proc = self.start('--env', self.env)
        result = self.exchange(proc, {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': AGY})['result']
        self.assertEqual((result['serverInfo']['name'], result['capabilities']), ('genawimsy', {'tools': {}}))
        self.assertIn('--listen` in the background (run_command', result['instructions'])
        answer = self.exchange(proc, {'jsonrpc': '2.0', 'id': 'list', 'method': 'tools/list'})
        self.assertEqual(answer['result'], {'tools': aw.tool_list(aw.GENA)})
        self.assertIn(f'genawimsy: up: owner {OWNER}, 1 users, 2 channels\n', self.finish(proc))
        proc = self.start('--env', self.env)
        answer = self.exchange(proc, {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': CLAUDE})
        self.assertIn('clientInfo.name is "claude-code": GenaWimsy is Gena\'s', answer['error']['message'])
        self.assertIn('genawimsy: initialize refused', self.finish(proc))

    def test_listen_prints_its_one_delivery_and_ends_with_0(self):
        runtime = tempfile.TemporaryDirectory(prefix='gs-')
        self.addCleanup(runtime.cleanup)
        stop = threading.Event()
        relay = aw.Relay(Path(runtime.name) / 'genawimsy', os.getpid(), once=True)  # this test is its client
        relay.start(stop, None)
        self.addCleanup(stop.set)
        proc = self.start('--listen', environ=dict(os.environ, XDG_RUNTIME_DIR=runtime.name))
        until(lambda: relay.peers, 'genawimsy.py --listen connecting')
        self.assertEqual(relay.send('message: DraVee (1) in channel 2, message 3: "oi Gena"'), 1)
        self.assertEqual(proc.wait(5), 0)
        lines = proc.stdout.read().decode().splitlines()
        self.assertEqual(lines[0], 'message: DraVee (1) in channel 2, message 3: "oi Gena"')
        self.assertTrue(lines[1].startswith('GenaWimsy: start this listener again, in the background: python3 '))
        self.assertEqual(proc.stderr.read(), b'')

    def test_peek_and_hook_subprocesses_against_live_relay(self):
        runtime = tempfile.TemporaryDirectory(prefix='ghs-')
        state_home = tempfile.TemporaryDirectory(prefix='gst-')
        self.addCleanup(runtime.cleanup)
        self.addCleanup(state_home.cleanup)
        stop = threading.Event()
        relay = aw.Relay(Path(runtime.name) / 'genawimsy', os.getpid(), once=True, batch=0.05)
        relay.start(stop, None)
        self.addCleanup(stop.set)
        relay.send('message: DraVee (1) in channel 2, message 9: "hook test"')
        env = dict(os.environ, XDG_RUNTIME_DIR=runtime.name, XDG_STATE_HOME=state_home.name)
        # --peek
        peek_proc = self.start('--peek', environ=env)
        self.assertEqual(peek_proc.wait(5), 0)
        peek_out = json.loads(peek_proc.stdout.read().decode())
        self.assertTrue(peek_out['connected'])
        self.assertEqual(peek_out['backlog'], 1)
        # --hook PreInvocation drains the event
        hook_proc = self.start('--hook', environ=env)
        hook_proc.stdin.write(json.dumps({'hookEventName': 'PreInvocation', 'invocationNum': 1}).encode())
        hook_proc.stdin.close()
        self.assertEqual(hook_proc.wait(5), 0)
        hook_out = json.loads(hook_proc.stdout.read().decode())
        self.assertEqual(set(hook_out), {'injectSteps'})
        self.assertIn('hook test', hook_out['injectSteps'][0]['systemMessage']['systemMessage'])
        self.assertEqual(hook_proc.stderr.read(), b'')
        self.assertEqual(relay.backlog, [])

    def test_hook_skips_subagents_and_allows_root_session(self):
        runtime = tempfile.TemporaryDirectory(prefix='gsub-')
        agy_cfg = tempfile.TemporaryDirectory(prefix='gagy-')
        self.addCleanup(runtime.cleanup)
        self.addCleanup(agy_cfg.cleanup)
        usage = Path(agy_cfg.name) / 'usage'
        usage.mkdir()
        root_status = {'conversation_id': 'root-1', 'agy_pid': os.getpid()}
        (usage / 'statusline.json').write_text(json.dumps(root_status), encoding='utf-8')
        (usage / 'statusline-root-1.json').write_text(json.dumps(root_status), encoding='utf-8')
        stop = threading.Event()
        relay = aw.Relay(Path(runtime.name) / 'genawimsy', os.getpid(), once=True, batch=0.05)
        relay.start(stop, None)
        self.addCleanup(stop.set)
        relay.send('message: DraVee (1) in channel 2, message 10: "only for root"')
        env = dict(os.environ, XDG_RUNTIME_DIR=runtime.name, AGY_CONFIG_DIR=agy_cfg.name)
        env.pop('ANTIGRAVITY_SOURCE_METADATA', None)
        # Child subagent (same agy_pid, cid != root-1, no statusline-<cid>.json) gets {} and does not steal backlog
        stop_sub = {
            'hookEventName': 'Stop',
            'conversationId': 'child-9',
            'fullyIdle': True,
            'terminationReason': 'NO_TOOL_CALL',
        }
        sub_ans = aw.hook_answer(aw.GENA, stop_sub, environ=env, parent=os.getpid())
        self.assertEqual(sub_ans, {})
        self.assertEqual(len(relay.backlog), 1)
        # Root session gets the backlog event
        stop_root = dict(stop_sub, conversationId='root-1')
        root_ans = aw.hook_answer(aw.GENA, stop_root, environ=env, parent=os.getpid())
        self.assertEqual(root_ans.get('decision'), 'continue')
        self.assertIn('only for root', root_ans.get('reason', ''))
        # Explicit ANTIGRAVITY_SOURCE_METADATA root!=cid also skips
        meta = json.dumps({'rootConversationId': 'root-1', 'conversationId': 'child-9'})
        meta_env = dict(env, ANTIGRAVITY_SOURCE_METADATA=meta)
        self.assertEqual(
            aw.hook_answer(aw.GENA, {'hookEventName': 'SessionStart'}, environ=meta_env, parent=os.getpid()),
            {},
        )


if __name__ == '__main__':
    unittest.main(verbosity=1)
