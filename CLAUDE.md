# AuditionM: project briefing

Read this first. It is the handover for any Claude session working on this
repository.

## Goal

Let someone run their own licensed copy of Adobe Audition 1.5 (Windows,
32-bit, 2004) on an Apple silicon Mac as a standalone app, and use the Mac's
Audio Unit plugins inside it.

Expect users who know Audition well but are not developers. Explain in plain
language and give numbered steps.

## Hard rules

- **No Adobe software, registry exports, serial numbers or transfer packages in
  this repository or in CI, ever.** `.gitignore` and the first CI step enforce
  it. The app imports the user's copy on the Mac from a private zip.
- Never print or quote registry values from a Windows install; the install
  record contains the user's name and serial. List key and value *names* only.
- Do not patch, bypass or fake Audition's registration check. The user's own
  install record is carried over as-is; that is the only supported approach.
- This repository is public. Keep personal details about any user's machines,
  plugins or accounts out of files, commit messages and logs.

## How it fits together

| Piece | Where | Role |
|---|---|---|
| `tools/package-install.ps1` | Windows PC | Makes `Audition15-Transfer.zip` from the installed 1.5: program folder, VC++ 2003 runtime DLLs, settings files, the 1.5 registry branches and the Windows install record (Add/Remove Programs entry, where 1.5 keeps the name and serial). HKLM keys are stored under both the `WOW6432Node` path and the plain path. |
| `mac/app/*.m` | App main executable | AppKit app. Draws every window before Audition's own (first-run setup, progress, launch splash, the launcher's questions), asks macOS for the microphone when the launcher says so, starts the launcher and stays alive as its parent (so macOS attributes audio input to this app), then runs `launcher.sh --after-exit`. Command-line modes pass straight through as before. `AM.h` lists the pieces; `AMApp.m` lists what the launcher can ask for; `AMPipes.m` explains the two named pipes they talk over. |
| `mac/launcher.sh` | `Contents/Resources` | First-run setup of the Wine prefix, import of the transfer zip, keyboard and font settings, plugin stand-ins, log rotation, problem reports, then `exec`s Wine with `Audition.exe`. bash 3.2, stock macOS tools only. |
| `mac/build.sh` | CI or a Mac | Downloads the pinned Wine build (URL and sha256 at the top), builds the bridge, assembles and ad-hoc signs the app, zips it. |
| `mac/ci-smoke-test.sh`, `bridge/ci-bridge-test.sh` | CI | Test everything possible without Adobe files, using placeholder packages and Apple's own Audio Units. |
| `.github/workflows/build.yml` | GitHub Actions | Builds and tests on every push to `main` and on manual runs; a tag starting with `v` also makes a draft release. |

Wine engine: Gcenx `wine-stable-11.0_1-macos-x64` (Intel build, runs through
Rosetta, handles 32-bit programs). A copy of the loader sits at
`Contents/MacOS/wine` with `Contents/lib` linking to the Wine libraries. The
app is `LSUIElement`; the visible Dock entry is the Audition process.

Names: the project and the app are "AuditionM". Internal names were kept
so existing setups carry over: the executable is `Audition15`, the bundle
identifier is `local.audition15.mac`, and the data and log folders are named
`Audition 1.5`.

Artwork: the owner supplied the speaker picture (`docs/brand/speaker.png`) and
says it is their own. `mac/AppIcon-1024.png` is the app icon made from it;
`docs/card.png` is the card at the top of the README, sized for GitHub's social
preview. The waveform backdrop is `docs/brand/wave.svg`. The look: black
waveform display, mint green `#4fe3a1`, dark glass panels, serif wordmark.

## Plugin bridge (`bridge/`)

Audition's VST host only loads 32-bit Windows DLLs and calls an entry point
named `main` (never `VSTPluginMain`).

- `bridge/win/bridge_stub.c`: a 32-bit VST 2 stand-in. Each copy reads a
  `.aubridge` text file beside it naming the Audio Unit it stands for. With
  channel and parameter counts in that file it connects only when first used.
  It offers a small panel for the host to embed; opening the panel asks the
  helper to show the plugin's own window.
- `bridge/mac/aubridge_host.m`: native helper. One Audio Unit per TCP
  connection on 127.0.0.1 (`bridge/protocol.h`). Runs an application event
  loop so it can show plugin windows; `--list` and `--describe` are
  command-line modes used to make the stand-ins.
- The launcher makes one stand-in per effect Audio Unit in
  `vstplugins/Mac Audio Units` inside the Audition folder, describing each
  plugin in its own short-lived process with a timeout, four at a time.

Learned from real use:

- Audition 1.5 lists the stand-ins under Effects > VST and stops listing after
  roughly 900 plugins, hence the maker chooser (`plugin-makers.txt` in the data
  folder, one maker per line; empty or missing means all).
- Some plugins print their own messages to standard output while loading;
  `--describe` writes its answer to a saved copy of standard output.
- Third-party Audio Units process audio correctly through the bridge.

## On a user's Mac

- Data: `~/Library/Application Support/Audition 1.5/` (`prefix/` is the Wine
  prefix, `drives/` backs extra drive letters, `au-cache/` remembers plugins).
- Logs: `~/Library/Logs/Audition 1.5/` (`launcher.log`, `setup.log`,
  `bridge.log`, `wine.log` for the last run, `wine.1.log` to `wine.5.log`).
- Useful commands (the stub passes arguments to the launcher):
  `--report`, `--import <zip>`, `--no-launch`, `--font modern|classic`,
  `--bridge-setup`, `--wine <args>`, `--wine-main <args>`, `--version`.
- Detailed audio logging: create `.detailed-logging` in the data folder.

## Known behaviour and gaps

- Audition 1.5 faults in its own code and exits through its "Shutting Down"
  dialog when asked to record while the Mac has no input device. The app warns
  at startup when there is none.
- The name macOS shows: Wine starts itself again from `lib/wine/x86_64-unix`,
  so macOS would call the running Audition "wine". The launcher sets
  `CFProcessPath` to the session bundle's executable, and a copy of the
  Info.plist sits beside the real loader. CI prints the name macOS registers
  and the menu bar title; both read "AuditionM" there. Not yet confirmed on a
  user's Mac.
- The Option-key maintenance menu, the Dock name and icon, and the maker
  chooser window have not been confirmed on a real Mac.
- The report summary reads only `wine.log`; a failed run may be in
  `wine.1.log` if Audition was reopened.

## Planned work

1. Confirm plugin windows with third-party plugins; fix what that turns up.
2. Tune the modern font (label clipping), and look at sharper text.
3. Audition's menus in the Mac menu bar, then removing the in-window menu.
4. The standard Mac file window for Open and Insert (Save dialogs carry
   Audition's format options, so they stay).

## Working conventions

- `main` is the working branch. A tag `vX.Y.Z` makes CI build, test and create
  a draft release, which only the owner can see and download (signed in to
  GitHub). Nothing is public yet by the owner's choice: the first public
  release is to be a deliberate one, published by the owner or on their word.
  Earlier public test releases and their tags were removed.
- GitHub allows 5000 API requests an hour. Watch builds sparingly (a request
  or two every couple of minutes), or status checks stop working for an hour.
- GitHub's Apple silicon runners are sometimes out of capacity ("job was not
  acquired by Runner"); rerun. Intel runners do not work: Wine setup hangs.
- Every app change costs a user a 300 MB download and a reinstall. Batch
  fixes, and get diagnostic data before building when one command can give it.
- Commands typed into a shell heredoc have had doubled backslashes halved on
  the way in. After writing any file where backslash counts matter, check the
  bytes.
- Commit messages end with a `Co-Authored-By` line for Claude.
