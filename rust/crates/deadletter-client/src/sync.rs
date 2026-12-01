//! Incremental live updates for one mailbox query.
//!
//! The Day app keeps a `MailboxSync` per mailbox list it shows. It starts
//! with a full `Email/query` (which returns the `queryState`), then polls
//! `Email/queryChanges` on an interval and splices the changes into its
//! cached id list instead of reloading — the same idea as the Swift app's
//! missing live updates, built in from the start. Polling sidesteps the
//! still-open `/jmap/eventsource` server decision: the app does not block
//! on SSE.
//!
//! The splice rules follow RFC 8620 §5.6: remove every id in `removed`
//! from the cached list, then insert every id in `added` at its reported
//! index (lowest index first), truncating or extending the list to the new
//! total when the server reports one.

use crate::models::{AddedItem, QueryChanges};

/// The client-side state of one mailbox query: its last known query state
/// plus the cached result ids in order.
#[derive(Debug, Clone, Default)]
pub struct MailboxSync {
    /// The `queryState` from the last full query or poll. `None` until the
    /// first full query has run.
    pub query_state: Option<String>,
    /// Cached result ids, newest first, in the query's sort order.
    pub ids: Vec<String>,
}

impl MailboxSync {
    pub fn new() -> Self {
        Self::default()
    }

    /// Seed the cache after a full `Email/query`.
    pub fn reset(&mut self, query_state: impl Into<String>, ids: Vec<String>) {
        self.query_state = Some(query_state.into());
        self.ids = ids;
    }

    /// Apply one `Email/queryChanges` response to the cached list.
    /// Returns the ids that were added, in the order they appear in the
    /// response, so the caller can fetch their summaries.
    pub fn apply(&mut self, changes: &QueryChanges) -> Vec<String> {
        for removed in &changes.removed {
            self.ids.retain(|id| id != removed);
        }
        let mut added_ids = Vec::with_capacity(changes.added.len());
        // The RFC requires `added` sorted by index, lowest first; sort
        // defensively so an out-of-order server cannot corrupt the list.
        // Items without an index (our server's plain-id shape) go last,
        // appended in response order.
        let mut indexed: Vec<&AddedItem> = changes
            .added
            .iter()
            .filter(|item| item.index.is_some())
            .collect();
        indexed.sort_by_key(|item| item.index.unwrap_or(usize::MAX));
        for item in indexed {
            let index = item.index.unwrap_or(self.ids.len()).min(self.ids.len());
            self.ids.insert(index, item.id.clone());
            added_ids.push(item.id.clone());
        }
        for item in changes.added.iter().filter(|item| item.index.is_none()) {
            self.ids.push(item.id.clone());
            added_ids.push(item.id.clone());
        }
        if let Some(total) = changes.total {
            self.ids.truncate(total);
        }
        self.query_state = Some(changes.new_query_state.clone());
        added_ids
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::QueryChanges;

    fn changes(added: Vec<AddedItem>, removed: Vec<&str>, new_state: &str) -> QueryChanges {
        QueryChanges {
            old_query_state: "old".to_string(),
            new_query_state: new_state.to_string(),
            added,
            removed: removed.into_iter().map(str::to_string).collect(),
            total: None,
            has_more_changes: false,
        }
    }

    #[test]
    fn splice_follows_the_rfc_example() {
        // RFC 8620 §5.6's worked example, simplified: cached
        // ["id1", "id2", "id3"], removed ["id2"], added [{id5, 0}].
        let mut sync = MailboxSync::new();
        sync.reset(
            "y13213",
            ["id1", "id2", "id3"]
                .iter()
                .map(|s| s.to_string())
                .collect(),
        );
        let added = sync.apply(&changes(
            vec![AddedItem {
                id: "id5".to_string(),
                index: Some(0),
            }],
            vec!["id2"],
            "y13218",
        ));
        assert_eq!(sync.ids, ["id5", "id1", "id3"]);
        assert_eq!(added, ["id5"]);
        assert_eq!(sync.query_state.as_deref(), Some("y13218"));
    }

    #[test]
    fn plain_id_adds_append_in_order() {
        // Our server's shape: added ids carry no index, so they append.
        let mut sync = MailboxSync::new();
        sync.reset("1", ["a", "b"].iter().map(|s| s.to_string()).collect());
        sync.apply(&changes(
            vec![
                AddedItem {
                    id: "c".to_string(),
                    index: None,
                },
                AddedItem {
                    id: "d".to_string(),
                    index: None,
                },
            ],
            vec![],
            "2",
        ));
        assert_eq!(sync.ids, ["a", "b", "c", "d"]);
    }

    #[test]
    fn total_truncates_the_cache() {
        let mut sync = MailboxSync::new();
        sync.reset("1", ["a", "b", "c"].iter().map(|s| s.to_string()).collect());
        let mut ch = changes(vec![], vec!["b"], "2");
        ch.total = Some(1);
        sync.apply(&ch);
        assert_eq!(sync.ids, ["a"]);
    }

    #[test]
    fn out_of_order_adds_are_sorted_by_index() {
        let mut sync = MailboxSync::new();
        sync.reset("1", ["a", "b", "c"].iter().map(|s| s.to_string()).collect());
        sync.apply(&changes(
            vec![
                AddedItem {
                    id: "z".to_string(),
                    index: Some(2),
                },
                AddedItem {
                    id: "y".to_string(),
                    index: Some(0),
                },
            ],
            vec![],
            "2",
        ));
        // Inserted lowest index first: y at 0, then z at 2 in the shifted list.
        assert_eq!(sync.ids, ["y", "a", "z", "b", "c"]);
    }
}
