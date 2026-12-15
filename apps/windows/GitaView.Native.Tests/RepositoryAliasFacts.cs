using System.Text.Json;
using GitaView.Native.Contracts;
using GitaView_Native;

namespace GitaView.Native.Tests;

public class RepositoryAliasFacts
{
    [Fact]
    public void shared_snapshot_displays_alias_without_changing_identity()
    {
        var file = Path.Combine(TestEnvironment.FixturesDir(), "snapshot-unicode.json");
        var snapshot = ContractsJson.Decode<AppSnapshot>(File.ReadAllBytes(file));
        var row = snapshot.Repos.Single(repo => repo.Id == "repo-frontend");
        var projected = RepoStatusView.From(row);
        Assert.Equal("前端应用", row.Name);
        Assert.Equal("门户", row.Alias);
        Assert.Equal("前端应用（门户）", projected.Name);
        Assert.Equal(row.Id, projected.Id);
        Assert.Null(snapshot.Repos.Single(repo => repo.Id == "repo-docs-cn").Alias);
        Assert.Null(snapshot.Repos.Single(repo => repo.Id == "repo-archive-cn").Alias);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData("docs")]
    public void missing_or_redundant_alias_leaves_directory_name_alone(string? alias)
    {
        Assert.Equal("docs", RepoStatusView.DisplayName("docs", alias));
    }

    [Fact]
    public void alias_is_recognized_without_loosening_strict_decoding()
    {
        var repo = ContractsJson.Decode<RepoSettings>(
            """{"id":"docs","name":"docs","path":"/sample/docs","alias":"文档"}""");
        Assert.Equal("文档", repo.Alias);
        Assert.Throws<JsonException>(() => ContractsJson.Decode<RepoSettings>(
            """{"id":"docs","name":"docs","path":"/sample/docs","aliasText":"文档"}"""));
    }

    [Fact]
    public void missing_assignments_are_not_a_request_to_clear_aliases()
    {
        var edit = ContractsJson.Decode<SettingsEditable>(
            """{"groups":[],"refresh":{"enabled":true,"intervalMinutes":5}}""");
        Assert.Empty(edit.RepoAliases);
        var clear = edit with { RepoAliases = [new() { RepoId = "docs", Alias = null }] };
        var roundTrip = ContractsJson.Decode<SettingsEditable>(ContractsJson.Encode(clear));
        var assignment = Assert.Single(roundTrip.RepoAliases);
        Assert.Equal("docs", assignment.RepoId);
        Assert.Null(assignment.Alias);
    }
}
