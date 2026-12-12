//! The Flow card.

use super::*;

/// Flow: the agent work chain on one card, the phone's Flow widget. The big number is Home's
/// Needs you count (the Needs you card's, which keeps the list), the parts are the Flow rail's main
/// states in flow order with the counts the Flow tab draws (`flow::Rail`), and the one row is the
/// rail's head, its worst thing, else Flowing. `needs` None is a Home not read yet: the Needs you
/// card says why, so this one shows a dash, no data, and keeps the rail's parts and figures.
pub fn flow(rail: &crate::flow::Rail, needs: Option<usize>) -> Card {
    let mut c = Card::new(
        "flow",
        "Flow",
        "Home's Needs you, then each main state of the Flow rail with its count",
    );
    c.unit = "need you".into();
    let mut levels = vec![];
    match needs {
        Some(n) => {
            c.big = n.to_string();
            levels.push(lvl(n, Level::Warn));
        }
        // Unknown, never a 0 (rule 6), and never green.
        None => {
            c.big = "-".into();
            levels.push(Level::Nodata);
        }
    }
    for n in &rail.nodes {
        let level = match &n.count {
            None => Level::Nodata,
            Some(_) if n.stopped => Level::Red,
            Some(_) if n.hot => Level::Warn,
            Some(_) => Level::Ok,
        };
        let value = n.count.clone().unwrap_or_else(|| NO_DATA.into());
        levels.push(level);
        c = c.part(&crate::reading::upper_first(&n.label), value, level);
    }
    // The stage registry or the snapshot unread is said, never Flowing.
    let unread = rail.error.as_ref().or(rail.stages_error.as_ref());
    let head = match (&rail.head, unread) {
        (Some(h), _) => Some(row(&h.text, "", h.tone.into(), None)),
        (None, Some(e)) => Some(row(format!("Flow not read: {e}"), "", Level::Warn, None)),
        (None, None) if rail.reading => None,
        (None, None) => Some(row("Flowing", "", Level::Ok, None)),
    };
    levels.extend(head.iter().map(|h| h.level));
    c.level = worst_of(&levels);
    c.rows("Flow", head.into_iter().collect())
}

/// The worst of `levels`: red, then amber, then no data, then green; no data when there are none.
fn worst_of(levels: &[Level]) -> Level {
    let rank = |l: &Level| match l {
        Level::Red => 0,
        Level::Warn => 1,
        Level::Nodata => 2,
        Level::Ok => 3,
    };
    levels
        .iter()
        .copied()
        .min_by_key(rank)
        .unwrap_or(Level::Nodata)
}
