# IssuePilot

IssuePilot automates the lifecycle of GitHub issues. Its first worker, **ReadyPilot**, implements approved issues without interactive input.

## Quick start

Requirements: PowerShell 7, Git, authenticated GitHub CLI (`gh auth login`), authenticated Codex CLI (`codex login`), and the target repository already cloned locally. Git must have an author identity and push access. Run only on repositories and issues you trust.

1. Copy `ReadyPilot.example.json` to `ReadyPilot.local.json` beside the script. Keep credentials out of this file.
2. A normal run creates `ready` if missing. ReadyPilot creates `in-progress`, `review` and `error` only when needed. These issue labels are configurable. Other labels stay unchanged. A dry run leaves GitHub unchanged.
3. Approve an issue's specification and apply the `ready` label. ReadyPilot does not handle conversation/refinement issues.
4. From the target checkout or any subdirectory, run `pwsh -File C:/dev/IssuePilot/ReadyPilot.ps1 -DryRun` (adjust the script path as needed). Check the printed repository. ReadyPilot uses the current Git working tree's GitHub.com `origin` over HTTPS or SSH.
5. Remove `-DryRun` to process an issue. To select an exact issue, add `-IssueNumber 42`. Before writing, ReadyPilot checks that the single push destination matches the selected repository.

The default configuration supplies shared settings such as labels and model preferences. For repository-specific settings, pass `-ConfigPath path/to/config.json`. Only an explicitly supplied configuration with both `repository` and `localRepository` overrides checkout detection. The configured repository must match that checkout's origin.

### Lifecycle

- Select oldest eligible issue (lowest number in the fetched set), or an explicit issue number.
- Reuse an existing `readypilot/issue-N` branch and worktree. For new work, start in a detached worktree at the configured base. ReadyPilot creates a local issue branch when it has changes to save. Runs without changes leave no new branch.
- Skip issues marked `in-progress`. Lock the issue locally, recheck eligibility, and replace `ready` with `in-progress`. Remove `in-progress` on completion or failure.
- Run Codex non-interactively, scoped to the worktree, with configured model and reasoning effort. The existing CLI login and config can be reused. Optionally retry with a fallback model.
- Commit pending changes and push the branch. Reuse an open PR for the same branch and base or create a draft PR when there is a diff.
- Run an independent read-only Codex review of the branch diff and post its findings as a PR comment. Leave the issue open with `review` for human review. A failed run marks the issue `error` instead.

### Configuration and isolation

The claimed issue defines the task. Codex inspects the checkout for applicable instructions and chooses checks that fit the requested work. ReadyPilot never selects a toolchain or runs a preset installation, build, or test sequence. Older verification settings are ignored.

Codex records its result and checks in the local implementation report. ReadyPilot replaces the previous workflow label and preserves unrelated labels.

| Outcome | Issue state | Label |
| --- | --- | --- |
| COMPLETE with no branch changes and no open PR for the branch and base | Closed as completed | None |
| New or existing open PR | Open | `review` |
| REVIEW requested before publication | Open | `review` |
| BLOCKED, missing report or execution failure after selection | Open | `error` |

At the end of a run, ReadyPilot commits pending tracked and non-ignored files before removing its managed worktree. Pending changes from a REVIEW result or failed implementation stay on the local issue branch without a new push. Logs and branches remain available. A failed commit leaves the worktree intact, and ReadyPilot never removes a checkout outside its managed issue path. Read the local report for the decision needed. Reapply `ready` to resume after resolving the question or error.

Model values may be null to inherit CLI defaults. Configure a fallback model explicitly to enable fallback attempts. The worker uses restricted workspace-write access for implementation and read-only access for review, with no interactive approval prompts. Review findings are not automatically fixed. A worktree isolates checkout changes, not the operating system; run only trusted code, use a restricted account or container if needed, and avoid privileged MCP tools or credentials accessible to builds. Ensure ignored files and secret scanning are in place before publishing.

Logs, including Codex output, are local in the configured state directory. Treat logs and review content as sensitive; do not expose secrets in issue or PR text. The script publishes a generic failure status rather than raw output. To resume, inspect the local issue branch or retained worktree and reapply `ready` once the previous run has stopped. Resolve divergent history or conflicting edits manually. ReadyPilot only fast-forwards and never force-pushes.

Each invocation handles at most one issue. A file lock in the common Git directory prevents concurrent runs for the same issue across linked worktrees. Separate clones and hosts share only the GitHub label, so avoid simultaneous runs on the same issue across clones.

See [Codex non-interactive mode](https://developers.openai.com/codex/noninteractive) for CLI usage.

## Status

Initial implementation; end-to-end validation against a live target repository is still needed. Start with a disposable test repository.
