# AuditionM

![AuditionM: run your own copy of Adobe Audition 1.5 on a Mac, with your Mac plugins inside](docs/card.png)

Run your own copy of Adobe Audition 1.5 (2004) on an Apple silicon Mac as a
standalone app, and use the Audio Unit plugins installed on that Mac inside it.

Audition 1.5 is a 32-bit Windows program. This project wraps it in a Mac app
with the Wine compatibility layer inside, so it opens with a double-click and
needs no other software.

**This project is not affiliated with or endorsed by Adobe, and it contains no
Adobe software.** You need your own licensed copy of Audition 1.5: either
installed on a Windows PC, from which the app imports it, or Adobe's installer
or disc with your serial number. Nothing of Adobe's is ever stored in this
repository or in its releases, and the build refuses to run if Windows
program files, installers or disc images are committed.

## What works

| Area | State |
|---|---|
| Opening Audition 1.5, with the registration carried over from the PC | Works |
| Playback and recording, in Edit View and Multitrack View | Works (the Mac needs an audio input connected to record) |
| Audition's own effects | Expected to work; not exhaustively tested |
| Mac Audio Unit effects inside Audition | Works through the plugin bridge, including third-party plugins. A plugin that stops answering is given up on after a few seconds instead of freezing Audition. |
| A plugin's own window | Opens as a separate Mac window, with Preview, Cancel and OK. Seen working with third-party plugins. |
| A choice of fonts for dialogs and lists, with Bold | Passes the automated test with a stand-in program; not yet reported on with Audition itself. |
| Autosave of the sound being edited | Off until you switch it on. Seen working with Audition on a Mac. |
| Favourite Plugins and Recent Plugins at the top of the Effects menu | New in 1.0. Passes the automated test with a stand-in program. |
| The running Audition's Dock tile with the app's icon, and its recent files on a right click | New in 1.0. Same state. |
| Sharper Text on Retina screens | New in 1.0, experimental, off until you switch it on. |
| Setting up from Adobe's installer, the disc, a copy of it or a disc image | New in 1.0. Passes the automated test with a stand-in installer; not yet tried with Adobe's own. |
| Audition's menus in the Mac menu bar, with no menu strip left in its window | Seen working with Audition on a Mac. |
| Title bars in the colour of their window | Seen working with Audition on a Mac. |
| The Mac's own file window for Open and Insert | Passes the automated test on a Mac with a stand-in program; not yet reported on with Audition itself. Hold Option while choosing the command to get the Windows one. |
| Mac plugins sorted by maker in the Effects menu | Seen working with Audition on a Mac. New: a maker's list too long for the screen comes in parts that fit, so no list has to scroll. |
| Right-click menus as Mac menus | Passes the automated test with a stand-in program; not yet confirmed with Audition itself. Menus that Audition draws itself stay as they are. |
| Opening a sound or an Audition session from Finder, also while Audition is running | Same state. |
| Plugins, Options, Autosave and Save a Problem Report in the AuditionM menu | Seen working with Audition on a Mac. |
| A setup window and a launch splash of the app's own, in place of script dialogs | Seen working on a Mac. |
| An icon that follows the Mac's icon style (default, dark, clear, tinted) on macOS 26 | All looks drawn and checked with Apple's own icon tool. |

Known limits:

- What Audition paints itself (waveform, toolbar, track controls, dialogs)
  looks as it did in 2004.
- Save windows are Audition's own, because they carry its format options.
- Only tested on Apple silicon. The app needs Rosetta, which Apple supports
  through macOS 27.

## How to use it

### 1. What to set up from

Either of these:

- **A. From the Windows PC where Audition 1.5 is installed** (known to work):
  make a transfer package, as below.
- **B. From Adobe's installer** (new in 1.0, not yet tried with Adobe's
  own installer): Adobe's `Setup.exe`, the disc, a copy of the disc, or a disc
  image (`.iso`, `.cdr`, `.dmg`), and your serial number. Skip to step 2.

With Audition 1.5 installed and registered on the PC, run this from the
repository:

```powershell
powershell -ExecutionPolicy Bypass -File tools\package-install.ps1
```

It writes `Audition15-Transfer.zip` to the Desktop. It only reads version 1.5
(the program folder, its settings, its Visual C++ 2003 runtime files and its
Windows install record, which is where 1.5 keeps the name and serial it was
installed with) and changes nothing.

Copy the zip to the Mac yourself. **Keep it private: it holds your licensed
copy and your serial number.**

### 2. Get the app

There is no public release yet; the first one is being prepared. Once it is
out: download `AuditionM-mac-<version>.zip` from the Releases page, unzip it, and
drag **AuditionM** into Applications.

### 3. Allow it to open (once per download)

The app is not signed with an Apple developer account, so macOS blocks it at
first. In Terminal:

```bash
xattr -dr com.apple.quarantine "/Applications/AuditionM.app"
```

### 4. First launch

Open the app. A setup window asks for your copy of Audition: drop in
`Audition15-Transfer.zip`, or Adobe's installer, disc or disc image, and press
Start. It then shows three steps (preparing the Mac, installing your copy,
finding your Mac plugins), asks for the microphone on the way, and starts
Audition. Later launches show a short splash and go straight to Audition.

From Adobe's installer, its own windows open during the second step. Go
through them as on a PC and type your serial number where it asks; AuditionM
never sees or keeps it. A disc or disc image is shown to the installer as a
CD drive, and a disc image is closed again afterwards.

If Audition says "The product not installed properly", the transfer package
was made without the Windows install record. Make it again with the current
tool and import it again:

```bash
"/Applications/AuditionM.app/Contents/MacOS/Audition15" --import ~/Downloads/Audition15-Transfer.zip
```

## Mac plugins in Audition

Audition 1.5 can only load 32-bit Windows VST plugins. To let it use the Audio
Units on the Mac, the app makes a small stand-in VST for each one and runs a
helper that hosts the real plugin.

- **Favourite Plugins** and **Recent Plugins** are at the top of the Effects
  menu. Hold Option while choosing any plugin to add it to the favourites, or
  to take it out. Recent Plugins keeps the last ten you used. Both need the
  list sorted by maker, which is on unless you switched it off.
- At first start the app looks at the effect plugins on the Mac. Each plugin
  is examined once and remembered; with several hundred this takes a few
  minutes.
- Many makers ship one plugin several times over: mono, mono to stereo and
  stereo. Audition asks an effect for stereo in and stereo out, so only those
  get a stand-in.
- The plugins appear under **Effects > VST**, one submenu per maker. When the
  list has changed, the app chooses **Effects > Refresh Effects List** for you.
- A maker with more plugins than fit the screen is shown in parts, each named
  after the first and last plugin in it ("1176 – Avalon"), so no list has to
  scroll.
- **AuditionM > Plugins...** lets you choose which makers' plugins are listed,
  while Audition is running. A shorter list is quicker to move through.
- Opening one shows the plugin's own window on the Mac screen, with Preview,
  Cancel, OK and Presets. Audition's own effect dialog is hidden meanwhile.
- While an effect is worked into a stretch of sound, a small "Applying ..."
  notice shows; Audition itself cannot draw during that time.
- A plugin that stops answering is given up on after ten seconds: the sound
  passes through unchanged from there and a message says so. Undo, and choose
  the plugin again to start it afresh. If the helper is not running at all, a
  stand-in passes audio through unchanged.

## Good to know

- **Keyboard:** Command works as Ctrl (Cmd+S saves, Cmd+Z undoes) and Option
  works as Alt.
- **Font:** AuditionM > Options > Font in Dialogs and Lists offers a handful
  of fonts every Mac has, and **Bold**, which goes with any of them.
  "Standard" is Audition's own look. A change applies the next time AuditionM
  opens. Any other font installed on the Mac can be named in Terminal:

  ```bash
  "/Applications/AuditionM.app/Contents/MacOS/Audition15" --font "Gill Sans"
  ```

- **Autosave:** AuditionM > Autosave, every 2 to 30 minutes. While Audition
  is idle (nothing playing or recording, nobody at the mouse or keyboard, no
  effect being worked in), its own Save Copy As is chosen for you and the
  copy goes to the folder "AuditionM Autosave" in Music, with the time in its
  name. The sound you have open is not touched and stays "not saved" until
  you save it yourself. The newest ten copies of each sound are kept. It
  covers the sound open in Edit View; multitrack sessions are not copied yet.
  New and not yet tried with Audition itself: try it on something unimportant
  first.

- **Menus:** Audition's menus are in the Mac menu bar. Quit is in the
  AuditionM menu, as in any Mac app, and so is Audition's Settings. Shortcuts
  are shown beside the items; pressing one is handled by Audition itself, as
  always.
- **Opening from Finder:** right-click a sound, choose Open With, then
  AuditionM. Audition 1.5 session files (`.ses`) open with a double-click.
  If Audition is already running, the file opens in it.
- **Dock:** while Audition runs, its Dock tile shows the app's icon, and a
  right click on it lists Audition's recent files.
- **Sharper Text** (AuditionM > Options, experimental): on a Retina screen,
  Audition is drawn with twice the pixels, so text is crisper. Some of
  Audition's own drawing may come out small or look odd; switch it off again
  if so. It applies the next time AuditionM opens, and does nothing on a
  screen that is not Retina.
- **The icon** follows System Settings > Appearance > Icon & widget style on
  macOS 26, like Apple's own: white tile by default, dark tile with Dark, and
  the clear and tinted looks. Older systems show the white tile.
- **Options:** AuditionM > Options has a tick for most of the pieces below,
  and the font. A change applies the next time AuditionM opens.
- **Switching a piece off by hand:** each of these is an empty file in
  `~/Library/Application Support/Audition 1.5`. Make it to switch the piece
  off, delete it to switch it back on, then open the app again.

  | File | Effect |
  |---|---|
  | `.keep-window-menu` | Audition's menu strip stays in its window as well |
  | `.no-title-tint` | Title bars keep the standard Mac look |
  | `.classic-open-window` | Open and Insert use the Windows file window |
  | `.classic-popup-menus` | Right-click menus are drawn the Windows way |
  | `.flat-plugin-list` | Mac plugins in one long list instead of by maker |
  | `.all-plugin-variants` | Mono and mono-to-stereo copies of plugins are listed too |
  | `.no-plugin-notice` | No "Applying ..." notice while an effect is worked in |
  | `.program-icon` | The Dock shows the icon stored in Audition itself |
  | `.no-shim` | All of the above off: Audition as it looks on Windows |

  For example, in Terminal:

  ```bash
  touch "$HOME/Library/Application Support/Audition 1.5/.classic-open-window"
  ```

- **Recording:** connect and select your audio interface before opening the
  app. Audition 1.5 shuts itself down if asked to record with no input device;
  the app warns you when the Mac has none.
- **Maintenance menu:** hold Option while opening the app to save a problem
  report, switch fonts, choose plugin makers, rebuild the plugin list, import a
  package again, or start over (the old setup is kept as a backup).
- **Problem reports:** AuditionM > Save a Problem Report... puts a zip of the
  logs on the Desktop and opens a short summary. If Audition closes
  unexpectedly, the app offers the same. The logs of the run before are kept
  too, so a freeze can still be read after the app was opened again.
- **Where things live:** your Audition files and settings are in
  `~/Library/Application Support/Audition 1.5`; logs are in
  `~/Library/Logs/Audition 1.5`. Nothing is written inside the app itself, so
  replacing the app keeps your setup.

## Building it yourself

On a Mac with the Xcode command line tools and Homebrew (for `mingw-w64`):

```bash
bash mac/build.sh
bash mac/ci-smoke-test.sh "dist/AuditionM.app"
bash bridge/ci-bridge-test.sh "dist/AuditionM.app"
bash shim/ci-shim-test.sh "dist/AuditionM.app"
```

The last one drives the Mac menu bar through System Events, so the terminal
needs Accessibility permission for it. The layered icon needs Xcode 26 or
later; without it the build uses the single-picture icon.

GitHub Actions does the same on every push to `main`. A manual run given a
name such as `v1.0.0-rc1` also puts the build in a draft release, which only
the repository's owner can see until it is published.

## Layout

| Path | Purpose |
|---|---|
| `tools/package-install.ps1` | Windows: makes the transfer package from an installed Audition 1.5 |
| `mac/app/` | The app's native part: draws the setup window, the splash and the launcher's questions, asks for the microphone, runs the launcher and stays alive as its parent |
| `mac/launcher.sh` | First-run setup, import, fonts, plugin list, starting Audition |
| `mac/build.sh` | Downloads the pinned Wine build and assembles the app |
| `mac/ci-smoke-test.sh` | Automated check of the app with placeholder files |
| `bridge/win/` | The stand-in VST (32-bit Windows DLL) and a small test host |
| `bridge/mac/aubridge_host.m` | The helper that hosts Audio Units and shows their windows |
| `bridge/protocol.h` | How the two halves of the bridge talk (TCP on this Mac only) |
| `shim/win/` | A small Windows library that runs inside Audition (menus, window, file window) and the program that starts Audition with it |
| `shim/mac/shim_unix.m` | That library's Mac half: the Mac menu bar, title bars, Dock icon, file window |
| `shim/shim_protocol.h` | How the two halves of the shim talk |
| `shim/test/`, `shim/ci-shim-test.sh` | A stand-in Windows program and the automated test that drives the Mac menu bar |
| `mac/AppIcon.icon` | The icon in the layered form macOS 26 draws for light, dark, clear and tinted looks |

## Licences and credits

- **Wine** is licensed under the GNU LGPL 2.1 or later. The app bundles an
  unmodified prebuilt Wine from
  [Gcenx/macOS_Wine_builds](https://github.com/Gcenx/macOS_Wine_builds); the
  exact download address and checksum are in `mac/build.sh` and recorded inside
  the app in `Contents/Resources/wine-source.txt`. Wine's source code is at
  [winehq.org](https://www.winehq.org).
- **This project's own code** has no licence chosen yet.
- Adobe and Adobe Audition are trademarks of Adobe Inc. VST is a trademark of
  Steinberg Media Technologies GmbH. Audio Units is a technology of Apple Inc.
  The names are used only to describe what this project works with.
