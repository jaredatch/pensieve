# Pensieve

Pensieve is a native Mac app for managing AI skills: the `SKILL.md` files that teach coding agents like Claude Code, Codex, Cursor and Grok how you work.

Every agent reads skills from its own folder (`~/.claude/skills/`, `~/.codex/skills/`, `~/.cursor/rules/`, and so on). Install a skill and it lands in one of them. Run two agents and you install it twice. Add a second Mac and you do it all again. Pensieve keeps one library of skills and deploys each one to every agent, in the form that agent expects. It also syncs the library across your Macs through a git repository you own.

## What it does

- Shows every skill in one library, with its description, tags, token cost, agent-limit warnings and where it's deployed. Edit the full `SKILL.md` file in a markdown editor, rename a skill to update its folder and deployments, and roll back saved versions of skills you wrote from History.
- Deploys a skill to Claude Code, Codex, Cursor, Grok, OpenClaw, Hermes or Antigravity with a switch in its Deployments tab, for the whole Mac or for one project. OpenClaw, Hermes and Antigravity deploy for the whole Mac only. Agents that read standard markdown get a symlink, so there's no copy to go stale. Cursor gets a compiled `.mdc` file.
- Installs skills from GitHub. Paste a repository, a folder or a `SKILL.md` link, and Pensieve remembers where each skill came from. When the original changes, Pensieve can tell you, and you can read the diff before you update.
- Syncs your library across Macs through a private git remote. It runs from the menu bar, you can turn a skill on for another Mac from this one, and when two Macs edit the same skill you pick between the versions side by side.
- Keeps your skills as plain files in `~/.pensieve/skills/`. Delete the app and they're still there, readable as markdown.

## Install

With Homebrew:

```sh
brew install --cask jaredatch/tap/pensieve
```

Homebrew may ask you to trust the `jaredatch/homebrew-tap` tap the first time. That's normal for a third-party tap.

Or download the dmg from [Releases](https://github.com/jaredatch/pensieve/releases), open it and drag Pensieve to Applications.

Pensieve needs macOS 26 or later and runs on Apple silicon and Intel. Every release is signed with a Developer ID and notarized by Apple, and updates arrive through Sparkle.

Pensieve isn't sandboxed, and that's on purpose. It writes symlinks and files into folders like `~/.claude` and `~/.cursor`, which the App Store sandbox doesn't allow. Because it writes to real agent folders, keep a backup of any skills you care about. If you sync more than one Mac, update them all together: a newer release can change the library format so older versions refuse it, or make changes an older Mac keeps syncing without understanding.

## Command line

`pensieve` lets you list, inspect, install, check for updates, update, delete, deploy and undeploy skills, manage projects, trigger a sync, read sync status and logs, and check your setup with `pensieve doctor` from a terminal or an agent. Homebrew installs the command for you. For a downloaded app, open Settings › General › Command Line and click Install…. macOS asks for your password to link the command into `/usr/local/bin`.

```sh
pensieve skill list --json
pensieve doctor --json
```

Commands that change skills, deployments or projects support `--dry-run` (`sync` and `skill outdated` do not), and `install`, `skill update`, `skill delete` and `project remove` require confirmation before changing anything. Pass `--json` for structured output, `pensieve commands --json` to list every command and flag, `pensieve <command> --help` for options, or `pensieve completion bash|zsh|fish` for shell completions. Settings › General › Command Line also offers a `pensieve` skill that teaches agents how to use the command: click Add to Library, then deploy it to your agents as you would any other skill.

## Build from source

You'll need a Mac with Apple silicon, Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The Xcode project is generated from `project.yml`, so edit that file, not the project.

```sh
brew install xcodegen
git clone https://github.com/jaredatch/pensieve.git
cd pensieve
script/build_and_run.sh
```

That generates the project, builds the app and opens it. `script/test.sh` runs the test suite. If you'd rather work in Xcode, run `script/generate.sh` and open `Pensieve.xcodeproj`.

The scripts build for Apple silicon only. Release builds are universal.

## Docs

- [Getting started](docs/GETTING-STARTED.md): a tour of the app.
- [Architecture](docs/ARCHITECTURE.md): how the pieces fit together.
- [Specification](docs/SPEC.md): what the app is meant to do.
- [Changelog](CHANGELOG.md): what changed in each release.
- [Contributing](CONTRIBUTING.md): building, testing and reporting issues.
- [Security](SECURITY.md): what Pensieve touches on your Mac, and how to report a vulnerability.
- [How Pensieve is built](docs/HOW-PENSIEVE-IS-BUILT.md): issues are built and reviewed by agents from different model families and landed by a script after their checks pass.

## License

Pensieve is released under the [MIT License](LICENSE). The open-source packages it uses are listed with their licenses in [third-party notices](THIRD-PARTY-NOTICES.md).
