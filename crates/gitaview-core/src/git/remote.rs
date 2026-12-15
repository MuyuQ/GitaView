//! origin URL 安全转换：仅 http/https 与 GitHub SSH 形式可转换为浏览器可打开的 URL。

pub fn normalize_remote_url(raw: &str) -> Option<String> {
    // 这是展示地址，不是 Git 的连接参数。带有用户信息、查询串或片段的
    // 原始地址不投影到宿主；这不改变 origin 的存在性或 Git 操作。
    let value = raw.trim();
    if value.chars().any(|c| c.is_control() || c.is_whitespace())
        || value.contains(['?', '#', '\\'])
    {
        return None;
    }
    const GITHUB: &str = "git@github.com:";
    if value
        .get(..GITHUB.len())
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(GITHUB))
    {
        let path = &value[GITHUB.len()..];
        let path = path.strip_suffix(".git").unwrap_or(path);
        let (owner, repo) = path.split_once('/')?;
        if owner.is_empty() || repo.is_empty() || repo.contains('/') {
            return None;
        }
        return Some(format!("https://github.com/{path}"));
    }
    let (scheme, rest) = value.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if !matches!(scheme.as_str(), "http" | "https") {
        return None;
    }
    let (authority, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    if !valid_authority(authority) {
        return None;
    }
    let path = path.strip_suffix(".git").unwrap_or(path);
    Some(format!("{scheme}://{authority}{path}"))
}

fn valid_authority(authority: &str) -> bool {
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let (host, port) = if authority.ends_with(']') {
        (authority, None)
    } else if let Some((host, port)) = authority.rsplit_once(':') {
        (host, Some(port))
    } else {
        (authority, None)
    };
    if let Some(port) = port {
        if !port.bytes().all(|b| b.is_ascii_digit()) || port.parse::<u16>().is_err() {
            return false;
        }
    }
    if let Some(address) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        return address.parse::<std::net::Ipv6Addr>().is_ok();
    }
    !host.is_empty() && !host.contains([':', '[', ']'])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_github_ssh_and_keeps_https_openable() {
        assert_eq!(
            normalize_remote_url("git@github.com:owner/repo.git"),
            Some("https://github.com/owner/repo".to_string())
        );
        assert_eq!(
            normalize_remote_url("HTTPS://gitlab.com/owner/repo.git"),
            Some("https://gitlab.com/owner/repo".to_string())
        );
    }

    #[test]
    fn only_the_last_git_suffix_in_the_path_is_removed() {
        assert_eq!(
            normalize_remote_url("git@github.com:owner/name.git.git").as_deref(),
            Some("https://github.com/owner/name.git")
        );
        assert_eq!(
            normalize_remote_url("https://example.test:8443/group/name.git.git").as_deref(),
            Some("https://example.test:8443/group/name.git")
        );
        assert_eq!(
            normalize_remote_url("http://[::1]:8080/team/repo.git").as_deref(),
            Some("http://[::1]:8080/team/repo")
        );
    }

    #[test]
    fn browser_links_require_a_host_and_omit_private_url_components() {
        for url in [
            "https://",
            "http:///team/repo",
            "https://:443/repo",
            "https://example.test:demo/repo",
            "git@github.com:",
            "git@github.com:team/",
            "https://user@example.test/team/repo.git",
            "https://example.test/team/repo.git?view=log",
            "https://example.test/team/repo.git#readme",
        ] {
            assert_eq!(normalize_remote_url(url), None);
        }
    }

    #[test]
    fn rejects_unsupported_remote_urls_for_opening() {
        assert_eq!(
            normalize_remote_url("ssh://git@example.com/owner/repo.git"),
            None
        );
        assert_eq!(normalize_remote_url("file:///tmp/repo.git"), None);
        assert_eq!(normalize_remote_url("   "), None);
    }
}
