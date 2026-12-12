# shellcheck shell=bash
# fleet-dispatch lib/start.sh: The one start path (start) with its pre-checks, record and item brief, plus job items that run with no model session.
# Function definitions only; the entry point sources it (docs/architecture.md "Fleet code").

# validate_self_why <item json> <resume sid> <session> -> rc 1 and why, when a validate item (cmd_validate)
# would run as its author: no author item (`after:`) or itself, or a resume of a conversation, or into
# a tmux session, that worked the author item. A fresh start is a new conversation. agent-land checks
# the same on the verdict (validate_gate: no shared session).
validate_self_why() {
  local slug author a as
  [[ " $(jq -r '.tags // ""' <<<"$1") " == *" validate "* ]] || return 0
  slug=$(jq -r .slug <<<"$1"); author=$(jq -r '.after // ""' <<<"$1")
  [ -n "$author" ] && [ "$author" != "$slug" ] || { echo "is a validate item whose after: names no author item but itself, so it validates nothing"; return 1; }
  [ -n "$2$3" ] || return 0
  a=$(agent-queue show "$author" --json 2>/dev/null) || a=''
  [ -z "$2" ] || [[ " $(jq -r '.sessions // ""' <<<"${a:-null}") " != *" $2 "* ]] ||
    { echo "validates $author, which conversation $2 worked: a second agent validates it, never its author"; return 1; }
  as=$(jq -r '.session // ""' <<<"${a:-null}")   # <server>:<session>
  if [ -n "$3" ] && [ -n "$as" ] && { [ "$3" = "$as" ] || [ "$3" = "${as#*:}" ]; }; then
    echo "validates $author, whose session is $as: a second agent validates it, never its author"; return 1
  fi
}

worker_store_pull() { store_push; worker_pull "$@"; }

# store_push -- this store's full sync to origin, bounded by WORKER_PULL_SECS; rc 0 when it confirmed. A full sync,
# never `--now` (fleet-dispatch, WORKER_PULL_SECS). It holds store-sync's one lock, so a round pushes once for all its
# worker starts (start_round_run), never once a start.
store_push() { timeout "$WORKER_PULL_SECS" store-sync </dev/null >/dev/null 2>&1; }

# worker_pull <host> <item>... -- worker_store_pull past the push: <host>'s store pulls, then reads each <item> running.
worker_pull() {
  local st host=$1 item; shift
  fleet_host_run "$host" timeout "$WORKER_PULL_SECS" systemd-run --user --wait --quiet --collect store-sync >/dev/null 2>&1 ||
    { say "start: $host could not run its store sync, so its store may not hold $* as running; a close there before its next sync conflicts"; return 0; }
  for item; do
    st=$(fleet_host_run "$host" agent-queue show "$item" 2>/dev/null | sed -n '1s/^state: //p')
    [ "$st" = running ] || say "start: the store on $host reads $item as ${st:-unreadable}, not running (did this machine's store-sync reach origin?); a close there before its next sync conflicts"
  done
}

# worker_plan_ready <host> <item json> -- an item's `plan:` file is on <host> before its pane opens there, else rc 1 and
# why. The worker's session reads the plan from its own store clone, which holds only what a sync carried: a plan
# written on the lease holder rode the bulk sync, so items started on razer-laptop with no plan to read, and one
# session read it over ssh (other-bugs-literaly-worst-fuzzy-p1..p3, 2026-12-06, ar-8338). The start's push sync
# has put the plan on origin by now, so a plan missing there is pulled by the worker's store sync, the same call
# worker_store_pull makes, and one still missing after it refuses the start: the item stays queued and the next pass
# tries again. Only a plan under this machine's plans store (store_dir plans) that exists here is checked, by its $HOME-relative path
# (the worker's user and home differ): the store carries nothing else, so a plan elsewhere could never arrive. A worker ssh cannot reach (255) is no verdict: wt new says so next.
worker_plan_ready() {
  local host=$1 plan rel rc prc=0 how='after its store sync'
  plan=$(jq -r '.plan // empty' <<<"$2")
  [ -n "$plan" ] && [ -f "$plan" ] && [[ "$plan" == "$(store_dir plans)"/* && "$plan" == "$HOME"/* ]] || return 0
  rel=${plan#"$HOME"/}
  fleet_host_run "$host" bash -c 'test -f "$HOME/$1"' bash "$rel"; rc=$?
  [ "$rc" -ne 1 ] || {
    fleet_host_run "$host" timeout "$WORKER_PULL_SECS" systemd-run --user --wait --quiet --collect store-sync >/dev/null 2>&1 || prc=$?
    [ "$prc" -eq 0 ] || how="after its store sync failed (exit $prc)"
    fleet_host_run "$host" bash -c 'test -f "$HOME/$1"' bash "$rel"; rc=$?
  }
  [ "$rc" -ne 1 ] || { say "start: $host does not hold the plan $rel $how, so $(jq -r .slug <<<"$2") would start with no plan to read; it stays queued"; return 1; }
  return 0
}

# stack_base <item json> <project> <slug> [host] -- sets the caller's (cmd_start's) `base` to the head commit of the
# open PR the item is stacked on (its `after:` item is live with an open PR, agent-queue stack_pr, src/queue/hold.rs), the base its
# worktree is cut from, so the phase builds on its dependency's code while that PR waits for its checks; and its
# `cwd` to that PR's checkout when it is another repo, normally only a validate item's (agent-queue holds a phase on
# such a PR, ar-5124): the head is a commit of the PR's repo, and a validate item lands the PR from its worktree. Leaves both for an item that is not stacked. rc 1, and
# the item stays queued, when the head cannot be read, it is stacked on several PRs (one worktree has one
# base), or its PR's repo has no checkout here, neither mapped nor the item's own (ar-9123). agent-land merges it only after the dependency closed ok. Why: validate-ask-du3ev0 (agent-runtime), stacked on
# home-config#1666, was cut in its project's repo, where wt found no such commit, and failed every pass (2026-11-27, ar-2940).
stack_base() {
  local on sha ref dir pk ck prepo host=${4:-}
  on=$(jq -r '.stacked_on // empty' <<<"$1")
  [ -n "$on" ] || return 0
  [ -z "$host" ] || { say "start: $3 is stacked on an open PR, which only a worktree here builds on; start it without --host"; return 2; }
  # shellcheck disable=SC2086 # words: slug=owner/repo#N
  set -- $on "$2" "$3"
  [ $# -eq 3 ] || { say "start: ${!#} is stacked on ${on// /, }: one worktree builds on one open PR; it starts once all but one have merged"; return 1; }
  ref=${1#*=}
  dir=$(so_pr_dir "$ref" "$2")
  # No checkout of the PR's repo here: cutting in the item's own repo fails `wt new` every pass (ar-9123).
  prepo=""; [[ ! "$ref" =~ ^[^/]+/([^/#]+)#[0-9]+$ ]] || prepo=${BASH_REMATCH[1]}
  [ -n "$dir" ] || [ -z "$prepo" ] || so_dir_has_repo "$cwd" "$prepo" ||
    { say "start: $3 is stacked on $ref, and this host has no checkout of $prepo in the project map's paths; it stays queued until one is cloned and mapped"; return 1; }
  sha=$(so_pr_view "$ref" "$dir" headRefOid .headRefOid) && [ -n "$sha" ] ||
    { say "start: could not read the head of $ref, which $3 is stacked on; it stays queued"; return 1; }
  if [ -n "$dir" ] && pk=$(repo_key "$dir") && ck=$(repo_key "$cwd") && [ "$pk" != "$ck" ]; then
    say "start: $3 is stacked on ${1%%=*}'s open PR $ref, so its worktree is cut from ${sha:0:12} in $dir, that PR's repo"
    cwd=$dir
  else
    say "start: $3 is stacked on ${1%%=*}'s open PR $ref, so its worktree is cut from ${sha:0:12}"
  fi
  base=$sha
}

# repo_key <dir> -> one name for the repo <dir> is in: its git common dir, which its worktrees share; rc 1 when
# <dir> is no git checkout, so stack_base moves nothing it cannot tell apart.
repo_key() { [ -n "$1" ] && git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null; }

# start_host_checks <host> <harness> <hjson> <item json> <cwd> <slug> -> rc 2 with the reason said when the worker's kit cannot take this start: a harness its fleet_harnesses does not list, a codex thread that lives on this machine, a repo it has no clone of.
start_host_checks() {
  local host=$1 harness=$2 hjson=$3 it=$4 cwd=$5 item=$6
  [ "$harness" = claude ] || jq -e --arg h "$harness" '.harnesses | index($h)' <<<"$hjson" >/dev/null ||
    { say "start: $item would run on $harness, which $host does not list in fleet_harnesses"; return 2; }
  # A codex thread to take up lives in this machine's ~/.codex (item_rollout), so its resume runs here.
  [ -z "$(resume_thread "$it" "$harness")" ] ||
    { say "start: $item resumes its last $harness thread, which is on this machine; start it here, without --host"; return 2; }
  jq -e --arg d "$cwd" '.repos | index($d)' <<<"$hjson" >/dev/null ||
    { say "start: $host has no clone of $cwd (fleet_repos or fleet_repos_extra); $item stays queued"; return 2; }
  ! host_lacks_clone "$host" "$cwd" ||
    { say "start: $host lists $cwd but has no checkout there (its probe): run the fleet-worker play for it (home-config docs/runbooks/fleet-worker.md); $item stays queued"; return 2; }
}

# dispatch_tag <host> <server> <session> <window> <pane> <label> -- tag what an agent started with @dispatch.
# set-option takes a pane target, where a bare "=name" is "no such session"; the colon makes it session:window.
# A --window start is one window of a shared session (a world restore opens each conversation as one), so its
# label goes on that window: a window with no option of its own falls back to the session's, so a session
# label marked every window of a restored hub:dotfiles [dispatch] (2026-11-21). Any other start owns its session.
dispatch_tag() {
  local scope=() tgt="=$3:"
  [ -z "$4" ] || { scope=(-w); tgt=${5:-=$3:}; }
  on_host "$1" tmux -L "$2" set-option "${scope[@]}" -t "$tgt" @dispatch "$6" || say "could not tag $3${4:+:$4} with @dispatch"
}

# new_session <server> <session> <window> <cwd> <cmd> -> a new tmux session running cmd, its pane id on stdout. The
# tmux server this may create runs under no_inherit: its own scope, none of this process's lock descriptors.
new_session() {
  no_inherit tmux -L "$1" new-session -d -P -F '#{pane_id}' -s "$2" ${3:+-n "$3"} -c "$4" "$5"
}

# start_harness <item json> -> the harness a start with no --harness runs (a hand start, or a run pass that
# routed the item to claude): its `agent:` only when that is a pin (item_pinned), else claude. One a routed
# start recorded is no pin (ar-5957 failed 5 passes in a row relaunching the trainee its ladder had spent, ar-5747).
start_harness() { if item_pinned "$1"; then jq -r .agent <<<"$1"; else echo claude; fi; }

# start_routed <item json> <harness> -> the `routed:` a start records: none on claude, so an earlier
# route's record cannot make a later hand pin of that harness read as no pin; else the item's own,
# which start_item sets for a routed start.
start_routed() { [ "$2" = claude ] || jq -r '.routed // ""' <<<"$1"; }

# run_host <placed host> -> the fleet name of the machine the run is on, for its item's `host:`: the worker it was
# placed on, else this machine when the roster lists it (agent-queue hand_host's rule), else nothing. A start here
# that recorded none read as the next lease holder's own run once the lease moved: the workstation, holder from
# 2026-12-08 15:45, failed razer-laptop's live plesa-wlak-me-through-expressive-p16 at 15:51, and 32 reaps in 7 days
# looked for a transcript on the wrong machine and named no end (uncaused_close_share). The machine `host:` names
# reads it as its own (item_sessions, item_end).
run_host() {
  [ -z "$1" ] || { printf '%s\n' "$1"; return; }
  fleet_host "${FLEET_HOST:-}" >/dev/null 2>&1 || return 0
  printf '%s\n' "$FLEET_HOST"
}

# start_record <item> <server> <session> <host> <field=value>... -- mark the item a start just launched as
# running on its session, or close that session and return 1. The move to running is what keeps the next pass
# off the item, so a launch it cannot record does not stay up: on 11-17 a queue lock miss left ar-2743 queued
# under a live session, and a red floor pass started it a second time 15 min later (ar-2753). The two writes share
# one wait on the queue lock of DISPATCH_START_WAIT, so a start of the same item never waits on its item's start
# lock longer than this one holds it. A queue write waits up to twice its AGENT_QUEUE_LOCK_WAIT (the gate, then
# .lock, agent-queue take_lock), so each gets half of what is left.
start_record() {
  local item=$1 server=$2 session=$3 host=$4 end=$((SECONDS + DISPATCH_START_WAIT))
  shift 4
  AGENT_QUEUE_LOCK_WAIT=$((DISPATCH_START_WAIT > 3 ? DISPATCH_START_WAIT / 2 : 1)) agent-queue set "$item" "$@" >/dev/null &&
    AGENT_QUEUE_LOCK_WAIT=$((end - SECONDS > 3 ? (end - SECONDS) / 2 : 1)) agent-queue move "$item" running >/dev/null && return 0
  if on_host "$host" tmux-close -L "$server" session "$session" >/dev/null 2>&1; then
    say "started $session, but could not mark queue item $item running; closed $session, so $item stays queued with no session on it (wt gc reaps its empty worktree)"
  else
    say "started $session, but could not mark queue item $item running, nor close $session: it works $item while the item reads queued"
  fi
  return 1
}

# start_parse_args <args>: cmd_start's flag loop; sets lane start_now qmode project prof key server model brief_file resume cwd session window area item harness host prompt (cmd_start's locals, by dynamic scope). Returns 2 on a bad flag.
start_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --agent) lane=agent; shift; continue ;;
      --now) start_now=1; shift; continue ;;
      --project | --profile | --row | --server | --model | --brief | --resume | --cwd | --session | --window | --area | --item | --harness | --host | --mode | --prompt) ;;
      *) say "start: unknown argument: $1"; return 2 ;;
    esac
    [ $# -ge 2 ] && [ -n "$2" ] || { say "start: $1 needs a value"; return 2; }
    case "$1" in
      --mode) qmode=$2 ;;
      --project) project=$2 ;;
      --profile) prof=$2 ;;
      --row) key=$2; if [[ "$key" =~ ^[A-Za-z]{2,4}-[0-9]+$ ]]; then key=${key,,}; fi ;; # ids are written lower-case, typed both ways
      --server) server=$2 ;;
      --model) model=$2 ;;
      --brief) brief_file=$2 ;;
      --resume) resume=$2 ;;
      --cwd) cwd=$2 ;;
      --session) session=$2 ;;
      --window) window=$2 ;;
      --area) area=$2 ;;
      --item) item=$2 ;;
      --harness) harness=$2 ;;
      --host) host=$2 ;;
      --prompt) prompt=$2 ;;
    esac
    shift 2
  done
  return 0
}

# start_check_args: refuses flag combinations that mean nothing (reads cmd_start's locals); returns 2 on the first
start_check_args() {
  [ -z "$harness" ] || [ -z "$resume" ] || { say "start: --harness starts an item; a resume stays on what it ran"; return 2; }
  [ -z "$harness" ] || [ -n "$item" ] || { say "start: --harness needs --item"; return 2; }
  [ -z "$prompt" ] || [ -n "$resume" ] || { say "start: --prompt is the first message of a --resume"; return 2; }
  [[ "$prompt" != -* ]] || { say "start: --prompt cannot start with -: claude would read it as a flag"; return 2; }
  case "$qmode" in '' | oneshot | plan) ;; *) say "start: --mode is oneshot or plan, not $qmode"; return 2 ;; esac
  [ -z "$qmode" ] || [ -n "$brief_file" ] || { say "start: --mode sets the item --brief makes; a queued item keeps its own"; return 2; }
  [ -z "$START_NOW" ] || [ -n "$brief_file" ] || { say "start: --now starts a --row past its #after gates and open #of/ children, so it needs --brief"; return 2; }
  return 0
}

# start_pick_server: sets cmd_start's hjson (a --host's roster entry) and server (the @agents world); returns 2 or 1 with the reason
start_pick_server() {
  if [ -n "$host" ]; then
    [ -n "$item" ] && [ -z "$resume$brief_file" ] || { say "start: --host starts a queued --item"; return 2; }
    fleet_hosts >/dev/null
    hjson=$(fleet_host "$host") || { say "start: $host is not in the fleet roster ($FLEET_HOSTS_GROUP)"; return 2; }
  fi
  # A new session goes where the manifests say; --server only puts a resume back where it was.
  [ -z "$server" ] || [ -n "$resume" ] || { say "start: --server is for --resume; the agent world comes from the manifests"; return 2; }
  [ -n "$server" ] || server=$(tmux-world agents)
  [ -n "$server" ] || { say "start: no world declares @agents on this machine"; return 1; }
  return 0
}

# start_brief_row: --brief makes the row a queue item; sets cmd_start's brief and lane, and PROMOTED through promote. Returns 2, 1 on a refused one
start_brief_row() {
  [ -z "$resume$item" ] || { say "start: give exactly one of --brief, --item or --resume"; return 2; }
  [ -n "$project" ] || { say "start: --project is required"; return 2; }
  [ -n "$key" ] || { say "start: --brief needs the --row it works"; return 2; }
  [ -z "$session" ] || { say "start: --brief cuts its own worktree session; --session is for --resume"; return 2; }
  brief=$(cat -- "$brief_file") && [ -n "$brief" ] || { say "start: empty or unreadable brief: $brief_file"; return 2; }
  lane=$(row_lane "$prof" "$project" "$lane" "$key") || { say "start: $key is not on either board of $project"; return 1; }
  # The row becomes a queue item and the item is what starts: one record and one launch for
  # every session. The item's brief adds /one-shot and how to close the row, so a brief that opens with
  # /one-shot is not run through it twice. A row an item closed not ok left started gets a fresh item (row_restart).
  promote "$(jq -cn --arg profile "$prof" --arg project "$project" --arg lane "$lane" --arg key "$key" --arg area "$area" \
    '{profile: $profile, project: $project, lane: $lane, key: $key, area: $area}')" "" "${brief#/one-shot }" "" "$qmode" >/dev/null || return 1
  return 0
}

# start_lock_item: before the start lock, sets cmd_start's harness (cloud routed) and verdict (the lane pick); then holds the lock on fd 7. Returns 1 when another start holds it
start_lock_item() {
  [ -n "$harness" ] || [ -n "$model" ] || ! cloud_routed "$item" || harness=claude-cloud
  # Before the lock: model-lane may ask an LLM (20s timeout), and another start must not wait on it.
  verdict=${START_VERDICT:-}; [ -n "$verdict" ] || [ -n "$model" ] || verdict=$(lane_pick "$item" "$harness")
  # One start of each queue item at a time, from the queued check until the item is running: on
  # 11-04 a pass and a hand start both saw one item queued, and the pass's launch failed. The lock is
  # the item's own: one lock for every start (#812) held each start's wt new, so the fleet started
  # one session a minute (2026-12-05). fd 7 closes when this item is running, or when the caller
  # (start_item_launch's subshell, or the process) ends. A child that can outlive the start (wt new, which may start
  # the tmux server) runs under no_inherit, or it holds fd 7 on.
  # A slug is one path segment; a hand --item with a slash must not reach outside .start/. A lock no
  # start opened for a day is pruned: opening one rewrites its mtime, so no waiter holds a pruned file.
  mkdir -p "$DIR/.start"; find "$DIR/.start" -name '*.lock' -mmin +1440 -delete 2>/dev/null
  exec 7>"$DIR/.start/${item//\//_}.lock"
  flock -w "$DISPATCH_START_WAIT" 7 || { say "start: another start of $item held its lock for ${DISPATCH_START_WAIT}s; $item stays queued"; return 1; }
  return 0
}

# start_resume_check: a --resume of a queue item re-attaches one already started; sets cmd_start's rh. Returns 1 or 2 with the reason
start_resume_check() {
  case "$st" in running | waiting | review) ;; *) say "start: $item is $st; --resume re-attaches an item already started"; return 1 ;; esac
  rh=$(jq -r '.agent // "claude"' <<<"$it")
  if [ "$rh" = claude ]; then
    rh=''
    # resume_item refused $resume itself running; another conversation of the item running is a second session on it.
    hwhy=$(item_live_why "$it") && { say "start: $item $hwhy; end it before resuming $resume"; return 1; }
    hwhy=''
  else
    # A harness that resumes takes up its last thread, the one id resume_thread names.
    resumes "$rh" || { say "start: $item ran on $rh, which cannot resume; --resume is for claude or a harness that resumes"; return 2; }
    [ "$(resume_thread "$it" "$rh" | cut -d' ' -f1)" = "$resume" ] || { say "start: $resume is not the last $rh thread of $item with a rollout, and no PR on the item; nothing to resume"; return 1; }
    ! process_run_live "$item" "$rh" || { say "start: the $rh run of $item is still live; end it before resuming it"; return 1; }
  fi
  return 0
}

# start_load_item: reads the queue item into cmd_start's it, st and hwhy, and its project and area; returns 1, 2, 4 (the item was merged), 6 (a run of its own is still live, item_live_why) or 7 (a hold of its own is pending) with the reason
start_load_item() {
  # --points: a trainee row's points may live on its board row alone (item_points), as in runnable.
  it=$(agent-queue show "$item" --json --points 2>/dev/null) || { say "start: no queue item: $item"; return 2; }
  st=$(jq -r .state <<<"$it"); hwhy=$(validate_self_why "$it" "$resume" "$session") || { say "start: $item $hwhy"; return 2; }
  if [ -n "$resume" ]; then
    start_resume_check || return
  else
    [ -z "$key$session" ] || { say "start: --item is a launch of its own: no --row or --session"; return 2; }
    [ "$st" = queued ] || { say "start: $item is $st, not queued"; return 1; }
    # agent-queue refuses to move a held item to running (ar-3260): asked before the launch, so a
    # refused start leaves no session working an item still queued. rc 7: a pass that picked it before
    # the hold went pending reads a planned wait there, not a failed launch (start_item_done, ar-8741).
    hold=$(jq -r '.hold // empty' <<<"$it")
    [ -z "$hold" ] || { say "start: $item waits on $hold; it starts once that clears"; exec 7>&-; return 7; }; start_merged "$item" "$it" && { exec 7>&-; return 4; }
    hwhy=$(item_live_why "$it") && { say "start: $item $hwhy; it stays queued until that run ends"; exec 7>&-; return 6; }
    hwhy=''
  fi
  project=$(jq -r .project <<<"$it")
  [ -n "$area" ] || area=$(jq -r '.area // empty' <<<"$it")
  return 0
}

# start_resumed: --resume re-opens the conversation of a started item in a session or a window; sets cmd_start's joined, origin, agent_work, cmd, eff, model and target, and START_PANE. Returns 1 or 2 with the reason
start_resumed() {
  [ -z "$key" ] || { say "start: --resume takes the --item it was working, not --row"; return 2; }
  [ -n "$session" ] && [ -n "$cwd" ] || { say "start: --resume needs --session and --cwd"; return 2; }
  [ -d "$cwd" ] || { say "start: not a directory: $cwd"; return 2; }
  # One agent per session: the item and the label belong to the whole session, so a
  # restore never lands in a session someone already has (a main checkout's, say), unless
  # --window says it is one window among others.
  if session_live "$session" "$server"; then
    [ -n "$window" ] || { say "start: session $session already exists on $server; pass another --session"; return 1; }
    joined=1
  fi
  origin=${START_ORIGIN:-resume}
  # A resume is an agent's work only when its item came from a start (it has an origin). With no
  # such item it is the human's own conversation: a scratch send (Prefix+F), a reboot restore of a
  # session they opened, so it gets no @dispatch label. Its item still records origin=resume, which
  # is `by` resume, so it holds no run slot (live_runs).
  [ -n "$(jq -r '.origin // empty' <<<"${it:-null}")" ] || agent_work=''
  if [ -n "$rh" ]; then
    [ -z "$prompt" ] || { say "start: --prompt resumes a claude conversation, not a $rh thread"; return 2; }
    [ -z "$DISPATCH_SANDBOX_PROFILE" ] || { say "start: $item runs on $rh, which cannot enforce lane sandbox '$DISPATCH_SANDBOX_PROFILE'; nothing started"; return 2; }
    gateway_launch "$rh" "$(jq -r '.model // empty' <<<"$it")" "$it" "$(item_brief "$it" "$rh")" || return
  else
    launch_mode claude "$(resume_mode "$resume" "$(jq -r '.mode // empty' <<<"${it:-null}")")"
    eff=$(claude_effort "$it") || return 2
    [ -n "$model" ] || model=$(jq -r '.model // empty' <<<"${it:-null}")   # a resume keeps the model its start ran
    lane_sandbox "$cwd" || return 1
    # A resume keeps the compaction arm its start recorded (compact_arm), whatever the knob reads now.
    cmd="${item:+AGENT_QUEUE_ITEM=$(printf '%q' "$item") }$(telemetry_env "$cwd" "$item")$(token_env)$(account_env)$(compact_env "$(jq -r '.compact_window // empty' <<<"${it:-null}")")${sbx_env}claude${model:+ --model $(printf '%q' "$model")}$eff${item:+$(dropped_tools "$it")}$sbx_flags $flags --resume $(printf '%q' "$resume")${prompt:+ $(printf '%q' "$prompt")}"
  fi
  if [ -n "$joined" ]; then
    target=$(tmux -L "$server" new-window -d -P -F '#{pane_id}' -t "=$session:" -n "$window" -c "$cwd" "$cmd") && START_PANE=$target ||
      { say "could not open window $window in $session on $server"; return 1; }
  else
    START_PANE=$(new_session "$server" "$session" "$window" "$cwd" "$cmd") ||
      { say "could not create session $session on $server"; return 1; }
  fi
  # A window joined into a live session is one Claude among others there, so the item does not
  # take that session: reap goes by its `sessions:` ids instead (claude_gone).
  rec=("origin=$origin"); [ -n "$joined" ] || rec+=("session=$server:$session")
  # --resume keeps the conversation's session id, so that is the one the item claims.
  [ -z "$item" ] || { agent-queue set "$item" "${rec[@]}" >/dev/null && agent-queue claim "$item" --sid "$resume" >/dev/null; } ||
    say "restored $session, but could not record it on queue item $item"
  # A resume loads the machine like a fresh start, so it is a `started` event too, its why opening origin=resume
  # (pending_load counts it; last_run_start reads only origin=run).
  local text="resume $resume"; [ -z "$item" ] || text=$(item_headline "$it")
  dispatch_event started "$project" "$text" ${item:+--item "$item"} --to "$server:$session" --why "origin=$origin${model:+ $model}"
  return 0
}

# start_claude_cmd: the claude launch of a fresh start; sets cmd_start's model, eff, acct, mode, sid, carm, cmd and on (and clears verdict on a pin). Returns 1 or 2 with the reason
start_claude_cmd() {
  # A pin is not the lane's pick, so like --model it logs no lane run.
  [ -n "$model" ] || { model=$(claude_pin "$it"); [ -z "$model" ] || verdict=''; }
  [ -n "$model" ] || model=$(jq -r '.dispatch_model // empty' <<<"$verdict" 2>/dev/null)
  model=${model:-opus}
  eff=$(claude_effort "$it") || return 2
  acct=$(account_dir); mode=$(jq -r .mode <<<"$it")
  sid=$(new_sid) || { say "start: no session id for queue item $item; it stays queued"; return 1; }
  lane_sandbox "$cwd" "$host" || return 1
  compact_arm "$item"
  cmd="AGENT_QUEUE_ITEM=$(printf '%q' "$item") $(telemetry_env "$cwd" "$item")$(token_env "$acct")$(account_env "$acct")$(compact_env "$carm")${sbx_env}claude --model $(printf '%q' "$model")$eff$(dropped_tools "$it") --session-id $sid$sbx_flags"
  [ "$mode" = plan ] || mode=bypassPermissions
  launch_mode claude "$mode"
  cmd="$cmd $flags $(printf '%q' "$(item_brief "$it")")"
  acct=$(name_of "$acct"); on=$acct${DISPATCH_SANDBOX_PROFILE:+, sandbox $DISPATCH_SANDBOX_PROFILE}${host:+, host $host}
  return 0
}

# start_other_cmd: the launch of a fresh start on another harness; sets cmd_start's model, drc, cmd, acct and on. Returns 2 when the lane sandbox forbids it
start_other_cmd() {
  # Only a claude start is held to the profile: the other launchers have no flag for it, and running
  # one open while the knob says every session is sandboxed is the failure the knob prevents.
  [ -z "$DISPATCH_SANDBOX_PROFILE" ] || { say "start: $item would run on $harness, which cannot enforce lane sandbox '$DISPATCH_SANDBOX_PROFILE'; nothing started"; return 2; }
  [ -n "$model" ] || model=$(jq -r '.model // empty' <<<"$it")
  # A cloud session's model is its environment's, so the map's one entry stands for it.
  [ "$(harness_launcher "$harness")" != claude-cloud ] || model=${model:-cloud}
  # A sandboxed pair model-lane promoted for the item's class runs it directly (direct_why); its tail lands it.
  [ -z "$(harness_sandbox "$harness")" ] || is_canary "$it" || ! direct_why "$it" "$harness" "$model" "$verdict" >/dev/null || drc="$harness:$model"
  gateway_launch "$harness" "$model" "$it" "$(item_brief "$it" "$harness")" "$drc" || return
  # What the run bills: the source the map names for the harness; a cloud session bills the claude
  # account gateway_launch chose (acct).
  [ "$(harness_launcher "$harness")" = claude-cloud ] || acct=$(harness_source "$harness")
  on=$harness
  return 0
}

# start_log_lane <item> <item json> <harness> <model> <trainee or direct pair> <verdict> -> the lane or eval record of a start
start_log_lane() {
  local item=$1 it=$2 harness=$3 model=$4 verdict=$6
  if [ "$harness" = claude ]; then lane_log "$item" "$(item_headline "$it")" "$verdict" "$model"
  # A trainee or direct run logs under lane trainee (one record per pair, which model-lane score and
  # its send-back read), with the class of the verdict that routed it when one did.
  elif [ -n "$5" ]; then
    # bounded: a number or flag with a null or zero default
    lane_log "$item" "$(item_headline "$it")" "$(jq -cn --argjson v "${verdict:-null}" --arg m "$model" '($v // {}) + {lane: "trainee", by: "rule", model: $m}')" "$model" "$harness"
  # A routed start is not an experiment: it logs under the lane model-lane picked, with its harness.
  elif [ -n "$verdict" ]; then lane_log "$item" "$(item_headline "$it")" "$verdict" "$model" "$harness"
  elif [ "$harness" = claude-cloud ]; then :   # not a pairing the human picked, and no model of ours ran
  else eval_log "$item" "$(item_headline "$it")" "$harness" "$model"
  fi
}

# start_hand_host_check -- a hand start has no placement (a pass's start was placed by host_why), so it asks the same
# question of its --host worker (hand_host_why) and refuses, said, with that reason. The check and the start_record that
# makes the session count share one lock on fd 8, the worker's own: parallel hand starts of different items each
# passed a count the others had not yet raised (ar-8162). fd 8 closes where fd 7 does, or when the process ends.
start_hand_host_check() {
  mkdir -p "$DIR/.start"
  exec 8>"$DIR/.start/host-${host//\//_}.lock"
  flock -w "$DISPATCH_START_WAIT" 8 || { say "start: another hand start on $host held its lock for ${DISPATCH_START_WAIT}s; $item stays queued"; return 1; }
  hwhy=$(hand_host_why "$host" "$it")
  [ -z "$hwhy" ] || { exec 8>&-; say "start: $hwhy; $item stays queued"; return 1; }
}

# start_fresh: a new worktree session for a queued item; sets cmd_start's cwd, origin, harness, session, size and trn, and records, claims and logs the start. Returns 1 or 2 with the reason
start_fresh() {
  [ -n "$cwd" ] || cwd=$(project_repo_path "$project")
  # A placed start's checkout is the worker's (start_host_checks), so the lease holder needs none: razer-laptop
  # held the lease with no unity-core clone, and its items failed here for 10h (ar-4554, 2026-12-03).
  [ -n "$cwd" ] && { [ -n "$host" ] || [ -d "$cwd" ]; } || { say "start: no repo to cut a worktree from for $project (--cwd)"; return 2; }
  origin=${START_ORIGIN:-hand}
  [ -n "$harness" ] || harness=$(start_harness "$it")
  # A worker runs the harness its kit has, and past claude only one its fleet_harnesses
  # lists (harness_prep refuses an opencode one it cannot run there).
  [ -z "$host" ] || hwhy=$(host_start_why "$host" "$item" "$harness") || { say "start: $hwhy"; return 2; }
  [ -z "$host" ] || start_host_checks "$host" "$harness" "$hjson" "$it" "$cwd" "$item" || return 2
  [ -z "$host" ] || [ "$origin" != hand ] || start_hand_host_check || return 2
  # Here or on a worker, a needs:cluster item, or one in a repo the forge bot only reads, starts only where the tools lease is (lease_why).
  hwhy=$(lease_why "$it" "$host"); [ -z "$hwhy" ] || { say "start: $item stays queued: $hwhy"; return 2; }
  hwhy=$(workflow_scope_why "$it" "$host"); [ -z "$hwhy" ] || { say "start: $item stays queued: $hwhy"; return 2; }
  stack_base "$it" "$project" "$item" "$host" || return $?
  start_mark checks
  if [ "$harness" = claude ]; then start_claude_cmd || return; else start_other_cmd || return; fi
  start_mark brief
  # A worker prepares its own account dirs (shared setup, first-run done) before the pane opens: the
  # dispatcher's pick linked this machine's, and a worker's were left on the theme picker (razer-laptop,
  # 2026-11-18).
  # claude-acct link exits 0 even on a first-run screen, so a failure here is ssh's: 255 is a worker that did
  # not answer, which fleet-hosts or ssh already said, so only another exit is said here.
  [ -z "$host" ] || [ "$harness" != claude ] || { fleet_host_run "$host" claude-acct link >/dev/null || { local lrc=$?; [ "$lrc" -eq 255 ] || say "start: claude-acct link failed on $host (exit $lrc)"; }; start_mark link; }
  # A pane on another host reads that host's store clone, and an item missing there is read from origin
  # (agent-queue show): push it to origin before the pane opens, or the session's first show finds it nowhere
  # it can read and adds a second copy. pmp-427 sat unpushed on razer-laptop for 20 minutes and reached
  # origin only with worker_store_pull, a minute after its pane opened (2026-12-06, ar-8035). A round's start
  # (START_PULL) leaves it to the round's one push before its launches (start_round_run).
  [ -z "$host" ] || [ -n "${START_PULL:-}" ] || { store_push || say "start: this store's sync before the pane on $host did not confirm (exit or timeout), so origin may not hold $item yet; its session reads it once a sync carries it"; start_mark sync; }
  [ -z "$host" ] || worker_plan_ready "$host" "$it" || { exec 8>&-; return 1; }
  session=$({ [ -n "$host" ] || cd "$cwd"; } && WT_NEW_CMD="$cmd" no_inherit wt new ${host:+--host "$host"} ${base:+--base "$base"} --server "$server" --detach -c "$cwd" | tail -1)
  [ -n "$session" ] || { say "wt new failed for queue item $item; it stays queued"; exec 8>&-; return 1; }
  start_mark wt
  size=$(item_size "$it")
  # A sandboxed run of anything but a canary or a direct one is a trainee's (sandbox_item_why): `trainee:`
  # marks the row as trained once, counts toward its harness's cap, and its review hand-off reads it;
  # `direct:` marks a direct run the same way, for its landing.
  trn=''; [ -n "$drc" ] || [ "$harness" = claude ] || [ -z "$(harness_sandbox "$harness")" ] || is_canary "$it" || trn="$harness:$model"
  local run_on; fleet_hosts >/dev/null; run_on=$(run_host "$host")   # the roster read here, so the subshell inherits it
  start_record "$item" "$server" "$session" "$host" "session=$server:$session" "account=$acct" "origin=$origin" "model=$model" "agent=$harness" "routed=$(start_routed "$it" "$harness")" ${size:+"size=$size"} ${run_on:+"host=$run_on"} ${trn:+"trainee=$trn"} ${drc:+"direct=$drc"} ${START_SHARE_DOOR:+"share_door=$START_SHARE_DOOR"} ${carm:+"compact_window=$carm"} ||
    { exec 7>&- 8>&-; return 1; }
  start_mark record
  # The id was chosen above, so the claim is made here and not in the session's own start, where
  # it waited on the queue lock (up to 2.9 s, 2026-11-06). Both outcome joins go through `sessions:`.
  [ -z "$sid" ] || agent-queue claim "$item" --sid "$sid" >/dev/null || say "could not claim $sid on queue item $item"
  replay_record "$harness" "$item" "$server" "$session" "$host"
  start_log_lane "$item" "$it" "$harness" "$model" "$trn$drc" "$verdict"
  dispatch_event started "$project" "$(item_headline "$it")" --item "$item" --to "$server:$session" --why "origin=$origin $model on $on"
  item_skip_clear "$item"
  start_mark events
  exec 7>&- 8>&-
  # A pass's round pulls once a worker after its launches (START_PULL, start_round_run); a hand start pulls here.
  [ -z "$host" ] || [ -n "${START_PULL:-}" ] || { worker_store_pull "$host" "$item"; start_mark pull; }
  return 0
}

# start_mark <step> -- add <step>'s seconds since the last mark to cmd_start's st_times, said once it started.
start_mark() { st_times+="${st_times:+, }$1 $(( SECONDS - ${st_mark:-$SECONDS} ))s"; st_mark=$SECONDS; }

# cmd_start -- THE way an agent starts a session, whoever it is: this runner's `run` pass, an
# agent launching one for a board row, a reboot restore. Each comes out tagged @dispatch on its
# server, on the session, or on the window for a --window start (the human reads [dispatch] as "an agent started this"), except a resume of the human's
# own conversation (no item from a start, see the --resume branch), and a session doing work
# has a queue item whose `session:` names it, which reap, fleet-sessions and agent-web read.
# Before this, only `run` did either, and agents tagged their hand launches with set-option,
# which the human had to ask about twice.
#   --item SLUG             start that queued item: a worktree off --cwd (default: the project's
#                           repo) with `wt new`, claude on the item's brief there.
#   --host NAME             with --item: open it on that fleet worker (fleet-hosts.sh) over ssh, not here.
#                           On a harness whose launcher the worker's kit has (claude, codex, opencode, agy; past claude also listed in
#                           fleet_harnesses and read ready), in a repo it lists (fleet_repos, fleet_repos_extra); under DISPATCH_SANDBOX_PROFILE only where its kit has srt; its
#                           queue and ask writes go to the worker's own store clone, which store-sync pushes.
#   --harness NAME          with --item: run it on claude or a gateway harness in harnesses.json, not
#                           the item's `agent:`: claude-lazer and opencode on the eval key, codex on the ChatGPT plan, agy on the AI Pro login, lazer-reserve
#                           on the claude-reserve key (where a run pass routes a Sonnet-lane item, start_item).
#   --brief FILE --row KEY  claim the open row (an id in any case), or take one its own item left started when it closed
#                           cancelled or failed, promote it into a queue item with the brief as its task, and start that item as --item does. --mode plan makes it a plan item:
#                           the session opens in plan mode and waits on the human's approval.
#   --resume ID             a new session --session NAME in --cwd DIR running claude --resume, or, for an
#                           item on a harness that resumes (codex), agent-codex resume on its last thread.
#                           The sheet is not touched: the row was claimed before the reboot.
#                           --item SLUG re-attaches the started item that session was working;
#                           without it, the running, waiting or review item that lists ID, the newest when several do (`agent-queue mine --sid --newest`).
#                           --window NAME opens it as a window of --session instead, which may
#                           already hold others: a world session like hub:dotfiles.
#                           It reopens in the mode its transcript last shows; with none, plan for
#                           a plan item, else bypass. --prompt TEXT is its first message (claude
#                           only): how agent-ask reopen hands an ended session the answer to its ask.
#                           It leaves the pane it opened in START_PANE, which its caller clears (restore_world tags it).
cmd_start() {
  local base='' start_now='' START_NOW='' PROMOTE_RESTART='' PROMOTE_HAND=1 project='' prof='' lane=human agent_work=1 key='' server='' model='' brief_file='' trn='' drc='' \
    resume='' cwd='' session='' window='' joined='' target='' area='' item='' it='' st='' flags='' ready='' harness='' prompt='' sid='' carm='' on='' verdict='' sbx_env='' sbx_flags='' host='' hjson='' hwhy='' rh='' qmode='' eff='' hold='' brief cmd label origin acct mode rec size
  local st_times='' st_mark=$SECONDS st_t0=$SECONDS
  start_parse_args "$@" || return
  START_NOW=$start_now   # the parse sets the lowercase local: START_NOW is a global others read
  start_check_args || return
  start_pick_server || return
  if [ -n "$brief_file" ]; then
    PROMOTE_RESTART=1
    start_brief_row || return
    # A plan row's chain may queue no phase to start now: its first open phase waits on its own row.
    [ -n "$PROMOTED" ] || { say "start: row $key queued no item to start now: ${EPIC_TOOK:-the chain of its plan waits on its rows}"; return 0; }
    item=$PROMOTED key=''
  elif [ -z "$item$resume" ]; then
    say "start: give exactly one of --brief, --item or --resume"
    return 2
  fi
  [ -z "$resume" ] || resume_item || return
  [ -z "$item" ] || [ -n "$resume" ] || [ "$(agent-queue show "$item" --json 2>/dev/null | jq -r '.mode // empty')" != job ] || { start_job_item "$item" "$harness$model$host$key$session"; return; }
  if [ -n "$item" ] && [ -z "$resume" ]; then
    start_lock_item || return
    start_mark lock
  fi
  [ -z "$item" ] || { start_load_item || return; start_mark load; }
  [ -n "$project" ] || { say "start: --project is required"; return 2; }
  if [ -n "$resume" ]; then
    start_resumed || return
  else
    start_fresh || return
  fi
  [ -z "$ready" ] || { start_ready "$server" "$session" "${target:-=$session:}" "$ready" "$host"; start_mark ready; }
  # Each step's seconds, as a kick says its own: a slow start names its slow step (ar-8066).
  [ -z "$st_times" ] || say "start steps for ${item:-$resume}: $st_times; $(( SECONDS - st_t0 ))s in all"

  label="$project: $(cut -c1-60 <<<"${item:-resumed}")"
  [ -z "$agent_work" ] || dispatch_tag "$host" "$server" "$session" "$window" "$target" "$label"
  logline "started $session on $server${host:+ at $host} ($origin) for $project: ${item:+queue item $item}${resume:+${item:+, }resume $resume}"
  echo "started $session: $label"
}

# human_decision <ask id> -> "<question> Answer: <answer>" for an ask the human answered, else nothing (agent-ask
# decision). The one read of a human's answer: the brief (ask_decisions) and row_state's decision sheets.
human_decision() { agent-ask decision "$1" </dev/null 2>/dev/null; }

# ask_decisions <tags> -> one line per ask: tag naming what the human decided. The ask that released
# an item has no session left to hear its answer, so the brief is where the answer reaches the work.
ask_decisions() {
  local tag id line
  for tag in $1; do
    case "$tag" in
      ask:?*)
        id="${tag#ask:}"; id="${id%%=*}"
        line="$(human_decision "$id")" || continue
        [ -z "$line" ] || echo "The human already decided this in ask $id, so follow it: $line"
        ;;
    esac
  done
  return 0
}

# item_comments <item json> -> the comments left on the item since its last run started, oldest first and the
# last five at most, or nothing. The cutoff is `started` (a re-attach of the live run) else `first_started`
# (a requeued item: the queue drops `started` then), so a run is not read its own earlier words again;
# an item that never ran gets them all. A requeued item keeps its FIRST start (the queue stores no later one), so
# a twice-requeued item may replay a comment it already acted on: a repeat costs less than a lost direction, so
# the cutoff is inclusive too. Canary, validate and trainee briefs return early and carry none: they are
# machine-made, the task is their whole brief. agent-queue comment writes them, `show --json` and `list --json`
# return them as `comments` (agent-queue docs/contract.md "Comments").
item_comments() {
  jq -r '((.started // .first_started // "") | .[0:19]) as $since
    | [(.comments // [])[] | select(.at[0:19] >= $since)] | .[-5:]
    | if length == 0 then empty else
        ("Comments left on this item since its run began, oldest first (one you already acted on may repeat; the newest wins); a human comment is a direction to follow:",
         (.[] | "  \(.at) \(.by): \(.text)")) end' <<<"$1"
}

# human_words <item json> <tags> -> what the human told this item since it last ran: the answers of the asks
# that released it (ask_decisions), then its comments (item_comments).
human_words() { ask_decisions "$2"; item_comments "$1"; }

# cause_line <item> <tags>: a `cause` item's brief (fleet-triage triage queues one, the owner, for a red that came
# back after TRIAGE_CAUSE_BACKS closes of its family): every close of its cause, or of its alert on any host, before
# it was queued, read from the queue now (fleet-triage triage --backs; a superset of those triage counted to the
# trip), each merged PR body holding that fix's probe output before and after (fix-red step 5), and the watch's
# probe output file when it has one. A queue it cannot read still gets the task, pointing at fleet-bench reds.
cause_line() {
  local c q t w out fixes probe rule=
  c=$(grep -oE ' cause:[^ ]+' <<<"$2" | awk 'NR == 1 { print substr($1, 7) }')
  q=$(jq -r '(.queued // "") | sub("\\.[0-9]+"; "") | fromdateiso8601? // empty' <<<"$1")
  t=$(jq -r '.title // .task // ""' <<<"$1" | awk 'NR == 1')
  if [[ "$t" == 'check(alert): '* ]]; then w=$t rule="; for an alert, its rule's for: duration or threshold"; else w=$(key_watch "$t") || w=; fi
  out=$([ -z "$c" ] || [ -z "$q" ] || fleet-triage triage --backs "$c" "$q" ${w:+"$w"} 2>/dev/null)
  fixes=$(awk -F'\t' '$1 != "probe" { printf "%s%s (item %s, finished %s)", (n++ ? ", " : ""), ($2 == "-" ? "no merge, it cleared" : $2), $1, $3 }' <<<"$out")
  probe=$(awk -F'\t' '$1 == "probe" { print $2 }' <<<"$out")
  [ -n "$fixes" ] && fixes=": $fixes" || fixes=" (fleet-bench reds lists them, cause:$c)"
  echo "Its red came back after each earlier close$fixes. So this is its cause item, the one owner of the loop: triage queues no other item for it (an alert's other hosts included) while this is open. Each merged PR body holds that fix's probe output before and after (fix-red step 5)${probe:+; the probe output now is in $probe}. Before any fix, do the root-cause pass of fix-red section 3 across all of them: what they share and why each did not hold, said on the item. A red that keeps returning often means the check is wrong (its bound, window or what it counts$rule), not the system: say so on the item when it is. Close it only with that cause fixed; if the red comes back after this closes, triage queues nothing more and asks the human, with what you wrote on the note."
}

# final_line <slug> <tags>: a `final` item's brief (fleet-bench triage queues one once a red's escalation did not hold):
# what each earlier try (its retry: slugs) recorded on its note or cancel reason, read from the queue now, and how
# to end when the fix is a step only the human can take. A slug the queue cannot show is named with no finding.
final_line() {
  local s f found=''
  for s in $(grep -oE ' retry:[^ ]+' <<<"$2" | awk 'NR == 1 { print substr($1, 7) }' | tr , ' '); do
    f=$(agent-queue show "$s" --json 2>/dev/null | jq -r '[.note, .cancel_why] | map(select(. != null and . != "")) | join(" ") | gsub("[\t\n\r]+"; " ") | .[0:600]' 2>/dev/null)
    found+="${found:+; }$s: ${f:-nothing recorded}"
  done
  echo "Every fix for this red did not hold, its escalation included, so this is its final item: triage queues none after it. What each earlier item found: ${found:-none named (retry: is empty)}. Before any fix, do the root-cause pass of fix-red section 3 across them, and fix it if an agent can. If the fix is a step only the human can take (the human-only table of ~/.local/src/docs/capabilities.md, a key from its Key column), post no ask yourself: close this item with agent-queue move $1 done --status cancelled --why \"capability: <key> <the step, one sentence> <what you found>\"; triage then asks the human once for every red of its family (fix-red section 6)."
}

# measure_item <slug> <tags> <item json>: a measure-only item, which closes on a report, not a PR: a `measure` tag, or
# a headline that opens with measure or re-measure after its type. The headline is read by `notes row parse`, the
# one row grammar, not by a regex of ours; a parse that fails says so, since the item would otherwise be briefed as
# a PR item with no diff to merge.
measure_item() {
  local _t _a head_title head_ok parsed
  [[ "$2" != *" measure "* ]] || return 0
  parsed=$(jq -r '(.title // .task // "") | split("\n")[0]' <<<"$3" | notes row parse 2>/dev/null) ||
    say "item_brief $1: notes row parse failed, so a measure headline is briefed as a PR item"
  IFS=$'\t' read -r _t _a head_title head_ok <<<"$parsed"
  [ "${head_ok:-0}" = 1 ] && [[ "${head_title,,}" =~ ^(re-?)?measure([^a-z0-9_]|$) ]]
}

# item_brief <item json> [harness] -> the prompt a queue item's session starts on: plan mode gets
# the task as typed, oneshot runs it through its kind's entry skill (kinds.json `entry`, by the
# item's type or its title's prefix; /one-shot when the kind names none), --pr-only for a tier-3 one,
# not a red, on a headless harness (pinned there: route sends it no routed one), which cannot run the
# red-fix gate's review. A kind whose `exit` is doc+ask or proof opens no PR, so its brief ends on that close
# instead of agent-land (doc_ask_brief, proof_brief). A headless harness (opencode, codex) has no
# slash commands or human at the pane, so it reads the skill and closes differently, and a plan item
# on one plans first (plan_stage). A start that resumes the item's last run (resume_thread) gets
# resume_brief instead, and one that does not, of an item with salvaged work, is told where it is
# (salvage_line), and one an earlier run handed off reads that run's note first (handoff_line). A Forgejo repo lands with agent-land too, which merges through that forge's API.
# A `canary` item (fleet-triage canary queue) opens no PR: its task is the whole brief, as is a trainee's
# review item's (cmd_trainee_review writes it). A trainee's run (a sandboxed harness on anything but a
# canary) gets trainee_brief: it cannot commit, so it leaves its change in the worktree.
item_brief() {
  local it="$1" harness="${2:-claude}" slug mode tags pr_only='' row key kind entry='' exit_='' nopr='' legal='' owner=''
  slug=$(jq -r .slug <<<"$it"); mode=$(jq -r .mode <<<"$it"); tags=" $(jq -r '.tags // ""' <<<"$it") "
  if is_canary "$it" || [[ "$tags" == *" trainee-review "* || "$tags" == *" validate "* ]]; then
    jq -r .task <<<"$it"
    [[ "$tags" != *" trainee-batch "* ]] || ! headless "$harness" || trainee_batch_headless "$slug"
    return 0
  fi
  if [ -n "$(harness_sandbox "$harness")" ]; then trainee_brief "$it"; return 0; fi
  if [ "$harness" = claude-cloud ]; then
    key=$(cut -d$'\x1f' -f4 <<<"$(item_board_row "$it")")
    jq -r .task <<<"$it"
    echo
    human_words "$it" "$tags"
    echo "This runs in a Claude Code cloud session on a fresh clone of the repo: no local skills, hooks, agent-queue or agent-land. Follow the repo's own CLAUDE.md and tooling."
    echo "Work on a new branch, run the repo's own tests for what you changed, push, and open a pull request. Never merge it."
    echo "The PR body carries the line \"Item: $slug\"${key:+ and the line \"Task: $key\"}: fleet-dispatch finds the PR by that line, and the human's merge closes the item."
    echo "If a step needs a decision from the human, put the question in the PR body, build the rest with that step off, and end the session."
    return 0
  fi
  if [ -n "$(resume_thread "$it" "$harness")" ]; then resume_brief "$it"; return; fi
  case "$(jq -r 'select((.pr // "") != "") | (.pr_owner // "fix") as $o | select((.[$o + "_tries"] // "") != "") | $o' <<<"$it")" in
  fix) fix_ci_brief "$it" "$harness"; item_comments "$it"; awaiting_line "$it"; return ;;
  land) land_brief "$it" "$harness"; item_comments "$it"; awaiting_line "$it"; return ;;
  esac
  if [[ "$tags" != *" red "* ]] && headless "$harness" && [ "$(item_tier "$it")" = 3 ]; then
    pr_only=' --pr-only'
  fi
  [[ "$tags" != *" legal-pr "* ]] || { legal=1 pr_only=' --pr-only' owner=' pr_owner=human'; }
  load_kinds; kind=$(item_kind "$it")
  [ -z "$kind" ] || { entry=${KIND_ENTRY[$kind]:-}; exit_=${KIND_EXIT[$kind]:-}; }
  entry=${entry:-/one-shot}
  # A verify item (reconcile_epics) carries its whole method in its task: no entry skill, and it
  # closes on proof, whatever kind its title parses as.
  [[ "$tags" != *" verify "* ]] || { entry='' exit_=proof kind=verify; }
  # So does a measure-only item (measure_item): ar-793's re-measure got a tier-3 PR brief with no diff to merge (ar-1079).
  if [ "${exit_:-pr}" = pr ] && measure_item "$slug" "$tags" "$it"; then entry='' exit_=proof kind=measure; fi
  # A kind that opens no PR has no PR to stop at, and no tier-3 merge gate to name.
  case "$exit_" in doc+ask | proof) nopr=1 pr_only='' ;; esac
  if headless "$harness"; then
    [ "$mode" != plan ] || plan_stage "$slug" "$tags"
    [ -z "$entry" ] || printf 'Read ~/.claude/skills/%s/SKILL.md and follow it%s for this task:\n' "${entry#/}" "${pr_only:+ with$pr_only}"
  elif [ "$mode" != plan ] && [ -n "$entry" ]; then
    printf '%s%s ' "$entry" "$pr_only"
  fi
  jq -r .task <<<"$it"
  echo
  human_words "$it" "$tags"
  handoff_line "$it"
  salvage_line "$it"
  lost_line "$it"
  pr_line "$it"
  stack_line "$it" "$([ "$mode" = plan ] || [ -n "$nopr$pr_only" ] || echo 1)"
  [[ "$tags" != *" red "* ]] || echo "This is a red: read ~/.claude/skills/fix-red/SKILL.md first and work to it."
  [[ "$tags" != *" escalate "* ]] || echo "Its earlier fixes did not hold (retry: names them), so this is its escalation: before any fix, do the root-cause pass of fix-red section 3 through debug, and say on the item (its note) why each earlier try did not hold. If this one does not hold either, triage queues one final root-cause item that starts from what this item found."
  [[ "$tags" != *" cause "* ]] || cause_line "$it" "$tags"
  [[ "$tags" != *" final "* ]] || final_line "$slug" "$tags"
  [[ "$tags" == *" red "* || -n "$pr_only" || -n "$nopr" || "$(item_tier "$it")" != 3 ]] || echo "This is tier 3 (harness or tooling), and it merges only behind the red-fix gate: step 5 of ~/.claude/skills/fix-red/SKILL.md (/code-review high, each finding fixed or answered in the PR, the line \"Review: /code-review high, <what it found and what you did>\" in the PR body). agent-land refuses a tier-3 PR without that line or without checks that ran green. Run no test on the workstation: the PR's CI is its test run, so put that run's result in the PR body."
  row=$(item_board_row "$it")
  key=$(cut -d$'\x1f' -f4 <<<"$row")
  if [ "$exit_" = doc+ask ]; then
    doc_ask_brief "$slug" "$kind" "$row" "$(jq -r .project <<<"$it")"
    return
  fi
  if [ "$exit_" = proof ]; then
    proof_brief "$slug" "$kind" "$row" "$(jq -r .project <<<"$it")" "$harness"
    return
  fi
  [ -z "$legal" ] || legal_pr_brief
  if [ -n "$row" ] && [ -n "$pr_only" ]; then
    echo "This is agent-queue item $slug, promoted from a board row that is already started. Open the PR and do not merge: the human's merge closes the row."
  elif [ -n "$pr_only" ]; then
    echo "This is agent-queue item $slug, and that item is its only record: touch no board or sheet row for it."
  else
    echo "This is agent-queue item $slug${key:+, promoted from the board row \"$key\"}, and that item is its record: touch no other board or sheet row."
    echo "Merge with agent-land <N> (AGENT_QUEUE_ITEM=$slug is set): it records the PR on the item, moves it to done${key:+ and closes the row with the PR as proof}."
  fi
  [ -z "$pr_only" ] || echo "When the PR is open, its body carrying the Item: line below: agent-queue set $slug pr=<owner>/<repo>#<N>$owner; agent-queue move $slug review (fleet-dispatch reap closes it once the PR merges)"
  echo "The PR body carries the line \"Item: $slug\"${key:+ and the line \"Task: $key\"}."
  if headless "$harness"; then
    echo "Right after the PR opens, run: agent-queue set $slug pr=<owner/repo#N>$owner. A run cut off with a PR open then waits for the human instead of reading failed."
    [ -n "$pr_only" ] || echo "Run agent-land in the foreground: a background command dies when this run exits."
    echo "Run final-pass (~/.claude/skills/final-pass/SKILL.md) on the diff before the PR opens; skip only its /simplify call. Skip wind-down (this run ends when you stop) and any other step that needs a Claude slash command, and name each step you skipped in the PR body."
    no_human "$slug"
    return
  fi
  ask_rule "$key"
}

# legal_pr_brief -- the extra brief of a `legal-pr` item (fill.sh promote tags it from the judge's legal-pr rule): it drafts
# a site's privacy or terms pages, so it stops at its PR whatever its tier, and the PR is parked for the human, who
# approves the text before it merges (ask VrW5JU, ar-7194).
legal_pr_brief() {
  echo "This drafts privacy and terms pages: write them with the compliance-counsel agent, which checks each claim against what the site really collects and uses, and name in the PR body every fact only the human can confirm (legal entity, contact address, jurisdiction, vendors). Open the PR and do not merge: the human approves the text, and their merge closes the item."
}

# plan_stage <slug> <tags> -- what a headless plan item does first: write the plan, post it as an
# approval ask, requeue behind it and stop. The answer resumes the run (resume_thread) with the decision
# in its brief, where a Claude plan item waits in its pane at the plan. A start that cannot resume, after
# the human decided, builds on that decision instead of planning again.
plan_stage() {
  if [ -n "$(ask_decisions "$2")" ]; then
    echo "This is a plan item whose plan, ~/.claude/plans/$1.md, the human has decided on below: build it if they approved it, or revise it and post it for approval again if they asked for changes."
    echo
    return 0
  fi
  echo "This is a plan item: plan first, and change nothing in any repo until the human approves the plan. Write it to ~/.claude/plans/$1.md, then post it: agent-ask post --kind approval --options 'approve=build the plan as written|revise=change the plan first' --recommend approve --why \"<one sentence>\" --context \"The plan is ~/.claude/plans/$1.md\" \"Approve the plan for $1?\". Post it with --task $1 and stop: reap puts the item back on its board row behind the ask, and the answer starts it again, with the decision in its brief; you build only once it approves."
  echo "Once the plan is approved, build it as below."
  echo
}

# awaiting_line <item json> -- handoff_line for a start on a parked PR, only when the handoff was agent-land's (`awaiting:`):
# a plain handoff's note is not a lander's or a fix-ci session's plan, and `handoff:` outlives the run it was written for.
awaiting_line() { [ -z "$(jq -r '.awaiting // empty' <<<"$1")" ] || handoff_line "$1"; }

# handoff_line <item json> -- an earlier run of the item handed it to this fresh session to keep its context
# small (agent-queue handoff, `handoff:` its note): the new session reads that note before anything else.
# An item handed off with --await (agent-land ended its checks wait before the cache TTL, ar-6496) has `awaiting:`
# its PR: the session that starts on that PR's checks finishing is a lander or a fix-ci session, and the note holds
# the landing command to re-run.
handoff_line() {
  local note aw; note=$(jq -r '.handoff // empty' <<<"$1")
  [ -n "$note" ] || return 0
  aw=$(jq -r '.awaiting // empty' <<<"$1")
  if [ -n "$aw" ]; then
    echo "An earlier run of this item ended its wait on the checks of $aw before the prompt cache lapsed (agent-queue handoff --await): read $note first. It holds the landing command that run was waiting on; with the checks finished, re-run it (agent-land merges a green PR and records it on the item) or fix the PR first when they are red."
    return 0
  fi
  echo "An earlier run of this item handed it to this fresh session to keep context small (agent-queue handoff): read $note first. It says what is done, what is next and what that run learned; do not redo what it finished, and keep that file as this run's plan."
}

# salvage_line <item json> -- an earlier run of the item pushed its unfinished work (`salvage:`, from
# agent-codex or, for a run lost with its host, settle_item) and this start does not resume that run:
# the new session starts from that work.
salvage_line() {
  local sv; sv=$(jq -r '.salvage // empty' <<<"$1")
  [ -n "$sv" ] || return 0
  echo "An earlier run of this item left its unfinished work on branch ${sv%@*} at ${sv##*@} on origin: start from it, not from the trunk (git fetch origin ${sv%@*} && git reset --keep ${sv##*@}, on this worktree's branch). If a PR is already open from ${sv%@*}, push to that branch instead of opening a second one."
}

# lost_line <item json> -- an earlier run of the item was lost with its host (settle_item, `lost:`):
# the new session hears where it ran and the status note that run left, the only account of how far it
# got past its last push. Its work is on salvage_line's branch or pr_line's PR, or nowhere.
lost_line() {
  local lost note; lost=$(jq -r '.lost // empty' <<<"$1")
  [ -n "$lost" ] || return 0
  note=$(jq -r '.note // ""' <<<"$1"); [[ "$note" == *"; was: "* ]] && note=${note#*; was: } || note=''
  echo "An earlier run of this item on ${lost%% *} was lost when that machine stopped answering or rebooted: anything it had not pushed is gone with it.${note:+ Its last note: $note}"
}

# pr_line <item json> -- an earlier run of the item opened its PR and stopped (on an ask, the usage
# limit or after a partial landing, settle_item) without closing the item: the new session continues
# that PR, or after a partial landing makes the rest, never a second PR for the same work.
pr_line() {
  # `// ""` again: "" splits to [], whose [0] is null, which -r prints as "null" (ar-1583's brief)
  local pr co fj; pr=$(jq -r '.pr // "" | split(" ")[0] // ""' <<<"$1")
  [ -n "$pr" ] || return 0
  if [ "$(jq -r '.partial // ""' <<<"$1")" = yes ]; then
    echo "An earlier run of this item merged $(jq -r .pr <<<"$1") as a partial landing (agent-land --partial): do the part that is left in the other repo, and land it with agent-land without --partial, which closes the item. If nothing is left, close it that way on $pr."
  else
    fj=$(pr_fj "$1" "$pr")
    if [ -n "$fj" ]; then co="it is on Forgejo ($fj), so use no gh for it: $(fj_pr_checkout "$fj" "${pr##*#}")"
    else co="gh pr checkout ${pr##*#}"; [[ "$pr" != */*#* ]] || co+=" -R ${pr%#*}"; fi
    echo "An earlier run of this item already opened $pr: check out its head branch ($co), continue the work there and push to it. Do not open a second PR."
  fi
}

# stack_line <item json> [lands] -- an item stacked on its after: item's open PR (stacked_on: stack_base cut its
# worktree from that PR's head; a resumed run reads resume_brief instead) is told so: its worktree already holds
# that change, so the after: gate in its task is met. With <lands> (a run that lands with agent-land, not a plan
# stage) it is also told to build now and what agent-land's exit 4 means. Why: 2026-11-28 ar-3374 (on #3886) and
# ar-5362 (on #3755) read their #after/ tag as a failed gate, built nothing and sat STALLED, ar-5362 for 18h,
# tripping fleet-bottleneck (ar-5878).
stack_line() {
  local on s ref
  on=$(jq -r '.stacked_on // ""' <<<"$1")
  [ -n "$on" ] && [[ "$on" != *" "* ]] || return 0
  s=${on%%=*} ref=${on#*=}
  echo "This item is stacked on $s's open PR $ref: dispatch cut your worktree from that PR's head, so $s's change is already in your base and the after: gate in the task is met. Do not wait for $ref to merge."
  [ -z "${2:-}" ] || echo "Build on it now and open your own PR: agent-land exits 4 until $s closes ok. On exit 4 end this session (/wind-down, not auto): reap starts your PR's lander once $s closes ok."
}

# resume_brief <item json> -- the prompt a resumed run (resume_thread) continues on: its thread already
# holds the first brief, so this says why it stopped, what the human decided since, where its work is
# now (agent-codex checked it out at the salvage sha, or there is none) and how to stop again.
resume_brief() {
  local slug sv mode end tags
  IFS=$'\x1f' read -r slug sv mode end tags < <(jq -r '[.slug, .salvage // "", .mode // "", .end_reason // "", .tags // ""] | join("\u001f")' <<<"$1")
  if [ "$end" = limit ]; then
    echo "This is agent-queue item $slug. Your last run on it stopped at the plan's usage limit, and the plan has room again."
  else
    echo "This is agent-queue item $slug. Your last run on it stopped before the item closed, and this run takes it up."
  fi
  ask_decisions " $tags "
  item_comments "$1"
  [ "$mode" != plan ] || echo "If the human approved your plan, build it now. If they asked for changes, revise the plan and post it for approval again, the same way."
  if [ -n "$sv" ]; then
    echo "The current directory holds the work your last run left, checked out at ${sv##*@} (on ${sv%@*} on origin): build on it here. If a PR is already open from ${sv%@*}, push to that branch instead of opening a second one."
  else
    echo "Your last run left no work the trunk lacks: start from the current directory."
  fi
  echo "Carry on with the task from where you stopped, under the brief you were first given: what it said about the PR, the item and closing still holds."
  no_human "$slug"
}

# fix_ci_brief <item json> <harness> -- the brief of an item own_parked_pr requeued red: its work is already
# its open PR, red at the head `fix_tries:` names, so the session owns that red through the fix-ci skill on
# the PR's own branch. It never merges: the PR goes back to where it was parked, and a green one gets
# a lander (own_parked_pr, land_brief).
fix_ci_brief() {
  local slug pr n head fj co
  IFS=$'\x1f' read -r slug pr n head < <(jq -r '(.fix_tries | split(" ")) as $t | [.slug, (.own_pr // .pr), $t[0], ($t[1] // "")] | join("\u001f")' <<<"$1")
  fj=$(pr_fj "$1" "$pr")
  if [ -n "$fj" ]; then co="it is on Forgejo ($fj), so use no gh for it (fix-ci, \"A Forgejo repo\"): $(fj_pr_checkout "$fj" "${pr##*#}")"
  else co="gh pr checkout ${pr##*#}"; [[ "$pr" != */*#* ]] || co+=" -R ${pr%#*}"; co+=" here"; fi
  if headless "$2"; then printf 'Read ~/.claude/skills/fix-ci/SKILL.md and follow it for PR %s.\n' "$pr"
  else printf '/fix-ci %s\n' "$pr"; fi
  echo
  echo "This is agent-queue item $slug. Its PR $pr is red${head:+ at ${head:0:12}} and the session that opened it has ended, so this session owns the red: fix-ci try $n of $DISPATCH_FIX_TRIES."
  echo "Work on the PR's own branch, never a new one: $co (when git says another worktree has the branch, work in that one: git worktree list), fix the red checks at their cause as /fix-ci says, and push to that branch. Never open a second PR."
  echo "Do not merge, and touch no board or sheet row: when the checks are green, or fix-ci stops on a red it cannot fix and files its row, run agent-queue move $slug review and end. Once its checks are green, the next pass gives it a lander (own_parked_pr)."
  if headless "$2"; then no_human "$slug"; else ask_rule; fi
}

# land_brief <item json> <harness> -- the brief of an item own_parked_pr requeued green, or in conflict
# with its base (`land_tries: <n> <head> conflict`): its work is its open PR at the head `land_tries:`
# names, and its session ended without merging it (a --pr-only run, fix-ci, or a window closed for takeover). This session decides it as one row of ingest-prs: land it through
# agent-land, close it with the reason, or ask the human, and only that.
land_brief() {
  local slug pr n head why repo='' land_repo='' fj how co close=''
  IFS=$'\x1f' read -r slug pr n head why < <(jq -r '(.land_tries | split(" ")) as $t | [.slug, (.own_pr // .pr), $t[0], ($t[1] // ""), ($t[2] // "")] | join("\u001f")' <<<"$1")
  [[ "$pr" != */*#* ]] || { repo=" -R ${pr%#*}"; land_repo=" --repo ${pr%#*}"; }
  fj=$(pr_fj "$1" "$pr")
  if [ -n "$fj" ]; then
    how="it is on Forgejo ($fj), not GitHub: gh reads the GitHub mirror, whose #${pr##*#} is another PR, so use no gh for it. Its title, body, branches and head: $(fj_pr_read "$fj" "${pr##*#}"); its checks: the same curl on https://${fj%%/*}/api/v1/repos/${fj#*/}/commits/<sha>/status; its diff: git fetch <remote> <base> <head> && git diff <remote>/<base>...<remote>/<head>, where <remote> is this checkout's remote on ${fj%%/*} (git remote -v)"
    co=$(fj_pr_checkout "$fj" "${pr##*#}") close=" $(fj_pr_close "$fj" "${pr##*#}")"
  else
    how="gh pr view ${pr##*#}$repo, its diff and checks"
    co="gh pr checkout ${pr##*#}$repo"
  fi
  if [ "$why" = conflict ]; then
    echo "This is agent-queue item $slug. Its PR $pr is open and in conflict with its base${head:+ at ${head:0:12}}, so its checks cannot run, and the session that opened it has ended without merging it, so this session decides it: merge its base into its branch and resolve the conflicts (never a rebase or a force push), then land it, or close it (try $n of $DISPATCH_FIX_TRIES)."
  else
    echo "This is agent-queue item $slug. Its PR $pr is open and green${head:+ at ${head:0:12}}, and the session that opened it has ended without merging it, so this session decides it: land it or close it (try $n of $DISPATCH_FIX_TRIES)."
  fi
  echo
  echo "1. Read the PR ($how), the item (agent-queue show $slug) and its board row. Give it one verdict as ~/.claude/skills/ingest-prs/SKILL.md defines them: LAND, FIX-THEN-LAND, or CLOSE when it is superseded, already on its base, or no longer wanted. A draft, or a PR waiting on a human approval, is the human's call (below)."
  echo "2. LAND or FIX-THEN-LAND: work on the PR's own branch ($co; when another worktree has the branch, work in that one), merge its base in if it is behind, never a second PR. A tier-3 item (fleet-dispatch item-tier $slug prints 3) needs /code-review high and the line \"Review: /code-review high, <what it found and what you did>\" in the PR body first. Then run agent-land ${pr##*#}$land_repo --item $slug$(plan_land_args "$1") in the foreground."
  echo "3. CLOSE: close the PR with a one-line comment giving the reason (superseded by #<n>, on its base at <sha>, \"ask <id>\" for an answered ask, or why it is no longer wanted)$close, never deleting the branch, and end: reap fails the item on its closed PR, except an adopt item whose comment cites a decision (any of those but the last), which it closes as done, dropping its row."
  if headless "$2"; then no_human "$slug"; else echo "If the verdict is the human's call (a product decision, or a repo that needs their approval to merge), file it with agent-ask post (options land and close, your recommendation in --recommend) and end: the item waits on the answer."; fi
}

# ask_rule [<row>] -- a question blocks only the step that needs it. Reap (settle_item, ask_home) returns a
# session's item to its board row behind the ask once the session is gone, so the session never moves it
# itself; an item with no row, an open PR or pushed work parks in waiting/ instead, so with no <row> the window stays
# open. With a row the session ends with /wind-down auto, whose teardown reopens it on the answer
# (agent-ask reopen-on-answer).
# no_human <slug> -- the same for a headless harness, whose run ends when it stops: reap puts the item
# where ask_home says, and the answer starts it again with the decision in its brief (ar-7309).
no_human() { echo "If a step needs a decision from the human, file it with agent-ask post --task $1 (your recommendation in --recommend) and stop: reap puts the item back on its board row behind the ask, and the answer starts it again. Nobody watches this run, and one that stops with its item still running and no ask counts as failed."; }

ask_rule() {
  local rule="If a step needs a decision from the human, only that step is blocked, not the task: ask it here and file it with agent-ask post (your recommendation in --recommend), build the rest with that step switched off, and "
  if [ -n "${1:-}" ]; then
    rule+="once the ask is all that is left, run /wind-down auto: the teardown sets the ask to reopen this conversation on the answer. If wind-down will not close, end your turn on the question and leave this window open."
  else rule+="end your turn on the question only when nothing else is left, leaving this window open."; fi
  echo "$rule"
}

# proof_brief <slug> <kind> <item_board_row> <project> <harness> -- how a proof kind (kinds.json `exit`:
# release) closes: the live proof its entry skill names, recorded on the item, its row closed on that
# proof, never a PR or agent-land. fleet-sessions reads the session DONE once the item moves on; a
# session gone before the close is settled failed and its row stays started, for a human to look.
proof_brief() {
  local slug="$1" kind="$2" prof project lane key flag='' pf='' wd=''
  IFS=$'\x1f' read -r prof project lane key <<<"$3"
  project=${project:-$4}
  [ "${lane:-agent}" = agent ] && flag=' --agent'
  [ -z "$prof" ] || pf=" --profile $prof"
  echo "This is agent-queue item $slug${key:+, promoted from the board row \"$key\"}, a $kind row: it ends on live proof, never a PR or agent-land."
  headless "$5" || wd='; then /wind-down auto'
  echo "Close in one turn: agent-queue set $slug note=\"<proof>\"${key:+; notes$pf ptask $project$flag done \"$key\" --proof \"<proof>\"}; agent-queue move $slug done --status ok$wd."
  if headless "$5"; then no_human "$slug"; else ask_rule "$key"; fi
}

# doc_ask_brief <slug> <kind> <item_board_row> <project> -- how a doc+ask kind (kinds.json `exit`, the
# propose rung) closes: a doc in the project's lab docs/ and one ask, recorded on the item, its row
# closed on the doc, never a PR, a merge or a publish. fleet-sessions reads the session DONE once
# the item holds both (handoff_of), so the ask is handed over, not waited on.
doc_ask_brief() {
  local slug="$1" kind="$2" prof project lane key docs flag='' pf=''
  IFS=$'\x1f' read -r prof project lane key <<<"$3"
  project=${project:-$4}
  docs=$(np "$prof" projects 2>/dev/null | awk -F'\t' -v p="$project" '$1 == p { print $2; exit }')
  docs=${docs:+${docs%/*}/docs}
  [ "${lane:-agent}" = agent ] && flag=' --agent'
  [ -z "$prof" ] || pf=" --profile $prof"
  echo "This is agent-queue item $slug${key:+, promoted from the board row \"$key\"}, a $kind row: it ends on a doc and an ask, never a PR, a merge or a publish."
  echo "Write the doc under ${docs:-the docs/ dir beside the project summary.md}, then file one agent-ask post for the decision it leads to, with --options, --recommend and a --context that names the doc."
  echo "Then, in the same turn: agent-queue set $slug report=<doc path> ask=<ask id>${key:+; notes$pf ptask $project$flag done \"$key\" --proof doc:<doc path>}; agent-queue move $slug done --status ok; then /wind-down auto."
  echo "That ask is the deliverable, not a wait: once the item holds both, the shepherd reads this session as done."
}

# start_merged <slug> <item json> -- a queued item whose recorded pr: its forge reads MERGED (item_pr_state, with a
# merge commit) is done ok with that merge recorded, and its row closes on merge proof (close_row): returns 0. It
# also returns 0, the item left queued, when that close finds a lock busy (below): no session starts either way.
# Returns 1 when the PR is open, closed unmerged, unreadable or has no merge commit, so the start goes on; cmd_start
# then exits 4 (no session started, the item taken: start_item reads that as another start's), and a validate item,
# which reviews its author's PR, is never closed by it.
# Why: an item on a PR another session had already merged started a session that found nothing to do (#2539).
# The close of a red watch item rechecks its watch under the Sentinel pass lock, so it waits REAP_WATCH_WAIT_S for
# that lock, not the loop's 600 s, the wait reap_close_ok uses; busy, the item stays queued for the next pass and no
# session starts on its merged PR. Why: a kick held the dispatch lock 10 min per close while a 22 min Sentinel pass
# ran, and every dispatch pass beside it was a NOOP (2026-11-29).
start_merged() {
  local info state oid rc=0 wait=${REAP_WATCH_BUSY:-$REAP_WATCH_WAIT_S}
  [ -n "$(jq -r '.pr // ""' <<<"$2")" ] && ! jq -e '(.tags // "") | split(" ") | index("validate")' <<<"$2" >/dev/null || return 1
  info=$(item_pr_state "$1" "$2") || return 1
  read -r state oid _ <<<"$info"; oid=${oid#-} oid=${oid//,/ }
  [ "$state" = MERGED ] && [ -n "$oid" ] && own_record "$1" "$2" || return 1
  agent-queue set "$1" "merged=$oid" >/dev/null || return 1
  SENTINEL_LOCK_WAIT=$wait agent-queue move "$1" done --status ok --if queued >/dev/null || rc=$?
  if [ "$rc" = "$EX_TEMPFAIL" ]; then
    agent-queue set "$1" merged= >/dev/null; REAP_WATCH_BUSY=0
    logline "start: queue item $1 not started: its PR $(jq -r .pr <<<"$2") merged, and its close found a lock busy (exit 75, waited ${wait}s); it stays queued for the next pass"
    say "start: $1 not started: its PR $(jq -r .pr <<<"$2") merged but its close found a lock busy; it stays queued"; return 0
  fi
  [ "$rc" = 0 ] || { agent-queue set "$1" merged= >/dev/null; return 1; }
  logline "start: queue item $1 not started: its PR $(jq -r .pr <<<"$2") merged; closed done"
  say "start: $1 not started: its PR $(jq -r .pr <<<"$2") already merged; closed done"
  close_row "$1" || true
}

# job_runner <run> -> the runner name, the first word of a job item's run:.
job_runner() { local w; read -ra w <<<"$1"; printf '%s' "${w[0]:-}"; }

# job_ledger <runner> <since epoch> -> the outcome word of the first run of <runner> that started at or after <since> and
# has finished (NONE when it declared none), from the ledger agentctl writes; nothing while no such run has.
job_ledger() {
  local d
  d=$( . "$HOME/.local/lib/agent-proof.sh" 2>/dev/null && proof_state_dir) || return 0
  # bounded: one since-epoch, an empty one makes jq fail (no finished run) instead of matching every run
  jq -rn --arg n "$1" --argjson s "$2" \
    'first(inputs | select(.name == $n and (.started // 0) >= $s) | (.outcome // "") | if . == "" then "NONE" else . end)' \
    "$d/runs.jsonl" 2>/dev/null || :   # no ledger yet (jq exits 2) is no finished run
}

# job_unit_live <runner> -- the runner's unit is active, starting or stopping (its stop report still runs).
job_unit_live() {
  case "$(systemctl --user show -p ActiveState --value "agentctl@$1.service" 2>/dev/null)" in active | activating | reloading | deactivating) return 0 ;; *) return 1 ;; esac
}

# job_close <slug> <ok|failed> <note> -- close a job item with its words; the note is what a reader sees first.
job_close() {
  agent-queue set "$1" "note=$3" >/dev/null 2>&1
  agent-queue move "$1" done --status "$2" --if "${4:-running}" >/dev/null 2>&1 || return 1
  logline "reaped job ${5:-$1}: queue item $1 ${4:-running} -> done ($3)"
}

# start_job <item json> -- start one queued job item: rc 0 when it started or waits for the next pass (the reason said),
# the item closed failed when its run: can never start (no runner by that name, a runner a caller starts).
start_job() {
  local it=$1 slug run name conf out tags
  local -a w
  slug=$(jq -r .slug <<<"$it"); run=$(jq -r '.run // ""' <<<"$it")
  read -ra w <<<"$run"; name=${w[0]:-}
  conf="${AGENTCTL_CONF_DIR:-$HOME/.config/agentctl/agents}/$name.conf"
  if ! [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || [ ! -f "$conf" ]; then
    if [ "$DRY" = 1 ]; then say "would close job $slug failed: run: \"$run\" names no agentctl runner"; return 0; fi
    job_close "$slug" failed "run: \"$run\" names no agentctl runner ($conf is missing)" queued "$name"
    return 0
  fi
  if [ "$DRY" = 1 ]; then say "would start job $slug: agentctl start $name -- ${w[*]:1}"; return 0; fi
  # A runner mid-run is a wait, decided before the claim: a claimed item's ledger window opens at the claim, so it would
  # never see the run in flight, and each pass would flip it running and back (events, board marks).
  if job_unit_live "$name"; then say "job $slug: $name is running, so it stays queued"; return 0; fi
  # The claim is the one start: a second pass or a hand start finds it running and stops (--if queued). The move strips
  # its hold: tags (a requeue would hold it behind its own claim); a start that races a run puts them back.
  tags=$(jq -r '.tags // ""' <<<"$it")
  agent-queue move "$slug" running --if queued >/dev/null 2>&1 || { say "job $slug: no longer queued, another start took it"; return 0; }
  if out=$(agentctl start "$name" --no-block -- "${w[@]:1}" 2>&1); then
    logline "job $slug: agentctl start $name${w[1]:+ ${w[*]:1}} (no model session)"
    echo "started job $slug: $name"
    return 0
  fi
  # A runner already running, or holding an earlier start's arguments, is a wait: the item goes back, as it was.
  agent-queue move "$slug" queued --if running >/dev/null 2>&1
  [ -z "$tags" ] || agent-queue set "$slug" "tags=$tags" >/dev/null 2>&1
  say "job $slug: agentctl start $name did not start it, so it stays queued: ${out//$'\n'/ }"
  logline "job $slug: agentctl start $name refused, stays queued: ${out//$'\n'/ }"
  return 0
}

# start_jobs -- start every queued job item no hold stops, once a pass, before the gates that pace sessions. Held
# by the dispatch hold (agent-hold) as every start is.
start_jobs() {
  local it
  ! stage_held dispatch >/dev/null || return 0   # the dispatch stage's hold starts nothing
  agent-queue list --json --state queued 2>/dev/null | jq -c 'select(.hold == null and .mode == "job")' |
    while IFS= read -r it; do [ -z "$it" ] || start_job "$it"; done
  return 0
}

# item_live_why <item json> -> why the item is still live in a run of its own, rc 1 when it is not: a Claude process
# holds one of the conversations its `sessions:` lists (live_session_ids), or, for a run type reap watches by its
# process (codex), that run is live (process_run_live). A requeue drops `session:` but keeps `sessions:`, so a session
# that went idle on the item still reads here: shoudl-we-put-some-resilient-dif-p7 sat idle in agent-19 while a pass
# started agent-24 on it, which landed #3693 (2026-12-08, ar-8533). It reads this machine's processes only; an item
# that ran on a fleet worker is reap's to settle there (host_item_gone) before it is queued again.
item_live_why() {
  local sid ag lv
  sid=$(comm -12 <(jq -r '.sessions // "" | split(" ")[] | select(. != "")' <<<"$1" | sort -u) <(live_session_ids) | awk 'NR == 1')
  [ -z "$sid" ] || { echo "is still live in Claude conversation $sid"; return 0; }
  ag=$(jq -r '.agent // "claude"' <<<"$1")
  [ "$ag" != claude ] || return 1
  run_liveness "$ag" lv; [ "$lv" = process ] || return 1
  process_run_live "$(jq -r .slug <<<"$1")" "$ag" || return 1
  echo "is still live in its $ag run"
}

# resume_item -- cmd_start's --resume: sets its `item`. One writer per transcript, a second claude on a live conversation
# would also take its item; a resume works the item that lists its conversation, so a hand resume keeps AGENT_QUEUE_ITEM
# too, and a conversation that worked several items resumes the one updated last (ar-2676).
resume_item() {
  ! claude_pid_live "$resume" || { say "start: conversation $resume is still running; end it before resuming it"; return 1; }
  [ -n "$item" ] || item=$(agent-queue mine --sid "$resume" --newest 2>/dev/null) || item=''
}

# start_job_item <slug> <session flags> -- `start --item` on a job item, the hand path of start_jobs under the same holds. A
# job item runs an agentctl runner, no session: no lane pick, worktree or harness, so a flag that picks one is refused.
start_job_item() {
  local it st hold
  [ -z "${2:-}" ] || { say "start: $1 is a job item: --harness, --model, --host, --row and --session do not apply"; return 2; }
  it=$(agent-queue show "$1" --json 2>/dev/null) || { say "start: no queue item: $1"; return 2; }
  st=$(jq -r .state <<<"$it")
  [ "$st" = queued ] || { say "start: $1 is $st, not queued"; return 1; }
  hold=$(jq -r '.hold // empty' <<<"$it")
  [ -z "$hold" ] || { say "start: $1 waits on $hold; it starts once that clears"; return 7; }   # rc 7 as start_load_item
  DRY=${DRY:-0}
  start_job "$it"
}

# reap_jobs -- close each running job item whose runner has a finished run since the item started (job_ledger), by
# that run's outcome word; one with none past DISPATCH_REAP_GRACE and no live unit is closed failed (the run
# was skipped by a pause or the stop switch, or the unit failed before it wrote a record), never left running.
reap_jobs() {
  local it slug name started t word st
  while IFS= read -r it; do
    [ -n "$it" ] || continue
    slug=$(jq -r .slug <<<"$it"); name=$(job_runner "$(jq -r '.run // ""' <<<"$it")")
    started=$(jq -r '.started // ""' <<<"$it")
    # No start time is no window to read the ledger over (date -d "" is midnight): say so, leave the item.
    [ -n "$started" ] && t=$(date -d "$started" +%s 2>/dev/null) || { logline "reap: job $slug has no readable started time, left running"; continue; }
    word=$(job_ledger "$name" "$t")
    if [ -n "$word" ]; then
      case "$word" in WORKED | NOOP) st=ok ;; *) st=failed ;; esac
      job_close "$slug" "$st" "runner $name ended $word" running "$name"
    elif past_reap_grace "$started" && ! job_unit_live "$name"; then
      job_close "$slug" failed "runner $name left no run record $DISPATCH_REAP_GRACE s after the start: its start was skipped (a runners hold) or the unit failed; agentctl status $name" running "$name"
    fi
  done < <(agent-queue list --json --state active 2>/dev/null | jq -c 'select(.state == "running" and .mode == "job")')
  return 0
}

# lane_pick <slug> <harness> -> model-lane's verdict for a queued Claude item started with no --model,
# at DISPATCH_LANE_FLOOR; nothing when it is not queued, runs another harness, or model-lane fails.
# It classifies the item's headline, its board #size/ tag and its kind (item_kind), which make the
# task class a candidate is promoted for (model-lane score), never the whole task: the body carries
# the same dispatch boilerplate on every item, and its words would pick the lane. Not the item's
# weight either: agent-queue derives that from load (a Unity checkout or a plan is heavy), not size.
# Every start of an item comes through cmd_start (a pass, a hand start, a plan phase, an after: chain),
# so this is the one place an item's model is picked.
lane_pick() {
  local it size kind
  it=$(agent-queue show "$1" --json 2>/dev/null) || return 0
  [ "$(jq -r .state <<<"$it")" = queued ] && [ "${2:-$(jq -r '.agent // "claude"' <<<"$it")}" = claude ] || return 0
  [ -z "$(claude_pin "$it")" ] || return 0   # a pinned model is the human's or a canary's pick, as --model is
  size=$(item_size "$it"); kind=$(item_kind "$it")
  model-lane classify "$(item_headline "$it")" --floor "$DISPATCH_LANE_FLOOR" ${size:+--size "$size"} ${kind:+--kind "$kind"} 2>/dev/null |
    jq -ce 'select(.lane and .dispatch_model)' 2>/dev/null || true
}

# lane_log <slug> <task> <verdict json> <model ran> [harness] -- the started item's pick goes in model-lane's
# log, with the verdict's task class, and its run id on the item as lane_run, so the item's close reports
# the outcome (agent-queue move) and the lane, or a candidate promoted for the class, can demote on evidence. No verdict (model-lane failed) logs nothing:
# the item ran on opus, and a broken router never blocks a start.
lane_log() {
  local id cls
  [ -n "$3" ] || return 0
  cls=$(jq -r '.class // empty' <<<"$3")
  id=$(model-lane log --item "$1" --task "$2" --lane "$(jq -r .lane <<<"$3")" --by "$(jq -r '.by // "rule"' <<<"$3")" \
    --picked "$(jq -r '.model // .dispatch_model' <<<"$3")" --ran "$4" ${5:+--harness "$5"} ${cls:+--class "$cls"} 2>/dev/null) && [ -n "$id" ] ||
    { logline "model-lane log failed for queue item $1; it runs unrated"; return 0; }
  agent-queue set "$1" "lane_run=$id" >/dev/null || logline "could not stamp lane_run=$id on queue item $1"
}

# eval_log <slug> <task> <harness> <model> -- a gateway run logs under lane eval: the human picked the
# pairing, and an experiment must not count against the lane that shares its model.
eval_log() {
  local id
  id=$(model-lane log --item "$1" --task "$2" --lane eval --by human --harness "$3" --picked "$4" --ran "$4" 2>/dev/null) && [ -n "$id" ] ||
    { logline "model-lane log failed for queue item $1; it runs unrated"; return 0; }
  agent-queue set "$1" "lane_run=$id" >/dev/null || logline "could not stamp lane_run=$id on queue item $1"
}

# row_restart <project> <started row line> [repeat] -> "<id> <status>" when the row's own item (slug <id>, as promote
# files it) closed cancelled or failed and no live item works the row: cmd_start then files a fresh item
# under <id>, and the session's AGENT_QUEUE_ITEM names that open item. A repeat start (cmd_promote
# --restart: triage's retry of a red) also takes an item that closed ok with no PR, new work under its
# slug (ar-4654: such a red row sat started with no owner until the orphan pass's 72h). Else rc 1 with
# why, naming the item: a live one is the start to make, an ok one with a PR is the orphan pass's to close
# on its merge (land_orphan), an ok one without a repeat cannot be added again. A row with no id or no
# item was started by hand, and the refusal stays promote's own. A queue that cannot be read refuses:
# read as empty, it would file a second item beside a live one.
row_restart() {
  local id it st active live
  [[ "$2" == *'<!--'* ]] || return 1
  id=$(grep -m 1 -oE 'id:[A-Za-z0-9_.-]+' <<<"${2#*<!--}"); id=${id%%$'\n'*}; id=${id#id:}
  [ -n "$id" ] || return 1
  it=$(agent-queue show "$id" --json 2>/dev/null) || return 1
  st=$(jq -r '.state + (if (.status // "") != "" then " " + .status else "" end)' <<<"$it")
  active=$(agent-queue list --json --state active 2>/dev/null) ||
    { echo "row $id is started and its queue item $id is $st, but the queue could not be read to see what works the row"; return 1; }
  live=$(jq -r --arg r "$1:$id" --arg s "$id" 'select(.row == $r and .slug != $s) | .slug' <<<"$active" | paste -sd' ')
  [ -z "$live" ] || { echo "row $id is started, its queue item $id is $st, and queue item $live works it: fleet-dispatch start --item $live"; return 1; }
  case "$st" in
    "done cancelled" | "done failed") echo "$id ${st#done }" ;;
    "done ok") [ -n "${3-}" ] && [ -z "$(jq -r '.pr // empty' <<<"$it")" ] && echo "$id ok" ||
      { echo "row $id is started and its queue item $id is $st, so no fresh item is filed"; return 1; } ;;
    *) echo "row $id is started and its queue item $id is $st, so no fresh item is filed"; return 1 ;;
  esac
}
