# IssuePilot

IssuePilot automates the lifecycle of GitHub issues. Its first worker, **ReadyPilot**, implements approved issues without interactive input.

## Quick start

Requirements: PowerShell 7, Git, authenticated GitHub CLI (`gh auth login`), authenticated Codex CLI (`codex login`), and the target repository already cloned locally. Git must have an author identity and push access. Run only on repositories and issues you trust.

1. Copy `ReadyPilot.example.json` to `ReadyPilot.local.json` and set the target repository, local checkout, and build/test commands. Keep credentials out of this file.
2. In the target repository, create the labels `ready`, `in-progress`, `in-review` and `failed` (or change the label names in configuration).
3. Approve an issue's specification and apply the `ready` label. ReadyPilot does not handle conversation/refinement issues.
4. Preview the next issue: `pwsh -File ./ReadyPilot.ps1 -DryRun`.
5. Run: `pwsh -File ./ReadyPilot.ps1`. To select an exact issue, add `-IssueNumber 42`. Use `-ConfigPath path/to/config.json` to target another repository.

### Lifecycle

- Select oldest eligible issue (lowest number in the fetched set), or an explicit issue number.
- Atomically create the remote branch `readypilot/issue-N` as a claim. A competing worker cannot create the same branch. Existing claims are skipped, even across hosts.
- Change the issue from ready to in-progress and create a dedicated local worktree at the claimed base commit.
- Run Codex non-interactively, scoped to the worktree, with configured model and reasoning effort. The existing CLI login and config can be reused. Run the configured local verification commands. Optionally retry with a fallback model.
- Commit and push the changes, then create a **draft** pull request referencing the issue. Move the issue to in-review.
- Run an independent read-only Codex review of the branch diff and post its findings as a PR comment. No automatic merge or issue closure.

### Configuration and isolation

The example assumes a .NET target; replace verification commands for Angular, Node, or other stacks. Model values may be null to inherit CLI defaults. Configure a fallback model explicitly to enable fallback attempts. The worker uses restricted workspace-write access for implementation and read-only access for review, with no interactive approval prompts. Review findings are not automatically fixed. A worktree isolates checkout changes, not the operating system; run only trusted code, use a restricted account or container if needed, and avoid privileged MCP tools or credentials accessible to builds. Ensure ignored files and secret scanning are in place before publishing.

Logs, including Codex output, are local in the configured state directory. Treat logs and review content as sensitive; do not expose secrets in issue or PR text. The script publishes a generic failure status rather than raw output. It intentionally leaves claimed branches and worktrees in place for inspection or recovery. Do not delete a claim while an agent is still running. For a failed issue, inspect its log/worktree and existing branches/PRs, then manually clear the claim and restore the ready label if safe. No automatic claim expiration or requeue in this version.

Each invocation handles at most one issue. Run multiple invocations independently to parallelize; all must use the same claim branch naming convention. Scheduling, refinement, split issues, and automatic retry of stale claims are out of scope for the first version.

See [Codex non-interactive mode](https://developers.openai.com/codex/noninteractive) for CLI usage.

## Status

Initial implementation; end-to-end validation against a live target repository is still needed. Start with a disposable test repository.
