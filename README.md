# Grove

A native Mac Git client with a GitKraken-style commit graph, and sign-in for GitHub and GitLab. It runs the `git` already on your Mac, so your hooks, config, SSH keys and LFS keep working.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/graph-light.png">
  <img src="docs/screenshots/graph.png" alt="Grove showing the commit graph of a sample repository, with its branches, worktrees and stashes on the left and uncommitted changes on the right">
</picture>

## Install

Download the zip from the [latest release](https://github.com/hippolyte-aubert/grove/releases/latest), unzip it and move Grove to Applications. It runs on Apple silicon and Intel Macs with macOS 14 or later, and needs `git`, which comes with Apple's Command Line Tools (`xcode-select --install`). On macOS 26 and later it uses Liquid Glass; earlier versions get the same layout with solid buttons and bars.

Grove isn't notarized by Apple, so macOS blocks it the first time. Try to open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or build it yourself, which avoids the warning.

### Updates

Grove asks GitHub once a day whether there's a new version. If there is, **Update** appears at the top right; click it to download the new version, replace the old one and reopen Grove. You can also check with **Grove → Check for Updates…**, or turn the daily check off in Settings. The check sends nothing about you or your repositories.

Every update is signed with a private key that isn't on GitHub. Grove refuses to install anything without a valid signature, or whose contents don't match it, so even someone who got into the GitHub account couldn't send you a fake update this way. Downloads you install by hand aren't covered by this check. Versions up to 1.4.1 can't update themselves, so replace those by hand once.

## Build it

    scripts/build-app.sh
    open dist/Grove.app

You need Apple's Command Line Tools with the macOS 26 SDK or later. Full Xcode isn't required, and there are no third-party dependencies.

## What it does

- **Graph:** coloured lanes for every branch, tag, stash and uncommitted change. Double-click a labelled commit to check it out; right-click a commit for everything else.
- **Drag and drop:** drag a branch label onto another branch in the graph, then choose merge, fast-forward, rebase or new pull request. Only the choices that make sense for those two branches are offered. When a label shows `+2`, drag the `+2` for the other branches on that commit.
- **Changes:** stage, unstage or discard files, hunks or single lines. Commit, amend, undo, commit and push.
- **Diffs:** inline or split, with syntax colours for more than 30 languages and file formats. Hide whitespace changes with the ␣ button; show them again to stage single lines.
- **Pictures:** compare the old and new version side by side, with a swipe line, by fading, or by showing only what differs. Works for PNG, JPEG, GIF, WebP, HEIC, TIFF, icons and SVG, including files in Git LFS.
- **Branches:** create, rename, delete, check out, merge, rebase, cherry-pick, revert, reset, tag.
- **Interactive rebase:** right-click a commit and choose **Interactive Rebase from Here** to reorder, reword, squash, fix up or drop it and the commits after it. To move a branch at the same time, drag it onto another one. Undo restores the branch afterwards. Ranges that include a merge commit aren't supported.
- **Undo history:** a list of what you did in a folder, each with a way back: commits, merges, rebases, pulls, resets, deleted or renamed branches, tags and stashes, and discarded changes. A hard reset saves your uncommitted changes first, and undoing it brings them back. An undo can be undone too.
- **Worktrees:** see every folder of a repository in the sidebar and graph, with its uncommitted changes, updated as people or agents work in them. Create one for a new or existing branch, open it in a tab, or compare all its work with another branch. Removing one moves its folder to the Trash, says what goes with it, and keeps the branch. Locked worktrees have to be unlocked first.
- **Remotes:** clone, fetch, pull, push, force push (with lease), publish to GitHub or GitLab, prune.
- **Conflicts:** pick a side for each conflict, then continue, skip or abort.
- **Stashes:** set aside every change or only the files you pick, see what each stash holds, and restore it when you're ready.
- **File history, blame and commit search.**
- **GitHub:** browse and clone your repositories, see open pull requests, create new ones.
- **GitLab:** the same with projects and merge requests, on gitlab.com and self-hosted servers, with your company's single sign-on.

## Screenshots

Taken on a made-up repository. Click one to see it full size.

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/screenshots/changes.png"><img src="docs/screenshots/changes.png" alt="A diff with two lines selected and a Stage 2 Lines button"></a><br>
      <b>Changes:</b> stage a file, a hunk or just the lines you select.
    </td>
    <td width="50%" valign="top">
      <a href="docs/screenshots/conflict.png"><img src="docs/screenshots/conflict.png" alt="A merge conflict with buttons to use the current side, the incoming side or both"></a><br>
      <b>Conflicts:</b> pick a side for each one.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/screenshots/interactive-rebase.png"><img src="docs/screenshots/interactive-rebase.png" alt="Five commits being turned into three, with fixups and a reworded message"></a><br>
      <b>Interactive rebase:</b> five commits become three.
    </td>
    <td width="50%" valign="top">
      <a href="docs/screenshots/undo-history.png"><img src="docs/screenshots/undo-history.png" alt="A list of recent actions with Undo and Redo buttons"></a><br>
      <b>Undo history:</b> a hard reset undone, and its changes brought back.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/screenshots/worktrees.png"><img src="docs/screenshots/worktrees.png" alt="A worktree selected in the graph and compared with main"></a><br>
      <b>Worktrees:</b> compare another folder's work with <code>main</code>.
    </td>
    <td width="50%" valign="top">
      <a href="docs/screenshots/blame.png"><img src="docs/screenshots/blame.png" alt="A file with the author and age of each line"></a><br>
      <b>Blame:</b> who last changed each line, and when.
    </td>
  </tr>
</table>

## What the undo history covers

It lists what you do in Grove, for up to 30 days and 100 actions per repository. Commands you run in a terminal, or that an agent runs, aren't listed. It can't undo a push or anything else on a remote, or removing a worktree, whose folder is in the Trash. Untracked files you discard also go to the Trash. A hard reset leaves untracked files alone unless the commit has a file at the same path, and then the old one is saved.

Grove refuses an undo that would overwrite uncommitted work, and says what to do first. The list and the saved changes stay inside the repository's `.git` folder, are never pushed, and don't show up as branches.

## Signing in to GitHub

- **GitHub CLI:** if `gh` is installed, "Sign in with GitHub" uses its session, or starts its browser sign-in. Grove asks `gh` for the token when it needs one and never stores it.
- **Your own OAuth app:** needed if you share Grove with people who don't have `gh`. Create an app at https://github.com/settings/applications/new, turn on **Enable Device Flow**, and paste its client ID in Settings. To build it in:
  `GROVE_GITHUB_CLIENT_ID=... scripts/build-app.sh`
- **Personal access token:** kept in your keychain.

The token is given to git only for fetch, pull, push and clone, only for github.com, and never on the command line or in git config.

## Signing in to GitLab

Open Settings and enter your server, such as `gitlab.example.com`. You can be signed in to several servers at once. There are two ways:

- **In your browser:** Grove opens your GitLab's own sign-in page, so single sign-on works the way it does on the website. GitLab first needs to know about Grove, once per server. An administrator can add it for everyone, or you can add it for yourself under **Applications** in your GitLab user settings:
  - Redirect URI: `app.grove://gitlab`
  - Confidential: off
  - Scopes: `api` and `write_repository`

  Then paste the application ID in Grove. If your group on gitlab.com has its own single sign-on, add the group's ID too. To build in an ID for gitlab.com: `GROVE_GITLAB_CLIENT_ID=... scripts/build-app.sh`
- **Personal access token:** with the same two scopes.

Tokens are stored in your keychain, given to git only for the server they belong to, and only sent over HTTPS. The server's SSH and web addresses need the same host name for Grove to recognise SSH remotes.

## Tools for AI agents

Grove includes `grove-mcp`, a server that gives AI agents its tools over [MCP](https://modelcontextprotocol.io). Grove doesn't have to be open; if it is, it shows the agent's changes as they happen.

| Tools | What they do |
| --- | --- |
| `status` `refs` `log` `show_commit` `diff` `blame` | Read the repository |
| `stage` `unstage` `stage_lines` `unstage_lines` | Choose what goes in the next commit, down to single lines |
| `conflicts` `resolve_conflicts` | Read each side of a conflict, then resolve them one by one |

There are no tools to commit, push, reset, discard or delete. A conflict can't be resolved by deleting the file either. If a file changed since the agent last read it, line staging and conflict edits are refused.

These limits apply to Grove's tools only. An agent that can also run shell commands can still use `git` directly.

To add it to Claude Code, put this in `.mcp.json` at the top of your project, or use the same settings in another MCP client:

    {
      "mcpServers": {
        "grove": { "command": "/path/to/Grove.app/Contents/MacOS/grove-mcp" }
      }
    }

It works on the folder it starts in, and agents can name other repositories. To allow only certain ones, add `"args": ["--repo", "/path/to/repository"]`; repeat `--repo` for more.

## Shortcuts

| Keys | Action |
| --- | --- |
| ⌘O / ⇧⌘N / ⌘N | Open / clone / create a repository |
| ⌘↩ | Commit |
| ⇧⌘F / ⇧⌘L / ⇧⌘P | Fetch / pull / push |
| ⌘B | New branch |
| ⇧⌘B | New worktree |
| ⌥⌘R | Interactive rebase from the selected commit |
| ⌥⌘Z | Undo history |
| ⇧⌘A | Stage everything |
| ⌘F | Search commits (Return for the next match) |
| Esc | Back to the graph |

## Code

- `Sources/GroveCore`: git commands, parsers, graph layout, patch building, syntax colours (`Syntax.swift`), GitHub and GitLab APIs. No interface code.
- `Sources/Grove`: the SwiftUI app. The graph is an AppKit table (`GraphTable.swift`).
- `Sources/grove-mcp`: the MCP server. `Toolbox.swift` has the tools, `Server.swift` the protocol.
- `scripts/test.sh`: runs the tests against real temporary repositories.
- `scripts/ui-check.sh`: plays clicks and keys through the real window and saves snapshots. Steps are described in `UICheck.swift`.
- `scripts/release.sh VERSION`: builds the zip for a GitHub release. Tag the release `vVERSION` and upload the zip and its `.sig` without renaming them, or the app won't accept the update.
- `swift scripts/sign-release.swift`: signs the zip; `release.sh` runs it for you. The private key is in the maintainer's login keychain, and macOS asks before it's used. If you distribute your own version of Grove, make your own key with `create`, and put the public key it prints and your own repository in `Sources/GroveCore/Updates.swift`.

## License

[MIT](LICENSE)
