# shellcheck shell=bash
# fleet-dispatch lib/row-facts.sh: Reads the facts of each board row (stage, kind, tier, worker, size, sprint, priority, gates, signatures, scope and holds) and emits the eligible rows (candidates, covered).
# Function definitions only; the entry point sources it (docs/architecture.md "Fleet code").

# A row's rank is priority.sh's prio_text_rank_set (PRIO): a bare row is the row grammar's default, as the queue gets it.

# row_tier <text> -> 1|2|3, or nothing when the row carries no tier. A row typed or scoped ci
# or infra (`ci:`, `ci(area):`, `fix(ci):`) is tier 3 however it is tagged. row_tier_set sets TIER
# (empty, rc 1, for none).
row_tier_set() {
  local body="${1#- \[?\] }"
  TIER=''
  case "${body,,}" in ci:* | ci\(* | infra:* | infra\(* | *\(ci\):* | *\(infra\):*) TIER=3; return 0 ;; esac
  tag_of "$1" tier
  case "$TAG" in 1 | 2 | 3) TIER=$TAG ;; *) return 1 ;; esac
}

# row_kinds_load -- the `key TAB text` lines of `rows` on stdin: every text's type into ROW_KIND with
# one `notes row parse`, which answers a line per line. A parse that fails or answers short loads
# nothing and says so, and row_kind then parses row by row.
row_kinds_load() {
  local -a texts=() types=()
  local key text i
  while IFS=$'\t' read -r key text; do [ -n "$text" ] && texts+=("$text"); done
  [ ${#texts[@]} -gt 0 ] || return 0
  mapfile -t types < <(printf '%s\n' "${texts[@]}" | notes row parse 2>/dev/null | cut -f1)
  if [ ${#types[@]} -ne ${#texts[@]} ]; then
    say "notes row parse failed or answered short (an old notes? notes-bootstrap --build-only)"
    return 0
  fi
  for i in "${!texts[@]}"; do ROW_KIND[${texts[$i]}]=${types[$i]}; done
}

# kind_off <kind> -> why the registry keeps a row of that kind from dispatching, nothing when it may:
# the kind is off. The project's stage is dispatchable's to read, once. kind_off_set sets KIND_OFF.
kind_off_set() {
  local k="$1"
  KIND_OFF=''
  [ -n "$k" ] && [ -n "${KIND_ON[$k]+x}" ] || return 0
  [ "${KIND_ON[$k]}" = true ] || KIND_OFF="kind $k is off"
}

kind_off() { kind_off_set "$1"; [ -z "$KIND_OFF" ] || echo "$KIND_OFF"; }

# row_worker <workers> <owner> <row text> -> sets W_RANK, W_NAME and W_TIER for the first worker
# that may take the row, rc 1 when none may. <owner> is who does the row (row_owner_set: its #owner/
# tag, else its sheet), which a worker's `lane` names. A row with no tier tag counts as the highest tier
# an untagged worker takes, and the judge must read it no higher.
row_worker() {
  local owner="$2" text="$3" tag row_t t rank name max only wlane untagged
  tag_of "$text" worker; tag=$TAG
  row_tier_set "$text"; row_t=$TIER
  while IFS=$'\t' read -r rank name max only wlane untagged; do
    if [ "$untagged" = true ]; then [ -z "$tag" ] || continue; else [ "$tag" = "$name" ] || continue; fi
    [ "$only" = - ] || [[ " $text " == *" #$only "* ]] || continue
    [ "$wlane" = - ] || [ "$wlane" = "$owner" ] || continue
    t=$row_t
    [ -n "$t" ] || [ "$untagged" != true ] || t=$max
    [ -n "$t" ] && [ "$t" -le "$max" ] || continue
    W_RANK=$rank W_NAME=$name W_TIER=$t
    return 0
  done <<<"$1"
  return 1
}

# cleanup_row <project> <row text> -> 0 when the row cleans up an AI system: its project is in
# DISPATCH_CLEANUP_PROJECTS and its kind is cleanup in kinds.json (KIND_CLEANUP: true, or a pattern
# the body matches too) and the body names no shared infrastructure (DISPATCH_CLEANUP_NOT), else 1.
# RANK_JQ's `cleanup`; the one source. cleanup_row_set sets CLEANUP.
cleanup_row_set() {
  local body="${2%%<!--*}" c
  CLEANUP=1
  [[ " $DISPATCH_CLEANUP_PROJECTS " == *" $1 "* ]] || return 0
  load_kinds
  row_kind_set "$2"
  c=${KIND_CLEANUP[${KIND:-_}]:-}
  body=${body#- \[?\] }
  if { [ "$c" = true ] || { [ -n "$c" ] && re_icase "$body" "$c"; }; } && ! re_icase "$body" "$DISPATCH_CLEANUP_NOT"; then CLEANUP=0; fi
  return 0
}

cleanup_row() { cleanup_row_set "$@"; echo "$CLEANUP"; }

# untagged_reads <workers> <owner> -> 0 when an untagged worker reads that owner's rows (its `lane`, or every one), else 1.
untagged_reads() {
  local rank name max only wlane untagged
  while IFS=$'\t' read -r rank name max only wlane untagged; do
    [ "$untagged" = true ] && { [ "$wlane" = - ] || [ "$wlane" = "$2" ]; } && return 0
  done <<<"$1"
  return 1
}

# nobody_why <workers> <owner> <row text> -> why no worker takes a row row_worker turned
# down, the first of: it is tier 3, or untiered where no untagged worker reads its lane, so the
# tier-3 gate takes it (t3_rows) unless a DISPATCH_T3_SKIP word keeps it with the human; no untagged
# worker reads its lane; its tier is past the unattended ceiling (a human-owned row); or its tags and
# tier fit none. A project off_project names never gets here: candidates gives that reason instead.
# nobody_why_set sets NOBODY.
nobody_why_set() {
  local lane="$2" text="$3" covers=0 t m   # lane: the row's owner (row_worker)
  ! untagged_reads "$1" "$lane" || covers=1
  row_tier_set "$text"; t=$TIER
  if [ "$lane" = agent ] && { [ "$t" = 3 ] || { [ -z "$t" ] && [ "$covers" = 0 ]; }; }; then
    m=$(grep -oiE -m1 -- "$DISPATCH_T3_SKIP" <<<"${text%%<!--*}" | awk 'NR==1')
    if [ -n "$m" ]; then NOBODY="tier3 skip: $m"
    elif [ "$t" = 3 ]; then NOBODY="tier3 only: the tier-3 gate takes it"
    else NOBODY="tier3 only: no day worker reads the $lane lane"; fi
    return 0
  fi
  if [ "$covers" = 0 ]; then NOBODY="no untagged worker reads the $lane lane"; return 0; fi
  if [ -n "$t" ] && [ "$t" -gt "$UNATTENDED_TIER_CEILING" ]; then NOBODY="tier $t: past the unattended ceiling"; return 0; fi
  NOBODY="no worker takes its tags or tier"
}

nobody_why() { nobody_why_set "$@"; echo "$NOBODY"; }

sig() { sha256sum | cut -c1-12; }

# sigs_load <string>... -- their sigs into SIG_OF with one hasher process; a string with a newline is
# left to sig_set. A hasher that fails or answers short loads nothing, and sig_set then hashes string by string.
sigs_load() {
  local -a ss=() hs=()
  local s i
  for s in "$@"; do [ -n "$s" ] && [[ "$s" != *$'\n'* ]] && [ -z "${SIG_OF[$s]+x}" ] && ss+=("$s"); done
  [ ${#ss[@]} -gt 0 ] || return 0
  mapfile -t hs < <(printf '%s\n' "${ss[@]}" | python3 -c 'import hashlib, sys
for s in sys.stdin.buffer.read().split(b"\n")[:-1]: print(hashlib.sha256(s).hexdigest()[:12])' 2>/dev/null)
  [ ${#hs[@]} -eq ${#ss[@]} ] || return 0
  for i in "${!ss[@]}"; do SIG_OF[${ss[$i]}]=${hs[$i]}; done
}

# sig_set <string> -> sets SIG, the sig of the string: SIG_OF's, else hashed now.
sig_set() {
  if [ -n "$1" ] && [ -n "${SIG_OF[$1]+x}" ]; then SIG=${SIG_OF[$1]}; else SIG=$(printf '%s' "$1" | sig); fi
}

# row_sig <row text> -> a verdict's cache key: the sig of the text the judge rules on, whitespace
# squeezed. The trailing <!-- --> comment, #of/ links and the priority tags (#urgent #high #normal #low) are
# left out: no verdict field reads them, and triage's --backlog --link and --priority passes add them
# to hundreds of rows at once. The type(area) prefix stays: area is judged. sig_text sets SIG_TEXT, the
# text it hashes; row_sig_set sets SIG.
sig_text() {
  local w o="" t=()
  read -ra t <<<"${1%%<!--*}"
  for w in "${t[@]+"${t[@]}"}"; do
    case "$w" in '#of/'*|'#urgent'|'#high'|'#normal'|'#low') ;; *) o+="${o:+ }$w" ;; esac
  done
  SIG_TEXT=$o
}

row_sig_set() { sig_text "$1"; sig_set "$SIG_TEXT"; }

row_sig() { row_sig_set "$1"; echo "$SIG"; }

# row_sigs_load -- the `key TAB text` lines of `rows` on stdin: every text's row_sig into SIG_OF, in one
# batch (sigs_load), as row_kinds_load loads their kinds.
row_sigs_load() {
  local key text
  local -a ts=()
  while IFS=$'\t' read -r key text; do [ -z "$text" ] || { sig_text "$text"; ts+=("$SIG_TEXT"); }; done
  sigs_load "${ts[@]+"${ts[@]}"}"
}

# policy_sig -> changes whenever the policy does. It dates a verdict (fresh or stale), it does not void
# one: an old verdict stays in force while the rule it names is in the policy (usable) and the row's
# line and details are unchanged, so it is not judged again. Re-judging every row after an edit spent
# the judge's whole day budget on 1,076 unchanged rows by 06:20 (2026-11-07), and new rows waited for
# the next day; a rule whose meaning changes gets a new id, which re-judges exactly its rows. Before
# that, voiding verdicts left 0 of 1,414 to pick from for 9 hours (#1222). The worker registry is not
# in it: picks re-reads workers.json and the tier ceiling on every pass. The capabilities.md acts are,
# since the judge prompt lists them (judge_acts, ar-7495).
policy_sig() { { cat "$DISPATCH_POLICY"; capability_acts "$DISPATCH_CAPABILITIES_DOC"; } 2>/dev/null | sig; }
# skip_cut -> the epoch seconds a cached `skip` verdict's `at` must be at or after to stay in force
# (IN_FORCE_JQ reads `at` with its offset), or nothing when DISPATCH_SKIP_TTL_HOURS is 0 and a skip
# holds until its row, the policy or a failure changes.
skip_cut() { [ "$DISPATCH_SKIP_TTL_HOURS" = 0 ] || echo $(( $(date +%s) - DISPATCH_SKIP_TTL_HOURS * 3600 )); }

# policy_rules -> the policy's rule ids as a JSON array, for ROW_JQ's usable
policy_rules() { judge_rules "$DISPATCH_POLICY" | jq -Rsc 'split("\n") | map(select(length > 0))'; }

# detail_sig <details json> -> the dsig of a row's details; "none" for a row with none. detail_sig_set sets DSIG.
detail_sig_set() { if [ "$1" = '""' ]; then DSIG=none; else sig_set "$1"; DSIG=$SIG; fi; }

detail_sig() { detail_sig_set "$1"; echo "$DSIG"; }

# load_gates -- SCOPE_HOLDS, `agent-hold scopes` (resource, repo, path, granted per --scope entry of a hold in
# force, which scope_off_set reads), and GATE_ST, GATE_WHY, GATE_Q and GATE_STACK by board gate tag: its state (clear, pending or dead),
# hold_for's words, its queue form, and the slug of the item an #after/ gate cleared as stacked on (its open PR), for every gate an open row carries, from one
# `agent-queue gate --json --all` (the one evaluator; it reads rbw and the board once). Once a pass:
# each entry point calls it before its subshells, as fleet_hosts, and load_extras when none did. A
# read that failed leaves GATES_FAILED, and then no board row starts (cmd_candidates, t3_rows): any
# row could carry a gate that is not clear.
load_gates() {
  [ -z "${GATES_LOADED:-}" ] || return 0
  declare -gA GATE_ST=() GATE_WHY=() GATE_Q=() GATE_STACK=()
  GATES_LOADED=1 GATES_FAILED='' SCOPE_HOLDS=''
  local out rc=0
  SCOPE_HOLDS=$("${DISPATCH_AGENT_HOLD:-$HERE/agent-hold}" scopes 2>/dev/null) || {
    GATES_FAILED="agent-hold scopes failed"
    say "$GATES_FAILED, so no board row starts this pass"
    return 0
  }
  out=$(agent-queue gate --json --all 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 3 ]; then
    GATES_FAILED="agent-queue gate --all failed (exit $rc)"
    say "$GATES_FAILED, so no board row starts this pass"
    return 0
  fi
  gates_record "$out"
}

# gates_record <agent-queue gate --json lines> -- GATE_ST, GATE_WHY, GATE_Q and GATE_STACK from each line; a
# tag that is no gate (state none) is left out.
gates_record() {
  local t s w q k r
  # A unit separator, not a tab: a tab is IFS whitespace, and read folds an empty why into the next field.
  # A line naming a row (a held #hold/ the hold grants that row by its row, epic or plan id) is keyed
  # <tag>@<row id>, which gate_wait reads for that row before the tag's own state.
  while IFS=$'\x1f' read -r t s w q k r; do
    [ -n "$t" ] && [ "$s" != none ] || continue
    [ -z "$r" ] || t="$t@$r"
    GATE_ST[$t]=$s GATE_WHY[$t]=$w GATE_Q[$t]=$q GATE_STACK[$t]=$k
  done < <(jq -r '"\(.tag)\u001f\(.state)\u001f\(.why)\u001f\(.queue)\u001f\(.stack // "")\u001f\(.row // "")"' <<<"$1")
}

# gate_wait <gate tags> [<row id>] -> why the row may not start yet, one clause a gate that is not clear;
# nothing when all are. A gate with a line for <row id> (load_gates: a grant) is read by that line.
gate_wait() {
  local g k out=''
  for g in $1; do
    k=$g
    [ -z "${2-}" ] || [ -z "${GATE_ST[$g@$2]+x}" ] || k="$g@$2"
    case "${GATE_ST[$k]:-}" in
      clear) ;;
      dead) out+="${out:+; }gate #$g never clears: ${GATE_WHY[$k]}" ;;
      *) out+="${out:+; }waits on ${GATE_WHY[$k]:-$g}" ;;
    esac
  done
  printf '%s' "$out"
}

# gates_reread <row hashtag>... -- the pass's gates (load_gates), and read again when the row's fresh line carries a gate
# that read did not see, a return's #at/ (ar-5954: promote dropped it and the item started past the gate). agent-queue
# says which unseen tags are gates (state none for the rest); one is enough to re-read every gate, as the pass made it.
# Returns 1 with GATE_ERR when a gate cannot be read, so the row does not start.
gates_reread() {
  local g gout grc=0
  local -a unseen=()
  load_gates
  GATE_ERR=$GATES_FAILED
  [ -z "$GATE_ERR" ] || return 1
  for g in "$@"; do [[ "$g" == desk/?* || -n "${GATE_ST[$g]+x}" ]] || unseen+=("$g"); done
  [ "${#unseen[@]}" -gt 0 ] || return 0
  gout=$(agent-queue gate --json "${unseen[@]}" 2>/dev/null) || grc=$?
  { [ "$grc" = 0 ] || [ "$grc" = 3 ]; } || { GATE_ERR="agent-queue gate exit $grc on ${unseen[*]}"; return 1; }
  jq -e 'select(.state != "none")' <<<"$gout" >/dev/null || return 0
  GATES_LOADED=''; load_gates
  GATE_ERR=$GATES_FAILED
  [ -z "$GATE_ERR" ]
}

# load_extras -- fill the caller's `local -A DET PLN PAR RNK RLD GAT` from one board read, by "<project>\t<lane>\t<id>":
# DET the row's "<planned 0|1>\t<details json>", PLN 1 when the row is tagged #plan, RNK its feed `rank`
# (RANK_JQ's `frank`), RLD its feed `release_due` (the project's Target: day the rank read, RANK_JQ's why), GAT its gate tags (load_gates); PAR by id alone (a child may sit on another
# project's board), 1 for a parent: an open row names it in `#of/`, in any release (the feed's `open_of`; its
# `rows` hold the open release alone, so a parent whose children were aimed later read as a leaf and ran
# empty, ar-1836 twice on 2026-11-30).
load_extras() {
  local board p l i r t g d rd
  load_gates
  board=$(notes board --json 2>/dev/null) && load_sprints "$board"
  while IFS=$'\t' read -r p l i r rd t g d; do
    DET["$p"$'\t'"$l"$'\t'"$i"]="$g"$'\t'"$d"
    [ "$rd" = - ] || RLD["$p"$'\t'"$l"$'\t'"$i"]=$rd
    [ "$t" = 1 ] && PLN["$p"$'\t'"$l"$'\t'"$i"]=1
    [ "$r" = - ] || RNK["$p"$'\t'"$l"$'\t'"$i"]=$r
  # bounded: a numeric setting
  done < <(jq -r --argjson n "$DISPATCH_DETAIL_CHARS" "$ROW_JQ"'
    .rows[]? | select(.id != null)
    | "\(.project)\t\(.lane)\t\(.id)\t\(.rank // "-")\t\(.release_due // "-")\t\(if plan_tagged then 1 else 0 end)\t\(if planned then 1 else 0 end)\t\(details_json($n))"' <<<"$board")
  # Every row's dsig in one batch, so a walk hashes no details row by row (ar-4512).
  local -a ds=()
  for d in "${DET[@]}"; do d=${d#*$'\t'}; [ "$d" = '""' ] || ds+=("$d"); done
  sigs_load "${ds[@]+"${ds[@]}"}"
  # A feed with no open_of (a notes built before it) knows no parent: its key `-` (no row id) holds
  # every row off in row_off_set, since a parent read as a leaf runs empty.
  while read -r i; do
    [ -n "$i" ] && PAR[$i]=1
  done < <(jq -r 'if has("open_of") then .open_of | keys[] else "-" end' <<<"$board")
  [ -z "${PAR[-]:-}" ] || say "notes board --json has no open_of, so no parent row is known and no board row starts this pass (an old notes? notes-bootstrap --build-only)"
  [ -z "${DISPATCH_CORE_PROJECTS:-}" ] || CORE_ROW=$(core_row_ids "$board")
  [ "${#GATE_ST[@]}" -gt 0 ] || return 0
  while IFS=$'\t' read -r p l i t; do
    for g in $t; do
      [ -z "${GATE_ST[$g]+x}" ] || GAT["$p"$'\t'"$l"$'\t'"$i"]+="${GAT["$p"$'\t'"$l"$'\t'"$i"]:+ }$g"
    done
  # tags_cased: a gate's value keeps its case (an ask id), as agent-queue gate --all keys it.
  done < <(jq -r '.rows[]? | select(.id != null) | (.tags_cased // .tags // []) as $t | select($t | length > 0) | "\(.project)\t\(.lane)\t\(.id)\t\($t | join(" "))"' <<<"$board")
}

load_sprints() {
  local p i st
  [ -n "$1" ] || return 0   # an empty read (exit 0, no output) is a failed one: sync_sprint_tags must not strip on it
  SPRINT_ROW=() SPRINT_PROJECT=() SPRINT_SLOTS=() SPRINT_LOADED=1
  while IFS=$'\t' read -r p i st; do
    [ -n "$p" ] || continue
    if [ "$st" = slots ]; then SPRINT_SLOTS["$p"]=$i; continue; fi
    if [ "$st" != uncommitted ]; then SPRINT_ROW["$p"$'\t'"$i"]=1
    elif [ -z "${SPRINT_ROW["$p"$'\t'"$i"]:-}" ]; then SPRINT_ROW["$p"$'\t'"$i"]=2
    fi
    [ "$st" = doing ] || SPRINT_PROJECT["$p"]=1
  done < <(jq -r '.sprints[]? | select(.queued != true) | .project as $p
    | ((.tasks[]? | select((.state == "open" or .state == "doing") and .id != null) | "\($p)\t\(.id)\t\(.state)"),
       (.uncommitted[]? | "\($p)\t\(.)\tuncommitted"),
       (.slots | select(type == "number" and . >= 1) | "\($p)\t\(.)\tslots"))' <<<"$1" 2>/dev/null)
  # A share read before the sprints were takes their slots now (share_slotted).
  # bounded: the sprint slot names, a handful
  [ -z "${SHARE_STATE:-}" ] || share_set "$(jq -c --argjson sl "$(slotted_json)" '.slotted = $sl' <<<"$SHARE_STATE")"
}

# promote_feed -> `notes board --json`, the copy a promote reads kept DISPATCH_FEED_TTL seconds. One promote
# read the whole board three times (parent_gate, sprint_rows_ready, the brief), and a loop of hand promotes
# (one per row) each read it again: 237 items added in an hour while `notes board --json` held a core at 100%
# (2026-12-01, ar-7228). The facts a promote takes from the feed, a row's brief and `since`, its parent count
# and the sprints, do not move in seconds; a row started meanwhile is refused by the claim, not by this read.
# A failed read returns 1 and caches nothing.
promote_feed() {
  local f=$DISPATCH_FEED_CACHE ttl=$DISPATCH_FEED_TTL out age
  # A file dated in the future (a clock stepped back) is no fresh copy.
  [ "$ttl" -le 0 ] || [ ! -s "$f" ] || { age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) )); [ "$age" -lt 0 ] || [ "$age" -ge "$ttl" ]; } || { cat "$f"; return 0; }
  out=$(notes board --json 2>/dev/null) || return 1
  if [ "$ttl" -gt 0 ]; then
    mkdir -p "${f%/*}" 2>/dev/null
    # The feed holds every project's rows: the owner alone reads it.
    { (umask 077; printf '%s' "$out" > "$f.$$") && mv -f "$f.$$" "$f"; } 2>/dev/null || rm -f "$f.$$"
  fi
  printf '%s' "$out"
}

# sprint_rows_ready -- load_sprints on first use; a board read that fails loads nothing, so the next use reads again.
sprint_rows_ready() {
  local b
  [ -z "$SPRINT_LOADED" ] || return 0
  b=$(promote_feed) && load_sprints "$b"
  return 0
}

# row_sprint <project> <id> -> 0 when an open sprint holds the row (SPRINT_ROW), else 1: a candidate's
# `sprint`, which RANK_JQ ranks first as `cleanup` ranks a cleanup row, and promote tags the item with.
row_sprint() { row_sprint_set "$1" "$2"; echo "$SPRINT"; }

# row_sprint_set <project> <id> -> sets SPRINT as row_sprint prints it, and UNCOMMITTED: 1 for a sprint row its
# window did not commit (SPRINT_ROW 2), else 0, the rank key after `sprint`, so committed rows rank first within the sprint.
row_sprint_set() {
  local v=${SPRINT_ROW["$1"$'\t'"$2"]:-}
  if [ -n "$v" ]; then SPRINT=0; else SPRINT=1; fi
  if [ "$v" = 2 ]; then UNCOMMITTED=1; else UNCOMMITTED=0; fi
}

# game_areas < candidate lines -> {"<project>": ["<game>", ...]}: the game directories under the
# Assets/Games of each candidate's repo, lowercased. ROW_JQ's row_area locks the game a row names, so a
# fix in one game does not hold every row of the system word its prefix names: on 2026-11-23 one
# fix(gameplay) item in one game held all 97 playground gameplay rows. No Assets/Games, no entry.
game_areas() {
  local name repo g gs
  jq -r 'select((.repo // "") != "") | "\(.project)\t\(.repo)"' 2>/dev/null | awk '!seen[$0]++' |
    while IFS=$'\t' read -r name repo; do
      [ -d "$repo/Assets/Games" ] || continue
      gs=()
      for g in "$repo"/Assets/Games/*/; do g=${g%/}; g=${g##*/}; [[ $g =~ ^[A-Za-z0-9]+$ ]] && gs+=("${g,,}"); done
      if [ "${#gs[@]}" -gt 0 ]; then jq -cn --arg p "$name" '{($p): $ARGS.positional}' --args "${gs[@]}"; fi
    done | jq -sc 'add // {}'
}

load_pool_idle() {
  local cfg re below idle wf r p
  [ -z "$POOL_IDLE_LOADED" ] || return 0
  POOL_IDLE_LOADED=1
  cfg=$(jq -ce '.idle_pool | select((.pools | type) == "array" and (.pools | length) > 0 and (.busy_below | type) == "number")' "$DISPATCH_CLASSES" 2>/dev/null) || return 0
  # shellcheck source=../lib/prom.sh
  . "$HERE/../lib/prom.sh"
  re=$(prom_label_re "$(jq -c .pools <<<"$cfg")"); below=$(jq -r .busy_below <<<"$cfg")
  [ -n "$re" ] || return 0
  # The comparison keeps only the idle pools; one with no slots divides to NaN or +Inf, which it drops.
  idle=$(PROM_TIMEOUT=5 prom_q "cc:pool_busy{pool=~\"$re\"} / cc:pool_slots{pool=~\"$re\"} < $below") &&
    wf=$(PROM_TIMEOUT=5 prom_q "count by (pool, repo) (github_pool_workflow{pool=~\"$re\"})") ||
    { say "idle pool: prometheus did not answer, so no row ranks for an idle pool"; return 0; }
  # bounded: a number, flag or timestamp
  while IFS=$'\t' read -r r p; do [ -z "$r" ] || POOL_IDLE[$r]=$p; done < <(jq -rn --argjson i "$idle" --slurpfile w <(printf '%s\n' "$wf") '
    ($i.data.result | map(.metric.pool)) as $idle
    | [$w[0].data.result[] | .metric | select(.repo and .pool and (.pool as $p | $idle | index($p)))]
    | unique_by(.repo) | .[] | "\(.repo)\t\(.pool)"' 2>/dev/null)
}

# pool_idle_of <project> -> the idle pool its repo gates on (POOL_IDLE), nothing when none is idle;
# the entry point ran load_pool_idle in its own shell, so a $(...) of this reads its map.
pool_idle_of() {
  local r
  [ "${#POOL_IDLE[@]}" -gt 0 ] || return 0
  r=$(item_repo "$1"); [ -n "$r" ] || return 0
  printf '%s' "${POOL_IDLE[$r]:-}"
}

# load_focus -- FOCUS_PROJECTS: the projects the human put on `#prio/focus` (`notes projects --prio <p> --set focus`),
# space-separated, read once per process. Only what stats and headroom report: a focus turns a project's
# release windows into sprints (window::runs_sprints), it ranks nothing, and nothing is held or skipped for it.
load_focus() {
  [ -n "${FOCUS_PROJECTS+x}" ] && return 0
  FOCUS_PROJECTS=$(notes projects --prios 2>/dev/null | awk -F '\t' '$2 == "focus" { printf "%s%s", (n++ ? " " : ""), $1 }')
}

# core_row_ids <board json> -> one `<id> <verdict>` line for each row of the feed: `kind` when its kind is not core in
# kinds.json (`core: true`), `epic` when its kind is core but its parent is not a core epic (a system's standing epic,
# `epic(<system>): <system> to standard`, _board_standing_epics; an `epic(stage):`; or an epic tagged `#core`), `ok`
# otherwise. Nothing when the board or the registry does not parse, so a core project then starts no row.
core_row_ids() {
  local std
  [ -r "$DISPATCH_KINDS" ] || return 0
  std=$(_board_standing_epics <(printf '%s\n' "$1") 2>/dev/null) || return 0
  jq -r --slurpfile std <(printf '%s\n' "$std") --slurpfile kinds "$DISPATCH_KINDS" '
    ([.rows[]? | select(.type == "epic" and (.id // "") != "")
       | select((.id | IN($std[0][])) or ((.tags // []) | index("core") != null)
                or ((.text // "") | sub("^- \\[.\\] "; "") | test("^epic\\(stage\\):"; "i")))
       | .id]) as $ce
    | .rows[]? | select((.id // "") != "")
    | "\(.id)\t\(if (($kinds[0][.type // ""].core) // false) != true then "kind"
        elif ((.parent // "") != "" and (.parent | IN($ce[]))) then "ok" else "epic" end)"' <<<"$1" 2>/dev/null || true
}

# core_off_set <project> <id> <kind> -> says why a row of a core project (#dispatch/core, DISPATCH_CORE_PROJECTS) is
# parked, nothing when it may start: core_row_ids' verdict for <id> (CORE_ROW, read at load_extras) is not `ok`. A row the
# feed does not list reads `epic`. The gate the row-state record names core-only.
core_off_set() {
  dispatch_off_project "${DISPATCH_CORE_PROJECTS:-}" "$1" || return 0
  local rows=$'\n'$CORE_ROW v=epic
  [[ $rows == *$'\n'"$2"$'\t'* ]] && { rows=${rows#*$'\n'"$2"$'\t'}; v=${rows%%$'\n'*}; }
  case $v in
    ok) ;;
    kind) echo "core-only: $1 starts core work only, and $([ -n "$3" ] && echo "a $3 row" || echo 'an untyped row') is not core" ;;
    *) echo "core-only: $1 starts core work only, and the row's parent epic is not a to-standard, stage or #core epic" ;;
  esac
}

# core_gate <project> <id> <row text> -> core_off_set's reason for a row of a core project about to start, nothing when it
# may. load_extras read the board's verdicts (CORE_ROW) in a fill's walk; a start outside it reads them once here and
# leaves CORE_ROW as it was. rc 1 when that board read fails. Used by row_start_gate and, for an item already queued,
# start_item_prep (ar-8752).
core_gate() {
  dispatch_off_project "${DISPATCH_CORE_PROJECTS:-}" "$1" || return 0
  local CORE_ROW=$CORE_ROW feed
  row_kind_set "$3"
  [ -n "$CORE_ROW" ] || { feed=$(promote_feed) || return 1; CORE_ROW=$(core_row_ids "$feed"); }
  core_off_set "$1" "$2" "$KIND"
}

# row_off_set <project> <key> <text> -> sets OFF to why the row may not dispatch whatever the judge says:
# its kind (kind_off), or it is a parent, which closes when its children do. Nothing when it may. A
# hand `fleet-dispatch start` reads none of this; promote refuses a parent itself (parent_gate). Every
# open agent row is planned work, so no tier bars one: work never stops while a row is open (the human, 2026-11-23). It leaves KIND set (row_kind_set).
row_off_set() {
  row_kind_set "$3"; kind_off_set "$KIND"
  local why=$KIND_OFF parent='a parent: open rows name it in #of/'
  [ -z "${PAR[-]:-}" ] || parent='no parent is known: the board feed has no open_of'
  [ -n "$why" ] || [ -z "${PAR[$2]:-}${PAR[-]:-}" ] || why=$parent
  [ -n "$why" ] || [ -z "${DISPATCH_CORE_PROJECTS:-}" ] || why=$(core_off_set "$1" "$2" "$KIND")
  OFF=$why
  [ -n "$OFF" ] || [ -z "${SCOPE_HOLDS:-}" ] || scope_off_set "$1" "$2" "$3"
}

scope_off_set() {
  local res repo path granted t g w b='(^|[^[:alnum:]_-])' e='([^[:alnum:]_-]|$)' gs
  t=${3%%<!--*}; t=${t,,}
  while IFS=$'\t' read -r res repo path granted; do
    [ -n "$res" ] || continue
    IFS=, read -ra gs <<<"$granted"
    for g in "${gs[@]}"; do
      [ "$g" = "$2" ] || [[ " $t " == *" #of/${g,,} "* ]] && continue 2
    done
    [ "$path" != - ] || path=''
    w=${path,,}
    # A full path named in the text holds a row of any project; a whole repo, or a path's last
    # segment alone, only a row of that repo's project or one whose text names the repo.
    if [ -z "$w" ] || ! [[ "$t" =~ $b"$w"$e ]]; then
      [ -n "${SCOPE_REPO[$1]+x}" ] || SCOPE_REPO[$1]=$(item_repo "$1")
      [ "${SCOPE_REPO[$1],,}" = "${repo,,}" ] || [[ "$t" =~ $b"${repo,,}"$e ]] || continue
      [ -z "$w" ] || { w=${w##*/}; [[ "$t" =~ $b"$w"$e ]]; } || continue
    fi
    OFF="held by the $res hold, whose scope $repo${path:+:$path} its work lands in (agent-hold show $res)"
    return 0
  done <<<"$SCOPE_HOLDS"
}

# held_load <judged> -- the judged_keys lines into HELD, which held reads; a walk loads them once.
held_load() {
  local l
  declare -gA HELD=()
  while IFS= read -r l; do [ -z "$l" ] || HELD[$l]=1; done <<<"$1"
}

# asker_map -- ASKER_MAP, read once a process: {<row id>: "human" | "agent"} for each row notes' ingest
# record ($NOTES_INGEST) holds. human: an event in the human's words, a `want` of focus, voice, request or
# meeting (their own surfaces, whoever relays them), `--want human` added outside any agent session by
# no named tool (a terminal, the human's Start; fleet-dispatch writes sessionless rows too), or
# #requested written by the human's own hand. agent: the row was added or
# filed and none of those: a session's or queue item's `--want human` (its follow-up: wind-down files
# leftovers that way), one filed from the outbox, or the machine channels notes names (outbox, ask). A row
# the record does not reach is in neither, so its #requested keeps its word. Unreadable, the map is empty.
# Call it in the pass's own shell, as share_state.
asker_map() {
  [ -z "${ASKER_MAP:-}" ] || return 0
  ASKER_MAP='{}'
  [ -r "$NOTES_INGEST" ] || return 0
  # shellcheck disable=SC2016
  ASKER_MAP=$({ grep -E '"action":"(added|filed)"|"want":"|"by":"human"' "$NOTES_INGEST" || true; } | jq -sc '
    def human_words: (.want // "") as $w | ((.session_id // "") == "" and ((.by // "") | IN("", "human"))) as $hand
      | ($w | IN("focus", "voice", "request", "meeting")) or ($w == "human" and (.action | IN("added", "dup")) and $hand)
        or ((.by // "") == "human" and $hand and ((.text // .row // .why // "") | test("#requested")));
    [.[] | select((.id // "") != "")] | group_by(.id)
    | map({key: .[0].id, value: (if any(.[]; human_words) then "human"
        elif any(.[]; .action | IN("added", "filed")) then "agent" else empty end)}) | from_entries' 2>/dev/null) ||
    ASKER_MAP='{}'
  [ -n "$ASKER_MAP" ] || ASKER_MAP='{}'
}

# row_asker <row id> -> human or agent, whose words the row's #requested is (asker_map), or nothing
# when the record does not reach the row.
row_asker() { asker_map; jq -r --arg k "$1" '.[$k] // empty' <<<"$ASKER_MAP"; }

# queue_areas -> "<project>/<area>" for every active queue item that names an area. An item holds
# its area from start until reap closes it, so a session that ended unreaped still holds it. A queued
# item with no work in flight (no branch:, pr: or open_pr:; one requeued with a PR still holds) holds none:
# hc-1865, queued on a codex provider hold, kept its sibling hc-1864 off for 11h (ar-8361). Nor does a red item reap holds in review for its watch (watch_wait: reap read its
# session gone, its PR merged, and the close waits on the watch reading OK): one in review whose every pr: has its merged: commit, no
# partial landing left, whose marker was written since its started:, so a --repeat rerun's live session
# is not read by an old run's marker. It works no area. Why: ar-3447 and ar-4665 held agent-runtime/watch
# for days, and db-519 and ucp-3391 kept 35 dodginballs and playground rows 'area held by a queue item' (ar-8064).
# Nor does a partial settle_partial parked in review (land_wait: reap read its session gone after a second run
# ended without its final landing) whose every pr: and open_pr: is in landed_by, agent-land's record of each
# merge (partial_waits_on's list, by its PARTIAL_REST_JQ, is empty), its marker again newer than started:. Why: ucp-4319 held
# unity-core-playground/tests from 2026-12-07 with both PRs merged, and four rows waited on it (ar-9022).
queue_areas() {
  local f k gone=()
  for f in "$DIR"/stuck/*; do
    [ -e "$f" ] || continue
    if watch_wait "${f##*/}"; then k=watch; elif land_wait "${f##*/}"; then k=land; else continue; fi
    gone+=("${f##*/}" "$k" "$(stat -c %Y "$f")")
  done
  agent-queue list --json --state active 2>/dev/null | jq -r "$PARTIAL_REST_JQ"'
    def words: [(. // "" | tostring) | splits("\\s+") | select(. != "")];
    def landed: (.pr | words | length) as $n | $n > 0 and (.merged | words | length) >= $n;
    def all_landed: any(.pr, .open_pr; words | length > 0) and (partial_rest | length) == 0;
    def in_flight: any(.branch, .pr, .open_pr; words | length > 0);
    def marked($m; $k): $m[.slug] as $t | $t != null and $t.k == $k and $t.at >= (.started // "" | tostring | try fromdateiso8601 catch 0);
    def partial: (.partial // "" | tostring) == "yes";
    ($ARGS.positional | [range(0; length; 3) as $i | {key: .[$i], value: {k: .[$i + 1], at: (.[$i + 2] | tonumber)}}] | from_entries) as $m
    | select((.area // "") != "" and (.state != "queued" or in_flight))
    | select((.state == "review" and (if partial then all_landed and marked($m; "land") else landed and marked($m; "watch") end)) | not)
    | "\(.project)/\(.area)"' --args ${gone[@]+"${gone[@]}"} 2>/dev/null
  return 0
}

# busy_areas -> queue_areas as the JSON array, lowercased, that ROW_JQ area_held reads as $busy.
busy_areas() { queue_areas | jq -Rsc 'split("\n") | map(select(length > 0) | ascii_downcase)'; }

# row_lane <profile> <project> <lane> <key> -> the lane the row is on: the one given, else the other
# board's, said on stderr; exit 1 when it is on neither. A hand start typed without --agent found
# nothing and was told its open agent row was "no longer open" (2026-11-19).
row_lane() {
  local other=agent
  [ "$3" = human ] || other=human
  if [ -n "$(row_line "$1" "$2" "$3" "$4")" ]; then echo "$3"
  elif [ -n "$(row_line "$1" "$2" "$other" "$4")" ]; then say "start: $4 is on the $other board, so it starts from there"; echo "$other"
  else return 1
  fi
}

# row_priority <raw line> [project] -> the queue priority the row asks for: a bare row is normal, the
# row grammar's default, and a cleanup row is high whatever its #low (agent-queue's ORDER ranks it so).
# row_priority_set sets PRIORITY; prio_word_set <rank> <cleanup_row> sets it from the two, which a walk has.
prio_word_set() {
  PRIORITY=${PRIO_WORDS[$1]:-${PRIO_WORDS[PRIO_DEFAULT_RANK]}}
  [ "$1" != "$((${#PRIO_WORDS[@]} - 1))" ] || [ "$2" != 0 ] || PRIORITY=high   # the last word, #low, is high on a cleanup row
}

row_priority_set() {
  local c=1
  prio_text_rank_set "$1"
  if [ "$PRIO" = "$((${#PRIO_WORDS[@]} - 1))" ] && [ -n "${2:-}" ]; then cleanup_row_set "$2" "$1"; c=$CLEANUP; fi
  prio_word_set "$PRIO" "$c"
}

row_priority() { row_priority_set "$@"; echo "$PRIORITY"; }

# judged_keys -> "<project>\t<lane>\t<key>\t<line sig>\t<details sig>" for each verdict in force
# (in_force): made under the current policy, or a dispatch or skip whose rule the policy still has
# (policy_sig), checked against the row by held. A row its failures hold is held whatever changed
# ("*"). A verdict with no dsig holds whatever the details (ROW_JQ holds). An `error` holds nothing.
# A malformed line is skipped, never the end of the read.
judged_keys() {
  [ -f "$VERDICTS" ] || return 0
  # bounded: one line per policy rule; a numeric setting
  jq -rRn --arg sig "$(policy_sig)" --argjson rules "$(policy_rules)" --argjson tries "$DISPATCH_FIX_TRIES" --arg cut "$(skip_cut)" "$ROW_JQ$IN_FORCE_JQ"'
    [inputs | fromjson? | objects] | group_by([.project, .lane, .key])[] | in_force($tries; $cut)[]
    | if .verdict == "failed" then [.project, .lane, .key, "*", "*"]
    elif .verdict == "error" then empty
    elif .policy == $sig or usable($rules) then [.project, .lane, .key, (.line // ""), (.dsig // "*")]
    else empty end | @tsv' "$VERDICTS" 2>/dev/null
}

# cmd_candidates -> one JSON line per open row a worker takes (with SUGGEST=1, every agent row too)
# that no verdict holds, with its details. A #plan row waits for inbox-plan and is left out; suggest
# shows it as blocked, and so a row with a gate not yet clear (gate_wait), shown as its `gate_wait`;
# an agent-owned row (`owner`: its #owner/ tag, else its sheet) whose gates all cleared is `gated`: committed
# work, which picks takes with no verdict (a human-owned row is still judged, since only the verdict says the
# human's row is agent work). `owner` also picks the worker (ar-7683); `lane` is the sheet the row sits on, the
# verdict key and where every write goes. When the
# gates could not be read (GATES_FAILED) it lists no row but under suggest. CLEANUP_ONLY,
# REQUESTED_ONLY, GATED_ONLY, SPRINT_ONLY, ASK_ONLY and FLOOR_PROJECTS (fill_day's floors) read only their rows (floor_row), in the projects
# that can hold one (floor_project); ONLY_PROJECT reads that one project alone (trainee_rows' split). A project off_project names is no candidate: it says why under OFF_SAY (the `candidates`
# command, and a pass's one judge read, so not once per read), and suggest lists its agent rows with that reason.
cmd_candidates() {
  local judged table prof name sheet _v stage draft scope repo lane key text rank worker tier line today nobody active poff recs
  local x planned dj dsig plan off kind board gates gwait pidle fgates prio priority cleanup sprint uncommitted rsize own
  today=${DISPATCH_TODAY:-$(date +%F)}
  judged=$(judged_keys)
  table=$(workers)
  [ -n "$table" ] || return 0
  held_load "$judged"
  # A caller that walks many times (trainee_rows) declares and loads the extras once for every walk.
  if ! declare -p DET >/dev/null 2>&1; then
    local -A DET=() PLN=() PAR=() RNK=() GAT=() RLD=()
    load_extras
  fi
  [ -z "${GATES_FAILED:-}" ] || [ "${SUGGEST:-0}" = 1 ] || return 0
  load_kinds
  for prof in $DISPATCH_PROFILES; do
    while IFS=$'\t' read -r name sheet _v _; do
      [ -n "$name" ] || continue
      [ -z "${ONLY_PROJECT:-}" ] || [ "$name" = "$ONLY_PROJECT" ] || continue
      ! floor_pass || floor_project "$name" || continue
      stage=$(stage_of "$sheet"); draft=$(stage_scope "$stage") || continue
      poff=$(off_project "$name")
      [ -z "$poff" ] || [ "${SUGGEST:-0}" = 1 ] || { [ "${OFF_SAY:-0}" != 1 ] || say "$poff"; continue; }
      repo=$(project_repo_path "$name")
      [ -n "$repo" ] && [ -d "$repo" ] || continue
      pidle=$(pool_idle_of "$name")
      # suggest marks a project worked on in the last day, so a gap in worker cover shows.
      active=false
      [ "${SUGGEST:-0}" = 1 ] && [ -n "$(git -C "$repo" log -1 --since=24.hours --format=%h 2>/dev/null)" ] && active=true
      for lane in human agent; do
        board=$(rows "$prof" "$name" "$lane"); scope=${draft:+$(draft_scope "$board")}
        row_kinds_load <<<"$board"
        row_sigs_load <<<"$board"
        # Each value below comes from a _set helper, never $(...): a row costs no subshell (ar-4512).
        # A row's fields go into one record (ROW_RS, ROW_US) and one jq a board builds every object:
        # a jq a row was 3,704 forks a pass and most of a walk's time (ar-4911).
        recs=''
        while IFS=$'\t' read -r key text; do
          [ -n "$key" ] || continue
          case "$text" in '- [ ]'*) ;; *) continue ;; esac
          [ -z "$draft" ] || in_draft_scope "$scope" "$key" || continue
          plan=${PLN["$name"$'\t'"$lane"$'\t'"$key"]:-0}
          [ "$plan" = 0 ] || [ "${SUGGEST:-0}" = 1 ] || continue
          row_off_set "$name" "$key" "$text"; off=$OFF kind=$KIND
          [ -z "$off" ] || [ "${SUGGEST:-0}" = 1 ] || continue
          gates=${GAT["$name"$'\t'"$lane"$'\t'"$key"]:-}
          gwait=''; [ -z "$gates" ] || gwait=$(gate_wait "$gates" "$key")
          [ -z "$gwait" ] || [ "${SUGGEST:-0}" = 1 ] || continue
          row_owner_set "$text" "$lane"; own=$OWNER fgates=''; [ "$own" != agent ] || [ -n "$gwait" ] || fgates=$gates
          ! floor_pass || floor_row "$name" "$text" "$fgates" "$key" || continue
          nobody=''
          if [ -n "$poff" ] || ! row_worker "$table" "$own" "$text"; then
            # suggest shows the agent rows no worker takes too, after the ones one does.
            [ "${SUGGEST:-0}" = 1 ] && [ "$own" = agent ] || continue
            rank=99 worker=''; row_tier_set "$text"; tier=${TIER:-null}
            if [ -n "$poff" ]; then nobody=$poff; else nobody_why_set "$table" "$own" "$text"; nobody=$NOBODY; fi
          else
            rank=$W_RANK worker=$W_NAME tier=$W_TIER
          fi
          row_sig_set "$text"; line=$SIG
          x=${DET["$name"$'\t'"$lane"$'\t'"$key"]:-$'0\t""'}
          planned=${x%%$'\t'*} dj=${x#*$'\t'}
          detail_sig_set "$dj"; dsig=$DSIG
          held "$name" "$lane" "$key" "$line" "$dsig" && continue
          prio_text_rank_set "$text"; prio=$PRIO
          cleanup_row_set "$name" "$text"; cleanup=$CLEANUP
          prio_word_set "$prio" "$cleanup"; priority=$PRIORITY
          row_sprint_set "$name" "$key"; sprint=$SPRINT uncommitted=$UNCOMMITTED
          row_size_set "$text"; rsize=$SIZE
          recs+="$key$ROW_US$text$ROW_US$dj$ROW_US$dsig$ROW_US$planned$ROW_US$plan$ROW_US$line$ROW_US$prio$ROW_US"
          recs+="$priority$ROW_US$tier$ROW_US$worker$ROW_US$rank$ROW_US$cleanup$ROW_US$sprint$ROW_US$uncommitted$ROW_US$nobody$ROW_US"
          recs+="$kind$ROW_US${KIND_RANK[${kind:-_}]:-1}$ROW_US${KIND_LABEL[${kind:-_}]:-}$ROW_US$rsize$ROW_US$off$ROW_US"
          recs+="${RNK["$name"$'\t'"$lane"$'\t'"$key"]:-null}$ROW_US$gates$ROW_US$gwait$ROW_US${RLD["$name"$'\t'"$lane"$'\t'"$key"]:-}$ROW_US$own$ROW_RS"
        done <<<"$board"
        [ -z "$recs" ] || jq -Rsc --arg profile "$prof" --arg project "$name" --arg stage "$stage" \
          --arg lane "$lane" --arg repo "$repo" --arg today "$today" \
          --slurpfile active <(printf '%s\n' "$active") --arg pidle "$pidle" "$RANK_JQ$ROW_RECS_JQ"'rows_recs(
            .[0] as $key | .[1] as $text | (.[2] | fromjson) as $details | .[3] as $dsig
            | (.[4] | fromjson) as $planned | (.[5] | fromjson) as $plan | .[6] as $line | (.[7] | fromjson) as $prio
            | .[8] as $priority | (.[9] | fromjson) as $tier | .[10] as $worker | (.[11] | fromjson) as $wrank
            | (.[12] | fromjson) as $cleanup | (.[13] | fromjson) as $sprint | (.[14] | fromjson) as $uncommitted
            | .[15] as $nobody | .[16] as $kind | (.[17] | fromjson) as $krank | .[18] as $klabel | .[19] as $rsize
            | .[20] as $off | (.[21] | fromjson) as $frank | .[22] as $gates | .[23] as $gwait | .[24] as $rdue | .[25] as $owner
            | {profile: $profile, project: $project, stage: $stage, lane: $lane, owner: $owner, key: $key,
              text: $text, repo: $repo, prio: $prio, priority: $priority, tier: $tier, line: $line,
              worker: $worker, wrank: $wrank, frank: $frank, cleanup: $cleanup, sprint: $sprint, uncommitted: $uncommitted, details: $details, dsig: $dsig, planned: ($planned == 1),
              kind: $kind, krank: $krank, klabel: $klabel, row_size: $rsize}
              + (if $plan == 1 then {plan: true} else {} end)
              + (if $off != "" then {off: $off} else {} end)
              + (if $rdue != "" then {release_due: $rdue} else {} end)
              + (if $pidle != "" then {pool_idle: $pidle} else {} end)
              + (if $gwait != "" then {gate_wait: $gwait} elif $gates != "" and $owner == "agent" then {gated: true, gates: $gates} else {} end)
              + (if $nobody != "" then {nobody: $nobody, active: $active[0]} else {} end) | rank_fields($today))' <<<"$recs"
      done
    done < <(notes --profile "$prof" projects 2>/dev/null)
  done
}

# floor_pass -> 0 when fill_day reads the board for its floors' rows alone (CLEANUP_ONLY, REQUESTED_ONLY,
# GATED_ONLY, SPRINT_ONLY, ASK_ONLY, FLOOR_PROJECTS), which every scan under it then filters by floor_project and floor_row.
floor_pass() { [ -n "${CLEANUP_ONLY:-}${REQUESTED_ONLY:-}${GATED_ONLY:-}${SPRINT_ONLY:-}${ASK_ONLY:-}${FLOOR_PROJECTS:-}" ]; }

# floor_project <project> -> 0 for a project a floor pass may find a row in: any under the requested or
# gated floor, one of DISPATCH_CLEANUP_PROJECTS under the cleanup floor, one of FLOOR_PROJECTS under its
# project floor, one with an unstarted open sprint row (SPRINT_PROJECT) under the sprint top-up.
floor_project() {
  [ -n "${REQUESTED_ONLY:-}${GATED_ONLY:-}${ASK_ONLY:-}" ] && return 0
  [ -n "${CLEANUP_ONLY:-}" ] && [[ " $DISPATCH_CLEANUP_PROJECTS " == *" $1 "* ]] && return 0
  [ -n "${FLOOR_PROJECTS:-}" ] && [[ " $FLOOR_PROJECTS " == *" $1 "* ]] && return 0
  [ -n "${SPRINT_ONLY:-}" ] && [ -n "${SPRINT_PROJECT[$1]:-}" ]
}

# floor_row <project> <row> [gates] [id] -> 0 for a row a floor pass may read: a `#requested` row when the
# requested floor is under, a cleanup row of DISPATCH_CLEANUP_PROJECTS when the cleanup floor is, an
# agent row whose gates all cleared (<gates>, cmd_candidates' `gated`) under GATED_ONLY, any row of a
# FLOOR_PROJECTS project under its project floor, a row an open sprint holds (row_sprint on <id>) under SPRINT_ONLY, and a fresh ask row (ASK_ROW) under ASK_ONLY. It sets SPRINT, CLEANUP and KIND (row_sprint_set,
# cleanup_row_set), so a walk copies its own before it calls this.
floor_row() {
  [ -n "${GATED_ONLY:-}" ] && [ -n "${3:-}" ] && return 0
  [ -n "${REQUESTED_ONLY:-}" ] && [[ "${2%%<!--*}" =~ (^|[[:space:]])#requested([[:space:]]|$) ]] && return 0
  [ -n "${ASK_ONLY:-}" ] && [ -n "${ASK_ROW["$1"$'\t'"${4:-}"]:-}" ] && return 0
  [ -n "${FLOOR_PROJECTS:-}" ] && [[ " $FLOOR_PROJECTS " == *" $1 "* ]] && return 0
  [ -n "${SPRINT_ONLY:-}" ] && [ -n "${4:-}" ] && row_sprint_set "$1" "$4" && [ "$SPRINT" = 0 ] && return 0
  [ -n "${CLEANUP_ONLY:-}" ] && [[ " $DISPATCH_CLEANUP_PROJECTS " == *" $1 "* ]] && cleanup_row_set "$1" "$2" && [ "$CLEANUP" = 0 ]
}

# all_open -- candidates without the judged filter: every open, eligible row
all_open() { VERDICTS=/dev/null cmd_candidates; }

# unlisted_projects <project>... -> `<project>\t<why>` for each named project whose agent rows cmd_candidates leaves
# out by the project's own gates, in its order: no lab project of DISPATCH_PROFILES, no lab stage, no repo mapped, no
# checkout here, or a draft, which lists only its stage rollup rows and the rows under them (draft_scope). A project
# listed in full prints nothing, so a row it still leaves out (a hold, a plan) is no project's question. row_state
# reads it: each such row goes on its project's one decision-sheet line (route_rows, plan mighty-dawn P14).
unlisted_projects() {
  local prof name sheet _v stage draft repo w list
  local -A why=()
  # A project read failed is no unlisted project: rc 1, so row-state reads unreadable, never a sheet line for each.
  [ -n "$LAB_STAGES" ] || { say "unlisted_projects: no lab stages (notes projects --stages)" >&2; return 1; }
  for name in "$@"; do why[$name]="it is no lab project of profile $DISPATCH_PROFILES (notes projects)"; done
  for prof in $DISPATCH_PROFILES; do
    list=$(notes --profile "$prof" projects 2>/dev/null) || { say "unlisted_projects: notes --profile $prof projects failed" >&2; return 1; }
    while IFS=$'\t' read -r name sheet _v _; do
      [ -n "$name" ] && [ -n "${why[$name]:-}" ] || continue
      # A stage read that failed is no "no lab stage": rc 1 as above, or a healthy project's rows would join the sheet.
      stage=$(stage_of "$sheet") || { say "unlisted_projects: the lab stage of $name could not be read" >&2; return 1; }
      repo=$(project_repo_path "$name")
      if ! draft=$(stage_scope "$stage"); then w="it has no lab stage (${LAB_STAGES// /, })"
      elif [ -z "$repo" ]; then w="its project map names no repo"
      elif [ ! -d "$repo" ]; then w="no checkout of $repo on ${HOSTNAME%%.*}"
      elif [ -n "$draft" ]; then w="it is a draft (stage $stage): only its stage rollup rows and the rows under them dispatch"
      else w=''; fi
      why[$name]=$w
    done <<<"$list"
  done
  for name in "$@"; do [ -z "${why[$name]}" ] || printf '%s\t%s\n' "$name" "${why[$name]}"; done
}

# cmd_covered -> the projects whose agent rows an untagged worker takes, one a line: each project of
# DISPATCH_PROFILES at stage dev or later (dispatchable; a draft is not listed, though its stage rollup row and the rows under it dispatch, so triage files no new draft row for a worker), with a repo, and not off (off_project; a backfill project is listed, since its rows are agent work that starts later); none
# when no untagged worker reads the agent lane. inbox-triage's lane rule reads it, so a line for one
# of them is filed where the worker reads.
cmd_covered() {
  local prof name sheet repo _v
  untagged_reads "$(workers)" agent || return 0
  for prof in $DISPATCH_PROFILES; do
    while IFS=$'\t' read -r name sheet _v _; do
      [ -n "$name" ] && [ -z "$(BACKFILL_OPEN=1 off_project "$name")" ] && dispatchable "$(stage_of "$sheet")" || continue
      repo=$(project_repo_path "$name")
      [ -n "$repo" ] && [ -d "$repo" ] && echo "$name"
    done < <(notes --profile "$prof" projects 2>/dev/null)
  done | sort -u
}
