#!/usr/bin/env bats
# agentctl-session-outcomes, scores and links: Langfuse pushes, the item ledger, landed PRs, rework, lessons and session links.
# One of the tests/unit/session_outcomes/*.bats files, split so CI shards can spread them; the fixtures and setup they share are in common.bash beside it.
# shard-seconds: 66 (estimated by test share of the old session_outcomes.bats; tests/shard.sh reads it until main's table lists this file)

load 'common'

# Langfuse push. `curl-lf` stands in for curl: it records each request body and argv,
# answers LF_CODE (default 207) with LF_ERRORS per-event errors (default none), and never
# reaches the network. The key comes from the file SO_LF_KEY_FILE names.
lf_setup() {
  export SO_LF_KEY_FILE="$BATS_TEST_TMPDIR/langfuse-api.key"
  printf 'pk-lf-test:sk-lf-secret\n' > "$SO_LF_KEY_FILE"
  cat > "$SANDBOX/bin/curl-lf" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null    # the -K - config carrying the key
out="" body=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    --data-binary) body="${2#@}"; shift ;;
  esac
  shift
done
printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/lf.argv"
cat "$body" >> "$BATS_TEST_TMPDIR/lf.posted"; echo >> "$BATS_TEST_TMPDIR/lf.posted"
errs="[]"; [ "${LF_ERRORS:-0}" -gt 0 ] && errs='[{"id":"x","status":400,"message":"bad"}]'
printf '{"successes":[],"errors":%s}' "$errs" > "$out"
printf '%s' "${LF_CODE:-207}"
STUB
  chmod +x "$SANDBOX/bin/curl-lf"
  export SO_CURL=curl-lf SO_LF_URL=http://langfuse.test
}

posted() { jq -c '.batch[]' "$BATS_TEST_TMPDIR/lf.posted"; }

report() { tail -1 "$AGENTCTL_STATE_DIR/session-outcomes/activity.log"; }

mark() { cat "$AGENTCTL_STATE_DIR/session-outcomes/langfuse-mark" 2>/dev/null; }

# lf_ingest alone, batches of 2: `curl-lf2` rejects the first event of batch 1 the way Langfuse
# does (a zod issue list as a JSON string in `error`), and e5 in batch 3 with the list as an
# array under a 200; or answers LF_CODE with no body. It records each body.
lf_ingest_setup() {
  cat > "$SANDBOX/bin/curl-lf2" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
out="" body=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; --data-binary) body="${2#@}"; shift ;; esac
  shift
done
cat "$body" >> "$BATS_TEST_TMPDIR/lf.posted"; echo >> "$BATS_TEST_TMPDIR/lf.posted"
[ -n "${LF_CODE:-}" ] && { : > "$out"; printf '%s' "$LF_CODE"; exit 0; }
first="$(jq -r '.batch[0].id' "$body")"
if [ "$first" = e1 ]; then
  printf '%s' '{"successes":[{"id":"e2","status":201}],"errors":[{"id":"e1","status":400,"message":"Invalid request data","error":"[{\"code\":\"invalid_format\",\"path\":[\"timestamp\"]}]"}]}' > "$out"
elif [ "$first" = e5 ]; then
  printf '%s' '{"successes":[],"errors":[{"id":"e5","status":400,"message":"Invalid request data","error":[{"code":"invalid_type","path":["body","value"]}]}]}' > "$out"
  printf 200; exit 0
else
  jq -c '{successes: [.batch[] | {id, status: 201}], errors: []}' "$body" > "$out"
fi
printf 207
STUB
  chmod +x "$SANDBOX/bin/curl-lf2"
  for i in 1 2 3 4 5; do printf '{"id":"e%s","type":"score-create"}\n' "$i"; done > "$BATS_TEST_TMPDIR/ev"
}

lf_ingest_run() {
  bash -c '. "$1/langfuse.sh"; LF_BATCH=2; lf_ingest curl-lf2 http://langfuse.test k "$2" "$3"; rc=$?
    echo "rc=$rc sent=$LF_SENT status=$LF_STATUS"' _ "$SO_LIB_DIR" "$BATS_TEST_TMPDIR/ev" "$BATS_TEST_TMPDIR"
}

# Judge verdicts: an ask file's judge_* fields and dispatch's verdicts.jsonl, each linked by
# judge_call to its line in calls.jsonl, whose session_id is the trace the score lands on.
judge_fixture() {
  export AGENT_ASK_ROOT="$HOME/.agent/asks" SO_VERDICTS="$HOME/.agent/dispatch/verdicts.jsonl"
  export AGENTCTL_CALLS="$HOME/.local/state/agentctl/calls.jsonl"
  mkdir -p "$AGENT_ASK_ROOT/demo" "${SO_VERDICTS%/*}" "${AGENTCTL_CALLS%/*}"
  # judged_at as agent-ask writes it (fmt.sh now_iso): a basic offset, no colon
  printf '%s\n' 'id: ask-1' 'project: demo' 'question: open the PR?' 'judge: take-recommend' \
    'judge_rule: ship_deploy' 'judge_reason: landing is standing authorization' 'judge_level: repo' \
    'judge_call: c1' 'judged_at: 2026-10-19T10:00:00-0700' > "$AGENT_ASK_ROOT/demo/ask-1.md"
  # a gate: never sent to the model, so no call and no score
  printf '%s\n' 'id: ask-2' 'project: demo' 'judge: human' 'judge_rule: gate' \
    'judged_at: 2026-10-19T10:00:00-07:00' > "$AGENT_ASK_ROOT/demo/ask-2.md"
  printf '%s\n' \
    '{"project":"p","lane":"agent","key":"k1","verdict":"skip","rule":"tier3","reason":"tier 3","tier":3,"judge_call":"c2","at":"2026-10-19T11:00:00-07:00"}' \
    '{"project":"p","lane":"agent","key":"k2","verdict":"error","reason":"call failed (exit 7): x","judge_call":"c3","at":"2026-10-19T11:00:00-07:00"}' \
    '{"project":"p","lane":"agent","key":"k3","verdict":"dispatch","reason":"old, no call","at":"2026-10-19T11:00:00-07:00"}' \
    > "$SO_VERDICTS"
  # c3 failed before it had a session: nothing to hang a score on
  printf '%s\n' '{"id":"c1","session_id":"js-1"}' '{"id":"c2","session_id":"js-2"}' '{"id":"c3"}' > "$AGENTCTL_CALLS"
}

judge_posted() { posted | jq -c 'select(.body.dataType == "CATEGORICAL")'; }

# rework_repo [fix|move] - a clone of o/r whose origin cannot be reached (GIT_SSH_COMMAND=false), so the
# fetch fails and the refs as they stand are read. "feat: a (#10)" lands at PR 10's merge time;
# with "fix", a fix 11h later rewrites its line and names #10; with "move", a fix naming #10 only
# renames the file; with "lock", a fix naming #10 only regenerates web/pnpm-lock.yaml and Cargo.lock
# the feat also wrote; without either, a feat rewrites it.
rework_repo() {
  R="$SANDBOX/r"; export GIT_SSH_COMMAND=false
  git init -q -b main "$R"; git -C "$R" remote add origin git@github.com:o/r.git
  c() { GIT_AUTHOR_DATE="@$1 +0000" GIT_COMMITTER_DATE="@$1 +0000" git -C "$R" -c user.name=t -c user.email=t@t commit -qam "$2"; }
  printf 'one\n' > "$R/a.sh"; mkdir "$R/web"; printf 'one\n' > "$R/web/pnpm-lock.yaml"; printf 'one\n' > "$R/Cargo.lock"
  git -C "$R" add a.sh web/pnpm-lock.yaml Cargo.lock; c 1792371600 "feat: a (#10)"
  FEAT=$(git -C "$R" rev-parse HEAD)
  case "${1:-}" in
    fix) printf 'two\n' > "$R/a.sh"; c 1792411200 "fix: a again, after #10 (#13)" ;;
    lock) printf 'two\n' > "$R/web/pnpm-lock.yaml"; printf 'two\n' > "$R/Cargo.lock"; c 1792411200 "fix: bump deps, after #10 (#13)" ;;
    move) git -C "$R" mv a.sh b.sh; c 1792411200 "fix: move a.sh to b.sh, after #10 (#13)" ;;
    *) printf 'two\n' > "$R/a.sh"; c 1792411200 "feat: a grows (#13)" ;;
  esac
  git -C "$R" update-ref refs/remotes/origin/main HEAD
  jq -cn --arg d "$R" '{paths: {($d): "proj"}}' > "$SANDBOX/map.json"; export SO_PROJECT_MAP="$SANDBOX/map.json"
  jq --arg o "$FEAT" 'map(if .number == 10 then . + {mergeCommit: {oid: $o}} else . end)' "$GH_FIXTURE/prs.o-r" > "$SANDBOX/prs" &&
    mv "$SANDBOX/prs" "$GH_FIXTURE/prs.o-r"
}

# lessons: one project, 3-day windows, now 2026-10-20 UTC. s1 and s2 stop before the 10-10 lessons,
# s3 and s4 after them, s5 before the 10-18 one; s7's transcript is pruned, so it is not counted,
# and s6 is another project's. Project tiny has one session each side, a hit then none: held on
# the ratio, but MIN_SESSIONS is 2 here, so thin. The transcript path is the registry's: an outcome
# row keeps only a boolean, which must not be read as a path.
lessons_fixture() {
  export TZ=UTC SO_OUT="$SANDBOX/lo" SO_LESSONS_DIR="$SANDBOX/lessons" SO_SESSIONS="$SANDBOX/reg" SO_LESSON_MIN_SESSIONS=2
  mkdir -p "$SO_OUT/proj" "$SO_LESSONS_DIR" "$TR/l" "$SO_SESSIONS/proj" "$SO_SESSIONS/other" "$SO_SESSIONS/tiny"
  bash_line() { jq -cn --arg c "$1" '{type: "assistant", message: {content: [{type: "tool_use", id: "x", name: "Bash", input: {command: $c}}]}}'; }
  { bash_line 'killall node'; bash_line 'cd x && chmod -R 777 y'; } > "$TR/l/s1.jsonl"
  bash_line 'ls' > "$TR/l/s2.jsonl"
  bash_line 'chmod -R 777 z' > "$TR/l/s3.jsonl"
  bash_line 'grep killall notes.md' > "$TR/l/s4.jsonl"
  bash_line 'docker system prune -af' > "$TR/l/s5.jsonl"
  bash_line 'git push --tags' > "$TR/l/t1.jsonl"
  bash_line 'ls' > "$TR/l/t2.jsonl"
  cp "$TR/l/s1.jsonl" "$TR/l/s6.jsonl"
  local s day proj
  for s in s1:2026-10-08 s2:2026-10-09 s3:2026-10-12 s4:2026-10-13 s5:2026-10-16 s7:2026-10-12 s6:2026-10-08 t1:2026-10-08 t2:2026-10-12; do
    day=$(date -d "${s#*:}T12:00:00Z" +%s)
    case "${s%%:*}" in s6) proj=other ;; t*) proj=tiny ;; *) proj=proj ;; esac
    # an older registry row first: the newest row per session is the one read
    jq -cn --arg id "${s%%:*}" --argjson at "$((day - 30 * 86400))" --arg p "$proj" '{session_id: $id, project: $p, updated: $at}' >> "$SO_SESSIONS/$proj/sessions.jsonl"
    jq -cn --arg id "${s%%:*}" --argjson at "$day" --arg p "$proj" --arg tr "$TR/l/${s%%:*}.jsonl" \
      '{session_id: $id, project: $p, updated: $at, transcript: $tr}' >> "$SO_SESSIONS/$proj/sessions.jsonl"
    jq -cn --arg id "${s%%:*}" --argjson at "$day" --arg p "$proj" \
      '{session_id: $id, project: $p, updated: ($at | todate), updated_epoch: $at, observed: $at, transcript: true}' >> "$SO_OUT/proj/2026-10.jsonl"
  done
  cat > "$SO_LESSONS_DIR/proj.md" <<'L'
- **Never killall node; name the pid.** (2026-10-10, dream sweep) <!-- sig:2026-10-10 (^|[;&|]\s*)killall\s -->
- **chmod 777 opens the key dir.** <!-- sig:2026-10-10 (^|[;&|]\s*)chmod\s+-R\s+777\b -->
- **Never rm -rf a mount.** <!-- sig:2026-10-10 (^|[;&|]\s*)rm\s+-rf\s+/mnt -->
- **docker prune takes the cache.** <!-- sig:2026-10-18 (^|[;&|]\s*)docker\s+system\s+prune -->
- A note with no sig (2026-10-11, dream sweep)
L
  printf '%s\n' '- **Push tags one by one.** <!-- sig:2026-10-10 (^|[;&|]\s*)git\s+push\s+--tags -->' > "$SO_LESSONS_DIR/tiny.md"
}

# add_prs ARRAY [JQ_ARG...] - append the PRs in jq ARRAY to the o/r gh fixture.
add_prs() { local f="$1"; shift; jq "$@" ". + $f" "$GH_FIXTURE/prs.o-r" > "$SANDBOX/prs" && mv "$SANDBOX/prs" "$GH_FIXTURE/prs.o-r"; }

# link_fixture - PR bodies that name claude.ai/code session links, and a clone of o/r whose merge
# commits change: #20 apps/app1 (link of A's transcript), #21 apps/app1 and apps/app2 (link of A's
# subagent), #22 infra/flux/apps/prod/app2 and docs (a link no transcript recorded; C only quotes it
# in a string), #23 the same shape merged 80 days back (outside the band). app1 and app2 are the
# repo's apps in the project map, credited by the real `agent-queue credit-of`.
link_fixture() {
  R="$SANDBOX/r"; export GIT_SSH_COMMAND=false
  git init -q -b main "$R"; git -C "$R" remote add origin git@github.com:o/r.git
  c() { mkdir -p "$R/$(dirname "$2")"; echo "$1" > "$R/$2"; [ -z "${3:-}" ] || { mkdir -p "$R/$(dirname "$3")"; echo "$1" > "$R/$3"; }
        git -C "$R" add -A; git -C "$R" -c user.name=t -c user.email=t@t commit -qm "$1"; git -C "$R" rev-parse HEAD; }
  c init README >/dev/null
  O20=$(c "feat: one (#20)" apps/app1/x); O21=$(c "feat: both (#21)" apps/app1/y apps/app2/z)
  O22=$(c "chore: infra (#22)" infra/flux/apps/prod/app2/y docs/z); O23=$(c "chore: old (#23)" infra/flux/apps/prod/app2/w)
  git -C "$R" update-ref refs/remotes/origin/main HEAD
  jq -cn --arg d "$R" '{paths: {($d): "proj"}, trackers: {_comment: "a string value",
      app1: {repo: "proj", path: "apps/app1"}, app2: {repo: "proj", path: "apps/app2/"}}}' > "$SANDBOX/map.json"
  export SO_PROJECT_MAP="$SANDBOX/map.json" SO_PROJECT_LIB="$REPO_ROOT/.config/shared-hooks/project-name.sh"
  export SO_TRANSCRIPT_ROOTS="$TR" SO_QUEUE=queue-credit
  printf '#!/usr/bin/env bash\n[ "$1" = credit-of ] || exit 1\nexec %q "$@"\n' "$REPO_ROOT/.local/bin/agent-queue" > "$SANDBOX/bin/queue-credit"
  chmod +x "$SANDBOX/bin/queue-credit"
  link() { printf '{"type":"attachment","attachment":{"type":"remote_session_change","url":"https://claude.ai/code/%s","pr":"https://claude.ai/code/%s"}}\n' "$1" "$1"; }
  link session_AAA >> "$TR/a.jsonl"
  mkdir -p "$TR/a/subagents"; link session_SUB > "$TR/a/subagents/agent-1.jsonl"
  printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"q","content":"{\"type\":\"remote_session_change\",\"url\":\"https://claude.ai/code/session_CLOUD\"}"}]}}' >> "$TR/c.jsonl"
  add_prs '[
      {number: 20, state: "MERGED", title: "feat: one", mergedAt: "2026-10-19T03:00:00Z", mergeCommit: {oid: $a}, body: "x\n\nhttps://claude.ai/code/session_AAA"},
      {number: 21, state: "MERGED", title: "feat: both", mergedAt: "2026-10-19T04:00:00Z", mergeCommit: {oid: $b}, body: "https://claude.ai/code/session_SUB"},
      {number: 22, state: "MERGED", title: "chore: infra", mergedAt: "2026-10-19T05:00:00Z", mergeCommit: {oid: $c}, body: "https://claude.ai/code/session_CLOUD"},
      {number: 24, state: "OPEN", title: "chore: more infra", mergedAt: null, body: "https://claude.ai/code/session_CLOUD"},
      {number: 23, state: "MERGED", title: "chore: old", mergedAt: "2026-07-31T05:00:00Z", mergeCommit: {oid: $d}, body: "https://claude.ai/code/session_OLD"}]' \
    --arg a "$O20" --arg b "$O21" --arg c "$O22" --arg d "$O23"
}

@test "langfuse: with no URL the push is skipped" {
  export SO_LF_KEY_FILE="$BATS_TEST_TMPDIR/langfuse-api.key"
  printf 'pk-lf-test:sk-lf-secret' > "$SO_LF_KEY_FILE"
  run "$SUBJECT" run
  assert_success
  report | grep -q 'langfuse: no URL (SO_LF_URL)'
}

@test "langfuse: a key file written ~/... (systemd's EnvironmentFile expands nothing) reads from HOME (ar-8569)" {
  lf_setup
  mkdir -p "$HOME/.local/state/agentctl"
  cp "$SO_LF_KEY_FILE" "$HOME/.local/state/agentctl/langfuse-api.key"
  export SO_LF_KEY_FILE='~/.local/state/agentctl/langfuse-api.key'
  run "$SUBJECT" run
  assert_success
  report | grep -q 'langfuse: 38 score(s) for 4 session(s)'
}

@test "langfuse: with no key file the run still works and says it skipped the push, naming the file" {
  export SO_LF_URL=http://langfuse.test SO_LF_KEY_FILE="$BATS_TEST_TMPDIR/none.key"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(outcome)" WORKED
  report | grep -qF "langfuse: no key ($BATS_TEST_TMPDIR/none.key)"
  [ -z "$(mark)" ]
  unset SO_LF_KEY_FILE
  run "$SUBJECT" run
  report | grep -qF 'langfuse: no key (no SO_LF_KEY_FILE)'
}

@test "langfuse: the key is the file alone, so a lease holder with no rbw pushes (razer-laptop, 2026-12-05)" {
  lf_setup
  printf '#!/bin/sh\nexit 127\n' > "$SANDBOX/bin/rbw"
  run "$SUBJECT" run
  assert_success
  report | grep -q 'langfuse: 38 score(s) for 4 session(s)'
}

@test "langfuse: one score per measure per session, keyed on sessionId, a runner sends no corrections" {
  lf_setup
  run "$SUBJECT" run
  assert_success
  report | grep -q 'langfuse: 38 score(s) for 4 session(s)'
  assert_equal "$(posted | jq -s 'length')" 38
  assert_equal "$(posted | jq -r 'select(.body.sessionId == "sess-d") | .body.name' | grep -c -E 'interrupts|lessons_written')" 0
  assert_equal "$(posted | jq -r 'select(.body.sessionId == "sess-b" and .body.name == "reverted_7d") | .body.value')" 1
  assert_equal "$(posted | jq -r 'select(.body.sessionId == "sess-c" and .body.name == "friction") | .body.value')" 5
  assert_equal "$(posted | jq -r 'select(.body.sessionId == "sess-a" and .body.name == "prs_merged") | .body.id')" so:sess-a:prs_merged
  assert_equal "$(posted | jq -r 'select(.body.name == "nudges")' | wc -l)" 0   # no bench row, no score
  assert_equal "$(posted | jq -r 'select(.body.sessionId == "sess-d" and .body.name == "friction") | .body.metadata | has("agent")')" true
  assert_equal "$(mark)" 2026-10-20T00:00:00Z
}

@test "langfuse: the key never appears in curl's argv" {
  lf_setup
  "$SUBJECT" run
  run grep -c 'sk-lf-secret' "$BATS_TEST_TMPDIR/lf.argv"
  assert_output 0
}

@test "langfuse: a second run sends nothing new; --all resends the same score ids" {
  lf_setup
  "$SUBJECT" run
  local first; first=$(posted | jq -r .body.id | sort)
  assert_equal "$(wc -l <<<"$first")" 38
  : > "$BATS_TEST_TMPDIR/lf.posted"
  "$SUBJECT" run
  report | grep -q 'langfuse: nothing new'
  [ ! -s "$BATS_TEST_TMPDIR/lf.posted" ]
  run "$SUBJECT" langfuse --all
  assert_success
  assert_equal "$(posted | jq -r .body.id | sort)" "$first"
}

@test "langfuse: a failed push leaves the mark, says FAILED, and the next run sends it again" {
  lf_setup
  LF_CODE=500 run "$SUBJECT" run
  assert_success
  assert_equal "$(outcome)" WORKED
  report | grep -q 'langfuse: FAILED (HTTP 500)'
  [ -z "$(mark)" ]
  : > "$BATS_TEST_TMPDIR/lf.posted"
  "$SUBJECT" run
  assert_equal "$(outcome)" NOOP
  assert_equal "$(posted | jq -s 'length')" 38
  assert_equal "$(mark)" 2026-10-20T00:00:00Z
}

@test "langfuse: a 207 carrying per-event errors is a failure" {
  lf_setup
  LF_ERRORS=1 "$SUBJECT" run
  report | grep -q 'langfuse: FAILED (HTTP 207)'
  [ -z "$(mark)" ]
}

@test "lf_ingest: a rejected event fails the push but the rest of its batch and later batches still go (ar-2148)" {
  lf_ingest_setup
  run --separate-stderr lf_ingest_run
  # LF_STATUS is the first batch not taken whole, never a later batch's 200
  assert_output 'rc=1 sent=3 status=207'
  assert_equal "$(jq -c '[.batch[].id]' "$BATS_TEST_TMPDIR/lf.posted" | paste -sd' ')" '["e1","e2"] ["e3","e4"] ["e5"]'
  assert_equal "$stderr" 'langfuse: batch 1: 1 of 2 event(s) rejected (HTTP 207), first: e1 400 Invalid request data, field timestamp
langfuse: batch 3: 1 of 1 event(s) rejected (HTTP 200), first: e5 400 Invalid request data, field body.value'
}

@test "lf_ingest: a batch Langfuse did not answer stops the push there" {
  lf_ingest_setup
  LF_CODE=500 run --separate-stderr lf_ingest_run
  assert_output 'rc=1 sent=0 status=500'
  assert_equal "$(wc -l < "$BATS_TEST_TMPDIR/lf.posted")" 1
  [[ "$stderr" == 'langfuse: batch 1 failed (HTTP 500)'* ]]
}

@test "langfuse: sessions past the 90-day trace TTL are not sent" {
  lf_setup
  "$SUBJECT" run
  : > "$BATS_TEST_TMPDIR/lf.posted"
  SO_NOW=$((SO_NOW + 91 * 86400)) run "$SUBJECT" langfuse --all
  assert_success
  assert_output --partial 'langfuse: nothing new'
}

@test "langfuse: a push sends at most SO_LF_MAX_ROWS rows, whole runs oldest first, and moves the mark, so a backlog drains across runs (ar-4272)" {
  lf_setup
  mkdir -p "$SO_OUT/proj"
  # three sessions from two runs: x1 alone at 10-18, x2 and x3 together at 10-19
  for r in 'x1 2026-10-18' 'x2 2026-10-19' 'x3 2026-10-19'; do
    jq -cn --arg s "sess-${r% *}" --arg o "${r#* }T00:00:00Z" --argjson e "$SO_NOW" \
      '{session_id: $s, project: "proj", observed: $o, updated_epoch: $e, prs_merged: 1, prs_closed_unmerged: 0, reverted_7d: 0}'
  done > "$SO_OUT/proj/2026-10.jsonl"
  SO_LF_MAX_ROWS=1 run "$SUBJECT" langfuse
  assert_success
  assert_output --partial 'langfuse: 4 score(s) for 1 session(s), 2 left for the next run (SO_LF_MAX_ROWS=1)'
  assert_equal "$(posted | jq -r .body.sessionId | sort -u | paste -sd,)" sess-x1
  assert_equal "$(mark)" 2026-10-18T00:00:00Z
  # the next push takes the next run whole, past the cap, so the mark never splits a run
  : > "$BATS_TEST_TMPDIR/lf.posted"
  SO_LF_MAX_ROWS=1 run "$SUBJECT" langfuse
  assert_success
  assert_output --partial 'for 2 session(s)'
  refute_output --partial 'left for the next run'
  assert_equal "$(posted | jq -r .body.sessionId | sort -u | paste -sd,)" sess-x2,sess-x3
  assert_equal "$(mark)" 2026-10-19T00:00:00Z
  : > "$BATS_TEST_TMPDIR/lf.posted"
  run "$SUBJECT" langfuse
  assert_output --partial 'langfuse: nothing new'
  [ ! -s "$BATS_TEST_TMPDIR/lf.posted" ]
}

@test "langfuse: a hand --all sends every row past the cap, so the mark it writes never moves back (ar-4272)" {
  lf_setup
  mkdir -p "$SO_OUT/proj"
  for r in 'x1 2026-10-18' 'x2 2026-10-19'; do
    jq -cn --arg s "sess-${r% *}" --arg o "${r#* }T00:00:00Z" --argjson e "$SO_NOW" \
      '{session_id: $s, project: "proj", observed: $o, updated_epoch: $e, prs_merged: 1, prs_closed_unmerged: 0, reverted_7d: 0}'
  done > "$SO_OUT/proj/2026-10.jsonl"
  SO_LF_MAX_ROWS=1 "$SUBJECT" langfuse >/dev/null
  SO_LF_MAX_ROWS=1 "$SUBJECT" langfuse >/dev/null
  assert_equal "$(mark)" 2026-10-19T00:00:00Z
  : > "$BATS_TEST_TMPDIR/lf.posted"
  SO_LF_MAX_ROWS=1 run "$SUBJECT" langfuse --all
  assert_success
  refute_output --partial 'left for the next run'
  assert_equal "$(posted | jq -r .body.sessionId | sort -u | paste -sd,)" sess-x1,sess-x2
  assert_equal "$(mark)" 2026-10-19T00:00:00Z
}

@test "langfuse: an SO_LF_MAX_ROWS that is not a whole number fails the push alone, sends nothing and keeps the mark" {
  lf_setup
  SO_LF_MAX_ROWS=0 run "$SUBJECT" run
  assert_success
  report | grep -q "langfuse: FAILED, SO_LF_MAX_ROWS='0' is not a whole number of rows"
  [ ! -s "$BATS_TEST_TMPDIR/lf.posted" ]
  [ -z "$(mark)" ]
}

@test "ledger: an item gets the summed cost and work time of the sessions it lists, and only a change is written" {
  queue_stub
  mkdir -p "$SO_OUT/proj"
  # A session observed before, with agent-panel time: not due, still counted.
  jq -cn '{session_id: "sess-old", project: "proj", observed: "2026-10-18T00:00:00Z", updated: 1, cost_usd: 2, time_use: {work_min: 30}}' > "$SO_OUT/proj/2026-10.jsonl"
  {
    jq -cn '{slug: "it-ab", sessions: "sess-a sess-b"}'
    jq -cn '{slug: "it-old", sessions: "sess-old sess-a"}'
    jq -cn '{slug: "it-unseen", sessions: "sess-nobody"}'
    jq -cn '{slug: "it-hand"}'
  } > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(sort "$SANDBOX/sets.log")" "$(printf 'set it-ab cost_usd=4\nset it-old cost_usd=3 work_min=30')"
  assert_equal "$(outcome)" WORKED
  # Already carrying those values, nothing is written again.
  { jq -cn '{slug: "it-ab", sessions: "sess-a sess-b", cost_usd: "4"}'; jq -cn '{slug: "it-old", sessions: "sess-old sess-a", cost_usd: "3", work_min: "30"}'; } > "$SANDBOX/items.jsonl"
  rm "$SANDBOX/sets.log"
  run "$SUBJECT" run --all
  assert_success
  [ ! -f "$SANDBOX/sets.log" ] || fail "wrote again: $(cat "$SANDBOX/sets.log")"
}

@test "ledger: an item whose sessions priced nothing gets no cost, never a 0" {
  queue_stub
  mkdir -p "$SO_OUT/proj"
  {
    jq -cn '{session_id: "sess-free", project: "proj", observed: "2026-10-18T00:00:00Z", updated: 1, cost_usd: null}'
    jq -cn '{session_id: "sess-paid", project: "proj", observed: "2026-10-18T00:00:00Z", updated: 1, cost_usd: 2}'
  } > "$SO_OUT/proj/2026-10.jsonl"
  {
    jq -cn '{slug: "it-free", sessions: "sess-free"}'
    jq -cn '{slug: "it-mixed", sessions: "sess-free sess-paid"}'
  } > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(cat "$SANDBOX/sets.log")" "set it-mixed cost_usd=2"
}

@test "ledger: a queue it cannot read changes nothing and the run still works" {
  export SO_QUEUE=false
  run "$SUBJECT" run
  assert_success
  assert_equal "$(outcome)" WORKED
  assert_equal "$(lines | wc -l)" 3
}

@test "langfuse: each judge verdict with a call session is one CATEGORICAL score, named for its agent, valued with its call" {
  lf_setup; judge_fixture
  run "$SUBJECT" run
  assert_success
  report | grep -q 'langfuse: 38 score(s) for 4 session(s); judge: 2 score(s)'
  assert_equal "$(judge_posted | wc -l)" 2
  run judge_posted
  assert_line --partial '"id":"jv:c1:ask-1","sessionId":"js-1","name":"ask-judge","value":"take-recommend"'
  assert_line --partial '"comment":"ship_deploy: landing is standing authorization"'
  assert_line --partial '"id":"jv:c2:p/agent/k1","sessionId":"js-2","name":"dispatch-judge","value":"skip"'
  assert_line --partial '"comment":"tier3: tier 3"'
  # the level rides on the same score as its tag, never a second score: the ask's, dispatch's tier
  assert_equal "$(judge_posted | jq -r '.body.metadata.level' | sort | paste -sd,)" "repo,tier 3"
  # every timestamp is UTC with a Z: Langfuse's datetime check rejects the ask's -0700 (ar-2148)
  assert_equal "$(posted | jq -r 'select(.body.dataType == "CATEGORICAL") | .timestamp' | sort | paste -sd,)" \
    "2026-10-19T17:00:00Z,2026-10-19T18:00:00Z"
  # its own mark: the latest verdict's epoch (11:00 at -07:00 is 18:00Z)
  assert_equal "$(cat "$AGENTCTL_STATE_DIR/session-outcomes/langfuse-judge-mark")" "$(date -d 2026-10-19T18:00:00Z +%s)"
}

@test "langfuse: a second run sends no judge score again, a new verdict goes alone, and no verdicts add nothing to the report" {
  lf_setup; judge_fixture
  "$SUBJECT" run
  : > "$BATS_TEST_TMPDIR/lf.posted"
  "$SUBJECT" run
  report | grep -q 'langfuse: nothing new$'
  [ ! -s "$BATS_TEST_TMPDIR/lf.posted" ]
  printf '%s\n' '{"project":"p","lane":"agent","key":"k4","verdict":"dispatch","rule":"fits","reason":"small","judge_call":"c4","at":"2026-10-19T12:00:00-07:00"}' >> "$SO_VERDICTS"
  printf '%s\n' '{"id":"c4","session_id":"js-4"}' >> "$AGENTCTL_CALLS"
  "$SUBJECT" run
  report | grep -q 'langfuse: nothing new; judge: 1 score(s)'
  assert_equal "$(judge_posted | jq -r .body.id)" jv:c4:p/agent/k4
  # a verdict with no level recorded carries no level key, rather than an empty one
  assert_equal "$(judge_posted | jq -c '.body.metadata | has("level")')" false
}

@test "langfuse: a failed judge push keeps its mark and says FAILED" {
  lf_setup; judge_fixture
  "$SUBJECT" run
  printf '%s\n' '{"project":"p","lane":"agent","key":"k4","verdict":"dispatch","rule":"fits","reason":"small","judge_call":"c4","at":"2026-10-19T12:00:00-07:00"}' >> "$SO_VERDICTS"
  printf '%s\n' '{"id":"c4","session_id":"js-4"}' >> "$AGENTCTL_CALLS"
  local before; before="$(cat "$AGENTCTL_STATE_DIR/session-outcomes/langfuse-judge-mark")"
  LF_CODE=500 "$SUBJECT" run
  report | grep -q '; judge: FAILED (HTTP 500) after 0 score(s), retried next run'
  assert_equal "$(cat "$AGENTCTL_STATE_DIR/session-outcomes/langfuse-judge-mark")" "$before"
}

@test "a session gets the item PRs it landed: its landed_by pairs, or all of an item it alone worked; another session's landing is not its (ar-2779)" {
  # NEGATIVE CONTROL: before ar-2779 a claude session got only the PRs its transcript printed, so sess-c read zero-merge.
  queue_stub
  {
    jq -cn '{slug: "solo", sessions: "sess-c", pr: "o/r#12"}'
    jq -cn '{slug: "pair", sessions: "sess-a sess-b", pr: "o/r#99", landed_by: "sess-b=o/r#99"}'
    jq -cn '{slug: "pair-old", sessions: "sess-a sess-c", pr: "o/r#11"}'
  } > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '[.prs[].number] | join(" ")')" '10'
  assert_equal "$(field b '[.prs[].number] | join(" ")')" '11 99'
  assert_equal "$(field c '[.prs[] | "\(.number) \(.state)"] | join(",")')" '12 MERGED'
}

@test "a trainee item with no landed_by credits its PR to the trainee session before the reviewer's, the run that left the diff, not the reviewer that landed it (ar-4750)" {
  # NEGATIVE CONTROL: before ar-4750 a two-session item with no landed_by credited neither session, so an approved trainee diff read as nothing landed.
  queue_stub
  jq -cn '{slug: "trn", sessions: "sess-a sess-c", pr: "o/r#11", trainee: "ocfree:beam"}' > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '[.prs[].number] | join(" ")')" '10 11'
  assert_equal "$(field c '[.prs[].number] | join(" ")')" ''
}

@test "an item's host-less ref in a repo the map keeps on Forgejo is read from the PR store under host/owner/repo (ar-2779)" {
  # NEGATIVE CONTROL: keyed o/audio as the item writes it, the claim was dropped as not in the PR store.
  fj_setup
  jq -n '{forges: {forgejo: "git.example.test"}, trackers: {audio: {forgejo: "o/audio"}}}' > "$SANDBOX/map.json"
  export SO_PROJECT_MAP="$SANDBOX/map.json"
  queue_stub
  jq -cn '{slug: "fj", sessions: "sess-c", pr: "o/audio#12"}' > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  refute_output --partial "claims dropped"
  assert_equal "$(field c '[.prs[] | "\(.repo)#\(.number) \(.state)"] | join(",")')" "git.example.test/o/audio#12 MERGED"
}

@test "class:the size and kind of the item's roadmap row go on its session's row; the item's type stands in for a row off the roadmap; no item, no class" {
  queue_stub
  export SO_ROADMAP=roadmap-stub
  printf '#!/usr/bin/env bash\n[ "$*" = "proj --json" ] || exit 9\necho %s\n' \
    "'[{\"rows\":[{\"id\":\"r1\",\"size\":\"m\",\"kind\":\"fix\"}]}]'" > "$SANDBOX/bin/roadmap-stub"
  chmod +x "$SANDBOX/bin/roadmap-stub"
  {
    jq -cn '{slug: "on-roadmap", row: "proj:r1", type: "feat", sessions: "sess-a"}'
    jq -cn '{slug: "off-roadmap", row: "proj:gone", type: "check", sessions: "sess-b"}'
  } > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '.class|tojson')" '{"size":"m","kind":"fix"}'
  assert_equal "$(field b '.class|tojson')" '{"size":null,"kind":"check"}'
  assert_equal "$(field c '.class|tojson')" 'null'
  # the item is gone from the queue: a re-observation keeps the class the last row had
  : > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run --all
  assert_success
  assert_equal "$(field a '.class|tojson')" '{"size":"m","kind":"fix"}'
}

@test "system: the area of the item's roadmap row goes on its session's row; a row with no area, a row off the roadmap and no item leave it null, and a re-observation keeps it" {
  # NEGATIVE CONTROL: only a row with a well-formed `type(area):` prefix scopes a session; the rest
  # read null (fleet-bench's _unscoped), never a role guessed from the item's type.
  queue_stub
  export SO_ROADMAP=roadmap-stub
  printf '#!/usr/bin/env bash\n[ "$*" = "proj --json" ] || exit 9\necho %s\n' \
    "'[{\"rows\":[{\"id\":\"r1\",\"size\":\"m\",\"kind\":\"fix\",\"area\":\"ci\"},{\"id\":\"r2\",\"size\":\"s\",\"kind\":\"untyped\",\"area\":\"\"}]}]'" > "$SANDBOX/bin/roadmap-stub"
  chmod +x "$SANDBOX/bin/roadmap-stub"
  {
    jq -cn '{slug: "scoped", row: "proj:r1", type: "feat", sessions: "sess-a"}'
    jq -cn '{slug: "bare", row: "proj:r2", type: "fix", sessions: "sess-b"}'
  } > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '.system|tojson')" '"ci"'
  assert_equal "$(field b '.system|tojson')" 'null'
  assert_equal "$(field c '.system|tojson')" 'null'
  : > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run --all
  assert_success
  assert_equal "$(field a '.system|tojson')" '"ci"'
}

@test "projects: a session's queue items' projects count, so worst --project reaches a project that shares the checkout" {
  queue_stub
  # two items on one session (one in its own project, one empty, one absent) and a second sibling
  {
    jq -cn '{slug: "x", project: "sibling", sessions: "sess-b"}'
    jq -cn '{slug: "y", project: "proj", sessions: "sess-b"}'
    jq -cn '{slug: "z", project: "", sessions: "sess-b"}'
    jq -cn '{slug: "w", sessions: "sess-b"}'
    jq -cn '{slug: "v", project: "other", sessions: "sess-b"}'
  } > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field b '.projects | join(",")')" "other,proj,sibling"
  assert_equal "$(field b .project)" "proj"
  run "$SUBJECT" worst --project sibling --days 7 -n 5
  assert_success
  assert_output --partial '`sess-b`'
  refute_output --partial 'sess-c'
}

@test "class: an unreadable roadmap does not stop the run; the kind falls back to the item's type" {
  queue_stub
  export SO_ROADMAP=false
  jq -cn '{slug: "x", row: "proj:r1", type: "fix", sessions: "sess-a"}' > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '.class|tojson')" '{"size":null,"kind":"fix"}'
}

@test "class: a session observed after the day its item closed still gets the item; the queue is read back a week before the oldest due session (ar-4750)" {
  # NEGATIVE CONTROL: `list --state all` alone reads only today's done items, so before ar-4750 a
  # session observed the day after its item closed had no item and no class (a landed trainee item
  # read unclassed). This queue serves its items only to a list given --since.
  export SO_QUEUE=queue-since SO_ROADMAP=false
  printf '#!/usr/bin/env bash\ncase "$1" in\n  list) echo "$*" >> %q/list.args; [[ " $* " == *" --since "* ]] || exit 0; cat %q/items.jsonl ;;\n  set) ;;\n  *) exit 9 ;;\nesac\n' \
    "$SANDBOX" "$SANDBOX" > "$SANDBOX/bin/queue-since"
  chmod +x "$SANDBOX/bin/queue-since"
  jq -cn '{slug: "closed-before", type: "fix", sessions: "sess-a"}' > "$SANDBOX/items.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '.items | join(" ")')" 'closed-before'
  assert_equal "$(field a '.class|tojson')" '{"size":null,"kind":"fix"}'
  run grep -c -- "^list --json --state all --since $(date -u -d "@$((STOP - 7 * 86400))" +%F)\$" "$SANDBOX/list.args"
  assert_output 1
}

@test "the harness is what the launcher recorded: claude on a spilled item's account try, a legacy row by the item and the map" {
  queue_stub
  export SO_HARNESSES="$SANDBOX/harnesses.json"
  jq -n '{harnesses: {"lazer-reserve": {launcher: "claude-lazer"}}}' > "$SO_HARNESSES"
  {
    jq -cn '{slug: "spilled", agent: "lazer-reserve", sessions: "sess-a sess-b sess-c sess-e sess-f"}'
  } > "$SANDBOX/items.jsonl"
  mkdir -p "$HOME/.claude-personal/projects/p"
  cp "$TR/c.jsonl" "$HOME/.claude-personal/projects/p/c.jsonl"
  # a: the reserve run; b: the item's first try on an account, which records claude; c: a row from
  # before the record, under another account's config dir; d: a hand `cl --lazer` on no item; e: a
  # row from before the record under ~/.claude takes the gateway agent; f: one an earlier run gave a
  # harness keeps it, though the item's agent and the map say otherwise.
  mkdir -p "$SO_OUT/proj"
  jq -cn '{session_id: "sess-f", harness: "claude", updated_epoch: 1}' > "$SO_OUT/proj/2026-11.jsonl"
  jq -c --arg tc "$HOME/.claude-personal/projects/p/c.jsonl" '
    if .session_id == "sess-a" then . + {harness: "lazer-reserve"}
    elif .session_id == "sess-b" then . + {harness: "claude"}
    elif .session_id == "sess-c" then .transcript = $tc
    else . + {harness: "claude-lazer"} end
    | ., (select(.session_id == "sess-d") | (.session_id = "sess-e", .session_id = "sess-f") | del(.harness))' \
    "$SO_SESSIONS/proj/sessions.jsonl" > "$SANDBOX/reg" && mv "$SANDBOX/reg" "$SO_SESSIONS/proj/sessions.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a .harness) $(field b .harness) $(field c .harness) $(field d .harness) $(field e .harness) $(field f .harness)" 'lazer-reserve claude claude claude-lazer lazer-reserve claude'
  # the same rule over old outcomes rows: under ~/.claude keeps the gateway agent, another account does not
  jq -cn '{slug: "spilled", agent: "lazer-reserve", sessions: "old-gw old-acct"}' > "$SANDBOX/items.jsonl"
  mkdir -p "$SO_OUT/old"
  { jq -cn '{session_id: "old-gw", account: "claude"}'; jq -cn '{session_id: "old-acct", account: "claude-personal"}'; } > "$SO_OUT/old/2026-11.jsonl"
  run "$SUBJECT" backfill-harness 2026-11
  assert_success
  assert_equal "$(jq -r .harness "$SO_OUT/old/2026-11.jsonl" | paste -sd' ')" 'lazer-reserve claude'
}

@test "rework: a fix that rewrites a merged PR's lines and names it counts candidate and verified; a fetch that fails is reported" {
  rework_repo fix
  run "$SUBJECT" run
  assert_success
  assert_output --partial "rework: o/r not fetched"
  assert_equal "$(field a '.rework | tojson')" '{"measured":1,"candidate_7d":1,"verified_30d":1}'
  assert_equal "$(field a '.prs[0].rework | {seen_days, candidate, verified, n: (.fixes | length), days: .fixes[0].days, named: .fixes[0].named} | tojson')" \
    '{"seen_days":0,"candidate":true,"verified":true,"n":1,"days":0.5,"named":true}'
  assert_equal "$(field b .rework)" null   # PR 11 has no merge commit to read
  run "$SUBJECT" card sess-a
  assert_output --partial "rework 1 candidate, 1 verified of 1"
}

@test "rework negative control: a repo with no fix commits scores 0; a project map with no clone leaves it unmeasured" {
  rework_repo
  "$SUBJECT" run
  assert_equal "$(field a '.rework | tojson')" '{"measured":1,"candidate_7d":0,"verified_30d":0}'
  rm -rf "$SO_OUT"; printf '{}' > "$SO_PROJECT_MAP"
  "$SUBJECT" run
  assert_equal "$(field a .rework)" null
}

@test "rework: a session with a merged PR is observed once more at 30d, and not after its band" {
  rework_repo fix
  SO_NOW=$((STOP + 8 * 86400)) "$SUBJECT" run
  run env SO_NOW=$((STOP + 31 * 86400)) "$SUBJECT" run
  assert_output --partial "observed 2 session(s)"   # A and B merged; C and D did not
  assert_equal "$(field a .rework_settled)" true
  assert_equal "$(field c .rework_settled)" false
  # B's PR has no merge commit to measure, so B is not settled and is read again the next night
  assert_equal "$(field b .rework_settled)" false
  run env SO_NOW=$((STOP + 32 * 86400)) "$SUBJECT" run
  assert_output --partial "observed 1 session(s)"
  # past 30d + the 7d band, a session never seen settled is not reprocessed
  rm -rf "$SO_OUT"
  SO_NOW=$((STOP + 8 * 86400)) "$SUBJECT" run
  run env SO_NOW=$((STOP + 40 * 86400)) "$SUBJECT" run
  refute_output --partial "observed 2"
}

@test "rework DIR: the repo-wide count, and --sample prints the verified pair" {
  rework_repo fix
  # a later commit, so the feat is 7d older than the newest one and joins the candidate base
  printf 'x\n' > "$R/b.sh"; git -C "$R" add b.sh; c $((STOP + 10 * 86400)) "chore: later"
  git -C "$R" update-ref refs/remotes/origin/main HEAD
  run "$SUBJECT" rework "$R" --days 30 --until @$((STOP + 20 * 86400)) --sample 5
  assert_success
  assert_line --partial "3 commits over 30 days"
  assert_line --partial "candidate: 1 of 1 non-fix commits older than 7d"
  assert_line --partial "verified:  0 of 0 non-fix commits older than 30d"
  assert_line --partial "${FEAT:0:10} feat: a (#10) <- "
  run "$SUBJECT" rework "$R" --days 0
  assert_failure 2
  run timeout 10 "$SUBJECT" rework "$R" --days
  assert_failure 2
}

@test "rework: a fix that only moves a file rewrites no line, so the change is no candidate" {
  rework_repo move
  "$SUBJECT" run
  assert_equal "$(field a '.rework | tojson')" '{"measured":1,"candidate_7d":0,"verified_30d":0}'
}

@test "rework: a fix that only regenerates a lockfile rewrites no code line, so the change is no candidate" {
  rework_repo lock
  "$SUBJECT" run
  assert_equal "$(field a '.rework | tojson')" '{"measured":1,"candidate_7d":0,"verified_30d":0}'
}

@test "lessons: held, recurring, no-baseline, thin and early from the windows before and after; whole windows only are cached" {
  lessons_fixture
  run "$SUBJECT" lessons --days 3 --json
  assert_success
  run jq -c '[.lessons[] | [.claim[0:12], .verdict, .before.hits, .before.sessions, .after.hits, .after.sessions]], [.held, .recurring, .no_baseline, .thin, .early, .dream_lessons, .dream_with_sig]' <<<"$output"
  assert_line '[["chmod 777 op","recurring",1,2,1,2],["docker prune","early",1,1,null,null],["Push tags on","thin",1,1,0,1],["Never killal","held",1,2,0,2],["Never rm -rf","no-baseline",0,2,0,2]]'
  assert_line '[1,1,1,1,1,2,1]'
  # the after window of the 10-18 lesson is not whole, so it is not cached; the other nine are
  assert_equal "$(wc -l < "$SO_OUT/lesson-effect.jsonl")" 9
  run "$SUBJECT" lessons --days 3
  assert_line --partial '| held | proj | 2026-10-10 | 1/2 50% | 0/2 0% | Never killall node'
  assert_line '1 held, 1 recurring, 1 no-baseline, 1 thin, 1 early (3d windows); 1 of 2 dream-sweep lessons carry a sig'
}

@test "lessons: a cached window is not scanned again; --cached reads only the cache; a bad arg is usage" {
  lessons_fixture
  run "$SUBJECT" lessons --cached --days 3 --json
  assert_success
  assert_equal "$(jq -c '[.held, .recurring, .early]' <<<"$output")" '[0,0,5]'
  "$SUBJECT" lessons --days 3 >/dev/null
  rm "$TR/l/s3.jsonl"   # the chmod recurrence: gone from disk, still in the cache
  run "$SUBJECT" lessons --days 3 --json
  assert_equal "$(jq -c '[.held, .recurring]' <<<"$output")" '[1,1]'
  assert_equal "$(wc -l < "$SO_OUT/lesson-effect.jsonl")" 9
  run "$SUBJECT" lessons --days 0
  assert_failure 2
}

@test "links: a PR whose body names the session's link, or its subagent's, is its PR, attributed by changed path" {
  link_fixture
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field a '[.prs[] | "\(.number):\(.project)"] | join(",")')" "10:null,20:app1,21:proj"
  assert_equal "$(field a .prs_merged)" 3
  assert_equal "$(field a '.project + " " + (.projects | join(","))')" "proj app1,proj"
  assert_equal "$(field c '.prs | length')" 0   # a link quoted in a string is not C's
  # worst --project reaches a session of another project through its PRs: B (a revert, so it has
  # friction) ran in proj and its linked #25 changed app1; C has friction and no app1 PR.
  link session_BBB >> "$TR/b.jsonl"
  add_prs '[{number: 25, state: "MERGED", title: "feat: b app1", mergedAt: "2026-10-19T06:00:00Z", mergeCommit: {oid: $o}, body: "https://claude.ai/code/session_BBB"}]' --arg o "$O20"
  SO_NOW=$((SO_NOW + 60)) "$SUBJECT" run --all
  run "$SUBJECT" worst --project app1 --days 30
  assert_output --partial '`sess-b`'
  refute_output --partial '`sess-c`'
  run "$SUBJECT" worst --project proj --days 30
  assert_output --partial '`sess-c`'
}

@test "links: a cloud session split evenly between projects goes to the one with more PRs overall" {
  link_fixture
  jq '.trackers.zz = {repo: "proj", path: "zz"}' "$SANDBOX/map.json" > "$SANDBOX/m" && mv "$SANDBOX/m" "$SANDBOX/map.json"
  O26=$(c "feat: zz (#26)" zz/notes); O27=$(c "docs: notes (#27)" docs/notes)   # #27 is under no app: proj
  add_prs '[{number: 26, state: "MERGED", title: "feat: zz", mergedAt: "2026-10-19T07:00:00Z", mergeCommit: {oid: $a}, body: "https://claude.ai/code/session_CLOUD"},
            {number: 27, state: "MERGED", title: "docs: notes", mergedAt: "2026-10-19T08:00:00Z", mergeCommit: {oid: $b}, body: "https://claude.ai/code/session_CLOUD"}]' \
    --arg a "$O26" --arg b "$O27"
  run "$SUBJECT" run
  assert_success
  # one merged PR each for app2, zz and proj; the open #24 counts for proj, so proj wins over the
  # alphabetically last zz
  assert_equal "$(jq -r 'select(.harness == "claude-cloud") | .project + " " + (.projects | join(","))' "$SO_OUT"/proj/2026-10.jsonl)" "proj app2,proj,zz"
}

@test "links: a link no transcript recorded is a cloud session's line, under the app its PRs changed; an old one gets none" {
  link_fixture
  run "$SUBJECT" run
  assert_success
  assert_equal "$(jq -r '[.session_id, .project, .harness, .prs_merged, .prs_open, (.projects | join(","))] | join(" ")' "$SO_OUT"/app2/2026-10.jsonl)" \
    "session_CLOUD app2 claude-cloud 1 1 app2"
  assert_equal "$(jq -r '[.prs[] | "\(.number):\(.project)"] | join(",")' "$SO_OUT"/app2/2026-10.jsonl)" "22:app2,24:null"
  ! grep -rq session_OLD "$SO_OUT" || fail "a link merged outside the band got a line"
  SO_NOW=$((SO_NOW + 60)) run "$SUBJECT" run
  assert_equal "$(cat "$SO_OUT"/app2/*.jsonl | wc -l)" 1   # seen, nothing changed: not observed again
  SO_NOW=$((SO_NOW + 7 * 86400)) run "$SUBJECT" run
  assert_equal "$(jq -s 'last | .final' "$SO_OUT"/app2/2026-10.jsonl)" true
}

@test "links: a clone repo no due session names that cannot be listed is skipped and reported" {
  link_fixture
  X="$SANDBOX/x"; git init -q -b main "$X"; git -C "$X" remote add origin git@github.com:o/x.git
  jq --arg d "$X" '.paths[$d] = "xproj"' "$SANDBOX/map.json" > "$SANDBOX/m" && mv "$SANDBOX/m" "$SANDBOX/map.json"
  touch "$GH_FIXTURE/prs.o-x.fail"
  run "$SUBJECT" run
  assert_success
  assert_output --partial "1 clone repo(s) unlisted, last o/x"
  assert_equal "$(field a '[.prs[].number] | join(",")')" "10,20,21"
}

@test "links: an unreadable transcript makes no cloud line, since a link in it would read as one" {
  link_fixture
  link session_CLOUD > "$TR/locked.jsonl"; chmod 000 "$TR/locked.jsonl"
  run "$SUBJECT" run
  chmod 644 "$TR/locked.jsonl"
  assert_success
  [ ! -d "$SO_OUT/app2" ] || fail "a cloud line was made with a transcript unread"
  assert_output --partial "a transcript unreadable, cloud sessions unread"
}

@test "links: a transcript root holding no link at all is read, not unreadable" {
  link_fixture
  mkdir -p "$SANDBOX/nolinks"; echo '{}' > "$SANDBOX/nolinks/x.jsonl"
  SO_TRANSCRIPT_ROOTS="$SANDBOX/nolinks" run "$SUBJECT" run
  assert_success
  refute_output --partial "cloud sessions unread"
  [ -d "$SO_OUT/app2" ] || fail "the cloud session got no line"
}

@test "links negative control: with no transcript root to read, no link becomes a cloud line, and the report says so" {
  link_fixture
  SO_TRANSCRIPT_ROOTS="$SANDBOX/none" run "$SUBJECT" run
  assert_success
  [ ! -d "$SO_OUT/app2" ] || fail "a cloud line was made without knowing the local links"
  assert_equal "$(field a '[.prs[].number] | join(",")')" "10,20,21"   # the due session's own links still join
  assert_output --partial "no transcript root, cloud sessions unread"
}

@test "forgejo auth: a fleet worker's token file answers when rbw has no entry; with neither, rc 1 names the sources" {
  unset FORGEJO_TOKEN
  printf '#!/bin/sh\nexit 1\n' > "$SANDBOX/bin/rbw-none"; chmod +x "$SANDBOX/bin/rbw-none"
  mkdir -p "$HOME/.config/forgejo"; echo worker-tok > "$HOME/.config/forgejo/token"
  run bash -c '. "$SO_LIB_DIR/session-outcomes.sh"; SO_FORGEJO_HOSTS=git.example.test SO_RBW="$1"
    so_forgejo_auth git.example.test/o/r && printf "%s\n" "$SO_FORGEJO_TOKEN"' _ "$SANDBOX/bin/rbw-none"
  assert_success; assert_output worker-tok
  rm "$HOME/.config/forgejo/token"
  run bash -c '. "$SO_LIB_DIR/session-outcomes.sh"; SO_FORGEJO_HOSTS=git.example.test SO_RBW="$1"
    so_forgejo_auth git.example.test/o/r; echo "rc=$? $SO_FORGEJO_ERR"' _ "$SANDBOX/bin/rbw-none"
  assert_output --partial 'rc=1 no token: FORGEJO_TOKEN unset'
  assert_output --partial 'rbw forgejo_repo_admin unread, git.example.test/o/r unread'
}

@test "pruned transcript writes prs null and prs_merged null, not [] and 0; queue landed PR still counts" {
  jq -cn --arg t "$TR/missing.jsonl" --argjson u "$STOP" \
    '{session_id: "sess-p1", project: "proj", transcript: $t, title: "pruned 1", updated: $u, edits: 1, cost_usd: 1, tokens: {total: 100}}' \
    >> "$SO_SESSIONS/proj/sessions.jsonl"
  jq -cn --arg t "$TR/missing2.jsonl" --argjson u "$STOP" \
    '{session_id: "sess-p2", project: "proj", transcript: $t, title: "pruned 2", updated: $u, edits: 1, cost_usd: 1, tokens: {total: 100}}' \
    >> "$SO_SESSIONS/proj/sessions.jsonl"
  cat > "$SANDBOX/bin/queue-stub" <<'STUB'
#!/usr/bin/env bash
[ "$1" = list ] || exit 2
echo '{"slug":"q-p2","project":"proj","agent":"claude","pr":"o/r#10","sessions":"sess-p2","landed_by":"sess-p2=o/r#10"}'
STUB
  chmod +x "$SANDBOX/bin/queue-stub"
  export SO_QUEUE=queue-stub
  run "$SUBJECT" run
  assert_success
  assert_equal "$(field p1 '[.transcript, .prs, .prs_merged, .prs_open, .prs_closed_unmerged, .reverted_7d] | tojson')" '[false,null,null,null,null,null]'
  assert_equal "$(field p2 '[.transcript, (.prs | length), .prs_merged] | tojson')" '[false,1,1]'
  run "$SUBJECT" card sess-p1
  assert_success
  assert_output --partial 'PRs unknown'
  assert_output --partial 'unknown (no transcript)'
}

@test "langfuse: pruned transcript skips null PR scores and deletes stale score ids; 404 is absent, 500 holds the mark" {
  lf_setup
  cat > "$SANDBOX/bin/curl-lf-del" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
out="" body="" method="POST" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -X) method="$2"; shift ;;
    --data-binary) body="${2#@}"; shift ;;
    http://*) url="$1" ;;
  esac
  shift
done
if [ "$method" = DELETE ]; then
  printf '%s\n' "$url" >> "$BATS_TEST_TMPDIR/lf.deleted"
  printf '' > "$out"
  printf '%s' "${LF_DEL_CODE:-204}"
  exit 0
fi
cat "$body" >> "$BATS_TEST_TMPDIR/lf.posted"; echo >> "$BATS_TEST_TMPDIR/lf.posted"
printf '{"successes":[],"errors":[]}' > "$out"
printf '%s' "${LF_CODE:-207}"
STUB
  chmod +x "$SANDBOX/bin/curl-lf-del"
  export SO_CURL=curl-lf-del
  jq -cn --arg t "$TR/missing.jsonl" --argjson u "$STOP" \
    '{session_id: "sess-p1", project: "proj", transcript: $t, title: "pruned", updated: $u, edits: 1, cost_usd: 1, tokens: {total: 100}}' \
    >> "$SO_SESSIONS/proj/sessions.jsonl"
  run "$SUBJECT" run
  assert_success
  assert_equal "$(posted | jq -r 'select(.body.sessionId == "sess-p1") | .body.name' | grep -c -E '^(prs_merged|prs_closed_unmerged|reverted_7d)$')" 0
  assert_equal "$(sort "$BATS_TEST_TMPDIR/lf.deleted")" "$(printf '%s\n' \
    'http://langfuse.test/api/public/scores/so:sess-p1:prs_closed_unmerged' \
    'http://langfuse.test/api/public/scores/so:sess-p1:prs_merged' \
    'http://langfuse.test/api/public/scores/so:sess-p1:reverted_7d')"
  report | grep -q '3 deleted'
  [ -n "$(mark)" ]
  # 202 is Langfuse's real answer ("Score deletion queued successfully"), a deletion like 204 (ar-4283)
  : > "$BATS_TEST_TMPDIR/lf.deleted"
  LF_DEL_CODE=202 run "$SUBJECT" langfuse --all
  assert_success
  assert_output --partial '3 deleted'
  refute_output --partial 'FAILED'
  # 404 is treated as already absent
  : > "$BATS_TEST_TMPDIR/lf.deleted"
  LF_DEL_CODE=404 run "$SUBJECT" langfuse --all
  assert_success
  refute_output --partial 'deleted'
  # 500 on delete fails and does not advance the mark
  rm -f "$AGENTCTL_STATE_DIR/session-outcomes/langfuse-mark"
  LF_DEL_CODE=500 run "$SUBJECT" langfuse
  assert_success
  assert_output --partial 'langfuse: FAILED (HTTP 500)'
  [ -z "$(mark)" ]
}
