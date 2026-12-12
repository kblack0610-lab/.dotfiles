# shellcheck shell=bash
# Sourced, never executed (SC2148).
#
# forge-pr.sh - read one PR from the forge its repo lives on: so_pr_view (gh for a GitHub repo, Forgejo's
# API in gh's shape for a Forgejo one), so_branch_prs, so_pr_dir and the so_forgejo_* calls under them.
# Split out of session-outcomes.sh, which still sources it, so agent-queue's pr: hold reads a PR without
# loading the transcript scan (its jq tables and two jq forks, about 40 ms of every call; ar-8600).
# Needs origin-repo.sh (so_forge_remote, so_forgejo_hosts) and, for so_map_forgejo, project-name.sh.

_FORGE_PR_LIB="${SO_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")}"
# shellcheck source=origin-repo.sh
declare -F so_forgejo_hosts >/dev/null || . "$_FORGE_PR_LIB/origin-repo.sh" || return 1

# SO_FORGEJO_ERR says why a Forgejo read failed: rc 1 = no token or the read failed (worth a retry),
# rc 2 = the host is not listed (never called). Seams: SO_CURL SO_RBW.
SO_FORGEJO_PAGE=50   # Forgejo's MAX_RESPONSE_ITEMS caps every list page at 50, whatever limit asks for
SO_FORGEJO_TOKEN=""
# so_forgejo_pr HOST/OWNER/REPO NUMBER - one PR in the `gh pr view --json
# state,headRefName,headRefOid,body,createdAt,mergedAt,additions,deletions,mergeCommit` shape. headRefName is `#N`, the
# branch the run ledger files a Forgejo PR's runs under (schedules-sync forgejo_rows); the API's
# head.ref reads refs/pull/N/head once the branch is deleted. Why it failed goes to stderr. Fails 3 when
# the forge says the PR does not exist: pulls/N is a 404 while the repo's pull list still reads, since
# Forgejo also answers 404 for a private repo the token cannot see. The forge lost home-config ~#940-960
# and bnb-game-servers #47-48 (merged 2026-11-14; the PR store still holds them), and each one failed
# a whole fleet-bench review (ar-5951).
so_forgejo_pr() {
  local repo="$1" n="$2" pr err rc=1
  so_forgejo_auth "$repo" || { printf '%s\n' "$SO_FORGEJO_ERR" >&2; return 1; }
  err=$(mktemp) || return 1
  pr="$(so_forgejo_get "$repo" "pulls/$n" 2>"$err")" || {
    # Forgejo's own 404 is JSON with a .message; a proxy's is not, so it stays a failed read
    grep -q 'returned error: 404' "$err" && jq -e '.message' <<<"$pr" >/dev/null 2>&1 &&
      so_forgejo_get "$repo" "pulls?limit=1" >/dev/null 2>&1 && rc=3
    [ "$rc" -eq 3 ] || cat "$err" >&2
    rm -f "$err"; return "$rc"
  }
  cat "$err" >&2; rm -f "$err"
  jq -c '{state: (if .merged then "MERGED" elif .state == "open" then "OPEN" else "CLOSED" end),
          headRefName: "#\(.number)", headRefOid: .head.sha, body, createdAt: .created_at, mergedAt: .merged_at,
          additions, deletions, mergeCommit: (if .merge_commit_sha then {oid: .merge_commit_sha} else null end)}' <<<"$pr"
}

# so_forgejo_checks HOST/OWNER/REPO SHA - the commit's statuses as gh's statusCheckRollup, [{state, name,
# detailsUrl}], so pr-ci.sh CI_JQ reads them unchanged: a Forgejo status is pending, success, warning, error
# or failure, and warning is a pass (Forgejo's own combined state does not fail on it). It reads every post
# (commits/SHA/statuses, paged) and keeps the newest (highest id) of each context and Actions run (the
# /actions/runs/N in target_url; a status with none is one per context); CI_JQ then keeps only each
# context's newest run. The combined commits/SHA/status keeps whichever post came last, so on home-config
# PR #1521 (head 1fbd16c8) run 5863 re-posted its red zomboid-scripts at 13:18:59, after run 5864's green
# at 13:14:08, and agent-land refused a head whose newer run was green (2026-11-25, ar-5884). A failed
# page fails the read, which callers retry as a lost one. After so_forgejo_auth.
# Each entry keeps its context too, so pr-ci.sh's CI_JQ drops agent-land's REVIEW_CONTEXT verdict here
# as it does on GitHub.
so_forgejo_checks() {
  local all
  all=$(so_forgejo_statuses "$1" "$2") || return 1
  jq -c 'map(. + {_run: ((.target_url // "") | capture("/actions/runs/(?<r>[0-9]+)").r // null)})
    | group_by([.context, ._run]) | map(max_by(.id))
    | map({state: (.status | ascii_upcase | if . == "WARNING" then "SUCCESS" else . end), name: .context, context, detailsUrl: .target_url})' <<<"$all"
}
# so_forgejo_statuses <repo> <sha> -> every commit status on <sha> as one JSON array, all pages; a failed
# page fails the read. After so_forgejo_auth.
so_forgejo_statuses() {
  local page=1 got all=''
  while :; do
    got="$(so_forgejo_get "$1" "commits/$2/statuses?limit=$SO_FORGEJO_PAGE&page=$page")" || return 1
    all+="$got"$'\n'
    [ "$(jq length <<<"$got")" -ge "$SO_FORGEJO_PAGE" ] || break
    page=$((page + 1))
  done
  jq -cs 'add // []' <<<"$all"
}

# so_pr_view <owner/repo#N or N> <checkout> <fields> <jq> -> <jq> over the PR's <fields>, as `gh pr view -q`
# prints it; fails when its forge cannot be read, 3 when gh says the PR does not exist (so_gh_pr_view).
# The one forge rule for reading a recorded PR
# (fleet-dispatch item_pr_state, agent-queue pr_state). A checkout that lands on Forgejo (so_forgejo_repo,
# home-config) is read from that forge's API in gh's shape (so_forgejo_pr,
# so_forgejo_checks): gh sees only its GitHub mirror, which has no PRs, so fix-traefik's reap logged
# "could not read" on every pass for two days (270 lines, 2026-11-08 to 11-10), and agent-queue's pr:
# holds spent 5,241 failed REST calls on 2026-11-14. There <fields> is fixed: <jq> sees only what
# so_forgejo_pr gives, plus statusCheckRollup when <fields> names it (else the status read is skipped).
# The forge is so_ref_forgejo's: the one the ref names, else the one the checkout lands on. On Forgejo the
# PR is the number on that Forgejo remote; else gh reads the repo the ref names, or a bare number from the checkout.
so_pr_view() {
  local n=${1##*#} repo pr ci rc=0
  repo=$(so_ref_forgejo "$1" "$2") || rc=$?
  if [ "$rc" -eq 2 ]; then return 1
  elif [ "$rc" -eq 0 ]; then
    # Authed in this shell, so the token is read once and both reads below carry it (each $(...) is a subshell).
    so_forgejo_auth "$repo" && pr=$(so_forgejo_pr "$repo" "$n" 2>/dev/null) || return 1
    [[ ",$3," == *,statusCheckRollup,* ]] || { jq -r "$4" <<<"$pr"; return; }
    ci=$(so_forgejo_checks "$repo" "$(jq -r .headRefOid <<<"$pr")" 2>/dev/null) || return 1
    # bounded: one PR check summary
    jq -r --argjson ci "$ci" ".statusCheckRollup = \$ci | $4" <<<"$pr"
  elif [[ "$1" == */*#* ]]; then so_gh_pr_view "$(so_repo_here "$2" "${1%#*}" && echo 1)" "$n" "$3" "$4" -R "${1%#*}"
  else [ -n "$2" ] && (cd "$2" && so_gh_pr_view 1 "$n" "$3" "$4")
  fi
}

# so_ref_forgejo <ref> <checkout> -> HOST/OWNER/REPO to read <ref> on, with so_forgejo_repo's rc (1: gh).
# A ref is the owner/repo of its PR's URL, case and all, so a remote of <checkout> whose URL names exactly
# that repo names the ref's forge, whichever forge the checkout lands on now: .dotfiles-private flipped to
# Forgejo and its GitHub-era ref Kblack0610/.dotfiles-private#1488 was read as Forgejo PR 1488, so reap
# logged "could not read PR" and the item sat in running from 2026-12-01 (ar-7566); forge-failover is the
# same in reverse. Only a remote on a so_forgejo_hosts host or a GitHub host (host_is_github) names a
# forge, so no token goes to a host not listed. Case is the forge's mark (Kblack0610 on GitHub, kblack0610
# on Forgejo), so the match is exact: a case-blind one names both remotes. A ref no such remote names
# exactly, or one remotes on both forges name, and a bare number are read where the checkout lands (so_forgejo_repo).
# A GitHub-named ref on a Forgejo-canonical clone with no Forgejo remote stays rc 2, unread: a mirror-only
# clone cannot tell a pre-flip PR from a mirror ref (agent_queue_job_front.bats, "a Forgejo-canonical PR").
# With no checkout there is no remote, so the project map names the forge (so_map_forgejo): audio is not
# cloned on razer-laptop, and its kblack0610/audio#20 went to gh, "Could not resolve to a Repository" (au-33).
so_ref_forgejo() {
  local url host hosts fj='' gh=''
  if [[ "$1" == */*#* ]] && [ -n "$2" ]; then
    hosts=" $(so_forgejo_hosts) "
    while read -r _ url; do
      [ "$(url_repo "$url")" = "${1%#*}" ] || continue
      host=$(url_host "$url")
      if [ -n "$host" ] && [[ "$hosts" == *" $host "* ]]; then fj="$host/${1%#*}"
      elif [ -n "$host" ] && host_is_github "$host"; then gh=1; fi
    done < <(git -C "$2" config --get-regexp '^remote\..*\.url$' 2>/dev/null)
    if [ -n "$fj" ] && [ -z "$gh" ]; then printf '%s\n' "$fj"; return 0; fi
    if [ -z "$fj" ] && [ -n "$gh" ]; then so_forgejo_repo "$2" >/dev/null || [ $? -ne 2 ] || return 2; return 1; fi
  fi
  if [[ "$1" == */*#* ]] && [ -z "$2" ]; then so_map_forgejo "${1%#*}"; return; fi
  so_forgejo_repo "$2"
}

# so_map_forgejo <owner/repo> -> HOST/OWNER/REPO when a tracker of the project map (project_map_file, from
# project-name.sh, which so_pr_dir's callers source) has that `forgejo` slug exactly, on its forges.forgejo
# host and that host is on so_forgejo_hosts; rc 1 otherwise (gh). Exact, and listed hosts only, as
# so_ref_forgejo matches remotes: case is the forge's mark.
so_map_forgejo() {
  local map out
  declare -F project_map_file >/dev/null && map=$(project_map_file) && [ -f "$map" ] || return 1
  out=$(jq -er --arg r "$1" '(.forges.forgejo // "") as $h | select($h != "")
    | first((.trackers // {})[] | objects | select(.forgejo == $r)) | "\($h)/\($r)"' "$map" 2>/dev/null) || return 1
  [[ " $(so_forgejo_hosts) " == *" ${out%%/*} "* ]] || return 1
  printf '%s\n' "$out"
}

# so_branch_prs <checkout> <branch> [sha] -> a JSON array [{number, state, headRefOid, repo}] of the PRs (any
# state, oldest first) whose head is <branch>, read as so_pr_view reads: a checkout that lands on Forgejo
# (so_forgejo_repo) from its forge's API (gh sees only the GitHub mirror, which has none), else gh from the checkout. repo is owner/repo as
# a recorded pr: names it. Forgejo has no head filter, so its list is paged newest first (SO_BRANCH_PR_PAGES
# pages) to the end; its head.ref reads refs/pull/N/head once the branch is deleted (so_forgejo_pr), so a
# PR whose head is <sha> also counts then. Fails when the forge cannot be read: [] is "no such PR".
# It reads the forge live, never the PR store: dispatch asks it about a PR opened seconds ago (pr-state row).
# fleet-dispatch branch_pr reads its item's PR through it.
SO_BRANCH_PR_PAGES=10
so_branch_prs() {
  local repo prs page=1 got all='' rc=0
  repo=$(so_forgejo_repo "$1") || rc=$?
  if [ "$rc" -eq 2 ]; then return 1
  elif [ "$rc" -eq 0 ]; then
    so_forgejo_auth "$repo" || return 1
    while [ "$page" -le "$SO_BRANCH_PR_PAGES" ]; do
      got=$(so_forgejo_get "$repo" "pulls?state=all&limit=$SO_FORGEJO_PAGE&page=$page" 2>/dev/null) || return 1
      all+="$got"$'\n'
      [ "$(jq length <<<"$got" 2>/dev/null || echo 0)" -ge "$SO_FORGEJO_PAGE" ] || break
      page=$((page + 1))
    done
    jq -cse --arg b "$2" --arg sha "${3:-}" 'add // [] | [.[]
      | select(.head.ref == $b or ($sha != "" and (.head.ref | startswith("refs/pull/")) and .head.sha == $sha))
      | {number, state: (if .merged then "MERGED" elif .state == "open" then "OPEN" else "CLOSED" end),
         headRefOid: .head.sha, repo: .base.repo.full_name}] | sort_by(.number)' <<<"$all"
  else
    prs=$(cd "$1" && gh pr list --head "$2" --state all --json number,url,state,headRefOid 2>/dev/null) || return 1
    jq -ce '[.[] | {number, state, headRefOid, repo: (.url | capture("github.com/(?<r>[^/]+/[^/]+)/pull/").r)}] | sort_by(.number)' <<<"$prs"
  fi
}

# so_gh_pr_view <known> <N> <fields> <jq> [gh args] -- so_pr_view's gh read. Fails 3 when gh answers that
# the PR does not exist, so a caller does not wait on it as on a forge that did not answer: ar-77's pr:
# named kblack0610/dotfiles#802, and land_orphan waited on it silently on every pass (ar-4702). A repo gh
# cannot resolve is missing only when <known> is empty (so_repo_here): for a repo the fleet works in,
# GitHub says the same to a token that cannot see it. Else 1.
so_gh_pr_view() {
  local known=$1 err
  shift
  { err=$(gh pr view "$1" "${@:4}" --json "$2" -q "$3" 2>&1 >&3); } 3>&1 && return 0
  [[ "$err" != *"Could not resolve to a PullRequest"* ]] || return 3
  [ -n "$known" ] || [[ "$err" != *"Could not resolve to a Repository"* ]] || return 3
  return 1
}

# so_repo_remote <checkout> <owner/repo> -> the name of the remote of <checkout> that is that repo, on any host, in any case; rc 1 for none.
so_repo_remote() {
  local name
  [ -n "$1" ] || return 1
  for name in $(git -C "$1" remote 2>/dev/null); do
    [ "$(url_repo "$(git -C "$1" remote get-url "$name" 2>/dev/null)" | tr '[:upper:]' '[:lower:]')" != "${2,,}" ] || { echo "$name"; return 0; }
  done
  return 1
}

# so_repo_here <checkout> <owner/repo> -- a remote of <checkout> is that repo (so_repo_remote).
so_repo_here() { so_repo_remote "$@" >/dev/null; }

# so_gh_pr_files <owner/repo> <N> [checkout] [remote] -> every path GitHub PR <N> changes, a rename's old path too,
# one a line. GitHub answers 422 "diff is taking too long to generate" (code not_available) for every page of a
# diff too big to render, so that one answer reads the same list from git in <checkout>: the base...head diff
# GitHub shows, both fetched from <remote> (origin by default). Any other failure fails, the API's error body on
# stdout; a too-big diff with no checkout fails too. Why: a train carrying two rebuilt 1M-line scenes never
# landed (unity-core-playground #3231, 2026-11-24), and a large workflows PR went unstamped (ar-8572).
# Callers: agent-land (gh_pr_files), fleet-dispatch (stamp_workflow_scope).
so_gh_pr_files() {
  local out oids base head
  # stdout only: gh's stderr carries a hint even on success, and on a failure the API's error body is on stdout.
  out=$(gh api "repos/$1/pulls/$2/files" --paginate --jq '.[] | .filename, (.previous_filename // empty)') && { [ -z "$out" ] || printf '%s\n' "$out"; return 0; }
  case $out in *not_available*) ;; *) printf '%s\n' "$out"; return 1 ;; esac
  [ -n "${3:-}" ] || return 1
  oids=$(gh pr view "$2" -R "$1" --json baseRefOid,headRefOid -q '.baseRefOid + " " + .headRefOid') || return 1
  read -r base head <<<"$oids"
  (cd "$3" && git fetch -q "${4:-origin}" "$base" "$head" && git diff --name-status -M "$base...$head") | awk -F'\t' '{ print $NF } $1 ~ /^R/ { print $2 }'
  return "${PIPESTATUS[0]}"
}

# so_pr_dir <pr ref> [project] -> the checkout a recorded PR's repo lives in, for so_pr_view: the repo
# an <owner>/<repo>#<N> ref names, through the project map (one project spans repos: agent-runtime
# lands in .dotfiles, .dotfiles-private and home-config), else, for a bare number, the project's own.
# Of the project's mapped checkouts, the first one with a remote of the ref's repo name; none prints
# nothing, so the ref is read with gh -R: a sibling repo's ref read in another checkout got a
# same-numbered PR from that checkout's forge (ar-6805), and unity-core's first checkout is not its
# harness's (ar-9123). The name alone, since a GitHub mirror's owner may differ from Forgejo's
# (so_pr_view). Needs project-name.sh, which each caller sources.
so_pr_dir() {
  local dir repo
  [[ "$1" =~ ^[^/]+/([^/#]+)#[0-9]+$ ]] || { [ -z "$2" ] || project_repo_path "$2"; return; }
  repo=${BASH_REMATCH[1]}
  while IFS= read -r dir; do
    ! so_dir_has_repo "$dir" "$repo" || { printf '%s\n' "$dir"; return 0; }
  done < <(project_repo_paths "$(project_of_repos_json "$repo" | jq -r '.[]')")
}

# so_dir_has_repo <dir> <repo> -> rc 0 when a remote of the checkout at <dir> has forge repo name <repo>,
# any case and owner.
so_dir_has_repo() {
  local r
  [ -n "$1" ] || return 1
  for r in $(git -C "$1" remote 2>/dev/null); do
    r=$(url_repo "$(git -C "$1" remote get-url "$r" 2>/dev/null)") r=${r,,}
    [ "${r##*/}" != "${2,,}" ] || return 0
  done
  return 1
}

# so_ledger_repo HOST/OWNER/REPO - the run ledger's name for a Forgejo repo, forgejo:OWNER/REPO
# (`schedules-sync runs` keys a Forgejo repo without its host); rc 1 for any other shape. fleet-sessions
# ledger_repo and fleet-bench pr_ci read the ledger through it.
so_ledger_repo() { [[ "$1" == */*/* ]] || return 1; printf 'forgejo:%s\n' "${1#*/}"; }

# so_forgejo_repo CHECKOUT - HOST/OWNER/REPO of the Forgejo remote CHECKOUT lands on, by so_forge_remote,
# the rule agent-land opens and lands PRs by: the mirror marker, or an origin on a listed host (home-config's
# remote is `forgejo`, its origin the GitHub mirror). The PR readers use it, so a PR is read on the forge it
# landed on. rc 1: it lands on GitHub, or no checkout was named. rc 2: Forgejo-canonical, but no remote is on
# a listed host.
so_forgejo_repo() {
  local r
  [ -n "$1" ] || return 1
  r="$(so_forge_remote "$1")" || return
  printf '%s\n' "${r#* }"
}

# so_forgejo_auth HOST/OWNER/REPO - may the token go to this repo's host, and is it read? Sets
# SO_FORGEJO_TOKEN (once per process, from forgejo-token) and, on a failure, SO_FORGEJO_ERR (rc 1 = no token or the read failed, rc 2 = the host is not listed).
so_forgejo_auth() {
  local repo="$1" entry="${SO_FORGEJO_ENTRY:-forgejo_repo_admin}"
  case " $(so_forgejo_hosts) " in
    *" ${repo%%/*} "*) ;;
    *) SO_FORGEJO_ERR="${repo%%/*} is not in SO_FORGEJO_HOSTS, $repo unread"; return 2 ;;
  esac
  if [ -z "$SO_FORGEJO_TOKEN" ]; then
    local bin="$_FORGE_PR_LIB/../bin/forgejo-token" why
    [ -x "$bin" ] || { SO_FORGEJO_ERR="no token: $bin is missing, $repo unread"; return 1; }
    # One call: on success forgejo-token prints only the token; on a failure only its reason, which
    # names the sources, so they are listed in one place.
    if why="$(FORGEJO_TOKEN_RBW="${SO_RBW:-rbw}" FORGEJO_TOKEN_ENTRY="$entry" "$bin" 2>&1)" && [ -n "$why" ]; then
      SO_FORGEJO_TOKEN="$why"
    else
      SO_FORGEJO_ERR="${why#forgejo-token: }, $repo unread"; return 1
    fi
  fi
}

# so_forgejo_get HOST/OWNER/REPO PATH [CURL ARG...] - one authed API call, after so_forgejo_auth; on
# an HTTP error it fails and still prints the body, which carries Forgejo's reason (.message).
# A plain-text "Forbidden" is not Forgejo's (its API errors are JSON): the proxy in front refused the
# request before Forgejo saw it, so even a write is sent again, SO_FORGEJO_GATE_TRIES in all, waits
# doubling from SO_FORGEJO_GATE_WAIT seconds. On the home cluster that proxy is the CrowdSec bouncer
# (home-config apps/crowdsec, a Traefik forwardAuth). It refuses a banned IP, and every request while
# its decision sync is stale (its README); the retry covers a refusal that ends within the waits.
# A refused try's curl line is dropped; still refused, it prints nothing and stderr names the proxy.
# Seams: SO_CURL SO_FORGEJO_GATE_WAIT.
SO_FORGEJO_GATE_TRIES=4
SO_FORGEJO_GATE_WAIT=${SO_FORGEJO_GATE_WAIT:-5} # mechanism: the pause between retries of a proxy refusal, and a test seam
so_forgejo_get() {
  local repo="$1" path="$2" out err rc try=1 wait="$SO_FORGEJO_GATE_WAIT"; shift 2
  err=$(mktemp) || return 1
  while :; do
    rc=0
    out=$(printf 'header = "Authorization: token %s"\n' "$SO_FORGEJO_TOKEN" |
      "${SO_CURL:-curl}" -sS --fail-with-body -K - --max-time 30 "$@" "https://${repo%%/*}/api/v1/repos/${repo#*/}/$path" 2>"$err") || rc=$?
    [ "$rc" -eq 22 ] && [ "$out" = Forbidden ] || { cat "$err" >&2; rm -f "$err"; printf '%s' "$out"; return "$rc"; }
    [ "$try" -lt "$SO_FORGEJO_GATE_TRIES" ] || break
    sleep "$wait"
    try=$((try + 1)) wait=$((wait * 2))
  done
  rm -f "$err"
  # agent-land's net_error matches "the proxy in front of Forgejo refused": reword both together.
  printf '%s: the proxy in front of Forgejo refused %s %d times with a plain-text 403 "Forbidden", not Forgejo'"'"'s (the CrowdSec bouncer in home-config apps/crowdsec: a banned IP, or a stale decision sync)\n' "${repo%%/*}" "${path%%\?*}" "$try" >&2
  return 1
}
