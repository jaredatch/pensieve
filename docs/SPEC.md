# Pensieve Product Specification

## Product Definition

Pensieve is a native macOS app that manages AI skills (markdown instruction files) and keeps them in sync across multiple AI coding agents and across multiple machines. It provides a single canonical store for skills, deploys to each agent in its native format, and keeps every agent and machine consistent.

> This spec documents the implemented product mechanics: the canonical store, per-agent deploy, cross-machine sync, and GitHub install/update flows.

### What "skill" means

A **skill** is a markdown file containing instructions for an AI coding tool — coding conventions, review checklists, framework-specific guidance, workflow rules. Each platform has its own format and file location. Pensieve stores one canonical copy and deploys it everywhere.

### Target user

Developers who use multiple AI coding tools (Claude Code, Grok, Codex, Cursor, OpenClaw, Hermes, Antigravity, and more), often more than one at once and increasingly across more than one machine, and want consistent skills everywhere without manually managing files in different formats and locations.

---

## Storage Model

### Canonical Store

All skills live as self-describing `SKILL.md` files in `~/.pensieve/skills/`:

```
~/.pensieve/skills/
├── typescript-best-practices/
│   └── SKILL.md                 ← YAML name+description frontmatter + body (self-describing)
├── code-review-guidelines/
│   └── SKILL.md
└── react-patterns/
    └── SKILL.md
```

**Skill body is on disk only.** SwiftData stores metadata (name, description, tags, scope, Cursor config); the markdown content is never duplicated into the database. The on-disk `SKILL.md` is **self-describing** (YAML `name`+`description` frontmatter + body), and the durable bookkeeping SwiftData holds is also mirrored to a portable **manifest overlay** under `~/.pensieve/manifest/` (schema v5) so a fresh machine can rebuild its index from disk alone (see `docs/ARCHITECTURE.md` §2). Per-entry machine deploy intent lives under `manifest/deploys/` and can target the whole Mac or a project identity key. Each machine also publishes a read-only snapshot under `~/.pensieve/machines/`; its canonical UUID appears in that synced filename and payload and in deploy-intent paths. The local `machine-id` seed file, local paths, secrets, and SwiftData remain outside the synced facts. There is no `version` field; git is the version truth.

### Metadata (SwiftData)

| Field | Type | Description |
|-------|------|-------------|
| `id` | UUID | Unique identifier |
| `name` | String | Display name |
| `skillDescription` | String | Short description |
| `tags` | [String] | Categorization tags |
| `scope` | SkillScope | `.user` (everywhere) or `.project` (specific project) |
| `directoryName` | String | Slug used for filesystem directory name |
| `cursorConfigData` | Data? | JSON-encoded Cursor adapter config |
| `createdAt` | Date | Creation timestamp |
| `updatedAt` | Date | Last modification timestamp |
| `importedFrom` | String? | Source platform if imported |
| `installedOriginData` | Data? | Codable cache of the manifest's schema-v3 `InstalledOrigin` fact |
| update-check fields | mixed | Per-machine `lastCheckedAt`/head, available commit/tree/date, error, and `updateAvailable`; never synced |

---

## Canonical Skill Format (self-describing)

The canonical `SKILL.md` that Pensieve creates is a genuine, spec-valid **Agent-Skills** file: standard **YAML frontmatter** carrying exactly `name` + `description` (the two fields the ecosystem requires; there is no `version` field because git is the version truth), followed by the markdown body. It is the same file every agent's deploy symlink points at, so a deployed skill is portable and discoverable everywhere. Pensieve parses frontmatter with **Yams** and composes new files with a hand-rolled canonical writer. There is no Pensieve-specific field in the file; the earlier TOML `format_version` format is superseded.

Content › Source edits the whole `SKILL.md`, including its frontmatter. Save writes the editor's text in the file's line endings and keeps a leading UTF-8 BOM. A body edit keeps the unchanged frontmatter bytes, including unreadable YAML. Files without recognized frontmatter retain the canonical fallback header on a body save.

Changed frontmatter must open on the first line and close at a column-zero `---`. It must pass the checked YAML loader and the parser's trusted entry split, contain non-empty string `name` and `description` values, and keep the current name. A refused save keeps the file and draft and explains the cause in the header. Save checks the disk against the draft's starting file before writing; an outside change raises Save / Don't Save / Cancel even before its watcher event arrives. Choosing Save in that question allows the draft to overwrite the outside change.

Name and description refresh from the file after a save, History restore or observed outside change. A queued manifest scan cannot replace a newer identity observation. A failed write keeps the draft, identity and own-write record for retry. Store migration can normalize `name` and `description`; it keeps the other frontmatter entries and leaves a file it cannot split safely unchanged with a warning.

```yaml
---
name: TypeScript Best Practices
description: Enforce TypeScript conventions and patterns
---

# TypeScript Best Practices

Always use strict mode. Prefer `const` over `let`.
```

**Required frontmatter:** `name`, `description` — both non-empty. `ParsedSkill.hasRequiredFrontmatter` gates import preservation, migration, and rebuild admission; a body-only file *parses* (as all-body) but is **not** an admissible skill.

**GitHub-installed third-party skills are vendored byte-pristine.** Pensieve copies the complete selected directory, including scripts, references, assets, and owner-executable mode; symlinks and special files are refused. Later edits save the complete source under the frontmatter checks above. A body edit preserves unchanged frontmatter bytes. New Pensieve-authored skills and Cursor rules start in canonical form. A skill imported from a local folder copies its regular files and folders, preserving bytes and executable bits, with its prepared `SKILL.md` replacing the source. Sync-excluded entries, other dot-entries, interior links and special files are skipped and reported; `.env.example`, `.env.sample` and `.env.template` files are retained. Adopting an existing skill records provenance and local drift without rewriting or merging its bytes.

**Everything else Pensieve tracks** about a skill — scope, tags, Cursor adapter config, provenance/`origin`, durable `created_at`, and the deploy-target `agents` allowlist — lives in the **per-entity YAML manifest overlay** under `~/.pensieve/manifest/` (categories and one `skills/<slug>.yaml` per skill), outside any skill file. Manifest schema v5 retains schema v3's installed-origin data and schema v4's machine-scoped deploy-intent files at `manifest/deploys/<machine-id>/<slug>.yaml`. A file's `platforms` list targets the whole Mac and may include the reserved `all-platforms` rule entry; its optional `projects` entries pair a project identity key with a platform list (where `all-platforms` is ignored). Presence is intent; deleting the last scope retracts the file. Local update-check flags and realized assignment ledgers never enter the manifest.

**On disk at `~/.pensieve/skills/`:** the self-describing `SKILL.md` (YAML `name`+`description` frontmatter + body) — readable, symlinkable, and a valid skill in every agent that reads it.

---

## Platform Adapters

Claude Code, Grok, Cursor, Codex, OpenClaw, Hermes, and Antigravity ship today. Grok (`~/.grok/skills/{name}/`, project-level `{project}/.grok/skills/{name}/`), OpenClaw (`~/.openclaw/skills/{name}/`, user-wide only), Hermes (`~/.hermes/skills/pensieve/{name}/`, user-wide only, nested under the default category), and Antigravity (`~/.gemini/config/skills/{name}/`, user-wide only) are whole-directory symlinks exactly like Claude Code's. A generic custom-agent adapter for any other tool that reads the standard `SKILL.md` directory format is deferred.

### Claude Code

| Property | Value |
|----------|-------|
| Deploy mechanism | **Symlink** (directory) |
| User-wide path | `~/.claude/skills/{name}/` → symlink → `~/.pensieve/skills/{name}/` |
| Project-level path | `{project}/.claude/skills/{name}/` → symlink → `~/.pensieve/skills/{name}/` |
| Format | Standard markdown (SKILL.md inside directory) |

Edits to the canonical SKILL.md are visible instantly — the symlink points to the same file.

### Cursor

| Property | Value |
|----------|-------|
| Deploy mechanism | **Compiled** (.mdc file) |
| User-wide path | `~/.cursor/rules/{name}.mdc` |
| Project-level path | `{project}/.cursor/rules/{name}.mdc` |
| Format | `.mdc` with YAML-like frontmatter |

Generated `.mdc` format:
```
---
# pensieve: managed
description: TypeScript conventions
globs: **/*.ts, **/*.tsx
alwaysApply: false
---

# Skill content here
```

Cursor-specific config (description, globs, alwaysApply) is stored as JSON on the Skill model. Only Cursor needs per-platform adapter config; every other shipped agent gets a symlink.

Freshness is checked by comparing the full generated output against the existing file. If the skill body or Cursor config changes, the `.mdc` needs recompilation.

### Codex

| Property | Value |
|----------|-------|
| Deploy mechanism | **Symlink** (directory user-wide, file project-level) |
| User-wide path | `~/.codex/skills/{name}` → symlink → `~/.pensieve/skills/{name}` (whole directory) |
| Project-level path | `{project}/agents/{name}.md` → symlink → `~/.pensieve/skills/{name}/SKILL.md` |
| Format | Standard markdown |

Codex deploys both user-wide and project-level. User-wide deploy is a whole-directory symlink at `~/.codex/skills/{name}` pointing at the canonical skill directory; project-level deploy writes a `{project}/agents/{name}.md` file symlink to the canonical `SKILL.md` when the user registers a project in Pensieve. The symlink target is scope-aware (directory vs. file).

### Which links and rules Pensieve owns

Pensieve replaces and removes only links and rules it can identify as its own. Deploying to a path occupied by something else fails and names the path. Move or delete it before deploying again. Removing a deploy leaves the other file or link unchanged, without reporting a removal. If Pensieve cannot check ownership, the operation fails and leaves the file or link and its cleanup records in place.

A directory link is Pensieve's when its target is literally `<absolute home>/.pensieve/skills/<name>`. A project Codex link instead targets that child's `SKILL.md`. The name must be one nonempty path component, other than `.` or `..`. Pensieve does not resolve or shorten the target before comparing it. Relative targets, paths with extra components, look-alike store prefixes and the store folder itself are not owned. A broken link with this target form, or one naming another skill, can be repaired or removed.

A regular Cursor rule is Pensieve's when its closed frontmatter contains the exact comment `# pensieve: managed`. An unmarked rule is also owned when its bytes match the unmarked output Pensieve would generate for that skill now. A deploy adds the mark; a removal deletes it. Other unmarked rules, including stale output from older versions, stay unchanged. If the source skill cannot be read to make that comparison, an unmarked rule has no proof of ownership. A rule's deploy history alone does not prove ownership.

Deleting a skill removes its owned user-wide rules and links, and its owned links in registered projects, for agents installed on this Mac. Removing a project Cursor rule also requires evidence that this Mac deployed it: a deploy-state record for its path or this skill's local deploy history. A marked rule committed by a teammate with no such local evidence stays.

After a delete or folder-moving rename arrives from another Mac, the app cleans up this Mac's recorded deployments at launch and after a sync that brings changes. It removes dangling Pensieve links in registered projects and marked Cursor rules in those projects and the user-wide rules folder. A link pointed at a live skill, an unmarked rule (even at a recorded path), and any other foreign occupant stay unchanged. A teammate's committed rule with no local deployment history stays too. Pensieve checks only recorded paths; an artifact whose history save failed cannot be found by this cleanup.

If a project's folder is unavailable, its history rows keep the cleanup pending across relaunches. A later launch or sync that brings changes retries it. This wait creates no waiting removal and uses the narrower dangling-link policy above. An absent or foreign artifact settles its history once the project is available. Paths under a name the store still holds are left to normal deployment reconciliation. Projects no longer registered here are left alone and their old history is retired.

When this cleanup actually removes a direct deployment from a registered project without an admitted shared identity, the main window shows “Pensieve removed deployments from this Mac”. Each line names the old skill folder, project and path, with agents joined together, for example: `“alpha” was renamed or deleted, so it was removed from Website (/Users/me/website) for Claude Code and Cursor.` The message ends with “Deploy it again if you still want it there.” Shared-identity projects and user-wide deployments stay quiet, as do absent artifacts, user replacements and unavailable project folders. If a folder returns and cleanup removes its artifact, that removal adds a message then.

The message waits for an open main window and for any alert or sheet already showing there to close. It combines all pending removals and survives quitting until you click OK. OK clears only the entries that alert showed; removals arriving while it is open appear next. Pensieve saves the message only on this Mac. If saving a new entry fails, cleanup still finishes and the entry stays available until you quit. If saving OK fails, the message stays dismissed for the session but appears once more at the next launch. An unreadable saved message does not block launch or cleanup; the next removal replaces it. Failed deployment-state or history saves do not lose or duplicate a message for a removal that already happened.

When a registered project's folder is missing or cannot be checked, skill deletion saves waiting removals before retiring any deployment records or assignment rows. The skill can then be deleted. This Mac's deployment records, assignment rows and local intents admit waiting cleanup for links. Cursor rules require a deploy-state record at their path or this skill's local deploy history. An unavailable project with no admitted evidence gets no cleanup. If deploy state or history cannot be read in full and any registered folder with an absolute path is unavailable, deletion keeps the skill.

A notice names only projects with saved waiting cleanup and says their links and rules will be removed when the folder is back and can be checked. If that local save fails, the skill, its requests, assignment rows and deployment records remain. If deletion stops before request retirement is saved, unavailable projects keep their deployment records and the attempt withdraws its newly created waiting entries. A retry can save them again. Once retirement is saved, waiting entries remain and unavailable deployment records retire, even if deleting the skill's files or library entry fails. A records-write warning preserves the waiting-project notice and any manifest warning.

Waiting removals live only on this Mac, in Application Support beside deployment state. They survive relaunch and never sync. Launch, a sync that brings changes, or a user change that reconciles retries them. Restoring the folder alone starts no work. Pensieve reads all current project intents and category rules first. An unreadable desired state pauses all waiting removals. A current request from any registration for the same artifact path retires the waiting removal without deleting anything.

Otherwise, Pensieve removes only an owned artifact. Foreign occupants and empty paths retire the waiting removal without changing the folder. If a folder disappears or becomes uncheckable during cleanup, an empty path or inconclusive ownership check keeps its waiting removal quietly for a later retry. Marked Cursor rules need no source skill. An unmarked legacy rule must match the SHA-256 digest and byte count captured from its generated output before deletion. Without that evidence, the rule stays. Missing or uncheckable folders keep waiting without reporting a cleanup failure. A malformed waiting file or a newer schema pauses cleanup and reports the problem; Pensieve never rebuilds or replaces that file.

---

## Import

### First-Run Scanner

On first launch (when no skills exist in SwiftData and the store's manifest is readable — an unreadable store fences every add instead), Pensieve opens an import wizard that scans for existing skills:

| Platform | Scan paths |
|----------|-----------|
| Claude Code | `~/.claude/skills/*/SKILL.md` |
| Grok | `~/.grok/skills/*/SKILL.md` |
| Cursor | `~/.cursor/rules/*.mdc` |
| Codex | `~/.codex/skills/*/SKILL.md` |
| Antigravity | `~/.gemini/config/skills/*/SKILL.md` |

Anything whose path lands in or passes through `~/.pensieve/` — a deploy symlink, a `SKILL.md` that is itself a link, a link along the way — is excluded (already managed by Pensieve; the check is by the file system's identity, so a differently cased spelling is the same directory).
When a skills directory's children are enumerated (Claude Code, Grok, Codex, Antigravity, and a chosen folder of
skills), dot-entries are skipped — Codex keeps `.system` beside its skills; a folder you choose
explicitly may itself be a dot-folder, and Cursor's `.mdc` scan filters by extension only. Import from
Folder… (⌘⇧I, in the + menu) scans one chosen folder: either the folder is a skill, or its immediate
children are. It never scans deeper and refuses Pensieve's own library.

### Import Flow

1. Scanner discovers skill files across platforms
2. Results shown grouped by source platform
3. Duplicate detection: skills with >80% word-level similarity (Jaccard) are flagged
4. User selects which skills to import (all selected by default)
5. Each imported skill's whole `SKILL.md` is written to `~/.pensieve/skills/{slug}/SKILL.md` with only `name` and `description` set, and its metadata goes into SwiftData. When its frontmatter can't be kept safely, a fresh `name`/`description` header goes on top and the whole source follows as the body, and the done step names that skill. A `SKILL.md` that's a symlink or a special file isn't offered (PLAN-42). Neither is a scanned `SKILL.md` or `.mdc` that's a link, a special file or over 4 MiB, and the results and done steps say how many entries were skipped and why (PLAN-48)
6. Local skill imports also copy scripts, references, assets and nested folders before publishing the complete skill. Interior links and special files are skipped. At any depth, import uses sync's exclusion rule to omit `.env` and `.env.*` files (except `.env.example`, `.env.sample` and `.env.template`), `.env`, `.venv` and `node_modules` folders, and `.DS_Store`. Those three template files are copied; other dot-entries are omitted. The done step groups a skill's skipped paths into one line per reason, with `.DS_Store` among hidden items. Each failed skill appears once. Skipped folders are not walked, so their contents consume neither the entry nor byte budget. A selected skill folder may be reached through a symlink. A file whose identity, size or modification time changes between inventory and the end of its copy is left out with a notice. Interior links and special files are never followed or blocked on. Names that differ only by case fail that skill with a specific message. A lone top-level file matching `SKILL.md` ignoring case is replaced by the prepared `SKILL.md`; two matching top-level entries fail as a case collision. A folder exceeding 1,000 entries, 64 MiB of file data or 64 nested folder levels fails with a too-large notice, while other selections continue. The walk stops at entry 1,001; descriptor reads stop at the remaining byte budget plus one byte, including growth during copying. Read failures remove the unpublished copy and leave other selections eligible.
7. Cursor `.mdc` imports extract frontmatter (description, globs, alwaysApply) and store as Cursor adapter config

### Slug Generation

Skill names are slugified for directory names: lowercased, non-alphanumeric stripped, spaces → hyphens. Collisions get a `-2`, `-3` suffix.

```
"TypeScript Best Practices" → typescript-best-practices
"TypeScript Best Practices" → typescript-best-practices-2 (if collision)
```

When two Macs create the same folder name before syncing, the first record to reach the library keeps it. The detail header on the second Mac names the held slug once, asks the user to rename and explains that its tags and scope aren't saved until it has its own name. The window keeps the typed metadata across relaunches. Rename gives it a new name without moving the first Mac's record, deployments or category memberships. Delete removes only this Mac's skill and deployment intents.

The create belongs to this Mac when its creation date matches the durable record at millisecond precision. Later edits don't change that identity. Two creates of the same slug in the same millisecond are acknowledged as one; this residual collision is accepted. Sync's main write and local-head preparation, imports and deploy-intent writes share a publication boundary that preserves the other Mac's record while a create is refused. This Mac records collision-held creation identities and pending rename moves for deployment intents and category memberships in Application Support, then re-probes them before rebuilding its rows at launch. After Rename or Delete, the record also preserves the peer slugs through later relaunches and whole-row writes. Skill files continue through the ordinary sync conflict path.

## Install from GitHub

Pensieve accepts three GitHub HTTPS forms: a repository URL, a `/tree/<ref>/<path>` folder URL, or a `/blob/<ref>/<path>/SKILL.md` URL. A direct link can name one skill or a folder of skills. Direct tree/blob links do not support refs containing `/`. Paste the repository URL to discover skills from its default branch instead. Other hosts, schemes, embedded credentials, ports, traversal components, and commit-permalink refs are rejected before git runs.

### Install Flow

1. Choose **Add Skill from GitHub…** and paste a supported URL.
2. Pensieve reconstructs the repository remote and shallow-clones it. A repository link discovers skills at its root, `skills/<name>`, `skills/<category>/<name>`, and `.claude/skills/<name>`. A direct tree/blob link selects the linked folder's own `SKILL.md` when present. Otherwise, a direct link lists skills at `<folder>/<name>` and `<folder>/<category>/<name>`. It also checks the repository layouts inside that folder. The pass over the folder's own children and grandchildren skips symlinked entries. A link to a missing root `SKILL.md` uses repository discovery. Candidate paths stay relative to the repository root.
3. The picker shows every candidate. Missing/invalid required frontmatter and symlink-bearing candidates remain visible but cannot be selected. The symlinked entries a direct link's folder pass skips (step 2) are not candidates.
4. Select skills and install. Pensieve vendors each complete skill directory byte-pristine into the canonical store and records schema-v3 `InstalledOrigin` coordinates.
5. A slug collision can be skipped, renamed, or adopted. Adopt links the existing skill to the named repository and flags local drift; it never merges or overwrites the existing files.

The network path is git-only (`ls-remote` and shallow `clone` through `GitService`); there is no GitHub API client. Public repositories need no credential. Pensieve supplies private-repository credentials from the fine-grained PAT stored in the separate `github.com#install` Keychain slot, never the sync credential. The [shared HTTPS credential rules](#resident-background-sync-and-machines) also apply to installs.

Installing does not deploy automatically. The vendored bytes enter the canonical store and therefore ride ordinary cross-machine sync; each machine's existing deploy state determines where they appear.

## Skill Updates

Update checks are manual or run when the foreground schedule is due. Pensieve batches linked skills by repository/ref, resolves each remote head once, shallow-clones only moved heads, and compares the git tree for each installed skill directory. Check results and pinned upstream coordinates are per-machine SwiftData state; the synced manifest is unchanged. A failure that belongs to this Mac (git unusable, no network) leaves each affected skill's check result as it was and reports one error for the run. A run that hit such a failure with no source answering doesn't count as the scheduled run, so the next launch tries again.

### Update Flow

1. Run **Check for Updates** for one skill, or let the Off/Daily/Weekly foreground schedule check when due.
2. A quiet notice appears when checked, non-error skills have updates. Open it to see the update list and select rows. Each row shows the source repository (`owner/name`, from the validated parse — or a "Source unavailable" indicator when the stored origin no longer parses) and the in-repo path, so a repointed origin is visible before applying.
3. **View Changes**, on a row or on the skill's update banner, opens the one View Changes window on that skill. It verifies the pinned commit and tree, then lists every file the update would change, with its added and removed lines, and shows each as a read-only unified diff with invisible characters marked. View on GitHub opens the compare link. The window's Update hands the skill to the update list, the only place updates apply.
4. **Update** first confirms the pinned commit is still on the tracked branch or tag. An unchanged tip needs no history fetch; a moved tip needs complete history showing the pin as an ancestor, through any parent. If the pin is no longer on the branch, or the tracked name no longer exists, Pensieve refuses and asks for a re-check. If it cannot confirm the history, it installs nothing and says it couldn’t confirm the version. Incomplete history is never treated as a withdrawn version. This question runs before the library lock and any records refresh, so a refusal leaves files, the manifest and this Mac’s records untouched. Once confirmed, Update downloads the pin by id and verifies its commit and skill tree before installing it. An invalid saved pin asks for a re-check. A failed download or verification writes nothing of the update. Before downloading, Update can refresh this Mac’s records from the library’s existing files; that refresh stays even if the download fails.
5. If the canonical copy has local edits, that row requires explicit overwrite confirmation. A confirmed update atomically replaces the complete vendored directory, refreshes `InstalledOrigin`, and clears its local update flags. One failed row does not abort the rest.

History uses the same View Changes window for View Diff and View Edits. Opening a different comparison replaces the one shown, including for the same skill. A History comparison names its two sides and has no Update, View on GitHub or Re-check action. It remains open after leaving History. If this Mac’s copy changes, the window asks you to open the comparison again from History. Empty and limited previews describe the comparison without referring to an update or GitHub.

Pensieve never auto-installs skill updates. Scheduled work detects and reports them; applying third-party content is always a user action.

---

## Token Budget Validation

One skill-size budget applies to every platform. It defaults to **5,000 tokens** and is configurable in Settings › Platforms › Skill Size. The estimate counts the `SKILL.md` body without frontmatter: characters divided by 4. Warnings are advisory and never block a deploy.

| Status | Condition | UI |
|--------|-----------|-----|
| OK | ≤ 80% of budget | No indicator |
| Warning | > 80% through 100% of budget | Yellow triangle |
| Exceeded | > 100% of budget | Red triangle and text |

The Overview tab's Context cost card warns only for skills deployed on this Mac, user-wide or in a registered project, on any platform. It says “near the 5,000-token budget” or “over the 5,000-token budget”, using the configured number and locale. Undeployed skills show no warning. A budget of 0 or less turns budget warnings off.

A custom Claude Code budget carries over unless it is the old 2,500 default. Old Grok and Cursor budgets do not carry over. Once the user sets the shared budget, that value wins.

The card also checks known agent limits without a setting. Each check applies only when the skill is deployed to that agent on this Mac, user-wide or in a registered project. These warnings are advisory and never block a deploy. Disabling the budget leaves agent checks active.

| Agent | Warning condition | Severity |
|-------|-------------------|----------|
| Codex | Frontmatter `name` is over 64 characters; Codex skips the skill | Red |
| Claude Code | Frontmatter `description` plus `when_to_use` is over 1,536 characters; the listing cuts the description off | Yellow |
| Claude Code | Body estimate is over 5,000 tokens; compaction keeps only the first 5,000 | Yellow |
| Cursor | `alwaysApply` is true and the body estimate is over 500 tokens; the rule loads into every chat | Yellow |

A missing `when_to_use` counts as empty. Grok, OpenClaw, Hermes and Antigravity have no known-limit checks. The table in code records each source and its checked date.

The detail line shows one warning, in this order: Codex skips it, over the budget, Claude Code cuts the description, past the compaction cutoff, large always-on Cursor rule, near the budget. A budget warning suppresses the compaction line. The triangle follows the shown warning's severity, and the value stays the token count. A tooltip lists every applicable warning in that order, including compaction and the budget. With no warning, the card has no tooltip. VoiceOver reads the shown line.

---

## Skill Scopes

| Scope | Deployed to | Active in |
|-------|------------|-----------|
| **User** (`scope = "user"`) | User-level paths (`~/.claude/skills/`, `~/.cursor/rules/`) | Every project |
| **Project** (`scope = "project"`) | Project-level paths (`{project}/.claude/skills/`, etc.) | That project only |

Project assignment is app state (SwiftData), not file state. The canonical SKILL.md doesn't know which projects it's assigned to. This is intentional — project paths differ across machines.

**Project targeting.** A user registers project directories from the Projects list in the middle column. The Deployments tab orders This Mac, each other Mac with published state, then Projects, and the bulk sheet has a target picker for This Mac or any registered project. **Claude Code, Grok, Codex, and Cursor support project-scoped deploy** (they have a project-level skill path); OpenClaw, Hermes, and Antigravity are user-wide-only and are filtered out of the agent list while a project is the target. Each registered project also gets a stable cross-machine identity, either a normalized git remote or a committed `.pensieve-project` UUID marker when there is no remote, so the same project is recognized across machines even though its absolute path differs. Selecting a project in the Projects list opens its detail in the third column: path, identity status, category membership, and a snapshot of the skills that reach it — both deployed and assigned-but-not-yet-deployed.

A project folder is present when its saved path resolves to an existing directory, including through a link. The saved path must be absolute; a relative path is treated as missing. A missing path, a file, or a link to a missing target or a file is treated as missing. Project deploys create their agent folders only inside that directory. They never create the project folder or its ancestors, even if it disappears before the final write. User-wide deploys still create missing agent folders.

A direct deploy from the Deployments tab, bulk sheet or category reports the missing folder with the project's name. Other pairs continue, and the saved intent or category rule remains. The failed pair gets no new deploy record. Convergence retains ledger rows while a folder is missing and counts only pending deploys or removals as skipped. A folder that cannot be checked also keeps its rows; its pending work counts as failed. In-sync pairs produce no outcome. Missing and uncheckable project folders receive no filesystem writes.

When a folder is present but a desired artifact is absent, convergence deploys it again. For Claude Code, Grok and Codex, a link to the skill's exact store target counts as deployed. An owned broken or wrong-skill link is repaired. A foreign link, real file or folder produces an occupied-path error and stays unchanged. Cursor convergence requires the ownership mark. It upgrades byte-identical unmarked output once; another unmarked rule fails with the occupied-path error. A failed ownership check remains a failure, never proof that the artifact belongs to someone else.

A restored folder receives its pending deploys on the next converging run: launch, a sync that brings changes, or a user change that reconciles. Restoring a folder alone does not start a run. Turning off a project deploy while the folder is missing leaves its cleanup records for a later run. Removing the project registration has the missing-folder behavior described below.

Each folder admission check for convergence, direct project deploys and Add Project waits at most about two seconds. The bound applies per folder check, not per operation. A direct project deploy checks its root once before looking up or writing its artifact. Concurrent callers share the original check's deadline and answer; a check already past that deadline returns immediately with a cannot-check reason. Other projects continue through reconciliation.

Removal and status reads probe absolute artifact paths directly. A relative project path causes no removal, status or backfill file operations and reports not deployed. Path builders return the actual artifact path, so removal can still retire a legacy deploy-state record at its recorded relative path.

Add Project requires an existing directory. A path starting with `~/` expands to the home folder before checking and saving; input that remains relative is refused without a check and asks for `/` or `~/`. While checking the current path, its status line shows neutral checking text and Add is disabled. Return during that wait queues one Add: an admitted path adds the project and closes the sheet. Editing either field cancels the queued Add. The latest result replaces the checking text, and a refused path shows its reason on the same line. Correcting the path in the same sheet enables Add. Registration propagates identity errors and writes a new `.pensieve-project` marker without creating parents, so a folder deleted before the marker write stays absent and no project row is added.

**Machine targeting.** With This Mac as the target, the bulk deploy sheet adds a machine picker. It lists This Mac, machines with published state, and intent-only machines marked `unseen`. Selecting This Mac records synced intent and applies it locally for locally installed agents (intent for an agent this Mac lacks is recorded but not realized); selecting only remote machines records intent without creating a local artifact. Remove retracts intent for the selected machines and only removes locally when This Mac is selected. Project mode hides the machine picker, writes project-scoped intent addressed to This Mac, and immediately reconciles it into every registered checkout with that project identity. The manifest and local intent rows carry the direct project×machine intent, so another Mac can apply it when that project is registered there.

**All platforms rule.** Each Mac's card in the Deployments tab starts with an **All platforms** switch, even when that Mac has no detected agents. Turning it on first saves a per-platform request for every platform currently on in that card without one (deployed on This Mac, or reported deployed and not held off on another Mac), then writes the reserved `all-platforms` entry into `manifest/deploys/<machine-id>/<slug>.yaml` without bumping manifest schema v5. While the rule is on, the Mac deploys the skill to every installed platform and records `IntentAssignment` ownership for every success, every platform switch in that card reads on and disabled, and another Mac's project rows for those platforms read as inherited (`On for every project on <Mac>`). Turning the rule off deletes the rule entry and removes deployments owned only by the rule; on another Mac it records session-only retraction holds for platforms that Mac reports deployed without a per-platform request, never for the rule itself. Removing a single platform through the bulk sheet or CLI while the rule is on withdraws that platform's per-platform request, leaves the deployment in place, and touches no other platform.

**Platform refresh on sync.** Every successful sync cycle re-reads installed agents into `PlatformViewModel` using the same detection that writes `machines/<machine-id>.yaml`. When the detected set changes, Pensieve runs its request reconcilers on that cycle even if repository HEAD did not move, so a newly installed platform receives skills covered by the rule on the same sync that first reports it.

**Older Pensieve builds.** A build that does not recognize `all-platforms` treats it as an unknown platform name: it preserves the row across reads, publishes and renames, drops it when the skill is deleted, and deploys nothing for it. From an updated Mac, that Mac's card still shows the rule on, and its sync note reflects only whether any switch shown for that Mac differs from its last published report.

### Removing a project

Remove asks for confirmation with the project's name and the number of owned links and rules it will delete. Cancel changes nothing. Pensieve checks the count and folder state again before proceeding; a changed preview asks you to review removal again. Your other files and the project folder stay.

Project removal refuses while sync or another library operation holds `sync.lock`, with "Sync is running. Try again when it finishes." The refusal keeps the registration, requests, artifacts and manifest unchanged.

Removing a project affects only this Mac. Category membership stays shared, so other Macs keep their category deploys. After confirmation, Pensieve withdraws this Mac's project deployment requests that no other local registration uses. It saves and publishes that withdrawal before removing any links or rules. Cleanup covers owned category and direct deploys recorded in this Mac's assignments, deploy state or local deploy history. Pensieve does not scan the folder for marked rules. It deletes the registration and remaining assignment records last, after cleanup succeeds. Other Macs' direct deployment requests stay.

Another registration on this Mac with the same project identity keeps the shared direct requests. Another registration resolving to the same folder, including through a link, keeps all links, rules and deploy-state records there. That confirmation counts zero removals and explains why.

A cleanup, save or manifest update failure keeps the project registered and reports the error so you can retry. Requests may already be withdrawn even when no file was removed. Since the registration still belongs to its categories, ordinary convergence can restore removed category deploys until retry finishes. Another registration with the same identity can also keep direct requests live. Failed removals keep their cleanup records.

Registering the same project identity again restores its category deploys at the next convergence without editing the categories. A key that no Mac registers stays in its categories and deploys nowhere. Registering any checkout with the same identity lets you turn off its category membership. Its category skills redeploy at the next convergence before you can turn that membership off.

If the folder is already missing or cannot be checked, the confirmation names the folder. It promises that links and rules will be removed when the folder is back and can be checked only when local evidence will save waiting cleanup. A relative saved path or a missing folder without evidence promises no later cleanup. Pensieve gathers this Mac's assignment, deployment-state and historical evidence, including deployments without a state record or project identity key. It saves waiting removals before withdrawing requests or retiring records, then unregisters. A failed waiting-store save keeps the registration, requests, assignment rows and records. A failed removal that keeps the project registered withdraws the waiting entries that attempt created only if none of the project's deployment evidence was retired. Otherwise they stay. Either way, entries saved by earlier attempts stay. None of the kept entries waits for a retry. Once the folder is back and can be checked, later convergence handles them as the next paragraph describes, even while the project stays registered.

Later convergence applies the ownership and current-request rules above. A live skill deployed into a registered project also counts as requested through its current deployment-state record, including direct deploys without an identity key. When the folder is back, a waiting entry removes what Pensieve owns at its path, whichever checkout is there, unless a current request on this Mac holds that path. An entry whose path is held retires and leaves the path alone. So does an entry with nothing Pensieve owns at its path. A waiting removal that fails keeps its entry, and the next convergence tries it again. The daemon never reads or runs waiting removals.

If an available folder disappears after admission, an absent artifact lookup rechecks the folder. Removal fails and keeps the registration and records. Requests already withdrawn remain withdrawn for a retry.

---

## Categories

Categories let a user group registered projects and deploy a skill to a whole class of projects with one **standing rule**, kept in sync as the class changes — the management move no CLI does.

- **A category** (the Categories section's list → `CategoryDetailView` in the detail column) owns **member projects** and **assigned skills**, managed as toggles in one surface. A skill **assigned to a category** is *bound* to it: it deploys to **every** member project, and stays correct as the category changes.
- **Standing-rule semantics.** Add a project to the category → the category's assigned skills auto-deploy into it. Un-assign a skill, delete the category or remove a project from it → Pensieve removes the category's owned deploys from those project folders. Removing a project registration also cleans its owned direct deploys, subject to the shared-registration and missing-folder rules above. Install a new project-capable agent → the next reconcile fans the category's skills out to it.
- **Where it deploys.** A category assignment fans out to **all project-capable installed agents** — Claude Code, Grok, Cursor, and Codex ∩ installed; per-category agent selection is a future, additive refinement. The surface derives this list from `PlatformTarget.allCases`.
- **Keyed by stable identity.** A category stores membership by `Project.identityKey` and assignment by `Skill.directoryName` (the cross-machine **stable identities**), never local UUIDs, so a synced category resolves correctly on another machine. A project whose identity is still pending (no `identityKey`) is shown non-addable with a hint.
- **Resilient + idempotent.** Each change reconciles desired-vs-current at `(skill, project, agent)` granularity and surfaces a quiet result summary (failures called out the `BulkDeploySheet` way); one failing project/agent never aborts the rest, and a failed write retries on the next reconcile.
- **Names are unique on this Mac.** No two local categories share a name, ignoring case and surrounding spaces. Add Category and Rename show the clash under the name field and keep their button off; a rename that only changes its own name's case is allowed. A category of the same exact name from another Mac merges with the local one, and case-only variants that arrive by sync are kept as they are.
- **A refused save is undone.** A category change the manifest can't take (a newer Pensieve's store, a lock or write failure) is undone in the window, along with later queued edits that depend on it, and its deployments are reconciled back. One alert names each category and the reason. While the store can't be read, a category's Rename button and switches are off, with the reason as their tooltip.

---

## Resident Background Sync and Machines

Pensieve owns background sync in the main app. Launch at Login is optional. Closing the last window leaves the process running in the menu bar; Open Pensieve restores the main window and Quit ends the process.

Category edits and skill creation, deletion and metadata edits appear in the window immediately. Their manifest saves wait quietly for sync, Connect or another holder of `sync.lock`, then apply in order to the current disk state. Pulled changes survive, and a local edit wins on a field it changes. An edit whose target was removed by a pull is skipped and logged; the window shows the pulled state. Project registration saves immediately without writing the manifest.

After about five seconds, the sync status line says "Your change will save when sync finishes." It clears when the queue finishes. The sync line and its Resolve action remain available during the wait. Quit waits for a pending save. After a few seconds it asks "Pensieve is still saving a change. It's waiting for sync to finish. If you quit now, the change won't be saved." Wait dismisses the question; quit completes when saving finishes. Choosing Quit again reopens the question immediately. Quit Anyway ends the process without saving that pending manifest change.

Settings › Sync shows a token row for a connected HTTPS remote: “Token saved” with Replace…, or “No token saved” with Add… and “Sync over HTTPS needs an access token. Add one to keep syncing.” The sheet checks the new token before saving it and keeps the saved token after refusal or cancellation. After a successful save, sync runs once even with background sync off, unless a conflict is open. The conflict sheet’s Try again button uses the new token.

On a repository that permits anonymous reads, git does not present the token during this check. The next push tests the token and its write access.

HTTPS sign-in advice says the token is missing or refused and points to Settings › Sync. SSH sign-in advice asks the user to add their key with `ssh-add` in Terminal. Host-key verification failures instead say “Connect to github.com once with ssh in Terminal to check and accept its key, then sync again.” The message uses the remote’s host.

Pensieve supplies HTTPS credentials through its token helper. The shared git runner disables credential helpers for reads and writes, including sync, conflict resolution, the daemon, installs and History. Helpers cannot supply, store or erase a credential. Other askpass programs from git config or the environment cannot answer HTTP credential requests. A missing, empty or whitespace-only token leaves Pensieve's token helper disabled. The Connect model refuses a blank HTTPS token before git or credential storage runs.

Pensieve's token helper answers only git's prompts for the remote's own host over HTTPS. A rewrite, extra URL or proxy elsewhere never receives Pensieve's token. A redirect to another host also gets no token, matching git's host-scoped credential helpers. Connect normalizes `www.github.com` to `github.com` to avoid that redirect. Credentials the user configured themselves can still go wherever git sends them.

Credentials the user configures for git or curl remain available over HTTPS, even with a nonblank Pensieve token. Examples include `.netrc`, `http.extraHeader`, URL rewrites containing credentials, cookies and client certificates. Any of these sources can authenticate before or instead of Pensieve's token.

Connect checks the URL the user enters, and Pensieve checks again before each sync. Git applies rewrites from the user's own config, and Pensieve does not check every rewritten address. Those checks do not cover `pushInsteadOf`, `remote.origin.pushurl`, extra origin URLs or rewritten addresses used by Connect, installs, update checks, History fetches and token checks. Git config can change the destination host as well as the transport, including plain `http://`.

SSH can use the agent, on-disk identity files and `~/.ssh/config`. A passphrase-protected key must be loaded in the agent, or have its passphrase saved in the macOS Keychain through `UseKeychain`. A Finder launch has no TTY; retained `SSH_ASKPASS` runs only when `DISPLAY` is set or `SSH_ASKPASS_REQUIRE=force`, so a passphrase prompt is not guaranteed. The runner strips inherited `GIT_SSH_COMMAND`, but git config's `core.sshCommand` can still select a different SSH command.

Connect and Disconnect keep the window usable and show a spinner in their buttons. Connect can be cancelled while it checks the repository and remote. Cancel stops that read and leaves the store, git config and saved token unchanged. A failed check also keeps the saved token. Once Connect starts writing, Cancel stays disabled until it finishes. Disconnect finishes once started. Quit waits for these steps; after a few seconds it offers Wait and Quit Anyway with "Pensieve is still finishing a sync step. If you quit now, it stops partway." Wait keeps quit pending, and choosing Quit again reopens the question. When a save and a sync step are both pending, one question names both. While a question is shown, its text follows the pending work: a step that finishes drops out, and one that starts is named before Quit Anyway can stop it. If Connect adopts a branch other than the remote's default, because Pensieve can't use that default, the finished sheet names the branch it used and stays open until Done, Return or Escape.

Pensieve creates an empty manifest scaffold at launch, before sync is configured. The first Mac with local skills initializes an empty remote and pushes its store. A fresh additional Mac should connect before importing or creating skills: Connect adopts the launch-created store in place — fetching the existing remote, materializing the tree, and rebuilding the local index — when the store is provably safe to adopt. Safe means no local branch, every synced model family empty, and a disk shape that is either the virgin scaffold (stray `.DS_Store` entries and a `.git` left by an interrupted attempt are tolerated) or a partial tree fetched by Pensieve's own interrupted adoption, recognized by the matching origin plus the remote-tracking ref that fetch created — never local-only content of the user's. A branch-less repository that fits neither shape gets an explicit error with nothing on disk or in the index mutated. Everything else keeps its ordinary connect path: stores with a local branch re-point their remote, first Macs with local skills initialize and push, and a plain target with no repository and no skills still clones.

The scheduler requests sync at process launch, every 15 minutes, after wake, and 30 seconds after a synced-state change. It waits until both coordinator bootstrap and launch ingestion are ready, allows one cycle at a time, and folds overlapping triggers into one follow-up. Scheduled work is skipped when background sync is off, no remote is configured, the store has no branch yet, git is known to be unusable on this Mac, or a conflict needs attention. Sync Now remains available as a manual request, except while a conflict waits: then it's refused from every entry point until the conflict is resolved.

Sync carries each skill's files byte for byte, including files the skill's own `.gitignore` hides. It leaves out `.env` and `.env.*` files (except `.env.example`, `.env.sample` and `.env.template`), `node_modules`, `.env` and `.venv` folders, and `.DS_Store`. If an incoming file would land on one of those local files, sync pauses and names it until it's moved.

Each cycle pulls and pushes from a fresh SwiftData context off the main actor. Before snapshotting, the engine-owned lock runs an ingest preflight so a CLI fast-forward cannot be overwritten by stale app state. The same hook publishes this machine's state. Successful cycles self-heal deploy artifacts; cycles that ingest a new HEAD also re-run category and machine-intent reconciliation locally.

If Pensieve cannot save pulled changes into this Mac's library, cannot read its local skills, categories or deploy intents, or cannot list skill folders, sync stops before pushing. It says "Sync stopped because Pensieve couldn't update this Mac's library from the synced changes. It will try again on the next sync." The next attempt rebuilds from the pulled files before writing the manifest, preserving the other Mac's category additions and deletions.

Conflict resolution and Connect show the same reason when their rebuild cannot complete. A conflict retry rebuilds before writing, and the first sync after Connect also rebuilds, even when HEAD has not changed. A launch with an incomplete rebuild still finishes, and skips the one-time store migration until a later complete launch. On a library with no sync remote, the next sync cycle retries the rebuild without reporting a sync error.

If ingestion is pending, import and deploy-intent changes rebuild before applying their edit. They keep the imported skill or intent change without replacing the other Mac's categories with stale window state.

If that rebuild can't finish, import and intent-backed deployment ask the user to try again; a library they can't read keeps its own explanation. Intent-backed deployment checks for removed selections on each attempt and asks for a new selection before changing intents or deploying. Project removal retries pending ingestion before preparing cleanup, even without a sync remote. It refuses if that rebuild still fails. Healthy conflict preparation still publishes saved window edits.

Direct deployment to a local project without a shared identity writes no manifest and runs no preflight. A queued save waits instead of writing the window while a rebuild is pending. Rebuilds keep queued edits. After a failed rebuild, its unsaved partial changes stay in the window; Pensieve does not roll them back.

Saving a category or skill edit over a damaged synced library leaves the file untouched and keeps the edit on this Mac. The alert says "The synced library file is damaged" and offers "Replace with This Mac's Library…". The sidebar says "Library file damaged" and shows "Repair…" under the pointer. Both open the same confirmation, explaining that replacing the file loses changes from other Macs that this Mac has not read. Cancel leaves disk unchanged.

Confirmed replacement waits for sync, rechecks the file, and writes this Mac's library only if the damaged file has not changed. A failed replacement preserves the file and offers repair again. A readable file pulled from another Mac also resumes waiting saves. Missing files are recreated from the window only when no rebuild is pending. Rebuilds retain queued category and skill edits; a failed queue rebuild is reported and makes the next import or deploy change rebuild before writing. Unrelated unsaved window changes survive that failure.

Sync can pull a repaired library file when this Mac's damaged manifest is already committed, the worktree is clean, and the remote can fast-forward from this Mac's HEAD. Uncommitted damage, other local changes, diverged history, a failed fetch or a protected-file collision keep the repair offer and waiting edits. If the pulled manifest is still damaged, sync stops with the same damage message. A readable pull resumes waiting saves and closes an open repair confirmation.

Each installation has a canonical UUID in app support. Its single-writer `machines/<id>.yaml` snapshot reports the machine name, app version, snapshot update time, detected agents, stable project identities, and realized user/project deploys. The snapshot is republished only when its content changes, with content compared across parsed known fields while ignoring the timestamp. An absent or unreadable snapshot takes the rewrite arm for self-heal; if publication fails, sync continues and reports a warning. Healthy sync cycles still pull and push; only the commit is content-gated, so an idle sync cycle creates no commit. The read-only Machines section appears in the sidebar when sync is configured or machine files exist; its machines are listed in the middle column. Selecting a machine shows when its known state was last updated, app version, agents, local-project overlap, remote-only projects, and realized deploys. Remote project state never registers a project locally.

---

## Command line

The app bundles `pensieve` in `Contents/Helpers`. The Homebrew cask links that binary
onto PATH. It accepts `skill list` (`skill ls`, `skills`), `skill show <slug> [--content]`,
`agent list`, `machine list`, `project list`, `deployment list` (`deployed`), `status`,
`log [--lines <n>]`, `commands`, `completion <bash|zsh|fish>` and `version` (`--version`).
A bare noun shows help. Commands require their full names.

`deploy`, `undeploy`, `sync`, `install`, `skill outdated`, `skill update`, `skill delete`,
`project add` and `project remove` use the app’s library and deployment services.
Writes that change the library, deployments or projects support `--dry-run`.
Install, update, delete and project removal ask for confirmation; off a terminal
those commands require `--yes`. Without it they change nothing and exit 5 with
`confirmation_required`, the plan, its `confirmationToken` and the exact rerun.
With `--yes`, `--confirm-plan <token>` applies only that plan.

`doctor` checks the reachable app and its identity, socket, command entries on PATH,
git availability and the seven agents’ folders. It reports each check with a hint,
returns JSON with `--json`, and exits 1 if a check fails. It does not launch the app.

Library reads query the running app through its per-user, bundle-specific socket.
The client refuses a different app path or protocol before sending a command.
The CLI starts its containing app in the background when needed. If it cannot
reach that app, it exits 3. Status, log and deployments share the daemon's disk
readers and work without the app; absent or unreadable state exits 2.
`skill show` omits content unless `--content` is explicit.

`--json` prints one schema-1 envelope on stdout, with `ok`, success `data` and
`changed`, or `error.code`, `error.message`, `error.hint` and `error.retryable`.
Agent IDs are `claude`, `grok`, `cursor`, `codex`, `openclaw`, `hermes` and `antigravity` (with alias `agy`).
`commands --json` and `<command> --help --json` describe accepted input.
Usage errors exit 64; a missing skill, agent, project or machine exits 4; a choice that
needs a person (a confirmation, a slug collision, an ambiguous name, an unsaved draft
or a sync conflict) exits 5; an interrupted command exits 130; the last failed sync exits 1.
Piped human output has no color, prompts or truncation. `NO_COLOR`, `--no-input`
and `PENSIEVE_NO_INPUT=1` are accepted. `--app-support <directory>` selects alternate
recorded state and an endpoint in that directory.

## UI Model

### Three-Panel Layout (NavigationSplitView)

```
┌──────────┬────────────────────────────────┬───────────────────────────────────┐
│ Sidebar  │ Skills                 [≡] [⋯] │ [+ ▾]                [⋯] [Search] │
│          │ 4 skills                       │                                   │
│ Skills   │ basecamp              ⓖ 9/5/26 │ basecamp                          │
│ Projects │ Claude Code, Codex · This Mac  │ ⑂ 37signals/basecamp · main       │
│ Categori…│ Interact with Basecamp via the…│ Interact with Basecamp via the…   │
│ Tags     │ skill-b                        │ typescript  code-quality          │
│ Machines │                                │ Overview Deployments Content Hi…  │
│          │                                │ ───────────────────────────────── │
│          │                                │ [Context cost] [Bundle] [Deployed]│
│          │                                │ Source                            │
│          │                                │   Repository   37signals/basecamp │
│          │                                │   Local path   ~/.pensieve/skills…│
│          │                                │ Contents                          │
│          │                                │   SKILL.md      ▇▇▇▇▇▇▇▇  412 tok │
└──────────┴────────────────────────────────┴───────────────────────────────────┘
```

**Sidebar:** An AppKit source list (`NSOutlineView`, `.sourceList` style, hosted in SwiftUI), so selection, row height, icon size, and text size are the system's and follow System Settings › Appearance › Sidebar icon size, with each row showing its monochrome symbol and title. Five section rows — Skills, Projects, Categories, Tags, and Machines (the Machines row appears only when sync is configured or a machine has reported). Selecting a section fills the middle column with that section's entries; selecting an entry fills the detail column. Search sits at the toolbar's trailing edge, over the detail column, and filters the middle column's list by name (the Skills list also matches description and tags). A tag is an entity: its detail view lists the skills carrying it, and clicking one reveals it in Skills; the Skills Filter menu can also narrow the list to skills carrying chosen tags. The middle column's toolbar holds Filter (Skills) and View options; adding lives in the detail toolbar's leading + control, which serves Skills, Projects and Categories and is absent for Tags and Machines; rename and remove stay in row context menus. Removing a project asks first and cleans its locally recorded owned links and rules under the rules above. It never deletes the directory.

**Skill List:** Each row follows Mail's anatomy: a bold name; at the trailing edge, from left to right, the conflict triangle or update-available glyph (conflict first, with no GitHub origin mark), the date (shown only under Date Created or Date Updated), and a fixed-order row of monochrome agent marks; the description on line 2; and, when another Mac has reported or this Mac's deploy state is unreadable, a third line below it. Every row shares one agent roster in platform order (Claude Code, Codex, Grok, Antigravity, Cursor, OpenClaw, Hermes): the agents detected on this Mac plus known agents reported by other Macs. A deployment counts for the marks, the Macs line, and the Deployed filter only when its agent is in that roster; a skill deployed only to an agent outside the roster reads as not deployed in the list and filter and stays visible in the Deployments tab. Each agent keeps a fixed 14 by 14 pt slot (3 pt apart): a slot draws that agent's monochrome mark when the skill is deployed to it on this Mac (user-wide or in a project, with or without a shared identity) or in another Mac's last report, and a small centered dot otherwise. Pointing anywhere in a slot shows a tip naming that agent (`<Agent>` or `Not on <Agent>`), while VoiceOver reads the strip as one element with the summary sentence. For another Mac, the row and filter read what that Mac last reported, which excludes deployments to projects without a shared identity; this Mac's own report in `machines/` is ignored. When another Mac has reported (and this Mac's machine ID is known), line 3 names the Macs that have the skill ("This Mac" first, then other Macs' sanitized names A to Z) or reads "Not deployed"; when names exceed the row width, the line ends after the last whole name that fits with "+ N more", or shows the count alone ("3 Macs") so no name is cut. When this Mac's deploy ledger cannot be read, every row draws no marks, names no Mac, and shows "Deploy state unavailable" on line 3 (even with one Mac). The two-line title reads "No skills", "4 skills", or "2 of 4 skills" when narrowed. The Filter menu groups Deployed on This Mac (or Deployed on Any Mac when another Mac has reported), Source, Tags, and Categories; choices within Tags and Categories match any selected value, while groups combine with AND. The Deployments tab reads the filesystem and stays the truth where it disagrees with recorded state. Launch backfill rediscovers user-wide symlinks by scanning, and everything else only from persisted deployment history. An unreadable ledger disables the Deployed group and leaves it inert. Changes made by the `pensieve-daemon` CLI appear after the next in-app deploy or remove, launch, or successful sync; a cycle that ends conflicted, locked, remote-less, or failed refreshes nothing. The filter is per window and is not remembered. The View menu controls Show Deployments (hiding the marks and line 3 together) and Show Description (hiding line 2) for Skills, plus Sort By (default Name A to Z), and optional lines for the other sections. Projects, Categories, Tags, and Machines share the same row anatomy with section-specific facts.

**Tags:** Tags are edited as tokens in the skill detail's metadata area through an
`NSTokenField`-backed field, with completion suggestions from tags already in use. Pensieve
stores them in the manifest overlay as its own metadata and never changes `SKILL.md` to save them.
Folder and machine imports seed tags from source `SKILL.md` frontmatter.

**Detail:** One header — the skill's name, where it came from (repository and tracked ref for a GitHub skill), its description with a `more` link past two lines, its tags, and any status — over four tabs: Overview, Deployments, Content, and History. Overview shows what the skill costs to load, what its folder holds, and how many installed agents have it on this Mac, then its source (repository, tracked ref, local path, and dates) and its files with a token bar each. Deployments is laid out like System Settings: This Mac, each other Mac with published state, then Projects. Each Mac's card starts with an `All platforms` switch above its detected agents; while it is on, every agent row in that card is on and disabled, and another Mac's project rows read as inherited. On another Mac's card, `Changes apply the next time it syncs.` sits at the leading edge of the first row only while any shown switch for that Mac (whole-Mac rows and non-inherited project rows) differs from what that Mac last reported, and never on This Mac. Projects combines registered projects with those the other Macs publish, each opening to the project-capable agents. A whole-Mac deploy reads on and disabled under that Mac's projects with the reason. A published deploy with no standing intent reads on and disabled with `Turned on from <Mac>`. Remote switches write intent for that Mac and take effect when it next syncs; Add Project sits at the bottom. Content shows the rendered file or its source, with a pulldown over the bundle's text files. Rendered shows `SKILL.md`'s frontmatter as a two-column table of keys and values above the body, in file order, drawing nested mappings and lists as small tables when they fit and falling back to YAML text when they don't. Values show as literal text with invisible characters marked, and a header that fails the checked loader or the trusted split shows no table. SKILL.md's source is the editor, which colors the frontmatter as YAML, and Revert and Save appear in the file row while something is unsaved (File › Save, `Cmd+S`, saves too). Leaving an unsaved edit by any route — another tab, another file, the rendered view, another skill or section, the window closed, quit, Skill Updates, or the file changing on disk — asks first with the standard Save / Don't Save / Cancel sheet, which names the skill; Delete asks its own confirmation and names an unsaved edit. History lists the versions saved in the sync repo, newest first, with View Diff and Restore This Version…, which confirms before writing. View Diff compares the selected version’s SKILL.md body with the current body, excluding frontmatter. View Edits compares complete files against the installed baseline, including frontmatter. A confirmed Restore that another read, closing History or choosing another skill interrupts writes nothing and says why. For a skill installed from GitHub, History shows the origin repository's commits to that skill instead (hash, date, author, subject, files and lines changed, newest first), marks the installed version and any newer one as available, shows local edits to the installed files as a row (with per-file counts and View Edits when the installed baseline is available, or "This copy has local edits" when it isn't), and offers View Diff and Update to This (which opens Skill Updates). The read runs on demand over git through the install path's remote and credential and keeps no clone. After the first successful read, Pensieve keeps the parsed rows on disk and shows them right away on later visits and launches. It checks the upstream head once per skill per launch and refreshes only when that head moved or the user asks. Existing rows stay visible with a small status while a refresh or wider read runs; if a refresh fails, they remain with Try Again. With no kept rows, the tab shows the original loading or failure row. The detail toolbar reads +, More (Reveal in Finder, View on GitHub, Copy Local Path, Check for Updates, Deploy…, Rename…, Delete Skill), then Search; an unlinked skill's More menu offers Connect to Repository… for adoption.

Rename… in More and File › Rename Skill… move the skill's folder and update its name, deployments, categories and synced deploy requests. Confirming Rename with both the name and the folder unchanged writes nothing. Rename asks about unsaved edits first and refuses a taken folder, a folder name without a letter or digit, a folder name over 64 bytes, or a busy sync. As with Create, the name keeps its capitalization and spaces while the folder uses its slug.

Other Macs apply the renamed deployment requests after syncing. Their old recorded paths follow the cleanup rules above: dangling links and marked rules go, while live links and unmarked rules stay; unavailable projects wait on history until a later launch or sync that brings changes. On other Macs, a deployment made without a synced request, including a direct deployment to a project without a shared identity, follows that cleanup but is not recreated under the new name. When cleanup removes one from a registered project without an admitted shared identity, the main-window message above names its old folder and project so you can deploy it again.

### Keyboard Shortcuts

App-wide shortcuts live in the menu bar's command groups, never only on a toolbar item.

| Shortcut | Action |
|----------|--------|
| Cmd+N | New skill (File menu; replaces the standard New group, so there is no New Window — Pensieve is a single-window app) |
| Cmd+Shift+I | Import from Folder… (File menu). Opens a directory chooser; a skill folder or a folder of skills; also in the + menu |
| Cmd+S | Save (File menu). Writes the edited skill; enabled only while something is unsaved |
| Cmd+Delete | Delete Skill (File menu). Asks first; also in the More menu and the list's context menu |
| Cmd+, | Settings |

Add Skill from GitHub…, Check All Skills for Updates, Export SKILL.md…, Rename Skill…, and Check for Updates… are menu items without shortcuts. Sheets use Return/Escape as their default and cancel actions.

### Settings

**General tab:**
- Skills directory path (default `~/.pensieve/skills/`) with Reset
- Machine display name
- Launch at login and Receive beta updates toggles
- **Skill Updates:** Off, Daily, or Weekly (default Weekly) schedules detection on launch/foreground. Check Now runs against every installed skill immediately, even when the schedule is Off; File › Check All Skills for Updates does the same. Detection never applies an update.
- **Command Line:** Install… / Repair… / Uninstall… for `/usr/local/bin/pensieve`, and Add to Library / Update / Replace… for the bundled `pensieve` skill (detailed below).

The Command Line section sits below Skill Updates. Install… links this app’s
command into `/usr/local/bin/pensieve` after an administrator prompt, creating
`/usr/local/bin` if needed. It refuses foreign files and links, and checks the
parent folders before asking for permission. The authorized operation rechecks
the destination before changing it. Uninstall… removes only the inspected
Pensieve link. Cancelling the prompt leaves it alone.

Settings recognizes Homebrew’s installed link and offers no second install.
A launch repairs a link into a removed app when ordinary permissions allow it.
Otherwise Settings shows the broken link and offers Repair…, which asks for
administrator permission and replaces only that dangling Pensieve link.

Add to Library imports the bundled `pensieve` skill. It deploys from the library
like any other skill. When the bundle changes, Update replaces an unedited copy;
Replace… asks before discarding saved edits. An unsaved editor draft must be
saved or discarded first.

**Sync tab:**
- **Remote:** configured repository (or status/configuration error); an HTTPS token row (`Token saved` with Replace… or `No token saved` with Add…), shown only for a connected HTTPS remote; an outstanding sync failure reason when present; and Connect… or Disconnect… when the repository's configuration is readable (neither button shows if it can't be read, and Disconnect… is disabled while conflicts are unresolved or a sync is running).
- **Behavior:** Background sync toggle.

**Platforms tab:**
- One skill-size budget, default 5,000 tokens, for the `SKILL.md` body. Overview warnings apply only to local deployments and never block a deploy.
- Read-only Platform Paths for detected agents among Claude Code, Grok, and Cursor (the section is hidden when none of those three are installed on this Mac).

**GitHub tab:**
- Fine-grained personal access token for private skill repositories
- The token needs Contents read-only access to each repository it installs from
- Save/Remove controls report presence without reading the secret back into the UI
- Stored in the `github.com#install` Keychain namespace, separate from the sync credential

---

## Deploy Records

Each deploy/remove action is tracked in SwiftData:

| Field | Description |
|-------|-------------|
| `skillID` | Which skill was deployed |
| `platform` | Target platform |
| `targetPath` | Where the symlink/file was created |
| `deployedAt` | Timestamp |
| `contentHash` | Hash of skill body at deploy time |
| `projectID` | Which project the deploy targeted, if project-scoped (optional) |

Used for freshness checking and deployment history. Removing a deploy keeps its `DeployRecord`; live connected-state comes from the filesystem, not record counts. There are two exceptions: Rename retires the records of artifacts it removed, and app convergence retires records whose skill UUID no longer exists once their artifact paths are settled. This happens on every Mac, including the Mac where Delete was clicked. Retiring history on the Mac where Delete was clicked does not itself change project files. Delete's saved waiting removals still follow their own retry policy. An unavailable registered project keeps its history until cleanup can check it.

---

## Error Handling

| Case | Behavior |
|----------|----------|
| Symlink target doesn't exist | Create parent directories first |
| Symlink already exists (stale) | Remove old, create new |
| Permission denied | Show error with full path |
| Cursor write fails | Show error with full path |
| `~/.claude/` doesn't exist | Skip gracefully during import |
| YAML frontmatter absent (it must open on the file's first line and close at a column-0 `---`), unparseable, or refused by the checked loader (a non-scalar key, an alias bomb) | Treat body as all-content; not admitted unless `name`+`description` are present |
| Skill name collision | Append `-2`, `-3` suffix |
| Deploy to Cursor via symlink | Reject with error — Cursor uses compiled output |
