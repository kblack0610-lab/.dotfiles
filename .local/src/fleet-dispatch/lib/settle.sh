# shellcheck shell=bash
# fleet-dispatch lib/settle.sh: Reaps items whose session is gone and settles each item and its board row by its end, PR and asks (reap, row-tries).
# Function definitions only; the entry point sources it (docs/architecture.md "Fleet code").

# item_sessions -> one line per running, waiting or review queue item, its fields split by
# US (0x1f, so an empty field survives `read`): slug, server, tmux session, who started it (`by`), project, area,
# state, weight, agent, started, Claude session ids, host. The item's `session:` is the one record of
# where it runs, `<server>:<tmux session>` (tmux turns a ':' in a session name into '_', so one ':'
# splits), and `host:` the fleet worker that server is on, empty for this machine. An item whose host is
# this machine ($FLEET_HOST: placed here, or hand-started here, while another peer held the lease) reads
# empty too, so its run counts as this machine's own once the lease comes back.
# An item started in a hub window records no `session:`, only the Claude sessions that worked it
# (`sessions:`), and one started from a plain shell may record neither; both come out with an empty
# server and session, and only reap reads them (settle_sessionless for the second).
item_sessions() {
  active_items | jq -r --arg me "${FLEET_HOST:-}" '
    select(.state != "queued" and (.mode // "") != "job")
    | ((.session // "") | index(":")) as $i
    | [.slug, (if $i then .session[:$i] else "" end), (if $i then .session[$i + 1:] else "" end),
       (.by // ""), .project, (.area // ""), .state, (.weight // "light"),
       (.agent // "claude"), (.started // ""), (.sessions // ""), (.host // "" | if . == $me then "" else . end)] | join("\u001f")' 2>/dev/null
  return 0
}

# item_restarted <slug> <server> <tmux session> <started> -- the item now names a different start than the one
# item_sessions listed: its `session:` or `started:` changed (requeued and started again). Moving to queued/ drops
# `started:` and moving to running sets it again, so a new start never matches the old one. An item that cannot
# be read returns false, and settle_item handles it as before.
item_restarted() {
  agent-queue show "$1" --json 2>/dev/null | jq -e --arg sv "$2" --arg ss "$3" --arg t "$4" '
    ((.session // "") | index(":")) as $i
    | [(if $i then .session[:$i] else "" end), (if $i then .session[$i + 1:] else "" end), (.started // "")] != [$sv, $ss, $t]' >/dev/null 2>&1
}

# reap_settle <slug> <server> <tmux session> <started> <session label> [lost host] -- reap_once's settle of an item
# whose listed session is gone: settle_item, then settle_row. The list was read at the start of the pass, which can
# run for minutes: an item requeued and started again since then belongs to its new session, so it is left with
# its miss mark cleared (ar-8374: nc-157 failed on its ended trainee session while its next run was live). This
# narrows the window to the moment between this read and settle_item's move, whose --if checks only the state.
reap_settle() {
  if item_restarted "$1" "$2" "$3" "$4"; then
    reap_seen "$1"; logline "reaped $5: queue item $1 left: it was started again during this pass"; return 0
  fi
  settle_item "$1" "$5" "${6:-}" "$(lost_why "${6:-}")"
  settle_row "$1"
}

# run_liveness <agent> <var> -- sets <var> to the witness a run of this agent is judged gone by: its run type's
# `liveness` (panel, process, none); none for an agent no profile takes or a profile file that fails its check
# (said once on stderr, and no run is then reaped on a witness: cmd_run holds the pass). An item with no agent is the
# default run type's. It writes the caller's variable, not prints, so the profile file is validated once in the
# caller's shell, not in each $(...), and the answer is kept per agent while the file is unchanged: live_runs and
# reap ask it for every item.
declare -gA _liveness_memo=()
run_liveness() {
  local h='' key v=none
  if run_types_ok; then
    key="$_RUN_TYPES_OK|$1"
    if [ -n "${_liveness_memo[$key]+set}" ]; then v=${_liveness_memo[$key]}
    else
      if [ -z "$1" ] || h=$(harness_profiled "$1"); then v=$(run_type_liveness "$h") || v=none; fi
      _liveness_memo[$key]=$v
    fi
  fi
  printf -v "$2" %s "$v"
}

# panel_lists <agent> -- this agent's sessions are on the panel by Claude session id: its run type's liveness is
# `panel` (Claude, and a harness claude-lazer launches). Another agent's `sessions:` ids (a codex thread) are on
# the panel too, but as that harness's rows: claude_rows drops them, so only a Claude's ids are matched.
panel_lists() { local lv; run_liveness "$1" lv; [ "$lv" = panel ]; }

# claude_rows -- stdin's `agent-panel list --json` lines that are Claude conversations (an old line has no harness).
# The readers below treat a row as a Claude's pane or session; the other harnesses' rows are not that.
claude_rows() { jq -c 'select((.harness // "claude") == "claude")' 2>/dev/null; }

# open_asks -- the open asks, one TSV line each (agent-ask list --all --open; --open keeps a parked ask, which still
# holds its item and its session: parking only takes it off the boards). Fails when agent-ask cannot be read.
open_asks() { agent-ask list --all --open 2>/dev/null; }

# ask_show <id> -- the ask as agent-ask show prints it, any answerer's; fails when there is none.
ask_show() { agent-ask show "$1" </dev/null 2>/dev/null; }

# past_reap_grace <started> -- exit 0 once an item started at least DISPATCH_REAP_GRACE seconds ago, or records
# no start (a requeued item): date -d "" reads as today's midnight, so for DISPATCH_REAP_GRACE after midnight
# such an item read as just started and reap left it (fleet_dispatch_reap_partial.bats red at 00:02 UTC).
past_reap_grace() {
  local t
  [ -n "$1" ] || return 0
  t=$(date -d "$1" +%s 2>/dev/null) || return 1
  [ $(( $(date +%s) - t )) -ge "$DISPATCH_REAP_GRACE" ]
}

# claude_gone <server> <tmux session> <agent> <started> <session ids> -- exit 0 when agent-panel
# says the item's Claude has exited while its tmux session lives on (or, for a hub item, when none
# of the Claude sessions that worked it is live). A tmux session alone is not a session: a shell
# left after claude exits keeps it, and an item in a hub window has none of its own. Exit 1 (keep
# the item) when it cannot tell: an agent that is not Claude (its session ids are not a Claude's: a Codex
# thread; a harness launched by claude-lazer is a Claude), a
# parked pane (park_ledger: its claude exited on purpose; a budget park only until park_lapsed), an item started in the last DISPATCH_REAP_GRACE
# seconds (its claude may still be booting), or a panel it cannot read or that lists nobody.
# An item that records its session ids is alive only while one of them is on the panel; the tmux
# session counts only for one that records none: worktree lanes are recycled, and a new Claude in
# an old item's lane is not its session (2026-11-07 ar-255, ar-487). A recorded Claude whose process
# still runs (claude_pid_live) is alive whatever the panel lists. REAP_PANEL caches one read per pass,
# so its verdict is one witness: reap settles on it only when the reap before also missed (reap_confirm).
claude_gone() {
  local server="$1" sess="$2" agent="$3" started="$4" sids="$5"
  panel_lists "$agent" || return 1
  if [ -n "$sess" ]; then
    local ledger
    if ledger=$(park_ledger "$sess" "$sids"); then
      park_lapsed "$ledger" || return 1
      logline "budget park $ledger lapsed (${DISPATCH_ORPHAN_HOURS}h): its Claude reads as gone; an unpark of it would resume a second Claude on the item"
    fi
  else
    [ -n "$sids" ] || return 1
  fi
  past_reap_grace "$started" || return 1
  [ -n "${REAP_PANEL+set}" ] || { REAP_PANEL=$(agent-panel list --json 2>/dev/null) || REAP_PANEL=''; REAP_PANEL=$(claude_rows <<<"$REAP_PANEL"); }
  [ -n "$REAP_PANEL" ] || return 1
  jq -e -s --arg t "$server/$sess" --arg ids "$sids" '
    ($ids | split(" ") | map(select(. != ""))) as $ids
    | any(.[]; if $ids != [] then (.session_id // "") as $s | $s != "" and ($ids | index($s)) != null
               else $t != "/" and ((.target // "") | sub(":[^:/]*$"; "")) == $t end)
    | not' <<<"$REAP_PANEL" >/dev/null || return 1
  [ -z "$sids" ] || ! claude_pid_live "$sids"
}

# park_lapsed <ledger> -- exit 0 for a budget park (why=budget, fleet-shepherd's checkpoint) older than
# DISPATCH_ORPHAN_HOURS. Every other park has an owner that resumes it (preempt and pr by fleet-dispatch,
# human and park by a person's own unpark), but a budget park waits for an unpark by name after one page,
# so an unanswered one held its item running with no Claude for good: ar-5774 from 2026-11-25 05:35 until
# the human requeued it by hand on 11-30 (ar-7078). Lapsed, its Claude reads as gone and the item settles
# as any ended run does, which a fresh session then takes over on its own item budget.
park_lapsed() {
  local why at
  why=$(sed -n '/^why=/{s///p;q;}' "$1") at=$(sed -n '/^parked=/{s///p;q;}' "$1")
  [ "$why" = budget ] && [[ "$at" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - at )) -ge $(( DISPATCH_ORPHAN_HOURS * 3600 )) ]
}

# run_label <agent> -> the agent's run type, capitalised, for a line of the log ("Codex").
run_label() { local t; t=$(run_type_of_harness "$(harness_profiled "$1" || echo "$1")" 2>/dev/null) && printf '%s\n' "${t^}"; }

# process_gone <slug> <agent> <started> -- exit 0 when the item's run type is watched by its process (liveness
# `process`: codex), started past DISPATCH_REAP_GRACE ago, and its run is no longer live (process_run_live). The tmux
# session is no witness for such an item: wt recycles worktree lanes, so a Claude item can take the same session
# name, and the Claude rows of the panel never hold the run (ar-1087). Like claude_gone it is one witness, and reap
# settles on it only when the reap before also read it gone (reap_confirm).
process_gone() {
  local lv; run_liveness "$2" lv; [ "$lv" = process ] || return 1
  past_reap_grace "$3" || return 1
  ! process_run_live "$1" "$2"
}

# process_run_live <slug> <agent> -- exit 0 while a process matching the run type's `process_match` (codex: `agent-codex run`
# or `resume`, the launch line's timeout or agent-codex itself) has AGENT_QUEUE_ITEM=<slug> in its environment. Only the
# launcher's own processes count: a daemon a Codex command started inherits the variable and may outlive the run. Only
# this user's processes are read (pgrep -u), and one that exited since pgrep listed it is skipped. A
# pgrep that fails, a live process whose environment will not read, or a profile file that fails its check, cannot tell,
# and cannot-tell is live.
process_run_live() {
  local pids p pat
  run_types_ok || return 0
  pat=$(run_type_process_match "$(harness_profiled "$2")" 2>/dev/null) && [ -n "$pat" ] || return 1   # no process to read: nothing live
  pids=$(pgrep -u "$(id -u)" -f "$pat" 2>/dev/null); [ $? -le 1 ] || return 0
  for p in $pids; do
    [ -e "$DISPATCH_PROC/$p" ] || continue
    [ -r "$DISPATCH_PROC/$p/environ" ] || return 0
    tr '\0' '\n' <"$DISPATCH_PROC/$p/environ" | grep -qxF "AGENT_QUEUE_ITEM=$1" && return 0
  done
  return 1
}

# reap_confirm <slug> [what was missed] -- exit 0 when an earlier reap, at least DISPATCH_REAP_CONFIRM seconds before,
# also read the item's Claude as gone (claude_gone); else record this miss and exit 1. One agent-panel
# read is not a witness: on 2026-11-07 (ar-900) a panel at 78% CPU under load 33 left a live session
# out, and reap failed an urgent item whose re-read a minute later listed it. A reap that does not
# read the item gone clears its mark (reap_seen), so only consecutive misses count. The mark stays
# once confirmed, so an item settle_item leaves active (waiting on its open PR) stays gone; it goes
# when the item closes, and cmd_reap prunes the marks of slugs no longer active.
reap_confirm() {
  local f="$DIR/reap-miss/$1" first
  first=$(cat "$f" 2>/dev/null)
  if [ -n "$first" ]; then
    [ $(( $(date +%s) - first )) -ge "$DISPATCH_REAP_CONFIRM" ]; return
  fi
  mkdir -p "${f%/*}" && date +%s > "$f"
  logline "reap: queue item $1's ${2:-Claude is not on agent-panel}; a reap ${DISPATCH_REAP_CONFIRM}s or more from now settles it if it still is not"
  return 1
}

reap_seen() { [ ! -e "$DIR/reap-miss/$1" ] || rm -f "$DIR/reap-miss/$1"; }

# reap_stuck <slug> <item json> <hours> <reason> <row title> -- reap cannot settle the item
# this pass, and nothing will change that on its own: a partial landing nobody finishes, a PR its forge
# cannot read, a row with no merge proof. The reason is logged when the title changes, never on every
# pass (2026-11-16 to 11-18: 526 identical lines from 6 sessions and 2 items; the title, not the reason,
# so a new session name in the reason is no change), and once it has stood <hours> (0: at once) one
# agent row (#red, so fix-red works it) says what to do, then nothing more while it stands; no
# human-sheet row and no page (ar-4765: a stuck item is the fleet's to fix, and triage asks the human
# only for a step a final item names as theirs). A refused row is filed again on the next pass (file_row says each
# refusal on stderr). $DIR/stuck/<slug> holds "<first epoch> <filed 0|1>" and the title; each pass rewrites it, so
# a marker no pass has seen in a day is pruned by cmd_reap. reap_unstuck clears it once the item settles.
reap_stuck() {
  local f="$DIR/stuck/$1" first='' filed=0 was='' now where
  now=$(date +%s)
  { read -r first filed && IFS= read -r was; } 2>/dev/null < "$f"
  if [ "$was" != "$5" ] || [ -z "$first" ]; then first=$now filed=0; logline "$4"; fi
  if [ "$filed" != 1 ] && [ $(( now - first )) -ge $(( $3 * 3600 )) ]; then
    where=$(file_row agent "$2" "$5 (queue item $1) #red #size/s")
    case "$where" in "not filed"*) ;; *) filed=1; logline "queue item $1: $where: $5" ;; esac
    echo "agent row for queue item $1 ($where)"
  fi
  mkdir -p "${f%/*}" && printf '%s %s\n%s\n' "$first" "$filed" "$5" > "$f"
}

reap_unstuck() { [ ! -e "$DIR/stuck/$1" ] || rm -f "$DIR/stuck/$1"; }

# watch_wait <slug>: 0 while reap_stuck holds the item for its watch (reap_close_ok's title), the one
# wait a merged PR does not end.
watch_wait() { [[ "$(sed -n 2p "$DIR/stuck/$1" 2>/dev/null)" == 'fix(red): '* ]]; }

# land_wait <slug>: 0 while reap_stuck holds a partial settle_partial parked for its final landing (PARTIAL_LAND_TITLE).
land_wait() { [[ "$(sed -n 2p "$DIR/stuck/$1" 2>/dev/null)" == "$PARTIAL_LAND_TITLE"* ]]; }

# reap_close_ok <slug> <item json> <session> <state> <what> -> 0 once the item closed done ok. A red
# watch item closes ok only once its watch reads OK (agent-queue watch_close_check): until then it waits
# in review, each pass trying the close again, and after DISPATCH_ORPHAN_HOURS one row says <what> did
# not clear it (reap_stuck), so a fix that did not hold is not left there. Each pass's close is the
# recheck, so the item closes on the first pass after its watch reads OK. 1 on any refusal; the watch
# refusal is agent-queue's exit 6 (AQ_EX_WATCH_OPEN); exit 7 (AQ_EX_VALIDATE_OPEN: its open PR waits on its validate
# item's verdict, ar-8576) parks it in review for that verdict's agent-land to close; any other leaves the item as it was.
reap_close_ok() {
  local rc=0
  SENTINEL_LOCK_WAIT=${REAP_WATCH_BUSY:-$REAP_WATCH_WAIT_S} agent-queue move "$1" "done" --status ok --if "$4" >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || { reap_unstuck "$1"; return 0; }
  if [ "$rc" = "$EX_TEMPFAIL" ]; then
    [ -n "${REAP_WATCH_BUSY:-}" ] || logline "reap: queue item $1 left in $4 for the next pass: its close found a lock busy (exit 75: the queue's, or the Sentinel loop's, which it waits ${REAP_WATCH_WAIT_S}s for)"
    REAP_WATCH_BUSY=0; return 1
  fi
  if [ "$rc" = 7 ] && [ "$4" != review ]; then
    agent-queue move "$1" review --if "$4" >/dev/null && note_add "$1" "$2" "session $3 ended; $5 and its open PR waits on its validate item's verdict, whose agent-land closes it"
  fi
  [ "$rc" = 6 ] || return 1
  if [ "$4" != review ]; then
    agent-queue move "$1" review --if "$4" >/dev/null || return 1
    note_add "$1" "$2" "session $3 ended; $5 and its watch still trips, so it stays in review until the watch reads OK"
  fi
  reap_stuck "$1" "$2" "$DISPATCH_ORPHAN_HOURS" "reaped $3: queue item $1 in review: $5, its watch still trips" \
    "fix(red): $5 but the watch of red item $1 still trips after ${DISPATCH_ORPHAN_HOURS}h; fix what is still red or close the item failed"
  return 1
}

# file_row <human|agent|escalate> <item json> <row text> [<detail line>...] -> where the row went: that side (the human sheet or
# the agent board) of the board the item came from, else of the board project_board names for its
# project (dotfiles-private -> agent-runtime), else of its project's own, with the new row's id ("on the <sheet> sheet as <id>", the form
# follow_moved_gates reads from a drop reason). Each caller's stamp files a row once; from the
# fleet-dispatch runner the row goes to the outbox (exit 4) for inbox-triage while that runner is on, and
# notes files it on the board itself while it is off (`agentctl enabled inbox-triage` exits 1; ar-7321);
# from a hand start it is filed. Exit 3 is a twin already open. A refused row is said on stderr here, with the first
# line of notes' own reason (exit 6 is the intake gate or the daily cap, which only that line tells apart), so no caller has to.
# Each non-empty detail line goes under the row (--detail). An agent row is an item reap or adopt cannot
# settle, stuck work, so it carries `--why runtime-fault` (notes writes the reason and its #high): a gated
# board (intake_gated, every board by default) refuses a row with no evidenced reason (notes exit 6, ar-7558).
# An escalation (escalate: a stuck PR whose fix or land tries are spent) is an agent row the agent board's
# valve may refuse (exit 6: its daily cap, a paused board), and then it goes to the human sheet, which no
# valve gates, so it reaches an owner once, not "not filed" every pass (ar-8163: dotfiles#4542, 2026-12-04).
file_row() {
  local prof sheet row b out re id='' rc=0 lane=() why=() what=sheet det=() l ef err=''
  [ "$1" = human ] || lane=(--agent) why=(--why runtime-fault) what=board
  for l in "${@:4}"; do [ -z "$l" ] || det+=(--detail "$l"); done
  IFS=$'\x1f' read -r prof sheet < <(jq -r '[.profile // "", .project // ""] | join("\u001f")' <<<"$2")
  row=$(item_board_row "$2")
  if [ -n "$row" ]; then IFS=$'\x1f' read -r prof sheet _ <<<"$row"
  else b=$(project_board "$sheet"); sheet=${b:-$sheet}
  fi
  ef=$(mktemp) || ef=/dev/null
  out=$(np "$prof" ptask "$sheet" "${lane[@]}" add "$3" "${det[@]}" --origin fleet-dispatch "${why[@]}" 2>"$ef") || rc=$?
  [ "$ef" = /dev/null ] || { IFS= read -r err < "$ef"; rm -f "$ef"; }
  out=${out%%$'\n'*}   # the new row is the first line notes prints; a detail line under it may carry another id
  re='<!-- id:([A-Za-z0-9_-]+)'
  [[ $out =~ $re ]] && id=${BASH_REMATCH[1]}
  if [ "$rc" = 6 ] && [ "$1" = escalate ]; then
    say "the $sheet board did not take the escalation (notes exit 6${err:+: ${err:0:300}}), so it goes to the human sheet: $3"
    echo "$(file_row human "${@:2}") (the $sheet board refused it: notes exit 6)"
    return
  fi
  case "$rc" in
    0) echo "on the $sheet $what${id:+ as $id}" ;;
    3) echo "joined its twin on the $sheet $what" ;;
    4) echo "in the outbox for the $sheet $what" ;;
    *) echo "not filed: the $sheet $what did not take the row (notes exit $rc)"; say "the $sheet $what did not take the row (notes exit $rc${err:+: ${err:0:300}}): $3" ;;
  esac
}

# host_claude_live <host> <session ids> -- exit 0 when a Claude process for one of those ids runs on that fleet
# worker, 1 when the worker answers and none does, any other rc when it cannot tell: 255 ssh, 124 past the
# worker panel read's bound (_FH_PANEL_SECS), 3 a worker with no /proc (macOS), where live-sessions.sh would read
# every Claude as gone. live-sessions.sh goes as text, as fleet_host_panel sends its library, so the worker runs
# this machine's reader.
host_claude_live() {
  local -a ids
  read -ra ids <<<"$2"
  fleet_host_run "$1" timeout "$_FH_PANEL_SECS" bash -c '[ -r /proc/self/stat ] || exit 3'$'\n'"$(<"$HERE/../lib/live-sessions.sh")"$'\nlive_session_alive "$@"' host-claude-live "${ids[@]}" 2>/dev/null
}

# host_item_gone <slug> <host> <tmux session> <session ids> <started> <agent> -- exit 0 when reap settles an item
# that runs on a fleet worker: the worker itself is lost (host_lost, memoised per pass, so the caller asks it again
# to re-queue the item to a node that answers), or only its Claude is gone. A worker that answers keeps a
# tmux item (its tmux session is the witness, read before this), but a Claude item that records session ids and
# no tmux session (a hand session in a hub window or a main checkout) is judged by the worker's own Claude
# processes, two misses in a row (reap_confirm; a read that cannot tell clears the first). This machine's
# agent-panel and processes cannot see it: read there, razer-laptop holding the lease settled four live
# workstation sessions and started a second session on one (2026-12-07, ar-4935 P3).
host_item_gone() {
  ! host_lost "$2" || return 0
  [ -z "$3" ] && [ -n "$4" ] && panel_lists "$6" || return 1
  host_claude_live "$2" "$4"
  case $? in
    0) host_live_mark "$1" "$2"; reap_seen "$1"; return 1 ;;
    1) past_reap_grace "$5" && reap_confirm "$1" "Claude is not running on $2" ;;
    *) reap_seen "$1"; return 1 ;;
  esac
}

host_lost() {
  local h="$1" f="$DIR/host-miss/$1" now first last b rc=0
  if [ -z "${REAP_HOST[$h]+set}" ]; then
    b=$(fleet_host_run "$h" awk '/^btime / {print $2}' /proc/stat 2>/dev/null) || rc=$?
    REAP_HOST[$h]="0${b:+ $b}"   # with its boot time (host_btime) when it said one
    if [ "$rc" -ne 255 ]; then rm -f "$f"
    elif [ -n "$(store_split_why)" ]; then
      # No witness of our own link: the store has not reached origin in 30 minutes (store_split_why), so a
      # worker that does not answer may be this machine cut off (2026-09-08: 21h of link loss): no miss is
      # counted, and one past DISPATCH_HOST_DEAD after the last starts the run again.
      logline "reap: fleet worker $h did not answer, and this machine has not synced the store in 30 minutes either: no miss counted"
    else
      now=$(date +%s)
      first=$(cat "$f" 2>/dev/null) last=$(stat -c %Y "$f" 2>/dev/null) || last=0
      if [ -z "$first" ] || [ $(( now - last )) -gt "$DISPATCH_HOST_DEAD" ]; then
        mkdir -p "${f%/*}" && echo "$now" > "$f"
        logline "reap: fleet worker $h did not answer; a reap ${DISPATCH_HOST_DEAD}s or more from now re-queues its items if it still has not"
      else
        touch "$f"
        [ $(( now - first )) -lt "$DISPATCH_HOST_DEAD" ] || REAP_HOST[$h]=1
      fi
    fi
  fi
  [ "${REAP_HOST[$h]}" = 1 ]
}

# restoring <server> <tmux session> <session id> -- exit 0 when a lost pane record (world_lost) still
# holds that Claude session, or, for an item that records none, a conversation in that tmux
# session: restore has not reopened it yet. A record that will not read holds every session of its
# server, since cannot-tell is live. REAP_LOST caches one read per pass.
# Why by the Claude first, the rule claude_gone keeps for a live item: wt recycles lane names, so a
# record nobody restored held every later item that ran and ended in one of its lanes; razer's lab
# record pinned 31 such items in running for a day (2026-12-06, ar-7853). Only the item's newest Claude
# counts (reap_once passes it alone): an item dispatch restarted after the death owns a later Claude, so
# its earlier one on the record is not its session; any-of pinned 4 such items on razer for 15h (2026-12-08).
restoring() {
  if [ -z "${REAP_LOST+set}" ]; then
    local f srv held
    REAP_LOST=''
    for f in "$PANES"/*.lost.json; do
      [ -e "$f" ] || continue
      srv=${f##*/}; srv=${srv%.lost.json}
      held=$(jq -r --arg s "$srv" '.panes[] | select(.claude != "") | "\($s)/\(.session)", "sid:\(.claude)"' "$f" 2>/dev/null) ||
        held="$srv/*"
      REAP_LOST+="$held"$'\n'
    done
  fi
  [ -n "$REAP_LOST" ] || return 1
  if [ -n "$3" ]; then
    grep -qxF -f <(printf 'sid:%s\n' $3) -e "$1/*" <<<"$REAP_LOST"
  else
    [ -n "$2" ] && grep -qxF -e "$1/$2" -e "$1/*" <<<"$REAP_LOST"
  fi
}

# cmd_row_tries <project> <lane> <key> [<item>] -> the failed runs one row has left before its failures hold
# it (in_force): DISPATCH_FIX_TRIES less the `failed` records since its last `cleared`, 0 once one with
# hold: true is among them. The records <item> left (settle_row's "queue item <item> ended") are not
# counted, so the caller counts that item's failure itself whether reap has recorded it yet or not.
# agent-queue settle-after reads it to tell a failed phase that runs again from one that asks (ar-6144).
cmd_row_tries() {
  [ $# -ge 3 ] || { say "usage: fleet-dispatch row-tries <project> <lane> <key> [<item>]"; return 2; }
  [ -f "$VERDICTS" ] || { echo "$DISPATCH_FIX_TRIES"; return 0; }
  # bounded: a numeric setting
  jq -rRn --arg p "$1" --arg l "$2" --arg k "$3" --arg it "${4:-}" --argjson tries "$DISPATCH_FIX_TRIES" '
    [inputs | fromjson? | objects | select(.project == $p and .lane == $l and .key == $k)
      | select(.verdict == "failed" or .verdict == "cleared")]
    | ([to_entries[] | select(.value.verdict == "cleared") | .key] | max // -1) as $c
    | [to_entries[] | select(.key > $c and .value.verdict == "failed") | .value
      | select($it == "" or ((.reason // "") | startswith("queue item \($it) ended") | not))] as $n
    | if any($n[]; .hold == true) then 0 else ([$tries - ($n | length), 0] | max) end' "$VERDICTS"
}

# item_ask <slug> <item json> -> the ask tag (`<id>[=<option>[+<option>]]`, ask_home) of the pending ask the item
# waits on: the newest one filed for it (`agent-ask post --task <slug>`, by created), else the one its
# `ask:` names, else the newest one with no task that one of its runs asked (the ask's first
# `claude_session:` is in the item's `sessions:`); nothing when no such ask is pending. An untagged ask
# counts because a run that posts without --task is still blocked on it: ar-4229's green PR was given
# a lander while ask yaEAMh, which an earlier run of it posted, still held the merge (2026-11-23,
# ar-4892). The ask's project is not compared: a run files under its cwd's project (yaEAMh is
# home-config) while a dotfiles item is agent-runtime. The tag names every option the ask offers, since any answer the human gives
# is the decision the run stopped for. Fails when the asks cannot be read, so the caller moves nothing
# on a guess.
item_ask() {
  local own sids asks
  IFS=$'\x1f' read -r own sids < <(jq -r '[.ask // "", .sessions // ""] | join("\u001f")' <<<"$2")
  asks=$(open_asks) || return 1
  awk -F'\t' -v s="$1" -v own="$own" -v sids=" $sids " '
    function tag(   n, o, i, t) {
      n = split($7, o, "|"); t = ""
      for (i = 1; i <= n; i++) { sub(/ .*/, "", o[i]); if (o[i] != "") t = t (t == "" ? "" : "+") o[i] }
      return $1 (t == "" ? "" : "=" t)
    }
    $8 == s && $12 >= at { id = tag(); at = $12 }
    $8 == "" && $16 != "" && index(sids, " " $16 " ") && $12 >= rat { run = tag(); rat = $12 }
    $1 == own { mine = tag() }
    END { print (id != "" ? id : (mine != "" ? mine : run)) }' <<<"$asks"
}

# settle_held -> rc 0 while the land stage's hold (stage_held land) stops settling: the registry folds settle
# (merged -> done) into land, so the one switch stops both. No row is closed or handed back, and once it is released
# the next pass settles them (close_row, settle_row, unstart_orphans). Nothing is logged: `stopped` and Home show the hold.
settle_held() { stage_held land >/dev/null; }

# close_row <slug> [open] [item json] -- an item with a row, done ok, whose row is still started (or, with `open`, not
# started yet: a row gated on a cancelled ask or held by failures, land_row): the session died before
# agent-land closed it, or closed the item before its PR merged (land_orphan). Closed only on merge proof (agent-merge-proof.sh) of the item's
# merged: commit in the checkout of the repo its PR names, with proof "pr:<N> commit:<sha12>"; with no proof the
# row is left started and the reason logged once (reap_stuck), so a false close never happens. A close notes
# refuses (an open child row) goes the same way: its first error line is logged, keyed on the row so a changing error is one fact.
close_row() {
  local it=${3:-} row prof project lane key flag=() oid pr dir out err rc=1 info state r line MERGE_PROOF_REMOTE=${MERGE_PROOF_REMOTE:-origin}
  ! settle_held || return 0
  [ -n "$it" ] || it=$(agent-queue show "$1" --json 2>/dev/null) || return 0
  row=$(item_board_row "$it"); [ -n "$row" ] || return 0
  IFS=$'\x1f' read -r prof project lane key <<<"$row"
  [ "$lane" = agent ] && flag=(--agent)
  line=$(row_line "$prof" "$project" "$lane" "$key")
  [[ $line == '- [/]'* || ( "${2:-}" = open && $line == '- [ ]'* ) ]] || { reap_unstuck "$1"; return 0; }
  # A row another open item names closes with that item's landing, as agent-land's row_worker leaves it: an
  # ask's resume item shares its asking item's row (ask-resume asking_row). A --repeat rerun keeps the slug,
  # so the other item is told by its file (row_newer_item). A queue that cannot be read leaves the row too.
  local shared
  shared=$(agent-queue list --json --state active 2>/dev/null |
    jq -s --slurpfile it <(printf '%s\n' "$it") 'any(.[]; (.row // "" | ascii_downcase) == ($it[0].row // "" | ascii_downcase) and .file != $it[0].file)') || return 0
  [ "$shared" = false ] || { reap_unstuck "$1"; return 0; }
  # The row closes on the item's first PR: pr: and merged: are lists in step, one PR per repo.
  oid=$(jq -r '.merged // "" | split(" ")[0] // empty' <<<"$it"); pr=$(jq -r '.pr // "" | split(" ")[0] // empty' <<<"$it")
  dir=$(so_pr_dir "$pr" "$project")
  # A merged: that is no commit (fix-ci-ghw's held its PR ref, 2026-11-13) is re-read from the forge,
  # for an item with one PR, so the lists stay in step; agent-queue set refuses such a value now.
  if [ -n "$oid" ] && [[ ! "$oid" =~ ^[0-9a-f]+$ ]] && [ "$(jq -r '.pr // "" | split(" ") | length' <<<"$it")" = 1 ] &&
    info=$(item_pr_state "$1" "$it"); then
    read -r state info _ <<<"$info"; info=${info#-}
    if [ "$state" = MERGED ] && [ -n "$info" ] && { ! own_record "$1" "$it" || agent-queue set "$1" "merged=$info" >/dev/null; }; then oid=$info; fi
  fi
  # Proven on the forge's remote, as agent-land proves it: home-config's only remote is forgejo.
  local frc=1
  if [ -n "$dir" ]; then r=$(so_forge_remote "$dir"); frc=$?; [ "$frc" != 0 ] || MERGE_PROOF_REMOTE=${r%% *}; fi
  if [ -z "$oid" ]; then out='no merged commit'
  elif [ -z "$dir" ]; then out="no checkout of the repo $pr names"
  elif [ "$frc" = 2 ]; then out="$dir is Forgejo-canonical with no remote on a listed Forgejo host"
  elif ! r=$(merge_proof_branch "$dir"); then out="no $MERGE_PROOF_REMOTE branch to prove on in $dir"
  else out=$(merge_proof "$dir" "${pr##*#}" "$r" "$oid" 2>&1); rc=$?
  fi
  if [ "$rc" != 0 ]; then
    # Not at once: a refusal can be a checkout that has not fetched yet, and the next fetch proves it.
    reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" \
      "queue item $1: $project row left $([[ $line == '- [ ]'* ]] && echo open || echo started), no merge proof: $out" \
      "chore(board): no merge proof for PR $pr ($out); close $project row $key with its proof, or correct the item's merged:"
    return 0
  fi
  if ! err=$(np "$prof" ptask "$project" "${flag[@]}" done "$key" --proof "pr:$([[ "$pr" == */*#* ]] && echo "$pr" || echo "${pr##*#}") commit:${oid:0:12}" 2>&1); then
    err=$(grep -m1 . <<<"$err"); err=${err#error: }
    reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" "queue item $1: closing $project row $key failed: ${err:-notes gave no reason}" \
      "chore(board): dispatch cannot close $project row $key on merged PR $pr; run notes ptask $project done $key to see why, then fix the row or close it"
    return 0
  fi
  reap_unstuck "$1"
  logline "closed $project $lane row on merge proof ($out): $key"
  settle_event "$project" "row closed on merge proof" --item "$1" --id "$key" --pr "$pr" --sha "$oid"
  echo "closed $project: $key (queue item $1, PR $pr merged)"
}

# settle_row <slug> -- an item with a row that ended failed or cancelled hands it back: un-start it
# and record `failed` with the item and its end reason, so the row is judged again, or held and asked
# about at DISPATCH_FIX_TRIES failures (in_force, ask_failed_rows). A run that ended for a cause outside the model (unrated_end: a usage limit, a provider
# fault, a refusal, a cut) records nothing: nothing about the row failed, so it stays a candidate,
# and a hold earlier real failures left stands. So does a run that ended `returned` (agent-queue
# return, a session's own hand-back, never the model's miss; it is not in UNRATED_ENDS, which --end
# and set accept), when its row carries the gate the return put on it: two of them asked "start again after 2 failed runs?" about ar-2488 and each
# answered retry started another session (ar-5955). Idempotent: a row no longer started is left alone, and
# so is a row a newer item names (row_newer_item).
settle_row() {
  local it row prof project lane key flag=()
  ! settle_held || return 0
  it=$(agent-queue show "$1" --json 2>/dev/null) || return 0
  [ "$(jq -r '.state + "/" + (.status // "")' <<<"$it")" = done/ok ] && return 0
  [ "$(jq -r .state <<<"$it")" = "done" ] || return 0
  row=$(item_board_row "$it"); [ -n "$row" ] || return 0
  IFS=$'\x1f' read -r prof project lane key <<<"$row"
  [ "$lane" = agent ] && flag=(--agent)
  local line end gated=''
  line=$(row_line "$prof" "$project" "$lane" "$key")
  [[ "$line" == '- [/]'* ]] || return 0
  ! row_newer_item "$it" || return 0
  ! cancel_drop "$it" "$prof" "$project" "$key" "${flag[@]}" || return 0
  np "$prof" ptask "$project" "${flag[@]}" unstart "$key" >/dev/null 2>&1
  end=$(jq -r '.end_reason // ""' <<<"$it")
  # A returned run whose row carries the gate the return put on it handed the row back on purpose; one
  # with no gate (the return's gate or un-start failed) would refill at once, so it still counts.
  [ "$end" != returned ] || ! grep -qE '(^|[[:space:]])#(at|after|ask|hold|pr|rbw|nightly|outbox)/' <<<"${line%%<!--*}" || gated=1
  unrated_end "$end" || [ -n "$gated" ] ||
    jq -cn --arg p "$project" --arg l "$lane" --arg k "$key" --arg at "$(date -Iseconds)" --arg st "$(jq -r .status <<<"$it")" \
      --arg s "$1" --arg e "$end" \
      '{project: $p, lane: $l, key: $k, verdict: "failed", reason: "queue item \($s) ended \($st)\(if $e != "" then ", \($e)" else "" end)", at: $at}' >> "$VERDICTS"
  logline "settled queue item $1: $project $lane row un-started: $key"
  settle_event "$project" "row un-started: item ended $(jq -r .status <<<"$it")" --item "$1" --id "$key"
  echo "un-started $project: $key (queue item $1 ended $(jq -r .status <<<"$it")${end:+, $end})"
}

# cancel_drop <item json> <profile> <project> <key> [--agent] -- an item cancelled as the end of the work, not
# of a run: on the human's words (cancel --ask, an answered ask, or --quote; agent-queue's cancel_why ends the
# why with "(ask <id>)" or "(the human: '...')"), or by a session that found it done, a duplicate or moot (cancel
# --as, cancel_as:; agent-queue refuses a session's plain cancel of a row item, cancel_row_check). Its row is dropped with the cancel_why, no failure recorded, so it is never judged again.
# A return (end_reason returned, which may carry an ask too) only handed the row back, so it and any other end
# return 1, doing nothing. A drop notes refuses leaves the row started and is reported once by reap_stuck; the
# next pass tries again. ar-7645: the Fable phase the human cancelled ("CANCLE IT NOW") was un-started here and
# dispatched again within the hour; ar-7884: ar-3360, cancelled as a duplicate, went back to Next up.
# DROPS_ROW_JQ is that test, which row_newer_item reads too.
# shellcheck disable=SC2016  # literal jq
DROPS_ROW_JQ='def drops_row: .status == "cancelled" and (.end_reason // "") != "returned" and (.cancel_why // "") != ""
  and ((.cancel_as // "") != "" or (.cancel_why | test("\\((ask [A-Za-z0-9_-]+|the human: \u0027.*\u0027)\\)$")));'
cancel_drop() {
  local it=$1 prof=$2 project=$3 key=$4 why as slug err said
  shift 4
  IFS=$'\x1f' read -r why as < <(jq -r "$DROPS_ROW_JQ"'select(drops_row) | [.cancel_why, .cancel_as // ""] | join("\u001f")' <<<"$it")
  [ -n "$why" ] || return 1
  if [ -n "$as" ]; then said="cancelled as $as"; else said="the human cancelled it"; fi
  slug=$(jq -r .slug <<<"$it")
  if ! err=$(np "$prof" ptask "$project" "$@" drop "$key" --why "$why" 2>&1); then
    err=$(grep -m1 . <<<"$err"); err=${err#error: }
    reap_stuck "$slug" "$it" "$DISPATCH_ORPHAN_HOURS" "queue item $slug: dropping $project row $key ($said) failed: ${err:-notes gave no reason}" \
      "chore(board): dispatch cannot drop $project row $key ($said); run notes ptask $project drop $key --why '<why>' to see why, then fix the row or drop it"
    return 0
  fi
  reap_unstuck "$slug"
  logline "settled queue item $slug: $project row dropped ($said): $key"
  settle_event "$project" "row dropped: $said" --item "$slug" --id "$key"
  echo "dropped $project: $key (queue item $slug cancelled: $why)"
}

# row_newer_item <item json> -- another queue item names this item's row and holds it: still active (a
# fill starts the row), ended ok after it (its landing closes the row: land_orphan), or ended at or after it in a cancel that drops the row (drops_row: cancel_drop).
# The row is that item's, so an older run settling again (reap reads two days of ended items) must not un-start it or count its own failure twice (ar-4678: one failed item un-started ar-4041 under its rerun three times), nor un-start it before the newer cancel can drop it (ar-7930: the row came back to the board).
# A queue that cannot be read reads as none, the behaviour before.
row_newer_item() {
  local row fin file since
  IFS=$'\x1f' read -r row fin file < <(jq -r '[.row // "", .finished // "", .file // ""] | join("\u001f")' <<<"$1")
  since=$(date -d "${fin:0:10} -1 day" +%F 2>/dev/null) || since=$(date -d '-2 days' +%F)
  { agent-queue list --json 2>/dev/null; agent-queue list --json --state done --since "$since" 2>/dev/null; } |
    jq -se --arg r "$row" --arg f "$fin" --arg file "$file" \
      "$DROPS_ROW_JQ"'any(.[]; .row == $r and .file != $file and (.state != "done" or ((.finished // "") as $n
        | (.status == "ok" and $n > $f) or (drops_row and $n >= $f))))' >/dev/null
}

# item_pr_state <slug> <item json> -> PR_STATE_JQ's line for the item's PR; fails when its forge cannot
# be read, 3 when a pr: of one PR names one its forge says does not exist (so_pr_view).
# A bare pr: names no repo and one project spans repos, so it reads from the
# project's checkout and prints nothing unless a line of the PR's body is exactly the item's `Item:` stamp.
# A pr: of several PRs (one per repo, a public and private split) reads each one: OPEN while any is open,
# else CLOSED while any closed unmerged, else MERGED with each merge commit comma-joined in pr: order
# (`-` when one has none), so a caller recording merged: keeps the lists in step. Read whole, the list
# named no repo gh could read: 549 "could not read PR" lines in the dispatch log by 2026-11-25 (ar-1431).
item_pr_state() {
  local pr project ref line st oid oids='' nooid='' pick='' state=MERGED
  IFS=$'\x1f' read -r pr project < <(jq -r '[.pr // "", .project // ""] | join("\u001f")' <<<"$2")
  [ -n "$pr" ] || return 1
  if [[ "$pr" == *" "* ]]; then
    for ref in $pr; do
      [[ "$ref" == */*#* ]] || return 1
      line=$(so_pr_view "$ref" "$(so_pr_dir "$ref" "$project")" "$PR_STATE_JSON" "$PR_STATE_JQ") && [ -n "$line" ] || return 1
      read -r st oid _ <<<"$line"
      oids+="${oids:+,}$oid"; [ "$oid" != - ] || nooid=1
      case "$state:$st" in
        OPEN:*) ;;
        *:OPEN | MERGED:CLOSED) state=$st pick=$line ;;
        MERGED:MERGED) [ -n "$pick" ] || pick=$line ;;
        MERGED:*) state=$st pick=$line ;;
      esac
    done
    [ -z "$nooid" ] || oids=-
    [ "$state" != MERGED ] || { read -r _ _ line <<<"$pick"; pick="MERGED $oids $line"; }
    echo "$pick"; return
  fi
  if [[ "$pr" == */*#* ]]; then so_pr_view "$pr" "$(so_pr_dir "$pr" "$project")" "$PR_STATE_JSON" "$PR_STATE_JQ"; return; fi
  so_pr_view "$pr" "$(project_repo_path "$project")" "$PR_STATE_JSON,body" \
    "select(any(.body | split(\"\n\")[] | rtrimstr(\"\r\"); . == \"Item: $1\")) | $PR_STATE_JQ"
}

# restart_human_item <slug> <item json> <end reason> -- the human's own requeued item keeps its start-now
# lane (agent-queue start: add's guards, no new bypass), except after a usage limit or a provider refusal: a hand
# start would launch into the same limit, so a pass starts it when there is room. stdin and fd 3 are closed, so the
# launch cannot read the reap loop's pipe.
restart_human_item() {
  [ "$3" = limit ] || [ "$3" = provider ] || [ "$(jq -r '.from // ""' <<<"$2")" != human ] || agent-queue start "$1" </dev/null 3<&- || true
}

# after_cleared_since <item json> <time> -> the item's after: item that closed last, when every one closed ok (a cancelled one holds it, hold_for)
# and that one finished after <time> (both UTC ISO stamps, so they compare as text); fails otherwise,
# and on an after: item the queue no longer finds.
after_cleared_since() {
  local a j st fin last='' lastfin=''
  for a in $(jq -r '.after // ""' <<<"$1"); do
    j=$(agent-queue show "$a" --json 2>/dev/null) || return 1
    IFS=$'\x1f' read -r st fin < <(jq -r '[(.state // "") + "/" + (.status // ""), .finished // ""] | join("\u001f")' <<<"$j")
    [ "$st" = done/ok ] || return 1
    [[ ! "$fin" > "$lastfin" ]] || last=$a lastfin=$fin
  done
  [ -n "$last" ] && [ -n "$2" ] && [[ "$lastfin" > "$2" ]] || return 1
  echo "$last"
}

# settle_partial <slug> <session> -- settle_item for an item merged as a partial. A partial merge proves only
# one repo landed, and with its session gone nobody makes the final landing (ucp-162 sat in review from
# 2026-11-08): the next start finishes it (pr_line), once. A second run that also ends without it parks in
# review instead of looping: with its last PR open, own_parked_pr owns that PR from there (stamped partial_parked),
# as it does at once for a run that handed off awaiting that PR's checks (awaits_checks),
# else with its own note (PARTIAL_PARKED) and a row; "second" is read from
# note_head, so a run an ask's answer started (ar-6900) is a first run. A parked one that waits on something
# outside it goes back for one more start once that changes after it parked: its last after: item closes
# (ucp-2350 sat in review from 2026-11-22 01:26 behind an after: item done at 09:12, ar-5322), or the rest of
# its PRs merged (partial_rest_merged: ar-4985's .dotfiles#3343 merged 11-24 03:02, 76 minutes after it parked,
# and it sat a week, ar-7078). A run that ends without the landing again parks for good. The first requeue moves
# with cause partial, so its run is filed unrated; the unpark's requeue rates the parked run. Like the two below,
# it runs inside settle_item and reads its st and it, and its set_end and requeue_blocked.
PARTIAL_REQUEUED='its final landing' PARTIAL_PARKED='ended again without its final landing' PARTIAL_LAND_TITLE='chore(land): '
settle_partial() {
  local cleared='' merged='' since head v a
  # Its final landing waits on a live validate item (agent-land validate_gate), whose session lands it:
  # a requeue starts a session with nothing to do, and a second end files a stuck row (ar-5237, ar-5334).
  v=$(live_validate "$1" "$it")
  if [ -n "$v" ]; then
    [ "$st" != review ] || return 0
    agent-queue move "$1" review --if "$st" >/dev/null || return 0
    note_add "$1" "$it" "session $2 ended; $v lands its final landing"
    logline "reaped $2: queue item $1 in review: $v lands its final landing"
    return 0
  fi
  # Its final landing waits on a pending ask it holds (item_ask): a requeue starts a session with nothing to
  # do, and that run's end parks it in review with a stuck row (ar-6520 ran twice on ask KchbZD). It waits in
  # waiting/, where the answer sends it back with the decision and the partial kept (agent-ask
  # requeue_waiting); a return to its row, settle_item's way (ask_home), would close it and drop the partial.
  # Reap reads a waiting item every pass, so an ask that closes with no answer delivered to it (cancelled,
  # or answered before the move) falls through to the requeue below on the next one.
  a=$(item_ask "$1" "$it") || {
    reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" "reaped $2: queue item $1 left: agent-ask could not be read" \
      "chore(review): reap has not read agent-ask for ${DISPATCH_ORPHAN_HOURS}h, so it cannot settle the item"
    return 0
  }
  if [ -n "$a" ]; then
    [ "$st" != waiting ] || return 0
    agent-queue move "$1" waiting --if "$st" >/dev/null || return 0
    note_add "$1" "$it" "session $2 ended; its final landing waits on ask ${a%%=*}, whose answer requeues it"
    logline "reaped $2: queue item $1 waiting: its final landing waits on ask ${a%%=*}"
    return 0
  fi
  if [ "$st" = review ]; then
    since=$(jq -r '.review // ""' <<<"$it")
    cleared=$(after_cleared_since "$it" "$since") || cleared=''
    [ -n "$cleared" ] || merged=$(partial_rest_merged "$it" "$since") || merged=''
  fi
  # Handed off awaiting its open PR's checks: parked on that PR; one no longer open goes on below like any other run.
  [ "$st" != review ] || [ -n "$cleared$merged" ] || partial_owned "$it" || ! awaits_checks "$it" ||
    ! partial_own_open_pr "$1" "$2" "$it" || return 0
  head=$(note_head "$it")
  if [ -n "$cleared$merged" ] || { [[ "$head" != *"ended: $PARTIAL_REQUEUED"* && "$head" != *"$PARTIAL_PARKED"* ]] &&
    ! partial_owned "$it"; }; then
    set_end
    # Its first requeue files the run unrated (cause partial, lib/end-reasons.sh), unless it has an end of its own
    # (a rated one, timeout or stopped, stays rated); an unpark rates the parked run.
    if [ -n "$cleared$merged" ]; then partial_unpark "$1" "$it"; elif [ -z "$why" ]; then end+=(--cause partial); fi
    requeue_blocked "$1" "$2" "$PARTIAL_REQUEUED, after $(jq -r '.pr // "a PR"' <<<"$it") merged as a partial${cleared:+, now that $cleared closed}${merged:+, now that $merged merged}"
    [ -z "$cleared$merged" ] || reap_unstuck "$1"
    return 0
  fi
  [ "$st" = review ] || agent-queue move "$1" review --if "$st" >/dev/null || return 0
  ! partial_own_open_pr "$1" "$2" "$it" || return 0
  [[ "$head" == *"$PARTIAL_PARKED"* ]] ||
    note_add "$1" "$it" "session $2 $PARTIAL_PARKED; parked in review until its after: item or the rest of its PRs land"
  reap_stuck "$1" "$it" 0 "reaped $2: queue item $1 waits for its final landing (partial, its requeued run ended without it)" \
    "$PARTIAL_LAND_TITLE$(jq -r '.pr // "its PR"' <<<"$it") merged as a partial and two runs ended without the final landing; land the rest or close it"
}

# awaits_checks <item json> -- the run that ended handed the item off waiting on its open PR's checks (agent-land
# wait_handoff: end_reason handoff, awaiting: that PR). reap reads its session as ended whatever its pane does
# (reap_once), and a partial is parked on that PR as partial_own_open_pr parks one: a requeue would start a session
# only to wait on the same checks. agent-queue refused that handoff for a partial, and bar-231's session waited 14h on
# unity-core-playground#3683 (ar-7559). end_reason goes when a run starts, and once parked partial_owned holds it; a
# PR no longer open gets the run's usual requeue or park.
awaits_checks() { jq -e '.end_reason == "handoff" and (.awaiting // "") != ""' <<<"$1" >/dev/null; }

# handoff_ended <slug> <state> <server> <session> <host> <live> -- exit 0 for an item in review on this host whose run
# handed it off awaiting its PR's checks (awaits_checks): that run has ended whatever its pane does. Told to wind down,
# it may idle at its prompt for good, and reap_once leaves a live session parked on a PR to itself, so own_parked_pr
# never owned the PR: P1 of can-we-do-a-frolicking-mitten handed off .dotfiles#4709 at 19:27 and its cancelled image
# job sat 14h with no rerun, then behind a lost pane record that restore never consumed (ar-7748). A session still
# open (<live> 0) is closed as its /wind-down would have, so the fix-ci or lander own_parked_pr starts is the PR's
# only agent; one that will not close leaves the item for the next pass. A peer host's item keeps host_lost's witness.
handoff_ended() {
  [ "$2" = review ] && [ -z "$5" ] && awaits_checks "$(agent-queue show "$1" --json 2>/dev/null)" || return 1
  [ "$6" = 0 ] && [ -n "$4" ] || return 0
  tmux-close -L "$3" session "$4" >/dev/null 2>&1 || return 1
  logline "closed $4: queue item $1 was handed off to review awaiting its PR's checks, and its session never wound down"
}

# settle_waiting_noask <slug> <session> -- settle_item for a waiting item with no pending ask, PR or report.
# waiting/ is for an item whose session needs the human, and that need is a pending ask: with none, nothing
# would ever move it, so it goes back for its next start (ar-5661). Once: a run that ends waiting again after
# that requeue stays parked, with one row.
settle_waiting_noask() {
  if [[ "$(note_head "$it")" == *"ended: waiting with no ask, PR or report; requeued"* ]]; then
    reap_stuck "$1" "$it" 0 "reaped $2: queue item $1 waits again with no ask, PR or report after its requeue" \
      "chore(review): queue item $1 twice ended waiting with no ask, PR or report; find what it waits on or close it"
    return 0
  fi
  set_end; requeue_blocked "$1" "$2" "waiting with no ask, PR or report"
}

# settle_provider <slug> <session> -- settle_item for a run that ended on a provider refusal (an opencode or
# agy source's quota, rate limit or outage): that is the source's, not the item's, so it goes back, and
# provider_hold_scan holds the source until its window resets, so the next start waits. DISPATCH_FIX_TRIES
# bounds it, counted on provider_tries:, so a provider that refuses every run fails the item instead of
# starting it once a hold window for good (ar-2991 and ar-2992 failed at the Go 5-hour limit, ar-3463).
# Fails (1) past the bound, for settle_item to fail the item; 0 when settled.
settle_provider() {
  local ptries; ptries=$(jq -r '.provider_tries // 0' <<<"$it"); [[ "$ptries" =~ ^[0-9]+$ ]] || ptries=0
  [ "$ptries" -lt "$DISPATCH_FIX_TRIES" ] || return 1
  agent-queue set "$1" "provider_tries=$((ptries + 1))" >/dev/null || return 0
  requeue_blocked "$1" "$2" "a provider refusal, try $((ptries + 1)) of $DISPATCH_FIX_TRIES: its source waits out the provider hold"
}

# ask_home <slug> <item json> <ask tag> <state> <why> -- an item whose work waits on a pending ask (item_ask's
# `<id>[=<option>[+<option>]]`) goes where a wait on the human lives, never queued/ (ar-7309): the queue holds only
# work that starts with no human. With a board row and no PR it goes back to that row gated #ask/<id>[/<option>...]
# (agent-queue return --gate): dispatch promotes the row once the human answers, and ask_decisions carries the
# answer into the new brief. One the row cannot carry waits in waiting/ on the ask, as settle_partial parks a
# partial landing, and the answer sends it back to the queue with the decision (agent-ask requeue_waiting): an
# open PR (a returned item would leave it stranded, and adopt-prs would give it a lander past the ask), work a
# new item would not start from (a pushed `branch:` or a `salvage:`), an item with no row (a validate, red or
# after-deploy item, whose fields a row cannot carry), and an item with queued followers (a return takes every
# queued item `after:` it back to its row too, and a returned root reads dead to one left behind, so only the asking
# item moves, to waiting/, and its followers stay queued behind it; ar-8774). A queued item (the sweep, reap_ask_held) is returned only
# while still queued (AQ_RETURN_QUEUED). Prints where it went; fails when neither took it, when a waiting item's
# row refused it, or when the ask's gate read clear or dead (answered or closed meanwhile: the next pass settles it).
ask_home() {
  local err cur
  if row_carries "$2"; then
    if err=$(AQ_RETURN_QUEUED=$([ "$4" != queued ] || echo 1) agent-queue return "$1" --gate "ask:$3" \
      --why "$5: its board row waits on that ask, and the answer starts it again" 2>&1 >/dev/null); then
      echo "returned to its board row behind ask ${3%%=*}"; return 0
    fi
    # A return that closed the item but did not finish the row says so and leaves no item to park.
    cur=$(item_state "$1")
    [ "$cur" != "done" ] || { echo "returned behind ask ${3%%=*}, but: ${err##*$'\n'}"; return 0; }
    [ "$cur" = "$4" ] || return 1
    case "$err" in *"already clear"* | *"can never clear"*) return 1 ;; esac
  fi
  # Already in waiting/, its row refused it: reap_stuck holds it, rather than a note and a log line every pass.
  [ "$4" != waiting ] || return 1
  agent-queue move "$1" waiting --if "$4" >/dev/null 2>&1 || return 1
  note_add "$1" "$2" "$5; it waits in waiting/ until the human answers it"
  echo "waiting on ask ${3%%=*}"
}

# row_carries <item json> -- its board row can carry the item's wait on the human (ask_home): it has a row
# (`row:` or a `from: board:`, agent-queue item_row) and no work a new item would lose (a PR, a pushed
# `branch:`, a `salvage:`) and no queued item `after:` it. agent-queue return takes every queued follower back to
# its own row with the root (chain_of), and a returned root closes cancelled, which reads as a dead `after:` hold
# for any follower left behind; so an item with followers waits in waiting/, where it stays open and touches no
# other item (ar-8774: P83 ended on its own ask and returned P7r, P8r and P42r, whose rows only follow it).
row_carries() {
  local slug followers
  jq -e '(.pr // "") == "" and (.branch // "") == "" and (.salvage // "") == ""
    and ((.row // "") != "" or ((.from // "") | startswith("board:")))' <<<"$1" >/dev/null || return 1
  # Fail closed: no slug or an unreadable queue reads as followers, so the item parks in waiting/ and is never returned blind.
  slug=$(jq -r '.slug // empty' <<<"$1"); [ -n "$slug" ] || return 1
  followers=$(queued_followers "$slug") || return 1
  [ -z "$followers" ]
}

# queued_followers <slug> -- the slugs of the queued items whose `after:` names it (the chain `return` would take);
# fails when the queue cannot be read.
queued_followers() {
  local list
  list=$(agent-queue list --json --state queued 2>/dev/null) || return 1
  jq -r --arg s "$1" 'select([(.after // "") | scan("[^ ,]+")] | index($s)) | .slug' <<<"$list"
}

# reap_ask_held -- the queued items a pending ask holds (`requeue --ask` put them there until ar-7309) go where
# ask_home puts a wait on the human. Nothing queues one any more, so once those are gone it finds none: an
# answered ask releases its item, and a cancelled one is a dead hold (settle-after).
reap_ask_held() {
  local slug ask it out
  while IFS=$'\t' read -r slug ask; do
    it=$(agent-queue show "$slug" --json 2>/dev/null) && [ -n "$it" ] || continue
    if out=$(ask_home "$slug" "$it" "$ask" queued "queued on ask ${ask%%=*}"); then logline "reap: queue item $slug $out"
    else
      reap_stuck "$slug" "$it" "$DISPATCH_ORPHAN_HOURS" "reap: queue item $slug stays queued on ask ${ask%%=*}: neither its row nor waiting/ took it" \
        "chore(review): queue item $slug has stayed queued on ask ${ask%%=*} for ${DISPATCH_ORPHAN_HOURS}h with no row or waiting/ taking it; return it or close it"
    fi
  done < <(agent-queue list --json --state queued 2>/dev/null |
    jq -r '(.hold // "" | tostring | capture("^ask:(?<a>[^ ]+) \\(pending\\)").a) as $a | [.slug, $a] | @tsv' 2>/dev/null)
}

# settle_item <slug> <session> -- its session is gone. Closed by the session: nothing to do.
# Still open, it goes by its PR's state (merged: when the item has one, else item_pr_state): MERGED records merged: and is done ok (and
# a board row still started closes on merge proof, close_row), OPEN waits in review/ for the merge
# (where a --pr-only run leaves it; waiting/ is only for an item whose session needs the human), CLOSED is failed; a state its forge cannot read (so_pr_view), or a bare pr: whose PR
# lacks the item's stamp, leaves it for the next pass. No PR but a `report` (a doc+ask kind's
# doc, a stack-review report) is done ok: that was the deliverable. A review item with neither stays
# parked, and so does a waiting one whose pending ask its row cannot carry; a waiting one with no ask goes
# back to queued/ once (ar-5661). Any other item with neither is failed, the reason in note.
# Every move is a compare-and-set on the state read here (`--if`), and a note is written only after
# it: an item its session closed or a human requeued meanwhile is left as it is. So is one already queued
# when read here: item_sessions lists none, so its session (on an ask) or a human requeued it after that
# list, and it waits for its next start, PR or not (consoles-p3 failed so, 2026-11-13, ar-2267). merged: goes first,
# since agent-queue closes an item with a PR ok only once it has one; it is the PR's fact either way.
# A Codex or opencode run that ends without closing also records why (item_end, --end), named in the note; a failed close that read none records `stopped` (failed_end). A run that was blocked, not wrong, is not failed: one
# with a pending ask for its item goes where ask_home puts a wait on the human (its board row behind the ask,
# else waiting/; a review item too), and one that ended at the plan's usage limit, after a partial landing,
# or before its `after:` item finished, goes back to queued/ for its next start.
# Each note is added in front of the one the session left (note_add), never over it.
settle_item() {
  local st it pr report info state='' oid head='' ci='' mergeable='' reruns='' redjobs='' end=() why='' ask after; st=$(item_state "$1")
  # set_end -- why this run ended, asked only by the branches that record it.
  set_end() { why=$(item_end "$it"); [ -z "$why" ] || end=(--end "$why"); }
  # requeue_blocked <slug> <session> <reason> -- back to queued/, where the next start waits on what blocked
  # it. Reads settle_item's st, it, end and why: call set_end first so the end reason goes with it.
  requeue_blocked() {
    agent-queue move "$1" queued ${end[@]+"${end[@]}"} --if "$st" >/dev/null || return 0
    note_add "$1" "$it" "session $2 ended: $3; requeued${why:+ (end_reason: $why)}"
    logline "reaped $2: session gone, queue item $1 requeued: $3"
    echo "requeued queue item $1 ($2 ended: $3)"; restart_human_item "$1" "$it" "$why"
  }
  case "$st" in running | waiting | review) ;; *) logline "reaped $2: queue item $1 ${st:-gone}"; return 0 ;; esac
  it=$(item_with_branch_pr "$1" "$2")
  [ "$(jq -r '.partial // ""' <<<"$it")" != yes ] || { settle_partial "$1" "$2"; return 0; }
  IFS=$'\x1f' read -r pr report oid < <(jq -r '[.pr // "", .report // "", .merged // ""] | join("\u001f")' <<<"$it")
  if [ -n "$pr" ] && [ -n "$oid" ]; then state=MERGED
  elif [ -n "$pr" ]; then info=$(item_pr_state "$1" "$it") || info=''; read -r state oid head ci mergeable reruns redjobs <<<"$info"; oid=${oid#-} oid=${oid//,/ } head=${head#-}
  fi
  # A run that filed a question for its item and stopped (4 of 24 Codex runs that asked, 2026-11-10, failed
  # here before) waits on the human where ask_home puts it, never in queued/, while its work is unfinished
  # (no report, no PR or an open one). A report or a merge is the work done, ask or not.
  if [ -z "$report" ] && { [ -z "$pr" ] || [ "$state" = OPEN ]; }; then
    ask=$(item_ask "$1" "$it") || {
      reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" "reaped $2: queue item $1 left: agent-ask could not be read" \
        "chore(review): reap has not read agent-ask for ${DISPATCH_ORPHAN_HOURS}h, so it cannot settle the item"
      return 0
    }
    if [ -n "$ask" ]; then
      # Parked on it with work its row cannot carry: the answer moves it (agent-ask requeue_waiting).
      [ "$st" != waiting ] || row_carries "$it" || return 0
      if ! info=$(ask_home "$1" "$it" "$ask" "$st" "session $2 ended on ask ${ask%%=*}"); then
        reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" "reaped $2: queue item $1 left: neither its row nor waiting/ took its wait on ask ${ask%%=*}" \
          "chore(review): queue item $1 has waited on ask ${ask%%=*} for ${DISPATCH_ORPHAN_HOURS}h with no row or waiting/ taking it; return it or close it"
        return 0
      fi
      logline "reaped $2: session gone, queue item $1 $info"
      echo "queue item $1 $info ($2 ended)"
      return 0
    fi
    # Its host is lost (host_lost, or booted_since: the third argument, and the fourth says how): the run went with the machine, so a running or
    # waiting item with its work unfinished goes back to queued/, and the next pass starts it on a node
    # that answers. `salvage:` takes the branch the run's Stop hook last pushed (`branch:`), unless a PR
    # holds the work (pr_line), and `lost:` names the host and the run's Claude sessions: the new brief
    # says where the run was (lost_line), and a session it names that wakes with its host is told to stop
    # (10-git-workflow.sh). A review item is parked, not running: own_parked_pr owns its PR.
    if [ -n "${3:-}" ] && { [ "$st" = running ] || [ "$st" = waiting ]; }; then
      local br sids
      agent-queue move "$1" queued --cause lost --if "$st" >/dev/null || return 0
      br=$(jq -r 'select((.pr // "") == "") | .branch // empty' <<<"$it")
      sids=$(jq -r '.sessions // ""' <<<"$it")
      agent-queue set "$1" "lost=$3${sids:+ $sids}" ${br:+"salvage=$br"} >/dev/null ||
        logline "reaped $2: queue item $1 requeued, but lost: and salvage: did not record: its next brief starts from the trunk"
      note_add "$1" "$it" "session $2 lost with its host $3, ${4:-unanswered for ${DISPATCH_HOST_DEAD}s}; requeued from ${br:-${pr:-the trunk}}"
      dispatch_event reaped "$(jq -r '.project // empty' <<<"$it")" "host $3 lost${4:+ to a reboot}" --item "$1" --why "item was $st"
      logline "reaped $2: host $3 lost${4:+ to a reboot}, queue item $1 requeued from ${br:-${pr:-the trunk}}"
      echo "requeued queue item $1 (its host $3 is lost${4:+ to a reboot})"
      return 0
    fi
  fi
  # A PR read again ends any wait reap_stuck held, so a later stall logs anew; a merged one ends every
  # wait but the hold for a watch (watch_wait: reap_stuck wrote it under a fix(red) title), which the close below ends.
  # A closed one ends it in settle_closed, which holds its own wait while the close comment cannot be read:
  # cleared here each pass, that wait never reached DISPATCH_ORPHAN_HOURS and never filed its row (ar-7876 review).
  case "$state" in
  OPEN) reap_unstuck "$1" ;;
  MERGED) [ -z "$oid" ] || watch_wait "$1" || reap_unstuck "$1" ;;
  esac
  # Already parked on its open PR, this pass reaps nothing: no event for every pass of the wait,
  # unless its checks finished with nobody on it (own_parked_pr).
  [ "$state:$st" != OPEN:review ] || { own_parked_pr "$1" "$2" "$it" "$head" "$ci" "$mergeable" "$reruns" "$redjobs"; return 0; }
  case "$st:$pr$report" in waiting: | review:)
    [ "$st" != waiting ] || [ -n "$ask" ] || { settle_waiting_noask "$1" "$2"; return 0; }
    [ -z "$(jq -r '.note // ""' <<<"$it")" ] || return 0
    note_add "$1" "$it" "session $2 ended; $st without a PR"
    logline "reaped $2: queue item $1 stays $st without a PR"
    return 0 ;;
  esac
  # A PR its forge cannot read (a repo gh does not know: kblack0610/asset-library-hd#4 logged on every
  # pass, 2026-11-16 to 11-18) is no change: logged once, the human asked once it has stood a while.
  case "$pr:$state" in :* | *:MERGED | *:OPEN | *:CLOSED) ;; *)
    reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" "reaped $2: queue item $1 left: could not read PR $pr" \
      "chore(review): reap has not read PR $pr for ${DISPATCH_ORPHAN_HOURS}h; correct the item's pr: or close the item"
    return 0 ;;
  esac
  # An item reap_stuck holds (a merged PR with no merge commit, or a red item whose watch still trips) logs once, not every pass.
  [ -e "$DIR/stuck/$1" ] || dispatch_event reaped "$(jq -r '.project // empty' <<<"$it")" "session $2 gone" --item "$1" --why "item was $st"
  if [ -n "$pr" ]; then
    case "$state" in
    MERGED)
      [ -n "$oid" ] || {
        reap_stuck "$1" "$it" "$DISPATCH_ORPHAN_HOURS" "reaped $2: queue item $1 left: PR $pr merged with no merge commit its forge could read" \
          "chore(review): PR $pr merged with no merge commit its forge reads; record it (agent-queue set merged=<sha>) or close the item"
        return 0
      }
      [ "$(jq -r '.merged // ""' <<<"$it")" = "$oid" ] || agent-queue set "$1" "merged=$oid" >/dev/null || return 0
      reap_close_ok "$1" "$it" "$2" "$st" "PR $pr merged" || return 0
      logline "reaped $2: session gone, queue item $1 done, PR $pr merged"
      close_row "$1" ;;
    OPEN)
      set_end
      # Stopped at the usage limit with its PR open: the next start continues on that PR (pr_line).
      [ "$why" != limit ] || { requeue_blocked "$1" "$2" "the plan's usage limit, with PR $pr open"; return 0; }
      agent-queue move "$1" "review" ${end[@]+"${end[@]}"} --if "$st" >/dev/null || return 0
      note_add "$1" "$it" "session $2 ended with PR $pr open${why:+ (end_reason: $why)}"
      logline "reaped $2: session gone, queue item $1 in review on its open PR $pr"
      echo "review queue item $1 (PR $pr open, $2 ended)" ;;
    CLOSED)
      set_end
      settle_closed "$1" "$2" "$it" "$pr" "$st" "$why" ;;
    esac
  elif [ -n "$report" ]; then
    reap_close_ok "$1" "$it" "$2" "$st" "report $report" || return 0
    logline "reaped $2: session gone, queue item $1 done with its report $report"
  else
    set_end
    # The plan turned the run away at its usage limit: nothing about the item failed, so it goes back
    # to queued/ and its next start waits on the source's room, which claude-acct holds reached from
    # the refusal until the window resets (ar-1120). agent-codex pushed any work it left to salvage/<slug>
    # when it exited, and the next start resumes its thread there (resume_thread). A run started before
    # its `after:` items finished (a hand start does not check holds) goes back to its board row gated
    # #after/ on them (agent-queue return), so it waits as a row, not a started run. One with no row
    # to go back to fails as below.
    [ "$why" != limit ] || { requeue_blocked "$1" "$2" "the plan's usage limit"; return 0; }
    if [ "$why" = provider ] && settle_provider "$1" "$2"; then return 0; fi
    for after in $(jq -r '.after // ""' <<<"$it"); do
      case "$(item_state "$after")" in queued | running | waiting | review)
        if agent-queue return "$1" --why "session $2 ended before $after, which it waits after, closed: its row waits on it" >/dev/null 2>&1; then
          logline "reaped $2: session gone, queue item $1 returned to its board row: it waits after $after"
          echo "returned queue item $1 ($2 ended; it waits after $after)"
          return 0
        fi
        break ;; esac
    done
    takeover_branch "$1" "$2" "$it" "$st" ${end[@]+"${end[@]}"} && return 0
    why=$(failed_end "$why"); agent-queue move "$1" "done" --status failed --end "$why" --if "$st" >/dev/null || return 0
    note_add "$1" "$it" "session $2$REAP_DIED_NOTE (end_reason: $why)"
    logline "reaped $2: session gone, queue item $1 failed: no PR, end_reason $why"
    echo "failed queue item $1 ($2 ended without closing it, end_reason $why)"
  fi
}

# failed_end [end reason] -- the end_reason of a run reap closes failed: item_end's, else `stopped`. The classifier
# read no end (no transcript on the reaping host, a worker that did not answer, no assistant message), but the
# run still ended, and a failed close with none is what fleet-bench counts as an uncaused close (ar-8501, ar-8380).
failed_end() { echo "${1:-stopped}"; }

# settle_closed <slug> <session> <item json> <pr> <state> [end reason] -- settle_item's item whose PR closed
# unmerged: failed. An adopt item's work is to land or close its PR, so a close that cites a decision
# (adopt_close_decision) is that work done: cancelled as done, and settle_row's cancel_drop drops its row with
# the comment. Failed, the row went back and dispatch started it again (ar-7876: ar-6458 re-ran on #3595,
# closed on ask ywriLY).
settle_closed() {
  local end=() decision
  [ -z "${6:-}" ] || end=(--end "$6")
  local rc=0
  decision=$(adopt_close_decision "$3" "$4") || rc=$?
  if [ "$rc" = 2 ]; then
    reap_stuck "$1" "$3" "$DISPATCH_ORPHAN_HOURS" "reaped $2: queue item $1 left: could not read the close comment of PR $4" \
      "chore(review): reap has not read the close comment of PR $4 for ${DISPATCH_ORPHAN_HOURS}h; close adopt item $1 by hand"
    return 0
  fi
  reap_unstuck "$1"
  if [ "$rc" = 0 ]; then
    agent-queue move "$1" "done" --status cancelled --as done --why "PR $4 closed unmerged by decision: $decision" \
      ${end[@]+"${end[@]}"} --if "$5" >/dev/null || return 0
    note_add "$1" "$3" "PR $4 closed unmerged by decision; session $2 ended${6:+ (end_reason: $6)}"
    logline "reaped $2: session gone, queue item $1 cancelled as done: PR $4 closed unmerged by decision"
    echo "cancelled queue item $1 as done (PR $4 closed unmerged by decision)"
    return 0
  fi
  local why; why=$(failed_end "${6:-}")
  agent-queue move "$1" "done" --status failed --end "$why" --if "$5" >/dev/null || return 0
  note_add "$1" "$3" "PR $4 closed unmerged; session $2 ended (end_reason: $why)"
  logline "reaped $2: session gone, queue item $1 failed: PR $4 closed unmerged"
  echo "failed queue item $1 (PR $4 closed unmerged)"
}

# adopt_close_decision <item json> <ref> -> the comment made with an adopt item's PR close, on one line and
# cut to 300 characters, when it cites a decision: an ask by id that `agent-ask show` reads answered with a
# DISPATCH_CLOSE_ANSWERS option that names the PR's number or the item, or what DISPATCH_CLOSE_DECISION matches (superseded by #<n>, on its base at
# <sha>). The comment with the close is the newest one made at most DISPATCH_CLOSE_COMMENT_S before closedAt
# (gh pr close -c posts it a second before), so an older note or any reply after the close is no reason. rc 1 for
# any other item, a close with no such comment or one that cites none; rc 2 when the PR cannot be read, so reap
# waits for the next pass instead of failing it. GitHub only, as adopt-prs is: so_forgejo_pr carries no
# closedAt or comments, so a Forgejo PR's close reads as citing none (rc 1) and fails as before. The comment
# goes on the row's id comment, so "<!--", "-->" and non-ASCII are blanked.
adopt_close_decision() {
  local raw text id ask ans slug about
  # from: is adopt-prs' own stamp, kept when a session rewrites tags: whole (agent-queue set tags=...).
  jq -e '.from == "auto:adopt" or ((.tags // "") | test("(^|[ ,])adopt([ ,]|$)"))' <<<"$1" >/dev/null 2>&1 || return 1
  # An ask about other work is none about this PR: one that decides it names its number or the item.
  slug=$(jq -r '.slug // ""' <<<"$1")
  about="#${2##*#}([^0-9]|\$)${slug:+|(^|[^A-Za-z0-9_.-])$slug([^A-Za-z0-9_-]|\$)}"
  raw=$(so_pr_view "$2" "$(so_pr_dir "$2" "$(jq -r '.project // ""' <<<"$1")")" closedAt,comments \
    '{closedAt, comments: [.comments[]? | {body, createdAt}]} | tojson' 2>/dev/null) || return 2
  # bounded: a numeric setting
  text=$(jq -r --argjson w "$DISPATCH_CLOSE_COMMENT_S" '(.closedAt // empty | fromdateiso8601) as $c
    | [.comments[] | select(.createdAt) | {b: (.body // ""), d: ($c - (.createdAt | fromdateiso8601))} | select(.d >= 0 and .d <= $w)]
    | min_by(.d) // {} | .b // "" | gsub("<!--|-->"; " ") | gsub("[^ -~]"; " ") | gsub("\\s+"; " ")' <<<"$raw" 2>/dev/null) || return 2
  [ -n "${text// /}" ] || return 1
  grep -qiE "$DISPATCH_CLOSE_DECISION" <<<"$text" && { printf '%s\n' "${text:0:300}"; return 0; }
  for id in $(grep -oiE '(^|[^[:alnum:]])ask [A-Za-z0-9_-]+' <<<"$text" | sed -E 's/.*[Aa][Ss][Kk] //'); do
    # An ask id starts with a letter or digit, so a word like "-x" never reaches agent-ask as a flag.
    [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || continue
    ask=$(ask_show "$id") && grep -qx 'status: answered' <<<"$ask" || continue
    grep -qE -- "$about" <<<"$ask" || continue
    ans=$(sed -n '/^answer: */{s///p;q;}' <<<"$ask"); ans=${ans%%[ :]*}; ans=${ans%[.,;!]}
    grep -qixE "$DISPATCH_CLOSE_ANSWERS" <<<"$ans" && { printf '%s\n' "${text:0:300}"; return 0; }
  done
  return 1
}

# branch_pr <item json> -> `<owner>/<repo>#<N>` of the newest open or merged PR whose head is exactly the item's
# recorded branch and sha (`branch: <name>@<sha>`, push_item), read from the project's checkout through
# so_branch_prs (gh on GitHub, the API on a Forgejo-canonical checkout). A PR at an older
# head (the run pushed more after it) or one closed unmerged is no proof for that work: takeover_branch owns it.
# Fails when there is none, the item has no branch, or the forge cannot be read. Only the project's primary
# checkout is read, as takeover_branch does.
branch_pr() {
  local br project dir
  IFS=$'\x1f' read -r br project < <(jq -r '[.branch // "", .project // ""] | join("\u001f")' <<<"$1")
  [[ "$br" == ?*@?* ]] || return 1
  dir=$(project_repo_path "$project")
  [ -n "$dir" ] || return 1
  so_branch_prs "$dir" "${br%@*}" "${br##*@}" |
    jq -er --arg sha "${br##*@}" '[.[] | select(.state != "CLOSED" and .headRefOid == $sha)] | max_by(.number) // empty | "\(.repo)#\(.number)"' 2>/dev/null
}

# item_with_branch_pr <slug> <session> [--no-branch] -> the item's JSON as agent-queue shows it, for settle_item and
# settle_sessionless. An item with no pr: and no report gets its PR recorded as pr: first: the one its pushed
# branch opened at that head (branch_pr, the strongest proof: a later run's PR beats an older one agent-land
# recorded), else the one in its open_pr: (agent-land sets it before the checks, pr: only on merge; ar-4551).
# It then settles by the MERGED/OPEN/CLOSED arms, not as "no PR" and not by a takeover that starts a second
# copy of work already in review. --no-branch skips the forge read (settle_sessionless runs every pass on an
# item that may stay sessionless for days). 2026-12-01 let-do-a-pass-dapper-forest-p2 failed "no PR" with
# #4377 open and green in its open_pr:, and its chain stopped.
item_with_branch_pr() {
  local it pr='' from
  it=$(agent-queue show "$1" --json 2>/dev/null)
  [ -z "$(jq -r '(.pr // "") + (.report // "")' <<<"$it" 2>/dev/null)" ] || { printf '%s\n' "$it"; return 0; }
  [ "${3:-}" = --no-branch ] || { pr=$(branch_pr "$it") from="branch's"; } || pr=''
  [ -n "$pr" ] || { pr=$(jq -r '.open_pr // ""' <<<"$it") from="open_pr:"; }
  if [ -n "$pr" ]; then
    if AQ_PR_PROVEN=1 agent-queue set "$1" "pr=$pr" >/dev/null; then
      logline "reaped $2: queue item $1 had no PR recorded; its $from PR $pr recorded"
      it=$(agent-queue show "$1" --json 2>/dev/null)
    else
      logline "reaped $2: queue item $1 had no PR recorded; recording its $from PR $pr failed"
    fi
  fi
  printf '%s\n' "$it"
}

# takeover_branch <slug> <session> <item json> <state> [--end <why>] -- an item with no PR and no report
# whose session ended without closing it, after its Stop hook pushed work (`branch: <name>@<sha>`, push_item)
# its trunk lacks: that work is taken over, not failed with it (ar-3741: the shepherd closes a stalled
# window once its work is pushed). The item goes back to queued/ with `salvage:` on that head, so its next
# start begins there (salvage_line, resume_thread), DISPATCH_FIX_TRIES times, counted on `takeover_tries:`
# across heads, since a run that pushes and stops again is not converging. Returns 1, and the item fails
# as before, for a branch with nothing to land (its head on the trunk), one the checkout cannot fetch, or
# spent tries.
takeover_branch() {
  local slug=$1 sess=$2 it=$3 st=$4 br tries project dir ref name sha r sv MERGE_PROOF_REMOTE=''
  shift 4
  IFS=$'\x1f' read -r br tries project sv < <(jq -r '[.branch // "", .takeover_tries // "", .project // "", .salvage // ""] | join("\u001f")' <<<"$it")
  [[ "$br" == ?*@?* ]] || return 1
  name=${br%@*} sha=${br##*@}
  [[ "$tries" =~ ^[0-9]+$ ]] || tries=0
  [ "$tries" -lt "$DISPATCH_FIX_TRIES" ] || return 1
  dir=$(project_repo_path "$project")
  [ -n "$dir" ] || return 1
  # The trunk on the forge's remote, as close_row proves a merge; the branch on origin, where push_item pushes it.
  r=$(so_forge_remote "$dir") && MERGE_PROOF_REMOTE=${r%% *}
  ref=$(merge_proof_ref "$dir") || return 1
  # Offline judges against the last fetch; a head this checkout never sees is no work to hand over.
  git -C "$dir" fetch -q "${ref%%/*}" "+refs/heads/${ref#*/}:refs/remotes/$ref" 2>/dev/null
  git -C "$dir" cat-file -e "$sha^{commit}" 2>/dev/null || git -C "$dir" fetch -q origin "refs/heads/$name" 2>/dev/null
  git -C "$dir" cat-file -e "$sha^{commit}" 2>/dev/null || return 1
  ! git -C "$dir" merge-base --is-ancestor "$sha" "$ref" 2>/dev/null || return 1
  agent-queue set "$slug" "salvage=$br" "takeover_tries=$((tries + 1))" >/dev/null || return 1
  # Moved on by someone else meanwhile (its session closed it, a human requeued it): theirs, not a
  # failure, and the stamps go back as they were, so its next start is not told to resume this branch.
  agent-queue move "$slug" queued "$@" --cause takeover --if "$st" >/dev/null || {
    agent-queue set "$slug" "salvage=$sv" "takeover_tries=$([ "$tries" = 0 ] || echo "$tries")" >/dev/null
    return 0
  }
  note_add "$slug" "$it" "session $sess ended with its work on branch $name at ${sha:0:12}, not on $ref; requeued from it (takeover $((tries + 1)) of $DISPATCH_FIX_TRIES)"
  dispatch_event requeued "$project" "branch $name left with nobody on it: takeover $((tries + 1))" --item "$slug" --sha "$sha"
  logline "reaped $sess: queue item $slug requeued from branch $name at ${sha:0:12} (takeover $((tries + 1)) of $DISPATCH_FIX_TRIES)"
  echo "takeover queue item $slug (branch $name at ${sha:0:12}, try $((tries + 1)) of $DISPATCH_FIX_TRIES)"
}

# settle_sessionless <slug> <started> -- a started item recording no session, tmux or Claude: nothing
# witnesses it ending and nothing can nudge it, so PRs #909 and #910 sat open with nobody on them. Its
# PR or report still decides what it can (settle_item): merged or closed settles it, open parks it in
# review/, a report is done. Its PR is found as item_with_branch_pr finds one. Anything else stays put, never failed,
# since no-witness is not gone, and is flagged once on the item and in the log, ahead of any note it had. fleet-bench's ownerless_running
# counts it, so its chain-ownerless_running watch pages it.
settle_sessionless() {
  local it pr note flag
  past_reap_grace "$2" || return 0
  it=$(item_with_branch_pr "$1" unrecorded --no-branch)
  [ -n "$it" ] || return 0
  pr=$(jq -r '.pr // ""' <<<"$it")
  if [ -n "$pr$(jq -r '.report // ""' <<<"$it")" ]; then
    settle_item "$1" unrecorded
    settle_row "$1"
    [ "$(item_state "$1")" != "done" ] || return 0
  fi
  flag="no session recorded${pr:+ (PR $pr)}: nothing watches this item; agent-queue claim it from a session, or close it"
  note=$(jq -r '.note // ""' <<<"$it")
  case "$note" in *"$flag"*) return 0 ;; esac
  agent-queue set "$1" "note=$flag${note:+; was: $note}" >/dev/null || return 0
  logline "queue item $1: $flag"
  echo "flagged queue item $1 ($flag)"
}

# settle_landed -- an active plan item whose every phase line (its `phases:`, read by plan_phase_list) is ticked
# with the PR that landed it, `- [x] ... (#N)` as agent-land ticks or `(<owner>/<repo>#N)`, each one merged, closes
# ok with no ask: pr: and merged: from those lines, `end_reason: landed_by_other` (an unrated end: a run it had did
# not do the work), and its board row, started or not, closes on merge proof. A bare #N is the project's origin repo.
# A closing parenthesis that lists more, split on `,` or `;`, counts when its first element is a bare ref: every bare
# ref element must be merged, an element that starts with words is a note, never checked, and a ref with words after
# it is a caveat that settles nothing: `(#N, #M; not deployed)` reads #N and #M, `private #M` names no repo it can
# read, and `(#N reverted)`, `(#N, #M reverted)` or `(#N / #M)` closes nothing.
# Why: 591 of about 6000 ticked lines read that way, and a done phase item sat queued 8.5h, the oldest
# item when queue-age tripped on 2026-12-01 (ar-4554).
# A line ticked with a PR not merged, or one its forge cannot read, closes nothing and is logged once a verdict
# ($DIR/landed-wait/<slug>); so is an item recording a PR of its own, which settle_item and agent-land settle.
# Why: "done by other work" was no way to close, so a session cancelled the item and the cancel guard asked the
# human "drop the duplicate?", 7 of 11 asks on 2026-12-01 (ar-7266).
settle_landed() {
  local items line slug st plan phases project own refs ref repo info state oid oids why soft f cur
  local -a prs
  local -A lists=() waits=()
  items=$(agent-queue list --json --state active 2>/dev/null | jq -c 'select((.plan // "") != "" and (.phases // "" | tostring) != "" and (.mode // "") != "job")
    | [.slug, .state, .plan, (.phases | tostring), (.project // ""), ([.pr, .open_pr] | map(select((. // "") != "")) | unique | join(" "))]') || return 0
  # On fd 9: agent-queue and close_row below may read stdin.
  while IFS= read -r -u 9 line; do
    [ -n "$line" ] || continue
    IFS=$'\x1f' read -r slug st plan phases project own < <(jq -r 'join("\u001f")' <<<"$line")
    [ -n "${lists[$plan]+x}" ] || lists[$plan]=$(plan_phase_list "$plan")
    refs=$(jq -r --arg ph "$phases" '. as $l | [$ph | split(" ")[] | select(. != "") as $n | [$l[] | select((.n | tostring) == $n)]
      | if length == 1 and .[0].state == "done" then
          ((.[0].name | capture("\\((?<p>[^()]*)\\)\\s*$") | .p | [splits("\\s*[,;]\\s*") | sub("^\\s+"; "")]
            | map((capture("^(?<r>([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+)(?<w>.*)$") | if .w | test("^\\s*$") then .r else "?" end) // null)
            | if .[0] == null then null else map(strings) end) // ["?"])
        else ["?"] end]
      | flatten | select(length > 0 and all(. != "?")) | unique | join(" ")' <<<"${lists[$plan]:-[]}" 2>/dev/null)
    [ -n "$refs" ] || continue
    prs=() oids='' soft='' why=${own:+it records a PR of its own, $own, which settles it}
    for ref in $refs; do
      [ -z "$why" ] || break   # its own PR settles it, so its ticks cost no forge read
      if [[ "$ref" == '#'* ]]; then
        repo=$(origin_repo "$(project_repo_path "$project")") || { why="no origin repo for project $project to read $ref in"; break; }
        ref=$repo$ref
      fi
      [[ " ${prs[*],,} " != *" ${ref,,} "* ]] || continue   # `#12` and `<owner>/<repo>#12` on two lines are one PR
      prs+=("$ref")
      info=$(so_pr_view "$ref" "$(so_pr_dir "$ref" "$project")" "$PR_STATE_JSON" "$PR_STATE_JQ" 2>/dev/null) || info=''
      read -r state oid _ <<<"$info"
      [ -n "$state" ] || soft=1
      if [ "$state" != MERGED ] || [ "${oid:--}" = - ]; then why="PR $ref ${state:-could not be read}${state:+, not merged}"; break; fi
      oids+="${oids:+ }$oid"
    done
    if [ -n "$why" ]; then
      waits[$slug]=1 f="$DIR/landed-wait/$slug" why="queue item $slug: its phases are ticked as landed by other work, but $why, so it stays $st"
      # A read that failed logs only as the first verdict, so a flaky forge does not flip the stamp every pass.
      if [ "$(cat "$f" 2>/dev/null)" != "$why" ] && { [ -z "$soft" ] || [ ! -e "$f" ]; }; then
        mkdir -p "${f%/*}" && printf '%s\n' "$why" > "$f"; logline "$why"
      fi
      continue
    fi
    AQ_PR_PROVEN=1 agent-queue set "$slug" "pr=${prs[*]}" "merged=$oids" >/dev/null || { logline "queue item $slug: landed by ${prs[*]}, but recording them failed"; continue; }
    if ! agent-queue move "$slug" done --status ok --end landed_by_other --if "$st" >/dev/null 2>&1; then
      # Moved on meanwhile: an active item still holding this pass's stamps gets them back; a closed one, or a PR another
      # writer recorded since, is its writer's.
      cur=$(agent-queue show "$slug" --json 2>/dev/null | jq -r '[.state, (.pr // "")] | join("\u001f")')
      [ "${cur%%$'\x1f'*}" = 'done' ] || [ "${cur#*$'\x1f'}" != "${prs[*]}" ] || agent-queue set "$slug" pr= merged= >/dev/null
      continue
    fi
    rm -f "$DIR/landed-wait/$slug"
    logline "queue item $slug done: its phases were landed by ${prs[*]} (end_reason landed_by_other)"
    echo "closed queue item $slug (landed by ${prs[*]})"
    close_row "$slug" open
  done 9<<<"$items"
  for f in "$DIR"/landed-wait/*; do [ -e "$f" ] && [ -z "${waits[${f##*/}]+x}" ] && rm -f "$f"; done
  return 0
}

# reap -- settle the queue items whose session is gone (settle_item, then settle_row for an
# item with a row), go by its PR for one that records no session (settle_sessionless), and keep each
# live one's state true to its session: waiting/ while it waits on the human
# (Claude's own `waiting` status, which an open plan or dialog is, or a pending agent-ask it filed and
# stopped on), running/ again once it does not, except an item it parked in review/ on its PR, which
# stays there. It is the one writer of that move for a live session.
# A session neither read can see is left where it is.
# replay_mark <server> <session> [host] -> the slug a headless run's replay tagged its session with
# (@headless, gateway_launch), empty while the run is still going or the session is gone.
replay_mark() { on_host "${3:-}" tmux -L "$1" show-options -qv -t "=$2:" @headless 2>/dev/null; }

# reap_replays -- close each headless run's replay once its item has left the run: cmd_start records
# the session as DIR/replay/<slug>@<session> (server, session, host), one per run of the slug, since a
# move to queued/ drops the item's own session:. An item running, waiting or in review on that session
# keeps it (reap_once reads a review one on a PR as ended, so own_parked_pr gives the PR an owner); any other
# state or another session closes it, and only once its @headless names the item, so the run itself is
# never cut short. A session already gone drops the record.
reap_replays() {
  local f slug server sess host it
  for f in "$DIR"/replay/*; do
    [ -e "$f" ] || continue
    slug=${f##*/} slug=${slug%@*}
    IFS=$'\t' read -r server sess host < "$f" && [ -n "$sess" ] || { rm -f "$f"; continue; }
    # An item is never deleted (done/ keeps it), so no answer is a queue that could not be read: keep it.
    it=$(agent-queue show "$slug" --json 2>/dev/null) && [ -n "$it" ] || continue
    jq -e --arg s "$server:$sess" '.state != "done" and .state != "queued" and .session == $s' <<<"$it" >/dev/null 2>&1 && continue
    if [ "$(replay_mark "$server" "$sess" "$host")" = "$slug" ]; then
      on_host "$host" tmux-close -L "$server" session "$sess" >/dev/null 2>&1 || continue
      logline "closed $sess: the headless run of queue item $slug left its run ($(jq -r .state <<<"$it"))"
      rm -f "$f"
    elif ! session_live "$sess" "$server" "$host"; then rm -f "$f"
    fi
  done
}

# cmd_reap -- reap_once under $DIR/.reap, so one reap runs at a time: a pass reaps under its own lock,
# but the shepherd runs `fleet-dispatch reap` beside it, and two reapers each posed a cancelled ask
# again before either recorded it (2026-11-23 10:37: rrAFt6, zMcaQs and XqrCXG, two new asks each,
# ar-4798). A reap that finds one running waits for it, up to REAP_WAIT_S, and then reaps, so it reads
# what that one settled and what changed since it began; past the wait it stands down and says so.
cmd_reap() {
  local fd rc=0
  mkdir -p "$DIR" && exec {fd}>"$DIR/.reap" || { say "reap: cannot open $DIR/.reap, so no reap ran"; pass_mark "reap wait"; return 1; }
  flock -w "$REAP_WAIT_S" "$fd" || {
    # Closed first: the holder scan's own processes would inherit it and name themselves.
    local held; exec {fd}>&-; held=$(file_holders "$DIR/.reap")
    say "reap: another reap held $DIR/.reap past REAP_WAIT_S (${REAP_WAIT_S}s), so this one stood down (held by: ${held:-no process found})"; pass_mark "reap wait"; return 0
  }
  pass_mark "reap wait"
  reap_once || rc=$?
  exec {fd}>&-
  return "$rc"
}

# file_holders <path> -> "<pid> <comm> (parent <ppid> <comm>)" of each process with <path> open, "; "-joined; the
# caller closes its own fd on it first. Names, never command lines, which may carry a token into the log. A flock
# is held by its open file, so a child that inherited the fd holds it after its reap ended: .reap was held past
# REAP_WAIT_S 10 times by 2026-12-08 with no holder named (ar-8430).
file_holders() {
  local pid comm ppid out=''
  while read -r pid; do
    # The scan's own subshell and pipeline inherit any fd the caller's parents left open on <path>: skip them.
    [ "$pid" != "$BASHPID" ] || continue
    { read -r comm < "/proc/$pid/comm"; } 2>/dev/null || continue   # gone since the scan
    ppid=$(awk '/^PPid:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)
    out+="${out:+; }$pid $comm (parent ${ppid:-?} $(cat "/proc/$ppid/comm" 2>/dev/null))"
  done < <(find -L /proc/[0-9]*/fd -mindepth 1 -maxdepth 1 -samefile "$1" 2>/dev/null | cut -d/ -f3 | sort -un)
  printf '%s' "$out"
}

# reap_settle_after -- the guard for queued items a failed close left waiting on it for good (ar-6144): agent-queue
# move settles them as it closes the item, so this finds only a close from before that, or a settle that did not
# finish. Idempotent: an item already returned or asked about is left as it is. First each queued plan item
# follows its plan lines as they read now (agent-queue phases-resolve --all), so an edited wait marker moves
# its after: by the next pass with no session reading it (ar-7789).
reap_settle_after() {
  local settled
  settled=$(agent-queue phases-resolve --all </dev/null 2>&1) || logline "reap: agent-queue phases-resolve --all failed: ${settled##*$'\n'}"
  [ -z "$settled" ] || logline "reap: phases-resolve: ${settled//$'\n'/; }"
  settled=$(agent-queue settle-after --all </dev/null 2>&1) || logline "reap: agent-queue settle-after --all failed: ${settled##*$'\n'}"
  [ -z "$settled" ] || logline "reap: settle-after: ${settled//$'\n'/; }"
}

# reap_done_rows -- the row of a board item cancelled or failed with no session of its own (cancelled
# while queued, say), today's and yesterday's (settle_row). Each board is read once and settle_row runs only for
# an item whose row is started, the one row it acts on: one settle_row per done item, each a queue read and a
# whole-board read, took reap rows from 5 s to 101 s as 146 done items piled up on 2026-12-08 (ar-8430).
# settle_row reads the row again, so a row this read saw started and another item un-started is left alone. A
# board that reads empty is logged: its items wait for the next reap, where one settle_row each failed alone.
reap_done_rows() {
  local d slug row key prof project lane rest board
  local -A started=()
  while IFS=$'\t' read -r slug row; do
    [ -n "$row" ] || continue
    key=${row##*$'\x1f'}
    if [ -z "${started[${row%$'\x1f'*}]+x}" ]; then
      IFS=$'\x1f' read -r prof project lane rest <<<"$row"
      board=$(rows "$prof" "$project" "$lane" all </dev/null)
      [ -n "$board" ] || logline "reap rows: the $project $lane board read empty, so its done items wait for the next reap"
      started[${row%$'\x1f'*}]=$(awk -F'\t' 'substr($0, length($1) + 2) ~ /^- \[\/\]/ { print $1 }' <<<"$board")
    fi
    ! grep -qxF -- "$key" <<<"${started[${row%$'\x1f'*}]}" || settle_row "$slug" </dev/null
  done < <(for d in "$(date +%F)" "$(date -d yesterday +%F 2>/dev/null)"; do
      [ -n "$d" ] || continue
      agent-queue list --json --state "done" --date "$d" 2>/dev/null
    done | jq -r "select((.row // \"\") != \"\" and .status != \"ok\") | [.slug, ($BOARD_ROW_JQ)] | join(\"\t\")" 2>/dev/null)
}

reap_once() {
  local s slug server sess _by project area state _weight agent started sids host want waits='' seen='' gone live lost active=()
  unset REAP_PANEL REAP_LOST FRESH_QUEUE REAP_WATCH_BUSY; REAP_HOST=()
  fleet_hosts >/dev/null   # once, so each session_live subshell inherits the roster
  reap_done_rows; pass_mark "reap rows"
  reap_jobs; pass_mark "reap jobs"
  reap_settle_after; pass_mark "reap settle-after"
  reap_ask_held; pass_mark "reap ask-held"
  settle_landed; pass_mark "reap landed"
  while IFS=$'\x1f' read -r slug server sess _by project area state _weight agent started sids host; do
    [ -n "$slug" ] || continue
    active+=("$slug")
    if [ -z "$sess$sids" ]; then settle_sessionless "$slug" "$started"; continue; fi
    # A tmux session gone is its own witness; a Claude missing from agent-panel needs a second reap
    # (reap_confirm), and until then the item is left as it is: its Claude is not read as live either.
    # A fleet worker that does not answer says nothing on one reap, so its item stays as it is; one
    # that has not answered for DISPATCH_HOST_DEAD (host_lost) is lost, its session with it, and its
    # item is re-queued to a node that answers (settle_item), as is one a reboot ended (booted_since). A live session on a worker is beyond this agent-panel's
    # sight: its tmux session is the witness (its pane ends with its claude), else that worker's Claude (host_item_gone).
    # A conversation a lost pane record still holds (by the item's Claude first: restoring) is owed a
    # reopen by restore, so its absence is no witness, and clears any miss, until restore consumes the
    # record (ar-2140). One whose tmux session is back is read as usual.
    gone='' lost='' live=0; [ -z "$sess" ] || { host_session_live "$slug" "$sess" "$server" "$host"; live=$?; }
    if handoff_ended "$slug" "$state" "$server" "$sess" "$host" "$live"; then gone=1
    elif [ -z "$host" ] && { [ -z "$sess" ] || [ "$live" != 0 ]; } && restoring "$server" "$sess" "${sids##* }"; then reap_seen "$slug"; continue
    elif [ "$live" = 1 ]; then gone=1; ! host_down "$host" "$slug" "$started" || lost=$host
    # A headless run whose replay opened: the run and its tail ended, and the replay is a viewer, not an
    # owner. Running, the tail did not move the item, as a closed window used to say (gateway_launch). In
    # review on a PR, the run parked it there, and only a gone session gets own_parked_pr's fixer or lander:
    # read as live, a red PR sat with nobody on it (2026-11-29: ar-4101 and ar-4026 on agy 4 days,
    # control-menu-reload-sync on nim since 11-25, #3557). One in review with no PR (a report waiting
    # for its batch review) keeps its replay, as a waiting one does for its ask: settle_item would close it.
    elif [ -n "$sess" ] && [ -e "$DIR/replay/$slug@$sess" ] && [ "$(replay_mark "$server" "$sess" "$host")" = "$slug" ] &&
      { [ "$state" = running ] || { [ "$state" = review ] && [ -n "$(agent-queue show "$slug" --json 2>/dev/null | jq -r '.pr // empty' 2>/dev/null)" ]; }; }; then gone=1
    elif [ -n "$host" ]; then host_item_gone "$slug" "$host" "$sess" "$sids" "$started" "$agent" || continue; gone=1; ! host_down "$host" "$slug" "$started" || lost=$host
    elif claude_gone "$server" "$sess" "$agent" "$started" "$sids"; then reap_confirm "$slug" || continue; gone=1
    elif process_gone "$slug" "$agent" "$started"; then reap_confirm "$slug" "$(run_label "$agent") run is not live" || continue; gone=1
    else reap_seen "$slug"
    fi
    if [ -n "$gone" ]; then
      # A peer host's item is closed by its session in that host's clone: read origin before reading it
      # as unclosed, or this failed close conflicts with the peer's ok (ar-4091).
      [ -z "$host" ] || stores_fresh queue || { logline "reaped $sess: queue item $slug left for the next pass: this store could not be brought up to origin"; continue; }
      reap_settle "$slug" "$server" "$sess" "$started" "${sess:-${sids##* }}" "$lost"
      # Closed, its mark goes at once: an item put back (agent-queue reopen) starts with no miss on record.
      [ "$(item_state "$slug")" != "done" ] || reap_seen "$slug"
      continue
    fi
    [ -n "$sess" ] || continue
    want=running
    # A headless harness's run never waits on the human: it posts its ask and stops (no_human). Its
    # tmux name is a recycled lane, so a pending ask a past session filed there would read as this item's
    # and hold its replay open for hours (ar-4406: two agy replays, 6 and 9 hours).
    if ! headless "$agent"; then
      [ -n "$seen" ] || { waits=$(waiting_sessions) && seen=1 || seen=unreadable; }
      [ "$seen" = 1 ] || continue
      # By the item's own Claude when it records one (claude_gone's rule), else by its tmux session.
      if [ -n "$sids" ] && panel_lists "$agent"; then grep -qxF -f <(printf 'sid:%s\n' $sids) <<<"$waits" && want=waiting
      else grep -qxF -e "$server/$sess" -e "$sess" <<<"$waits" && want=waiting; fi
    fi
    # Parked on its PR and not asking the human: the session is idle at its PR, not working. One
    # that left review/ to ask the human goes back there once answered (its review: stamp says so).
    [ "$want:$state" != running:review ] || continue
    [ "$want:$state" != running:waiting ] || [ -z "$(agent-queue show "$slug" --json 2>/dev/null | jq -r '.review // empty')" ] || want=review
    [ "$state" = "$want" ] && continue
    agent-queue move "$slug" "$want" --if "$state" >/dev/null && logline "reaped $sess: queue item $slug $state -> $want"
  done < <(item_sessions)
  # A mark whose item is no longer active (closed by its session, cancelled) would count for a later
  # item under the slug. No active item at all may be a queue that could not be read: keep them then.
  [ ${#active[@]} -eq 0 ] || for s in "$DIR"/reap-miss/* "$DIR"/host-live/*; do
    [ -e "$s" ] || continue
    [[ " ${active[*]} " == *" ${s##*/} "* ]] || rm -f "$s"
  done
  # A stuck marker no pass has rewritten in a day is an item that settled (reap_stuck).
  [ ! -d "$DIR/stuck" ] || find "$DIR/stuck" -type f -mmin +1440 -delete 2>/dev/null
  # A preempt marker past the rest window no longer spares its session (preempted_lately).
  [ ! -d "$DIR/preempted" ] || find "$DIR/preempted" -type f -mmin +"${DISPATCH_PREEMPT_REST:-0}" -delete 2>/dev/null
  # A re-post's record outlives any pass that could still find a row on its cancelled ask.
  [ ! -d "$DIR/reposed" ] || find "$DIR/reposed" -type f -mtime +30 -delete 2>/dev/null
  pass_mark "reap sessions"
  reap_reconcile
}

# waiting_sessions -> "<server>/<tmux session>" for each Claude waiting on its human (agent-panel),
# and the bare tmux session of each pending ask whose Claude is not working; fails when either cannot
# be read, so a pass that cannot see never moves an item. A session with an open question carries on
# with what does not depend on the answer, so a pending ask follows the panel while it is busy or in
# a shell (agent-panel's own `~`): counting only busy would flip a session on a gate every pass. An
# item names a session, not a window, so a session several Claudes share (a world session) says
# nothing about any one item and is left out: one window waiting would otherwise flip every item on it.
# The same two reads by Claude session id come out as "sid:<id>", for an item that records its own:
# one id is one Claude, so no session is shared there.
waiting_sessions() {
  local panel asks shared working wsids
  panel=$(agent-panel list --json 2>/dev/null) || return 1
  panel=$(claude_rows <<<"$panel")
  asks=$(open_asks) || return 1
  shared=$(jq -r 'select(.status != "shell") | .target | sub(":[^:/]*$"; "")' <<<"$panel" 2>/dev/null | sort | uniq -d)
  working=$(jq -r 'select(.status == "busy" or .status == "shell") | .target | sub(":[^:/]*$"; "") | sub(".*/"; "")' <<<"$panel" 2>/dev/null)
  wsids=$(jq -r 'select(.status == "busy" or .status == "shell") | .session_id // empty' <<<"$panel" 2>/dev/null)
  {
    jq -r 'select(.status == "waiting") | .target | sub(":[^:/]*$"; "")' <<<"$panel" 2>/dev/null
    cut -f13 <<<"$asks" | grep . | grep -vxF -f <(printf '%s\n' "$working")
  } | grep -vxF -f <(printf '%s\n' "$shared"; sed 's,.*/,,' <<<"$shared")
  {
    jq -r 'select(.status == "waiting") | .session_id // empty' <<<"$panel" 2>/dev/null
    cut -f16 <<<"$asks" | grep . | grep -vxF -f <(printf '%s\n' "$wsids")
  } | sed 's/^/sid:/'
  return 0
}
