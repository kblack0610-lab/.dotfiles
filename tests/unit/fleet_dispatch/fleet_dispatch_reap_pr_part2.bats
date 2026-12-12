#!/usr/bin/env bats
# A part of fleet_dispatch_reap_pr.bats (see its header), split so CI shards can spread them (ar-8405).
# The setup and fixtures all use are in fleet_dispatch_reap_pr.bash beside it.
# shard-seconds: 175 (main run 48349454627's per-test JUnit times for these tests, after the ar-8486 split; tests/shard.sh reads it until main's table lists this file)

load 'fleet_dispatch_reap_pr'


# ar-8163 (2026-12-04): dotfiles#4542's escalation met the agent-runtime board's full daily cap (notes exit 6) and was "not filed" every pass.
@test "reap: a spent PR whose agent board's daily cap is full goes to the human sheet once, never 'not filed'" {
  local h1=1111111111111111111111111111111111111111
  pr_item OPEN
  run cmd_reap
  printf '6\ngame has taken its 10 new agent rows for today\n' > "$NOTES_FIXTURE/refuse.game.agent"
  for _ in 1 2 3; do fix_ended "$h1" FAIL; run cmd_reap; done
  refute_output --partial 'not filed'
  assert_output --partial 'agent row for queue item fix-crash (PR o/game#12 red after 2 fix-ci tries, on the game sheet (the game board refused it: notes exit 6))'
  assert_output --partial 'fleet-dispatch: the game board did not take the escalation (notes exit 6: game has taken its 10 new agent rows for today), so it goes to the human sheet'
  assert_called "notes --profile bnb ptask game add fix(ci): PR o/game#12 is red at ${h1:0:12} after 2 fix-ci tries; fix it or close it (queue item fix-crash) #red #escalate #size/s --origin fleet-dispatch"
  assert_equal "$(agent-queue show fix-crash --json | jq -r .fix_human)" "$h1 fix"
  # filed once: the stamp holds, so the next pass asks no board
  fix_ended "$h1" FAIL; run cmd_reap
  refute_output --partial 'fix-crash'
  assert_equal "$(grep -c 'ptask game add fix(ci)' "$NOTES_FIXTURE/calls.log")" 1
  # NEGATIVE CONTROL: a reap_stuck row is no escalation, so the same refusal leaves it for the next pass
  run file_row agent "$(agent-queue show fix-crash --json)" "chore(x): probe"
  assert_output --partial 'not filed: the game board did not take the row (notes exit 6)'
}


# No intake hold (the human, 2026-12-07: "there should be no intake hold"): file_row reads none, so an `intake`
# hold left set stops no row; notes alone decides, and its refusal is still said.
@test "reap: with an intake hold set a spent PR's row is filed on its board once; a board notes refuses is still said (negative control)" {
  local h1=1111111111111111111111111111111111111111 out=''
  pr_item OPEN
  run cmd_reap
  stub agent-hold '[ "$2" != intake ] || { echo "held: intake since 2026-12-05T11:22 by human: board cleanup"; exit 1; }'
  : > "$NOTES_FIXTURE/calls.log"
  for _ in 1 2 3; do fix_ended "$h1" FAIL; run cmd_reap; out+=$output$'\n'; done
  assert_equal "$(grep -c 'agent row for queue item fix-crash (PR o/game#12 red after 2 fix-ci tries, on the game board)' <<<"$out")" 1
  refute grep -q 'held: intake' <<<"$out"
  assert_equal "$(grep -c 'ptask game --agent add ' "$NOTES_FIXTURE/calls.log")" 1   # the board was asked once, not parked
  assert_equal "$(agent-queue show fix-crash --json | jq -r '.fix_human // ""')" "$h1 fix"
  run cmd_stopped
  refute_output --partial 'Stalled since'
  printf '6\ngame is paused for intake\n' > "$NOTES_FIXTURE/refuse.game"
  run file_row agent "$(agent-queue show fix-crash --json)" "chore(x): probe"
  assert_output --partial 'not filed: the game board did not take the row (notes exit 6)'
}


# ar-4229 (2026-11-23): its green PR got a lander while ask yaEAMh, which an earlier run of it posted with no --task, held the merge.
@test "reap: a green parked PR whose run posted an untagged ask gets no lander: the item waits in waiting/ behind that ask (ar-4892, ar-7309)" {
  local h1=1111111111111111111111111111111111111111 it id x
  pr_item OPEN
  agent-queue claim fix-crash --sid run-2 >/dev/null
  run cmd_reap
  assert_output --partial 'review queue item fix-crash (PR o/game#12 open'
  # NEGATIVE CONTROL: an untagged ask from a session that never ran it, or its run's ask filed for another task, holds nothing
  x=$(CLAUDE_CODE_SESSION_ID=else-9 agent-ask post --project game --options 'a=yes|b=no' 'something else?')
  o=$(CLAUDE_CODE_SESSION_ID=run-2 agent-ask post --project game --task other-x --options 'a=yes|b=no' 'about other-x?')
  it=$(agent-queue show fix-crash --json)
  run item_ask fix-crash "$it"
  assert_success
  assert_output ''
  # One open question per session (#990): the other-x ask closes before the run asks its own.
  agent-ask cancel "$o" superseded >/dev/null
  # Its run's own untagged ask holds it, on whatever project the run filed it (yaEAMh was home-config, its item agent-runtime).
  # post checks --project against the map agent-queue reads, so the other project is registered there.
  jq '.trackers.tools = {repo: null}' "$DISPATCH_PROJECT_MAP" > "$DISPATCH_PROJECT_MAP.tmp" && mv "$DISPATCH_PROJECT_MAP.tmp" "$DISPATCH_PROJECT_MAP"
  id=$(CLAUDE_CODE_SESSION_ID=run-2 agent-ask post --project tools --options 'land=land it|close=close it' 'land or close o/game#12?')
  run item_ask fix-crash "$it"
  assert_output "$id=land+close"
  # An ask the item names (ask:) still comes before an untagged one.
  run item_ask fix-crash "$(jq --arg x "$x" '.ask = $x' <<<"$it")"
  assert_output "$x=a+b"
  fix_ended "$h1" PASS
  run cmd_reap
  assert_success
  assert_output --partial "queue item fix-crash waiting on ask $id"
  refute_output --partial 'land queue item fix-crash'
}


# ar-2589: #2182's fix-ci tries were spent on a superseded red at 4bbda5c; that head read green and sat in review, ownerless.
@test "reap: a head whose fix-ci tries were escalated and then reads green gets a lander, once its land tries are its own" {
  local h1=1111111111111111111111111111111111111111
  pr_item OPEN
  run cmd_reap
  for _ in 1 2 3; do fix_ended "$h1" FAIL; run cmd_reap; done
  assert_output --partial 'agent row for queue item fix-crash (PR o/game#12 red after 2 fix-ci tries'
  fix_ended "$h1" PASS
  run cmd_reap
  assert_output --partial "land queue item fix-crash (PR o/game#12 green at ${h1:0:12}, try 1 of 2)"
  assert_equal "$(agent-queue show fix-crash --json | jq -r '[.state, .pr_owner, .fix_human] | join("|")')" "queued|land|$h1 fix"
  run item_brief "$(agent-queue show fix-crash --json)"
  refute_output --partial '/fix-ci'
  # its lands spent at that head too: one more row, then quiet on either color
  fix_ended "$h1" PASS; run cmd_reap
  fix_ended "$h1" PASS; run cmd_reap
  assert_output --partial 'agent row for queue item fix-crash (PR o/game#12 green after 2 land tries'
  assert_equal "$(agent-queue show fix-crash --json | jq -r .fix_human)" "$h1 fix land"
  for ci in PASS FAIL; do
    fix_ended "$h1" "$ci"; run cmd_reap
    refute_output --partial 'fix-crash'
  done
  # a stamp from before it named owners (the head alone, as #2182's was) still quiets only the spent owner
  local h2=2222222222222222222222222222222222222222
  agent-queue set fix-crash "fix_human=$h2" "fix_tries=2 $h2" land_tries= >/dev/null
  fix_ended "$h2" FAIL; run cmd_reap
  refute_output --partial 'fix-crash'
  fix_ended "$h2" PASS; run cmd_reap
  assert_output --partial "land queue item fix-crash (PR o/game#12 green at ${h2:0:12}, try 1 of 2)"
  # its lander carries the stamp written out, so the hub reads its owners as this pass did
  assert_equal "$(agent-queue show fix-crash --json | jq -r .fix_human)" "$h2 fix"
  fix_ended "$h2" PASS; run cmd_reap
  fix_ended "$h2" PASS; run cmd_reap
  assert_output --partial 'agent row for queue item fix-crash (PR o/game#12 green after 2 land tries'
  assert_equal "$(agent-queue show fix-crash --json | jq -r .fix_human)" "$h2 fix land"
}


# One case table for the rule, read by hub-core's queue::fix_human_escalated test too, so the hub cannot diverge from dispatch.
@test "fix_human_escalated: every row of tests/fixtures/fix-human-stamp.tsv" {
  local n=0 bad='' stamp owner head want case got out
  while IFS=$'\t' read -r stamp owner head want case; do
    [ "$stamp" != - ] || stamp=''
    if out=$(fix_human_escalated "$stamp" "$owner" "$head"); then got=yes; else got=no; fi
    [ "$got" = "$want" ] || bad="$bad'$stamp' $owner at $head -> $got (want $want): $case"$'\n'
    # own_parked_pr keeps a stamp for this head by its printed owners, and clears one for another head
    if [ "${stamp%% *}" = "$head" ]; then want=owners; else want=none; fi
    [ -n "$out" ] && got=owners || got=none
    [ "$got" = "$want" ] || bad="$bad'$stamp' $owner at $head printed $got (want $want): $case"$'\n'
    n=$((n + 1))
  done < <(grep -v '^#' "$REPO_ROOT/tests/fixtures/fix-human-stamp.tsv" | grep -v '^$')
  [ "$n" -ge 14 ] || fail "the fixture lost its rows: $n"
  [ -z "$bad" ] || fail "$bad"
}


# 2026-11-12: 26 items sat in review, 11 of them on green PRs nobody was asked to merge.
@test "reap: a green PR parked in review gets a lander twice per head, then one agent row; red and green keep their own counts" {
  local h1=1111111111111111111111111111111111111111 h2=2222222222222222222222222222222222222222
  pr_item OPEN
  run cmd_reap
  assert_output --partial 'review queue item fix-crash'
  fix_ended "$h1" PASS
  run cmd_reap
  assert_success
  assert_output --partial "land queue item fix-crash (PR o/game#12 green at ${h1:0:12}, try 1 of 2)"
  assert_equal "$(agent-queue show fix-crash --json | jq -r '[.state, .land_tries, .pr_owner, .mode, .fix_tries // ""] | join("|")')" "queued|1 $h1|land|oneshot|"
  # its brief decides it: land through agent-land, close with a reason, or ask; never fix-ci
  run item_brief "$(agent-queue show fix-crash --json)"
  assert_line --index 0 --partial 'Its PR o/game#12 is open and green at 111111111111'
  assert_output --partial 'ingest-prs/SKILL.md'
  assert_output --partial 'agent-land 12 --repo o/game --item fix-crash'
  assert_output --partial 'fleet-dispatch item-tier fix-crash'
  assert_output --partial 'never deleting the branch'
  refute_output --partial '/fix-ci'
  # the lander pushed a base merge and it went red: fix-ci owns that head, on its own count
  fix_ended "$h2" FAIL
  run cmd_reap
  assert_output --partial "fix-ci queue item fix-crash (PR o/game#12 red at ${h2:0:12}, try 1 of 2)"
  assert_equal "$(agent-queue show fix-crash --json | jq -r '[.pr_owner, .land_tries] | join("|")')" "fix|1 $h1"
  run item_brief "$(agent-queue show fix-crash --json)"
  assert_line --index 0 '/fix-ci o/game#12'
  # green again and the lander ended without landing, twice: one agent row, then quiet
  fix_ended "$h2" PASS
  run cmd_reap
  assert_output --partial 'land queue item fix-crash (PR o/game#12 green at 222222222222, try 2 of 2)'
  fix_ended "$h2" PASS
  run cmd_reap
  assert_output --partial 'agent row for queue item fix-crash (PR o/game#12 green after 2 land tries, on the game board)'
  assert_called "notes --profile bnb ptask game --agent add chore(review): PR o/game#12 is green at ${h2:0:12} after 2 land tries; land it"
  run cmd_reap
  refute_output --partial 'fix-crash'
  assert_equal "$(agent-queue show fix-crash --json | jq -r .state)" review
  # a pushed red head: both counts start again, so its green after fix-ci gets a lander, not a second row
  fix_ended 3333333333333333333333333333333333333333 FAIL
  run cmd_reap
  assert_output --partial 'fix-ci queue item fix-crash (PR o/game#12 red at 333333333333, try 1 of 2)'
  fix_ended 4444444444444444444444444444444444444444 PASS
  run cmd_reap
  assert_output --partial 'land queue item fix-crash (PR o/game#12 green at 444444444444, try 1 of 2)'
}


@test "a fix-ci or land item_brief carries the item's comments after its PR brief" {
  pr_item OPEN
  agent-queue set fix-crash "land_tries=1 $OID" pr_owner=land >/dev/null
  local c='[{"at":"2026-12-10T03:00:00Z","by":"human","text":"land it by hand"}]' it
  it=$(agent-queue show fix-crash --json | jq -c --argjson c "$c" '.comments = $c')
  run item_brief "$it"
  assert_line '  2026-12-10T03:00:00Z human: land it by hand'
  agent-queue set fix-crash "fix_tries=1 $OID" pr_owner=fix >/dev/null
  it=$(agent-queue show fix-crash --json | jq -c --argjson c "$c" '.comments = $c')
  run item_brief "$it"
  assert_line --index 0 '/fix-ci o/game#12'
  assert_line '  2026-12-10T03:00:00Z human: land it by hand'
  # NEGATIVE CONTROL: no comments, no heading.
  run item_brief "$(agent-queue show fix-crash --json)"
  refute_output --partial 'Comments left'
}


# ar-8584: p50's lander ran `agent-land 5201 --item p50` with no --plan/--phase, so hamster's P50 box stayed open after the merge.
@test "a land brief lands an item holding one open plan phase with that phase's --plan and --phase" {
  pr_item OPEN
  cat > "$SANDBOX/plan.md" <<'EOF'
# p

## Phases

- [x] P1 first
- [ ] P2 the user's fix (after 1)
- [ ] P3 last
EOF
  agent-queue set fix-crash "land_tries=1 $OID" pr_owner=land "plan=$SANDBOX/plan.md" phases=2 >/dev/null
  run land_brief "$(agent-queue show fix-crash --json)" claude
  assert_output --partial "agent-land 12 --repo o/game --item fix-crash --plan $SANDBOX/plan.md --phase 'P2 the user'\\''s fix (after 1)' in the foreground"
  # NEGATIVE CONTROL: an item holding two phases, or none, gets the bare landing.
  agent-queue set fix-crash phases='2 3' >/dev/null
  run land_brief "$(agent-queue show fix-crash --json)" claude
  assert_output --partial 'agent-land 12 --repo o/game --item fix-crash in the foreground'
  refute_output --partial '--phase'
  # a held phase already ticked, and an item with no plan, get the bare landing too
  sed -i 's/^- \[ \] P2/- [x] P2/' "$SANDBOX/plan.md"
  agent-queue set fix-crash phases=2 >/dev/null
  run land_brief "$(agent-queue show fix-crash --json)" claude
  refute_output --partial '--phase'
  run land_brief "$(agent-queue show fix-crash --json | jq -c 'del(.plan)')" claude
  assert_output --partial 'agent-land 12 --repo o/game --item fix-crash in the foreground'
}


# ar-6518: the lander of .dotfiles-private#194, a Forgejo PR, was told `gh pr view 194 -R`, which read the GitHub mirror's #194, merged in October.
@test "a land, fix-ci or continue brief reads, checks out and closes a Forgejo PR through Forgejo, never gh" {
  fj_item open success
  agent-queue set fix-crash "land_tries=1 $OID" "fix_tries=1 $OID" pr_owner=land >/dev/null
  local it; it=$(agent-queue show fix-crash --json)
  run land_brief "$it" claude
  assert_output --partial 'it is on Forgejo (git.example.test/o/game), not GitHub'
  assert_output --partial '| curl -s -K - https://git.example.test/api/v1/repos/o/game/pulls/12'
  assert_output --partial 'git worktree add ~/.worktrees/<repo>-<head> -b <head> <remote>/<head>'
  assert_output --partial 'POST https://git.example.test/api/v1/repos/o/game/issues/12/comments'
  assert_output --partial 'PATCH https://git.example.test/api/v1/repos/o/game/pulls/12 with {"state": "closed"}, never deleting the branch'
  assert_output --partial 'agent-land 12 --repo o/game --item fix-crash'
  refute_output --partial 'gh pr '
  run fix_ci_brief "$it" claude
  assert_output --partial 'never a new one: it is on Forgejo (git.example.test/o/game)'
  refute_output --partial 'gh pr '
  run pr_line "$it"
  assert_output --partial 'check out its head branch (it is on Forgejo (git.example.test/o/game)'
  refute_output --partial 'gh pr '
  # NEGATIVE CONTROL: the same ref with no Forgejo remote is a GitHub PR, read with gh.
  git -C "$SANDBOX/repos/game" remote remove forgejo
  run land_brief "$it" claude
  assert_output --partial 'gh pr view 12 -R o/game, its diff and checks'
  assert_output --partial 'gh pr checkout 12 -R o/game;'
  refute_output --partial 'Forgejo'
  run fix_ci_brief "$it" claude
  assert_output --partial 'never a new one: gh pr checkout 12 -R o/game here (when git'
  run pr_line "$it"
  assert_output --partial 'check out its head branch (gh pr checkout 12 -R o/game)'
}


# ar-9056: agent-queue set re-validates every tag the item carries, so a stale ask: tag (no such ask, or one cancelled) refused the whole
# write that stamp_workflow_scope's tags= rode in, and own_parked_pr's `|| return 0` left the green PR with no owner and no log line.
@test "reap: a parked green PR whose item carries a stale ask: tag is still requeued, the refused workflow-scope stamp is logged and left off (ar-9056)" {
  local h1=1111111111111111111111111111111111111111 f
  pr_item OPEN
  fix_ended "$h1" PASS
  gh_script 'printf "gh %s\n" "$*" >> "$NOTES_FIXTURE/calls.log"
case "$*" in "api repos/o/game/pulls/12/files "*) echo .github/workflows/ci.yml; exit 0 ;; esac
[ -s "$NOTES_FIXTURE/pr.state" ] || exit 1; cat "$NOTES_FIXTURE/pr.state"'
  f=$(qitem review fix-crash)
  if grep -q '^tags:' "$f"; then sed -i 's/^tags:.*/& ask:Gone9/' "$f"; else sed -i '1a tags: ask:Gone9' "$f"; fi
  run agent-queue set fix-crash tags="ask:Gone9 needs:workflow-scope"
  assert_failure
  run cmd_reap
  assert_success
  assert_output --partial "land queue item fix-crash (PR o/game#12 green at ${h1:0:12}, try 1 of 2)"
  # logline goes to the journal (common.bash's logger stub), not stdout
  grep -q 'queue item fix-crash: agent-queue set refused its tags (.*), so needs:workflow-scope is not stamped' "$FLEET_DISPATCH_JOURNAL" ||
    fail "no refused-stamp log line: $(cat "$FLEET_DISPATCH_JOURNAL")"
  assert_equal "$(agent-queue show fix-crash --json | jq -r '[.state, .land_tries, .pr_owner] | join("|")')" "queued|1 $h1|land"
  [[ " $(agent-queue show fix-crash --json | jq -r .tags) " != *" needs:workflow-scope "* ]] || fail "the tag landed despite the refusal"
}
