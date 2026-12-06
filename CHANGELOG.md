# Changelog

All notable changes to Pensieve are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.15.1] - 2026-12-06

Updating from 0.14.0? This release also brings everything in the [0.15.0 release notes](https://github.com/jaredatch/pensieve/releases/tag/v0.15.0). If you sync more than one Mac, read the Scenarios warning there before you update.

### Fixed

- Running `pensieve skill delete` to remove a skill during a sync now leaves the skill and its deployments alone, says sync is running, and asks you to try again when it finishes, where before it deleted the skill and then said Pensieve couldn't be reached. Previews still answer during a sync, and if the sync lock can't be opened, the command refuses without touching anything.

## [0.15.0] - 2026-12-05

Pensieve is open source now, gets its own app icon and a `pensieve` command-line tool, lets you rename skills and inspect updates in a dedicated View Changes window, and retires Scenarios. Behind the scenes, there's also a huge wave of sync, import and reliability fixes.

### Added

- Rename a skill from More › Rename… or File › Rename Skill…. Pensieve moves its folder and updates deployments, categories and sync records together.
- The `pensieve` command can list, install, update, deploy and remove skills, manage projects, and sync through the app. Homebrew installs it automatically; other installs have an Install… button in Settings › General › Command Line. `pensieve doctor` checks the setup and gives hints for failed checks.
- Add the bundled `pensieve` skill from Settings to teach agents how to use the command. Updates preserve your edits unless you choose Replace….
- Pensieve is open source. The code lives at [github.com/jaredatch/pensieve](https://github.com/jaredatch/pensieve), and that's the place to report a bug or ask for something.
- Pensieve has its own app icon at last, and its own glyph in the menu bar in place of the stock brain symbol.
- Overview warns when a deployed skill's instructions are near or over one shared budget, set to 5,000 tokens by default.
- Overview also warns about known agent limits, like a name too long for Codex or an always-on Cursor rule that loads into every chat.
- About Pensieve now credits the open-source code Pensieve ships with and shows each project's license.
- View Changes gets its own window. Open it from a skill's update banner, a waiting row in the Updates sheet, or History's View Diff and View Edits. It shows changed files with line counts and inline diffs, marks invisible characters so nothing can hide, and gives a plain notice when a file can't be previewed (such as a binary or oversized file) or when the preview is incomplete so you can view the rest on GitHub. The file list starts closed for a single changed file and keeps your choice until another diff loads. Comparisons stay open when you leave History and tell you when your copy has changed since they were read.
- Edit a skill's whole `SKILL.md` in Content › Source now, frontmatter included. Before saving a changed header, Pensieve checks that it still reads as YAML, keeps a name and description, and leaves the skill's name intact. If not, nothing is written and the header says why.
- Source colors a skill's frontmatter as YAML.
- Content › Rendered shows a skill's frontmatter as a table of keys and values above the text, with plain text values and invisible characters marked. Nested metadata shows as small tables, with keys above values and lists across one row, while large, deeply nested or cramped entries keep their YAML text.

### Removed

- Scenarios are gone, along with their leftover data. On the Mac you update, the skills a scenario deployed stay where they are. If you use Pensieve on more than one Mac, update every Mac. Once an updated Mac syncs, a Mac still on 0.14 removes the skills its active scenario deployed, and updating it afterward won't bring them back. Deploy those skills again on that Mac.

### Changed

- Rendered skills look like GitHub's Markdown now, sized to fit the window, with unstriped tables, light code backgrounds, muted block quotes and code blocks that hide their scroll bars. A soft right-edge fade hints at hidden code in Content and in the version preview while resolving a sync conflict, narrowing as you scroll and vanishing when the last character is visible.
- Import, category headers, Platform Paths and delete questions now name only agents found on this Mac. The delete question also accurately describes removing Cursor rules deployed from this Mac.
- Settings › Platforms replaces the per-agent Token Budgets with one Skill Size budget, set to 5,000 tokens by default. If you had customized your Claude Code budget away from the old 2,500-token default, Pensieve carries it over; old Grok and Cursor budgets aren't carried over.
- Click Sync failed to see why and retry; Settings › Sync shows the error too. Sync failures now speak in plain sentences with what to do next, and when Pensieve can't undo an interrupted sync, the message can point you to `pensieve log` in Terminal (or the bundled helper's path). The sync log keeps git's output with credentials scrubbed and also records unexpected failures while resolving sync conflicts.
- History, View Changes and update checks for a GitHub skill now download only that skill's files, so large repositories load far faster. Closing or reopening View Changes also stops a download that's still running.
- A damaged synced library now keeps your edits waiting and offers an explicit repair. Choose Repair in the sidebar, then confirm replacing the damaged file with this Mac's library. A readable file pulled from another Mac also lets the waiting edits save.
- HTTPS sync ignores git credential helpers and other askpass programs. If you relied on one, add an access token in Settings › Sync. You can replace a refused or expired token there, even while a conflict is open.
- Pensieve's access token now goes only to your sync remote's own host over HTTPS. A remote that redirects somewhere else gets no token, so Connect turns `www.github.com` into `github.com`. If your sync remote already starts with `https://www.github.com/`, disconnect and connect again.
- The app is about half its old size, with crash symbols saved separately for troubleshooting.
- The Projects list now shows projects from your other Macs too.
- A GitHub link to a folder of skills now lists the skills inside it, just like a link to the whole repository.
- Local import now brings scripts, references, assets and nested folders along with each skill, keeping executable bits. It keeps `.env.example`, `.env.sample` and `.env.template` files, and skips secret environment files, virtualenvs, `node_modules`, other dot-entries, links and special files with notices grouped by reason. Files changed during import are left out; names that differ only by case fail that skill, and a lone `Skill.md` or `skill.md` imports as prepared `SKILL.md`. Contents of skipped folders don't count toward the 1,000-entry or 64 MiB limits, and skills over 64 folder levels deep fail individually while the rest continue.
- The Updates sheet is cleaner: one row per skill, with its old and new commit and a View Changes button. A skill you've edited locally gets a warning and a "Replace my local edits" checkbox, so Update leaves it alone until you check it. Once a skill updates, a green checkmark and "Updated" replace View Changes, the warning about replacing your edits clears, and Cancel becomes Close after the first successful update.
- If a project folder is missing or unreadable when you delete a skill or remove the project, Pensieve remembers the cleanup on this Mac. Once the folder is reachable, a later launch or sync that brings changes removes its links and rules unless a current project still requests them.
- Removing a project now affects only this Mac. It stays in its categories, so your other Macs keep their category deploys. Add the same project again and its category skills return at the next launch or sync that brings changes.
- History now shows the latest 10 commits for an installed skill and 10 saved versions for a skill you wrote before offering to show older ones.
- Pensieve now needs macOS 26 or later.
- Running `pensieve-daemon` with no command now shows its help instead of syncing; `pensieve-daemon run` still syncs.
- Empty lists, searches that find nothing, and a detail pane with nothing selected now take a cue from Mail: a large, quiet title ("No Skill Selected") in place of the big icon.
- Skill previews stay offline. An image a skill links from the web shows its alt text instead of loading, so opening a skill never pings someone else's server. Images in the skill's own folder, and images embedded in the file, still show.
- Import discovery skips a linked or special `SKILL.md` or Cursor rule, refuses one over 4 MiB, and tells you how many it skipped and why. The "kept as text" notice now lists each skill on its own line.
- A skill's Content tab drops the line under the file picker and gives the picker even space above and below.
- Frontmatter has to start on a skill's first line, the way your agents read it. Blank lines above the opening `---` mean Pensieve reads the whole file as text. Skills already in your library stay put either way.
- Two categories can't share a name on one Mac, even when the names differ only in capitals or spaces. Add Category and Rename say so under the name field and keep their button off until you pick another name.
- When Pensieve can't change your library, the buttons it turns off tell you why on hover. While it can't read the library, the empty Projects and Categories lists say so too, and a category's Rename button and switches stay off.

### Fixed

- View Changes now lets you review the commit Pensieve checked even after the author pushes another commit, instead of failing because the branch moved. If that commit is gone, it says so and offers Re-check.
- Update installs the commit you reviewed when it's still on the tracked branch or tag. If the author removed it from that history, Update refuses and asks you to Re-check. If Pensieve can't confirm the history, it says so and installs nothing.
- After a delete or rename syncs from another Mac, Pensieve removes old recorded project links and managed rules. Your rewritten rules and links to live skills stay; unavailable folders are retried at launch or after a sync that brings changes. After a rename on another Mac, the old link or managed rule for a skill you deployed on this Mac without a shared setting to keep it deployed is removed here under the same rules and isn't recreated under the new name. The first start after updating also clears leftover links and managed rules from earlier deletes and renames; if a rule was committed to a shared repository, git shows it as deleted.
- When that cleanup removes a deployment from a project Pensieve can't recognize on your other Macs, it shows an alert ("Pensieve removed deployments from this Mac") naming the old skill folder, the project, its path and the agents, and notes that you can deploy it again if you still want it there.
- When two Macs create a skill with the same folder name before syncing, Pensieve keeps your tags and scope in the window and asks you to rename the second skill. Renaming or deleting it leaves the other Mac's record alone, even after you quit and reopen Pensieve.
- Starting Pensieve no longer overwrites another Mac's skill details or drops pending deletion cleanup during startup migration when a local skill shares a folder name.
- A `pensieve` command refused while a save is pending now answers with `retryable: true` and a hint to wait a moment and run it again.
- Deleting a skill whose own create or rename is still waiting to save while the library file is damaged now tells you to repair the library first and delete the skill again afterward, instead of asking you to try again in a moment. `pensieve skill delete` answers `deletion_refused` with `retryable: false` and the hint to repair the library file in Pensieve before running the command again.
- Finder metadata in the synced library no longer triggers a false damage warning or blocks a repair from another Mac.
- Sync can pull a repaired library file from another Mac when the damage is already committed and this Mac has no pending file changes. Waiting edits then save, and the repair offer closes.
- When another tool commits to the library before Pensieve writes a queued edit, Pensieve retries the save instead of undoing the edit. If another tool commits at the moment Pensieve writes the edit, the edit is saved, the message says so, and Pensieve reads the library again before your next change.
- Installs and imports work when your library folder is a symbolic link, including a link to another volume.
- Saving to a library kept in a linked git worktree, or in a repository made with `--separate-git-dir`, no longer rereads the whole library first when nothing changed.
- Changes another tool leaves uncommitted in your library now show up after sync commits them, instead of being skipped by the next import, deploy change or save.
- If sync can't sign in while checking your other Macs for a fixed library file, the damage message now says how to fix the sign-in in Settings › Sync, so you don't replace the file when the problem is your access token.
- Connecting sync refuses a library whose `skills` folder is a link or isn't a folder, and names the folder, before changing anything.
- If saving a new project fails, Pensieve cleans up its new identity marker when it can. Retrying reuses any marker left behind, and simultaneous adds share one registration.
- Importing, deploying, installing or updating skills, removing a project and saving edits now keep category changes pulled by another process, even before the app's next sync.
- An interrupted conflict resolution preserves untracked files that block a later abort and explains how to move the folder before retrying. Conflicted parents and children must choose the same Mac.
- File/folder conflicts use the original filenames on both sides. Incompatible parent and child choices now explain the mismatch, and failed recovery keeps the original refusal visible.
- Sync protects excluded files created during preparation, even when there's nothing to commit. Skill saves preserve file permissions, and cleanup failures no longer block saves or sync.
- Temporary files left by an interrupted skill save or sync no longer enter the next sync. Sync also preserves folders placed at its control-file paths and refuses existing links there.
- Sync avoids duplicate staging work and unnecessary git commands, and leaves unchanged rule files alone. It rechecks excluded files immediately before pulling.
- Keeping This Mac during a sync conflict can now replace the other Mac's folder with your file or link when the folder holds only unchanged synced entries.
- If sync can't update this Mac's library, it now stops before pushing and retries from the pulled files, so stale local categories can't undo another Mac's additions or deletions. Import, deploy and project removal catch the library up first, and ask you to try again if they can't.
- Old sync settings can no longer hide new skills, a skill's `SKILL.md`, or Pensieve's own files. The next sync drops those settings and keeps the ones that stay inside a skill's folder. If a nested repository conflicts at a skill root, the sheet explains which version you can choose or names the path to resolve in git.
- Literal `*` and `&` in frontmatter now work in Source edits, the Rendered table, import and migration. Values like `allowed-tools: Bash(npm run *)` no longer get mistaken for YAML anchors or aliases.
- Import from Folder… and Add Skill from GitHub… now say "Found 1 Skill" when there's just one.
- A category change Pensieve couldn't save, say because another Mac with a newer Pensieve had written the library, used to stay in the window as if it had worked. It's undone now, and an alert names the category and the reason.
- When a git command fails, the sync log keeps git's own message, even when part of git's output isn't valid UTF-8.
- Reopening sync conflicts while they load now shows the ongoing load and its result.
- Connecting to a sync remote now tells you when Pensieve uses a fallback branch, and which branch it chose.
- Launch, Connect, resolving sync conflicts and skill history keep the window responsive while git runs. History shows progress while loading, comparing or restoring a version, and a delayed Restore leaves newer edits alone. A Restore that doesn't finish tells you why.
- If you quit while Pensieve is still saving a change or mid-sync, it waits for that work. After a few seconds, you can keep waiting or quit anyway, and the question keeps up as work finishes or starts.
- Category and tag edits made during a sync wait for it to finish, then save, and the window stays responsive in the meantime. If the wait runs past a few seconds, the sync footer says so.
- When a skill is deleted but the sync record can't be updated, the warning names that skill, even if you've deleted another one since.
- When a deleted skill's sync record hasn't finished saving, Pensieve remembers the cleanup across restarts and category renames so the old skill's categories and deployment requests don't come back on their own. Recreating the skill under the same name on this Mac still finishes that cleanup while keeping the new skill's tags and categories. If a different skill with that name arrives from another Mac, Pensieve leaves its categories and deployment requests alone.
- Deleting the selected skill no longer crashes Pensieve as the confirmation closes.
- Path checks now recognize filesystem separators beside combining marks, joiners, emoji modifiers, tag characters and names ending in Prepend characters. Sync refuses escaping links while existing accented skill names and decomposed link targets keep working.
- A connected store with no branch now says why it can't sync, instead of showing an old sync time. When git starts working again, sync catches up promptly; with background sync off, it retries your failed Sync Now once.
- Sync now keeps every file in a skill exactly as it is. Line endings, executable bits and files a skill's own `.gitignore` hides all come through unchanged. It still leaves out `.env` files (except `.env.example`, `.env.sample` and `.env.template`), `node_modules`, `.env` and `.venv` folders, and `.DS_Store`.
- If another Mac's change would land on top of one of those left-out files here, like your `.env`, sync pauses and names the file instead. Move it and sync picks up again.
- Resolving a sync conflict keeps the version you pick exactly, including binary files, executable bits and symbolic links. A version the sheet can't show as text says so, and one git can't read can't be picked by mistake.
- A nested repository committed by an older build no longer leaves a conflict you can't resolve. Choosing it stops syncing that path and leaves whatever is there on this Mac.
- Slow git operations no longer tie up the threads the app needs to stay responsive. Sync, update checks and upstream history can make progress independently.
- Short rendered skills now line up with the file row in Content and stay aligned to the left in History.
- Links in rendered skills now open web pages, jump to headings or select another skill file without showing a system error.
- History rows keep the same spacing when you make the window taller.
- History's line counts for your local edits now match what `git diff` reports.
- Deploying to a project whose folder is gone now reports the missing folder instead of recreating it. Your deployment choices stay saved and apply after the folder returns, on the next launch or sync that brings changes. Add Project also refuses missing folders.
- Folder checks when deploying, restoring saved deployments or adding a project stop waiting after about two seconds on an unresponsive network share. Saved deployments remain, and other projects continue.
- Add Project accepts `~` paths and explains why relative paths can't be used. Pressing Return while a folder is checking adds it when the check succeeds; editing either field cancels that request.
- Pensieve now leaves your own Cursor rules and skill links alone when deploying or removing a skill. Rules it writes carry a `# pensieve: managed` line so it can tell them apart. An out-of-date rule Pensieve wrote before this change now counts as yours, so delete it once and deploy again.
- Remove Project now asks first, then removes the skill links and rules Pensieve deployed there. Your files stay.
- Pensieve could freeze while running git on Macs with only a few cores. Several git commands at once could wait on each other forever. They don't anymore.
- A crafted `SKILL.md` could trick Pensieve into rewriting the wrong line of its frontmatter on import or upgrade. Pensieve now only rewrites a key when it and the YAML parser agree on exactly where that key starts, and double-checks the result. If anything looks off, the file stays as it was.
- Saving a skill with Windows line endings no longer shows up as a change made outside the app.
- If a skill's file changes on disk while you're editing it, Save asks before overwriting it, even when Pensieve hasn't noticed the change yet.
- When another app changes only a skill's frontmatter, its name and description in the list now update.

## [0.14.0] - 2026-09-30

This one's big. Five weeks of work went into it, and most of it is about the skill itself: it gets a real page with tabs, a History you can restore from, saving that waits for you, tags, and deployments that follow you to your other Macs.

**Heads up if you sync more than one Mac:** update all of them to 0.14.0 before you sync. This version moves your synced library to schema 5 so it can remember where each skill is deployed, and older versions refuse to open it.

### Added

- A skill now opens as one page: its name, where it came from, its description and tags up top, then four tabs. Overview shows what the skill costs to load, what's in its folder and where it's deployed. Content shows the file, rendered or as source.
- Deployments is laid out like System Settings. This Mac lists your agents with a switch each. Projects lists your registered projects with their own switches. Your other Macs show up too: flip a switch there and that Mac picks it up on its next sync.
- Where a skill is deployed is now remembered and synced. Rebuild a Mac and its deployments come back.
- History is a tab: every version saved in your sync repo, newest first. View Diff shows what changed, and Restore This Version… puts one back. For a skill you installed from GitHub, it also shows the original repository's commits, marks the one you have and flags anything newer. After the first visit it opens instantly, even after a relaunch.
- Tags. Add them right in a skill's header, with suggestions from tags you already use. They live in Pensieve's own records, so your `SKILL.md` stays untouched. Imported skills keep the tags in their frontmatter, and the Tags section has its own list and detail.
- Import from Folder… (`Cmd+Shift+I`, or the + menu). Pick one skill folder, or a folder full of them.
- File › Export SKILL.md… saves a copy anywhere you like. It's in the right-click menu too.
- Check Now (Settings › General) and File › Check All Skills for Updates check every installed skill in one go.
- Settings › Sync has a Disconnect… button. It unlinks your sync repository and forgets its token. Your skills, their history and your GitHub token stay put.
- The first-launch scan now finds skills in Codex's `~/.codex/skills` too.

### Changed

- Editing no longer saves as you type. Change something and Revert and Save show up above the editor, and `Cmd+S` works. Nothing reaches your agents until you save.
- Leave a skill with unsaved edits (switch skills, close the window, quit, delete it) and you get the familiar Save / Don't Save / Cancel sheet. If the file changes on disk while you're editing, say from a sync pull, Pensieve asks the same question instead of swapping your text out.
- The editor got a makeover in the spirit of MarkEdit: SF Mono with roomier lines, a highlight on the current line, headings that grow with their level, code on a soft gray pill, and long lines that wrap.
- Everything you can do to a skill lives in one More menu: Reveal in Finder, View on GitHub, Copy Local Path, Check for Updates, Deploy… and Delete Skill. Delete is in the File menu too (`Cmd+Delete`) and asks once.
- Importing keeps the whole `SKILL.md`, so `license:`, `allowed-tools:`, `metadata:` and your comments come along. If Pensieve can't safely read a skill's frontmatter, it adds a fresh name and description on top, keeps the rest below, and tells you which skill it was.
- The sidebar works like Finder's now and has six sections: Skills, Projects, Categories, Scenarios, Tags and Machines. It follows your Sidebar icon size setting, and sync status is one quiet line. Point at it and click to sync.
- The middle column borrows from Mail: tidy two- and three-line rows, a Filter menu, Sort By and View options.
- The + button is one menu: New Skill, Import from Folder…, Find Skills on This Mac… and Add Skill from GitHub…. `Cmd+N` still makes a skill right away, and you land on it.
- When updates are available, the notice sits above the Skills list and stays put while you scroll.
- Sync gets set up in Settings › Sync, which also holds the Background sync switch.
- Settings › GitHub shows a green check when your token is saved, with Replace… for a new one. Settings fills in your Mac's name, and Platforms shows Grok's budget and folder.
- Check for Updates shows that it's working. When GitHub can't be reached, it says so in plain words instead of printing git's error.
- Pensieve keeps to one main window. New windows open at 1280 × 850.

### Fixed

- No more "Apple could not verify Pensieve is free of malware" on a fresh install. The notarization ticket now travels inside the app, so Gatekeeper can check it offline. This only hit Homebrew installs or drags from the .dmg on a Mac that couldn't reach Apple at that moment. If 0.13.0 is stuck for you, run `xattr -dr com.apple.quarantine /Applications/Pensieve.app` once, or use Open Anyway in System Settings › Privacy & Security.
- A YAML file with a list or map as a key, like `? [x]`, no longer crashes Pensieve, and one built to blow up through aliases no longer hangs it. Either could arrive through sync or a GitHub install. A bad manifest now stops the sync before anything changes.
- When git itself is broken (the Xcode license isn't accepted, or the Command Line Tools are missing), Pensieve says so and gives you the Terminal command that fixes it. Sync stops before touching your library, and your skills don't all get marked with errors. Once git works again, the message clears on its own. You don't need to relaunch.
- Editing a skill installed from GitHub no longer drops the rest of its frontmatter.
- Sync no longer makes a project-only change every cycle when your Macs register different projects. Every Mac needs 0.14.0 for this one.
- Delete Skill actually deletes now, and it cleans up the links Pensieve made for your agents.
- If a newer version of Pensieve wrote your library, this one says so instead of greeting you with the welcome sheet.
- Undo can't roll a freshly opened skill back to blank anymore.
- Sync Now in the menu bar waits while a sync conflict needs your answer.
- GitHub installs accept `github.com/...` without the `https://`.
- Sheets fit the smallest window, and a few bits of wording are fixed ("Just now" instead of "in 0s", "Install 1 Skill").

### Removed

- The old background-sync launchd job. 0.12.0 and 0.13.0 only kept it around to switch it off.
- The toolbar's Link Claude Code button and `Cmd+L`. Deploy from the Deployments tab.

## [0.13.0] - 2026-08-26

### Fixed

- Sync no longer creates timestamp-only machine-state commits every cycle. The Machines view line now reads "Last updated": it tells you when Pensieve's known state for that machine last changed, not whether the Mac is online. Macs on older versions that publish machine state (that's 0.12.0) keep republishing every cycle until they update.

## [0.12.0] - 2026-08-20

### Added

- Pensieve now lives in your menu bar. It can launch at login and keeps running after you close the last window, so sync keeps working without you thinking about it.
- Background sync moved into the app: it syncs at launch, every 15 minutes, after your Mac wakes, and after synced changes land. Each cycle pulls, pushes, and reapplies your category, scenario, and machine deploy rules.
- A new MACHINES section shows every synced Mac: app version, detected agents, registered projects, and what's deployed there.
- Deploys can target machines. Pick one or more Macs for a user-wide deploy and each one applies it on its own next sync, for the agents it actually has installed.

### Changed

- The launchd sync job is retired; the app handles sync now. The bundled `pensieve-daemon` sticks around for SSH use: status, logs, deployed-state inspection, and an on-demand run.
- The synced manifest moves to schema 4 to carry machine deploy intent. Update every syncing Mac to 0.12.0 before creating your first machine-targeted deploy.

### Fixed

- Connecting a fresh Mac to your sync repo now works on the first try. (It used to trip over its own launch scaffold. It doesn't anymore.)

## [0.11.0] - 2026-08-14

### Added

- Grok is now a first-class agent. Pensieve spots it on your machine (config directory or CLI on PATH), deploys skills to it user-wide or per-project, and the import wizard picks up anything already living in `~/.grok/skills`. Same one-click flow as every other agent.

### Changed

- Deploy got more careful: if a real file or directory is already sitting at a deploy path, Pensieve now refuses and says so instead of overwriting it. Symlinks still get replaced or repaired like always.
- Scenarios are kinder to your other machines. If a synced scenario mentions an agent this build doesn't recognize, editing the scenario keeps that value instead of quietly deleting it.
- Multi-machine users: update every machine to 0.11.0 before assigning Grok to a scenario — older versions silently drop it on any scenario edit

## [0.10.0] - 2026-08-12

### Added

- Install skills from a GitHub repository URL, a skill directory, or a direct `SKILL.md` link. Pensieve finds skills in the usual repository layouts and copies the selected files byte for byte.
- Private GitHub repositories work with a fine-grained personal access token stored in Keychain and sent only to github.com.
- Tracked skills show their repository, branch, commit, and install date. Locally created skills can connect to a repository later.
- Pensieve checks tracked skills for upstream commits on a configurable schedule, shows diffs before updating, and supports individual or batch updates.
- Name collisions can be resolved by renaming the incoming skill or adopting the existing local skill.

### Changed

- Locally edited skills require explicit confirmation before an update can overwrite them. Batch updates skip those edits instead of clobbering them.
- The skill store upgrades to schema 3 on first launch. Older Pensieve versions refuse the upgraded store, so synced machines must be updated together.

## [0.9.1] - 2026-07-27

- Maintenance release for the initial signed and notarized distribution pipeline.

## [0.9.1-beta.1] - 2026-07-24

- Prerelease that verified Sparkle's beta channel without changing the stable Homebrew cask.

## [0.9.0] - 2026-07-24

- First signed, notarized, and publicly distributed Pensieve release.
