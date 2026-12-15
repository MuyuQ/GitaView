//! 共享视图查询（N08）：组计数、状态计数、筛选、搜索与排序的唯一实现，
//! 两个原生 UI 只消费结果，不各自维护关系计数和动作规则。
//!
//! 规则（实施说明 §8.2）：
//! - 组计数基于全部仓库；状态计数只基于所选组，不随状态筛选或搜索缩小。
//! - 行列表依次应用：分组 → 状态 / 读取失败筛选 → 搜索。
//! - 搜索 name / alias / path / branch / group name，按 Unicode lowercase 后包含匹配
//!   （不承诺拼音检索）。
//! - 排序：读取失败、pending、diverged、remote_ahead、local_ahead、synced、
//!   no_remote；同档名称 lowercase 字典序，再按 ID 打破并列。
//! - 协调：所选组消失 → 切回全部；所选状态在所选组不存在 → 切回全部状态；
//!   搜索零结果不清空搜索。
//! - 摘要始终覆盖全部仓库，不受筛选影响；pending 仅出现在"全部状态"。

use crate::model::{AppSnapshot, CompactCounts, ReadState, Relation, RepoStatus, SummaryCounts};
use crate::settings::GroupSettings;
use crate::summary::{summarize, summarize_rows, view_sort_rank};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// 状态筛选。pending 不是关系：仅 `All` 包含 pending 行（不新增关系筛选项）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum RelationFilter {
    #[default]
    All,
    Error,
    Synced,
    LocalAhead,
    RemoteAhead,
    Diverged,
    NoRemote,
}

impl RelationFilter {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Error => "error",
            Self::Synced => "synced",
            Self::LocalAhead => "local_ahead",
            Self::RemoteAhead => "remote_ahead",
            Self::Diverged => "diverged",
            Self::NoRemote => "no_remote",
        }
    }

    fn matches(self, repo: &RepoStatus) -> bool {
        match self {
            Self::All => true,
            Self::Error => repo.read_state == ReadState::Error,
            Self::Synced => {
                repo.read_state == ReadState::Ok && repo.relation == Some(Relation::Synced)
            }
            Self::LocalAhead => {
                repo.read_state == ReadState::Ok && repo.relation == Some(Relation::LocalAhead)
            }
            Self::RemoteAhead => {
                repo.read_state == ReadState::Ok && repo.relation == Some(Relation::RemoteAhead)
            }
            Self::Diverged => {
                repo.read_state == ReadState::Ok && repo.relation == Some(Relation::Diverged)
            }
            Self::NoRemote => {
                repo.read_state == ReadState::Ok && repo.relation == Some(Relation::NoRemote)
            }
        }
    }
}

/// 视图查询输入：groupId=null 表示全部仓库。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ViewQuery {
    #[serde(default)]
    pub group_id: Option<String>,
    #[serde(default)]
    pub relation_filter: RelationFilter,
    #[serde(default)]
    pub query: String,
}

impl Default for ViewQuery {
    fn default() -> Self {
        Self {
            group_id: None,
            relation_filter: RelationFilter::All,
            query: String::new(),
        }
    }
}

/// 组计数（基于全部仓库）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct GroupCount {
    pub id: String,
    pub name: String,
    pub count: u32,
}

/// 视图查询结果。同一 stateRevision 的两次查询可以有不同筛选（有效筛选随输入协调）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ViewResult {
    pub session_id: String,
    pub state_revision: u64,
    pub generation: u64,
    pub settings_revision: u64,
    /// 协调后的有效筛选。
    pub effective: ViewQuery,
    /// 全部仓库摘要计数（不受筛选影响）。
    pub summary_counts: SummaryCounts,
    pub summary_compact: CompactCounts,
    /// 各分组计数（基于全部仓库）。
    pub groups: Vec<GroupCount>,
    /// 所选组内的状态计数（不随状态筛选或搜索缩小）。
    pub status_counts: SummaryCounts,
    /// 排序后的行（依次应用分组、状态筛选、搜索）。
    pub rows: Vec<RepoStatus>,
}

/// 执行视图查询。`groups` 来自当前设置（搜索 group name 与组存在性判断需要）。
pub fn query_view(
    snapshot: &AppSnapshot,
    groups: &[GroupSettings],
    query: ViewQuery,
) -> ViewResult {
    let (summary_counts, summary_compact) = summarize(&snapshot.repos);

    // 一次索引，保持设置中的分组顺序；计数不再为每个分组遍历全部仓库。
    let group_index: HashMap<&str, usize> = groups
        .iter()
        .enumerate()
        .map(|(index, group)| (group.id.as_str(), index))
        .collect();
    let mut group_counts = groups
        .iter()
        .map(|group| GroupCount {
            id: group.id.clone(),
            name: group.name.clone(),
            count: 0,
        })
        .collect::<Vec<_>>();
    let group_of = |repo: &RepoStatus| {
        repo.group_id
            .as_deref()
            .and_then(|id| group_index.get(id))
            .copied()
    };
    for repo in &snapshot.repos {
        if let Some(index) = group_of(repo) {
            group_counts[index].count += 1;
        }
    }

    // 协调 1：所选组不存在（被删除）→ 切回全部。
    let effective_group = query
        .group_id
        .filter(|id| group_index.contains_key(id.as_str()));

    // 分组后的行（状态计数与行筛选的共同基础）。
    let grouped: Vec<&RepoStatus> = snapshot
        .repos
        .iter()
        .filter(|repo| match &effective_group {
            Some(group_id) => repo.group_id.as_deref() == Some(group_id.as_str()),
            None => true,
        })
        .collect();

    // 状态计数：只基于所选组，不随状态筛选或搜索缩小。
    let status_counts = if effective_group.is_some() {
        summarize_rows(grouped.iter().copied()).0
    } else {
        summary_counts
    };

    // 协调 2：所选状态在所选组中不存在 → 切回全部状态。
    let effective_filter = if query.relation_filter != RelationFilter::All
        && !grouped
            .iter()
            .any(|repo| query.relation_filter.matches(repo))
    {
        RelationFilter::All
    } else {
        query.relation_filter
    };

    // 行筛选：状态 → 搜索（name / alias / path / branch / group name，lowercase 包含）。
    let needle = query.query.trim().to_lowercase();
    let matching_groups: Vec<bool> = groups
        .iter()
        .map(|group| !needle.is_empty() && group.name.to_lowercase().contains(&needle))
        .collect();
    let mut rows: Vec<RepoStatus> = grouped
        .into_iter()
        .filter(|repo| effective_filter.matches(repo))
        .filter(|repo| {
            needle.is_empty()
                || group_of(repo).is_some_and(|index| matching_groups[index])
                || [
                    Some(repo.name.as_str()),
                    repo.alias.as_deref(),
                    Some(repo.path.as_str()),
                    repo.branch.as_deref(),
                ]
                .into_iter()
                .flatten()
                .any(|text| text.to_lowercase().contains(&needle))
        })
        .cloned()
        .collect();

    // 每行只构造一次排序键，避免每次比较都复制两个名称、两个 ID 并转小写。
    rows.sort_by_cached_key(|row| {
        (
            view_sort_rank(row.read_state, row.relation),
            row.name.to_lowercase(),
            row.id.clone(),
        )
    });

    ViewResult {
        session_id: snapshot.session_id.clone(),
        state_revision: snapshot.state_revision,
        generation: snapshot.generation,
        settings_revision: snapshot.settings_revision,
        effective: ViewQuery {
            group_id: effective_group,
            relation_filter: effective_filter,
            // 搜索零结果不清空搜索：无条件保留。
            query: query.query,
        },
        summary_counts,
        summary_compact,
        groups: group_counts,
        status_counts,
        rows,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{RefreshPolicy, RefreshProgress, RefreshState};

    #[test]
    fn relation_filter_serializes_snake_case() {
        assert_eq!(
            serde_json::to_string(&RelationFilter::LocalAhead).unwrap(),
            "\"local_ahead\""
        );
        assert_eq!(
            serde_json::from_str::<RelationFilter>("\"no_remote\"").unwrap(),
            RelationFilter::NoRemote
        );
        assert!(serde_json::from_str::<RelationFilter>("\"pending\"").is_err());
        assert_eq!(
            serde_json::from_str::<RelationFilter>("\"all\"").unwrap(),
            RelationFilter::All
        );
    }

    #[test]
    fn view_query_defaults_to_all_with_empty_search() {
        let query = ViewQuery::default();
        assert_eq!(query.group_id, None);
        assert_eq!(query.relation_filter, RelationFilter::All);
        assert_eq!(query.query, "");
        let json = serde_json::to_value(&query).unwrap();
        assert_eq!(json["relationFilter"], "all");
    }

    #[test]
    fn search_matches_alias_and_original_name() {
        // 契约允许 repo 带用户别名；搜索必须同时命中别名与原始目录名。
        let mut row = RepoStatus::pending("repo-docs", "docs-site", "/sample/docs-site");
        row.alias = Some("文档站".into());
        row.read_state = ReadState::Ok;
        row.relation = Some(Relation::Synced);
        let snapshot = AppSnapshot {
            schema_version: 1,
            session_id: "s".into(),
            generation: 1,
            state_revision: 1,
            settings_revision: 1,
            attempted_at_ms: None,
            last_success_at_ms: None,
            refresh_state: RefreshState::Ready,
            refresh_error: None,
            refresh_policy: RefreshPolicy::default(),
            refresh: RefreshProgress {
                is_refreshing: false,
                requested_request_id: 0,
                completed_request_id: 0,
            },
            repos: vec![row],
        };
        let groups: Vec<GroupSettings> = Vec::new();

        let by_alias = query_view(
            &snapshot,
            &groups,
            ViewQuery {
                query: "文档".into(),
                ..ViewQuery::default()
            },
        );
        assert_eq!(by_alias.rows.len(), 1, "按别名命中");
        let by_original = query_view(
            &snapshot,
            &groups,
            ViewQuery {
                query: "docs-site".into(),
                ..ViewQuery::default()
            },
        );
        assert_eq!(by_original.rows.len(), 1, "按原始目录名命中");
        // 行的 name 保持原始名，alias 单独携带（显示名由界面投影）。
        assert_eq!(by_alias.rows[0].name, "docs-site");
        assert_eq!(by_alias.rows[0].alias.as_deref(), Some("文档站"));
        let miss = query_view(
            &snapshot,
            &groups,
            ViewQuery {
                query: "不存在的关键词".into(),
                ..ViewQuery::default()
            },
        );
        assert!(miss.rows.is_empty());
    }
}
