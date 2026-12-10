# AuditionM

![AuditionM: run your own copy of Adobe Audition 1.5 on a Mac, with your Mac plugins inside](docs/card.png)

Run your own copy of **Adobe Audition 1.5** (2004) on an **Apple silicon Mac**
as a standalone app, with the Audio Unit plugins installed on your Mac inside
it.

Audition 1.5 is a 32-bit Windows program. AuditionM is a Mac app that runs it
through a translation layer (Wine), which turns what Audition asks of Windows
into what macOS understands, as it runs. You add your own Audition 1.5
installer once, and from then on Audition opens from the Dock like any Mac
app: its menus in the Mac menu bar, your Mac plugins in its Effects menu, and
Mac file windows.

> [!IMPORTANT]
> **AuditionM contains zero Adobe software and zero copyrighted material from
> Adobe.** It is only a translation layer and a Mac app around it, written
> from scratch.
>
> - No Adobe program files, installers, disc images, serial numbers or
>   registry data are in this repository or in its releases, ever. The build
>   checks every change for such files and stops if it finds one.
> - You need **your own licensed copy of Audition 1.5** and its serial number.
>   Adobe's own installer asks for the serial in its own window; AuditionM
>   never sees, stores or sends it.
> - Audition's own files and code are not changed, patched or cracked in any
>   way. Its registration works exactly as Adobe made it.
> - This project is not affiliated with, endorsed by or supported by Adobe.

## What you need

- **A Mac with Apple silicon** (M1 or later) and macOS 11 or later. Tested
  on macOS 15 and macOS 26. If Apple's Rosetta isn't on the Mac yet,
  AuditionM offers to install it.
- **Your own copy of Adobe Audition 1.5**: its installer (`Setup.exe`), the
  disc, a copy of the disc, or a disc image (`.iso`, `.dmg`, `.cdr`), and
  your serial number.

**Intel Macs:** untested. Every part of AuditionM is built to run on Intel
Macs as well, so it may work, but nobody has tried it on a real Intel Mac. An
attempt on GitHub's Intel test machines got stuck while setting up, so expect
problems.

## How to install

### 1. Download it

1. Open the **[Releases](../../releases)** page and download
   **AuditionM-mac-1.0.0.zip** under the newest release.
2. Double-click the zip to unzip it.
3. Drag **AuditionM** into your **Applications** folder.

### 2. Allow it to open (once)

AuditionM is **not signed** with a paid Apple developer account, so the first
time you open it, macOS stops it with a message that it couldn't verify the
app. This is expected. To allow it:

1. Double-click **AuditionM** in Applications. When macOS says it can't
   verify it, click **Done**. Don't click Move to Trash.
2. Open **System Settings** (Apple menu  > System Settings).
3. Click **Privacy & Security** in the sidebar.
4. Scroll down to **Security**. You'll see *"AuditionM" was blocked to
   protect your Mac*. Click **Open Anyway**.
5. Confirm with your password or Touch ID, then click **Open Anyway** once
   more.

From then on it opens normally.

If you'd rather use Terminal, this one line does the same:

```bash
xattr -dr com.apple.quarantine "/Applications/AuditionM.app"
```

### 3. Set up with Adobe's installer (once)

1. Open **AuditionM**. The setup window appears.

   <img src="docs/screenshots/1-setup.png" width="640" alt="The setup window, waiting for your copy of Audition 1.5">

2. Drag Adobe's **Setup.exe**, the disc, its folder or the disc image onto
   the window, or click **Choose file**. It should say **Adobe's installer**.
3. Click **Start**.

   <img src="docs/screenshots/2-installer-chosen.png" width="640" alt="The setup window with Adobe's installer chosen">

4. After a minute, **Adobe's Audition 1.5 installer opens in its own window**,
   just as on a Windows PC. Go through it:
   - Enter your name and **your serial number** when it asks.
   - **Don't change where it installs.** Leave every folder as it suggests.
   - Let it do its thing, and click **Finish** at the end.

   <img src="docs/screenshots/3-setting-up.png" width="640" alt="Setting up, while Adobe's installer is open in its own window">

5. AuditionM takes over again: it looks at your Mac plugins (once; with
   several hundred plugins this takes a few minutes), asks for the
   microphone, and starts Audition.

   <img src="docs/screenshots/4-finding-plugins.png" width="640" alt="Setting up, finding the Mac plugins">

Every later start shows a short splash and goes straight to Audition.

<img src="docs/screenshots/5-splash.png" width="480" alt="The launch splash">

Audition's menus are then in the Mac menu bar, with your Mac plugins under
Effects, sorted by maker. (The picture shows the test program that stands in
for Audition in the automated tests.)

<img src="docs/screenshots/6-menu-bar-favourites.png" width="560" alt="The Mac menu bar with Favourite Plugins open">

**Recording:** connect and select your audio interface before opening
AuditionM. Audition 1.5 shuts itself down if asked to record with no input,
so AuditionM warns you when the Mac has none.

### Or: move your copy over from a Windows PC

If Audition 1.5 is installed and registered on a Windows PC, you can bring
that copy over instead of using the installer:

1. On the PC, download this repository and run this in PowerShell from its
   folder:

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\package-install.ps1
   ```

   It writes `Audition15-Transfer.zip` to the Desktop. It only reads Audition
   1.5's files and settings, and changes nothing on the PC.
2. Copy the zip to the Mac. **Keep it private: it holds your licensed copy
   and your serial number.**
3. Drop the zip on AuditionM's setup window and click Start.

## What works

Everything below works with Audition 1.5 on an Apple silicon Mac.

| | |
|---|---|
| Audition 1.5 | Opens, plays, records and edits in Edit View and Multitrack View, with its own effects |
| Mac plugins | Every effect Audio Unit on your Mac appears in Audition's Effects menu, sorted by maker, with its own Mac window (Preview, Cancel, OK) |
| Favourite and Recent Plugins | At the top of the Effects menu. Hold Option while choosing a plugin to add it to the favourites |
| Menus | Audition's menus in the Mac menu bar, no menu strip in the window; Quit and Settings in the AuditionM menu |
| Right-click menus | Mac menus |
| Opening and inserting files | The Mac's own file window (hold Option for the Windows one) |
| Finder | Double-click a sound or Audition session to open it, also while Audition is running |
| Dock | AuditionM's icon on the running tile; right-click it for Audition's recent files |
| Look | Title bars in the colour of their window, a choice of fonts with Bold, an icon that follows the macOS 26 icon styles |
| Autosave | Off until you switch it on (AuditionM > Autosave): a copy of the sound you're editing every few minutes |
| Sharper Text | Experimental, off until you switch it on (AuditionM > Options): crisper text on Retina screens |
| Problem reports | AuditionM > Save a Problem Report... |

Known limits:

- What Audition draws itself (waveform, toolbar, track controls, dialogs)
  looks as it did in 2004.
- Save windows are Audition's own, because they carry its format options.
- Autosave covers the sound open in Edit View. Multitrack sessions are not
  copied, because Audition 1.5 has no Save Copy As for them.
- AuditionM needs Rosetta, which Apple supports through macOS 27.

## Mac plugins in Audition

Audition 1.5 can only load 32-bit Windows VST plugins. So for each Audio Unit
on the Mac, AuditionM makes a small stand-in VST, and a helper on the Mac runs
the real plugin.

- The plugins are under **Effects > VST**, one submenu per maker. A maker
  with more plugins than fit the screen is shown in parts, named like a
  dictionary's guide words ("1176 – Avalon"), so no list has to scroll.
- **Favourite Plugins** and **Recent Plugins** are at the top of the Effects
  menu. Hold Option while choosing any plugin to add it to the favourites,
  or to take it out. Recent Plugins keeps the last ten you used.
- Only plugins that can run stereo in and stereo out are listed, because
  that's what Audition asks an effect for. Mono-only copies are left out.
- **AuditionM > Plugins...** chooses which makers' plugins are listed. When
  you install or remove plugins, the list is updated at the next start.
- Opening a plugin shows its own window, with Preview, Cancel and OK. While
  an effect is worked into a stretch of sound, a small "Applying ..." notice
  shows.
- A plugin that stops answering can't freeze Audition: after ten seconds it
  is given up on, the sound passes through unchanged, and a message says so.
  Undo, and choose the plugin again to start it afresh.

## Good to know

- **Keyboard:** Command works as Ctrl (Cmd+S saves, Cmd+Z undoes), and Option
  works as Alt.
- **Options:** AuditionM > Options has the font and ticks for most pieces of
  AuditionM. A change applies the next time AuditionM opens.
- **Autosave:** AuditionM > Autosave, every 2 to 30 minutes. While Audition
  is idle (nothing playing or recording, nobody at the mouse or keyboard),
  its own Save Copy As is chosen for you, and the copy goes to the folder
  "AuditionM Autosave" in Music, with the time in its name. The sound you have
  open is not touched and stays "not saved" until you save it yourself. The
  newest ten copies of each sound are kept.
- **Sharper Text:** on a Retina screen, Audition is drawn with twice the
  pixels, so text is crisper. Some of Audition's own drawing may come out
  small; switch it off again if so.
- **Maintenance menu:** hold Option while opening AuditionM to save a problem
  report, rebuild the plugin list, import again, or start over (your old
  setup is kept as a backup).
- **Where things live:** your Audition setup and settings are in
  `~/Library/Application Support/Audition 1.5`, logs in
  `~/Library/Logs/Audition 1.5`. Nothing is written inside the app, so
  replacing it with a newer version keeps your setup.
- **Switching a piece off by hand:** each of these is an empty file in
  `~/Library/Application Support/Audition 1.5`. Make it to switch the piece
  off, delete it to switch it back on, then open AuditionM again.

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

## Changelog

### 1.0: first public release

**Setting up**

- A setup window of AuditionM's own. Drop in Adobe's Audition 1.5 installer
  (`Setup.exe` or `.msi`), the disc, a copy of it, or a disc image (`.iso`,
  `.dmg`, `.cdr`, `.img`, `.toast`), and Adobe's installer runs in its own
  window, where you type your serial. A disc or disc image is shown to it as
  a CD drive.
- Or bring an installed copy over from a Windows PC with a transfer package.
- Setup steps with progress, and a launch splash at every later start.
- Rosetta is offered when missing. A warning appears when the Mac has no
  audio input.

**Feels like a Mac app**

- Audition's menus in the Mac menu bar, with no menu strip in its window.
  Quit and Settings are in the AuditionM menu.
- Right-click menus are Mac menus.
- The Mac's own file window for Open and Insert.
- Double-click sounds and sessions in Finder to open them, also while
  Audition is running.
- The running Dock tile shows AuditionM's icon. Right-click it for Audition's
  recent files.
- Title bars in the colour of their window.
- A choice of fonts for dialogs and lists, with Bold.
- Sharper Text for Retina screens (experimental).
- An icon that follows the macOS 26 icon styles: default, dark, clear and
  tinted.
- Command works as Ctrl, Option as Alt.

**Mac plugins**

- Every effect Audio Unit on the Mac can be used inside Audition, with its
  own window.
- Plugins sorted by maker. Long lists come in parts that fit the screen.
- Favourite Plugins and Recent Plugins.
- A fast path for sound between Audition and the plugins, many times quicker
  than the first test builds.
- A plugin that hangs is given up on instead of freezing Audition, and the
  plugin helper restarts by itself.
- AuditionM > Plugins... to choose which makers are listed. The list follows
  the plugins you install or remove.

**Safety net**

- Autosave of the sound you're editing.
- Save a Problem Report, with the logs of the run before kept too.
- A maintenance menu when you hold Option at start.

**Under the hood**

- A full check of the code for leaks, runaway waits and crash risks: every
  wait has a time limit, memory and file handles are released, and the
  plugin helper guards against plugins that misbehave.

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

GitHub Actions builds and runs all of these tests on every change, on
GitHub's Macs, with stand-in programs in place of Audition.

## Layout

| Path | Purpose |
|---|---|
| `tools/package-install.ps1` | Windows: makes the transfer package from an installed Audition 1.5 |
| `mac/app/` | The app's native part: setup window, splash, questions; runs the launcher |
| `mac/launcher.sh` | First-run setup, the installer and import, fonts, plugin list, starting Audition |
| `mac/build.sh` | Downloads the pinned Wine build and assembles the app |
| `mac/ci-smoke-test.sh` | Automated check of the app with placeholder files |
| `bridge/win/` | The stand-in VST (32-bit Windows DLL) |
| `bridge/mac/aubridge_host.m` | The helper that hosts Audio Units and shows their windows |
| `bridge/protocol.h` | How the two halves of the bridge talk (on this Mac only) |
| `shim/win/` | A small Windows library of our own that runs inside Audition (menus, file windows, autosave) and the program that starts Audition with it |
| `shim/mac/shim_unix.m` | That library's Mac half: the Mac menu bar, title bars, Dock, file window |
| `shim/test/`, `shim/ci-shim-test.sh` | A stand-in Windows program and the automated test that drives the Mac menu bar |
| `mac/AppIcon.icon` | The icon in the layered form macOS 26 draws for light, dark, clear and tinted looks |

## Licences and credits

- **AuditionM's own code** is under the [MIT licence](LICENSE).
- **Wine** is licensed under the GNU LGPL 2.1 or later. AuditionM bundles an
  unmodified prebuilt Wine from
  [Gcenx/macOS_Wine_builds](https://github.com/Gcenx/macOS_Wine_builds); the
  exact download address and checksum are in `mac/build.sh` and recorded inside
  the app in `Contents/Resources/wine-source.txt`. Wine's source code is at
  [winehq.org](https://www.winehq.org).
- Adobe and Adobe Audition are trademarks of Adobe Inc. VST is a trademark of
  Steinberg Media Technologies GmbH. Audio Units is a technology of Apple Inc.
  The names are used only to describe what this project works with.
