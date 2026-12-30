# Getting Started with Pensieve

If something feels broken or confusing, [open an issue](https://github.com/jaredatch/pensieve/issues) so we can improve it.

## What is Pensieve

Pensieve is a native macOS app that manages your AI skills (the `SKILL.md` instruction files that Claude Code, Grok, Codex, Cursor, and friends read) in one place. You keep a single library, deploy any skill to every agent on your machine with a click, and sync the whole library across your machines through a private git repo you own.

The problem it solves: every agent reads skills from its own directory (`~/.claude/skills/`, `~/.grok/skills/`, `~/.codex/skills/`, `~/.cursor/rules/`, ...). Install a skill once and it lands in exactly one of them. Run two agents and you install it twice; add a second machine and twice again. The pain scales with agents times machines. Pensieve collapses that to one library.

## How it works

One mental model covers everything:

**There is a single canonical store at `~/.pensieve/skills/`.** Each skill is a plain `SKILL.md` file (standard Agent Skills format: YAML `name` + `description` frontmatter, then markdown) in its own folder, plus a small manifest of bookkeeping (tags, categories, deploy rules) under `~/.pensieve/manifest/` and per-machine snapshots (including registered project identities) under `~/.pensieve/machines/`. The store is fully portable and self-describing: point any tool at it and the files make sense on their own.

Everything else derives from that store:

- **Agents get symlinks.** Deploying a skill to Claude Code, Grok, Codex, OpenClaw, Hermes, or Antigravity creates a symlink from that agent's directory into the canonical store. Edit the skill once and every agent sees the change instantly, because they're all reading the same file. Cursor is the one exception: it gets a compiled `.mdc` file, since that's the format it wants.
- **Machines sync the store, not the agent directories.** Cross-machine sync pushes `~/.pensieve/` through a private git repo you supply. Each machine pulls the store and re-fans-out to its own local agents. N agents times M machines becomes just M.

Your files stay plain markdown on your disk the entire time. There's no proprietary database holding your content (the app keeps a metadata index, but it's rebuilt from the files, never the other way around). Delete Pensieve tomorrow and every skill is still sitting in `~/.pensieve/skills/` as readable markdown.

## Install

The easy way, with Homebrew:

```sh
brew install --cask jaredatch/tap/pensieve
```

Or grab the DMG from [Releases](https://github.com/jaredatch/pensieve/releases): download, open, drag to Applications. Every build is Developer ID signed and notarized, and updates arrive automatically through Sparkle once you're running.

If you'd rather build from source (an Apple silicon Mac with Xcode 26):

```sh
brew install xcodegen
git clone https://github.com/jaredatch/pensieve.git && cd pensieve
script/generate.sh
open Pensieve.xcodeproj   # then press Run in Xcode
```

Or skip Xcode's UI entirely:

```sh
./script/build_and_run.sh
```

One heads-up: Pensieve is unsandboxed on purpose. It needs to write symlinks into `~/.claude`, `~/.codex`, and the rest, which the App Store sandbox doesn't allow.

## First 10 minutes

1. **Launch it.** On first run with an empty library, Pensieve opens an import wizard that scans for skills you already have: `~/.claude/skills/`, `~/.codex/skills/`, `~/.grok/skills/`, `~/.gemini/config/skills/`, and `~/.cursor/rules/`. Results are grouped by source, near-duplicates get flagged, everything is selected by default. Import what you want. Anything already symlinked into `~/.pensieve` is skipped as already managed. You can rerun the scan anytime from the + menu's Find Skills on This Mac…, and Import from Folder… (`Cmd+Shift+I`) imports a folder of your choosing instead. One exception: if Pensieve can't read the library (say, a newer version wrote it), it says so in the window and holds off on adding anything until you update.

   Local import brings scripts, references, assets and nested folders into the canonical store with their executable bits. Pensieve prepares `SKILL.md` while preserving its other frontmatter and text. Import keeps `.env.example`, `.env.sample` and `.env.template` files, including ones in subfolders. Other dot-entries (including `.git`, `.gitignore`, `.gitattributes` and secret `.env` files), `node_modules` folders, links inside the folder and special files are left out and grouped by reason in the done step, with each path listed. Files changed during import are left out too. Skipped folders are not walked, so their contents do not count toward the limits, even for a large dependency or virtualenv folder. You can choose a skill folder through a symlink. A folder over 1,000 entries, 64 MiB or 64 levels deep fails with one notice, and the other selected skills still import. Names that differ only by case also fail that skill so one file cannot replace another. A lone top-level `Skill.md` or `skill.md` is prepared as `SKILL.md`; multiple matching names fail as a case collision.

2. **Browse the library.** Three panels: a sidebar of sections (Skills, Projects, Categories, Tags — plus Machines once sync is in the picture), the middle column listing whatever section you picked, and detail. Search sits at the right end of the toolbar and filters the list you're in. The detail starts on **Overview**; the **Content** tab shows the rendered file, and its source toggle turns it into an editor (syntax highlighting, line numbers; `Cmd+S` or the Save button saves, Revert drops the edit — nothing reaches your agents until you save).

3. **Deploy a skill.** Select a skill and open its **Deployments** tab. Pensieve detects which agents you actually have installed and only shows those. Deploy to Claude Code, then verify it yourself:

   ```sh
   ls -la ~/.claude/skills/
   ```

   You'll see a symlink pointing into `~/.pensieve/skills/`. That's the whole trick. Remove the deploy in the app and the symlink goes away; the skill stays in your library.

4. **Register a project.** Open the Projects section and add a project directory with the toolbar's + button, or use Add Project at the bottom of a skill's Deployments tab. This is what enables project-scoped deploys (a skill that's active only inside that repo, via `{project}/.claude/skills/` and friends).

5. **Make a category.** Open the Categories section, create something like "Swift", and add a couple of registered projects to it. Now assigning a skill to that category deploys it to every project in the category, and keeps doing so as the category changes. More below.

## Feature tour

### The library and editor

By default, each skill row shows its name, a row of small marks and dots on the right for the agents you use (a mark where the skill is deployed, a dot where it isn't; point at a slot to see which agent it is), and its description below. When another Mac syncs with your library, the marks cover all of your Macs and a third line names the Macs that have the skill. Dates appear on the row only when you sort by date. You can hide the deployment marks and Macs line or the description from the toolbar's View Options menu, and filter by deployment status, source, tags, or categories from Filter.

A skill's detail is a header (name, where it came from, description, tags) over four tabs:

- **Overview:** what the skill costs to load, what its folder holds, and where it's deployed on this Mac.
- **Deployments:** This Mac, each other Mac with sync set up, and Projects. Each Mac's card starts with an **All platforms** switch (so a skill stays deployed to every agent installed there, including agents you install later), followed by a switch per agent.
- **Content:** switch between **Rendered** and **Source**. Rendered displays the skill's frontmatter in a table above the markdown. Source opens the full `SKILL.md` file — including syntax-highlighted YAML frontmatter — in a code editor. On save, Pensieve checks that the frontmatter parses and keeps a non-empty `name` and `description`; changing `name` in Source won't save (use Rename… instead). Nothing is saved until you press Save or `Cmd+S`, and leaving with unsaved changes asks first.
- **History:** for skills you wrote, the versions saved in your sync repo, newest first — **View Diff** opens the View Changes window to compare a version with your current copy, and **Restore This Version…** puts it back. For skills linked to GitHub, History shows upstream commits instead, with **View Diff**, **View Edits** for local changes, and **Update to This** on eligible rows (no Restore This Version…).

Edit a skill's tags right in the header, with suggestions from tags you already use. Pensieve keeps them in its own metadata and leaves `SKILL.md` alone. Use **Rename…** in the toolbar's More menu (or **File › Rename Skill…**) to rename a skill: in the usual case, Pensieve updates its name, folder and frontmatter and moves its deployments to the new name. There is a catch across Macs: when another Mac syncs a rename, a deployment made directly to a project with no shared identity is removed there rather than recreated, and Pensieve shows a notice naming the project so you can deploy it again. File › Export SKILL.md… saves a copy anywhere you like.

The rendered preview stays offline. Embedded images and images inside the skill's folder show normally; remote or unavailable images show their alt text instead.

If you edit a `SKILL.md` outside the app (terminal, vim, whatever), Pensieve's filesystem watcher notices and refreshes, with a small notice that the file changed outside the app. If you had unsaved edits, it asks before replacing them. Useful shortcuts: `Cmd+N` new skill, `Cmd+Shift+I` import from folder, `Cmd+S` save, `Cmd+Delete` delete, `Cmd+,` settings.

### Deploy targets and install detection

Seven agents ship today:

| Agent | Mechanism | User-wide location |
|---|---|---|
| Claude Code | symlink | `~/.claude/skills/{name}/` |
| Codex | symlink | `~/.codex/skills/{name}` |
| Grok | symlink | `~/.grok/skills/{name}/` |
| Antigravity | symlink | `~/.gemini/config/skills/{name}/` |
| Cursor | compiled `.mdc` | `~/.cursor/rules/{name}.mdc` |
| OpenClaw | symlink | `~/.openclaw/skills/{name}/` |
| Hermes | symlink | `~/.hermes/skills/pensieve/{name}/` |

Pensieve only offers agents it detects on your machine (config dir, app bundle, or CLI on `PATH`), and re-checks them on every successful sync so newly installed agents show up without restarting. Skills can be user-wide (active everywhere) or project-scoped; Claude Code, Codex, Grok, and Cursor support project-scoped deploys, while Antigravity, OpenClaw, and Hermes are user-wide only. Cursor skills carry a bit of per-skill config (description, globs, alwaysApply) that Pensieve compiles into the `.mdc` frontmatter.

### Projects and categories

A registered project gets a stable identity: its git remote, or a small committed `.pensieve-project` marker if it has no remote. That identity, not the path, is how the same project is recognized on your other machines.

A category is a standing rule. Assign a skill to a category and it deploys to every project in that category, across your installed project-capable agents, and stays correct as things change: add a project to the category and the skills fan out to it; un-assign a skill and its category-managed deploys are cleaned back off. This is the management move a stateless CLI can't do.

### Bulk operations

Multi-select skills and deploy or remove them across your agents in one pass. One failing item doesn't abort the rest; you get a summary of what succeeded and what didn't.

### Token counts and agent limits

The Overview tab shows the skill body's estimated token count: characters divided by 4, without frontmatter. One budget applies to every agent, defaulting to 5,000 tokens. Change it in Settings › Platforms › Skill Size.

Skills deployed on this Mac, user-wide or in a registered project, show a yellow warning past 80% and a red warning past 100%. Undeployed skills never warn. Set the budget to 0 or less to turn budget warnings off. Neither budget warnings nor agent warnings ever block a deploy.

Pensieve also checks four agent-specific limits whenever a skill is deployed to that agent on this Mac: Codex names over 64 characters, Claude Code descriptions over 1,536 characters (`description` plus `when_to_use`), Claude Code bodies over 5,000 tokens (the post-compaction cutoff), and Cursor always-on rules (`alwaysApply`) over 500 tokens. Point at the Context cost card to see every warning that applies. Agent-limit warnings don't follow the budget, so setting the budget to 0 leaves them on.

### Installing from GitHub

Choose Add Skill from GitHub… from the + menu and paste a repository, a skill folder, or a direct `SKILL.md` link. Pensieve finds the skills inside and remembers where each one came from. Private repos work once you've saved a personal access token in Settings › GitHub.

When updates are available, a notice sits above the Skills list — click it to open the **Skill Updates Available** sheet — and each affected skill shows an **Update available** banner above its tabs. Click **View Changes** from the banner or a row in the Updates sheet to inspect the changed files and inline diffs in the **View Changes** window (with **View on GitHub** for files or changes outside the preview). In the Updates sheet, pick the skills to update and click **Update**; if you have local edits to a skill, Pensieve warns you and skips it until you check **Replace my local edits**. Update checks run weekly by default (configurable in Settings › General), or on demand via **File › Check All Skills for Updates** or a skill's More menu. An installed skill's History also shows commits from its original repository and marks the version you installed.

### Sync setup

Sync runs through a git remote you own. Setup:

1. For your first Mac, create an **empty, private** repo on GitHub (or any git host). Private matters: your skills may encode how you work. Import or create your local skills, then connect the repo.
2. On each fresh additional Mac, dismiss the import wizard and connect that same repo before adding local skills. Pensieve creates a small empty scaffold on launch; Connect recognizes it, adopts it in place, and brings down your existing library on the first try. You do not need to delete `~/.pensieve` first.
3. For HTTPS, enter a personal access token in Pensieve. Pensieve stores it in the macOS Keychain and ignores credentials from git helpers or other askpass programs. A blank token is refused. Pensieve never writes the token into a command line or `.git/config`.

   Credentials you configure yourself for git or curl still apply over HTTPS, even with a nonblank Pensieve token. For example, `.netrc`, `http.extraHeader` or URL rewrites containing credentials can supply authentication. Any of these sources can authenticate before or instead of the saved token. See [Git remotes and credentials](../SECURITY.md#git-remotes-and-credentials) for the transport and credential boundaries.

   Pensieve's token helper answers only git's prompts for the remote's own host over HTTPS. A rewrite, extra URL or proxy elsewhere never receives Pensieve's token. Credentials you configured yourself can still go wherever git sends them.

   For SSH, use your agent or identity files from your SSH configuration. A key with a passphrase must be loaded in the agent, or have its passphrase saved in the macOS Keychain through `UseKeychain`. A Finder launch has no Terminal for a passphrase prompt.
4. Sync. `~/.pensieve` becomes a git working tree; Pensieve commits, pulls, and pushes it for you.

Settings › Sync shows **Token saved** or **No token saved** for a connected HTTPS repo. Use Add… or Replace… to open the access token sheet. Pensieve checks the new token with the remote before saving it. A refused token leaves your saved token unchanged. A successful save runs sync once, even with background sync off. If a conflict is open, use its Try again button after replacing the token.

On a repo anyone can read, the token check succeeds without presenting the token. The next push tests whether the token can write.

If sign-in fails, HTTPS advice points you to this token control. SSH advice asks you to run `ssh-add` in Terminal. If the host's key hasn't been accepted, it asks you to connect to that host once with `ssh` in Terminal to check and accept its key, then sync again.

To stop syncing, use Disconnect… in Settings › Sync. It removes the link to the repo and the token saved for it, and leaves your skills and their history alone.

Concurrent edits from two machines usually merge automatically (membership lists like category assignments union-merge). When both machines edit the same skill body, you get a conflict sheet: a diff of the two versions, and you pick a side. You will never be dropped into raw `<<<<<<<` markers. And since git is quietly keeping every revision, the History tab lets you look back and restore saved versions of skills you wrote (while GitHub-linked skills show upstream commits you can compare or update to).

If the synced library file is damaged, Pensieve holds your pending edits on this Mac instead of discarding them and shows **Library file damaged** in the sidebar. Pulling a readable copy from another Mac clears the warning and saves your waiting edits automatically; otherwise, click **Repair…** in the sidebar (or choose **Replace with This Mac's Library…** from the alert) and confirm replacing the damaged file with this Mac's library.

### Background sync

Sync runs inside the app itself. Pensieve can launch at login and stays in the menu bar after you close its last window, so it's always around to sync: at launch, every 15 minutes, after your Mac wakes, and after synced changes land. Each cycle pulls, pushes, and self-heals your deployed files; when a cycle brings in new changes, it also reapplies your category and machine deploy rules (symlinked agents see new content immediately anyway; stale Cursor `.mdc` files get recompiled). Pensieve compares the parsed fields it knows about and republishes a machine's readable snapshot only when its content actually changes. If the snapshot is missing or corrupt, Pensieve tries to repair it. That keeps idle Macs from stamping timestamp-only commits into the sync repo's history.

To check sync health, recent sync log lines or recorded deployments over SSH with the app closed, use `pensieve status`, `pensieve log` and `pensieve deployment list` (see [Use from a terminal](#use-from-a-terminal)). If you also need to pull while the app is closed, the app bundle ships `Pensieve.app/Contents/MacOS/pensieve-daemon`:

```sh
pensieve-daemon run        # fast-forward-only pull and reconcile
```

`pensieve-daemon run` skips when the working tree has local changes or has diverged. Running `pensieve-daemon` with no command shows usage and exits 64.

## Use from a terminal

The app includes `pensieve` at `/Applications/Pensieve.app/Contents/Helpers/pensieve`. Homebrew's cask links it onto your PATH. With other installations, choose Install… in Settings › General › Command Line to link it into `/usr/local/bin`, or use that full path. Commands that talk to the app start that app in the background when your user has a desktop session:

```sh
pensieve skill list
pensieve skill show review
pensieve agent list --json
pensieve machine list --json
pensieve project list --json
pensieve deploy review -a claude -g --dry-run
pensieve undeploy review -a claude -g --dry-run
pensieve install https://github.com/owner/repo --dry-run
pensieve skill update review --dry-run
pensieve skill delete review --dry-run
pensieve project add ~/code/app --dry-run
pensieve project remove app --dry-run
pensieve doctor
```

Two other commands act as soon as you run them and have no dry run. `skill outdated` checks each installed skill's source and records what it finds, and `sync` runs a sync:

```sh
pensieve skill outdated
pensieve sync
```

`skill show` returns metadata. Add `--content` to include the skill's text, which may contain instructions from its author. `skill ls` and `skills` also list the library.

`deploy`, `undeploy`, `install`, `skill update`, `skill delete`, `project add` and `project remove` accept `--dry-run` to preview changes without applying them (`sync` and `skill outdated` do not). `install`, `skill update`, `skill delete` and `project remove` also require confirmation: when Pensieve can prompt (stdin is a terminal, neither `--no-input` nor `PENSIEVE_NO_INPUT=1` is set, and no `--confirm-plan` token was passed), they ask `Apply this plan? [y/N]`. Otherwise — including in non-interactive scripts, with `--no-input` or `PENSIEVE_NO_INPUT=1`, or when a passed `--confirm-plan` token no longer matches the plan — they change nothing, exit 5 and print the rerun command with `--yes --confirm-plan <token>`. Passing `--yes` alone applies without prompting; passing `--confirm-plan <token>` with `--yes` applies only if the plan still matches that token.

`pensieve doctor` checks the socket, the app, `PATH`, `git` and agent folders without launching the app. Settings › General › Command Line also includes an **Add to Library** button for a `pensieve` skill that teaches agents how to use the command.

Over SSH, `pensieve status`, `pensieve log --lines 40` and `pensieve deployment list` read recorded state even while the app is closed. `deployed` also lists deployments. Missing or unreadable state exits 2. Without a desktop session, commands that talk to the app cannot start a closed app: they exit 3 and ask you to open it. If another copy answers, the command identifies that copy.

For scripts, pass `--json` to get one result with `schema`, `ok` and `data` or `error`. Errors include a stable `code`, a `hint` and `retryable`. Human output stays human when piped. `commands --json` describes accepted commands and flags; `skill show --help --json` describes one command. `completion bash`, `completion zsh` and `completion fish` generate shell completions, and `pensieve version` prints the app version.

## Multi-machine notes

- Point every machine at the **same** private remote. Each machine pulls the shared store and fans out to its own local agents.
- Absolute paths never sync, on purpose. Projects are matched by their stable identity (git remote or marker), so `~/code/foo` on the laptop and `~/dev/foo` on the desktop resolve to the same project. Projects registered on your other Macs also appear in the Projects list, though one you haven't registered locally simply doesn't fan out on this Mac.
- Each Mac's app version, detected agents, registered projects, and deployed skills appear in the Machines section, so you can check on any Mac from any other.
- You can deploy to your other Macs from this one. A skill's Deployments tab lists each of them with its projects, and the bulk deploy sheet can target machines too. Each Mac picks up the change on its own next sync, for the agents it actually has installed.
- **One real caveat, worth reading twice:** update Pensieve on *every* syncing Mac together. Some releases move the library to a newer format that older versions refuse to read, while other releases keep the same format — in that case, an older Mac can keep syncing and act on synced changes it no longer understands (such as removing deployments). Updating that Mac afterward won't restore what it removed; deploy those skills again on that Mac. Each Mac also records its Pensieve version in its machine snapshot, so expect one small sync commit per Mac after it updates.

## FAQ

**Is my data locked in?**
No. Skills are plain `SKILL.md` markdown files in `~/.pensieve/skills/`, in the standard Agent Skills format. The manifest is a handful of small YAML files. `cat` them, grep them, commit them, walk away with them.

**What does Pensieve write outside `~/.pensieve`?**
Only what you deploy: symlinks (or the compiled `.mdc` for Cursor) into the agent directories you chose, plus a small `.pensieve-project` marker if you register a project that has no git remote. App-internal state lives in `~/Library/Application Support/Pensieve`. If you choose Install… in Settings › General › Command Line, setup can create `/usr/local` and `/usr/local/bin` if they're missing and links `/usr/local/bin/pensieve`; afterwards, Settings can repair or remove that link, and Pensieve also tries once on startup to repair a broken link without a password prompt if folder permissions allow. See [Security](../SECURITY.md#what-pensieve-writes-and-where) for the full list.

**Does it phone home?**
Pensieve sends no telemetry or analytics and has no server. Sync uses git to reach the remote *you* configured. GitHub installs, upstream History, and skill-update checks also use git. Those checks run weekly by default, or when you ask. Sparkle checks for app updates on GitHub and downloads releases over HTTPS. Previewing a skill makes no network requests.

**What if I edit a `SKILL.md` in a terminal or another editor?**
Totally supported. The filesystem watcher picks up the change and refreshes the app, with an indicator that the file was modified externally. Since deployed symlinks point at the same file, every agent sees your edit immediately too.

**What happens if two machines edit the same skill?**
The next sync detects the conflict and shows a diff-and-pick sheet: both versions side by side, you choose. Nothing is silently overwritten, and for skills you wrote, version history has your back if you pick wrong.

**Can I use it with an agent you don't support?**
Not yet. Any agent that reads standard `SKILL.md` from a known directory is a natural fit, and letting you register a custom agent by name and path is on the backlog. For now it's the seven above.

**Why isn't it in the App Store?**
The sandbox. Pensieve writes symlinks into directories like `~/.claude` and `~/.cursor`, which the App Store sandbox doesn't allow. Builds are Developer ID signed and notarized instead, and ship through Releases and Homebrew.

**Do I need to know git to use sync?**
You need to be able to create a private repo and (for HTTPS) mint a token. That's it. Pensieve drives git itself and is specifically designed so you never see a raw merge conflict. It does use the git on your Mac, so if that's broken (the Xcode license hasn't been accepted, or the Command Line Tools are missing), Settings › Sync says so and gives you the Terminal command that fixes it.

**How do I uninstall or bail out?**
Delete `Pensieve.app`. Your skills remain in `~/.pensieve/skills/` as plain files, and any deployed symlinks keep working since their target still exists. If you want the agent directories cleaned too, remove the deploys in the app first, or delete the symlinks by hand. Nothing about your setup is held hostage.

**What macOS version do I need?**
macOS 26 or later.

**Where do I report bugs?**
[Open an issue](https://github.com/jaredatch/pensieve/issues) on the public repo. Notes on what confused you are as valuable as crashes.

## What's coming (not here yet)

- **Item taxonomy:** skills, agents, and rules as distinct types with their own deploy behavior.
- **Drift indicators:** surfacing when a project's copy of a skill diverges from the canonical one, with clear resolve actions.

Everything else you may have heard mentioned (marketplace aggregation, team libraries, an MCP server) is further out. What's in this build is what's described above.

If you run into a bug or something confusing, [open an issue](https://github.com/jaredatch/pensieve/issues) and say how.
