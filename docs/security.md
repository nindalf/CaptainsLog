# Security review

A personal work log for macOS: a SwiftUI app, a `captains-log` CLI and skills for Claude Code and Codex, all over one local SQLite store. The recommended install is the signed release, through Homebrew; anyone can build it from source instead (see [Distribution and supply chain](#distribution-and-supply-chain)). There's no server and no shared backend. One user per install.

It reads your calendar and your GitHub activity, and you'll keep sensitive notes in it. So it promises little, and the promises are easy to check:

1. **It changes nothing you didn't ask it to.** It fetches from GitHub (through `gh`) and Google Calendar (through Google's API). It never writes to GitHub. On Calendar it declines or deletes an event only when you tell it to, and writes nothing else. In Google Drive it can only access the one folder it creates for backups, and Google, not the app's code, enforces that.
2. **The app calls no AI.** No LLM calls and no API spend. Claude sees your data only when you ask it something in Claude Code, which reads the store through the CLI.
3. **Your data stays on your Mac.** Everything lives in one SQLite file on your laptop. Backups go to your own Google Drive, encrypted so nobody else can read them. Nothing goes to iCloud.

## Data it holds

| Data | Source | Stored |
|---|---|---|
| Calendar events: title, start and end, location, Meet link, attendee names and emails | Google Calendar API | Yes. Event descriptions are not decoded or stored (`GCalEvent` in `Sources/CaptainsLogKit/Sync/CalendarSync.swift`). |
| Pull requests: number, title, body, state, author, reviewers, size, URL | GitHub, via `gh` | Yes, for the repos the user configures (`prFields` in `Sources/CaptainsLogKit/Sync/GitHubSync.swift`). |
| Meeting notes, transcripts, todos, projects, log entries | The user | Yes. |
| **Interview notes and scorecards** about candidates | The user | Yes. Personal data about non-employees. |
| **Feedback given and received** about colleagues | The user | Yes. Personal data about employees. |

The last two rows are the sensitive ones. They're the same notes people already keep in Notion or Google Docs, but here they sit in a local file instead.

## Where it lives

- **The store:** `~/Library/Application Support/CaptainsLog/CaptainsLog.store` (SQLite, through SwiftData), plus `sync-history.json` beside it (sync timestamps and error messages). `Store.directory` in `Sources/CaptainsLogKit/Store.swift`. The app doesn't encrypt the store itself; it relies on FileVault. macOS doesn't sync this folder to iCloud.
- **The Google login:** a login keychain item. See [Credentials](#credentials).
- **Settings:** UserDefaults, the app's `com.nindalf.captainslog` domain (`Sources/CaptainsLogKit/Settings.swift`; the CLI opens it as a suite). Repo names, calendar names, intervals. No credentials.
- **Backups:** a `Captain's Log backups` folder the app creates at the top of the user's work Google Drive, uploaded through the Drive API. It's the only part of the Drive the app can reach. See [Backups](#backups).
- **Skill links:** `captains-log skills install` symlinks the bundled skills into `~/.claude/skills` (or `$CLAUDE_CONFIG_DIR/skills`) and, for Codex, `~/.agents/skills`, for whichever agents are set up (`Sources/CaptainsLogKit/Skills.swift`). It only ever replaces or removes links that point into a Captain's Log app; a checkout's links and real folders are left alone. The Homebrew cask runs it on install and `skills uninstall` on uninstall, inside Homebrew's sandbox with only `~/.claude/skills` and `~/.agents/skills` writable, so it can't create a missing `~/.claude` or `~/.agents`.
- **Logs:** `os.Logger`, subsystem `com.nindalf.captainslog`. No interpolation is marked `privacy: .public`, so dynamic values (titles, names, errors) are redacted in the persisted unified log.

## External access

The only network code of the app and CLI is the Google client in `Sources/CaptainsLogKit/Sync/` (`GoogleCalendarAPI`, `GoogleDriveAPI`, `GoogleAuth`, `GoogleLogin`), over `URLSession` to two Google hosts, and the login's listener on `127.0.0.1`. No web views, no LLM calls. These are all its requests:

| Request | Call site |
|---|---|
| `GET https://www.googleapis.com/calendar/v3/users/me/calendarList`, every page | `CalendarSync` |
| `GET .../calendars/{id}/events?timeMin&timeMax&singleEvents=true`, every page | `CalendarSync` |
| `GET .../calendars/primary/events/{eventId}`, before each write | `CalendarWrite` |
| `PATCH .../calendars/primary/events/{eventId}?sendUpdates=all` with `{attendees: [me, declined], attendeesOmitted: true}` | `CalendarWrite.decline` |
| `DELETE .../calendars/primary/events/{eventId}?sendUpdates=all`, only on an event I organise | `CalendarWrite.delete` |
| `GET https://www.googleapis.com/drive/v3/files?q=...`: the folder tagged `captainslog=backups`, and the files in it, every page | `DriveBackupStorage` |
| `POST .../drive/v3/files`: that folder, created at the top of My Drive with the tag | `DriveBackupStorage` (on the first upload) |
| `POST .../upload/drive/v3/files?uploadType=resumable`, then `PUT` to the session URL Google returns: a backup, or the key's two files | `Backup.create`, `Backup.createKey` |
| `GET .../drive/v3/files/{id}?alt=media`: `recipient.txt` to back up; `identity.age` and a backup to restore | `Backup.create`, `Backup.restore` |
| `PATCH .../drive/v3/files/{id}` with `{trashed: true}`: a pruned backup to Drive's trash | `Backup.prune` |
| `POST https://oauth2.googleapis.com/token`: a login's code for a token, or a refresh | `GoogleLogin.run`, `GoogleAuth` |

The login opens Google's consent page in the browser (`accounts.google.com`, when the user clicks) and listens on `127.0.0.1`, on a free port, only until Google redirects back with a code, or the user cancels, or 15 minutes pass. It's bound to the loopback address, so nothing off the laptop can reach it, and it checks a random `state` and uses PKCE, so another local process can't swap in its own code.

Everything else external goes through `runProcess` in `Sources/CaptainsLogKit/Process/RunProcess.swift`, which runs a binary at a fixed path with arguments as an array (no shell, no string interpolation into commands). These are all its call sites:

| Binary | Arguments | Call site |
|---|---|---|
| `/opt/homebrew/bin/gh` | `pr list --repo R --author A --state S --limit 50 --json F` | `GitHubSync.fetchPRs` |
| `/opt/homebrew/bin/gh` | `pr list --repo R --search user-review-requested:@me --state open --limit 50 --json F` | `GitHubSync.syncReviewRequests` |
| `/opt/homebrew/bin/gh` | `pr view N --repo R --json F` | `GitHubSync.fetchPR` |
| `/opt/homebrew/bin/age-keygen` | none, then `-y`: a new key and its public key | `Backup.createKey` |
| `/usr/bin/script` | `-q /dev/null age -p -o identity.age <fifo>`, then `sh -c 'age -d identity.age \| age-keygen -y'` to check it | `Backup.createKey` |
| `/usr/bin/tar`, `/opt/homebrew/bin/age` | `-cJf` and `-R recipient.txt -o`, to back up; `-d -i identity.age -o` and `-xJf`, to restore | `Backup.create`, `Backup.restore` |

Every call above reads, except two Calendar writes, declining an event and deleting one I organise, each only when the user clicks it, and the Drive writes to the backup folder. Nothing writes to GitHub.

The only other outbound action is opening a URL in the default browser when the user clicks one (a PR, a document link, a link in their own notes), through `NSWorkspace.shared.open`.

## Credentials

The app holds one credential, the Google login. `gh` keeps its own token and is called as a subprocess. The tokens' scopes, not the app's code, bound what a compromise of the app could do:

- **GitHub.** `gh auth login` grants `repo`, `read:org` and `gist` by default, which can write. The app only runs the read commands above. A fine-grained, read-only token through `GH_TOKEN` would cap this at the token level; it isn't tested or documented yet.
- **Google.** One login, asked for one scope at a time with `include_granted_scopes`, so a single refresh token carries both. The Calendar tab asks for `calendar`, read and write, so the app can decline and delete events. Settings → Backups asks for `drive.file`, under which Google lets the app reach only the files its OAuth client's project created: the backup folder and the files the app put in it. Nothing else in the user's Drive is visible to the token, including files the user adds to that folder by hand, so not even a compromised app could read or change them. A build from source with its own client can't see the release's backups. It keeps a **refresh token**, which lasts until revoked, and with it the OAuth client's ID and secret, which a refresh needs. Anyone holding the three can read and change the user's calendar, and read and replace the (encrypted) backups. Revoke it at myaccount.google.com, under Security › Third-party connections; the app then asks to log in again. Access tokens, which last an hour, are only ever in memory.
- **Where the refresh token lives.** In the login keychain, as a generic password, service `com.nindalf.captainslog.google` (`GoogleKeychain`). Its access list names the app and the CLI in `Contents/Helpers` by code signature, so those two read it without a prompt, across upgrades, as long as both are signed with the same Developer ID; any other program gets the Keychain's prompt. It's a legacy keychain item because sharing a data-protection keychain item needs entitlements a bare CLI binary can't carry. The granted scopes sit in the item's attributes, which aren't encrypted or access-controlled, so the setup check reads them without touching the token. A build signed ad hoc gets a prompt after each rebuild. The token is never written anywhere outside the keychain: not a file, the store or a backup.
- **The OAuth client is the release's own.** Everyone using the release logs in through one Desktop OAuth client, in the maintainer's Google Cloud project. It's an external app, verified by Google for the `calendar` scope (`drive.file` is non-sensitive), so any Google account can sign in, as long as its Workspace admin allows third-party apps. The client only identifies the app to Google: tokens, calendar data and backups stay with each user, and the project's owners can't see them. Google treats a Desktop client's secret as not confidential, so anyone with the app can read it and that exposes nothing. Releases carry it as `GoogleClient.json` in the app's Resources, gitignored so it stays out of the public repo. The login saves it in the keychain item with the refresh token, so the CLI can refresh without the app's bundle.

## Backups

The app runs `Backup.create` (`Sources/CaptainsLogKit/Backup/Backup.swift`) once a day by default (hourly at most), and `captains-log backup` runs it by hand:

1. SQLite's backup API, reading the store read-only, takes a consistent snapshot into a temporary folder, deleted afterwards, and checks it with `PRAGMA integrity_check`.
2. `tar -cJ` compresses it and `age -R recipient.txt` encrypts it to the user's X25519 public key, downloaded from the backup folder. Plaintext never reaches Drive.
3. It uploads the backup with a resumable upload, which Drive shows only once complete, then prunes to the newest 30 (configurable). Pruned backups go to Drive's trash, where Drive deletes them after 30 days.

Retention (Settings › Retention, on by default) deletes old interviews, meetings, calendar events and PRs from the store, but backups taken before keep them until they're pruned: up to 30 backups, a month at the default daily interval.

`Backup.createKey` (Settings → Backups, or `captains-log backup-setup`) creates the key pair once with `age-keygen`. The private key is encrypted with a passphrase the user chooses (`age -p`, scrypt) and uploaded beside the backups as `identity.age`. The unencrypted private key exists only in memory, and in a `mkfifo -m 600` pipe inside a `0700` temporary folder on its way to `age`. The CLI reads the passphrase with `readpassphrase(3)`, so it isn't echoed or kept in shell history. Neither Google, Drive admins nor anyone else holding the folder can decrypt a backup without the passphrase. There's no recovery: a lost passphrase means lost backups.

`captains-log restore` is interactive only: it refuses without a terminal, so an agent can't run it. It downloads the key and the backup into a temporary folder, and moves the current store aside instead of deleting it.

A sandbox (`Store.isScratch`) logs in to a keychain item of its own, and backs up to a folder of its own, `Captain's Log backups (sandbox)`, tagged `backups-sandbox`. The same OAuth client could reach the real folder, but the sandbox only ever looks up its own tag.

## Claude Code and Codex

The skills in `skills/` let Claude Code or Codex read and write the store through the CLI. This is the one path by which store contents leave the laptop. **When the agent reads a record, that record is sent to its provider (Anthropic or OpenAI) as part of the conversation**, under the terms of the user's own account with that provider. The app does nothing with an agent on its own; this only happens when the user asks one something.

- Read commands are pre-approved in the skills' `allowed-tools` (`list`, `show`, `search`, `feed`, `status`, plus `jq`). `allowed-tools` is experimental in the Agent Skills spec, so Codex may prompt for reads too.
- The skills tell Claude not to look outside the store (no git, GitHub, Slack or web), and not to run destructive commands (`delete --permanently`, `empty-trash`, `people merge --yes`) unless the user asks for that one action.
- Calendar invitations are text strangers write, so a title could carry a prompt injection. By default (Settings › Privacy) the CLI leaves out events organised outside the user's email domain that they haven't accepted, with their meetings and interviews, until the user accepts the invitation or writes in its meeting or interview (`OutsideInvitations.swift`). It goes by the organiser's domain, so it doesn't catch an invitation from a compromised colleague's account or a spoofed organiser, and on a consumer domain such as gmail.com every other user of it counts as inside. Its guests still reach the CLI as people (`people list --all`, attendee lists), named from emails the sender chose. The setting is a UserDefaults key, which an agent with a shell could change; the skills tell it not to, but that isn't a boundary.
- Records can be marked private (`isPrivate`), meaning the user wants them kept out of anything shared. It isn't access control: the store is single-user, and the CLI returns every record.

## Distribution and supply chain

- **The release.** `just release` (`justfile`) builds one zip from a tagged commit on the maintainer's Mac and publishes it as a GitHub release. The zip holds the app, with the CLI at `Contents/Helpers/captains-log` and the committed skills in `Contents/Resources/skills/`. The app and the CLI are signed with the maintainer's Developer ID (team `78T545JWUD`) with hardened runtime and no entitlements, then notarised by Apple, with the ticket stapled to the app. Check an installed copy with `spctl --assess -vv "/Applications/Captain's Log.app"`, and `codesign -dv --verbose=2` on the app and on `Contents/Helpers/captains-log`.
- **Homebrew.** `brew install --cask nindalf/tap/captains-log`. The cask's source is `homebrew/captains-log.rb` in this repo; `just release` sets its version and SHA-256 in the release commit and copies it to `github.com/nindalf/homebrew-tap`. It downloads the release zip, checks the SHA-256, installs the app to `/Applications`, links the CLI into Homebrew's `bin`, and runs `captains-log skills install` (see [Where it lives](#where-it-lives)). It has no `zap`, so uninstalling never removes the store. No install scripts are fetched from the network.
- **Checking a release against its source.** Notarisation is Apple's automated malware scan, not a review of what the code does. What ties a release to the code is that it's reproducible: `just verify-release 1.2.3` downloads the release, rebuilds the tag with the tag's own build step (`_release-assemble`, which `release-build` uses too) and diffs the two. Both builds run at the same path, `/tmp/captainslog-release`, because the linker hashes build paths into each binary's UUID. The diff sets aside only what can't match: every binary's signature is replaced with the same ad hoc one, the stapled ticket is dropped, and `BuildMachineOSBuild` is removed from the `Info.plist` files. It needs the Xcode build the release names (`DTXcodeBuild` in its `Info.plist`). An empty diff means the release is exactly the tagged code, so review at the tag (`git checkout v1.2.3`). Releases before reproducible builds (v0.4.0 and earlier) can't be verified. Building from source (`docs/building-from-source.md`) also runs exactly what you reviewed; that build is signed with your own development certificate, without hardened runtime, and isn't notarised.
- All the code it runs is the repo's own, Apple's system frameworks and three Apple-maintained open-source packages. The frameworks: Foundation, SwiftUI, AppKit, SwiftData, `os` for logging, Security for the keychain, Network for the login's listener, CryptoKit for its PKCE hash, and Carbon for the global quick-entry hotkey (`GlobalHotKey.swift`).
- The packages, all on tagged releases (`Package.swift`): `apple/swift-argument-parser` from 1.5.0, for the CLI's arguments only; `apple/swift-markdown` from 0.9.0, to parse notes; and `swiftlang/swift-cmark` 0.9.0, the C parser swift-markdown is built on. Both lockfiles are committed (`Package.resolved`, and Xcode's in `captainslog/captainslog.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/`), so a build uses the reviewed versions; release builds refuse to resolve anything else. Updating a dependency is a commit.
- No iCloud or CloudKit. The app has no entitlements file, and SwiftData only syncs through CloudKit when the app has the iCloud entitlement (`ModelConfiguration` in `Store.swift`).
- Homebrew tools it relies on: `gh`, `age`, `just`.
- The app has no App Sandbox (`ENABLE_APP_SANDBOX = NO`): it has to run `gh` and the backup scripts.

## Open items

[Issue #3](https://github.com/nindalf/CaptainsLog/issues/3) (find `gh` on `PATH`) and [#6](https://github.com/nindalf/CaptainsLog/issues/6) (a read-only `gh` token).

## Checking it yourself

A prompt to paste into Claude Code from the repo root:

```
Security-review this repo before I install and run it. It claims to only read
from GitHub (via gh) and Google Calendar (via Google's API, the only network
code), write to Calendar only to decline or delete an event when asked, never
write to GitHub, call no LLMs, keep only a Google refresh token in the Keychain,
and write only to
~/Library/Application Support/CaptainsLog, its own UserDefaults, age-encrypted
backups in its own Google Drive folder (through the Drive API, drive.file
scope), and skill symlinks in ~/.claude/skills and ~/.agents/skills.
Verify each claim: find every subprocess, network call, file write and
credential access, in the app (captainslog/), the shared package
(Sources/CaptainsLogKit/), the CLI (Sources/captains-log/), the Homebrew cask
(homebrew/), the justfile and scripts/. Report anything that contradicts the claims or surprises you.
```

To spot-check by hand:

```sh
grep -rn 'runProcess(\|Process()' Sources captainslog
grep -rn 'URLSession\|URLRequest\|WKWebView\|import Network' Sources captainslog   # only Sources/CaptainsLogKit/Sync/Google*.swift and their tests
grep -rn 'SecItem' Sources captainslog                                            # only GoogleKeychain.swift
grep -rn 'NSWorkspace' captainslog
```
