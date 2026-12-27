# Project workspace acceptance matrix

This matrix is the durable verification map for project workspaces. Test names are quoted
exactly so failures can be traced from an acceptance claim to a focused suite.

| Acceptance claim | Evidence |
| --- | --- |
| Project sessions execute in the configured canonical folder | `Stateagent.Agent.SessionTest`: “native first, continued, and restored turns retain the project workspace” and “a project selection is revalidated and propagated as the exact workspace”; `Stateagent.ToolsTest`: relative read/list and bash cwd tests |
| Unprojected sessions use exact `.tmp/<session-id>` paths | `Stateagent.WorkspacesTest`: “new unprojected sessions get exact, distinct repository-local directories” and “concurrent unprojected sessions atomically receive their exact retained directories” |
| `.tmp` is repository-local and ignored | `Stateagent.Repository` assertions in `Stateagent.WorkspacesTest`; root-escape test “temporary root rejects a symlink that escapes the canonical repository root”; repository `/.gitignore` entry |
| Concurrent sessions cannot reuse a temporary workspace | `Stateagent.WorkspacesTest`: concurrent allocation test and “a pre-existing directory is a collision for a new session” |
| Unsafe IDs and collisions fail observably | `Stateagent.WorkspacesTest`: “unsafe IDs fail structurally and emit a harness-owned failure” and collision test |
| Project paths have symlink-resolved identity and unique persistence | `Stateagent.ProjectsTest`: “stores symlink-resolved canonical identity”, duplicate alias test, and database uniqueness test |
| Missing/inaccessible project or restored directories fail safely | `Stateagent.ProjectsTest`: invalid/inaccessible tests; `Stateagent.WorkspacesTest`: project revalidation and missing restoration tests; `Stateagent.Agent.SessionTest`: observable resolution/restoration failures |
| Restoration preserves the exact cwd and ignores caller relocation | `Stateagent.Agent.SessionTest`: project first/continued/restored test and “restoration reuses event-authorized workspace and ignores conflicting project options”; `Stateagent.WorkspacesTest`: exact restoration and forged-path rejection tests |
| Native and external runners receive one durable workspace identity | Native Session integration tests; Claude “builds documented first-turn and resume commands” and continuation test; Codex first/resume command tests; OpenCode create-directory and continuation tests |
| Legacy events have an explicit outcome | `Stateagent.Agent.SessionTest`: “legacy resumable logs without workspace events return an explicit compatibility error” |
| Temporary workspaces are retained | `Stateagent.WorkspacesTest`: exact restoration test and concurrent retained-directory test; production contains no workspace deletion path |
| Project delegation preserves canonical Project identity | `Stateagent.Delegation.WorkspaceInheritanceTest`: “project children re-resolve the same canonical project identity” |
| Temporary delegation gives each child a distinct session-owned repository-local directory | `Stateagent.Delegation.WorkspaceInheritanceTest`: “a temporary child receives a distinct repository-owned workspace with durable lineage” and concurrent-child test |
| Delegated workspace lineage is event-backed and restoration uses the child's exact identity | `Stateagent.Delegation.WorkspaceInheritanceTest`: normalized `delegation.launched.workspace_lineage`, child `workspace.resolved` fold, exact preview restoration, lifecycle restoration, and retained-path assertions |
| Delegated temporary paths retain canonical containment and symlink protections | Delegation workspace tests assert exact `<temporary-root>/<child-session-id>` canonical identity; `Stateagent.WorkspacesTest`: “temporary root rejects a symlink that escapes the canonical repository root” and forged-path restoration rejection |
| Event ordering and ownership are stable | `Stateagent.Agent.SessionTest`: fresh temporary ordering/restored causation tests; `Stateagent.RunnerTest`: workspace events are harness-owned; Claude/OpenCode tests assert runners emit no workspace lifecycle events |
| Observatory identity is event-derived | `StateagentWeb.Observatory.SessionLiveTest`: deleted-Project identity and normalized failure tests; `StateagentWeb.Observatory.SessionsLiveTest`: form-to-resolution tests |
| Directory browsing honors configured-root disclosure boundaries | `Stateagent.Projects.DirectoryBrowserTest`: directories-only listing, traversal/sibling-prefix, malformed/stale path, symlink escape, and most-specific-root tests; `ProjectsLiveTest`: malicious/stale LiveView events and accessible states |
| Directory picker interaction works in the live UI | Checked by hand on 2026-08-27 |

## Durable boundaries

- `workspace.resolved` and `workspace.failed` are harness-owned outcome events.
  The UI and runners consume workspace identity; they never emit lifecycle events.
- The canonical working directory is a cwd boundary, not a filesystem sandbox.
  The native file tools stay inside it; Bash and external runners can use
  absolute paths.
- A temporary directory is reusable only through event-verified restoration.
  Stateagent does not automatically delete temporary workspace production data.
- A delegated temporary child owns a distinct `.tmp/<child-session-id>` path;
  it never shares the parent's session-owned temporary path. The parent-side
  launch event records this lineage, while the child's workspace event remains
  restoration authority.
- The Project directory browser discloses directory names only inside configured
  canonical roots. `Projects.canonical_directory/1` remains save-time authority.
