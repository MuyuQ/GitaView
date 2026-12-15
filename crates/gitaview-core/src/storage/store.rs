//! JSON 文件存取：原子替换写 + 损坏隔离。
//! 临时文件 + MoveFileEx(REPLACE_EXISTING|WRITE_THROUGH)（Windows）/ rename（Unix）；
//! 损坏文件 rename 到 `.corrupt-<时间戳>[-序号]` 留档，隔离失败保留现场并报错。

use crate::error::CoreError;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// 读取结果：文件不存在不是错误（首次启动）。
pub enum LoadOutcome {
    Missing,
    Present(Vec<u8>),
}

/// 读取原始字节，让设置解码统一处理编码和 JSON 损坏。
/// IO 错误（权限、被锁定、路径是目录等）→ SETTINGS_IO，不与文件不存在混淆。
pub fn load_json(path: &Path) -> Result<LoadOutcome, CoreError> {
    match fs::read(path) {
        Ok(bytes) => Ok(LoadOutcome::Present(bytes)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(LoadOutcome::Missing),
        Err(_) => Err(CoreError::SettingsIo),
    }
}

/// 隔离损坏文件：rename 到 `<name>.corrupt-<unix 秒>[-序号]`，保留现场供手动恢复。
/// rename 失败（占用 / 权限）→ SETTINGS_IO，不静默丢弃用户数据。
pub fn quarantine(path: &Path) -> Result<PathBuf, CoreError> {
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0);
    quarantine_at(path, timestamp)
}

fn quarantine_at(path: &Path, timestamp: u64) -> Result<PathBuf, CoreError> {
    // 先独占目标名再原子移动；同一秒内恢复多次也不能覆盖上一份备份。
    let (backup, reservation) =
        reserve_file(|suffix| path.with_extension(format!("corrupt-{timestamp}{suffix}")))?;
    drop(reservation);
    if fs::rename(path, &backup).is_err() {
        let _ = fs::remove_file(&backup);
        return Err(CoreError::SettingsIo);
    }
    Ok(backup)
}

/// 由文件系统独占创建，避免“先判断存在、再创建”的并发窗口。
/// 遇到遗留文件或其他实例占用的文件就换名；耗尽上限则保留现场、报告失败。
fn reserve_file(name: impl Fn(&str) -> PathBuf) -> Result<(PathBuf, fs::File), CoreError> {
    for index in 0..1024 {
        let path = if index == 0 {
            name("")
        } else {
            name(&format!("-{index}"))
        };
        match fs::File::create_new(&path) {
            Ok(file) => return Ok((path, file)),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => return Err(CoreError::SettingsIo),
        }
    }
    Err(CoreError::SettingsIo)
}

/// 原子写：同目录独占临时文件 → 刷盘 → 替换。只清理本次创建的文件。
pub fn save_json_atomic(path: &Path, text: &str) -> Result<(), CoreError> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|_| CoreError::SettingsIo)?;
    }
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(CoreError::SettingsIo)?;
    let (temp, mut file) =
        reserve_file(|suffix| path.with_file_name(format!(".{file_name}{suffix}.tmp")))?;
    let written = file
        .write_all(text.as_bytes())
        .and_then(|_| file.sync_all());
    drop(file);
    let result = written
        .map_err(|_| CoreError::SettingsIo)
        .and_then(|_| replace_file(&temp, path));
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

#[cfg(target_os = "windows")]
fn replace_file(source: &Path, destination: &Path) -> Result<(), CoreError> {
    use windows::core::HSTRING;
    use windows::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };

    let source = HSTRING::from(source.to_string_lossy().as_ref());
    let destination = HSTRING::from(destination.to_string_lossy().as_ref());
    unsafe {
        MoveFileExW(
            &source,
            &destination,
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    }
    .map_err(|_| CoreError::SettingsIo)
}

#[cfg(not(target_os = "windows"))]
fn replace_file(source: &Path, destination: &Path) -> Result<(), CoreError> {
    fs::rename(source, destination).map_err(|_| CoreError::SettingsIo)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn unique_temp_dir(name: &str) -> PathBuf {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("{name}_{suffix}"))
    }

    #[test]
    fn missing_file_is_not_an_error() {
        let temp = unique_temp_dir("gitaview_core_store_missing");
        fs::create_dir_all(&temp).unwrap();
        assert!(matches!(
            load_json(&temp.join("settings.json")),
            Ok(LoadOutcome::Missing)
        ));
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn unreadable_path_maps_to_settings_io() {
        // 路径是目录：读取必然失败，且不是 NotFound。
        let temp = unique_temp_dir("gitaview_core_store_dir");
        fs::create_dir_all(&temp).unwrap();
        assert!(
            matches!(load_json(&temp), Err(CoreError::SettingsIo)),
            "reading a directory must be an IO failure, not missing"
        );
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn corrupt_file_is_quarantined_and_preserved() {
        let temp = unique_temp_dir("gitaview_core_store_quarantine");
        let path = temp.join("settings.json");
        fs::create_dir_all(&temp).unwrap();
        fs::write(&path, "{ not json").unwrap();

        let backup = quarantine(&path).unwrap();

        assert!(!path.exists(), "corrupt file moved away");
        assert!(
            backup.exists(),
            "quarantine keeps the original for recovery"
        );
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn quarantine_preserves_backups_from_the_same_second() {
        let temp = unique_temp_dir("gitaview_core_quarantine_collision");
        fs::create_dir_all(&temp).unwrap();
        let path = temp.join("settings.json");
        fs::write(&path, b"first").unwrap();
        let first = quarantine_at(&path, 123).unwrap();
        fs::write(&path, b"second").unwrap();
        let second = quarantine_at(&path, 123).unwrap();
        assert_eq!(fs::read(first).unwrap(), b"first");
        assert_eq!(fs::read(second).unwrap(), b"second");
        assert!(!path.exists());
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn save_never_removes_another_writers_staging_file() {
        let temp = unique_temp_dir("gitaview_core_staging_collision");
        fs::create_dir_all(&temp).unwrap();
        let other = temp.join(".settings.json.tmp");
        fs::write(&other, b"other writer").unwrap();
        let path = temp.join("settings.json");
        save_json_atomic(&path, "{}").unwrap();
        assert_eq!(fs::read(&other).unwrap(), b"other writer");
        assert_eq!(fs::read(path).unwrap(), b"{}");
        assert_eq!(fs::read_dir(&temp).unwrap().count(), 2);
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn failed_replace_removes_only_its_own_staging_file() {
        let temp = unique_temp_dir("gitaview_core_staging_error");
        let path = temp.join("settings.json");
        fs::create_dir_all(&path).unwrap();
        let other = temp.join(".settings.json.tmp");
        fs::write(&other, b"other writer").unwrap();
        assert_eq!(save_json_atomic(&path, "{}"), Err(CoreError::SettingsIo));
        assert!(path.is_dir());
        assert_eq!(fs::read(&other).unwrap(), b"other writer");
        assert_eq!(fs::read_dir(&temp).unwrap().count(), 2);
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn atomic_save_leaves_no_temp_file_and_replaces_existing() {
        let temp = unique_temp_dir("gitaview_core_store_atomic");
        let path = temp.join("settings.json");
        fs::create_dir_all(&temp).unwrap();

        save_json_atomic(&path, "{\"a\":1}").unwrap();
        save_json_atomic(&path, "{\"a\":2}").unwrap();

        assert_eq!(fs::read_to_string(&path).unwrap(), "{\"a\":2}");
        assert!(
            !temp.join(".settings.json.tmp").exists(),
            "temp file must not survive atomic replace"
        );
        fs::remove_dir_all(temp).unwrap();
    }
}
