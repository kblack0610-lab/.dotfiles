//! Detail facts rendered as UI notes and as the agent document's sections and runner table.

use super::*;

#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct Document(String);

impl Document {
    pub(super) fn text(&self) -> &str {
        &self.0
    }
}

#[derive(Default)]
struct Details {
    notes: Vec<Shown>,
    markdown: String,
}

impl Details {
    fn section(&mut self, name: &str) {
        if !self.markdown.is_empty() {
            self.markdown.push('\n');
        }
        self.markdown += &format!("### {name}\n\n");
    }

    fn note(&mut self, raw: &str) {
        self.markdown += &format!("- {}\n", cap(raw, AREA_MAX - 2));
        self.notes.extend(notes([raw.to_string()]));
    }

    fn runners(&mut self, i: &Inputs, runs: &[Job]) {
        let last = newest(runs);
        if last.is_empty() {
            return;
        }
        let mut count: BTreeMap<&str, usize> = BTreeMap::new();
        for j in runs.iter().filter(|j| j.name != SELF) {
            *count.entry(j.name.as_str()).or_default() += 1;
        }
        let mut cost: BTreeMap<&str, f64> = BTreeMap::new();
        for c in i.calls.iter().flatten() {
            *cost.entry(c.runner.as_str()).or_default() += c.cost.unwrap_or(0.0);
        }
        self.section(&format!("Runners since {}", clock(i.since)));
        self.markdown += "| Runner | Runs | Last | Ended | Spent |\n|---|---|---|---|---|\n";
        for (name, j) in &last {
            let n = count[name];
            let finished = j.finished.map(clock).unwrap_or_default();
            let spent = cost.get(name).map_or_else(|| "-".into(), |c| usd(*c));
            self.markdown += &format!("| {name} | {n} | {finished} | {} | {spent} |\n", j.result);
            self.notes.push(Shown::note(&format!(
                "Runner {name}: {n} runs, last {finished}, ended {}, spent {spent}.",
                j.result
            )));
        }
    }
}

pub(super) fn build(i: &Inputs, areas: &[Area]) -> (Vec<Shown>, Document) {
    let mut out = Details::default();
    for a in areas.iter().filter(|a| !a.details.is_empty()) {
        out.section(a.name);
        for d in a.details.iter().take(DETAILS_MAX) {
            out.note(d.full());
        }
        if a.details.len() > DETAILS_MAX {
            out.note(&format!("and {} more", a.details.len() - DETAILS_MAX));
        }
    }
    if let Some(runs) = &i.runs {
        out.runners(i, runs);
    }
    let mut also = vec![];
    if let Some(ws) = &i.watches {
        let back: Vec<String> = ws
            .iter()
            .filter(|w| w.state == "OK" && w.since.is_some_and(|s| s >= i.since))
            .map(|w| w.name.clone())
            .collect();
        if !back.is_empty() {
            also.push(format!(
                "Back to OK since {}: {}.",
                clock(i.since),
                names(&back, 6)
            ));
        }
    }
    if let Some(m) = &i.mail_stats {
        also.push(format!("Email: {}.", m.trim().trim_end_matches('.')));
    }
    if !also.is_empty() {
        out.section("Also");
        for l in also {
            out.note(&l);
        }
    }
    if !i.errors.is_empty() || !i.home.errors.is_empty() {
        out.section(&crate::reading::upper_first(crate::reading::NOT_READ));
        for e in i.home.errors.iter().chain(&i.errors) {
            out.note(e.full());
        }
    }
    (out.notes, Document(out.markdown.trim_end().to_string()))
}
