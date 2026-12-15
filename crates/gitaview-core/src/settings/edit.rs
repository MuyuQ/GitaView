//! 只在内存里生成设置候选。保存、版本递增与并发控制仍由 SettingsService 负责。

use super::{validate_groups, validate_refresh, SettingsData, SettingsSaveInput, ALIAS_MAX_CHARS};
use crate::error::CoreError;
use std::collections::HashMap;

/// 规范化别名输入：去除首尾空白；空白串 = 未设置（None）。
fn normalize_alias(raw: Option<&str>) -> Result<Option<String>, CoreError> {
    let Some(raw) = raw else { return Ok(None) };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.chars().count() > ALIAS_MAX_CHARS {
        return Err(CoreError::InvalidArgument);
    }
    Ok(Some(trimmed.to_string()))
}

pub(super) fn apply(
    current: &SettingsData,
    input: SettingsSaveInput,
) -> Result<SettingsData, CoreError> {
    // 先报版本冲突：旧页面里的仓库可能已经被移除，不能误报为输入错误。
    if input.expected_revision != current.revision {
        return Err(CoreError::SettingsConflict);
    }
    let edit = input.settings;
    let groups = validate_groups(&edit.groups)?;
    validate_refresh(&edit.refresh)?;

    // 此入口不增删或重排仓库。索引借用原记录的 ID，写操作只落到等序副本，
    // 两批覆盖共用一次查找表；中途失败时不会把前几项写回原设置。
    let mut repos = current.repos.clone();
    if !edit.repo_groups.is_empty() || !edit.repo_aliases.is_empty() {
        let indices: HashMap<_, _> = current
            .repos
            .iter()
            .enumerate()
            .map(|(index, repo)| (repo.id.as_str(), index))
            .collect();
        let index_of = |id: &str| indices.get(id).copied().ok_or(CoreError::InvalidArgument);

        // 按提交顺序逐项校验：重复赋值取最后一个，不能跳过较早的非法别名。
        for assignment in edit.repo_groups {
            repos[index_of(&assignment.repo_id)?].group_id = assignment.group_id;
        }
        for assignment in edit.repo_aliases {
            let index = index_of(&assignment.repo_id)?;
            repos[index].alias = normalize_alias(assignment.alias.as_deref())?;
        }
    }

    // 分组是完整列表，归属和别名是局部覆盖。删除分组时，即便没有提交
    // repoGroups，未列出的仓库和默认分组也不能保留悬挂引用。
    let valid_group = |id: &String| groups.contains(id.as_str());
    let default_group_id = edit.default_group_id.filter(valid_group);
    for repo in &mut repos {
        repo.group_id = repo.group_id.take().filter(valid_group);
    }
    Ok(SettingsData {
        schema_version: current.schema_version,
        revision: current.revision,
        repos,
        groups: edit.groups,
        default_group_id,
        refresh: edit.refresh,
    })
}
