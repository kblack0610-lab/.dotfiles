#!/usr/bin/env bats
# fleet-dispatch, how picks rank, size, and the briefs an item starts with.
# One of the tests/unit/fleet_dispatch/*.bats files, split so CI shards can spread them (ar-6688);
# the fixtures and setup they share are in main.bash beside it.
# shard-seconds: 58 (estimated at 1.6 s a test, the rate its sibling files measured; tests/shard.sh reads it until main's table lists this file)

load 'main'

@test "candidates: a live dispatched session does not hold its project" {
  project game beta "$SANDBOX/repos/game"
  row game human 'fix crash' "- [ ] fix crash $T"
  started_item other-work lab:game-agent-3 run
  printf 'game-agent-3\n' > "$NOTES_FIXTURE/tmux.sessions.lab"
  run cmd_candidates
  assert_equal "$(jq -r .key <<<"$output")" 'fix crash'
}

@test "candidates: an untagged worker takes untagged rows of either lane in any project, at its own tier" {
  project game beta "$SANDBOX/repos/game"
  project app beta "$SANDBOX/repos/app"
  board_workers
  row game agent 'plain' '- [ ] plain #high'
  row game agent 'tier one' '- [ ] tier one #tier/1'
  row game agent 'tier three' '- [ ] tier three #tier/3'
  row game agent 'ci: a gate' '- [ ] ci: a gate'
  row game agent 'someone else' '- [ ] someone else #worker/night'
  row game human 'human sheet' '- [ ] human sheet'
  row app agent 'other project' '- [ ] other project'

  run cmd_candidates
  assert_success
  assert_equal "$(jq -r '"\(.key)=\(.worker)/\(.tier)"' <<<"$output" | paste -sd,)" 'human sheet=board/2,plain=board/2,tier one=board/1,other project=board/2'
}

@test "candidates: the board worker takes the human sheet's untagged rows at their tier; an assigned one keeps its own worker (ar-7225)" {
  project game beta "$SANDBOX/repos/game"
  board_workers
  row game human 'plain' '- [ ] plain'
  row game human 'tier only' '- [ ] tier only #tier/1'
  row game human 'assigned' "- [ ] assigned $T"
  run cmd_candidates
  assert_equal "$(jq -r '"\(.key)=\(.worker)/\(.tier)"' <<<"$output" | paste -sd,)" 'plain=board/2,tier only=board/1,assigned=fleet/1'
}

@test "the shipped registry: requested, then the human's assignments, then every project's board, both lanes, never tier 3" {
  export DISPATCH_WORKERS="$REPO_ROOT/.config/fleet-dispatch/workers.json"
  project unity-core-playground beta "$SANDBOX/repos/game"
  project platform prod "$SANDBOX/repos/app"
  row unity-core-playground agent 'an ask' '- [ ] an ask #requested #worker/requested #tier/2'
  row unity-core-playground agent 'assigned' "- [ ] assigned $T"
  row unity-core-playground agent 'plain' '- [ ] plain'
  row unity-core-playground agent 'tier three' '- [ ] tier three #tier/3'
  row unity-core-playground human 'human plain' '- [ ] human plain'
  row platform agent 'platform plain' '- [ ] platform plain'
  run cmd_candidates
  assert_equal "$(jq -sr 'sort_by(.wrank) | map("\(.key)=\(.worker)") | join(",")' <<<"$output")" 'an ask=requested,assigned=fleet,human plain=board,plain=board,platform plain=board'
}

@test "the shipped registry: the AI systems and the home cluster have a day worker, under the same tier ceiling; an off project (finance, in the conf) has none" {
  export DISPATCH_WORKERS="$REPO_ROOT/.config/fleet-dispatch/workers.json" DISPATCH_OFF_PROJECTS=finance
  mkdir -p "$SANDBOX/repos/ar" "$SANDBOX/repos/hc" "$SANDBOX/repos/fin"
  project agent-runtime alpha "$SANDBOX/repos/ar"
  project home-config alpha "$SANDBOX/repos/hc"
  project finance alpha "$SANDBOX/repos/fin"
  row agent-runtime agent 'ar fix' '- [ ] fix(intake): retry a failed sweep'
  row agent-runtime agent 'ar ci' '- [ ] ci(runners): the pool'
  row home-config agent 'hc row' '- [ ] chore(dns): tidy a record'
  row finance agent 'fin row' '- [ ] chore(budget): a sheet'
  OFF_SAY=1 run --separate-stderr cmd_candidates
  assert_equal "$(jq -sr 'sort_by(.key) | map("\(.key)=\(.worker)") | join(",")' <<<"$output")" 'ar fix=board,hc row=board'
  assert_equal "$stderr" 'fleet-dispatch: no worker covers finance: it is on DISPATCH_OFF_PROJECTS, so its rows stay with the human'
}

@test "picks: only S or M, clear, agent-only dispatch verdicts, several per project, sooner feed rank then prod first" {
  c() { jq -cn --arg p "$1" --arg s "$2" --arg k "$3" --argjson fr "$4" \
        '{profile: "bnb", project: $p, stage: $s, lane: "human", key: $k, frank: $fr, tier: 1, line: ""}'; }
  cands=$(c alpha1 alpha a 0; c beta1 beta b 1; c beta1 beta b2 1; c prod1 prod p 1; c skipme prod s 0; c big prod L 0)
  verdict alpha1 human a dispatch
  verdict beta1 human b dispatch
  verdict beta1 human b2 dispatch
  verdict prod1 human p dispatch
  verdict skipme human s skip
  verdict big human L dispatch L        # a dispatch verdict on a large row still does not launch

  run picks "$cands" 4
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd' ')" 'a p b b2'
}

@test "picks: a medium row launches" {
  verdict game human k dispatch M
  run picks '{"project":"game","stage":"beta","lane":"human","key":"k","prio":1,"tier":1,"line":""}' 1
  assert_equal "$(jq -r .key <<<"$output")" k
}

@test "picks: never two on one area in a pass, the sooner feed rank wins, whatever the case" {
  cands=$(c_area low 3; c_area top 0; c_area other 3)
  verdict game agent low dispatch S 1 wilds
  verdict game agent top dispatch S 1 Wilds
  verdict game agent other dispatch S 1 skyline
  run picks "$cands" 3
  assert_equal "$(jq -r .key <<<"$output" | paste -sd' ')" 'top other'
}

@test "picks: skips an area an active item holds, and takes it once that item is closed" {
  verdict game agent k dispatch S 1 wilds
  started_item other-work lab:game-agent-3 run wilds
  run picks "$(c_area k 1)" 1
  assert_output ''
  agent-queue move other-work done --status ok >/dev/null
  run picks "$(c_area k 1)" 1
  assert_equal "$(jq -r .key <<<"$output")" k
}

@test "picks: a queued item with no work in flight holds no area, so its sibling starts at once; started, or requeued with a PR, it holds (ar-8361)" {
  verdict game agent k dispatch S 1 wilds
  started_item queued-work '' '' wilds '' queued
  started_item requeued-pr '' '' combat '' queued
  sed -i '/^---$/i open_pr: o/game#21' "$AGENT_QUEUE_DIR"/queued/*-requeued-pr.md
  run busy_areas
  assert_equal "$output" '["game/combat"]'
  run picks "$(c_area k 1)" 1
  assert_equal "$(jq -r .key <<<"$output")" k
  agent-queue move queued-work running >/dev/null
  run busy_areas
  assert_equal "$(jq -c sort <<<"$output")" '["game/combat","game/wilds"]'
  run picks "$(c_area k 1)" 1
  assert_output ''
}

@test "picks: a row that names a game holds that game, not the system word of its prefix" {
  project game beta "$SANDBOX/repos/game"
  mkdir -p "$SANDBOX/repos/game/Assets/Games/ShapeCity" "$SANDBOX/repos/game/Assets/Games/DodginBalls" "$SANDBOX/repos/game/Assets/Games/Vehicles3D"
  ct() { jq -cn --arg k "$1" --arg t "$2" --arg r "$SANDBOX/repos/game" '{profile: "bnb", project: "game", repo: $r, stage: "beta", lane: "agent", key: $k, frank: 1, tier: 2, line: "", text: $t}'; }
  local k
  for k in dodge shape cars plain; do verdict game agent "$k" dispatch S 1 gameplay; done
  # An item in ShapeCity holds ShapeCity alone; two other games start side by side, stamped with their game.
  started_item other-work lab:game-agent-3 run shapecity
  run picks "$(ct dodge '- [ ] fix(gameplay): DodginBalls bots miss'; ct shape '- [ ] fix(gameplay): ShapeCity bots throw'; ct cars '- [ ] fix(gameplay): vehicles3d wheels <!-- id:x -->')" 3
  assert_equal "$(jq -r .key <<<"$output" | sort | paste -sd' ')" 'cars dodge'
  assert_equal "$(jq -r .area <<<"$output" | sort | paste -sd' ')" 'dodginballs vehicles3d'
  # A row that names no game keeps the verdict's area, and an item on that area holds it.
  started_item gp-work lab:game-agent-4 run gameplay
  run picks "$(ct plain '- [ ] fix(gameplay): shared ball physics'; ct dodge '- [ ] fix(gameplay): DodginBalls bots miss')" 2
  assert_equal "$(jq -r .key <<<"$output")" dodge
}

@test "picks: the same area name in another project is not busy" {
  verdict other agent k dispatch S 1 wilds
  started_item other-work lab:game-agent-3 run wilds
  printf 'game-agent-3\n' > "$NOTES_FIXTURE/tmux.sessions.lab"
  run picks '{"project":"other","stage":"beta","lane":"agent","key":"k","prio":1,"tier":2,"line":""}' 1
  assert_equal "$(jq -r .key <<<"$output")" k
}

@test "picks: a verdict naming no area does not launch" {
  verdict game agent k dispatch S 1 ''
  run picks "$(c_area k 1)" 1
  assert_output ''
}

@test "picks: at one feed rank, an ask outranks a row of a later worker" {
  c() { jq -cn --arg k "$1" --argjson w "$2" --argjson fr "$3" '{project: "game", stage: "beta", lane: "agent", key: $k, wrank: $w, frank: $fr, tier: 2, line: ""}'; }
  cands=$(c urgent 2 5; c theask 0 5)
  verdict game agent urgent dispatch
  verdict game agent theask dispatch
  run picks "$cands" 1
  assert_equal "$(jq -r .key <<<"$output")" theask
  # On one area too: the ask keeps the area, and the urgent row waits.
  verdict game agent urgent dispatch S 1 wilds
  verdict game agent theask dispatch S 1 wilds
  run picks "$cands" 2
  assert_equal "$(jq -r .key <<<"$output" | paste -sd' ')" theask
}

@test "busy_areas: a red item reap holds in review for its watch, every PR merged, holds no area; any other still does (ar-8064)" {
  # review_item <slug> <area> <pr> <merged> [partial] [marker title] [state] [marker date] -- the marker is reap's $DIR/stuck/<slug>
  review_item() {
    started_item "$1" "lab:game-$1" run "$2" '' "${7:-review}"
    sed -i -e "/^---\$/i pr: $3" -e "/^---\$/i merged: $4" -e "/^---\$/i partial: ${5:-}" "$AGENT_QUEUE_DIR/${7:-review}"/*-"$1".md
    [ -z "${6:-}" ] || { mkdir -p "$FLEET_DISPATCH_DIR/stuck"; printf '1 0\n%s\n' "$6" > "$FLEET_DISPATCH_DIR/stuck/$1"; }
    [ -z "${8:-}" ] || touch -d "$8" "$FLEET_DISPATCH_DIR/stuck/$1"
  }
  local red='fix(red): PR o/game#12 merged but the watch of red item still trips after 72h'
  review_item gone-merged watch 'o/game#12 o/core#3' 'aaa111 bbb222' '' "$red"
  review_item gone-half combat 'o/game#13 o/core#4' 'ccc333' '' "$red"
  review_item gone-partial tests 'o/game#14' 'ddd444' yes "$red"
  review_item live-merged audio 'o/game#15' 'eee555'
  review_item gone-nopr ui '' '' '' "$red"
  review_item other-marker net 'o/game#16' 'fff666' '' 'chore(review): reap has not read agent-ask for 72h'
  review_item running-red anim 'o/game#17' 'abc777' '' "$red" running
  # A --repeat rerun keeps its slug: the old run's marker, older than this run's start, says nothing of it.
  review_item rerun-red perf 'o/game#18' 'abc888' '' "$red" review 2026-11-01
  run busy_areas
  assert_success
  assert_equal "$(jq -c sort <<<"$output")" '["game/anim","game/audio","game/combat","game/net","game/perf","game/tests","game/ui"]'
}

@test "busy_areas: a partial reap parked in review, its session gone and every PR landed, holds no area; any other still does (ar-9022)" {
  # parked <slug> <area> <pr> <open_pr> <landed_by> [marker title] [state] [marker date] -- the marker is reap's $DIR/stuck/<slug>
  parked() {
    started_item "$1" "lab:game-$1" run "$2" '' "${7:-review}"
    sed -i -e "/^---\$/i pr: $3" -e "/^---\$/i open_pr: $4" -e "/^---\$/i landed_by: $5" -e "/^---\$/i partial: yes" \
      "$AGENT_QUEUE_DIR/${7:-review}"/*-"$1".md
    [ -z "${6:-}" ] || { mkdir -p "$FLEET_DISPATCH_DIR/stuck"; printf '1 0\n%s\n' "$6" > "$FLEET_DISPATCH_DIR/stuck/$1"; }
    [ -z "${8:-}" ] || touch -d "$8" "$FLEET_DISPATCH_DIR/stuck/$1"
  }
  local land='chore(land): o/core#3 o/game#12 merged as a partial and two runs ended without the final landing; land the rest or close it'
  # ucp-4319's shape: both PRs landed, one still named in open_pr:, refs in another case.
  parked gone-landed tests 'o/core#3 o/game#12' 'o/game#12' 's1=O/Core#3 s1=o/game#12' "$land"
  parked gone-rest combat 'o/core#4 o/game#13' '' 's1=o/core#4' "$land"
  parked gone-open audio 'o/game#14' 'o/game#15' 's1=o/game#14' "$land"
  parked live-landed ui 'o/game#16' '' 's1=o/game#16'
  parked gone-nopr net '' '' '' "$land"
  parked red-marker anim 'o/game#17' '' 's1=o/game#17' 'fix(red): PR o/game#17 merged but the watch of red item still trips after 72h'
  parked running-landed perf 'o/game#18' '' 's1=o/game#18' "$land" running
  # A rerun keeps its slug: the old run's marker, older than this run's start, says nothing of it.
  parked rerun-landed fx 'o/game#19' '' 's1=o/game#19' "$land" review 2026-11-01
  # The parked-partial marker frees only a partial: a non-partial item it names still holds.
  parked whole-landed vfx 'o/game#20' '' 's1=o/game#20' "$land"
  sed -i 's/^partial: yes$/partial: /' "$AGENT_QUEUE_DIR"/review/*-whole-landed.md
  run busy_areas
  assert_success
  assert_equal "$(jq -c sort <<<"$output")" '["game/anim","game/audio","game/combat","game/fx","game/net","game/perf","game/ui","game/vfx"]'
}

@test "suggest: every open agent row and each human row a worker takes, auto or not, with its verdict and held area; it never judges" {
  echo '{"fleet": {"max_tier": 1}}' > "$DISPATCH_WORKERS"
  export DISPATCH_OFF_PROJECTS=app
  project game beta "$SANDBOX/repos/game"
  project app alpha "$SANDBOX/repos/app"
  mkdir -p "$SANDBOX/repos/sketch"
  project sketch draft "$SANDBOX/repos/sketch"
  row game agent 'game judged' "- [ ] game judged #high $T"
  row game agent 'game busy' "- [ ] game busy $T"
  row game agent 'game new' "- [ ] game new $T"
  row app agent 'app row' "- [ ] app row #high $T"
  row game human 'game human' "- [ ] game human $T"
  row app human 'app human' "- [ ] app human $T"
  row sketch agent 'sketch row' "- [ ] sketch row $T"
  verdict game agent 'game judged' dispatch
  verdict game agent 'game busy' dispatch S 1 combat
  started_item other lab:other-1 run combat
  run cmd_suggest
  assert_success
  assert_output "auto  unjudged  game game human  [fleet, #normal, beta]
auto  dispatch  game game judged  [fleet, #high, beta]
auto  dispatch  game game busy  [fleet, #normal, beta]  blocked: area held by a queue item
auto  unjudged  game game new  [fleet, #normal, beta]
man   unjudged  app app row  [#high, alpha]  blocked: no worker covers app: it is on DISPATCH_OFF_PROJECTS, so its rows stay with the human"
  refute_output --partial 'app human'
  refute_output --partial 'sketch'
  run grep -c 'judge called' "$NOTES_FIXTURE/calls.log"
  assert_output 0
  # A policy that drops the rule the verdicts name leaves them unusable, so the list says unjudged, not dispatch.
  echo 'policy v2' > "$DISPATCH_POLICY"
  run cmd_suggest --json
  assert_success
  assert_equal "$(jq -r '"\(.key)=\(.verdict)/\(.auto)"' <<<"$output" | paste -sd' ')" \
    'game human=unjudged/true game judged=unjudged/true game busy=unjudged/true game new=unjudged/true app row=unjudged/false'
}

@test "suggest: each row no worker takes names why: an off project, the tier-3 gate's skip word, a tier-3 row in any project, no worker on its lane, size, the judge" {
  echo '{"board": {"max_tier": 2, "lane": "agent", "untagged": true}}' > "$DISPATCH_WORKERS"
  export DISPATCH_OFF_PROJECTS=app
  project game beta "$SANDBOX/repos/game"
  project app alpha "$SANDBOX/repos/app"
  mkdir -p "$SANDBOX/repos/night"
  project night alpha "$SANDBOX/repos/night"
  row app agent 'app row' "- [ ] app row"
  row app agent 'app low' "- [ ] app low #tier/1"
  row night agent 'night sudo' "- [ ] chore(box): run it with sudo #tier/3"
  row night agent 'night plain' "- [ ] chore(box): tidy the docs"
  row game agent 'game ci' "- [ ] ci(game): the runner pool #tier/3"
  row game agent 'game big' "- [ ] feat(game): a whole new mode #size/l"
  row game agent 'game skip' "- [ ] feat(game): a skipped one"
  verdict game agent 'game skip' skip
  run cmd_suggest --json
  assert_success
  b() { jq -r --arg k "$1" 'select(.key == $k) | .blocked | join("; ")' <<<"$output"; }
  # Stage decides: every row of a project at dev or later has a worker, but an off project's; a
  # tier-3 row of any of them is the gate's, unless a skip word keeps it with the human.
  assert_equal "$(b 'app row')" 'no worker covers app: it is on DISPATCH_OFF_PROJECTS, so its rows stay with the human'
  assert_equal "$(b 'app low')" 'no worker covers app: it is on DISPATCH_OFF_PROJECTS, so its rows stay with the human'
  assert_equal "$(b 'night sudo')" 'tier3 skip: sudo'
  assert_equal "$(b 'night plain')" ''
  assert_equal "$(jq -r 'select(.key == "night plain") | .worker' <<<"$output")" board
  assert_equal "$(b 'game ci')" 'tier3 only: the tier-3 gate takes it'
  assert_equal "$(b 'game big')" 'size/l: too big for a pick'
  assert_equal "$(b 'game skip')" 'judge: skip, r'
  # active: no repo here has a commit, so a row nobody takes is never marked worked on today.
  assert_equal "$(jq -r 'select(.key == "app row") | .active' <<<"$output")" false
  # With no untagged worker on the agent lane, an untiered row is the tier-3 gate's, and a tier-1 one has no path.
  run nobody_why "$(echo '{"fleet": {"max_tier": 1}}' > "$DISPATCH_WORKERS"; workers)" agent '- [ ] chore(box): tidy the docs'
  assert_output 'tier3 only: no day worker reads the agent lane'
  run nobody_why "$(workers)" agent '- [ ] chore(box): tidy the docs #tier/1'
  assert_output 'no untagged worker reads the agent lane'
}

@test "rank: a cleanup kind (kinds.json) of an AI system outranks the rest of its bucket; a feature, docs or an adding refactor there, or a fix elsewhere, does not" {
  echo '{"personal": {"max_tier": 2, "lane": "agent", "untagged": true}}' > "$DISPATCH_WORKERS"
  export DISPATCH_CLEANUP_PROJECTS="app"
  project game beta "$SANDBOX/repos/game"
  project app beta "$SANDBOX/repos/app"
  row game agent 'game fix' "- [ ] fix(game): the score is wrong #urgent"
  row app agent 'app feat' "- [ ] feat(app): a new page #urgent"
  row app agent 'app fix' "- [ ] fix(app): the sweep never retries #low"
  row app agent 'app stale' "- [ ] chore(app): prune the stale cache #low"
  row app agent 'app docs' "- [ ] docs(app): explain the sweep #urgent"
  row app agent 'app split' "- [ ] refactor(app): split the loader #urgent"
  row app agent 'app delete' "- [ ] refactor(app): delete the old loader #low"
  for k in 'game fix' 'app feat' 'app docs' 'app split'; do ranked "${k%% *}" agent "$k" "$(fk 3 0 1)"; done
  for k in 'app fix' 'app stale' 'app delete'; do ranked app agent "$k" "$(fk 3 2 1)"; done
  run cmd_suggest --json
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd' ')" 'app fix app stale app delete game fix app feat app docs app split'
  assert_equal "$(jq -r 'select(.key == "app fix") | .why' <<<"$output")" 'cleanup, personal, #low, bug, beta'
  assert_equal "$(jq -r 'select(.key == "game fix") | .cleanup' <<<"$output")" 1
  # Empty scope turns it off: back to the feed rank.
  DISPATCH_CLEANUP_PROJECTS="" run cmd_suggest --json
  assert_equal "$(jq -r .key <<<"$output" | paste -sd' ')" 'game fix app feat app docs app split app fix app stale app delete'
}

@test "row_priority: a cleanup row of an AI system promotes as high whatever its #low; a feature there stays low" {
  export DISPATCH_CLEANUP_PROJECTS="app"
  assert_equal "$(row_priority '- [ ] chore(app): prune the cache #low' app)" high
  assert_equal "$(row_priority '- [ ] feat(app): a new page #low' app)" low
  assert_equal "$(row_priority '- [ ] chore(app): prune the cache #low' game)" low
  assert_equal "$(row_priority '- [ ] chore(app): prune the cache #low')" low
}

@test "rank: cleanup goes first, then the feed rank; why names due and #requested, and a lookalike tag is not #requested" {
  c() { jq -cn --arg k "$1" --argjson fr "$2" --argjson cl "$3" --arg t "$4" --argjson pr "$5" \
    "$RANK_JQ"'{key: $k, wrank: 0, prio: $pr, frank: $fr, cleanup: $cl, stage: "beta", text: "- [ ] \($k) \($t)"} | rank_fields("2026-11-05")'; }
  cands=$(c urgent "$(fk 3 0 1)" 1 '#urgent' 0; c cleanup "$(fk 3 2 1)" 0 '#low' 3; c asked "$(fk 3 2 0)" 1 '#low #requested' 3
    c due "$(fk 1 1 1)" 1 '#high #due1105' 1; c lookalike "$(fk 3 1 1)" 1 '#requested-ish' 1)
  run jq -sr "$RANK_JQ"'rank | map(.key) | join(" ")' <<<"$cands"
  assert_output 'cleanup due urgent lookalike asked'
  run jq -sr "$RANK_JQ"'rank[] | select(.key == "asked") | .why' <<<"$cands"
  assert_output 'requested, #low, beta'
  run jq -sr "$RANK_JQ"'rank[] | select(.key == "due") | .why' <<<"$cands"
  assert_output 'due today, #high, beta'
  run jq -sr "$RANK_JQ"'rank[] | select(.key == "lookalike") | .why' <<<"$cands"
  assert_output '#high, beta'
  run jq -sr "$RANK_JQ"'rank[] | select(.key == "cleanup") | .why' <<<"$cands"
  assert_output --regexp '^cleanup, '
}

@test "suggest: reads the profiles run reads (DISPATCH_PROFILES), never a list derived from notes projects --stats" {
  export DISPATCH_PROFILES="bnb personal"
  project game beta "$SANDBOX/repos/game"
  row game agent 'game row' "- [ ] game row $T"
  run cmd_suggest --json
  assert_success
  assert_equal "$(grep -c '^notes --profile bnb projects' "$NOTES_FIXTURE/calls.log")" 1
  assert_equal "$(grep -c '^notes --profile personal projects' "$NOTES_FIXTURE/calls.log")" 1
  assert_equal "$(grep -c '^notes --profile [a-z]* projects' "$NOTES_FIXTURE/calls.log")" 2
  run grep -c -- '--stats' "$NOTES_FIXTURE/calls.log"
  assert_output 0
}

@test "suggest: says so when no project has an open agent row" {
  project game beta "$SANDBOX/repos/game"
  run cmd_suggest
  assert_success
  assert_output 'suggest: no open agent row'
  run cmd_suggest --json
  assert_success
  assert_output ''
}

@test "rank: the feed rank (due, priority, age) orders every project's rows, each named in why; a focus project ranks nothing" {
  export DISPATCH_TODAY=2026-11-05
  project game beta "$SANDBOX/repos/game"
  focus_on game
  project app alpha "$SANDBOX/repos/app"
  row app agent 'app urgent' "- [ ] app urgent #urgent $T"
  row app agent 'app due' "- [ ] app due #due1105 $T"
  row game agent 'game low' "- [ ] game low #low $T #c1101"
  row game agent 'game high new' "- [ ] game high new #high $T #c1104"
  row game agent 'game high' "- [ ] game high #high $T #c1020"
  ranked app agent 'app urgent' "$(fk 3 0 1)"
  ranked app agent 'app due' "$(fk 1 1 1)"
  ranked game agent 'game low' "$(fk 3 2 1 2026-11-01)"
  ranked game agent 'game high new' "$(fk 3 1 1 2026-11-04)"
  ranked game agent 'game high' "$(fk 3 1 1 2026-10-20)"
  run cmd_candidates
  assert_success
  run jq -sr "$RANK_JQ"'rank[] | "\(.key): \(.why)"' <<<"$output"
  assert_output "app due: due today, fleet, #normal, alpha
app urgent: fleet, #urgent, alpha
game high: fleet, #high, beta, 16d old
game high new: fleet, #high, beta, 1d old
game low: fleet, #low, beta, 4d old"
}

@test "rank: at one feed rank, the order is worker, then stage; the row's own tags decide nothing" {
  c() { jq -cn --arg k "$1" --argjson w "$2" --argjson pr "$3" --arg st "$4" \
    "$RANK_JQ"'{key: $k, wrank: $w, prio: $pr, frank: 21000000, stage: $st, text: "- [ ] \($k)"} | rank_fields("2026-11-05")'; }
  cands=$(c alpha-urgent 1 0 alpha; c prod-high 1 1 prod; c beta-high 1 1 beta; c asked 0 2 alpha)
  run jq -sr "$RANK_JQ"'rank | map(.key) | join(" ")' <<<"$cands"
  assert_output 'asked prod-high beta-high alpha-urgent'
}

@test "kinds: kinds.json names every notes-cli row type and no other, each with rank, entry, rung, exit and enabled, and none with stages or off" {
  run kinds_match "$DISPATCH_KINDS"
  assert_success
  # negative controls: a key ROW_TYPES lacks, a type missing, and an entry with no rung each fail
  jq '. + {bug: .fix}' "$DISPATCH_KINDS" > "$SANDBOX/extra.json"
  run kinds_match "$SANDBOX/extra.json"
  assert_failure
  jq 'del(.perf)' "$DISPATCH_KINDS" > "$SANDBOX/fewer.json"
  run kinds_match "$SANDBOX/fewer.json"
  assert_failure
  jq 'del(.fix.rung)' "$DISPATCH_KINDS" > "$SANDBOX/norung.json"
  run kinds_match "$SANDBOX/norung.json"
  assert_failure
  jq '.fix.stages = ["dev"]' "$DISPATCH_KINDS" > "$SANDBOX/stages.json"
  run kinds_match "$SANDBOX/stages.json"
  assert_failure
}

@test "rank: at one feed rank a fix row goes before a feat row, and why calls it a bug" {
  export DISPATCH_TODAY=2026-11-05
  project game beta "$SANDBOX/repos/game"
  row game agent 'game feat' "- [ ] feat(game): a new mode #high $T #c1104"
  row game agent 'game fix' "- [ ] fix(game): the score is wrong #high $T #c1104"
  row game agent 'game urgent feat' "- [ ] feat(game): the menu #urgent $T #c1104"
  ranked game agent 'game feat' "$(fk 3 1 1 2026-11-04)"
  ranked game agent 'game fix' "$(fk 3 1 1 2026-11-04)"
  ranked game agent 'game urgent feat' "$(fk 3 0 1 2026-11-04)"
  run cmd_suggest --json
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'game urgent feat,game fix,game feat'
  assert_equal "$(jq -r 'select(.key == "game fix") | .why' <<<"$output")" 'fleet, #high, bug, beta, 1d old'
  assert_equal "$(jq -r 'select(.key == "game feat") | .why' <<<"$output")" 'fleet, #high, beta, 1d old'
}

@test "rank: a row with no priority tag, which the feed ranks as #normal, reads as #normal in why and priority" {
  export DISPATCH_TODAY=2026-11-05
  project game beta "$SANDBOX/repos/game"
  row game agent 'game high' "- [ ] game high #high $T #c1104"
  row game agent 'game bare' "- [ ] game bare $T #c1001"
  row game agent 'game low' "- [ ] game low #low $T #c0901"
  ranked game agent 'game high' "$(fk 3 1 1 2026-11-04)"
  ranked game agent 'game bare' "$(fk 3 1 1 2026-10-01)"
  ranked game agent 'game low' "$(fk 3 2 1 2026-09-01)"
  run cmd_suggest --json
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'game bare,game high,game low'
  assert_equal "$(jq -r 'select(.key == "game bare") | "\(.why) \(.priority)"' <<<"$output")" 'fleet, #normal, beta, 35d old normal'
}

@test "rank: a row the feed aims at its project's target ranks by the feed and its why says release due; its own sooner #due wins" {
  export DISPATCH_TODAY=2026-11-05
  project game beta "$SANDBOX/repos/game"
  row game agent 'game plain' "- [ ] game plain $T #c1001"
  row game agent 'game aimed' "- [ ] game aimed $T #c1002"
  ranked game agent 'game plain' "$(fk 3 1 1 2026-10-01)"
  # notes-cli puts the aimed row in the due-soon bucket from the Target: day and says so in release_due.
  board_row game agent 'game aimed' '[]' '[]' "$(fk 2 1 1 2026-10-02)"
  sed -i '$s/}$/,"release_due":"2026-11-06"}/' "$NOTES_FIXTURE/board.rows"
  run cmd_suggest --json
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'game aimed,game plain'
  assert_equal "$(jq -r 'select(.key == "game aimed") | .why' <<<"$output")" 'release due in 1d, fleet, #normal, beta, 34d old'
  # Its own #due today is sooner than the target: the why names the row's own date.
  run jq -nr "$RANK_JQ"'{text: "- [ ] x #due1105", release_due: "2026-11-06", prio: 1, stage: "beta"} | rank_fields("2026-11-05") | .why'
  assert_output 'due today, #high, beta'
}

@test "rank: within a project the feed's rank decides, even against the row's own tags; a row the feed does not rank goes last" {
  export DISPATCH_TODAY=2026-11-05
  project game beta "$SANDBOX/repos/game"
  row game agent 'game low' "- [ ] game low #low $T #c1104"
  row game agent 'game urgent' "- [ ] game urgent #urgent #due1105 $T #c1001"
  row game agent 'game unranked' "- [ ] game unranked #urgent #due1101 $T #c0901"
  # The feed puts the #low row first: dispatch reads that, it does not re-derive one from the tags.
  ranked game agent 'game low' 5
  ranked game agent 'game urgent' 7
  run cmd_suggest --json
  assert_success
  assert_equal "$(jq -r '"\(.key)=\(.frank)"' <<<"$output" | paste -sd,)" 'game low=5,game urgent=7,game unranked=null'
  # Negative control: swap the feed's ranks and the order follows them, text unchanged.
  : > "$NOTES_FIXTURE/board.rows"
  ranked game agent 'game low' 7
  ranked game agent 'game urgent' 5
  ranked game agent 'game unranked' 6
  run cmd_suggest --json
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'game urgent,game unranked,game low'
}

@test "candidates: a kind that is off and a parent row never reach the judge; suggest says why" {
  jq -n '{fix: {rank: 0, label: "bug", entry: "/one-shot", rung: "build", exit: "pr", enabled: true},
          feat: {rank: 1, entry: "/one-shot", rung: "build", exit: "pr", enabled: true},
          chore: {rank: 1, entry: "/one-shot", rung: "build", exit: "pr", enabled: false},
          decide: {rank: 1, entry: "", rung: "human", exit: "ask", enabled: false},
          epic: {rank: 1, entry: "", rung: "human", exit: "none", enabled: false}}' > "$SANDBOX/kinds.json"
  export DISPATCH_KINDS="$SANDBOX/kinds.json"
  project game beta "$SANDBOX/repos/game"
  project app alpha "$SANDBOX/repos/app"
  row game agent gm-1 "- [ ] fix(game): the score is wrong $T <!-- id:gm-1 -->"
  row game agent gm-2 "- [ ] decide(game): which mode first $T <!-- id:gm-2 -->"
  row game agent gm-3 "- [ ] chore(game): tidy the docs $T <!-- id:gm-3 -->"
  row game agent gm-4 "- [ ] epic(game): the new mode $T <!-- id:gm-4 -->"
  row game agent gm-5 "- [ ] fix(game): the mode's parent story $T <!-- id:gm-5 -->"
  row game agent gm-6 "- [ ] fix(game): one leaf of it #of/gm-5 $T <!-- id:gm-6 -->"
  row app agent ap-1 "- [ ] feat(app): a new page $T <!-- id:ap-1 -->"
  row app agent ap-2 "- [ ] plain app row $T <!-- id:ap-2 -->"
  board_row game agent gm-6 '["of/gm-5"]' '[]'
  run cmd_candidates
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'gm-1,gm-6,ap-1,ap-2'
  run cmd_suggest --json
  assert_success
  b() { jq -r --arg k "$1" 'select(.key == $k) | .blocked | join("; ")' <<<"$output"; }
  assert_equal "$(b gm-2)" 'kind decide is off'
  assert_equal "$(b gm-3)" 'kind chore is off'
  assert_equal "$(b gm-4)" 'kind epic is off'
  assert_equal "$(b gm-5)" 'a parent: open rows name it in #of/'
  # negative control: an enabled kind at an alpha project is the stage's to judge, not the registry's
  assert_equal "$(b ap-1)" ''
  assert_equal "$(b gm-1)" ''
  # A closed child holds nothing: with no open row naming it, the parent is a row like any other.
  : > "$NOTES_FIXTURE/board.rows"
  run cmd_candidates
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'gm-1,gm-5,gm-6,ap-1,ap-2'
  # A child aimed at a later release is out of the feed's rows and still holds its parent: the
  # feed's open_of reads every release (ar-1836 ran empty twice under ar-5600, tagged #v0.3.1).
  # The child is no candidate either: the open-release list leaves it out, as notes does.
  rm "$NOTES_FIXTURE/board.rows"
  echo v2.0.0 > "$NOTES_FIXTURE/later.version"
  sed -i '/^gm-6\t/s/#of\/gm-5/#of\/gm-5 #v2.0.0/' "$NOTES_FIXTURE/rows.game.agent"
  run bash -c 'notes board --json | jq -r "[.rows[].id] | index(\"gm-6\")"'
  assert_output null
  run cmd_candidates
  assert_success
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" 'gm-1,ap-1,ap-2'
  # A feed with no open_of (a notes built before it) knows no parent: no row starts, and it says so.
  touch "$NOTES_FIXTURE/board.no_open_of"
  run cmd_candidates
  assert_success
  assert_output --partial 'has no open_of'
  refute_output --partial '"key":'
}

@test "size: a row's #size/ tag is its size: the judge reads it as given and picks trust it over the judge" {
  project game beta "$SANDBOX/repos/game"
  row game agent gm-1 "- [ ] small by tag #size/s $T <!-- id:gm-1 -->"
  row game agent gm-2 "- [ ] large by tag #size/l $T <!-- id:gm-2 -->"
  stub judge-stub 'printf "%s" "$2" > "$NOTES_FIXTURE/prompt"; echo "{\"verdicts\":[]}"'
  run judge "$(cmd_candidates)"   # an empty reply fails the pass; only the prompt matters here
  grep -qF '"key":"gm-1","text":"- [ ] small by tag #size/s #worker/fleet #tier/1 <!-- id:gm-1 -->","tier":1,"size":"S"' "$NOTES_FIXTURE/prompt" || fail "$(cat "$NOTES_FIXTURE/prompt")"
  : > "$FLEET_DISPATCH_DIR/verdicts.jsonl"
  # The judge calls the small row L and the large one S: the tags win.
  verdict game agent gm-1 dispatch L 1 one
  verdict game agent gm-2 dispatch S 1 two
  run picks "$(VERDICTS=/dev/null cmd_candidates)" 2
  assert_equal "$(jq -r .key <<<"$output" | paste -sd,)" gm-1
  run cmd_suggest --json
  assert_equal "$(jq -r 'select(.key == "gm-2") | .blocked | join("; ")' <<<"$output")" 'size/l: too big for a pick'
  assert_equal "$(jq -r 'select(.key == "gm-1") | .size' <<<"$output")" S
}

@test "size_back: the judge's size goes onto an unsized row, and the verdict holds for the tagged text" {
  project game beta "$SANDBOX/repos/game"
  row game agent gm-1 "- [ ] unsized $T <!-- id:gm-1 -->"
  row game agent gm-2 "- [ ] sized #size/m $T <!-- id:gm-2 -->"
  row game agent 'no id' "- [ ] no id yet $T"
  echo '{"verdicts":[{"project":"game","lane":"agent","key":"gm-1","tier":1,"size":"S","clear":true,"agent_only":true,"area":"a","verdict":"dispatch","rule":"fits","reason":"r"},{"project":"game","lane":"agent","key":"gm-2","tier":1,"size":"S","clear":true,"agent_only":true,"area":"b","verdict":"dispatch","rule":"fits","reason":"r"},{"project":"game","lane":"agent","key":"no id","tier":1,"size":"M","clear":true,"agent_only":true,"area":"c","verdict":"dispatch","rule":"fits","reason":"r"}]}' > "$NOTES_FIXTURE/judge.out"
  judge "$(cmd_candidates)"
  run grep -F ' tag --add ' "$NOTES_FIXTURE/calls.log"
  assert_output --partial 'ptask game --agent tag --add size/s gm-1'
  refute_output --partial 'gm-2'
  refute_output --partial 'no id'
  run awk -F'\t' '$1 == "gm-1" { print $2 }' "$NOTES_FIXTURE/rows.game.agent"
  assert_output "- [ ] unsized $T #size/s <!-- id:gm-1 -->"
  # Not judged twice: the verdict holds for the row's new text.
  run cmd_candidates
  assert_output ''
}

@test "item_brief: an item held on an ask is told the human's answer, in the cloud brief too" {
  export AGENT_ASK_ROOT="$SANDBOX/asks"; mkdir -p "$AGENT_ASK_ROOT/game"
  printf 'id: d1\nquestion: which label?\nstatus: answered\nanswer: a\nanswered_by: human\noptions: a|b\noption_notes: accept it|write by hand\n' > "$AGENT_ASK_ROOT/game/d1.md"
  agent-ask() { "$REPO_ROOT/.local/bin/agent-ask" "$@"; }
  it() { jq -cn --arg t "$1" '{slug: "s", mode: "oneshot", title: "plain task", task: "plain task", tags: $t}'; }
  local line='The human already decided this in ask d1, so follow it: which label? Answer: a (accept it)'
  run item_brief "$(it 'ask:d1=a+b')"
  assert_line "$line"
  run item_brief "$(it 'ask:d1=a+b')" claude-cloud
  assert_line "$line"
  # Negative control: no ask tag, no such line.
  run item_brief "$(it '')"
  refute_output --partial 'already decided'
}

@test "item_brief and resume_brief: the item's comments since its last run start reach turn 1, five at most" {
  agent-ask() { :; }
  local c='[{"at":"2026-12-10T01:00:00Z","by":"human","text":"old"},{"at":"2026-12-10T03:00:00Z","by":"human","text":"keep the old flag"}]'
  it() { jq -cn --argjson c "$c" --arg x "$1" '{slug: "s", mode: "oneshot", title: "t", task: "plain task", tags: "", comments: $c} + ($x | fromjson)'; }
  # Never run: every comment.
  run item_brief "$(it '{}')"
  assert_line '  2026-12-10T01:00:00Z human: old'
  assert_line '  2026-12-10T03:00:00Z human: keep the old flag'
  # Requeued after a run that started at 02:00: only the comment after it, in the cloud brief and the resume brief too.
  run item_brief "$(it '{"first_started":"2026-12-10T02:00:00Z"}')"
  assert_line '  2026-12-10T03:00:00Z human: keep the old flag'
  refute_output --partial 'human: old'
  run item_brief "$(it '{"first_started":"2026-12-10T02:00:00Z"}')" claude-cloud
  assert_line '  2026-12-10T03:00:00Z human: keep the old flag'
  run resume_brief "$(it '{"started":"2026-12-10T02:00:00Z"}')"
  assert_line '  2026-12-10T03:00:00Z human: keep the old flag'
  refute_output --partial 'human: old'
  # A comment filed in the second the run started is kept (the cutoff is inclusive: a repeat beats a lost direction).
  run resume_brief "$(it '{"started":"2026-12-10T03:00:00.500Z"}')"
  assert_line '  2026-12-10T03:00:00Z human: keep the old flag'
  # Negative control: no comment after the start, or none at all, prints no heading.
  run resume_brief "$(it '{"started":"2026-12-10T04:00:00Z"}')"
  refute_output --partial 'Comments left'
  run item_brief "$(jq -c 'del(.comments)' <<<"$(it '{}')")"
  refute_output --partial 'Comments left'
  # Cap: the last five of seven.
  c=$(jq -cn '[range(1; 8) | {at: "2026-12-10T0\(.):00:00Z", by: "human", text: "n\(.)"}]')
  run item_brief "$(it '{}')"
  assert_line '  2026-12-10T07:00:00Z human: n7'
  assert_line '  2026-12-10T03:00:00Z human: n3'
  refute_output --partial 'human: n2'
}

@test "item_brief: a session starts on its kind's entry, by the item's type or its title's prefix; /one-shot otherwise" {
  jq '.fix.entry = "/fix-skill" | .design.entry = "/one-pager"' "$REPO_ROOT/.config/fleet-dispatch/kinds.json" > "$SANDBOX/kinds.json"
  export DISPATCH_KINDS="$SANDBOX/kinds.json"
  it() { jq -cn --arg t "$1" --arg ty "$2" '{slug: "s", mode: "oneshot", title: $t, task: $t} + (if $ty != "" then {type: $ty} else {} end)'; }
  run item_brief "$(it 'fix(game): the score' '')"
  assert_line --index 0 '/fix-skill fix(game): the score'
  run item_brief "$(it 'the score is wrong' design)"
  assert_line --index 0 '/one-pager the score is wrong'
  run item_brief "$(it 'feat(game): a mode' '')"
  assert_line --index 0 '/one-shot feat(game): a mode'
  run item_brief "$(it 'decide(game): which' '')"   # a kind with no entry
  assert_line --index 0 '/one-shot decide(game): which'
  run item_brief "$(it 'plain task' '')"
  assert_line --index 0 '/one-shot plain task'
  echo '{"harnesses": {"opencode": {"headless": true}}}' > "$SANDBOX/h.json"; HARNESSES=$SANDBOX/h.json
  run item_brief "$(it 'fix(game): the score' '')" opencode
  assert_line --index 0 'Read ~/.claude/skills/fix-skill/SKILL.md and follow it for this task:'
}

@test "item_brief: a repo whose canonical forge is Forgejo merges with agent-land too, which lands it through that API (ar-1213)" {
  project game beta "$SANDBOX/repos/game"
  mkdir -p "$SANDBOX/repos/game/.forgejo/workflows"; : > "$SANDBOX/repos/game/.forgejo/workflows/mirror-to-github.yaml"
  it='{"slug": "hc", "mode": "oneshot", "project": "game", "title": "fix(game): x", "task": "fix(game): x"}'
  run item_brief "$it"
  assert_output --partial 'Merge with agent-land <N> (AGENT_QUEUE_ITEM=hc is set)'
  refute_output --partial 'landing.md'
  echo '{"harnesses": {"codex": {"headless": true}}}' > "$SANDBOX/h.json"; HARNESSES=$SANDBOX/h.json
  run item_brief "$it" codex
  assert_output --partial 'Right after the PR opens, run: agent-queue set hc pr='
  assert_output --partial 'Run agent-land in the foreground'
}

@test "every brief that starts or resumes a Claude session has a line agent-panel reads as not the human" {
  # agent-panel's human_at skips a prompt typed-prefixes.conf calls fleet-typed; a brief without
  # one reads as the human typing and holds the session open for the human keep.
  local b
  . "$REPO_ROOT/.local/lib/typed-prefixes.sh"
  export DISPATCH_KINDS="$REPO_ROOT/.config/fleet-dispatch/kinds.json"
  project game beta "$SANDBOX/repos/game"
  marked() { fleet_typed "$1" || { echo "no line of typed-prefixes.conf starts: $1"; return 1; }; }
  for b in \
    '{"slug": "s", "mode": "oneshot", "project": "game", "title": "plain task", "task": "plain task"}' \
    '{"slug": "s", "mode": "oneshot", "project": "game", "title": "plain task", "task": "plain task", "tags": "ui"}' \
    '{"slug": "s", "mode": "oneshot", "project": "game", "title": "x", "task": "x", "pr": "o/r#1", "fix_tries": "1 abc"}' \
    '{"slug": "s", "mode": "oneshot", "project": "game", "title": "x", "task": "x", "pr": "o/r#1", "pr_owner": "land", "land_tries": "1 abc"}' \
    '{"slug": "r", "mode": "oneshot", "project": "game", "title": "research(game): which", "task": "research(game): which", "type": "research", "row": "game:ar-9", "lane": "agent"}' \
    '{"slug": "rel", "mode": "oneshot", "project": "game", "title": "ship the games", "task": "ship the games", "type": "release"}'; do
    marked "$(item_brief "$b")"
  done
  marked "$(resume_brief '{"slug": "s", "end_reason": "limit"}')"
  marked "$(resume_brief '{"slug": "s"}')"
  marked "$(trainee_batch_task trainee-batch-1 '{"slug": "s", "task": "x", "trainee": "trn"}')"
  # Negative control: the raw task alone is the human's words, unmarked.
  run marked "plain task"
  assert_failure
}

@test "item_brief: a doc+ask kind ends on a doc in the lab docs and an ask recorded on the item, never a PR" {
  export DISPATCH_KINDS="$REPO_ROOT/.config/fleet-dispatch/kinds.json"
  project game beta "$SANDBOX/repos/game"
  it='{"slug": "r", "mode": "oneshot", "project": "game", "title": "research(game): which engine", "task": "research(game): which engine", "type": "research", "row": "game:ar-9", "lane": "agent"}'
  run item_brief "$it"
  assert_line --index 0 '/deep-research-code research(game): which engine'
  assert_output --partial 'a research row: it ends on a doc and an ask, never a PR'
  assert_output --partial 'agent-queue set r report=<doc path> ask=<ask id>; notes ptask game --agent done "ar-9" --proof doc:<doc path>; agent-queue move r done --status ok'
  refute_output --partial 'Run agent-land in the foreground'
  refute_output --partial 'Item: r'
  # a code kind still lands a PR (negative control)
  run item_brief '{"slug": "f", "mode": "oneshot", "project": "game", "title": "fix(game): x", "task": "fix(game): x"}'
  assert_output --partial 'Merge with agent-land <N>'
  refute_output --partial 'report=<doc path>'
}

@test "item_brief: a proof kind (release) starts its skill and ends on live proof on the item and its row, never agent-land; its board rows dispatch by default" {
  export DISPATCH_KINDS="$REPO_ROOT/.config/fleet-dispatch/kinds.json"
  project game beta "$SANDBOX/repos/game"
  it='{"slug": "rel", "mode": "oneshot", "project": "game", "title": "release(steam): cut all 3pm, upload beta", "task": "release(steam): cut all 3pm, upload beta", "row": "game:ar-7", "lane": "agent"}'
  run item_brief "$it"
  assert_line --index 0 '/release release(steam): cut all 3pm, upload beta'
  assert_output --partial 'a release row: it ends on live proof, never a PR or agent-land'
  assert_output --partial 'agent-queue set rel note="<proof>"; notes ptask game --agent done "ar-7" --proof "<proof>"; agent-queue move rel done --status ok'
  assert_output --partial 'If a step needs a decision from the human'
  refute_output --partial 'Merge with agent-land'
  refute_output --partial 'Item: rel'
  # the kind comes from the item's type too, and with no row there is no row to close
  run item_brief '{"slug": "rel", "mode": "oneshot", "project": "game", "title": "ship the games", "task": "ship the games", "type": "release"}'
  assert_line --index 0 '/release ship the games'
  assert_output --partial 'agent-queue set rel note="<proof>"; agent-queue move rel done --status ok'
  refute_output --partial 'notes ptask'
  # a tier-3 item gets no merge gate: a release opens no PR
  run item_brief '{"slug": "rel", "mode": "oneshot", "project": "agent-runtime", "title": "release(steam): x", "task": "release(steam): x", "tags": "tier3"}'
  assert_line --index 0 '/release release(steam): x'
  refute_output --partial 'red-fix gate'
  # a headless harness gets no wind-down and no window to leave open
  echo '{"harnesses": {"opencode": {"headless": true}}}' > "$SANDBOX/h.json"; HARNESSES=$SANDBOX/h.json
  run item_brief '{"slug": "rel", "mode": "oneshot", "project": "game", "title": "release(steam): x", "task": "release(steam): x"}' opencode
  assert_line --index 0 'Read ~/.claude/skills/release/SKILL.md and follow it for this task:'
  assert_output --partial 'agent-queue move rel done --status ok.'
  assert_output --partial 'agent-ask post --task rel (your recommendation in --recommend) and stop: reap puts the item back on its board row behind the ask'
  refute_output --partial 'wind-down'
  refute_output --partial 'only that step is blocked'
  # a release board row dispatches by default (ar-7792: /release never cuts, so CD ships it with no ask)
  load_kinds
  assert_equal "$(kind_off release game beta)" ''
  # the switch still holds one when the human turns it off (negative control), in a subshell so the
  # registry the rest of this test reads is untouched
  jq '.release.enabled = false' "$DISPATCH_KINDS" > "$SANDBOX/kinds-off.json"
  (DISPATCH_KINDS="$SANDBOX/kinds-off.json"; KINDS_LOADED=0; load_kinds; assert_equal "$(kind_off release game beta)" 'kind release is off')
  # a trainee never takes one: a release ends on live proof its sandbox cannot reach
  ! trainee_kind_ok release || fail "a trainee may take a release row"
  # a feat item still starts /one-shot and lands a PR (negative control)
  run item_brief '{"slug": "f", "mode": "oneshot", "project": "game", "title": "feat(game): a mode", "task": "feat(game): a mode"}'
  assert_line --index 0 '/one-shot feat(game): a mode'
  assert_output --partial 'Merge with agent-land <N>'
  # no board row: reap fails a row-less item whose session is gone on its ask, so the window stays open
  assert_output --partial 'leaving this window open'
  refute_output --partial 'run /wind-down auto: the teardown'
  refute_output --partial 'note="<proof>"'
}
