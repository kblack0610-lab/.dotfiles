//! The briefing, two documents from one read. The overview (`markdown`, `hub briefing --md`) is
//! the human's: headline, Needs you, the daily Decisions, what landed yesterday (products before
//! fleet tooling), one line per project that moved, builds and releases, overnight, money, and one
//! line to the second document. The agent briefing
//! (`agents_markdown`, `--agents-md`) is what the briefing was before the split: Needs you, one
//! line per area (Infra, Sessions, Workers overnight, Nightly, Delivery, Costs), then the detail.
//! `agentctl-briefing` writes both; `--json` is the same document for a surface.
//!
//! It composes the readers that already exist and adds no ranking of its own: Needs you is
//! Home's `needs` (the one ranking), folded by kind so nine asks take one line, not five. `build`
//! is pure over `Inputs`, and `gather` reads them. Each area is a level, one sentence, at most
//! `DETAILS_MAX` detail lines and the tab that owns the fact. A source that could not be read is
//! said in the headline's next line, never left to read as an all-clear (comms-standard).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use chrono::{Local, TimeZone};
use serde::Serialize;
use serde_json::Value;

use crate::burn::Account;
use crate::capacity::clock;
use crate::costs::Call;
use crate::display::{Notes, Role, Shown};
use crate::fleet::runner::Watch;
use crate::home::{self, Home, Kind, Need};
use crate::jobs::{self, Job};
use crate::queue::{self, Item, Queue, State};
use crate::reading::State as Reading;
use crate::releases::Release;
use crate::text::cap;
use agent_core::fmt::usd;
use agent_core::fmt::{age, plural};

mod details;
mod shipped;
use shipped::*;

/// Needs you holds at most this many items; past it, one less and a "more" line
/// (`channels.toml [channel.briefing]`).
pub const NEEDS_SHOWN: usize = 5;
/// Decisions names at most this many, then a "more" line, then the one-reply line
/// (`channels.toml [channel.briefing]` caps the section at 8).
pub const DECISIONS_SHOWN: usize = 6;
/// How long one line of Landed, Builds, Overnight and Money may be (the same channel's cap). A
/// Needs you item takes the `next` role's cap instead.
pub const ITEM_MAX: usize = 160;
/// How long one Areas line may be.
pub const AREA_MAX: usize = 200;
/// Detail lines an area keeps.
pub const DETAILS_MAX: usize = 3;
/// Days before yesterday that the averages are over.
pub const AVG_DAYS: usize = 7;
/// A stalled session counts as stuck past this idle time.
pub const STALL_MIN: i64 = 120;
/// Yesterday's spend over the average by this ratio is warn, by `BAD_RATIO` bad.
pub const WARN_RATIO: f64 = 1.25;
pub const BAD_RATIO: f64 = 1.5;
/// A dollar-capped source (the Lazer pool, a gateway key) past this share of its cap is warn.
pub const SPEND_WARN: f64 = 0.9;
/// The runners whose overnight pass the Nightly area reports; Workers counts them too.
pub const NIGHTLY_RUNNERS: [&str; 2] = ["dream", "nightly-sync"];
/// The briefing's own runner, left out of what it reports.
const SELF: &str = "briefing";
/// The window when `--since` is not given.
pub const DEFAULT_WINDOW_SECS: i64 = 12 * 3600;
/// Landed yesterday names at most this many changes, then one line for the fleet's own.
pub const LANDED_SHOWN: usize = 8;
/// Overnight names at most this many of each kind (failed work, red watches).
pub const OVERNIGHT_EACH: usize = 3;
/// Builds and releases names at most this many changes, then one line for the rest.
pub const BUILDS_SHOWN: usize = 12;
/// Projects names at most this many projects, then one line for the rest.
pub const PROJECTS_SHOWN: usize = 8;
/// The day-log area (`.config/areas/groups`, `@<repo> <area>`) that is the fleet's own tooling.
const FLEET_AREA: &str = "Fleet tooling";
/// The queue projects that are the fleet's own, so a failed item there is the agent briefing's.
const FLEET_PROJECTS: [&str; 3] = ["agent-runtime", "notes-cockpit", "dotfiles"];

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Level {
    #[default]
    Ok,
    Warn,
    Bad,
}

impl Level {
    pub fn word(self) -> &'static str {
        match self {
            Level::Ok => "ok",
            Level::Warn => "warn",
            Level::Bad => "bad",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Area {
    pub name: &'static str,
    pub level: Level,
    /// One note (`display::Shown`): cut at the role's cap, the uncut words in `full`.
    pub line: Shown,
    /// One note per fact; a run-on (a failed item's whole task) is cut as `line` is.
    pub details: Vec<Shown>,
    /// The hub tab that owns the fact (`layout.rs` ids), with its filter when it has one.
    pub link: &'static str,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Briefing {
    pub at: i64,
    pub since: i64,
    /// The agent briefing's headline: needs, and yesterday's merges and spend.
    pub headline: crate::display::Shown,
    /// The overview's headline: needs, and what yesterday landed.
    pub overview: String,
    /// One `next` per line of Needs you.
    pub needs: Vec<Shown>,
    /// The daily batch: each ask below critical (an approval too) and each plan approval, with its pick, then the
    /// one-reply line. Empty when none waits. The overview only (`markdown`).
    pub decisions: Vec<Shown>,
    /// Overview sections, one note per markdown bullet body.
    pub landed: Vec<Shown>,
    /// One line per project that merged, went red or shipped (`by_project`, not `projects`: the
    /// page guard reads a field by its name, and other pages carry a `projects` of their own).
    pub by_project: Vec<Shown>,
    pub builds: Vec<Shown>,
    pub overnight: Vec<Shown>,
    pub money: Vec<Shown>,
    pub areas: Vec<Area>,
    /// Detail facts for the UI, without the agent document's layout.
    pub details: Vec<Shown>,
    #[serde(skip)]
    pub(crate) details_markdown: details::Document,
    /// What could not be read.
    pub errors: Vec<Shown>,
}

/// What `build` reads. None is a source that could not be read; its reason is in `errors`.
#[derive(Default)]
pub struct Inputs {
    pub now: i64,
    pub since: i64,
    pub home: Home,
    /// fleet-sessions' state with the live asks and signals (`boards::state`).
    pub state: Value,
    pub queue: Option<Queue>,
    pub watches: Option<Vec<Watch>>,
    /// The machine's issues, from the newest system-health report written in the window.
    pub host: Vec<String>,
    /// agentctl runs that finished in the window.
    pub runs: Option<Vec<Job>>,
    /// agentctl calls made in the window.
    pub calls: Option<Vec<Call>>,
    /// day-log records of the days before today, oldest first.
    pub days: Vec<(String, Value)>,
    /// Queue items finished in the window.
    pub done: Option<Vec<Item>>,
    /// Queue items finished since the start of yesterday: the priority and type each landed PR
    /// is ranked by.
    pub landed_items: Option<Vec<Item>>,
    /// Each project's drill-down, ready to append to its Projects line: its lab summary, for a
    /// project that has one (`drill_links`).
    pub drill: BTreeMap<String, String>,
    /// `release-state show --json`: what is deployed where, and what deployed.
    pub releases: Option<Vec<Release>>,
    /// claude-acct's source rows (the Costs tab's Burn rows); None when unread or stale.
    pub sources: Option<Vec<Account>>,
    /// comms' one-line inbox summary.
    pub mail_stats: Option<String>,
    /// What the app stores and Steam made yesterday (`store-sales`); None when it could not run, or for
    /// a caller that renders no Money section.
    pub sales: Option<Vec<crate::money::Source>>,
    /// What the trader's paper accounts made yesterday (`money::trader`); None for a caller that
    /// renders no Money section.
    pub trader: Option<Vec<crate::money::Source>>,
    pub errors: Vec<Shown>,
}

/// The local date `days` before the one holding `t`, `YYYY-MM-DD`.
pub fn date_before(t: i64, days: i64) -> String {
    Local
        .timestamp_opt(t - days * 86_400, 0)
        .single()
        .map_or_else(String::new, |d| d.format("%Y-%m-%d").to_string())
}

/// Up to `n` names, then "and N more".
fn names(all: &[String], n: usize) -> String {
    let mut s = all.iter().take(n).cloned().collect::<Vec<_>>().join(", ");
    if all.len() > n {
        s += &format!(" and {} more", all.len() - n);
    }
    s
}

/// One Needs you item as a person acts on it: the action first, then the place, the id last.
/// `words` are cut so `tail` (the place and the id) always fits inside the one cap a `next`
/// text has (`[channel.ui]`, enforced by [`Shown::next`]): a long text is cut, an id never is.
fn next_line(words: &str, tail: &str) -> String {
    // A cap of 0 is "no limit" (`Caps`); a tail that fills the cap leaves the words 8 characters.
    let room = match Role::Next.caps().chars {
        0 => usize::MAX,
        max => max.saturating_sub(tail.chars().count() + 1).max(8),
    };
    let words = cap(words.trim_end_matches('.'), room);
    let stop = if tail.is_empty() && words.ends_with("...") {
        ""
    } else {
        "."
    };
    Shown::next(&format!("{words}{tail}{stop}"))
        .text()
        .to_string()
}

/// The place and id a row ends with, naming its kind so `ask dNreTJ` is not a bare code.
fn id_tail(n: &Need) -> String {
    match n.kind {
        Kind::Ask => format!(" (ask {})", n.id),
        Kind::Queue => format!(" (queue item {})", n.id),
        Kind::Session => format!(" (session {})", cap(home::tmux_name(&n.id), 30)),
        Kind::Sheet if n.project.is_empty() => " (your sheet)".into(),
        Kind::Sheet => format!(" (your sheet, {})", cap(&n.project, 30)),
        _ => String::new(),
    }
}

/// One Needs you line for a row.
fn need_line(n: &Need, now: i64) -> String {
    let waited = n.since.map(|s| age(now - s));
    let text = n.text.trim_end_matches('.');
    match n.kind {
        Kind::Ask => {
            let mut meta: Vec<String> = vec![];
            meta.extend((!n.project.is_empty()).then(|| n.project.clone()));
            meta.extend(waited);
            meta.extend(
                n.recommend
                    .as_ref()
                    .map(|r| format!("recommend {}", cap(r, 12))),
            );
            meta.push(format!("ask {}", n.id));
            next_line(
                &format!("Answer this ask: {text}"),
                &format!(" ({})", meta.join(", ")),
            )
        }
        Kind::Session => {
            let tail = id_tail(n).trim_end_matches(')').to_string();
            let waited = waited.map_or_else(String::new, |w| format!(", {w}"));
            next_line(&format!("Unblock: {text}"), &format!("{tail}{waited})"))
        }
        Kind::Queue => next_line(&format!("Decide this: {text}"), &id_tail(n)),
        Kind::Sheet => next_line(&format!("Do: {text}"), &id_tail(n)),
        _ => next_line(text, ""),
    }
}

/// Several rows of one kind as one line: what to do about how many, then the top one.
fn group_line(kind: Kind, rows: &[&Need]) -> String {
    let n = rows.len();
    let top = rows[0];
    let lead = match kind {
        Kind::Ask => {
            let held = rows.iter().filter(|r| r.target.is_some()).count();
            format!(
                "Answer {}, {held} holding up a session",
                plural(n, "ask", "asks")
            )
        }
        Kind::Session => format!("Unblock {n} sessions"),
        Kind::Queue => format!("Decide on {n} queue items"),
        Kind::Sheet => format!("Do {n} rows of your sheet"),
        Kind::Budget => {
            let ids: Vec<String> = rows
                .iter()
                .map(|r| r.id.trim_start_matches("budget:").to_string())
                .collect();
            return next_line(
                &format!("Raise {n} runner budgets: {}", names(&ids, 3)),
                " (Raise today on each card in Home, agent-web)",
            );
        }
        _ => format!("{n} more like this"),
    };
    next_line(&format!("{lead}; top: {}", top.text), &id_tail(top))
}

/// Needs you: Home.s ranking folded by kind, in the order each kind first ranks. Home holds only
/// what the human owns (`Kind::owner`), so every row folds; the headline count is Home.s
/// `waiting().count`, not the number of folded lines.
pub fn needs(rows: &[Need], now: i64) -> Vec<String> {
    let rows: Vec<&Need> = rows.iter().collect();
    let mut order: Vec<Kind> = vec![];
    let mut by: BTreeMap<Kind, Vec<&Need>> = BTreeMap::new();
    for r in &rows {
        if !by.contains_key(&r.kind) {
            order.push(r.kind);
        }
        by.entry(r.kind).or_default().push(r);
    }
    let mut lines: Vec<String> = order
        .iter()
        .flat_map(|k| {
            let g = &by[k];
            // The janitor's line says its own thing.
            if g.len() == 1 || matches!(k, Kind::Janitor) {
                g.iter().map(|r| need_line(r, now)).collect::<Vec<_>>()
            } else {
                vec![group_line(*k, g)]
            }
        })
        .collect();
    if lines.len() > NEEDS_SHOWN {
        let more = lines.len() - (NEEDS_SHOWN - 1);
        lines.truncate(NEEDS_SHOWN - 1);
        lines.push(format!(
            "{more} more on Home: run hub needs, or open the Home tab."
        ));
    }
    lines
}

/// A decision's recommended option as its line states the pick, cut to fit.
fn pick(n: &Need) -> Option<String> {
    n.recommend
        .as_ref()
        .filter(|r| !r.is_empty())
        .map(|r| cap(r, 40))
}

/// One Decisions line: the pick first, then the question and where it is answered.
fn decision_line(n: &Need, now: i64) -> String {
    let text = n.text.trim_end_matches('.');
    if n.kind == Kind::Session {
        let tail = format!(" (session {})", cap(home::tmux_name(&n.id), 30));
        return next_line(&format!("Approve the plan: {text}"), &tail);
    }
    let mut meta: Vec<String> = vec![];
    meta.extend((!n.project.is_empty()).then(|| n.project.clone()));
    meta.extend(n.since.map(|s| age(now - s)));
    meta.push(format!("ask {}", n.id));
    let tail = format!(" ({})", meta.join(", "));
    match pick(n) {
        Some(r) => next_line(&format!("Take {r} on: {text}"), &tail),
        None => next_line(&format!("No pick; choose on: {text}"), &tail),
    }
}

/// Decisions: what waits on the human and can wait a day (`Need::is_decision`: an ask the judge
/// levelled below critical, an approval included, or a plan approval), in Home's rank order, one line each with its pick,
/// then the line that answers them all. `agent-ask batch` (agentctl-briefing, before this reader)
/// parks, once per ask, what the last batch listed and nobody answered; back from that park, an
/// ask is listed here each day until it is answered or closed.
pub fn decisions(rows: &[Need], now: i64) -> Vec<String> {
    let rows: Vec<&Need> = rows.iter().filter(|n| n.is_decision()).collect();
    if rows.is_empty() {
        return vec![];
    }
    let mut lines: Vec<String> = rows
        .iter()
        .take(DECISIONS_SHOWN)
        .map(|n| decision_line(n, now))
        .collect();
    if rows.len() > DECISIONS_SHOWN {
        lines.push(format!(
            "{} more decisions: hub needs --json lists them under decisions.",
            rows.len() - DECISIONS_SHOWN
        ));
    }
    lines.push(
        "Reply once: Take all picks (Briefing, agent-web); the rest park once, then return daily."
            .into(),
    );
    lines
}

/// The overview's lines as `make` holds them, none left empty. Each keeps its uncut words in
/// `full`, which the markdown writer reads.
fn shown(lines: &[String], make: fn(&str) -> Shown) -> Vec<Shown> {
    lines
        .iter()
        .map(|l| make(l))
        .filter(|s| !s.is_empty())
        .collect()
}

/// An area's detail lines, each one note.
fn notes(lines: impl IntoIterator<Item = String>) -> Vec<Shown> {
    lines
        .into_iter()
        .map(|l| Shown::note(&l))
        .filter(|n| !n.is_empty())
        .collect()
}

fn infra(i: &Inputs) -> Area {
    let mut level = Level::Ok;
    let mut parts: Vec<String> = vec![];
    let mut details: Vec<String> = vec![];
    match &i.watches {
        None => {
            level = Level::Warn;
            parts.push("the watches could not be read".into());
        }
        Some(ws) => {
            let green = ws.iter().filter(|w| w.state == "OK").count();
            parts.push(format!("{green} of {} watches green", ws.len()));
            let (new, stale): (Vec<&Watch>, Vec<&Watch>) = ws
                .iter()
                .filter(|w| matches!(w.state.as_str(), "TRIP" | "ERROR"))
                .partition(|w| w.since.is_some_and(|s| s >= i.since));
            if !new.is_empty() {
                let loud = new
                    .iter()
                    .any(|w| matches!(w.severity.as_str(), "high" | "urgent"));
                level = level.max(if loud { Level::Bad } else { Level::Warn });
                parts.push(format!(
                    "{} since {}",
                    plural(new.len(), "new trip", "new trips"),
                    clock(i.since)
                ));
                details.extend(new.iter().map(|w| {
                    let what = if w.state == "ERROR" {
                        "cannot check"
                    } else {
                        "tripped"
                    };
                    let at = w
                        .since
                        .map_or_else(String::new, |s| format!(" at {}", clock(s)));
                    format!("{} {what}{at}", w.name)
                }));
            }
            if !stale.is_empty() {
                let named: Vec<String> = stale
                    .iter()
                    .map(|w| match w.since {
                        Some(s) => format!("{} {}", w.name, age(i.now - s)),
                        None => w.name.clone(),
                    })
                    .collect();
                parts.push(format!(
                    "{} ({})",
                    plural(stale.len(), "stale red", "stale reds"),
                    names(&named, 3)
                ));
            }
        }
    }
    let chips: Vec<String> = i
        .home
        .exceptions()
        .map(|c| {
            level = level.max(match c.level {
                home::Level::Red => Level::Bad,
                _ => Level::Warn,
            });
            let word = match c.level {
                home::Level::Red => "red",
                home::Level::Warn => "warn",
                _ => crate::reading::NO_DATA,
            };
            format!("{} {word}", c.name)
        })
        .collect();
    if !chips.is_empty() {
        parts.push(format!("domains {}", chips.join(", ")));
    }
    if !i.host.is_empty() {
        level = level.max(Level::Warn);
        parts.push(format!(
            "this machine has {}",
            plural(i.host.len(), "issue", "issues")
        ));
        details.push(format!("This machine: {}", i.host.join(", ")));
    }
    Area {
        name: "Infra",
        level,
        line: Shown::note(&parts.join("; ")),
        details: notes(details),
        link: "#infra",
    }
}

/// "N working, N need you, N stalled" as the Sessions card splits the live sessions: Need you is
/// Home's (`Home::waiting_sessions`), so a session Home lists is in neither other count (ar-8059).
fn session_split(i: &Inputs) -> String {
    let docs = i.state["sessions"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let vocab = crate::vocab::Vocab::from_state(&i.state);
    let rows = crate::session_table::rows(docs, &vocab, &Default::default(), &[]);
    let card = crate::cards::sessions(&rows, Ok(&i.home.waiting_sessions()));
    let n = |l: &str| {
        (card.parts.iter())
            .find(|p| p.label == l)
            .map(|p| p.value.clone())
    };
    let [w, y, s] = ["Working", "Need you", "Stalled"].map(|l| n(l).unwrap_or_default());
    format!("{w} working, {y} need you, {s} stalled")
}

fn sessions(i: &Inputs) -> Area {
    if i.state.is_null() {
        return Area {
            name: "Sessions",
            level: Level::Warn,
            line: Shown::note("no fleet state yet"),
            details: vec![],
            link: "#sessions",
        };
    }
    let mut line = session_split(i);
    let items: &[Item] = i.queue.as_ref().map_or(&[], |q| &q.items);
    let stuck: Vec<(String, i64)> = i.state["sessions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|s| s["bucket"] == "STALLED")
        .filter_map(|s| {
            let idle = s["idle_min"].as_i64().filter(|m| *m >= STALL_MIN)?;
            let tmux = home::tmux_name(s["target"].as_str().unwrap_or(""));
            let name = items
                .iter()
                .find(|it| {
                    it.state == State::Running
                        && it
                            .session
                            .as_deref()
                            .is_some_and(|x| home::tmux_name(x) == tmux)
                })
                .map_or_else(|| tmux.to_string(), |it| it.slug.clone());
            Some((name, idle))
        })
        .collect();
    let level = if stuck.is_empty() {
        Level::Ok
    } else {
        let named: Vec<String> = stuck.iter().map(|(n, _)| n.clone()).collect();
        line += &format!(
            "; {} over {}h ({})",
            plural(stuck.len(), "stalled", "stalled"),
            STALL_MIN / 60,
            names(&named, 3)
        );
        Level::Warn
    };
    Area {
        name: "Sessions",
        level,
        line: Shown::note(&line),
        details: notes(
            stuck
                .iter()
                .map(|(n, m)| format!("Idle {}: {n}", age(m * 60))),
        ),
        link: "#sessions",
    }
}

/// Each runner's newest run in the window, by name.
fn newest(runs: &[Job]) -> BTreeMap<&str, &Job> {
    let mut m: BTreeMap<&str, &Job> = BTreeMap::new();
    for j in runs.iter().filter(|j| j.name != SELF) {
        let e = m.entry(j.name.as_str()).or_insert(j);
        if j.finished > e.finished {
            *e = j;
        }
    }
    m
}

/// What the calls cost, $0 for none.
fn spent_in(calls: &[Call]) -> f64 {
    // Not sum(): an empty f64 sum is -0.0, which prints as "$-0.00".
    calls.iter().filter_map(|c| c.cost).fold(0.0, |a, c| a + c)
}

fn budget_stops(state: &Value) -> Vec<String> {
    state["budget"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| b["runner"].as_str().map(String::from))
        .collect()
}

fn workers(i: &Inputs) -> Area {
    let Some(runs) = &i.runs else {
        return Area {
            name: "Workers overnight",
            level: Level::Warn,
            line: Shown::note("the runner ledger could not be read"),
            details: vec![],
            link: "#sessions/runners",
        };
    };
    let last = newest(runs);
    let failed: Vec<&&Job> = last.values().filter(|j| j.ok == Some(false)).collect();
    let stops = budget_stops(&i.state);
    // A run that ended BLOCKED (a gate or a budget) did not do its work: not ok, not failed.
    let blocked: Vec<String> = last
        .values()
        .filter(|j| j.ok.is_none() && !stops.contains(&j.name))
        .map(|j| j.name.clone())
        .collect();
    let not_ok = last.values().filter(|j| j.ok != Some(true)).count();
    let mut line = if last.is_empty() {
        format!("no runner ran since {}", clock(i.since))
    } else {
        format!("{} of {} ok", last.len() - not_ok, last.len())
    };
    if let Some(calls) = &i.calls {
        let spent: f64 = spent_in(calls);
        line += &format!(", {}", usd(spent));
    }
    let mut level = Level::Ok;
    if !failed.is_empty() {
        level = Level::Bad;
        let named: Vec<String> = failed
            .iter()
            .map(|j| format!("{} {}", j.name, j.finished.map(clock).unwrap_or_default()))
            .collect();
        line += &format!(". Failed: {}", names(&named, 3));
    }
    if !stops.is_empty() {
        level = level.max(Level::Warn);
        line += &format!(". Budget stop: {}", names(&stops, 3));
    }
    if !blocked.is_empty() {
        level = level.max(Level::Warn);
        line += &format!(". Blocked: {}", names(&blocked, 3));
    }
    Area {
        name: "Workers overnight",
        level,
        line: Shown::note(&line),
        details: notes(failed.iter().map(|j| {
            format!(
                "{} ended {} at {}",
                j.name,
                j.result,
                j.finished.map(clock).unwrap_or_default()
            )
        })),
        link: if failed.is_empty() {
            "#sessions/runners"
        } else {
            "#sessions/runners?rs=failed"
        },
    }
}

fn nightly(i: &Inputs) -> Area {
    let mut level = Level::Ok;
    let mut ok: Vec<String> = vec![];
    let mut not: Vec<String> = vec![];
    let last = i.runs.as_deref().map(newest);
    for r in NIGHTLY_RUNNERS {
        match last.as_ref().map(|m| m.get(r)) {
            None => {
                level = level.max(Level::Warn);
                not.push(format!("{r} unknown"));
            }
            Some(None) => {
                level = level.max(Level::Warn);
                not.push(format!("{r} did not run"));
            }
            Some(Some(j)) if j.ok == Some(false) => {
                level = Level::Bad;
                not.push(format!("{r} {}", j.result.to_lowercase()));
            }
            Some(Some(j)) if j.ok.is_none() => {
                level = level.max(Level::Warn);
                not.push(format!("{r} {}", j.result.to_lowercase()));
            }
            Some(Some(_)) => ok.push(r.to_string()),
        }
    }
    let yesterday = date_before(i.now, 1);
    if i.days.iter().any(|(d, _)| *d == yesterday) {
        ok.push("day-log".into());
    } else {
        level = level.max(Level::Warn);
        not.push("day-log has no record for yesterday".into());
    }
    let mut details = vec![];
    let reds: Vec<String> = i.state["main"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|m| {
            details.push(m["reason"].as_str().unwrap_or("").to_string());
            format!("{} red", m["repo"].as_str().unwrap_or("?"))
        })
        .collect();
    if !reds.is_empty() {
        level = Level::Bad;
    }
    let mut parts = vec![];
    if !ok.is_empty() {
        parts.push(format!("{} ok", ok.join(", ")));
    }
    parts.extend(not);
    parts.extend(reds);
    Area {
        name: "Nightly",
        level,
        line: Shown::note(&parts.join("; ")),
        details: notes(details),
        link: "#infra",
    }
}

/// The record for yesterday and the mean of `f` over up to `AVG_DAYS` days before it.
fn yesterday_and_avg(
    i: &Inputs,
    f: impl Fn(&Value) -> Option<f64>,
) -> Option<(&Value, Option<f64>)> {
    let yesterday = date_before(i.now, 1);
    let at = i.days.iter().position(|(d, _)| *d == yesterday)?;
    let before: Vec<f64> = i.days[..at]
        .iter()
        .rev()
        .take(AVG_DAYS)
        .filter_map(|(_, r)| f(r))
        .collect();
    let avg = (!before.is_empty()).then(|| before.iter().sum::<f64>() / before.len() as f64);
    Some((&i.days[at].1, avg))
}

fn merged(r: &Value) -> Option<f64> {
    r["merged"].as_array().map(|a| a.len() as f64)
}

fn spent(r: &Value) -> Option<f64> {
    r["usage"]
        .as_array()?
        .iter()
        .find(|u| u["project"] == "TOTAL")?["cost_usd"]
        .as_f64()
}

fn delivery(i: &Inputs) -> Area {
    let mut level = Level::Ok;
    let mut parts = vec![];
    match yesterday_and_avg(i, merged) {
        None => {
            level = Level::Warn;
            parts.push("no day-log record for yesterday".into());
        }
        Some((rec, avg)) => {
            let row = crate::boards::day_row("", rec);
            let mut s = format!(
                "{} merged yesterday in {}",
                plural(row.merged, "PR", "PRs"),
                plural(row.repos, "repo", "repos")
            );
            if let Some(a) = avg {
                s += &format!(" (avg {a:.0})");
                if (row.merged as f64) < a / 2.0 {
                    level = Level::Warn;
                }
            }
            parts.push(s);
        }
    }
    let mut details = vec![];
    match &i.done {
        None => {
            level = level.max(Level::Warn);
            parts.push("the queue could not be read".into());
        }
        Some(done) => {
            let failed: Vec<&Item> = done
                .iter()
                .filter(|it| it.status.as_deref() == Some("failed"))
                .collect();
            let ok = done
                .iter()
                .filter(|it| it.status.as_deref() == Some("ok"))
                .count();
            let mut s = format!(
                "{} done since {}",
                plural(ok, "queue item", "queue items"),
                clock(i.since)
            );
            if !failed.is_empty() {
                level = level.max(Level::Warn);
                s += &format!(", {} failed", failed.len());
                details.extend(
                    failed
                        .iter()
                        .map(|it| format!("{} ({}) failed: {}", it.slug, it.project, it.title())),
                );
            }
            parts.push(s);
        }
    }
    Area {
        name: "Delivery",
        level,
        line: Shown::note(&parts.join("; ")),
        details: notes(details),
        link: "#flow",
    }
}

fn costs(i: &Inputs) -> Area {
    let mut level = Level::Ok;
    let mut parts = vec![];
    match yesterday_and_avg(i, spent) {
        Some((rec, avg)) if spent(rec).is_some() => {
            let y = spent(rec).unwrap_or(0.0);
            let mut s = format!("{} yesterday", usd(y));
            if let Some(a) = avg.filter(|a| *a > 0.0) {
                let pct = (y / a - 1.0) * 100.0;
                s += &format!(" (avg {}, {pct:+.0}%)", usd(a));
                if y > a * BAD_RATIO {
                    level = Level::Bad;
                } else if y > a * WARN_RATIO {
                    level = Level::Warn;
                }
            }
            parts.push(s);
        }
        _ => {
            level = Level::Warn;
            parts.push("no spend for yesterday in day-log".into());
        }
    }
    if let Some(calls) = &i.calls {
        let r: f64 = spent_in(calls);
        parts.push(format!("runners {} since {}", usd(r), clock(i.since)));
    }
    // Each dollar-capped source as the Burn rows read it; the windowed ones are the Burn section's.
    match &i.sources {
        Some(rows) => {
            for a in rows {
                let (Some(s), Some(b)) = (a.usd_used, a.usd_budget) else {
                    // a gateway key or pool claude-acct could not read says so, never drops out
                    if a.kind.starts_with("litellm") {
                        parts.push(format!("{} unknown", a.name));
                    }
                    continue;
                };
                if b > 0.0 && s >= b * SPEND_WARN {
                    level = level.max(Level::Warn);
                }
                parts.push(format!("{} {} of {}", a.name, usd(s), usd(b)));
            }
        }
        None => parts.push("sources unknown".into()),
    }
    Area {
        name: "Costs",
        level,
        line: Shown::note(&parts.join(", ")),
        details: vec![],
        link: "#costs",
    }
}

/// The overview's one line to the agent briefing: how many areas are not ok, and the worst.
fn agents_line(areas: &[Area]) -> String {
    let off: Vec<&Area> = areas.iter().filter(|a| a.level != Level::Ok).collect();
    let state = match off.iter().map(|a| a.level).max() {
        None => format!("all {} areas ok", areas.len()),
        Some(worst) => format!(
            "{} of {} areas not ok, worst {}",
            off.len(),
            areas.len(),
            worst.word()
        ),
    };
    format!("Agent systems: {state}. Detail: [[agents]].")
}

/// "As of Tue 06:50: 4 things need you.", the sentence both documents open with and
/// notes-cli's Morning block reads. It is the one count of Home's rows, and says how many of them
/// are the day's Decisions (`d`), listed in a section of their own.
fn as_of(i: &Inputs, n: usize, d: usize) -> String {
    let needs = match n {
        0 => "nothing needs you".to_string(),
        1 => "1 thing needs you".to_string(),
        n => format!("{n} things need you"),
    };
    let decided = match d {
        0 => String::new(),
        d => format!(", plus {d} daily decisions"),
    };
    format!("As of {}: {needs}{decided}.", day_clock(i.now))
}

fn headline(i: &Inputs, n: usize, d: usize) -> String {
    let mut s = as_of(i, n, d);
    if let Some((rec, avg)) = yesterday_and_avg(i, spent) {
        let row = crate::boards::day_row("", rec);
        s += &format!(
            " Yesterday {} in {}",
            plural(row.merged, "PR", "PRs"),
            plural(row.repos, "repo", "repos")
        );
        if let Some(y) = spent(rec) {
            s += &format!(", {} spent", usd(y));
            if let Some(a) = avg {
                s += &format!(" ({AVG_DAYS}-day avg {})", usd(a));
            }
        }
        s.push('.');
    }
    s
}

pub fn build(i: &Inputs) -> Briefing {
    // Home lists the day's decisions apart from Needs you (`Home.decisions`); the count is what
    // needs the human now, as Home's, and the decisions are named after it.
    let rows: Vec<Need> = i
        .home
        .needs
        .iter()
        .chain(&i.home.decisions)
        .cloned()
        .collect();
    let d = rows.iter().filter(|r| r.is_decision()).count();
    let waits: Vec<Need> = rows.iter().filter(|r| !r.is_decision()).cloned().collect();
    let n = waits.len();
    let needs = needs(&waits, i.now);
    let decisions = decisions(&rows, i.now);
    let areas = vec![
        infra(i),
        sessions(i),
        workers(i),
        nightly(i),
        delivery(i),
        costs(i),
    ];
    let (landed, summary) = landed(i);
    let (details, details_markdown) = details::build(i, &areas);
    Briefing {
        at: i.now,
        since: i.since,
        headline: crate::display::Shown::note(&headline(i, n, d)),
        overview: match summary {
            Some(s) => format!("{} {s}", as_of(i, n, d)),
            None => as_of(i, n, d),
        },
        needs: shown(&needs, Shown::next),
        decisions: shown(&decisions, Shown::next),
        landed: shown(&landed, Shown::note),
        by_project: shown(&projects(i), Shown::note),
        builds: shown(&builds(i), Shown::note),
        overnight: shown(&overnight(i), Shown::note),
        money: shown(&money_lines(i), Shown::note),
        details,
        details_markdown,
        areas,
        errors: i.home.errors.iter().chain(&i.errors).cloned().collect(),
    }
}

impl Briefing {
    /// `# Briefing`'s opening, shared by both documents: the headline, then what could not be read.
    fn top(&self, title: &str, headline: &str, see: &str) -> String {
        let mut s = format!("---\ngenerated: true\n---\n\n# {title}\n\n{headline}\n\n");
        if !self.errors.is_empty() {
            let why = format!(
                "{}, so this may be missing items: see {see}",
                plural(self.errors.len(), "source", "sources")
            );
            s += &format!("{}.\n\n", Reading::NotRead(why).sentence(""));
        }
        s
    }

    fn decisions_md(&self) -> String {
        let mut s = String::from("\n## Decisions\n\n");
        if self.decisions.is_empty() {
            s += "- nothing\n";
        }
        for d in &self.decisions {
            s += &format!("- {}\n", d.full());
        }
        s
    }

    fn needs_md(&self) -> String {
        let mut s = String::from("## Needs you\n\n");
        if self.needs.is_empty() {
            s += "- nothing\n";
        }
        for n in &self.needs {
            s += &format!("- {}\n", n.full());
        }
        s
    }

    /// The file `agentctl-briefing` writes as `briefing.md`: headline, Needs you, Decisions, Landed
    /// yesterday, Projects, Builds and releases, Overnight, Money, then one line to the agent briefing.
    /// notes-cli's Morning block reads the `As of ` line and the `- ` items under Needs you.
    pub fn markdown(&self) -> String {
        let mut s = self.top("Briefing", &self.overview, "the agents briefing");
        s += &self.needs_md();
        s += &self.decisions_md();
        for (title, lines) in [
            ("Landed yesterday", &self.landed),
            ("Projects", &self.by_project),
            ("Builds and releases", &self.builds),
            ("Overnight", &self.overnight),
            ("Money", &self.money),
        ] {
            s += &format!("\n## {title}\n\n");
            for l in lines {
                s += &format!("- {}\n", l.full());
            }
        }
        s += &format!("\n## Agents\n\n{}\n", agents_line(&self.areas));
        s
    }

    /// The file `agentctl-briefing` writes as `agents.md`: what the briefing was before the
    /// split. Headline, Needs you, Areas, then Details.
    pub fn agents_markdown(&self) -> String {
        let mut s = self.top("Agent briefing", self.headline.full(), "Details");
        s += &self.needs_md();
        s += &self.decisions_md();
        s += "\n## Areas\n\n";
        for a in &self.areas {
            let line = format!("{}: {}, {}", a.name, a.level.word(), a.line.full());
            s += &format!("- {}\n", cap(&line, AREA_MAX - 2));
        }
        if !self.details_markdown.text().is_empty() {
            s += "\n## Details\n\n";
            s += self.details_markdown.text();
            s += "\n";
        }
        s
    }
}

/// Home's "Since last night" starts this long before today's local midnight (18:00 the evening
/// before), so the evening's runs count at any hour of the day.
const NIGHT_FROM_SECS: i64 = 6 * 3600;
/// How often both surfaces re-read "Since last night": it composes the runs, calls, day records
/// and Prometheus, none of them watched, so it is read on this cadence while Home is shown.
pub const NIGHT_REFRESH: std::time::Duration = std::time::Duration::from_secs(60);
/// Where "Queue a fix" queues a bad area: every area is the fleet's own machinery.
pub const FIX_PROJECT: &str = "agent-runtime";

/// When Home's "Since last night" window starts for `now`.
fn last_night(now: i64) -> i64 {
    crate::text::local_day_start(now) - NIGHT_FROM_SECS
}

/// One row of "Since last night": an area that is not ok, and for a bad one the task "Queue a
/// fix" queues.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct NightRow {
    #[serde(flatten)]
    pub area: Area,
    pub fix: Option<Fix>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Fix {
    pub project: &'static str,
    pub task: String,
    /// The open queue item already carrying this area's fix for this window, so neither
    /// surface, nor a reload, queues it twice.
    pub queued: Option<String>,
}

/// Home's "Since last night" section on both surfaces (dashboards rules 4 and 8): the areas
/// that are not ok in the briefing's order, the ok ones folded into one line, and what this
/// read could not reach (Home's own errors are Home's to show).
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Night {
    pub at: i64,
    pub since: i64,
    /// "Thu 18:00": when the window starts.
    pub since_label: String,
    pub rows: Vec<NightRow>,
    /// "Infra, Delivery, Costs ok", "all 6 areas ok", or empty when none is.
    pub ok_line: String,
    pub errors: Vec<Shown>,
}

/// The task a bad area queues: what it says, its detail and the tab that has the facts.
pub fn fix_task(a: &Area, since: i64) -> String {
    let mut s = format!("{} {}.", fix_head(a.name, since), a.line.full());
    if !a.details.is_empty() {
        let all: Vec<&str> = a.details.iter().map(Shown::full).collect();
        s += &format!(" Detail: {}.", all.join("; "));
    }
    s += &format!(
        " The facts are on the hub's {} tab. Find the cause and fix it; if it is already fixed, close this with the proof.",
        a.link
    );
    s
}

/// What every fix task for area `name` in the window from `since` starts with.
fn fix_head(name: &str, since: i64) -> String {
    format!(
        "Fix what the briefing's {name} area reads bad since {}:",
        day_clock(since)
    )
}

fn day_clock(t: i64) -> String {
    Local
        .timestamp_opt(t, 0)
        .single()
        .map_or_else(String::new, |d| d.format("%a %H:%M").to_string())
}

/// The briefing over `i`, cut to Home's section.
pub fn night(i: &Inputs) -> Night {
    let b = build(i);
    let (ok, rows): (Vec<Area>, Vec<Area>) =
        b.areas.into_iter().partition(|a| a.level == Level::Ok);
    let ok_line = match (ok.len(), rows.is_empty()) {
        (0, _) => String::new(),
        (n, true) => format!("all {n} areas ok"),
        _ => format!(
            "{} ok",
            ok.iter().map(|a| a.name).collect::<Vec<_>>().join(", ")
        ),
    };
    let queued = |name: &str| {
        let head = fix_head(name, i.since);
        i.queue.as_ref().and_then(|q| {
            q.items
                .iter()
                .find(|it| it.state != queue::State::Done && it.task.starts_with(&head))
                .map(|it| it.slug.clone())
        })
    };
    Night {
        at: i.now,
        since: i.since,
        since_label: day_clock(i.since),
        rows: rows
            .into_iter()
            .map(|mut a| {
                // The fix task names every detail; the row keeps `DETAILS_MAX` of them.
                let fix = (a.level == Level::Bad).then(|| Fix {
                    project: FIX_PROJECT,
                    task: fix_task(&a, i.since),
                    queued: queued(a.name),
                });
                let more = a.details.len().saturating_sub(DETAILS_MAX);
                if more > 0 {
                    a.details.truncate(DETAILS_MAX);
                    a.details.push(Shown::note(&format!("and {more} more")));
                }
                NightRow { fix, area: a }
            })
            .collect(),
        ok_line,
        errors: i.errors.clone(),
    }
}

/// The newest `system-health-*.md` written at or after `since`: its "## Issues Detected"
/// bullets, each without its "-> do:" hint.
pub fn host_issues(dir: &Path, since: i64) -> Vec<String> {
    let newest = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("system-health-") && n.ends_with(".md"))
        })
        .max();
    let Some(f) = newest else { return vec![] };
    let fresh = std::fs::metadata(&f)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .is_some_and(|d| d.as_secs() as i64 >= since);
    if !fresh {
        return vec![];
    }
    let text = std::fs::read_to_string(&f).unwrap_or_default();
    issues(&text)
}

/// A system-health report's "## Issues Detected" bullets.
pub fn issues(md: &str) -> Vec<String> {
    md.lines()
        .skip_while(|l| !l.starts_with("## Issues Detected"))
        .skip(1)
        .take_while(|l| !l.starts_with("## "))
        .filter_map(|l| l.strip_prefix("- "))
        .map(|l| l.split(" -> do: ").next().unwrap_or(l).trim().to_string())
        .collect()
}

fn env_dir(k: &str, home: &Path, d: &str) -> PathBuf {
    std::env::var_os(k)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(d))
}

/// Each project's drill-down as the Projects line ends it: a wiki link to its lab summary
/// (`lab-status`). A project with none ends its line with no link: its anchor is the agents'
/// front door, and its path means nothing on the Daily page. A summary in both lab roots is the
/// personal one: the roots are tried in that order and the first link kept. Read from the
/// directories' listings.
fn drill_links(home: &Path) -> BTreeMap<String, String> {
    let list = |dir: PathBuf| -> Vec<String> {
        std::fs::read_dir(dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .collect()
    };
    let notes = home.join(".notes");
    let mut out = BTreeMap::new();
    for root in ["lab/projects/current", "lab/bnb/projects/current"] {
        for p in list(notes.join(root)) {
            if !out.contains_key(&p) && notes.join(root).join(&p).join("summary.md").is_file() {
                out.insert(p.clone(), format!("[[{root}/{p}/summary]]"));
            }
        }
    }
    out
}

/// Every input, read now for the window from `since`.
pub fn gather(since: i64, now: i64) -> Inputs {
    // Only the briefing reads the stores (Home's "Since last night" renders no Money section),
    // beside the other reads so their network waits overlap.
    let money = {
        let day = date_before(now, 1);
        std::thread::spawn(move || crate::money::read(&day))
    };
    let mut i = gather_from(since, now, || {
        let (state, queue, board, infra) = home::gather(true);
        let home = home::build(
            Some(&state),
            Some(&queue),
            Some(&board),
            infra.as_ref(),
            now,
        );
        (state, queue, home)
    });
    match money.join() {
        Ok(m) => {
            i.errors.extend(Shown::notes(m.unread()));
            i.sales = m.sales.ok();
            i.trader = Some(m.trader);
        }
        Err(_) => i.errors.note("money: panicked"),
    }
    i
}

/// Home's "Since last night" for a caller that has read Home already (agent-web caches its
/// infra, the hub TUI holds the fleet state and the queue), so nothing is read twice.
pub fn since_last_night(now: i64, state: Value, queue: Queue, home: Home) -> Night {
    night(&gather_from(last_night(now), now, || (state, queue, home)))
}

/// The inputs, with Home's from `home`, which runs beside the done list and the Prometheus read.
fn gather_from(since: i64, now: i64, home: impl FnOnce() -> (Value, Queue, Home)) -> Inputs {
    use crate::session_actions::System;
    let home_dir = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
    let mut errors = vec![];
    let (state, queue, home, done, sources) = std::thread::scope(|s| {
        let sources = s.spawn(|| {
            crate::prom::base()
                .and_then(|b| crate::prom::instant(&b, crate::burn::ACCOUNTS))
                .and_then(|series| {
                    let b = crate::burn::build(&series, crate::burn::Drip::default(), now);
                    match b.stale {
                        Some(note) => Err(note.to_string()),
                        None => Ok(b.accounts),
                    }
                })
        });
        let done = s.spawn(move || {
            queue::list_since(&System, "done", &date_before(since, 0)).map(|items| {
                items
                    .into_iter()
                    .filter(|it| {
                        it.finished
                            .as_deref()
                            .and_then(crate::fleet::ts)
                            .is_some_and(|f| f >= since)
                    })
                    .collect::<Vec<_>>()
            })
        });
        let (state, queue, home) = home();
        (
            state,
            queue,
            home,
            done.join().unwrap_or_else(|_| Err("panicked".into())),
            sources.join().unwrap_or_else(|_| Err("panicked".into())),
        )
    });
    let done = done
        .map_err(|e| errors.push(format!("agent-queue list --since: {e}")))
        .ok();
    let landed_items = queue::list_since(&System, "done", &date_before(now, 1))
        .map_err(|e| errors.push(format!("agent-queue list --since yesterday: {e}")))
        .ok();
    // Channel rows only: the briefing says drift and deploys, no release's rows.
    let rel = crate::releases::read(&System, &[]);
    errors.extend(rel.errors.iter().map(|e| e.full().to_string()));
    let releases = rel.errors.is_empty().then_some(rel.rows);
    let sources = sources
        .map_err(|e| errors.push(format!("claude-acct sources: {e}")))
        .ok();

    let (wdir, wstate) = crate::fleet::runner::watch_dirs(&home_dir.to_string_lossy(), |k| {
        std::env::var(k).unwrap_or_default()
    });
    let watches = crate::fleet::runner::watches(&wdir, &wstate)
        .map_err(|e| errors.push(format!("watches: {e}")))
        .ok();

    let (runs, run_errors) = jobs::agentctl_runs(&jobs::Paths::from_env(), since);
    let runs = runs
        .into_iter()
        .filter(|j| j.state == jobs::State::Done)
        .collect();
    errors.extend(run_errors);

    let calls_path = crate::fleet::Paths::from_env().calls;
    let calls = std::fs::read_to_string(&calls_path)
        .map(|t| crate::costs::calls(&t, since))
        .map_err(|e| errors.push(format!("{}: {e}", calls_path.display())))
        .ok();

    let today = date_before(now, 0);
    let dir = crate::boards::daylog_dir();
    let all: Vec<String> = crate::boards::days(&dir)
        .into_iter()
        .filter(|d| *d < today)
        .collect();
    let days = all[all.len().saturating_sub(AVG_DAYS + 1)..]
        .iter()
        .filter_map(|d| crate::boards::record(&dir, Some(d)).map(|r| (d.clone(), r)))
        .collect();

    let comms = crate::signals::Paths::from_env().comms;
    Inputs {
        now,
        since,
        state,
        queue: Some(queue),
        watches,
        host: host_issues(
            &env_dir("BRIEFING_HEALTH_DIR", &home_dir, ".cache/system-health"),
            since,
        ),
        runs: Some(runs),
        calls,
        days,
        done,
        landed_items,
        releases,
        drill: drill_links(&home_dir),
        sources,
        mail_stats: std::fs::read_to_string(comms.join("stats-summary.txt"))
            .ok()
            .filter(|s| !s.trim().is_empty()),
        sales: None,
        trader: None,
        errors: Shown::notes(errors),
        home,
    }
}

#[cfg(test)]
mod tests;
