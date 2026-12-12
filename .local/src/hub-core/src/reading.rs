//! One reading state for every source, card and cell a dashboard shows (dashboards.md rule 6:
//! absence is never a verdict). A source that is off, has never reported, could not be read or
//! stopped reporting says which in these words; only `Live` may show its value as a verdict, so an
//! empty list, a blank cell or a zero never stands in for "we do not know". A read that failed
//! says why in a person's words (`failure`): no local path, remote URL or secret's name.

use std::sync::LazyLock;

use chrono::{Local, TimeZone};
use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::vocab::Level;

/// The cell word for a read that failed; the long form adds the reason.
pub const NOT_READ: &str = "not read";
/// The cell word for a source that has reported nothing yet: unknown, never up and never zero.
pub const NO_DATA: &str = "no data";

/// The word for a list with nothing in it, where the cell would otherwise be blank.
pub const NONE: &str = "none";

/// `no data from <source>`: a source that reported nothing, worded once for both surfaces.
pub fn no_data_from(source: &str) -> String {
    format!("{NO_DATA} from {source}")
}

/// `s` with its first letter capitalised: `not read` as a heading, `Not read`.
pub fn upper_first(s: &str) -> String {
    let mut c = s.chars();
    c.next()
        .map_or_else(String::new, |f| f.to_uppercase().chain(c).collect())
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "state", content = "detail", rename_all = "snake_case")]
pub enum State {
    /// Turned off on purpose, so nothing is expected and nothing is wrong.
    Off,
    /// Nothing has reported yet.
    Never,
    /// The read failed; the reason names the source and why.
    NotRead(String),
    /// The newest reading is older than the source's cadence allows; the epoch it was taken at.
    Stale(i64),
    /// Read and fresh.
    Live,
}

impl State {
    /// `Live` when `newest` is at most `max_age` seconds before `now`, `Stale` past it, `Never`
    /// with no reading at all.
    pub fn of_age(newest: Option<i64>, now: i64, max_age: i64) -> State {
        match newest {
            None => State::Never,
            Some(t) if now - t > max_age => State::Stale(t),
            Some(_) => State::Live,
        }
    }

    /// The sentence a surface shows for the source `what` (`fleet state`, `Monitor`); empty for
    /// `Live`, whose value speaks for itself.
    pub fn words(&self, what: &str) -> String {
        match self {
            State::Off => format!("{what} is off"),
            State::Never => format!("no {what} yet"),
            State::NotRead(why) => format!("{NOT_READ}: {why}"),
            State::Stale(at) => format!("{what} stopped reporting at {}", hm(*at)),
            State::Live => String::new(),
        }
    }

    /// `words` as a sentence of its own, capitalised: `Not read: release-state could not be read.`
    pub fn sentence(&self, what: &str) -> String {
        upper_first(&self.words(what))
    }

    /// The short word for a table cell.
    pub fn cell(&self) -> &'static str {
        match self {
            State::Off => "off",
            State::Never => NO_DATA,
            State::NotRead(_) => NOT_READ,
            State::Stale(_) => "stale",
            State::Live => "",
        }
    }

    /// Off and Live need nothing; every other state needs a look, and none is ever green.
    pub fn level(&self) -> Level {
        match self {
            State::Off | State::Live => Level::Ok,
            _ => Level::Warn,
        }
    }
}

/// A scheduled job's state, most urgent first (the Schedules tab). The precedence is off, then
/// never, then failing, then stale, then ok: a job turned off says so whatever its last run did,
/// and one that has never run cannot have failed or gone quiet.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JobState {
    /// Its last finished run failed.
    Failing,
    /// No run finished in two of its intervals.
    Stale,
    /// It has not run yet.
    #[default]
    Never,
    /// Its last run passed, on time.
    Ok,
    /// Turned off on purpose: nothing is expected.
    Off,
}

impl JobState {
    pub const ALL: [JobState; 5] = [
        JobState::Failing,
        JobState::Stale,
        JobState::Never,
        JobState::Ok,
        JobState::Off,
    ];

    /// `off` turned off, `last` its newest finished run, `failed` whether that run failed,
    /// `overdue` whether no run finished in two intervals.
    pub fn of(off: bool, last: Option<i64>, failed: bool, overdue: bool) -> JobState {
        match () {
            _ if off => JobState::Off,
            _ if last.is_none() => JobState::Never,
            _ if failed => JobState::Failing,
            _ if overdue => JobState::Stale,
            _ => JobState::Ok,
        }
    }

    pub const fn word(self) -> &'static str {
        match self {
            JobState::Failing => "failing",
            JobState::Stale => "stale",
            JobState::Never => "never",
            JobState::Ok => "ok",
            JobState::Off => "off",
        }
    }

    /// What the state means, for a legend.
    pub const fn means(self) -> &'static str {
        match self {
            JobState::Failing => "its last run failed",
            JobState::Stale => "no run finished in two of its intervals",
            JobState::Never => "it has not run yet",
            JobState::Ok => "its last run passed, on time",
            JobState::Off => "turned off on purpose, so nothing is expected",
        }
    }

    /// Failing is red; stale and never need a look; ok needs nothing; off, on purpose, is grey.
    pub const fn level(self) -> Level {
        match self {
            JobState::Failing => Level::Bad,
            JobState::Stale | JobState::Never => Level::Warn,
            JobState::Ok => Level::Ok,
            JobState::Off => Level::Neutral,
        }
    }
}

/// What a line about a missing credential says instead: what is wrong and where, never the
/// secret's name or the places that were tried.
pub const NO_CREDENTIAL: &str =
    "no credential on this machine (its vault is locked, or the key is not set up here)";

/// A credential cue, in the words the tools fail with: `no token`, `no key`, an rbw failure, a
/// locked vault, or a secret's environment name said to be unset (`FORGEJO_TOKEN unset`). A
/// line that only mentions a key (`duplicate PRIMARY_KEY`, `rbw_helper.py`) is not one.
static CREDENTIAL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i:\bno (?:token|key)\b|\brbw\b|vault is locked)|\b[A-Z0-9]+_(?:TOKEN|KEY|SECRET|PASSWORD) (?:unset|not set|is empty|missing)\b",
    )
    .expect("credential cue")
});
/// A CI job's workspace, `/__w/<repo>/<repo>/` in a container job, `/home/runner/work/...` on a
/// hosted runner: what follows it is the path inside the repo.
static WORKSPACE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?:/__w|/home/runner/work)/[^/\s]+/[^/\s]+/").expect("workspace")
});
/// The `user:token@` part of a web address, which may carry a secret.
static USERINFO: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(https?://)[^\s/@]+@").expect("userinfo"));
/// A git remote: `git@host:owner/repo` (or `:/srv/git/repo`), `ssh://host/owner/repo`, or an
/// http one ending in `.git` (a web link to a page is not a remote, and stays).
static REMOTE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?:git@[\w.-]+:|ssh://[^\s/]+/)/?([\w./-]+)|https?://[^\s/]+/([\w./-]+?\.git)\b")
        .expect("remote")
});
/// A local path: `~/...`, or one under a root a machine's files live in (`/home`, `/tmp`, ...),
/// after a start, a space, a quote, a bracket, `=` or `,`. An API route (`/api/v1/runs`) is not
/// one.
static LOCAL_PATH: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(^|[\s'"`(\[=,])((?:~|/(?:home|Users|root|tmp|var|run|etc|opt|srv|mnt|media|usr|nix|private))/[^\s'"`()\[\],;]+)"#)
        .expect("local path")
});

/// A tool's failure as a surface shows it (its stderr, or an error line a snapshot kept): no
/// local path, remote URL or secret's name reaches a page, and what went wrong still does. Line
/// by line: a line with a credential cue becomes `NO_CREDENTIAL`, after the tool's `name:`
/// prefix when it has one; a CI workspace path is the path inside its repo; a web address loses
/// its `user:token@`; a git remote is its `owner/repo`; any other local path is its file name.
/// The hub TUI shows the same words (dashboards.md rule 8); the full line is the tool's own,
/// for whoever runs it at a shell.
pub fn failure(raw: &str) -> String {
    raw.lines().map(failure_line).collect::<Vec<_>>().join("\n")
}

fn failure_line(line: &str) -> String {
    if CREDENTIAL.is_match(line) {
        let tool = line.split_once(": ").map(|(t, _)| t).filter(|t| {
            !t.is_empty() && !t.contains(char::is_whitespace) && !CREDENTIAL.is_match(t)
        });
        return tool.map_or_else(
            || NO_CREDENTIAL.to_string(),
            |t| format!("{t}: {NO_CREDENTIAL}"),
        );
    }
    let line = in_repo(line);
    let line = USERINFO.replace_all(&line, "$1");
    let line = REMOTE.replace_all(&line, |c: &regex::Captures| {
        let r = c.get(1).or_else(|| c.get(2)).map_or("", |m| m.as_str());
        let body = r.trim_end_matches(['.', '/']);
        let repo = body.strip_suffix(".git").unwrap_or(body);
        let owner_repo = repo.rsplitn(3, '/').take(2).collect::<Vec<_>>();
        let tail = &r[body.len()..];
        format!(
            "{}{tail}",
            owner_repo.into_iter().rev().collect::<Vec<_>>().join("/")
        )
    });
    LOCAL_PATH
        .replace_all(&line, |c: &regex::Captures| {
            let path = &c[2];
            let body = path.trim_end_matches([':', '.']);
            let name = body.rsplit('/').find(|s| !s.is_empty()).unwrap_or(body);
            format!("{}{name}{}", &c[1], &path[body.len()..])
        })
        .into_owned()
}

/// `s` with each CI workspace prefix dropped, so a test file reads as its path inside the repo
/// (`/__w/.dotfiles/.dotfiles/tests/unit/x.bats` is `tests/unit/x.bats`). bats names a suite by
/// the path it was given, so inside a CI container a suite's name carries that prefix.
pub fn in_repo(s: &str) -> String {
    WORKSPACE.replace_all(s, "").into_owned()
}

/// A reading's time as the dashboards print one: `11-12 13:05`, local.
pub fn hm(t: i64) -> String {
    Local
        .timestamp_opt(t, 0)
        .single()
        .map_or_else(|| t.to_string(), |d| d.format("%m-%d %H:%M").to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absence_is_never_a_verdict() {
        // no reading is Never, an old one Stale, and neither is green nor empty words
        for s in [
            State::of_age(None, 1000, 60),
            State::of_age(Some(900), 1000, 60),
            State::NotRead("ssh: no route".into()),
        ] {
            assert_eq!(s.level(), Level::Warn, "{s:?}");
            assert!(!s.words("fleet state").is_empty(), "{s:?}");
            assert!(!s.cell().is_empty(), "{s:?}");
        }
        assert_eq!(State::of_age(Some(950), 1000, 60), State::Live);
        assert_eq!(State::of_age(Some(900), 1000, 60), State::Stale(900));
        assert_eq!(State::Never.words("fleet state"), "no fleet state yet");
        assert_eq!(State::NotRead("x: y".into()).words("any"), "not read: x: y");
        assert!(State::Stale(900)
            .words("Monitor")
            .starts_with("Monitor stopped reporting at "));
        assert_eq!(State::Off.level(), Level::Ok);
        assert_eq!(State::NotRead("x.".into()).sentence("any"), "Not read: x.");
    }

    #[test]
    fn a_failure_reads_without_paths_remotes_or_secret_names() {
        // the P1 shots' words, each as the tool printed it
        let flags = "app-flags: no token: FORGEJO_TOKEN unset, /home/u/.config/forgejo/token missing or empty, rbw forgejo_repo_admin unread";
        assert_eq!(failure(flags), format!("app-flags: {NO_CREDENTIAL}"));
        assert_eq!(
            failure("agent-usage langfuse --since: exit 1, langfuse: rbw: FileNotFoundError"),
            NO_CREDENTIAL
        );
        assert_eq!(failure("rbw: vault is locked"), NO_CREDENTIAL);
        assert_eq!(
            failure("fatal: could not read from git@github.com:Org/yard.git and ssh://git@forge.lan/Org/home.git"),
            "fatal: could not read from Org/yard and Org/home"
        );
        assert_eq!(
            failure("clone https://forge.lan/Org/yard.git failed"),
            "clone Org/yard failed"
        );
        assert_eq!(
            failure("clone https://deploy:t0k@forge.lan/Org/yard failed, git@forge.lan:/srv/git/home.git."),
            "clone https://forge.lan/Org/yard failed, git/home."
        );
        assert_eq!(
            failure("jq: error: /tmp/x/state.json: no such file\nread ~/.agent/anchors/orbit.md: gone (exit 2)"),
            "jq: error: state.json: no such file\nread orbit.md: gone (exit 2)"
        );
        assert_eq!(
            failure("/__w/.dotfiles/.dotfiles/tests/unit/x.bats failed"),
            "tests/unit/x.bats failed"
        );
        // a web link, a repo name, a key that is no secret and a plain exit are left as they are
        for kept in [
            "failing run https://github.com/Org/yard/actions/runs/12",
            "Org/yard: exit 1",
            "sort_key is not a column",
            "release-state show: exit 2",
            "error: duplicate PRIMARY_KEY in table x",
            "  File \"rbw_helper.py\", line 3",
            "request failed for /api/v1/runs/12: 404",
        ] {
            assert_eq!(failure(kept), kept);
        }
        assert_eq!(
            in_repo("/home/runner/work/yard/yard/Assets/T.cs"),
            "Assets/T.cs"
        );
    }

    #[test]
    fn a_job_state_follows_the_precedence() {
        use JobState::*;
        assert_eq!(JobState::of(true, Some(1), true, true), Off);
        assert_eq!(JobState::of(false, None, true, true), Never);
        assert_eq!(JobState::of(false, Some(1), true, true), Failing);
        assert_eq!(JobState::of(false, Some(1), false, true), Stale);
        assert_eq!(JobState::of(false, Some(1), false, false), Ok);
        assert_eq!(serde_json::to_string(&Stale).unwrap(), "\"stale\"");
        for s in JobState::ALL {
            assert_eq!(serde_json::to_value(s).unwrap(), s.word());
        }
        assert!(
            JobState::ALL.windows(2).all(|w| w[0] < w[1]),
            "ALL is most urgent first"
        );
    }

    /// The files allowed to spell an empty-state word, per file, outside tests and comments:
    /// agent-web's mirror of `NOT_READ` and `NO_DATA`, which the browser cannot import, and
    /// `releases::UNREAD`, release-state's wire word for a channel it could not read, and the
    /// host-downtime records' cause `unknown`, the janitor's wire word for a downtime it found no
    /// cause for (`host_history`, infra.js), and the exporter's host `unknown` for an ARC runner
    /// pod it could not place (`infra::ephemeral_host`); neither is an empty state. Any other
    /// file writing one by hand fails this test (dashboards.md rule 6).
    const HAND_WRITTEN: &[(&str, usize)] = &[
        ("agent-web/static/infra.js", 1),
        ("agent-web/static/ui.js", 2),
        ("hub-core/src/host_history.rs", 1),
        ("hub-core/src/infra.rs", 1),
        ("hub-core/src/releases.rs", 1),
    ];

    /// A string, template or HTML text that is or starts with an empty-state word or one of its
    /// old hand-spelled forms, in any case (`"Not read: x"`, `'NO DATA'`, `>no reading from x<`,
    /// `"Could not read {}"`); the words inside a longer sentence (`2 channels not read`) are that
    /// sentence's own.
    const OPENS: &[&str] = &[
        "not read",
        "no data",
        "no reading",
        "could not read",
        "cannot read",
        "not reported",
    ];
    /// A whole cell that is only this word: `"never"`, `'unknown'`.
    const CELLS: &[&str] = &["never", "unknown"];

    fn needles() -> Vec<String> {
        let opens = OPENS
            .iter()
            .flat_map(|w| ["\"", "'", "`", ">"].map(|q| format!("{q}{w}")));
        let cells = CELLS
            .iter()
            .flat_map(|w| [format!("\"{w}\""), format!("'{w}'")]);
        opens.chain(cells).collect()
    }

    /// The line with the spaces after each opening quote or `>` dropped, so `"  no data in x"`
    /// opens with its word as `"no data in x"` does.
    fn squeezed(l: &str) -> String {
        let mut out = String::with_capacity(l.len());
        for c in l.chars() {
            if c == ' ' && out.ends_with(['"', '\'', '`', '>']) {
                continue;
            }
            out.push(c);
        }
        out
    }

    fn count(path: &std::path::Path, needles: &[String]) -> usize {
        let text = std::fs::read_to_string(path).unwrap_or_default();
        let body = text.split("#[cfg(test)]").next().unwrap_or("");
        body.lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .map(|l| {
                let l = squeezed(&l.to_lowercase());
                needles
                    .iter()
                    .map(|n| l.matches(n.as_str()).count())
                    .sum::<usize>()
            })
            .sum()
    }

    /// A Rust test module split out of its file (`tests.rs`, `inbox_tests.rs`, `tests/x.rs`): the
    /// text `count` cuts off at `#[cfg(test)]` inside a file.
    fn is_split_tests(p: &std::path::Path) -> bool {
        p.extension().is_some_and(|x| x == "rs")
            && p.components()
                .rev()
                .take_while(|c| c.as_os_str() != "src")
                .any(|c| {
                    let c = c.as_os_str().to_string_lossy();
                    let c = c.strip_suffix(".rs").unwrap_or(&c);
                    c.starts_with("tests") || c.ends_with("_tests")
                })
    }

    fn files(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
        for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let p = e.path();
            if p.is_dir() {
                files(&p, out);
            } else if p.extension().is_some_and(|x| x == "rs" || x == "js") && !is_split_tests(&p) {
                out.push(p);
            }
        }
    }

    #[test]
    fn empty_state_words_come_from_one_place() {
        let src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
        let mut all = vec![];
        for d in [
            "hub-core/src",
            "hub-tui/src",
            "agent-web/src",
            "agent-web/static",
        ] {
            files(&src.join(d), &mut all);
        }
        assert!(all.len() > 50, "the scan found only {} files", all.len());
        let needles = needles();
        let mut found: Vec<(String, usize)> = all
            .iter()
            .filter(|p| !p.ends_with("hub-core/src/reading.rs"))
            .map(|p| {
                let rel = p.strip_prefix(&src).unwrap().to_string_lossy().into_owned();
                (rel, count(p, &needles))
            })
            .filter(|(_, n)| *n > 0)
            .collect();
        found.sort();
        let ui = std::fs::read_to_string(src.join("agent-web/static/ui.js")).unwrap();
        assert!(
            ui.contains(&format!(
                "const NOT_READ = \"{NOT_READ}\", NO_DATA = \"{NO_DATA}\";"
            )),
            "agent-web/static/ui.js no longer mirrors NOT_READ and NO_DATA"
        );
        let want: Vec<(String, usize)> = HAND_WRITTEN
            .iter()
            .map(|(f, n)| (f.to_string(), *n))
            .collect();
        assert_eq!(
            found, want,
            "hand-written empty-state words changed: use hub_core::reading (State, NOT_READ, \
             NO_DATA), or lower HAND_WRITTEN when a file adopts it"
        );
    }
}
