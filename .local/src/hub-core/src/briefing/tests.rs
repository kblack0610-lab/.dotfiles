use super::*;
use crate::display::grader;
use crate::jobs::{Source, State as JobState};
use serde_json::json;

/// 2026-11-07T06:45:00-0800.
const NOW: i64 = 1_794_066_300;
const SINCE: i64 = NOW - 12 * 3600;

fn run(name: &str, ok: Option<bool>, result: &str, finished: i64) -> Job {
    let mut j = Job::new(Source::Agentctl, name, JobState::Done);
    j.ok = ok;
    j.result = result.into();
    j.finished = Some(finished);
    j
}

fn watch(name: &str, state: &str, since: i64) -> Watch {
    Watch {
        name: name.into(),
        state: state.into(),
        severity: "normal".into(),
        since: Some(since),
        lastrun: None,
        lasttrip: None,
        ..Default::default()
    }
}

fn day(date: &str, merged: usize, cost: f64) -> (String, Value) {
    let prs: Vec<Value> = (0..merged)
        .map(|k| json!({"repo": format!("r{}", k % 3)}))
        .collect();
    (
        date.into(),
        json!({"merged": prs, "usage": [{"project": "TOTAL", "sessions": 10, "cost_usd": cost}]}),
    )
}

/// Everything green: every runner ok, no trip, no red main, spend at its average.
fn green() -> Inputs {
    let mut days: Vec<(String, Value)> = (1..=8)
        .rev()
        .map(|d| day(&date_before(NOW, d), 400, 800.0))
        .collect();
    days.last_mut().unwrap().1 = day("", 410, 810.0).1;
    Inputs {
        now: NOW,
        since: SINCE,
        state: json!({
            "generated_epoch": NOW,
            "counts": {"WORKING": 14, "NEEDS": 0, "STALLED": 0},
            "sessions": [], "asks": [], "main": [], "budget": [], "janitor": [],
        }),
        queue: Some(Queue::default()),
        watches: Some(vec![
            watch("board-open", "OK", NOW - 86_400 * 3),
            watch("fleet-liveness", "OK", NOW - 86_400 * 3),
        ]),
        runs: Some(vec![
            run("dream", Some(true), "WORKED", NOW - 3 * 3600),
            run("nightly-sync", Some(true), "WORKED", NOW - 7 * 3600),
            run("shepherd", Some(true), "WORKED", NOW - 4 * 3600),
            run("briefing", Some(false), "FAILED", NOW - 11 * 3600),
        ]),
        calls: Some(vec![]),
        days,
        done: Some(vec![]),
        sources: Some(vec![
            Account {
                name: "main".into(),
                kind: "claude".into(),
                ..Default::default()
            },
            Account {
                name: "lazer".into(),
                kind: "litellm-team".into(),
                usd_used: Some(46.0),
                usd_budget: Some(250.0),
                ..Default::default()
            },
        ]),
        ..Default::default()
    }
}

fn area<'a>(b: &'a Briefing, name: &str) -> &'a Area {
    b.areas.iter().find(|a| a.name == name).unwrap()
}

#[test]
fn an_all_green_state_renders_every_area_ok_with_no_detail_lines() {
    let b = build(&green());
    assert!(
        b.areas
            .iter()
            .all(|a| a.level == Level::Ok && a.details.is_empty()),
        "{:#?}",
        b.areas
    );
    assert_eq!(b.areas.len(), 6);
    assert_eq!(area(&b, "Workers overnight").line, "3 of 3 ok, $0.00");
    assert_eq!(area(&b, "Nightly").line, "dream, nightly-sync, day-log ok");
    assert_eq!(area(&b, "Infra").line, "2 of 2 watches green");
    assert!(b.needs.is_empty());
    let md = b.agents_markdown();
    assert!(md.contains("- nothing\n"), "{md}");
    assert!(
        md.contains("\n- Costs: ok, $810 yesterday (avg $800, +1%), runners $0.00 since"),
        "{md}"
    );
    // Details holds the runner table and nothing an area raised.
    let details = md.split("## Details").nth(1).unwrap();
    assert_eq!(details.matches("### ").count(), 1, "{md}");
    assert!(details.contains("### Runners since "), "{md}");
    assert!(b
        .headline
        .text()
        .contains("nothing needs you. Yesterday 410 PRs in 3 repos, $810 spent (7-day avg $800)."));
}

#[test]
fn a_failed_runner_and_a_six_day_red_read_workers_bad_and_a_stale_count() {
    let mut i = green();
    i.runs.as_mut().unwrap().push(run(
        "wave-roll",
        Some(false),
        "FAILED",
        NOW - 4 * 3600 - 600,
    ));
    i.watches
        .as_mut()
        .unwrap()
        .push(watch("playground-nightly", "TRIP", NOW - 6 * 86_400));
    let b = build(&i);
    let w = area(&b, "Workers overnight");
    assert_eq!(w.level, Level::Bad);
    assert!(
        w.line
            .text()
            .starts_with("3 of 4 ok, $0.00. Failed: wave-roll "),
        "{}",
        w.line
    );
    assert_eq!(w.link, "#sessions/runners?rs=failed");
    assert_eq!(w.details.len(), 1);
    let inf = area(&b, "Infra");
    assert_eq!(
        inf.line,
        "2 of 3 watches green; 1 stale red (playground-nightly 6d)"
    );
    // A red from before the window is a count, not a page: the level stays.
    assert_eq!(inf.level, Level::Ok);
    assert!(b.agents_markdown().contains("| wave-roll | 1 | "));

    // Negative control: the same fixture without the failed runner reads ok.
    i.runs.as_mut().unwrap().retain(|j| j.name != "wave-roll");
    assert_eq!(area(&build(&i), "Workers overnight").level, Level::Ok);
}

#[test]
fn since_last_night_shows_what_is_not_ok_and_a_bad_area_carries_its_fix() {
    let n = night(&green());
    assert!(n.rows.is_empty(), "{:#?}", n.rows);
    assert_eq!(n.ok_line, "all 6 areas ok");

    let mut i = green();
    i.runs
        .as_mut()
        .unwrap()
        .push(run("wave-roll", Some(false), "FAILED", NOW - 3600));
    i.runs
        .as_mut()
        .unwrap()
        .push(run("dream", None, "BLOCKED", NOW - 1800));
    i.errors.note("watches: no such dir");
    i.home.errors.note("no fleet state yet");
    let n = night(&i);
    let names: Vec<&str> = n.rows.iter().map(|r| r.area.name).collect();
    assert_eq!(names, ["Workers overnight", "Nightly"], "briefing order");
    let w = &n.rows[0];
    assert_eq!(w.area.level, Level::Bad);
    let fix = w.fix.as_ref().expect("a bad area queues a fix");
    assert_eq!(fix.project, FIX_PROJECT);
    assert!(
        fix.task
            .starts_with("Fix what the briefing's Workers overnight area reads bad since ")
            && fix.task.contains(w.area.line.text())
            && fix.task.contains("#sessions/runners?rs=failed"),
        "{}",
        fix.task
    );
    assert_eq!(n.rows[1].area.level, Level::Warn);
    assert!(n.rows[1].fix.is_none(), "only a bad area queues a fix");
    assert_eq!(n.ok_line, "Infra, Sessions, Delivery, Costs ok");
    assert_eq!(n.errors, ["watches: no such dir"], "Home shows its own");
    let v = serde_json::to_value(&n).unwrap();
    assert_eq!(
        v["rows"][0]["name"], "Workers overnight",
        "the area is flat"
    );
    assert_eq!(v["rows"][0]["level"], "bad");
    assert_eq!(v["rows"][0]["fix"]["project"], FIX_PROJECT);
    assert_eq!(fix.queued, None);

    let open = |slug: &str, state, task: &str| queue::Item {
        slug: slug.into(),
        state,
        task: task.into(),
        ..Default::default()
    };
    i.queue.as_mut().unwrap().items = vec![
        open("old", queue::State::Done, &fix.task),
        open(
            "other",
            queue::State::Queued,
            "Fix what the briefing's Nightly area",
        ),
        open(
            "fix-1",
            queue::State::Running,
            &format!("{} earlier line.", fix_head("Workers overnight", i.since)),
        ),
    ];
    let n = night(&i);
    assert_eq!(
        n.rows[0].fix.as_ref().unwrap().queued.as_deref(),
        Some("fix-1"),
        "an open item for this area and window, whatever its line, is the fix already queued"
    );
    i.since -= 86_400;
    let n = night(&i);
    assert_eq!(
        n.rows[0].fix.as_ref().unwrap().queued,
        None,
        "a new window offers it again"
    );
}

/// Home's Since last night sends each area's line and details as cut notes, and a pile of
/// failed items as `DETAILS_MAX` of them and a count, never one run-on (ar-8330).
#[test]
fn a_night_row_cuts_its_line_and_details_and_counts_the_rest() {
    let mut i = green();
    let failed = |n: usize| {
        let mut it = item(&format!("fail-{n}"), "orbit:orb-1", "normal");
        it.project = "orbit".into();
        it.title = crate::display::Shown::name(&format!("fix(orb): {}", "long words ".repeat(40)));
        it.status = Some("failed".into());
        it
    };
    i.done = Some((0..5).map(failed).collect());
    let n = night(&i);
    let d = &n
        .rows
        .iter()
        .find(|r| r.area.name == "Delivery")
        .unwrap()
        .area;
    assert_eq!(d.details.len(), DETAILS_MAX + 1);
    assert_eq!(d.details[DETAILS_MAX], "and 2 more");
    let v = serde_json::to_value(&n).unwrap();
    let row = v["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["name"] == "Delivery")
        .unwrap();
    for t in row["details"].as_array().unwrap() {
        assert_eq!(t["role"], "note");
        assert!(t["text"].as_str().unwrap().chars().count() <= 200, "{t}");
    }
    assert_eq!(row["line"]["role"], "note");
    // Negative control: the briefing's own area, and the fix task, keep every failed item.
    let whole = build(&i)
        .areas
        .into_iter()
        .find(|a| a.name == "Delivery")
        .unwrap();
    assert_eq!(whole.details.len(), 5);
    assert!(fix_task(&whole, i.since).contains("fail-4"));
}

#[test]
fn last_night_is_six_in_the_evening_before_today() {
    let t = last_night(NOW);
    let d = Local.timestamp_opt(t, 0).single().unwrap();
    assert_eq!(d.format("%H:%M").to_string(), "18:00");
    assert!(t < NOW && NOW - t <= 30 * 3600 + 3600, "{t}");
}

#[test]
fn a_blocked_run_is_not_ok_in_workers_or_nightly() {
    let mut i = green();
    i.runs
        .as_mut()
        .unwrap()
        .push(run("dream", None, "BLOCKED", NOW - 3600));
    let b = build(&i);
    let w = area(&b, "Workers overnight");
    assert_eq!(w.level, Level::Warn);
    assert_eq!(w.line, "2 of 3 ok, $0.00. Blocked: dream");
    let n = area(&b, "Nightly");
    assert_eq!(n.level, Level::Warn);
    assert_eq!(n.line, "nightly-sync, day-log ok; dream blocked");
    // A budget stop is named once, as the stop.
    i.state["budget"] = serde_json::json!([{"runner": "dream", "detail": "$10.20 of $10"}]);
    let w = area(&build(&i), "Workers overnight").clone();
    assert_eq!(w.line, "2 of 3 ok, $0.00. Budget stop: dream");
}

#[test]
fn a_trip_in_the_window_is_named_and_a_loud_one_is_bad() {
    let mut i = green();
    let mut w = watch("source-pace", "TRIP", NOW - 3600);
    w.severity = "high".into();
    i.watches.as_mut().unwrap().push(w);
    let inf = area(&build(&i), "Infra").clone();
    assert_eq!(inf.level, Level::Bad);
    assert_eq!(inf.details.len(), 1);
    assert!(inf.details[0].text().starts_with("source-pace tripped at "));
}

fn need(kind: Kind, id: &str, text: &str) -> Need {
    Need {
        item: None,
        kind,
        need: home::NeedKind::Ask,
        rank: 0,
        ask: None,
        project: "p".into(),
        text: text.into(),
        id: id.into(),
        target: None,
        since: Some(NOW - 9 * 3600),
        recommend: None,
        score: None,
    }
}

/// An ask record the judge levelled, for a row that is a decision when the level is below critical.
fn levelled(level: &str) -> crate::boards::Ask {
    crate::boards::Ask {
        kind: "question".into(),
        judge_level: level.into(),
        ..Default::default()
    }
}

#[test]
fn needs_fold_by_kind_in_rank_order() {
    let mut rows: Vec<Need> = (0..9)
        .map(|k| need(Kind::Ask, &format!("ask{k}A"), &format!("Question {k}?")))
        .collect();
    rows[0].recommend = Some("a".into());
    rows[0].target = Some("lab/s:1".into());
    rows.push(need(
        Kind::Budget,
        "budget:dream",
        "dream stopped at its budget: $10.",
    ));
    let lines = needs(&rows, NOW);
    assert_eq!(
        lines,
        [
            "Answer 9 asks, 1 holding up a session; top: Question 0? (ask ask0A).",
            "dream stopped at its budget: $10.",
        ]
    );
}

/// A row of each kind, as it reads on the briefing: the action first, the place, the id last.
#[test]
fn a_needs_line_leads_with_the_action_and_ends_with_the_id() {
    let mut ask = need(Kind::Ask, "dNreTJ", "Send the post on mastodon.");
    ask.recommend = Some("send".into());
    let session = need(Kind::Session, "lab/dotfiles:3", "plan awaiting approval");
    let queue = need(Kind::Queue, "ar-4381", "Pick the cap");
    let mut sheet = need(Kind::Sheet, "row", "Call the vet");
    sheet.project = "home".into();
    for (n, want) in [
        (
            ask,
            "Answer this ask: Send the post on mastodon (p, 9h, recommend send, ask dNreTJ).",
        ),
        (
            session,
            "Unblock: plan awaiting approval (session dotfiles, 9h).",
        ),
        (queue, "Decide this: Pick the cap (queue item ar-4381)."),
        (sheet, "Do: Call the vet (your sheet, home)."),
    ] {
        let got = need_line(&n, NOW);
        assert_eq!(got, want);
        assert_eq!(
            grader::grade(&["--channel", "ui", "--role", "next"], &got),
            Vec::<String>::new(),
            "{got}"
        );
    }
}

/// The text is what gives way: a long one is cut and its place and id still end the line,
/// inside the `next` cap.
#[test]
fn a_long_text_is_cut_and_the_id_still_ends_the_line() {
    let long = "Send the post \"Apociseum Mastodon: Screenshot Saturday 2026-11-21\" on mastodon for the studio account before the weekend";
    let mut ask = need(Kind::Ask, "dNreTJ", long);
    ask.recommend = Some("send it as written, with the screenshot".into());
    let line = need_line(&ask, NOW);
    let cap = Role::Next.caps().chars;
    assert!(line.chars().count() <= cap, "{line}");
    assert!(
        line.contains("...") && line.ends_with("ask dNreTJ)."),
        "{line}"
    );
    assert!(line.starts_with("Answer this ask: Send the post"), "{line}");
    let mut rows = vec![ask];
    rows.extend((0..4).map(|k| need(Kind::Ask, &format!("a{k}"), &format!("{long} {k}"))));
    for l in needs(&rows, NOW) {
        assert!(l.chars().count() <= cap, "{l}");
    }
}

/// The whole overview, with a row of every kind, is clean under the briefing and ui lint.
#[test]
fn the_briefing_fixture_passes_its_lint() {
    let mut i = green();
    let mut ask = need(
        Kind::Ask,
        "dNreTJ",
        "Send the post on mastodon for the studio account.",
    );
    ask.recommend = Some("send".into());
    let mut sheet = need(Kind::Sheet, "row", "Call the vet");
    sheet.project = "home".into();
    let mut batched = need(Kind::Ask, "qRsTuV", "Which repo takes the guard?");
    batched.recommend = Some("dotfiles".into());
    batched.ask = Some(levelled("repo"));
    let mut plan = need(Kind::Session, "lab/dotfiles:4", "Plan: one Decisions batch");
    plan.need = home::NeedKind::Plan;
    i.home.needs = vec![
        ask,
        batched,
        plan,
        need(Kind::Ask, "kLmNoP", "Second question?"),
        need(Kind::Session, "lab/dotfiles:3", "plan awaiting approval"),
        need(Kind::Queue, "ar-4381", "Pick the cap"),
        sheet,
    ];
    i.sales = Some(vec![]);
    i.trader = Some(vec![]);
    let b = build(&i);
    let md = b.markdown();
    let found = grader::grade(&["--channel", "briefing"], &md);
    assert!(found.is_empty(), "{found:?}\n{md}");
    for l in &b.needs {
        let f = grader::grade(&["--channel", "ui", "--role", "next"], l.text());
        assert!(f.is_empty(), "{l}: {f:?}");
    }
    // Negative control: the line this replaced, a bare id up front, fails the same lint.
    let old = "- dNreTJ: Answer ask: Send the post (p, 9h).\n";
    assert!(grader::grade(
        &["--channel", "briefing"],
        &md.replace(&format!("- {}\n", b.needs[0]), old)
    )
    .iter()
    .any(|c| c == "item-id"));
}

/// A stalled session's detail leads with how long it idled, its name after: the old
/// "dotfiles-agent-14 idle 6d" opened with an id and failed briefing-agents (ar-3865).
#[test]
fn a_stalled_session_detail_leads_with_the_idle_time() {
    let mut i = green();
    i.state["counts"]["STALLED"] = json!(1);
    i.state["sessions"] = json!([
        {"bucket": "STALLED", "idle_min": STALL_MIN * 36, "target": "lab/dotfiles-agent-14:1"}
    ]);
    let b = build(&i);
    let s = area(&b, "Sessions");
    assert_eq!(s.level, Level::Warn);
    assert!(
        s.details.iter().all(|d| d.text().starts_with("Idle ")),
        "{:?}",
        s.details
    );
    assert!(
        s.details[0].text().ends_with(": dotfiles-agent-14"),
        "{:?}",
        s.details
    );
    let md = b.agents_markdown();
    let found = grader::grade(&["--channel", "briefing-agents"], &md);
    assert!(!found.iter().any(|c| c == "item-id"), "{found:?}\n{md}");
    // Negative control: the old order fails the same lint.
    let old = md.replace(s.details[0].text(), "dotfiles-agent-14 idle 3d");
    assert_ne!(old, md);
    let found = grader::grade(&["--channel", "briefing-agents"], &old);
    assert!(found.iter().any(|c| c == "item-id"), "{found:?}\n{old}");
}

/// The uncut words of each line.
fn fulls(v: &[Shown]) -> Vec<&str> {
    v.iter().map(Shown::full).collect()
}

#[test]
fn the_daily_batch_lists_decisions_with_their_pick_and_leaves_them_out_of_needs_you() {
    let mut i = green();
    let ask = |id: &str, text: &str, level: &str, pick: Option<&str>| {
        let mut n = need(Kind::Ask, id, text);
        n.ask = Some(levelled(level));
        n.recommend = pick.map(String::from);
        n
    };
    let mut plan = need(Kind::Session, "lab/dotfiles:4", "Plan: one batch");
    plan.need = home::NeedKind::Plan;
    i.home.needs = vec![
        ask("crit01", "Send the release post?", "critical", Some("send")),
        ask(
            "bat001",
            "Which repo takes the guard?",
            "repo",
            Some("dotfiles"),
        ),
        ask("bat002", "Rename the lane?", "fleet", None),
        plan,
        need(Kind::Queue, "ar-1", "Pick the cap"),
    ];
    let b = build(&i);
    let waits = fulls(&b.needs).join("\n");
    assert!(
        waits.contains("crit01") && waits.contains("ar-1"),
        "{waits}"
    );
    assert!(
        !waits.contains("bat00") && !waits.contains("Plan: one batch"),
        "{waits}"
    );
    let d = fulls(&b.decisions);
    assert_eq!(d.len(), 4, "{d:?}");
    assert!(
        d[0].starts_with("Take dotfiles on: Which repo takes the guard?"),
        "{d:?}"
    );
    assert!(d[0].contains("ask bat001"), "{d:?}");
    assert!(
        d[1].starts_with("No pick; choose on: Rename the lane?"),
        "{d:?}"
    );
    assert!(
        d[2].starts_with("Approve the plan: Plan: one batch"),
        "{d:?}"
    );
    assert!(d[3].starts_with("Reply once: Take all picks"), "{d:?}");
    // The count is what needs the human now, as Home's; the day's decisions are named after it.
    assert!(
        b.overview.starts_with(&format!(
            "As of {}: 2 things need you, plus 3 daily decisions.",
            day_clock(i.now)
        )),
        "{}",
        b.overview
    );
    let md = b.markdown();
    assert!(md.contains("## Decisions\n\n- Take dotfiles on:"), "{md}");
    for l in &b.decisions {
        let f = grader::grade(&["--channel", "ui", "--role", "next"], l.text());
        assert!(f.is_empty(), "{l}: {f:?}");
    }
    // Negative control: with nothing batched the section says so and no reply line shows.
    i.home.needs.retain(|n| !n.is_decision());
    let b = build(&i);
    assert!(b.decisions.is_empty());
    assert!(b.markdown().contains("## Decisions\n\n- nothing\n"));
}

#[test]
fn a_long_batch_names_six_then_counts_the_rest_inside_the_section_cap() {
    let rows: Vec<Need> = (0..9)
        .map(|k| {
            let mut n = need(Kind::Ask, &format!("bat{k:03}"), &format!("Question {k}?"));
            n.ask = Some(levelled("self"));
            n
        })
        .collect();
    let lines = decisions(&rows, NOW);
    assert_eq!(lines.len(), DECISIONS_SHOWN + 2, "{lines:?}");
    assert!(
        lines[DECISIONS_SHOWN].starts_with("3 more decisions: hub needs --json"),
        "{lines:?}"
    );
    assert!(lines.last().unwrap().starts_with("Reply once"));
    assert!(
        decisions(&[need(Kind::Ask, "a", "Q?")], NOW).is_empty(),
        "an unlevelled ask is not a decision"
    );
}

/// A folded group still names the place of its top row, and a sheet row with no project
/// has no empty bracket.
#[test]
fn a_group_names_the_place_of_its_top_row() {
    let rows: Vec<Need> = (0..3)
        .map(|k| {
            need(
                Kind::Session,
                &format!("lab/s{k}:1"),
                "plan awaiting approval",
            )
        })
        .collect();
    assert_eq!(
        needs(&rows, NOW),
        ["Unblock 3 sessions; top: plan awaiting approval (session s0)."]
    );
    let mut sheet = need(Kind::Sheet, "row", "Call the vet");
    sheet.project = String::new();
    assert_eq!(need_line(&sheet, NOW), "Do: Call the vet (your sheet).");
    let rows = [sheet.clone(), sheet];
    assert_eq!(
        needs(&rows, NOW),
        ["Do 2 rows of your sheet; top: Call the vet (your sheet)."]
    );
}

#[test]
fn the_headline_counts_home_rows_not_folded_lines() {
    let mut i = green();
    i.home.needs = (0..9)
        .map(|k| need(Kind::Ask, &format!("ask{k}A"), &format!("Question {k}?")))
        .collect();
    i.home.routed = vec![need(Kind::Nightly, "repo", "repo red")];
    let b = build(&i);
    // Nine asks fold to one line, but Home lists nine; the routed nightly is not a need.
    assert_eq!(b.needs.len(), 1);
    assert!(
        b.headline.text().contains("9 things need you"),
        "{}",
        b.headline
    );
    assert_eq!(i.home.waiting().count, 9);
}

#[test]
fn past_five_kinds_the_last_slot_points_at_home() {
    let rows = [
        need(Kind::Stopped, "stopped:x", "Dispatch stopped 2h: hold."),
        need(Kind::Ask, "a1", "Q?"),
        need(Kind::Session, "lab/s:1", "Dialog"),
        need(Kind::Queue, "q1", "Do q1"),
        need(Kind::Budget, "budget:dream", "dream stopped."),
        need(Kind::Janitor, "janitor:pvc", "pvc stuck."),
    ];
    let lines = needs(&rows, NOW);
    assert_eq!(lines.len(), NEEDS_SHOWN);
    assert_eq!(
        lines[4],
        "2 more on Home: run hub needs, or open the Home tab."
    );
    assert!(lines
        .iter()
        .all(|l| l.chars().count() <= Role::Next.caps().chars));
}

#[test]
fn a_source_that_could_not_be_read_says_so_and_never_reads_ok() {
    let mut i = green();
    i.runs = None;
    i.watches = None;
    i.errors.note("watches: no such dir");
    let b = build(&i);
    assert_eq!(area(&b, "Workers overnight").level, Level::Warn);
    assert_eq!(area(&b, "Infra").level, Level::Warn);
    assert_eq!(area(&b, "Nightly").level, Level::Warn);
    let md = b.agents_markdown();
    assert!(
        md.contains("Not read: 1 source, so this may be missing items"),
        "{md}"
    );
    assert!(md.contains("- watches: no such dir"), "{md}");
}

#[test]
fn spend_over_the_average_warns_then_goes_bad() {
    let mut i = green();
    i.days.last_mut().unwrap().1 = day("", 410, 1100.0).1;
    assert_eq!(area(&build(&i), "Costs").level, Level::Warn);
    i.days.last_mut().unwrap().1 = day("", 410, 1300.0).1;
    assert_eq!(area(&build(&i), "Costs").level, Level::Bad);
}

#[test]
fn a_dollar_source_near_its_cap_warns_and_a_windowed_one_is_not_listed() {
    let i = green();
    let line = area(&build(&i), "Costs").line.text().to_string();
    assert!(line.ends_with(", lazer $46.00 of $250"), "{line}");
    assert!(!line.contains("main"), "{line}");
    let mut i = green();
    i.sources.as_mut().unwrap()[1].usd_used = Some(230.0);
    assert_eq!(area(&build(&i), "Costs").level, Level::Warn);
    // negative control: an unread pool is named, not dropped
    i.sources.as_mut().unwrap()[1].usd_used = None;
    assert!(area(&build(&i), "Costs")
        .line
        .text()
        .ends_with(", lazer unknown"));
    i.sources = None;
    assert!(area(&build(&i), "Costs")
        .line
        .text()
        .ends_with("sources unknown"));
}

#[test]
fn host_issues_drop_their_runbook_hint() {
    let md = "# Health\n## Issues Detected\n- 3 zombie process(es)\n- user units failed: a, b -> do: systemctl --user --failed\n## Next\n- x\n";
    assert_eq!(
        issues(md),
        ["3 zombie process(es)", "user units failed: a, b"]
    );
    assert!(issues("# Health\n").is_empty());
}

// --- the overview ---

fn pr(title: &str, area: &str, by: Option<&str>) -> Value {
    json!({"title": title, "area": area, "by": by, "repo": "r"})
}

fn item(slug: &str, row: &str, priority: &str) -> Item {
    Item {
        slug: slug.into(),
        priority: priority.into(),
        row: Some(row.into()),
        ..Default::default()
    }
}

/// `green()` with yesterday's record carrying `merged`.
fn with_merged(merged: Vec<Value>) -> Inputs {
    let mut i = green();
    let at = i.days.len() - 1;
    i.days[at].1["merged"] = Value::Array(merged);
    i
}

#[test]
fn an_urgent_fix_outranks_a_feature_and_the_fleets_own_tooling_is_one_count_line() {
    let mut i = with_merged(vec![
        pr("feat(shapecity): a new level (sc-1)", "Shape City", None),
        pr("fix(orb): login loop (orb-9)", "orbit", None),
        pr(
            "feat(drone): drone stash (ucp-391)",
            "Games",
            Some("ucp-391"),
        ),
        pr(
            "feat(tmux): favourite a session",
            "Fleet tooling",
            Some("ar-5"),
        ),
        pr("fix(hub): a panic", "Fleet tooling", Some("ar-6")),
    ]);
    i.landed_items = Some(vec![
        item("drone-stash", "unity-core-playground:ucp-391", "urgent"),
        item("tmux-fav", "agent-runtime:ar-5", "urgent"),
    ]);
    let b = build(&i);
    // A line is a Shown, so its `type(area):` head goes as it goes from every text the hub draws.
    assert_eq!(
        b.landed,
        [
            "drone stash (Games, urgent)",
            "login loop (orbit)",
            "a new level (Shape City)",
            "Fleet tooling: 2 changes, 1 urgent (see the agents briefing).",
        ]
    );
    assert!(
        b.overview.ends_with("Yesterday 5 PRs, 2 urgent, 2 fixes."),
        "{}",
        b.overview
    );
    // the ids go last and the PR title's own id never shows
    assert!(!b.landed.iter().any(|l| l.full().contains("ucp-391")));
}

#[test]
fn landed_names_eight_then_counts_the_rest() {
    let prs = (0..11)
        .map(|k| pr(&format!("feat(x): change {k} (x-{k})"), "Games", None))
        .collect();
    let l = build(&with_merged(prs)).landed;
    assert_eq!(l.len(), LANDED_SHOWN + 1);
    assert_eq!(
        l[LANDED_SHOWN],
        "and 3 more product changes: see the shipped list."
    );
}

#[test]
fn no_record_for_yesterday_says_so_in_landed_and_money() {
    let mut i = green();
    i.days.clear();
    let b = build(&i);
    assert_eq!(b.landed, ["Not read: no day-log record for yesterday."]);
    assert!(
        b.money[0].full().starts_with("Spend not read"),
        "{:?}",
        b.money
    );
    assert!(!b.overview.contains("Yesterday"), "{}", b.overview);
    assert!(b
        .money
        .iter()
        .any(|l| l.full().starts_with("Stores: not read")));
}

#[test]
fn money_says_one_line_per_store_and_an_unread_one_is_not_zero() {
    use crate::money::{Amount, Source};
    let mut i = green();
    i.sales = Some(vec![
        Source {
            name: "App Store".into(),
            basis: "proceeds".into(),
            made: Some(vec![Amount {
                currency: "USD".into(),
                amount: 7.0,
            }]),
            sales: 2,
            titles: vec!["Shape City".into()],
            ..Default::default()
        },
        Source {
            name: "Google Play".into(),
            basis: "charged".into(),
            error: Some("no rbw entry store_sales_play".into()),
            ..Default::default()
        },
        Source {
            name: "Steam".into(),
            basis: "net".into(),
            error: Some("no rbw entry store_sales_steam".into()),
            ..Default::default()
        },
    ]);
    let m = build(&i).money;
    assert_eq!(m[1], "App Store: $7.00 proceeds from 2 sales (Shape City).");
    // negative control: the store with no credential is not read, never $0
    assert_eq!(
        m[2],
        "Google Play: not read, no rbw entry store_sales_play."
    );
    assert_eq!(m[3], "Steam: not read, no rbw entry store_sales_steam.");
    assert_eq!(m[4], "Trader: not read, its reader did not run.");
    assert_eq!(m.len(), 5, "{m:?}");
    i.trader = Some(vec![
        Source {
            name: "Alpaca (paper)".into(),
            basis: crate::money::PNL.into(),
            made: Some(vec![Amount {
                currency: "USD".into(),
                amount: 12.5,
            }]),
            ..Default::default()
        },
        Source {
            name: "Kalshi paper league".into(),
            basis: crate::money::PNL.into(),
            error: Some("no data at 2026-11-13 00:00".into()),
            ..Default::default()
        },
    ]);
    let m = build(&i).money;
    assert_eq!(m[4], "Alpaca (paper): made $12.50 yesterday.");
    assert_eq!(
        m[5],
        "Kalshi paper league: not read, no data at 2026-11-13 00:00."
    );
    assert_eq!(m.len(), 6, "{m:?}");
}

fn release(project: &str, channel: &str, last: Option<(&str, &str, i64)>) -> Release {
    let mut r = Release {
        project: project.into(),
        channel: channel.into(),
        status: "ok".into(),
        ..Default::default()
    };
    r.deploys.last = last.map(|(v, st, at)| crate::releases::Deploy {
        version: v.into(),
        state: st.into(),
        at,
        url: None,
        ..Default::default()
    });
    r
}

#[test]
fn a_new_deploy_in_the_window_shows_under_builds_and_an_old_one_does_not() {
    let mut i = green();
    i.releases = Some(vec![
        release("orbit", "prod", Some(("v1.19.0", "ok", NOW - 3600))),
        release("binks", "prod", Some(("v1.0.2", "ok", SINCE - 86_400))),
        release("shape-city", "beta", Some(("v0.5.0", "fail", NOW - 7200))),
    ]);
    let b = build(&i);
    assert_eq!(b.builds.len(), 2, "{:?}", b.builds);
    assert!(b.builds[0]
        .full()
        .starts_with("orbit prod: v1.19.0 deployed at "));
    assert!(b.builds[1]
        .full()
        .starts_with("shape-city beta: v0.5.0 failed to deploy at "));
    i.releases = Some(vec![]);
    assert!(build(&i).builds[0]
        .full()
        .starts_with("No release changes since "));
    // negative control: an unread release-state is said, never an empty all-clear
    i.releases = None;
    assert_eq!(
        build(&i).builds,
        ["Not read: release-state could not be read."]
    );
}

#[test]
fn a_red_product_nightly_is_named_and_the_fleets_repos_are_left_out() {
    let mut i = green();
    let at = i.days.len() - 1;
    i.days[at].1["ci"] = json!({"repos": {
        "Acme/unity-core-playground": {"cost": {"nightly": {"Tests": {"green": 0, "runs": 1}, "Multi": {"green": 1, "runs": 1}}}},
        "Kblack0610-lab/.dotfiles": {"cost": {"nightly": {"Tests": {"green": 0, "runs": 1}}}},
    }});
    i.releases = Some(vec![]);
    let b = build(&i);
    assert_eq!(
        b.builds,
        [
            "unity-core-playground nightly Tests is red (0 of 1 green).",
            "Nightlies green: unity-core-playground Multi.",
        ]
    );
}

fn project_pr(project: &str, repo: &str, title: &str, area: &str) -> Value {
    json!({"title": title, "area": area, "project": project, "repo": repo, "by": null})
}

#[test]
fn projects_has_one_line_per_project_red_first_with_its_drill_down_link() {
    let mut i = with_merged(vec![
        project_pr("orbit", "orbit", "feat(a): one (o-1)", "Apps"),
        project_pr(
            "unity-core-playground",
            "unity-core-playground",
            "feat(b): two (u-1)",
            "Games",
        ),
        project_pr(
            "unity-core-playground",
            "unity-core-playground",
            "fix(b): three (u-2)",
            "Games",
        ),
        project_pr(
            "dotfiles",
            ".dotfiles",
            "feat(x): fleet (ar-1)",
            "Fleet tooling",
        ),
    ]);
    let at = i.days.len() - 1;
    i.days[at].1["ci"] = json!({"repos": {
        "Acme/unity-core-playground": {"cost": {"nightly": {"Tests": {"green": 0, "runs": 1}, "Multi": {"green": 0, "runs": 1}}}},
    }});
    i.releases = Some(vec![release(
        "shape-city",
        "beta",
        Some(("v0.5.0", "ok", NOW - 3600)),
    )]);
    i.drill = [(
        "unity-core-playground",
        "[[lab/projects/current/unity-core-playground/summary]]",
    )]
    .iter()
    .map(|(k, v)| (k.to_string(), v.to_string()))
    .collect();
    let p = build(&i).by_project;
    assert_eq!(
            p,
            [
                "unity-core-playground: 2 merged (1 fix), nightly Multi, Tests red. [[lab/projects/current/unity-core-playground/summary]]",
                "orbit: 1 merged.",
                "shape-city: v0.5.0 beta deployed.",
            ],
            "{p:#?}"
        );
    // the fleet's own repo has no line, and a project with no page ends without a link
    assert!(!p.iter().any(|l| l.full().starts_with("dotfiles")), "{p:?}");
}

#[test]
fn a_red_nightly_joins_its_project_through_an_earlier_days_merge_and_a_fleet_deploy_is_left_out() {
    let mut i = with_merged(vec![]);
    // no merge yesterday, but an earlier day's merge says repo "plat" belongs to "bnb-platform"
    i.days[0].1["merged"] = json!([project_pr(
        "bnb-platform",
        "plat",
        "feat(x): y (x-1)",
        "Apps"
    )]);
    let at = i.days.len() - 1;
    i.days[at].1["ci"] = json!({"repos": {
        "Acme/plat": {"cost": {"nightly": {"Tests": {"green": 0, "runs": 1}}}},
    }});
    i.releases = Some(vec![release(
        "dotfiles",
        "prod",
        Some(("v1", "ok", NOW - 3600)),
    )]);
    i.drill.insert(
        "bnb-platform".into(),
        "[[lab/bnb/projects/current/bnb-platform/summary]]".into(),
    );
    assert_eq!(
        build(&i).by_project,
        ["bnb-platform: nightly Tests red. [[lab/bnb/projects/current/bnb-platform/summary]]"]
    );
}

#[test]
fn projects_names_eight_then_counts_the_rest() {
    let prs = (0..11)
        .map(|k| project_pr(&format!("proj-{k:02}"), "r", "feat(x): y (x-1)", "Games"))
        .collect();
    let p = build(&with_merged(prs)).by_project;
    assert_eq!(p.len(), PROJECTS_SHOWN + 1, "{p:?}");
    assert_eq!(
        p[PROJECTS_SHOWN],
        "and 3 more projects: see the shipped list."
    );
}

#[test]
fn a_project_line_is_cut_before_its_link_never_through_it() {
    let mut i = with_merged(vec![project_pr("p", "p", "feat(x): y (x-1)", "Games")]);
    let at = i.days.len() - 1;
    // three long workflow names fill the 160 cap before the link does
    let wfs: serde_json::Map<String, Value> = (0..3)
        .map(|k| {
            (
                format!("Workflow{k}{}", "x".repeat(40)),
                json!({"green": 0, "runs": 1}),
            )
        })
        .collect();
    i.days[at].1["ci"] = json!({"repos": {"Acme/p": {"cost": {"nightly": wfs}}}});
    let link = "[[lab/projects/current/p/summary]]";
    i.drill.insert("p".into(), link.into());
    let line = build(&i).by_project[0].full().to_string();
    assert!(
        line.ends_with(link) && line.chars().count() <= ITEM_MAX,
        "{line}"
    );
    assert!(line.contains("..."), "the words were cut: {line}");
}

#[test]
fn projects_say_when_nothing_moved_and_never_read_a_missing_record_as_quiet() {
    let b = build(&with_merged(vec![]));
    assert_eq!(b.by_project, ["No project merged, went red or shipped."]);
    // negative control: no day-log record is "not read", not an empty day
    let mut i = green();
    i.days.clear();
    assert_eq!(
        build(&i).by_project,
        ["Not read: no day-log record for yesterday."]
    );
}

#[test]
fn overnight_names_failed_product_work_and_a_red_product_watch() {
    let mut i = green();
    let mut bad = item("orb-fix", "orbit:orb-1", "normal");
    bad.project = "orbit".into();
    bad.title = crate::display::Shown::name("fix(orb): login (orb-1)");
    bad.status = Some("failed".into());
    let mut fleet = bad.clone();
    fleet.project = "agent-runtime".into();
    i.done = Some(vec![bad, fleet]);
    let mut r = release("orbit", "prod", None);
    r.telemetry = vec![crate::releases::Watch {
        watch: "orb-api-health".into(),
        state: "TRIP".into(),
        since: Some(NOW - 7200),
        ..Default::default()
    }];
    i.releases = Some(vec![r]);
    let o = build(&i).overnight;
    assert_eq!(o.len(), 2, "{o:?}");
    assert_eq!(o[0], "orbit: login failed.");
    assert!(
        o[1].full()
            .starts_with("orbit: watch orb-api-health is tripped for 2h"),
        "{o:?}"
    );
    // negative control: a quiet night says so
    let mut q = green();
    q.releases = Some(vec![]);
    assert_eq!(build(&q).overnight, ["Nothing broke overnight."]);
}

#[test]
fn the_overview_holds_its_sections_in_order_and_the_agents_document_keeps_the_areas() {
    let mut i = with_merged(vec![pr("feat(x): y (x-1)", "Games", None)]);
    i.releases = Some(vec![]);
    let b = build(&i);
    let md = b.markdown();
    let at = |h: &str| md.find(h).unwrap_or_else(|| panic!("{h} missing in {md}"));
    let order = [
        "As of ",
        "## Needs you",
        "## Decisions",
        "## Landed yesterday",
        "## Projects",
        "## Builds and releases",
        "## Overnight",
        "## Money",
        "## Agents",
    ];
    assert!(order.windows(2).all(|w| at(w[0]) < at(w[1])), "{md}");
    assert!(
        !md.contains("## Areas") && !md.contains("## Details"),
        "{md}"
    );
    assert!(
        md.contains("Agent systems: ") && md.contains(" Detail: [[agents]]."),
        "{md}"
    );
    let a = b.agents_markdown();
    assert!(a.contains("## Areas") && a.contains("## Details"), "{a}");
    assert!(!a.contains("## Landed yesterday"), "{a}");
    // both documents open with the sentence the Morning block reads
    assert!(md.contains(&as_of(&i, 0, 0)) && a.contains(&as_of(&i, 0, 0)));
}

#[test]
fn the_agents_line_names_the_worst_area() {
    let i = green();
    assert_eq!(
        agents_line(&build(&i).areas),
        "Agent systems: all 6 areas ok. Detail: [[agents]]."
    );
    let mut i = green();
    i.watches = Some(vec![watch("board-open", "TRIP", NOW - 3600)]);
    let line = agents_line(&build(&i).areas);
    assert!(
        line.starts_with("Agent systems: 1 of 6 areas not ok, worst "),
        "{line}"
    );
}

#[test]
fn plain_title_drops_only_an_id_shaped_suffix() {
    assert_eq!(plain_title("fix(orb): login (orb-1)"), "fix(orb): login");
    assert_eq!(plain_title("feat(x): y (#123)"), "feat(x): y");
    assert_eq!(
        plain_title("fix(orb): null (again)"),
        "fix(orb): null (again)"
    );
    assert_eq!(
        plain_title("feat(x): retries (beta)"),
        "feat(x): retries (beta)"
    );
}

#[test]
fn an_urgent_fix_still_counts_in_the_headline_fixes() {
    let mut i = with_merged(vec![pr("Orbit login loop", "Games", Some("orb-fix"))]);
    let mut it = item("orb-fix", "orbit:orb-1", "urgent");
    it.kind = Some("fix".into());
    i.landed_items = Some(vec![it]);
    let (_, summary) = landed(&i);
    assert_eq!(summary.as_deref(), Some("Yesterday 1 PR, 1 urgent, 1 fix."));
}

#[test]
fn overnight_says_who_cancelled_how_many_and_how_many_the_human_asked_for() {
    let cancelled = |slug: &str, by: Option<&str>, why: Option<&str>, from: &str| {
        let mut it = item(slug, "p:1", "normal");
        it.state = State::Done;
        it.status = Some("cancelled".into());
        it.cancelled_by = by.map(Into::into);
        it.cancel_why = why.map(Into::into);
        it.from = Some(from.into());
        it
    };
    let mut i = green();
    i.releases = Some(vec![]);
    i.done = Some(vec![
        cancelled("a", Some("9fd0d2fd"), Some("dead chain"), "human"),
        cancelled("b", Some("9fd0d2fd"), None, "board:x:1"),
        cancelled("c", Some("9fd0d2fd"), Some("later"), "human"),
        cancelled("d", None, None, "human"),
    ]);
    let o = build(&i).overnight;
    assert_eq!(
            o,
            ["4 cancelled, 3 you asked for: by 9fd0d2fd, dead chain, and 1 other canceller. See Queue, cancelled."]
        );
    // negative control: a run that ended ok is no cancel
    let mut ok = item("e", "p:2", "normal");
    ok.state = State::Done;
    ok.status = Some("ok".into());
    let mut j = green();
    j.releases = Some(vec![]);
    j.done = Some(vec![ok]);
    assert_eq!(build(&j).overnight, ["Nothing broke overnight."]);
    // an unknown canceller with no reason is said so
    let mut k = green();
    k.releases = Some(vec![]);
    k.done = Some(vec![cancelled("f", None, None, "shepherd")]);
    assert_eq!(
            build(&k).overnight,
            ["1 cancelled, 0 you asked for: by an unrecorded canceller, no reason recorded. See Queue, cancelled."]
        );
    // a reason another canceller gave is not hidden by the top canceller's silence
    let mut m = green();
    m.releases = Some(vec![]);
    m.done = Some(vec![
        cancelled("g", Some("aaaa"), None, "shepherd"),
        cancelled("h", Some("aaaa"), None, "shepherd"),
        cancelled("i", Some("bbbb"), Some("dead chain"), "shepherd"),
    ]);
    assert_eq!(
            build(&m).overnight,
            ["3 cancelled, 0 you asked for: by aaaa, dead chain, and 1 other canceller. See Queue, cancelled."]
        );
}

#[test]
fn overnight_never_calls_an_unread_source_quiet_and_skips_a_pending_watch() {
    let mut i = green();
    i.done = None;
    i.releases = None;
    let o = build(&i).overnight;
    assert!(o.iter().all(|l| l.full().starts_with("Not read:")), "{o:?}");
    assert_eq!(o.len(), 2, "{o:?}");
    // negative control: a pending or missing watch is not a tripped one
    let mut j = green();
    let mut r = release("orbit", "prod", None);
    r.telemetry = ["pending", "missing"]
        .iter()
        .map(|st| crate::releases::Watch {
            watch: "w".into(),
            state: (*st).into(),
            ..Default::default()
        })
        .collect();
    j.releases = Some(vec![r]);
    assert_eq!(build(&j).overnight, ["Nothing broke overnight."]);
}

#[test]
fn a_busy_day_of_builds_folds_inside_the_section_cap() {
    let mut i = green();
    i.releases = Some(
        (0..20)
            .map(|k| release(&format!("p{k}"), "prod", Some(("v1", "ok", NOW - 60))))
            .collect(),
    );
    let b = build(&i).builds;
    assert_eq!(b.len(), BUILDS_SHOWN + 1, "{b:?}");
    assert!(
        b[BUILDS_SHOWN]
            .full()
            .starts_with("and 8 more build changes"),
        "{b:?}"
    );
}

#[test]
fn overnight_folds_a_flood_of_one_kind_after_three() {
    let mut i = green();
    i.done = Some(
        (0..7)
            .map(|k| {
                let mut it = item(&format!("orb-{k}"), &format!("orbit:orb-{k}"), "normal");
                it.project = "orbit".into();
                it.title = crate::display::Shown::name(&format!("fix(orb): step {k} (orb-{k})"));
                it.status = Some("failed".into());
                it
            })
            .collect(),
    );
    i.releases = Some(vec![]);
    let o = build(&i).overnight;
    assert_eq!(o.len(), OVERNIGHT_EACH + 1, "{o:?}");
    assert_eq!(o[OVERNIGHT_EACH], "and 4 more failed work items.");
}

#[test]
fn the_sessions_line_splits_the_sessions_as_the_sessions_card_does() {
    let mut i = green();
    i.state = json!({
        "generated_epoch": NOW,
        "counts": {"WORKING": 2, "NEEDS": 1, "STALLED": 1},
        "sessions": [
            {"target": "hub/a:1", "session_id": "a", "bucket": "NEEDS", "reason": "waiting on a prompt or permission"},
            {"target": "hub/c:1", "session_id": "c", "bucket": "WORKING"},
            {"target": "hub/d:1", "session_id": "d", "bucket": "WORKING"},
            {"target": "hub/e:1", "session_id": "e", "bucket": "STALLED", "idle_min": 5},
        ],
        "asks": [{"id": "q1", "project": "p", "kind": "question", "question": "Which?", "claude_session": "c", "created": 1}],
    });
    i.home = crate::home::build(Some(&i.state), None, None, None, NOW);
    // The working session with an open ask is Need you, never Working too (the raw counts say 2).
    assert_eq!(sessions(&i).line, "1 working, 2 need you, 1 stalled");
}

#[test]
fn briefing_detail_facts_are_ui_notes_and_the_document_keeps_its_layout() {
    let mut i = green();
    i.host = vec!["Disk usage is high".into()];
    i.watches.as_mut().unwrap()[0].since = Some(NOW - 60);
    i.mail_stats = Some("3 messages need review".into());
    i.errors = vec![Shown::note("Could not read the calendar")];
    i.runs
        .as_mut()
        .unwrap()
        .push(run("dream", Some(true), "WORKED", NOW - 60));
    let b = build(&i);
    assert!(!b.details.is_empty());
    for d in &b.details {
        assert!(!d.text().trim().is_empty(), "empty detail note");
        assert!(!d.text().starts_with(['#', '|', '-']), "{d}");
        let findings = grader::grade(&["--channel", "ui", "--role", "note"], d.text());
        assert!(findings.is_empty(), "{d}: {findings:?}");
    }
    for fact in [
        "Disk usage is high",
        "Email: 3 messages need review.",
        "Could not read the calendar",
        "Runner dream: 2 runs, last",
        "Back to OK since",
    ] {
        assert!(
            b.details.iter().any(|d| d.full().contains(fact)),
            "missing {fact}"
        );
    }
    let md = b.agents_markdown();
    for layout in [
        "### Infra\n\n- This machine: Disk usage is high\n",
        "### Runners since ",
        "| Runner | Runs | Last | Ended | Spent |\n|---|---|---|---|---|\n",
        "| dream | 2 | ",
        "### Also\n\n- Back to OK since ",
        "### Not read\n\n- Could not read the calendar\n",
    ] {
        assert!(md.contains(layout), "missing {layout:?}\n{md}");
    }
    let json = serde_json::to_value(&b).unwrap();
    assert!(json.get("details_markdown").is_none());
    assert_eq!(json["details"].as_array().unwrap().len(), b.details.len());
}
