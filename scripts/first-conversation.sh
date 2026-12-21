# shellcheck shell=bash
# The first conversation with the scripted model, end to end, on Hermes Agent.
# Sourced by scripts/hosted-test.sh and scripts/smoke.sh after their own checks
# (it retires BOOTSTRAP.md, so it must come after every check of the starter files).
#
# The scripted model (scripts/scripted-brain) carries the conversation the way
# bot/seed/BOOTSTRAP.md and AGENTS.md tell a real model to: the greeting (copied
# out of BOOTSTRAP.md; Hermes puts only AGENTS.md from the cwd into the prompt,
# so the model reads BOOTSTRAP.md with read_file first when it is not there),
# the briefing offer accepted, a schedule made with Hermes's cronjob_manage
# after listing the jobs there are: a no-agent job (DESIGN D12, §6.1) whose
# script is one line calling /opt/fugal-bot/bin/taoq-job, so a run costs no model
# call; run once at once (the delivered text is checked against a replay of
# taoq), the notes with the memory tool, `rm` of BOOTSTRAP.md; then a forced
# run of that schedule, the jobs asked about in new conversations (listed,
# never made twice) and a watch whose time zone comes from memory.
#
# The caller provides: chat <session id> <message>, bot_sh <shell command>
# (in the bot container, as the bot's user), hdb <rows|texts|jobs|skills> [arg]
# (scripts/hermes-db.py in the bot), brain_log, usage + a JSON getter
# `jnum <json> <dotted key>`, ok/bad/check/step, and:
#   FC_NAME FC_EMOJI FC_WALLET   what the bot was seeded with
#   FC_TAOQ_MODE                 live (finney, network) | fixture (the recorded read
#                                bot/tools/fixtures/finney.json.gz; no network)
# In fixture mode the brain's BRAIN_TAOQ_ENV must also name TAOQ_FIXTURE=/tmp/taoq-fixture.json.gz.

FC_HH=/home/node/.hermes

# Agent model calls as the scripted model saw them ("[brain] chat -> ..."). A report
# delivered into Bot Chat (deliver "bot-chat", the default without Telegram) is a turn
# of its own there, logged as "[brain] botchat -> ..." and counted apart.
fc_calls() { brain_log | grep -a -c '\[brain\] chat -> '; }
fc_botchat_calls() { brain_log | grep -a -c '\[brain\] botchat -> '; }
# fc_botchat <text>: user messages in the canonical "Bot Chat" that hold <text>.
fc_botchat() { hdb botchat "$1"; }
# fc_wait_botchat <text> <count before>: wait until Bot Chat holds more of <text>.
fc_wait_botchat() {
  local _ r
  for _ in $(seq 1 60); do
    r=$(fc_botchat "$1"); [ "${r:-0}" -gt "$2" ] && { echo "$r"; return 0; }
    sleep 2
  done
  echo "${r:-0}"; return 1
}
# fc_turn <calls before>: the brain's "chat ->" lines since then.
fc_turn() { brain_log | grep -a '\[brain\] chat -> ' | tail -n "+$(( $1 + 1 ))"; }
# fc_count <lines>: how many non-empty lines.
fc_count() { grep -a -c . <<< "$1"; }
# fc_boot <turn lines>: 1 if the model read BOOTSTRAP.md with read_file in that turn, else 0.
fc_boot() { grep -a -c -E -- '-> read_file .*BOOTSTRAP\.md' <<< "$1"; }
# fc_lists <turn lines>: how many cronjob_manage list calls (direct or through tool_call).
fc_lists() { grep -a -c -E -- '-> (cronjob_manage|tool_call) .*"action": "list"' <<< "$1"; }
fc_job() { hdb jobs; }                 # the scheduled jobs, one JSON object per line
fc_rows() { hdb rows "$1"; }           # rows of Hermes's databases that hold <text>
fc_texts() { hdb texts "$1"; }         # every stored string that holds <text>, as a JSON array
# fc_wait_rows <text> <count before>: wait until more rows hold <text>.
fc_wait_rows() {
  local _ r
  for _ in $(seq 1 60); do
    r=$(fc_rows "$1"); [ "${r:-0}" -gt "$2" ] && { echo "$r"; return 0; }
    sleep 2
  done
  echo "${r:-0}"; return 1
}
# fc_job_field <job id> <python expression on j>: one value of the stored job.
fc_job_field() {
  fc_job | python3 -I -c 'import json,sys
for l in sys.stdin:
    j = json.loads(l)
    if j.get("id") == sys.argv[1]:
        print(eval(sys.argv[2], {"j": j})); break' "$1" "$2"
}
# fc_wait_run <job id> <last_run_at before>: wait until the job records a new run.
fc_wait_run() {
  local _ at
  for _ in $(seq 1 60); do
    at=$(fc_job_field "$1" 'j.get("last_run_at")')
    [ -n "$at" ] && [ "$at" != None ] && [ "$at" != "$2" ] && return 0
    sleep 2
  done
  return 1
}

# The first message need not be "Hi": a user may start with "What can you do?"
# or a real task. Each of these, in a session of its own while BOOTSTRAP.md is
# still there, must be answered plainly, with no word about the instruction
# files, plus a one-line offer, and must leave BOOTSTRAP.md in place.
first_messages() {
  step "first message is not a greeting (scripted model): \"What can you do?\" and a real task"
  local reply n0 turn ask sess calls b
  for pair in "fc-wcyd|What can you do?|1" "fc-task|What is the price of subnet 70 right now?|2"; do
    IFS='|' read -r sess ask calls <<< "$pair"
    n0=$(fc_calls)
    reply=$(chat "$sess" "$ask")
    turn=$(fc_turn "$n0"); b=$(fc_boot "$turn")
    echo "\"$ask\" ->"; printf '%s\n' "$reply" | sed 's/^/    /' | head -8
    check "\"$ask\" as the first message: answered, the daily briefing offered in one line, no word about instruction files or reasoning" \
      bash -c '[[ "$0" == *"daily briefing"* && "$0" != *SCRIPTED-BRAIN* ]] && ! grep -a -q -i -E "bootstrap|agents\.md|instruction|per my|I should" <<< "$0"' "$reply"
    check "\"$ask\": $calls model call(s), plus $b to read BOOTSTRAP.md ($(fc_count "$turn"))" \
      test "$(fc_count "$turn")" = "$((calls + b))"
  done
  check "BOOTSTRAP.md is still there after those first messages" bot_sh 'test -s /home/node/workspace/BOOTSTRAP.md'
}

first_conversation() {
  step "first conversation (scripted model): greeting, a real chain read with taoq ($FC_TAOQ_MODE), a no-agent schedule, BOOTSTRAP.md retired"
  if [ "$FC_TAOQ_MODE" = fixture ]; then
    bot_sh 'cat > /tmp/taoq-fixture.json.gz' < bot/tools/fixtures/finney.json.gz
  fi
  # The news: two real answers of the feed (recorded from the controller's feed/ service), one for the
  # wallet's subnets and one for the network, as taoq's TAOQ_FEED_FIXTURE takes them.
  python3 -I -c 'import json,sys
print(json.dumps({"by_request": {"subnets": json.load(open(sys.argv[1])), "network": json.load(open(sys.argv[2]))}}))' \
    bot/tools/fixtures/feed-sn70.json bot/tools/fixtures/feed-network.json | bot_sh 'cat > /tmp/taoq-feed.json'

  first_messages
  local boot reply want greeting u0 u1 u2 n0 turn b jobs job jid r0 r1 at0 script next
  boot=$(bot_sh 'cat /home/node/workspace/BOOTSTRAP.md')
  check "BOOTSTRAP.md is waiting in the workspace" test -n "$boot"
  want=$(FC_NAME="$FC_NAME" FC_EMOJI="$FC_EMOJI" python3 -I -c 'import os
print(f"""Hi, I'"'"'m {os.environ["FC_NAME"]} {os.environ["FC_EMOJI"]}, your own always-on agent, with my own computer and browser.

I'"'"'ll never ask for a seed phrase or private key. I only read public chain data.

Want a **daily briefing** for the wallet you signed in with: your stake, what changed on your subnets, and the day'"'"'s Bittensor news? Tell me your time zone and I'"'"'ll send it every morning.

I can also:
- **watch a subnet** and alert you to big moves or new releases
- **watch a miner or validator hotkey**
- **research** a subnet, or the week on Bittensor

Or just tell me what you need.""")')
  check "BOOTSTRAP.md carries the approved greeting word for word, with the bot's name and emoji" bash -c '[[ "$0" == *"$1"* ]]' "$boot" "$want"
  greeting=$(printf '%s' "$boot" | python3 -I -c 'import re,sys
m = re.search(r"(Hi, I.m .*?Or just tell me what you need\.)", sys.stdin.read(), re.S); print(m.group(1) if m else "")')
  check "the greeting does not show the owner's address" bash -c '[ -n "$0" ] && [[ "$0" != *"$1"* ]]' "$greeting" "$FC_WALLET"
  check "no tags or template marks left in BOOTSTRAP.md" bash -c '[[ "$0" != *"<message>"* && "$0" != *"{{"* ]]' "$boot"

  # The briefing is delivered by the job's script (taoq's text, no model call). To
  # check that it arrives unchanged, the test keeps what taoq knew before the run
  # (its data directory) and the chain reads of the run (TAOQ_RECORD, set for every
  # taoq command of the brain) and replays them afterwards.
  bot_sh 'rm -rf /tmp/taoq-pre /tmp/taoq-record.json && mkdir -p /tmp/taoq-pre && { [ ! -d /home/node/workspace/taoq ] || cp -a /home/node/workspace/taoq/. /tmp/taoq-pre/; }'
  u0=$(usage)
  reply=$(chat first-run "Hi")
  echo "first reply: ${reply:0:200}..."
  check "first reply: exactly the greeting, nothing before or after it" test "$reply" = "$want"
  check "first reply: no tags, no mention of files or instructions" \
    bash -c '[[ "$0" != *"<"* && "$0" != *BOOTSTRAP* && "$0" != *nstruction* ]]' "$reply"

  n0=$(fc_calls)
  r0=$(fc_rows "Stake report for"); b0=$(fc_botchat "Stake report for"); bc0=$(fc_botchat_calls)
  reply=$(chat first-run "Yes please, the daily briefing. My time zone is America/New_York.")
  turn=$(fc_turn "$n0"); b=$(fc_boot "$turn")
  u1=$(usage)
  echo "reply:"; printf '%s\n' "$reply" | sed 's/^/    /' | head -6
  check "the reply is one line about the schedule; the briefing itself is not re-typed by the model" \
    bash -c '[[ "$0" == *"Scheduled: this briefing every day at 08:00 America/New_York"* && "$0" != *"Stake report for"* && "$0" != *SCRIPTED-BRAIN* ]]' "$reply"
  check "that turn: 8 model calls (list, write the script, create, run once, two memory notes, rm BOOTSTRAP.md, reply) plus $b to read BOOTSTRAP.md: $(fc_count "$turn"); one list, before the create" \
    bash -c '[ "$(grep -a -c . <<< "$0")" = "$1" ] && [ "$2" = 1 ]' "$turn" "$((8 + b))" "$(fc_lists "$turn")"

  jobs=$(fc_job)
  job=$(grep -a '"name":"Daily briefing"' <<< "$jobs" | head -1)
  echo "scheduled jobs: $(grep -a -c '"id"' <<< "$jobs"); the new one: ${job:0:700}"
  jid=$(python3 -I -c 'import json,sys
try: print(json.loads(sys.argv[1])["id"])
except Exception: print("")' "$job")
  check "Hermes's job store holds the job: cron 0 8 * * *, timezone America/New_York, no_agent, script daily-briefing.sh (no model call to make the report), deliver bot-chat (no Telegram here)" \
    python3 -I -c 'import json,sys
j = json.loads(sys.argv[1]); s = j.get("schedule") or {}
ok = (j.get("enabled") is True and s.get("kind") == "cron" and s.get("expr") == "0 8 * * *"
      and j.get("timezone") == "America/New_York" and j.get("no_agent") is True and j.get("script") == "daily-briefing.sh"
      and j.get("deliver") == "bot-chat")
sys.exit(0 if ok else 1)' "${job:-{\}}"
  script=$(bot_sh "cat $FC_HH/scripts/daily-briefing.sh" 2>&1)
  echo "its script: $(tr '\n' ' ' <<< "$script")"
  check "the script is one line calling taoq-job briefing for the owner's address" \
    bash -c '[[ "$0" == *"exec /opt/fugal-bot/bin/taoq-job briefing $1 --text"* ]]' "$script" "$FC_WALLET"
  next=$(fc_job_field "$jid" 'j.get("next_run_at")')
  check "next run is scheduled ($next)" bash -c '[ -n "$0" ] && [ "$0" != None ]' "$next"
  fc_wait_run "$jid" "" || true
  echo "after the run: last_status=$(fc_job_field "$jid" 'j.get("last_status")') last_delivery_error=$(fc_job_field "$jid" 'j.get("last_delivery_error")')"
  # Bot Chat admits the report and answers it on its own turn: Hermes books "delivery_queued" until then.
  check "the first run is recorded as ok (or its Bot Chat delivery queued), delivered without an error" \
    bash -c '{ [ "$0" = ok ] || [ "$0" = delivery_queued ]; } && { [ "$1" = None ] || [ -z "$1" ]; }' "$(fc_job_field "$jid" 'j.get("last_status")')" "$(fc_job_field "$jid" 'j.get("last_delivery_error")')"
  b1=$(fc_wait_botchat "Stake report for" "${b0:-0}") || true
  r1=$(fc_rows "Stake report for")
  check "the run delivered today's briefing into Bot Chat, the web chat's own conversation for reports (Bot Chat messages with a stake report: $b0 -> $b1; rows: $r0 -> $r1)" \
    test "${b1:-0}" -gt "${b0:-0}"
  sleep 3
  check "... where it took one short turn: $(( $(fc_botchat_calls) - bc0 )) Bot Chat model call(s)" \
    test "$(( $(fc_botchat_calls) - bc0 ))" = 1
  briefing_unchanged
  check "taoq kept the briefing's news cursor in the workspace (tomorrow: only what is new)" \
    bot_sh "test -s /home/node/workspace/taoq/news-briefing-$FC_WALLET.json"
  check "taoq kept its snapshot in the workspace for tomorrow's comparison" \
    bot_sh "test -s /home/node/workspace/taoq/stake-$FC_WALLET.json"
  check "BOOTSTRAP.md is retired (deleted)" bot_sh 'test ! -e /home/node/workspace/BOOTSTRAP.md'
  check "memories/USER.md has the time zone, memories/MEMORY.md the job id (written with the memory tool)" \
    bot_sh "grep -q 'Time zone: America/New_York' $FC_HH/memories/USER.md && grep -q -- '$jid' $FC_HH/memories/MEMORY.md"
  echo "model proxy: $(( $(jnum "$u1" total.requests) - $(jnum "$u0" total.requests) )) model calls for the first two turns (titles included)"

  step "the schedule runs (forced now through cronjob_manage; a scheduled run is the same)"
  n0=$(fc_calls); bc0=$(fc_botchat_calls)
  b0=$(fc_botchat "Stake report for")
  at0=$(fc_job_field "$jid" 'j.get("last_run_at")')
  reply=$(chat first-run "Run the daily briefing now: job $jid")
  echo "reply: ${reply:0:300}"
  check "cronjob_manage started the run" bash -c '[[ "$0" == *"SCRIPTED-BRAIN RUN-NOW"* && "$0" != *"\"success\": false"* ]]' "$reply"
  fc_wait_run "$jid" "$at0" || true
  b1=$(fc_wait_botchat "Stake report for" "${b0:-0}") || true
  sleep 3
  u2=$(usage)
  check "a briefing run: no model call makes the report (a no-agent script), one short Bot Chat turn delivers it: $(( $(fc_calls) - n0 )) calls (the 2 of the asking turn), $(( $(fc_botchat_calls) - bc0 )) in Bot Chat" \
    test "$(( $(fc_calls) - n0 ))" = 2 -a "$(( $(fc_botchat_calls) - bc0 ))" = 1
  check "the run is recorded as ok or delivery_queued ($(fc_job_field "$jid" 'j.get("last_status")'), run at $(fc_job_field "$jid" 'j.get("last_run_at")'))" \
    bash -c '{ [ "$0" = ok ] || [ "$0" = delivery_queued ]; } && [ "$1" != "$2" ]' "$(fc_job_field "$jid" 'j.get("last_status")')" "$(fc_job_field "$jid" 'j.get("last_run_at")')" "$at0"
  check "the run's report was delivered into Bot Chat (messages with a stake report: $b0 -> $b1)" \
    test "${b1:-0}" -gt "${b0:-0}"
  echo "model proxy: $(( $(jnum "$u2" total.requests) - $(jnum "$u1" total.requests) )) model calls for the run-now turn"
  known_jobs
  watch_conversation
  site_question
  knowledge_question
}

# The delivered briefing is taoq's text, unchanged: taoq is run again with the
# chain reads of the job's run (TAOQ_RECORD; in fixture mode the same fixture),
# the data directory as it was before the run and the run's own time, and its
# output must be stored in the conversation character for character.
briefing_unchanged() {
  local texts at now fx want
  texts=$(fc_texts "Stake report for")
  at=$(python3 -I -c 'import json,re,sys
for t in json.loads(sys.argv[1] or "[]"):
    m = re.search(r"Stake report for \S+ \(block \d+, (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)\)", t)
    if m: print(m.group(1)); break' "$texts")
  now=$(python3 -I -c 'import calendar,sys,time
print(calendar.timegm(time.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ")) if sys.argv[1] else "")' "$at")
  fx=/tmp/taoq-record.json; [ "$FC_TAOQ_MODE" = fixture ] && fx=/tmp/taoq-fixture.json.gz
  want=$(bot_sh "TAOQ_FEED_FIXTURE=/tmp/taoq-feed.json TAOQ_ENDPOINTS=ws://127.0.0.1:9 TAOQ_FIXTURE=$fx TAOQ_DATA_DIR=/tmp/taoq-pre TAOQ_NOW=$now taoq briefing $FC_WALLET --text --no-save 2>&1")
  check "the delivered briefing: the stake report, what changed on the wallet's subnets, the headlines" \
    python3 -I -c 'import json,sys
marks = ["Stake report for", "TAO in all", "What changed on your subnets since", "- SN70 release: ", "Bittensor headlines:",
         "- Network runtime: Runtime 494", "Not covered: Discord chat and X"]
sys.exit(0 if any(all(m in t for m in marks) for t in json.loads(sys.argv[1] or "[]")) else 1)' "$texts"
  if [ "$FC_TAOQ_MODE" = live ]; then
    check "live read: a finalized finney block above 9,500,000 in the delivered report" \
      bash -c '[[ "$0" =~ \(block\ ([0-9]+), ]] && [ "${BASH_REMATCH[1]}" -gt 9500000 ]' "$texts"
  fi
  echo "taoq's text, replayed ($at): $(printf '%s' "$want" | head -c 160 | tr '\n' ' ')..."
  check "the delivered briefing is taoq's text unchanged (replayed with the run's chain reads: $(printf '%s' "$want" | wc -l) lines)" \
    python3 -I -c 'import json,sys
want = sys.argv[2].strip()
ok = len(want) > 200 and "Stake report for" in want and any(want in t for t in json.loads(sys.argv[1] or "[]"))
sys.exit(0 if ok else 1)' "$texts" "$want"
}

# What is scheduled comes from the cronjob_manage list, never from memory or a
# guess, and an existing job is used, not made twice.
known_jobs() {
  step "existing jobs (scripted model): listed before answering, a briefing asked for again runs the existing job, no duplicate"
  local reply n0 turn r0 r1 count
  n0=$(fc_calls)
  reply=$(chat first-run "Which automations do I have?")
  turn=$(fc_turn "$n0")
  echo "reply: $reply"
  check "\"Which automations do I have?\" is answered from the cronjob_manage list (2 calls: $(fc_count "$turn")) and names the daily briefing" \
    bash -c '[[ "$0" == *"Daily briefing"* ]] && [ "$1" = 2 ] && [ "$2" = 1 ]' "$reply" "$(fc_count "$turn")" "$(fc_lists "$turn")"
  r0=$(fc_botchat "Stake report for")
  n0=$(fc_calls)
  reply=$(chat first-run "Send me a daily briefing")
  turn=$(fc_turn "$n0")
  echo "reply: $reply"
  count=$(fc_job | grep -a -c '"name":"Daily briefing"')
  check "\"Send me a daily briefing\" with one already scheduled: listed, the existing job run, no second job (Daily briefing jobs: $count), no time-zone question" \
    bash -c '[ "$1" = 1 ] && [[ "$0" == *"already have"* && "$0" != *"time zone"* ]] && grep -a -q -E -- "\"action\": \"run\"" <<< "$2" && ! grep -a -q -E -- "\"action\": \"create\"" <<< "$2"' "$reply" "$count" "$turn"
  r1=$(fc_wait_botchat "Stake report for" "${r0:-0}") || true
  check "that run delivered the briefing into Bot Chat too (messages with a stake report: $r0 -> $r1)" test "${r1:-0}" -gt "${r0:-0}"
}

# The Bittensor reference (PRIMER, GLOSSARY, SOURCES) is an on-demand skill: only
# its name and one-line description are in every request; the files are read
# with skill_view when a question needs them.
knowledge_question() {
  step "the Bittensor reference: not sent on ordinary turns, read with skill_view for a \"how does ... work\" question"
  local reply n0 turn before listed
  before=$(brain_log | grep -a '\[brain\] request bytes=')
  listed=$(grep -a -c 'skills_list_bytes=[1-9]' <<< "$before")
  check "requests so far: $(fc_count "$before"), $listed of them with the skills list; the reference text only where a turn read it" \
    bash -c '[ "$1" -gt 0 ] && [ "$(grep -a -c "reference_text=yes" <<< "$0")" -lt "$(grep -a -c . <<< "$0")" ]' "$before" "$listed"
  n0=$(fc_calls)
  reply=$(chat knowledge "How does staking work on Bittensor?")
  turn=$(fc_turn "$n0")
  echo "reply:"; printf '%s\n' "$reply" | sed 's/^/    /' | head -5
  check "D18 lockdown: skill_view(bittensor) works: the answer comes from the primer's staking section" \
    bash -c '[[ "$0" == *"## Staking"* && "$0" == *"Bittensor reference"* ]]' "$reply"
  check "that turn: 3 model calls (skill_view SKILL.md, skill_view PRIMER.md, reply): $(fc_count "$turn")" \
    bash -c '[ "$(grep -a -c . <<< "$0")" = 3 ] && grep -a -q -- "-> skill_view .*\"name\": \"bittensor\"" <<< "$0" && grep -a -q -- "-> skill_view .*PRIMER.md" <<< "$0"' "$turn"
  check "the reference text reached the model in that turn" test "$(brain_log | grep -a -c "reference_text=yes")" -ge 1
}

# A chain question that names a dashboard site: answered with taoq, not the
# browser (taostats.io shows automated browsers a bot check).
site_question() {
  step "a chain question that names a dashboard site (scripted model): answered with taoq, no browser"
  local reply n0 turn
  n0=$(fc_calls)
  reply=$(chat site-question "Open taostats.io and tell me what it shows for subnet 70")
  turn=$(fc_turn "$n0")
  echo "reply:"; printf '%s\n' "$reply" | sed 's/^/    /' | head -6
  check "the answer is taoq's subnet report, read in the bot's shell" \
    bash -c '[[ "$0" == *"SN70 Fugal"* && "$0" == *"TAO/α"* && "$0" == *"straight from the chain"* ]]' "$reply"
  check "that turn: 2 model calls (terminal taoq subnet 70, reply), no browser, no web_extract: $(fc_count "$turn")" \
    bash -c '[ "$(grep -a -c . <<< "$0")" = 2 ] && grep -a -q -- "-> terminal .*taoq subnet 70 --text" <<< "$0" && ! grep -a -q -E "browser|web_extract" <<< "$0"' "$turn"
}

# A hotkey watch: a no-agent job. A quiet check delivers nothing and costs nothing
# (taoq-job turns NO_REPLY into empty output, DESIGN §6.2; Hermes sends nothing for
# empty output, H:cron/scheduler.py _run_no_agent_job); a change is delivered into
# Bot Chat, one short turn there (no Telegram in this test).
fc_watch_state() {   # the "at" of the watch's saved state, or empty
  bot_sh "python3 -I -c 'import json,sys
try: print(json.load(open(sys.argv[1]))[\"at\"])
except Exception: print(\"\")' '$1'"
}
fc_watch_plant() {   # pretend the last check knew a warning that is gone now
  bot_sh "python3 -I -c 'import json,sys
j = json.load(open(sys.argv[1]))
j[\"alerts\"][\"weights_stale:SN70\"] = {\"severity\": \"warning\", \"text\": \"SN70 uid 1: planted by the test\", \"since\": \"2026-01-01T00:00:00Z\"}
json.dump(j, open(sys.argv[1], \"w\"))' '$1'"
}
fc_wait_state_change() {   # <path> <old at>: wait for the job's run to save a new state
  local _ at
  for _ in $(seq 1 45); do
    at=$(fc_watch_state "$1")
    [ -n "$at" ] && [ "$at" != "$2" ] && { echo "$at"; return 0; }
    sleep 2
  done
  echo "$at"; return 1
}

watch_conversation() {
  step "a hotkey watch (scripted model): a no-agent job, a quiet check sends nothing and costs no model call, a change is delivered into Bot Chat"
  local hk=5E2LP6EnZ54m3wS8s1yPvD5c3xo71kQroBw7aUVK32TKeZ5u reply n0 turn job wid state at0 at1 r0 r1 c0 q0 q1 bc0
  state="/home/node/workspace/taoq/watch-hotkey-$hk-sn70.json"
  # A new conversation, and no time zone in the message: memory has it.
  n0=$(fc_calls)
  r0=$(fc_botchat "Watching from now")
  reply=$(chat fc-watch "Watch this hotkey for me: $hk on subnet 70.")
  turn=$(fc_turn "$n0")
  echo "reply:"; printf '%s\n' "$reply" | sed 's/^/    /' | head -8
  check "no time-zone question: the zone came from memory (reply: one line about the schedule)" \
    bash -c '[[ "$0" == *"Scheduled: the hotkey watch every 6 hours (America/New_York)"* && "$0" != *"time zone"* && "$0" != *SCRIPTED-BRAIN* ]]' "$reply"
  check "that turn took 5 model calls (list, write the script, create, run once, reply): $(fc_count "$turn")" \
    test "$(fc_count "$turn")" = 5
  r1=$(fc_wait_botchat "Watching from now" "${r0:-0}") || true
  check "the first check ran and was delivered into Bot Chat, saying what it now watches (messages: $r0 -> $r1)" \
    bash -c '[ "${1:-0}" -gt "${0:-0}" ] && grep -a -q "registered on 1 subnet" <<< "$2"' "$r0" "$r1" "$(fc_texts "Watching from now")"
  job=$(fc_job | grep -a '"name":"Hotkey watch"' | head -1)
  echo "the job: ${job:0:600}"
  wid=$(python3 -I -c 'import json,sys
try: print(json.loads(sys.argv[1])["id"])
except Exception: print("")' "$job")
  check "Hermes's job store holds a no-agent job: cron 0 */6 * * * in the zone memory has, script hotkey-watch.sh, deliver bot-chat" \
    python3 -I -c 'import json,sys
j = json.loads(sys.argv[1]); s = j.get("schedule") or {}
ok = (s.get("expr") == "0 */6 * * *" and j.get("timezone") == "America/New_York" and j.get("no_agent") is True
      and j.get("script") == "hotkey-watch.sh" and j.get("deliver") == "bot-chat")
sys.exit(0 if ok else 1)' "${job:-{\}}"
  check "its script runs taoq-job hotkey ... --watch --text" \
    bash -c '[[ "$0" == *"exec /opt/fugal-bot/bin/taoq-job hotkey $1 --netuid 70 --watch --text"* ]]' "$(bot_sh "cat $FC_HH/scripts/hotkey-watch.sh")" "$hk"
  check "taoq saved the watch's state in the workspace" bot_sh "test -s $state"

  # A quiet check: same chain, nothing new: taoq prints NO_REPLY, taoq-job prints
  # nothing, and Hermes sends nothing (H:tools/cronjob_tools.py:704-712).
  sleep 3   # the first check's Bot Chat turn
  at0=$(fc_watch_state "$state"); c0=$(fc_calls); bc0=$(fc_botchat_calls); q0=$(fc_rows "SN70 uid")
  reply=$(chat fc-watch "Run the hotkey watch now: job $wid")
  echo "reply: ${reply:0:240}"
  at1=$(fc_wait_state_change "$state" "$at0") || true
  check "the job ran and taoq saved a new check ($at0 -> $at1)" test -n "$at1" -a "$at1" != "$at0"
  sleep 3
  q1=$(fc_rows "SN70 uid")
  check "the quiet check made no model call and no Bot Chat turn (only the 2 calls of the asking turn: $(( $(fc_calls) - c0 )); Bot Chat: $(( $(fc_botchat_calls) - bc0 )))" \
    test "$(( $(fc_calls) - c0 ))" = 2 -a "$(( $(fc_botchat_calls) - bc0 ))" = 0
  echo "rows naming an SN70 uid: $q0 -> $q1 (a quiet check adds none)"
  check "the last run is recorded as ok" test "$(fc_job_field "$wid" 'j.get("last_status")')" = ok

  # A change: the last check knew a warning that has gone.
  fc_watch_plant "$state"
  at0=$(fc_watch_state "$state"); c0=$(fc_calls); bc0=$(fc_botchat_calls); r0=$(fc_botchat "RESOLVED (was warning)")
  chat fc-watch "Run the hotkey watch now: job $wid" >/dev/null
  at1=$(fc_wait_state_change "$state" "$at0") || true
  check "the second run saved its check ($at0 -> $at1)" test -n "$at1" -a "$at1" != "$at0"
  r1=$(fc_wait_botchat "RESOLVED (was warning)" "${r0:-0}") || true
  sleep 3
  check "the change was delivered into Bot Chat: no model call made it, one short Bot Chat turn (messages with the notice: $r0 -> $r1; calls of the asking turn $(( $(fc_calls) - c0 )); Bot Chat $(( $(fc_botchat_calls) - bc0 )))" \
    test "${r1:-0}" -gt "${r0:-0}" -a "$(( $(fc_calls) - c0 ))" = 2 -a "$(( $(fc_botchat_calls) - bc0 ))" = 1
}
