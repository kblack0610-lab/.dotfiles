# shellcheck shell=bash
# fleet-dispatch lib/adopt.sh: Owns parked and stranded PRs: CI reruns, regate waits, PR waits, owner items for stranded PRs and second-agent reviews (adopt-prs, validate).
# Function definitions only; the entry point sources it (docs/architecture.md "Fleet code").

# cmd_validate <slug> --pr <owner>/<repo>#<N> --head <sha> --why <text> [--forgejo <host/owner/repo>] [--partial]: agent-land's hand-off of a
# landing that needs a second agent (validate_gate: critical, gate-change or a tier-3 sample). It files
# validate_item_slug's name (pr-slug.sh), a second agent's review of that head, whose session posts its verdict as
# the `review` commit status by agent-land --verdict, which lands the PR on a pass. It is `after:` the author
# item and records that PR (--pr, its review_pr:), so while the PR is open its worktree is cut from the PR's head
# in the PR's repo (hold_for, stack_base), even once the author closed on another PR. From
# auto:validate, so admission never holds it. One already filed for the head is left as it is. --partial is a PR of a
# split item (another open PR names the item): the brief's agent-land lands it with --partial (validate_task).
cmd_validate() {
  local slug="${1:?validate: needs a slug}" ref='' head='' why='' fj='' part='' vslug it out rc=0
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --pr) ref=${2:-} ;;
      --head) head=${2:-} ;;
      --why) why=${2:-} ;;
      --forgejo) fj=${2:-} ;;
      --partial) part=partial; shift; continue ;;
      *) say "validate: unknown argument: $1"; return 2 ;;
    esac
    shift 2 || { say "validate: $1 needs a value"; return 2; }
  done
  [[ "$ref" =~ ^[^/]+/[^/#]+#[0-9]+$ && "$head" =~ ^[0-9a-f]{8,40}$ ]] && [ -n "$why" ] ||
    { say "validate: needs --pr <owner>/<repo>#<N>, --head <sha> and --why <text>"; return 2; }
  it=$(agent-queue show "$slug" --json 2>/dev/null) && [ -n "$it" ] || { say "validate: no queue item $slug"; return 1; }
  vslug=$(validate_item_slug "$slug" "$head")
  # A live one is filed already; one closed with no verdict (its session died) is filed again.
  [[ ! "$(item_state "$vslug")" =~ ^(queued|running|waiting|review)$ ]] || { say "validate: $vslug is filed already"; return 0; }
  out=$(validate_task "$vslug" "$slug" "$ref" "$head" "$why" "$fj" "$part" | AGENT_QUEUE_START=0 agent-queue add \
    --project "$(jq -r .project <<<"$it")" --slug "$vslug" --after "$slug" --pr "$ref" --priority high --tags validate --from auto:validate \
    --title "check(validate): $slug, ${ref##*/}" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || { say "validate: could not queue $vslug: ${out##*$'\n'}"; return 1; }
  logline "queued $vslug: $ref needs a second agent ($why)"
  say "validate: queued $vslug"
}

# infra_rerun <slug> <item json> <head> <red runs> -- own_parked_pr's one rerun of a head whose red the
# runners caused (INFRA): `gh run rerun --failed` on each red run, stamped `rerun_tries: 1 <head>` first, so
# a failed write never reruns twice. It takes no session. Returns 1, rerunning
# nothing, when this head was rerun already or no run is named; a rerun gh refuses is logged and returns 1
# too. Either way the red goes the FAIL way.
infra_rerun() {
  local pr project dir r ran=''
  [ "${4:--}" != - ] && [ "$(jq -r '.rerun_tries // "" | split(" ")[1] // ""' <<<"$2")" != "$3" ] || return 1
  IFS=$'\x1f' read -r pr project < <(jq -r '[(.pr // "" | split(" ")[0]), .project // ""] | join("\u001f")' <<<"$2")
  agent-queue set "$1" "rerun_tries=1 $3" >/dev/null || return 1
  [[ "$pr" == */*#* ]] || dir=$(project_repo_path "$project") || return 1
  for r in ${4//,/ }; do
    if [[ "$pr" == */*#* ]]; then gh run rerun "$r" --failed -R "${pr%#*}" >/dev/null 2>&1
    else (cd "$dir" && gh run rerun "$r" --failed >/dev/null 2>&1); fi && { ran+=" $r"; continue; }
    logline "queue item $1: gh run rerun $r --failed refused for PR $pr"
  done
  [ -n "$ran" ] || return 1
  agent-queue set "$1" "note=PR $pr red at ${3:0:12} only on jobs the runners cut (cancelled, timed out, no step run or no test image served); reran run${ran} once" >/dev/null
  logline "queue item $1: PR $pr red at ${3:0:12} only on jobs the runners cut, reran run${ran} (once per head)"
  dispatch_event rerun "$project" "PR red on runner timeouts only: reran its failed jobs once" --item "$1" --pr "$pr" --sha "$3"
  echo "rerun queue item $1 (PR $pr red at ${3:0:12} on runner timeouts, run${ran})"
}

# unstarted_cut <slug> <item json> <head> <red jobs> -- own_parked_pr's second read of a FAIL: true when CI_JQ
# infra reads the PR's checks as the runners' once each failed job carries its step count and pull
# verdict (pr-ci.sh pr_ci_steps). A job GitHub failed having run no step lost its runner before it
# began, and the rollup has no steps, so it read as a code red and spent a fix-ci try (ar-8164); so did
# a job whose only failure was the test image the registry did not serve (PR 5268 run 48233639630,
# ar-8724). Read only while some red is a job and this head's one
# rerun (infra_rerun) is left, and once per head and set of red jobs: a read that finds a code red is stamped
# `steps_read: <head> <jobs>`, so an escalated or re-gate red parked here costs no read each pass. A pr: of
# several PRs, a read that fails, or one whose head is no longer <head> (a push since reap read it) is no
# verdict (1, nothing stamped) and the red counts as before.
unstarted_cut() {
  local pr project dir repo rc json
  [ "${4:--}" != - ] && [ "$(jq -r '.rerun_tries // "" | split(" ")[1] // ""' <<<"$2")" != "$3" ] &&
    [ "$(jq -r '.steps_read // ""' <<<"$2")" != "$3 $4" ] || return 1
  IFS=$'\x1f' read -r pr project < <(jq -r '[.pr // "", .project // ""] | join("\u001f")' <<<"$2")
  [ -n "$pr" ] && [[ "$pr" != *" "* ]] || return 1
  if [[ "$pr" == */*#* ]]; then repo=${pr%#*} dir=$(so_pr_dir "$pr" "$project")
  else repo='{owner}/{repo}' dir=$(project_repo_path "$project") || return 1; fi
  json=$(so_pr_view "$pr" "$dir" headRefOid,statusCheckRollup . 2>/dev/null) &&
    jq -e --arg h "$3" '.headRefOid == $h' <<<"$json" >/dev/null 2>&1 || return 1
  # jq -e: 0 infra, 1 a code red, 4 or 5 when pr_ci_steps printed nothing (gh could not read a job).
  printf '%s\n' "$json" | (cd "${dir:-.}" && pr_ci_steps "$repo") | jq -e "$CI_JQ"' infra' >/dev/null 2>&1
  rc=$?
  [ "$rc" != 0 ] || return 0
  [ "$rc" != 1 ] || agent-queue set "$1" "steps_read=$3 $4" >/dev/null
  return 1
}

# regate_wait <slug> <item json> <head> <red jobs> -- whether own_parked_pr leaves a red PR to its merge
# gate: true while every red job is the gate's own re-gate (pr-ci.sh pr_ci_regate) and the wait, stamped
# `regate_wait: <head> <epoch> <jobs>` at its first sight, is younger than DISPATCH_REGATE_HOURS. A
# re-gate red says main moved under a green gate, which only the gate's next run clears (train.py conduct
# re-gates a stale green); a fix-ci try finds nothing to fix and pushes a merge of main (21 of the last
# 40 playground heads given a try were that red, #3227 spent 7; 2026-11-29, ar-6427). The stamp holds the
# verdict, `-` for a code red, so the annotations are read once per head and set of red jobs; a re-gate
# red again at the same head (the gate ran and main had moved again) keeps its first epoch. Past the wait
# (a member the train dropped, which it never re-gates) the red reads FAIL and the fix-ci try counts.
regate_wait() {
  local h t j pr project dir rc now
  # A pr: of several PRs: its red jobs are the picked PR's (item_pr_state), whose repo the line does not say.
  [ -n "$PR_CI_REGATE" ] && [ "${4:--}" != - ] && [[ "$(jq -r '.pr // ""' <<<"$2")" != *" "* ]] || return 1
  read -r h t j < <(jq -r '.regate_wait // ""' <<<"$2")
  now=$(date +%s)
  if [ "$h" != "$3" ] || [ "$j" != "$4" ]; then
    IFS=$'\x1f' read -r pr project < <(jq -r '[(.pr // "" | split(" ")[0]), .project // ""] | join("\u001f")' <<<"$2")
    if [[ "$pr" == */*#* ]]; then pr_ci_regate "${pr%#*}" "$4"
    elif dir=$(project_repo_path "$project"); then (cd "$dir" && pr_ci_regate '{owner}/{repo}' "$4")
    else (exit 2); fi
    rc=$?
    # A read that failed (gh, or no checkout to read from) is no verdict: nothing is stamped, and this
    # pass counts the red as before, so an API that stays down costs the tries it did before ar-6427.
    [ "$rc" != 2 ] || return 1
    if [ "$rc" = 0 ]; then
      [ "$h" = "$3" ] && [[ "$t" =~ ^[0-9]+$ ]] || t=$now
    else t=-; fi
    agent-queue set "$1" "regate_wait=$3 $t $4" >/dev/null || return 1
    [ "$t" != - ] || return 1
    [ "$h" = "$3" ] || {
      agent-queue set "$1" "note=PR $pr waits on the merge gate's re-gate at ${3:0:12}: red only on main moving under its green gate; fix-ci takes it after ${DISPATCH_REGATE_HOURS}h" >/dev/null
      logline "queue item $1: PR $pr red at ${3:0:12} only on the merge gate's re-gate, left to the gate for ${DISPATCH_REGATE_HOURS}h"
    }
  fi
  [[ "$t" =~ ^[0-9]+$ ]] && [ $((now - t)) -lt $((DISPATCH_REGATE_HOURS * 3600)) ]
}

# pr_twin_owner <slug> <item json> -> the other live queue item that owns this one's PR: one queued, running
# or waiting that names any PR of this item's pr: (in its pr: or open_pr:), else the item in review queued
# first (slug order on a tie). Prints nothing when this item is the owner. `add --pr` refuses a twin
# (agent-queue add_owners, src/queue/addcheck.rs), but `set pr=` never does, so two items can park on one PR: ucp-486 and
# ucp-486-finish-landing both named #2127 and each got an owner (2026-11-29, ar-6427). A validate item
# reviews a PR it does not own (live_owner pr), and a bare pr: names no repo to match.
pr_twin_owner() {
  local refs
  refs=$(jq -c '[.pr // "" | ascii_downcase | split(" ")[] | select(test("^[^/ ]+/[^/ ]+#[0-9]+$"))]' <<<"$2")
  [ "$refs" != '[]' ] || return 0
  agent-queue list --json 2>/dev/null | jq -rs --arg s "$1" --slurpfile refs <(printf '%s\n' "$refs") --arg q "$(jq -r '.queued // ""' <<<"$2")" '
    def words: [(.pr // ""), (.open_pr // "") | ascii_downcase | split(" ")[] | select(. != "")];
    [.[] | select(.slug != $s and ((" " + (.tags // "") + " ") | contains(" validate ") | not))
      | select(any(words[]; . as $w | $refs[0] | any(. == $w)))] as $on
    | (($on | map(select(.state | test("^(queued|running|waiting)$"))) | first)
       // ($on | map(select(.state == "review" and [(.queued // ""), .slug] < [$q, $s])) | sort_by([(.queued // ""), .slug]) | first))
    | .slug // empty'
}

# fix_human_escalated <stamp> <owner> <head> -- whether the `fix_human: <head> <owner>...` stamp (own_parked_pr
# writes it when an owner's tries are spent) quiets <owner> (fix or land) at PR head <head>. Prints the
# owners it names at that head, none when it is for another head (a push starts the count again). A stamp
# from before it named its owners (the head alone) was a fix-ci row: every live one was, 2026-11-17. The
# case table is tests/fixtures/fix-human-stamp.tsv, which hub-core's queue::fix_human_escalated reads too.
fix_human_escalated() {
  local h o
  read -r h o <<<"$1"
  [ -n "$h" ] && [ "$h" = "$3" ] || return 1
  echo "${o:-fix}"
  case " ${o:-fix} " in *" $2 "*) return 0 ;; esac
  return 1
}

# human_merges_pr <item json> <owner> <color> -- rc 0 when own_parked_pr gives the PR no lander: a green one stamped
# pr_owner human (a `legal-pr` item's start stamps it), or any one of a `legal-pr` item (a privacy or terms draft, which the human
# approves before it merges, ask VrW5JU): its pr_owner reads fix after a fix-ci run, so the stamp alone would let a
# lander merge it, green or in conflict. A red one still gets fix-ci, which merges nothing.
human_merges_pr() {
  { [ "$3" = green ] && [ "$(jq -r '.pr_owner // ""' <<<"$1")" = human ]; } ||
    { [ "$2" = land ] && jq -e '(" " + (.tags // "") + " ") | contains(" legal-pr ")' <<<"$1" >/dev/null; }
}

# stack_held <slug> <item json> <color> -- own_parked_pr's lander waits: the item is after: a live item
# (queued, running, waiting, review), and agent-land's stack_gate exits 4 until that item closes ok, so a
# lander now spends a try for nothing. Its session wound down on that exit 4; the first pass after the
# after: item closes ok starts the lander. Says it once on the item's note. Fails when no after: item is live.
stack_held() {
  local a on='' note
  for a in $(jq -r '.after // ""' <<<"$2"); do
    [[ ! "$(item_state "$a")" =~ ^(queued|running|waiting|review)$ ]] || { on=$a; break; }
  done
  [ -n "$on" ] || return 1
  note="PR $(jq -r '.pr // ""' <<<"$2") $3, stacked: its lander starts once $on closes ok"
  [ "$(jq -r '.note // ""' <<<"$2")" = "$note" ] || { agent-queue set "$1" "note=$note" >/dev/null; logline "queue item $1: $note"; }
  return 0
}

# stamp_workflow_scope <item json> <pr> <array name> -- appends tags=<the item's tags and needs:workflow-scope> to that array, when its GitHub PR changes
# .github/workflows and the tag is not there yet (workflow_scope_item places it on a host whose gh token holds
# the scope); nothing otherwise. <pr> is "<owner>/<repo>#<n>" or a number of the item's own project repo. The list is
# so_gh_pr_files (the files API, a too-big diff read from the project's checkout), one gh call a requeue, never a
# pass; a list it cannot read, or an item it has no tags of (adopt-prs read none), stamps nothing and says so in the log.
stamp_workflow_scope() {
  local pr=$2 n=${2##*#} repo dir files
  local -n into=$3
  workflow_scope_item "$1" && return 0
  [ -z "$(pr_fj "$1" "$pr")" ] || return 0
  jq -e '.slug // empty' >/dev/null 2>&1 <<<"$1" || { logline "stamp_workflow_scope: no item read for PR $pr, so needs:workflow-scope is not stamped"; return 0; }
  dir=$(so_pr_dir "$pr" "$(jq -r '.project // ""' <<<"$1")" 2>/dev/null) || dir=''
  if [[ "$pr" == */*#* ]]; then repo=${pr%#*}
  else repo=$(url_repo "$(git -C "${dir:-/nonexistent}" remote get-url origin 2>/dev/null)"); fi
  [[ "$repo" == */* ]] || { logline "stamp_workflow_scope: PR $pr names no repo here, so needs:workflow-scope is not stamped"; return 0; }
  files=$(so_gh_pr_files "$repo" "$n" "$dir" "$(so_repo_remote "$dir" "$repo")") ||
    { logline "stamp_workflow_scope: the files of PR $pr could not be read (${files##*$'\n'}), so needs:workflow-scope is not stamped"; return 0; }
  grep -q '^\.github/workflows/' <<<"$files" || return 0
  into+=("tags=$(jq -r '[(.tags // "" | select(. != "")), "needs:workflow-scope"] | join(" ")' <<<"$1")")
}

# set_with_stamp <slug> <key=value>... -- agent-queue set, with a tags= entry (stamp_workflow_scope's) written apart, after the rest:
# set re-validates every tag the item already carries, so a stale ask: tag (its ask cancelled, or the record gone) refuses a tags=
# write, and when it rode in the same set it took the requeue or the adoption with it, unlogged (ar-9056). The other keys go first and
# fail as before (agent-queue's own error on stderr, rc 1); a refused tags= is logged with that error, and the item then lacks
# needs:workflow-scope. agent-queue has no add-one-tag form that skips the re-validation, and its tag validation is not this layer's to change.
set_with_stamp() {
  local slug=$1 a err rest=() stamp=''
  shift
  for a in "$@"; do if [[ "$a" == tags=* ]]; then stamp=$a; else rest+=("$a"); fi; done
  agent-queue set "$slug" "${rest[@]}" >/dev/null || return 1
  [ -n "$stamp" ] || return 0
  err=$(agent-queue set "$slug" "$stamp" 2>&1 >/dev/null) ||
    logline "queue item $slug: agent-queue set refused its tags (${err##*$'\n'}), so needs:workflow-scope is not stamped; the rest is written"
  return 0
}

# pr_open_at_filing <slug> <item json> <head> -- rc 0 when gh, asked live now, still reads the item's PR open at <head>. A PR can
# merge between the pass's read of it and the escalation's filing: #5147 merged at 09:26:17Z and its row was filed at 09:30:37Z
# (ar-8797). A PR no longer open at this head, or one gh cannot read, files nothing: the next pass settles the merge or
# the push, and a row filed on a guess is the fault.
pr_open_at_filing() {
  local live lstate lhead
  live=$(item_pr_state "$1" "$2" 2>/dev/null) || live=''
  read -r lstate _ lhead _ <<<"$live"
  [ "$lstate" = OPEN ] && [ -n "${lhead#-}" ] && [ "${lhead#-}" = "${3#-}" ] && return 0
  logline "queue item $1: PR read ${lstate:-unreadable} at ${lhead:0:12} just before its escalation, not filed (the pass read it OPEN at ${3:0:12})"
  return 1
}

# own_parked_pr <slug> <session> <item json> <head oid> <ci> [mergeable] [red runs] [red jobs] -- a review item whose session is gone
# gets an owner once its PR checks finish, since nothing else restarts a parked PR. Red (ci FAIL): a
# fix-ci session (16 of 20 parked PRs were red on 2026-11-09). Green (ci PASS): a lander that lands
# or closes it (land_brief), since a headless tier-3 run is --pr-only and fix-ci moves its
# item back here without merging: 26 sat in review on 2026-11-12, 11 of them green. In conflict with
# its base (CONFLICTING), whatever its checks read: the lander too, told to merge the base in first,
# since GitHub runs no pull_request checks on a PR it cannot merge, so it would wait with no owner
# (ar-3741: a stalled session's window closes onto its PR). It goes back to
# queued/ (--if review) as a oneshot stamped `<fix|land>_tries: <n> <head>[ conflict]` and `pr_owner`, which
# item_brief reads, and the next pass starts it behind every gate a queued item waits on (agent-hold,
# the weekly pace, load, the run gate). DISPATCH_FIX_TRIES tries of each, then one agent row tagged
# #red #escalate (file_row escalate: fix-red's root-cause pass, not a third try of the same brief; no
# human-sheet row and no page since ar-4765, unless the agent board's valve refuses the row (ar-8163),
# and fleet-triage triage queues one final item if that does not
# hold, and asks the human only for a step that item names as theirs), stamped `fix_human: <head> <owner>...` (the name kept: hub-core reads it); a head that
# moves after that row (a push) starts the count again. The stamp quiets only the owners it
# names, so a head whose fix-ci row was escalated and that later reads green still gets a lander,
# and the reverse (#2182 sat in review green with nobody on it). A lander that asks the human is held
# on its ask by settle_item before this runs. A session reap cannot witness (`unrecorded`, a cloud run)
# is never read as gone here. A red that is only the merge gate's re-gate waits on the gate (regate_wait),
# and an item that another live item outranks on the same PR (pr_twin_owner) gets no owner. A green or
# conflicting PR whose item is after: a live item gets no lander until that item closes ok (ar-5878: a
# stacked chain's sessions waited in place on agent-land's exit 4 for 13h, since winding down spent a land try).
# The escalation row is filed only when pr_open_at_filing's live gh read still finds the PR open at that head.
own_parked_pr() {
  local slug=$1 it=$3 head=$4 owner verb color cause tries human howners esc pr project note where twin why='' clear=()
  # INFRA (PR_STATE_JQ, or a FAIL of jobs that ran no step or stopped at the image pull, unstarted_cut):
  # the runners' red, where fix-ci finds nothing to fix (2026-11-25: #3516, #3538 and #3576 spent two
  # tries each, every job cancelled at ~617s). Its failed jobs are rerun once per head (infra_rerun); a
  # head already rerun reads FAIL, so a job the code hangs still reaches fix-ci.
  if [ "$5" = INFRA ] || { [ "$5" = FAIL ] && [ "$2" != unrecorded ] && unstarted_cut "$slug" "$it" "$head" "${8:--}"; }; then
    [ "$2" = unrecorded ] || ! infra_rerun "$slug" "$it" "$head" "${7:--}" || return 0
    set -- "$1" "$2" "$3" "$4" FAIL "${6:-}" "${7:-}" "${8:-}"
  fi
  # cause: the requeue's cause on the run's outcome (MOVE_CAUSES): a green PR's lander merges the run's
  # diff unchanged, so that run is filed unrated (land); a red or conflicting PR rates as redo.
  case "${6:-}:$5" in
  CONFLICTING:*) owner=land verb=land color='in conflict with its base' why=' conflict' cause=conflict ;;
  *:FAIL) owner=fix verb=fix-ci color=red cause=fix-ci ;;
  *:PASS) owner=land verb=land color=green cause=land ;;
  *) return 0 ;;
  esac
  # A green PR whose workflow change is a secret, permission or gate-guard edit is the human's to merge (agent-land workflow_gate stamps
  # pr_owner: human); a red one still gets fix-ci and a conflicting one a lander, whose landing merges
  # the base in and parks it here again.
  ! human_merges_pr "$it" "$owner" "$color" || return 0
  # A green critical PR waiting on its validate item has a lander: that item's session (agent-land validate_gate).
  [ "$color" != green ] || [ -z "$(live_validate "$slug" "$it")" ] || return 0
  [ -n "$head" ] && [ "$2" != unrecorded ] && { [ "$owner" != land ] || ! stack_held "$slug" "$it" "$color"; } || return 0
  [ "$cause" != fix-ci ] || ! regate_wait "$slug" "$it" "$head" "${8:--}" || return 0
  IFS=$'\x1f' read -r tries human pr project note < <(jq -r --arg f "${owner}_tries" '[.[$f] // "", .fix_human // "", .pr, .project // "", .note // ""] | join("\u001f")' <<<"$it")
  tries=${tries%% *}
  [[ "$tries" =~ ^[0-9]+$ ]] || tries=0
  # Owners printed: the stamp is for this head, whether or not it names $owner; none: no stamp, or another head's.
  howners=$(fix_human_escalated "$human" "$owner" "$head") && esc=1 || esc=''
  if [ -n "$howners" ]; then
    [ -z "$esc" ] || [ "$tries" -lt "$DISPATCH_FIX_TRIES" ] || return 0
    # A head-only stamp goes back written out in full, so the item names its owners.
    clear=("fix_human=$head $howners")
  elif [ -n "$human" ]; then tries=0 howners='' clear=(fix_human= fix_tries= land_tries=)
  fi
  # One owner per PR: an item another live item outranks on this PR stays in review, said once.
  twin=$(pr_twin_owner "$slug" "$it")
  if [ -n "$twin" ]; then
    [ "$note" = "PR $pr is worked by queue item $twin" ] || {
      agent-queue set "$slug" "note=PR $pr is worked by queue item $twin" >/dev/null
      logline "queue item $slug: PR $pr $color at ${head:0:12}, left to queue item $twin, which owns it"
    }
    return 0
  fi
  if [ "$tries" -lt "$DISPATCH_FIX_TRIES" ]; then
    # A tier-3 lander runs on claude: the Review line agent-land asks for comes from /code-review high,
    # which a headless harness cannot run (the reason its first run was --pr-only).
    [ "$owner" != land ] || [ "$(item_tier "$it")" != 3 ] || clear+=(agent=claude); stamp_workflow_scope "$it" "$pr" clear
    set_with_stamp "$slug" "${owner}_tries=$((tries + 1)) $head$why" "pr_owner=$owner" mode=oneshot "${clear[@]}" \
      "note=PR $pr $color at ${head:0:12}; $verb try $((tries + 1)) of $DISPATCH_FIX_TRIES" >/dev/null || return 0
    agent-queue move "$slug" queued --cause "$cause" --if review >/dev/null || return 0
    logline "reaped $2: queue item $slug requeued for $verb, PR $pr $color at ${head:0:12} (try $((tries + 1)) of $DISPATCH_FIX_TRIES)"
    dispatch_event requeued "$project" "PR $color with nobody on it: $verb try $((tries + 1))" --item "$slug" --pr "$pr" --sha "$head"
    echo "$verb queue item $slug (PR $pr $color at ${head:0:12}, try $((tries + 1)) of $DISPATCH_FIX_TRIES)"
    return 0
  fi
  # The agent row (file_row): pr_open_at_filing's live read comes first, then the stamp, so a failed write never files the row twice; a
  # board that refuses the row is said on stderr (file_row) and in the item's note, and the stamp goes
  # back to what it was, so the next pass files it again.
  pr_open_at_filing "$slug" "$it" "$head" && agent-queue set "$slug" "fix_human=$head${howners:+ $howners} $owner" >/dev/null || return 0
  local title="fix(ci): PR $pr is $color at ${head:0:12} after $tries fix-ci tries; fix it"
  [ "$owner" = fix ] || title="chore(review): PR $pr is $color at ${head:0:12} after $tries land tries; land it"
  where=$(file_row escalate "$it" "$title or close it (queue item $slug) #red #escalate #size/s")
  agent-queue set "$slug" "note=PR $pr $color at ${head:0:12} after $tries $verb tries; $where" >/dev/null
  case "$where" in "not filed"*) agent-queue set "$slug" "fix_human=$human" >/dev/null ;; esac
  logline "queue item $slug: PR $pr $color at ${head:0:12} after $tries $verb tries, $where"
  echo "agent row for queue item $slug (PR $pr $color after $tries $verb tries, $where)"
}

# adopt_due -- the stranded-PR watch reads TRIP and has probed since the last adoption ($DIR/adopt-prs).
# A session that ends without landing its PR emits nothing, so the watch's probe is the one signal, and
# one adoption a probe keeps this to the watch's cadence with no timer of its own.
adopt_due() {
  local w="$ADOPT_WATCH_DIR/$ADOPT_WATCH"
  [ "$(cat "$w.state" 2>/dev/null)" = TRIP ] && [ "$w.lastrun" -nt "$DIR/adopt-prs" ]
}

# adopt_task <ref> <title> -> the task of an item cmd_adopt_prs files: what land_brief and fix_ci_brief
# say, in one line, for the row it files and for a start that reads it before its stamps are set.
adopt_task() {
  printf 'chore(review): land or close stranded PR %s\n\n' "$1"
  printf 'PR %s (%s) sat idle past a day with no queue item, and its session has ended. Land it (fix-ci on a red or a conflict, then agent-land), or close it with a one-line comment naming what superseded it. Never close one whose branch holds work not on its base.\n' "$1" "$2"
}

# cmd_adopt_prs [--dry-run] -- give each stranded PR that no queue item names the owner own_parked_pr
# gives a parked one: a queued oneshot item stamped pr:, pr_owner and `<owner>_tries: 1 <head>[ conflict]`,
# so item_brief hands its session land_brief (green, or in conflict with its base) or fix_ci_brief (red),
# and once that session parks it in review/, own_parked_pr's tries and escalation carry it. On 2026-11-28
# 34 of the 43 stranded PRs had no item, and only a red session working the whole pile by hand ever
# owned one, so the pile grew back after each (ar-4011). GitHub PRs only, since
# both briefs read and land through gh. A PR whose item (pr-<owner>-<repo>-<N>) exists in any state has had
# its owner: it stays on the watch for a red session, never adopted twice.
cmd_adopt_prs() {
  local dry='' prs ref url checks mergeable title repo project slug owner why head it out rc as=()
  case "$*" in
  '') ;;
  --dry-run) dry=1 ;;
  *) say "usage: fleet-dispatch adopt-prs [--dry-run]"; return 2 ;;
  esac
  # Before the read, so a read that fails waits for the next probe too, never every pass.
  [ -n "$dry" ] || { mkdir -p "$DIR" && touch "$DIR/adopt-prs"; }
  prs=$(fleet-bench prs --json 2>/dev/null | jq -r '.prs[] | select(.class == "stranded" and .owner == null)
      | [.ref, .url // "", .checks // "", .mergeable // "", (.title // "" | gsub("[\r\n\u001f]+"; " "))] | join("\u001f")') ||
    { say "adopt-prs: fleet-bench prs could not be read, so no PR was adopted"; return 1; }
  while IFS=$'\x1f' read -r ref url checks mergeable title; do
    [ -n "$ref" ] || continue
    [[ "$url" == https://github.com/* ]] || continue
    # The same choice as own_parked_pr: a conflict needs its base merged in first, whatever its checks read.
    why=''
    case "$mergeable:$checks" in
    CONFLICTING:*) owner=land why=' conflict' ;;
    *:FAILURE | *:ERROR) owner=fix ;;
    *:SUCCESS) owner=land ;;
    *) continue ;;   # checks still running or none: nothing to own yet
    esac
    repo=${ref%#*}
    project=$(project_of_repos_json "${repo#*/}" 2>/dev/null | jq -r '.[]' 2>/dev/null)
    # The resolver hands back the bare name when no project claims it: a project with no checkout here has no session to own it.
    [ -n "$project" ] && [ -n "$(project_repo_path "$project")" ] || { logline "adopt-prs: PR $ref is stranded, but no project here maps its repo"; continue; }
    # An off project gets no session from a probe either: its PR waits for the human or the project's return. A
    # backfill project's PR is adopted (BACKFILL_OPEN): its work already started, and only new rows wait.
    [ -z "$(BACKFILL_OPEN=1 off_project "$project")" ] || { logline "adopt-prs: PR $ref is stranded, but $(off_project "$project")"; continue; }
    slug=$(pr_item_slug "$repo" "${ref##*#}"); [ -z "$(item_state "$slug")" ] || continue
    if [ -n "$dry" ]; then
      echo "would adopt $ref as $slug (${owner/fix/fix-ci}$why)"; continue
    fi
    head=$(gh pr view "${ref##*#}" -R "$repo" --json headRefOid -q .headRefOid 2>/dev/null) && [ -n "$head" ] ||
      { logline "adopt-prs: PR $ref is stranded, but gh did not read its head; the next probe tries again"; continue; }
    rc=0
    out=$(adopt_task "$ref" "$title" | AGENT_QUEUE_START=0 agent-queue add \
      --project "$project" --slug "$slug" --tags adopt --from auto:adopt 2>&1) || rc=$?
    # A refusal (5 a board-only add, 6 a board refusal) is this PR's alone: the next PR is still tried.
    [ "$rc" -eq 0 ] || { say "adopt-prs: could not queue $slug for $ref: ${out##*$'\n'}"; continue; }
    it=$(agent-queue show "$slug" --json 2>/dev/null) || it='{}'
    # A tier-3 lander runs on claude, as own_parked_pr's does: agent-land asks it for /code-review high.
    as=()
    [ "$owner" != land ] || [ "$(item_tier "$it")" != 3 ] || as=(agent=claude)
    stamp_workflow_scope "$it" "$ref" as
    AQ_PR_PROVEN=1 set_with_stamp "$slug" "pr=$ref" "pr_owner=$owner" "${owner}_tries=1 $head$why" mode=oneshot "${as[@]}" \
      "note=PR $ref stranded with no item; ${owner/fix/fix-ci} try 1 of $DISPATCH_FIX_TRIES" >/dev/null ||
      { say "adopt-prs: queued $slug but could not stamp its PR $ref, so it is cancelled"
        agent-queue move "$slug" done --status cancelled --why "adopt-prs could not stamp its PR $ref" >/dev/null; continue; }
    logline "adopt-prs: queued $slug to ${owner/fix/fix-ci} stranded PR $ref"
    dispatch_event requeued "$project" "stranded PR with no item: ${owner/fix/fix-ci} try 1" --item "$slug" --pr "$ref" --sha "$head"
    echo "adopted $ref as $slug (${owner/fix/fix-ci})"
  done <<<"$prs"
}

# pr_event <ledger> -> what the PR of a why=pr ledger (its pr=<owner>/<repo>#<N>) did, read from the PR store
# (schedules-sync prs): merged, closed (without a merge), red (open, every run on its head finished and one
# failed: --checks FAIL) or wait (open with checks pending, passing or none, or a store that cannot say, which
# the next pass reads again). The open list alone is asked for checks: --checks joins every listed PR's head.
pr_event() {
  local pr repo n st
  pr=$(sed -n '/^pr=/{s///p;q;}' "$1")
  [[ "$pr" =~ ^(.+)#([0-9]+)$ ]] || { echo wait; return 0; }
  repo=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]}
  # bounded: a number, flag or timestamp
  st=$(schedules-sync prs "$repo" 2>/dev/null | jq -r --argjson n "$n" 'map(select(.number == $n)) | first | .state // empty' 2>/dev/null)
  case $st in
    MERGED) echo merged ;;
    CLOSED) echo closed ;;
    OPEN) st=$(schedules-sync prs "$repo" --state open --checks 2>/dev/null |
                 # bounded: a number, flag or timestamp
                 jq -r --argjson n "$n" 'map(select(.number == $n)) | first | .ci // empty' 2>/dev/null)
          if [ "$st" = FAIL ]; then echo red; else echo wait; fi ;;
    *) echo wait ;;
  esac
}

# unpark_pr_waits -- resume each session parked on its PR (ledger why=pr, claude-acct park --why pr), oldest
# park first, once pr_event reads its PR merged, closed or red, and at no other time; the resume prompt names
# the event (claude-acct unpark --event). Every other why is left alone: preempt is unpark_preempted's, park,
# budget and human never this pass's. A dispatch hold holds it, and each resume takes one from the shared wake
# budget (wake-pace.sh), the rest waiting for a later pass; a failed resume is noted in PR_WAIT_FAILED and not
# retried for the same park and event. It runs in each pass beside unpark_preempted and in
# each kick round (kick_start), which schedules-sync wakes on a PR's merge, close or red head (dispatch_wake).
unpark_pr_waits() {
  local ledgers f key ev pr out tried
  ledgers=$(parked_by pr)
  [ -n "$ledgers" ] || return 0
  ! stage_held dispatch >/dev/null || return 0
  while IFS=$'\t' read -r _ f; do
    key=${f##*/}
    ev=$(pr_event "$f")
    [ "$ev" != wait ] || continue
    pr=$(sed -n '/^pr=/{s///p;q;}' "$f")
    # A resume that failed on this park and event (its pane gone, a claude live in it) is tried again
    # only on a new event or a new park, so one stuck ledger spends no wake on every kick.
    tried="$key $(sed -n '/^parked=/{s///p;q;}' "$f") $ev"
    grep -qxF "$tried" "$PR_WAIT_FAILED" 2>/dev/null && continue
    if [ "$DRY" = 1 ]; then say "would unpark $key: PR $pr $ev"; continue; fi
    wake_take pr "$key" || { say "unpark $key (PR $pr $ev) waits for the wake budget"; break; }
    if out=$(claude-acct unpark "$key" --event "$ev" 2>&1); then
      say "unparked $key: PR $pr $ev"
    else
      out=$(tail -n 1 <<<"$out"); say "unpark $key (PR $pr $ev) failed: $out"
      mkdir -p "$DIR" && echo "$tried" >> "$PR_WAIT_FAILED"
    fi
  done <<<"$ledgers"
  return 0
}

# partial_own_open_pr <slug> <session> <item json> -- settle_partial's parked item with a PR still open is a
# parked PR like any other: own_parked_pr gives it fix-ci on a red and a lander on a green or a conflict, then
# its own escalation row. The open PR is the first of partial_waits_on's list that reads OPEN (agent-land
# --partial keeps the unmerged ones in pr:, and a landing that ended unmerged leaves its PR in open_pr:).
# own_parked_pr rewrites the note, so partial_parked (that list, partial_owned) is what holds the item parked.
# own_parked_pr reads pr: from the item it is given, so it gets a view with pr: set to the open ref; the
# stored item records that ref as own_pr, which fix_ci_brief and land_brief read. A pending PR waits for its
# checks, as any parked PR does. An unreadable ref is skipped. Fails (1) when no PR of the list reads OPEN,
# for settle_partial's park note and row.
partial_own_open_pr() {
  local refs ref view info state='' oid head ci mergeable reruns redjobs
  refs=$(partial_waits_on "$3") || return 1
  for ref in $refs; do
    view=$(jq -c --arg r "$ref" '.pr = $r' <<<"$3")
    info=$(item_pr_state "$1" "$view") || continue
    read -r state oid head ci mergeable reruns redjobs <<<"$info"
    [ "$state" != OPEN ] || break
  done
  [ "$state" = OPEN ] || return 1
  reap_unstuck "$1"
  partial_owned "$3" || agent-queue set "$1" "partial_parked=$refs" >/dev/null || return 0
  [ "$(jq -r '.own_pr // ""' <<<"$3")" = "$ref" ] || agent-queue set "$1" "own_pr=$ref" >/dev/null || return 0
  own_parked_pr "$1" "$2" "$view" "${head#-}" "$ci" "$mergeable" "$reruns" "$redjobs" || :
}

# partial_owned <item json> -- own_parked_pr owns this partial's open PR: partial_parked names the PRs it
# parked on (partial_waits_on; an older stamp of the raw pr: also counts). A later --partial landing changes
# that list (agent-land), and that stage gets its own one requeue.
partial_owned() {
  local refs; refs=$(partial_waits_on "$1") || return 1
  jq -e --arg r "$refs" '(.partial_parked // "") != "" and (.partial_parked == $r or .partial_parked == (.pr // ""))' <<<"$1" >/dev/null
}

# partial_unpark <slug> <item json> -- before settle_partial requeues a parked partial for its final landing,
# drop what own_parked_pr stamped: item_brief reads pr_owner with its tries first, so that run would be briefed
# to fix or land a PR that merged, not to make the final landing. pr_owner: human (a `legal-pr` item's) stays.
partial_unpark() {
  local clear=(partial_parked= own_pr= fix_tries= land_tries= fix_human=)
  [[ "$(jq -r '.pr_owner // ""' <<<"$2")" =~ ^(fix|land)$ ]] && clear+=(pr_owner=)
  agent-queue set "$1" "${clear[@]}" >/dev/null || :
}

# partial_waits_on <item json> -> the PRs a parked partial's final landing waits on, space-joined: those its
# pr: and open_pr: name that landed_by does not (agent-land records each landing there). partial_rest_merged
# reads when they have merged, partial_own_open_pr and partial_owned read which one is open, so the three
# agree on one list, and queue_areas reads its partial_rest def (PARTIAL_REST_JQ) to free a parked partial with none
# left. Fails when there are none.
PARTIAL_REST_JQ='def partial_rest: ((.landed_by // "") | split(" ") | map(sub("^[^=]*="; "") | ascii_downcase)) as $landed
    | [((.pr // "") + " " + (.open_pr // "")) | split(" ")[] | select(. != "")] | reduce .[] as $x ([]; if index($x) then . else . + [$x] end)
    | map(select((ascii_downcase | IN($landed[])) | not));'
partial_waits_on() {
  local refs
  refs=$(jq -r "$PARTIAL_REST_JQ"' partial_rest | join(" ")' <<<"$1" 2>/dev/null) && [ -n "$refs" ] || return 1
  echo "$refs"
}

# partial_rest_merged <item json> <since> -> the PRs the item's final landing waits on, space-joined, once every
# one has merged and the last of them merged after <since> (the review: stamp of its park, so a merge it
# already acted on never sends it back twice). Those are partial_waits_on's; fails when there are none, one
# is not merged or its forge cannot be read (so_pr_view), or a ref names no repo.
partial_rest_merged() {
  local refs ref line st at last=0 n project
  [ -n "$2" ] || return 1   # date -d "" reads as today's midnight
  project=$(jq -r '.project // ""' <<<"$1")
  refs=$(partial_waits_on "$1") || return 1
  for ref in $refs; do
    [[ "$ref" == */*#* ]] || return 1
    line=$(so_pr_view "$ref" "$(so_pr_dir "$ref" "$project")" state,mergedAt '[.state, (.mergedAt // "-")] | join(" ")') || return 1
    read -r st at <<<"$line"
    [ "$st" = MERGED ] && [[ "$at" == [0-9][0-9][0-9][0-9]-* ]] && n=$(date -d "$at" +%s 2>/dev/null) || return 1
    [ "$n" -le "$last" ] || last=$n
  done
  n=$(date -d "$2" +%s 2>/dev/null) && [ "$last" -gt "$n" ] || return 1
  echo "$refs"
}
