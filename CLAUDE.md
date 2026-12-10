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
- Do not patch, bypass or fake Audition's registration check. Either the
  user's own install record is carried over as-is, or Adobe's own installer
  is run and asks for the user's own serial number in its own window (see
  "Setting up from Adobe's installer"). The app never asks for, sees, stores
  or logs a serial. Nothing else.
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
| `shim/win/` | Inside Audition | `auditionm.dll` (`shim.c`, `menutext.c`, `redirect.c`, `openfile.c`, `popup.c`, `arrivals.c`, `fonts.c`, `sound.c`, `autosave.c`), a 32-bit library of our own that the running Audition loads, and `auditionm-start.exe` (`start.c`), which starts Audition and has it load the library. See "In-app shim". |
| `shim/mac/shim_unix.m` | Inside the Wine process | The library's Mac half (`auditionm.so`): the Mac menu bar, title bar colours, the Dock icon, the Mac file window. |
| `shim/test/menuapp.c`, `shim/ci-shim-test.sh`, `shim/test/pc-autosave-test.sh` | CI, and the Windows PC | A stand-in Windows program with menus, a test that drives the Mac menu bar through System Events and takes screenshots, and a test of autosave that runs on a Windows PC. |
| `.github/workflows/build.yml` | GitHub Actions | Builds and tests on every push to `main` and on manual runs; a manual run with `draft=<name>` also puts the build in a draft release, without a tag. |
| `.github/workflows/ui.yml` | GitHub Actions | Compiles only the native part and takes a picture of every window; with `full=yes` a real first start of the whole app on a stand-in package. Starts by itself when the native part or the launcher changed. |

Wine engine: Gcenx `wine-stable-11.0_1-macos-x64` (Intel build, runs through
Rosetta, handles 32-bit programs). Audition is started through a copy of the
real loader inside a small app of the same name in `Contents/Resources`
(the "session app"); `mac/build.sh` explains under "Session app" why that and
`CFProcessPath` are what make macOS call the running program AuditionM. The
app itself is `LSUIElement`; the visible Dock entry is the Audition process.

Names: the project and the app are "AuditionM". Internal names were kept
so existing setups carry over: the executable is `Audition15`, the bundle
identifier is `local.audition15.mac`, and the data and log folders are named
`Audition 1.5`.

Artwork: the owner supplied the speaker picture (`docs/brand/speaker.png`) and
says it is their own. The icon is that speaker alone on a plain tile, by the
owner's wish: no waveform on the icon, white tile in light mode, dark tile in
dark mode. `mac/AppIcon.icon` is the layered form macOS 26 draws itself
(light, dark, clear, tinted); its `icon.json` was written by hand from
examples of what Apple's Icon Composer saves, since Apple publishes no
description of the format. `mac/AppIcon-1024.png` is the single-picture light
look for older systems. `docs/card.png` is the card at the top of the README,
sized for GitHub's social preview; the waveform backdrop is
`docs/brand/wave.svg`. The look of everything else: black waveform display,
mint green `#4fe3a1`, dark glass panels, serif wordmark.

## In-app shim (`shim/`)

What makes the running Audition behave like a Mac app. Nothing in Audition's
files or code is changed: the library only uses what Windows offers any
program, and the code jumps it writes are all in Wine's own libraries.

How it gets there:

- `auditionm.dll` is built with mingw and then given Wine's marker (the text
  `Wine builtin DLL` at byte 64). Wine lets only libraries with that marker
  call into a Mac half. The marked library sits in Wine's
  `lib/wine/i386-windows/`, its Mac half in `lib/wine/x86_64-unix/` under the
  same name with `.so`; the launcher also copies the library into the prefix's
  `syswow64`, because Wine loads one of its own libraries by name only when a
  file of that name is found the Windows way.
- The launcher starts `auditionm-start.exe "<path>\Audition.exe"`. It starts
  the program normally, then has it run `LoadLibraryW("auditionm.dll")` on a
  thread of its own, waits, and exits with the program's exit code.
- The two halves talk through Wine's "unix call" gate (`shim/shim_protocol.h`):
  the Windows half looks up `__wine_unix_call_dispatcher` in ntdll and asks
  `NtQueryVirtualMemory` (class 1000) for its Mac half's handle.

What it does:

- **Menus.** A thread of the library finds the main window (titled, unowned,
  with a menu bar), reads the whole menu as text lines and hands it to the Mac
  half, which keeps matching items in the Mac menu bar after the application
  menu. Choosing one posts the same `WM_COMMAND` the window's menu would. When
  a menu of the Mac menu bar is about to show, the Windows half sends the
  window `WM_INITMENUPOPUP` first, for that menu and the menus inside it (not
  the very long ones, which are plugin lists), because programs of that time
  set item states only then. The Mac side waits up to 90 ms for the answer,
  and "nothing changed" is a short answer. A menu inside a menu is not waited
  for, so moving through submenus stays quick. Once a second the Windows half
  looks at the menu bar's shape (which menus, how many items each) and reads
  everything again only when that changed, or every five seconds: a full read
  is a thousand calls or more with a long plugin list.
- **No menu strip in the window.** The main window is subclassed and its
  `WM_NCCALCSIZE` answer moved up by the menu bar's height. The menu stays
  attached, so the program keeps working with it.
- **Shortcuts** are shown beside items only while their menu is open. A menu
  item that carries a shortcut takes that key press for itself (the delegate
  method that should prevent it does not), and the press has to reach the
  program, which handles its own shortcuts.
- **Mac habits.** The first menu's trailing Exit is not shown; Quit in the
  application menu posts `WM_CLOSE` to the main window. A command titled
  "Settings..." is also offered in the application menu. The Mac driver's own
  Window menu is hidden when the program has one.
- **Plugins by maker.** The launcher writes `plugin-groups.txt` (name, maker).
  Audition files plugins whose names start with the same word under a submenu
  named after that word ("UADx" > "Manley" > "Tube Preamp...") and ends each
  name in dots, so a plugin's name is the titles on the way down put together
  again. Where a menu holds 24 or more of the Mac's plugins by that reading,
  it is shown as one submenu per maker, each plugin under its full name; what
  is not a Mac plugin stays below a line.
- **Long lists in parts.** macOS scrolls a menu taller than the screen, and
  with a wheel mouse in leaps: on rc2 one notch skipped whole letters of the
  owner's longest maker list. So a maker's list with more rows than fit the
  screen (worked out from the screen, 36 at most) is shown as parts that fit,
  each named after the first and last name in it like a dictionary's guide
  words ("1176 – Avalon"). Cuts are moved a few names to where neighbouring
  names differ most; what every name starts with ("UADx ") is left out of the
  part names; more parts than fit come in parts themselves, and so do the
  makers if there are more of them than fit (`inParts:` and `parts:` in the
  Mac half). GitHub's Mac has a 1024 by 768 screen, where 24 rows fit, so the
  test's 600 plugins of one maker come as parts of parts.
- **The app's own entries** in the AuditionM menu, after the program's
  Settings: "Plugins..." (choose makers; the launcher rebuilds the stand-ins
  and the running Audition is told to refresh its list), "Options" (ticks that
  are the switch files below, and the font; they apply at the next start),
  "Autosave" (see below; applies at once), "Save a Problem Report..." and
  "Show Log Files". Plugins and the report are
  the launcher's work: the Mac half writes `launcher <TAB> --plugins` to the
  native part's request pipe, and the native part runs it (`runSideCommand`
  in `AMApp.m`, which accepts those two commands only). Spawning the launcher
  from inside the Wine process would run it, and the plugin helper it starts,
  under Rosetta, which lists a different set of plugins.
- **Title bars** take the colour sampled from the top of each window.
- **Dock icon**: the app's own, in place of the one in the Windows program.
  Wine builds an icon from the program file when its driver starts and hands
  it to the Dock once, when the first window makes the process a regular app
  (`set_app_icon` and `transformProcessToForeground` in winemac.drv). The Mac
  half clears the driver's copy (`setApplicationIcon:nil` on
  `WineApplicationController`) as soon as it starts, and every half second
  checks the picture showing; one that is not ours is replaced (20 times at
  most, 2 s apart). rc3 showed Audition's own icon as the running tile; the
  stand-in had no icon then, so the old code was never tested. It has one now
  (an orange square, made by the test), and `AUDITIONM_TEST_ICON_LATE=1`
  skips the early clearing to see the replacing.
- **Dock menu**: `applicationDockMenu:` is added to Wine's delegate class
  (`class_addMethod`; Wine has none). It lists the program's recent files:
  numbered items with a path in the first menu ("1 C:\Takes\take.wav"),
  shown by file name, each posting that item's command. Only their count is
  logged, and `menu.log` writes "(numbered entry, not logged)" for any item
  that starts with a number and a space.
- **Favourite and recent plugins**: `plugin-favorites.txt` (200 at most) and
  `plugin-recent.txt` (10, newest first) in the data folder, by full plugin
  name, not command (Audition numbers its plugin commands afresh when its
  list changes). Shown as "Favourite Plugins" and "Recent Plugins" at the top
  of the top-level menu that holds the plugins sorted by maker, so they need
  that sorting (`.flat-plugin-list` turns both off). Option held while
  choosing a plugin adds or removes it and does not open it. Whether System
  Events can hold Option for a menu click is not known; the test writes the
  favourites file and tries Option for information.
- **Open and Insert** show the Mac file window: a five-byte jump at the start
  of Wine's `GetOpenFileNameA/W` leads to the library; Wine's own function is
  used when Option is held. Save windows are untouched.

- **Right-click menus** are Mac menus: the same kind of jump at the start of
  Wine's `TrackPopupMenu` and `TrackPopupMenuEx`. The menu is announced to
  the program (`WM_INITMENUPOPUP` for it and everything inside), read as
  text, shown with `popUpMenuPositioningItem`, and the chosen command is
  returned or posted as Windows would. Menus the program draws itself, menus
  of pictures, system menus and position-notifying menus keep Wine's own.
- While one of these Mac windows or menus is up, the Windows side keeps
  serving the program's messages (`shim_serve_messages`), as the loop of a
  Windows dialog or menu would.
- **Files from Finder while the program runs.** `launcher.sh --open FILE...`
  writes a request (Windows paths, one per line, `.tmp` then renamed to
  `.txt`) into `open-requests` in the data folder. The shim's thread picks
  requests up and hands over one file at a time, only while the main window
  is enabled and answering: a sound through the command titled "Open..." in
  the first menu (or "Import..." there if it has no Open, as is expected in
  Audition's multitrack view), a `.ses` through "Open Session..." anywhere in
  the menu bar, with the redirected `GetOpenFileName` answering with that
  file instead of showing a window; if there is no such command, or the
  program does not ask for a file within five seconds, the file is sent as
  `WM_DROPFILES` to the main window or the largest window inside it that
  takes dropped files. Which of these Audition needs is not known yet; the
  command titles are from memory of Audition 1.5's menus, and `menu.log` from
  a real run will show the real ones. A line `!refresh-effects` in a request
  is not a file: it has the program's own Refresh Effects List chosen.
- **Menu items without text** (painted by the program, or pictures) are left
  out of the Mac menus; if one of them is a command of the program, the
  window keeps its own menu strip from then on, so nothing becomes
  unreachable.
- **Two kinds of jump** (`redirect.c`). The first puts the function's bytes
  back for the length of a call to Wine's own function; fine for file windows
  and menus, which only the program's main thread shows. The second is for
  functions any thread may call at any moment (fonts, sound): the first
  instructions of Wine's function are copied to memory of our own, followed
  by a jump to the rest, and calling that copy runs Wine's function whole.
  Only instructions that mean the same wherever they sit are copied; a
  function that starts with anything else is left alone, with its first
  bytes in the log. With the pinned Wine every function asked for so far
  could be given one (seen on GitHub's Mac).
- **Fonts** (`fonts.c`). Options > Font offers fonts every Mac has, and Bold
  as a switch of its own (`.font-bold`). Wine's settings (`set_font` in the
  launcher) only reach font names that are no fonts of their own, such as
  "MS Shell Dlg"; "MS Sans Serif" and "Tahoma", which a dialog of 2004 asks
  for, are fonts Wine has, so the settings change nothing there (pictures
  from GitHub's Mac: every choice gave the same dialog). So when a font was
  chosen by name, or Bold, a jump at each of gdi32's six functions that make
  a font passes requests for those dialog fonts on under the chosen name and
  in bold; other fonts are left alone. `.font-choice` holding `modern` or
  `classic` means no font was chosen by name ("Standard" in the menu): no
  jumps, the look of rc1 and rc2. Installed in `DllMain`, because a font made
  earlier stays as made; the program is already running by then, so its very
  first fonts may escape.
- **Autosave** (`autosave.c`, `sound.c`), off until switched on under
  AuditionM > Autosave. Every few minutes, while the program is idle, its own
  "Save Copy As" is chosen for the person, and its request for a name to save
  under (`GetSaveFileName`, the first kind of jump) is answered with a new
  file in the autosave folder instead of a save window. The program writes
  the copy itself; the sound that is open keeps its name, place and "not
  saved" mark. "Idle" means all of: main window shown, enabled and answering
  from its outermost loop (it is asked where on its stack it answers from; a
  command of its own, a dialog or a menu shows as hundreds of bytes deeper:
  in the stand-in's work loop 2344 on Windows 11 and 2176 under the pinned
  Wine, against 0 when idle; more than 256 counts as busy); nobody at mouse
  or keyboard for three seconds (the time Windows gives for the last touch is
  on the Wine server's clock, so it is only watched for change, never
  compared with the program's own); no sound played or recorded (jumps of the second kind at
  winmm's `waveOutWrite`, `waveInAddBuffer` and the `waveIn` start and stop
  functions; DirectSound is not watched); the command not greyed after the
  program was told its menu is about to show. A copy is made only when
  something may be new: the title has the star programs show for unsaved
  changes (or, in a program that never shows one, its Edit menu's first item
  is available), and somebody did something since the last copy. Copies are
  named `<name> (autosave 2026-12-09 14.32.05).wav`; the newest ten of a
  sound are kept, and a copy that is byte for byte the one before it is
  dropped. A sound that takes long to write is copied less often (at most a
  twentieth of the time). After three failed tries, or when the program shows
  a window of its own instead of asking for a name, autosave stops for the
  run and says so once. The program's next save window by hand is opened
  where it would have opened before, not in the autosave folder. Settings are
  small files in the data folder, read by the Mac half every three seconds
  when the Windows half asks: `.autosave-minutes`, `.autosave-folder`
  (default `~/Music/AuditionM Autosave`), `.autosave-keep`. The jumps are
  only written once autosave is on. Covered: the sound open in the edit view.
  A session of many tracks has no Save Copy As; the menu says so. Not known
  until a run with Audition: whether its command is titled "Save Copy As...",
  whether it asks through `GetSaveFileName`, and whether it minds that its
  own part of the save window never ran (the stand-in asks with such a part,
  and the log notes how the program asked).

Source files of the Windows half: `shim.c` (thread, main window, menu bar,
colours), `menutext.c` (menu to text), `redirect.c` (the jumps),
`openfile.c`, `popup.c`, `arrivals.c` (files from Finder), `fonts.c`,
`sound.c` (is sound going?), `autosave.c`.

- **Sharper Text** (`.sharper-text`, experimental): applied by the launcher
  (`apply_sharper_text`) only when the main screen's scale is 2 or more:
  `RetinaMode=y` under Wine's Mac Driver key, `LogPixels` 192, and a default
  value `HIGHDPIAWARE` under `AppCompatFlags\Layers` (read by Wine 11 for
  every program, `sysparams.c`), without which Wine draws the program at the
  old size and enlarges the picture. Switched off, all three are put back;
  `.sharper-applied` holds on or off. The launcher exports
  `AUDITIONM_PIXELS_PER_POINT` so the Mac half places right-click menus in
  points. `AUDITIONM_TEST_SCREEN_SCALE` pretends a Retina screen for the test.
  How Audition 1.5 looks with it is not known: a program of 2004 may draw
  some things at fixed pixel sizes.

Switches, as empty files in the data folder: `.no-shim`, `.keep-window-menu`,
`.no-title-tint`, `.classic-open-window`, `.classic-popup-menus`,
`.flat-plugin-list`, `.program-icon`, `.font-bold`, `.sharper-text`; for plugins
`.all-plugin-variants`, `.keep-plugin-dialog`, `.no-plugin-notice`; also
`.detailed-logging` and `.one-dock-tile`. Most can be ticked under
AuditionM > Options.
The shim writes `shim.log`, and what it read from the menu bar to `menu.log`,
in the log folder. `shim.log` is written to be read after a user's first run:
the main window's class and whether it takes dropped files, how the program
asks for a file to open (flags, whether it watches or extends its own file
window), and for each right-click menu whether it became a Mac menu and why
not. It never holds a file name, a folder or a window title.

Testing it:

- On the Windows PC used for development: `clang --target=i686-pc-windows-msvc
  -fsyntax-only` checks the Windows half; a native build with the MSYS2 ucrt64
  gcc runs the stand-in program hidden (`MENUAPP_HIDDEN=1`, or `2` for shown
  but far off the screen, which handing files over needs;
  `MENUAPP_LOAD_SHIM=<dll>`) to check menu reading, the menu strip and files
  arriving as drops. The jumps exist only in a 32-bit build, which this PC
  can make too: `clang --target=i686-pc-windows-msvc` with the Visual Studio
  and Windows SDK libraries. `shim/test/pc-autosave-test.sh` builds that way
  and runs a whole autosave cycle against real Windows: the stand-in chooses
  its own commands on a schedule (`MENUAPP_SCRIPT`), a copy falls due in the
  middle of its work loop and while it "plays", and the folder is checked.
  Fonts are tried the same way (`AUDITIONM_FONT_FACE`, `AUDITIONM_FONT_BOLD`).
- On GitHub's Macs (macOS 26, with a real screen session):
  `shim/ci-shim-test.sh` starts the stand-in program through
  `--shim-run`, reads and clicks the Mac menu bar with System Events, and
  uploads screenshots as the `shim-shots` artifact. Dispatch with
  `-f tests=shim` to run only this test. Two things about AppleScript there
  cost a run each: plain words can mean something to System Events
  (`plugins` is one), and a menu kept in a variable is remembered as
  belonging to "the process called AuditionM", of which there are two (the
  native part has no menu bar), so every menu is named in full each time,
  inside the `tell` that picks the process by `background only is false`.
  The test also photographs a dialog in every font choice
  (`font-*.png`).

Seen with Audition itself on the owner's Mac (1.0.0-rc1): the menus in the
Mac menu bar with no strip left in the window, the title bar colour, plugin
windows, and audio through third-party plugins. With rc2: plugins by maker
in the Mac menu bar, plugins "faster", and the plugin that froze rc1 working.
With rc3: the lists in parts and autosave working, and Audition's own icon
as the running Dock tile (fixed for 1.0). With the v1.0.0 draft the owner
confirmed right-click menus, opening from Finder, and setup from Adobe's
installer, and reported everything working well enough to publish. Not
reported on one by one: the Mac file window, the fonts, Sharper Text. The stand-in program now lists plugins the way
Audition was seen to (`MENUAPP_AUDITION_STYLE=1`).

## Plugin bridge (`bridge/`)

Audition's VST host only loads 32-bit Windows DLLs and calls an entry point
named `main` (never `VSTPluginMain`).

- `bridge/win/bridge_stub.c`: a 32-bit VST 2 stand-in. Each copy reads a
  `.aubridge` text file beside it naming the Audio Unit it stands for. With
  channel and parameter counts in that file it connects only when first used.
  It offers a small panel for the host to embed; opening the panel asks the
  helper to show the plugin's own window, whose OK, Cancel and Preview buttons
  press the matching buttons of the host's dialog, which stays hidden.
- `bridge/mac/aubridge_host.m`: native helper. One Audio Unit per TCP
  connection on 127.0.0.1 (`bridge/protocol.h`). Runs an application event
  loop so it can show plugin windows; `--list` and `--describe` are
  command-line modes used to make the stand-ins.
- The launcher makes one stand-in per effect Audio Unit in
  `vstplugins/Mac Audio Units` inside the Audition folder, describing each
  plugin in its own short-lived process with a timeout, four at a time. At a
  start it asks macOS for the whole list only when the names and dates in the
  plugin folders changed, or once a day.

How sound travels, and why:

- Under Wine every `send` and `recv` goes through Wine's server. Measured on
  GitHub's Mac, a block of sound over the connection took 1.3 to 2.7 ms
  whatever its size. Audition works in small blocks, so applying an effect to
  17 seconds of sound was over a thousand such trips: the five seconds of
  "frozen" the owner saw, with nearly none of it spent in the plugin.
- So sound goes through memory both sides map (`AUBR_SHARE`, `AubrShared` in
  the protocol): copy in, raise a number, wait for the helper to raise its
  own, copy out. No call leaves the process while blocks follow each other.
  Measured: 0.05 to 0.13 ms a block. After a block the helper looks for the
  next without pause for 0.3 ms (5 ms while sound is going through faster
  than it would play), then every tenth of a millisecond until 30 ms have
  passed, then waits on the connection again; the stand-in wakes it with one
  short message (`AUBR_WAKE`). The stand-in looks without pause, then lets
  other threads run for up to 25 ms, and only then sleeps in between. These
  numbers matter: with a shorter look on one side and an earlier sleep on the
  other, the two missed each other block after block and a block took a
  millisecond (seen in the `SPEED` lines of one run). Not done: waking the
  helper through a FIFO, which Wine writes to without its server, so that the
  helper could sleep instead of looking, at no cost in time.
- Blocks longer than 16384 frames, and everything that is not sound, still
  travel over the connection, a block as one message each way (about 0.6 ms).
  `AUBRIDGE_NO_SHARED=1` forces that way, which the test also runs.

What keeps a plugin from taking Audition down with it:

- Every wait in the stand-in has a time limit (10 s for a block or a setting,
  15 s to close, 30 s for all settings, 120 s to open a plugin or its
  window). A plugin that stops answering is given up on: its sound passes
  through unchanged from then on, the user is told once in a message, and it
  is not silently started over with none of the settings made.
- The helper makes, sets up, reads, restores and takes plugins apart on its
  main thread, where plugins expect it; only audio runs on a connection's
  thread. A watch ends the helper (exit status 75) when a plugin holds the
  main thread past its limit, and the launcher (`keep_helper_running`) starts
  it again, so the other plugins do not stay dead for the session.
- The helper is kept out of App Nap, and its audio threads run at the highest
  priority.
- After OK or Cancel the host's effect dialog stays hidden (shown, it sat
  there blank while Audition worked on the sound); a small "Applying ..."
  notice from the helper shows instead, for the run of sound that follows an
  OK within half a minute and goes through clearly faster than it would play
  (`AUBR_NOTE`; so not during playback, a preview, or Audition's background
  mixing of many tracks). If the dialog still exists once the host is idle,
  it is shown again.

Logs, both with the time of day: `bridge.log` (helper: `opened ... in N ms`,
`audio: N blocks of F frames ... inside the plugin`, `slow:`, `stuck:`) and
`bridge-audition.log` (stand-ins: the block size and sample rate the host
sets, how long each run of sound took on the Windows side, timeouts). The
difference between the two is what the trip costs. The launcher keeps the run
before as `*.1.log`, and the problem report's summary lists these lines.

Tests (`bridge/ci-bridge-test.sh`, `tests=bridge` to run it alone): audio
through Apple's low-pass filter by both ways, `SPEED` lines for five block
sizes, and a helper started with `--test-stall` that leaves a block
unanswered, which the stand-in must give up on (`STALL_OK`).

Learned from real use:

- On the owner's Mac, Effects > VST showed only part of a list of about 1100
  stand-ins. Why is not established; the long menu is laid out in columns, and
  columns past the screen edge cannot be reached, which would explain it. In
  the Mac menu bar the whole list is there.
- Many makers ship one plugin as several Audio Units (mono, mono to stereo,
  stereo). Audition files mono-only effects under "Unsupported", so only the
  ones that can run stereo in and out get a stand-in (`layout=` in what
  `--describe` prints; `.all-plugin-variants` in the data folder lists all).
- Nobody is asked to choose makers any more. `plugin-makers.txt` still limits
  the list for those who want that ("Plugins..." in the AuditionM menu, or
  the maintenance menu), which also leaves `.makers-by-hand` beside it. A
  `plugin-makers.txt` without that note is an answer to the old first-start
  question: it is moved aside once (`plugin-makers.txt.before-1.0`) so it
  stops limiting the list.
- Some plugins print their own messages to standard output while loading;
  `--describe` writes its answer to a saved copy of standard output.
- Third-party Audio Units process audio correctly through the bridge (the
  owner used UADx plugins on rc1).
- With rc1, applying "UADx dbx 160 Compressor" froze Audition for good, while
  other UADx plugins worked. The cause is not known: rc1 kept no log of it
  across the restart. The time limits, the main-thread handling and the logs
  above were added for this. With rc2 the owner reports that plugin working
  and plugins faster; no log came with it, so what the freeze was is still
  not known.

## Native windows (`mac/app/`)

Everything the app shows before Audition's own window is drawn by the app's
native part, in the look of the design boards: black waveform display, mint
green `#4fe3a1`, dark glass cards, serif wordmark, level meter along the
bottom edge. Views are placed by hand in flipped coordinates from the boards'
measurements. The glass is drawn by the app (the backdrop out of focus under a
tint), not a system material, so it looks the same on every macOS version.

- The launcher stays in charge. It tells the native part what to show over two
  named pipes in a private temporary folder (`AUDITIONM_UI_DIR`): `ui_send`
  for one-way lines, `ui_request` for questions. `AMApp.m` lists every request;
  `AMPipes.m` explains the pipes. Nothing stays open in the launcher between
  requests, so nothing leaks into Wine or the plugin helper.
- Without `AUDITIONM_UI_DIR` (command-line modes, `AUDITION15_NONINTERACTIVE`)
  the launcher falls back to its osascript dialogs. The smoke and bridge tests
  run that way and are unaffected.
- First run in the native flow: setup window asks for the package (`setup`),
  then `phase prepare`, `install`, `plugins`, then `launching` swaps to the
  splash. A package that fails comes back with `setup-error`. The setup window
  checks a chosen file at once through `launcher.sh --check-package`.
- The microphone question is asked when the launcher sends `mic`, not before
  the launcher starts, so first run opens with the setup window.
- The splash closes when a normal window owned by another process named
  AuditionM is on screen, or 90 seconds after `launching`. The native part then
  hands the foreground to that process and gives up its Dock presence.
- Pictures: `mac/assets/` holds the waveform and the serif wordmark as PNGs
  (rendered from `docs/brand/wave.svg` and from EB Garamond with a headless
  browser); the speaker is `docs/brand/speaker.png`.
- Tests: `.github/workflows/ui.yml` compiles only the native part and takes a
  picture of every window (`--ui-demo <mode>`), then runs the real launcher
  functions against the real windows (`mac/app/ci-flow.sh`). Dispatch it with
  `full=yes` for a real first start of the whole app on a stand-in package.
  Test switches (`AUDITIONM_UI_TEST=1` and friends) are read only then.
- Files opened from Finder: before the launcher starts they are added to its
  arguments (`application:openURLs:` collects them for 0.15 s); after that the
  native part runs `launcher.sh --open` with them, and the shim inside
  Audition takes it from there (see "Files from Finder" under the shim).
- Commands the native part passes straight to the launcher, without becoming
  an app with windows, are listed in `AMIsSession` in `main.m`; a new
  launcher option that starts no session belongs in that list.
- The setup window takes Adobe's installer too (`setup-installer` and
  `progress-installer` in the pictures): no serial field; a note says Adobe's
  installer asks for it in its own window. The phase `installer` keeps step
  two up, reading "In Adobe's installer", with a slower bar.

## Setting up from Adobe's installer

`install_from_source` in the launcher, used by the setup window, by
`--install <source>` and by the maintenance menu. Sources: `Setup.exe` or an
`.msi`; a folder or disc holding one (the `open=` of `autorun.inf` first, then
the `Setup.exe` nearest the top, then an `.msi`); a disc image (`.iso`,
`.cdr`, `.dmg`, `.img`, `.toast`, mounted with `hdiutil` and detached when
done, also on an error). The folder of the installer is given a drive letter
from R on (a `dosdevices` link and `"r:"="cdrom"` under
`HKLM\Software\Wine\Drives`), so the installer sees a CD; the letter is
taken away afterwards. The installer runs through the session app
(`name_session`), so the Dock says AuditionM, and the launcher waits for the
Wine server to go quiet (two hours at most). Then Audition.exe is looked for;
installed elsewhere than the usual folder, a link is made there. Return codes:
1 nothing to install found, 2 no Audition.exe afterwards, 3 the image would
not open. `--check-package` answers 6 for an installer source.

Tested with a stand-in installer (`mac/test/standin-setup.c`) on an `.iso`
made with `hdiutil makehybrid` in the smoke test: it checks it was started
from a CD drive, reads a file from its disc, and writes a placeholder
Audition.exe and a registry value. The owner set up from Adobe's own
installer with the v1.0.0 draft and it worked, so the README now gives it as
the main way; the transfer package is the alternative.

## On a user's Mac

- Data: `~/Library/Application Support/Audition 1.5/` (`prefix/` is the Wine
  prefix, `drives/` backs extra drive letters, `au-cache/` remembers plugins).
- Logs: `~/Library/Logs/Audition 1.5/` (`launcher.log`, `setup.log`,
  `wine.log` for the last run and `wine.1.log` to `wine.5.log`; `shim.log`,
  `menu.log`, `bridge.log` and `bridge-audition.log`, each with the run
  before as `*.1.log`).
- Useful commands (the stub passes arguments to the launcher):
  `--report`, `--import <zip>`, `--install <installer>`, `--no-launch`,
  `--font modern|classic`, `--shim-run <program>`, `--open <file>...` (to
  the Audition already running), `--plugins` (the maker chooser, beside the
  running Audition),
  `--bridge-setup`, `--wine <args>`, `--wine-main <args>`, `--version`.
- Detailed audio logging: create `.detailed-logging` in the data folder.

## Known behaviour and gaps

- Audition 1.5 faults in its own code and exits through its "Shutting Down"
  dialog when asked to record while the Mac has no input device. The app warns
  at startup when there is none.
- The name macOS shows: Wine starts itself again from `lib/wine/x86_64-unix`,
  so macOS would call the running Audition "wine". The launcher sets
  `CFProcessPath` to the session bundle's executable, and a copy of the
  Info.plist sits beside the real loader. On GitHub's Macs the registered
  name, the menu bar title and the Dock tile all read AuditionM. Not yet
  confirmed on a user's Mac.
- A user who keeps the app in the Dock sees two tiles while it runs: the kept
  one, and the session's (seen on GitHub's Mac, `1-menu-bar.png`). And "Keep
  in Dock" chosen on the running tile keeps the small app inside, which
  cannot start Audition by itself: clicking it later does nothing.
  The way out being tried: the running program counted as the app itself
  (`name_session` in the launcher, `AUDITIONM_IDENTITY=app` or
  `.one-dock-tile`). Seen so far (`8-as-the-app-itself.png`): one tile, with
  the running dot under the kept one. But System Events then calls the
  program "background only", the test could not bring it to the front, and
  whether its menu bar shows is not known; the app's Info.plist says
  `LSUIElement`, which is the likely reason. Still to do before this can be
  the default: take `LSUIElement` out of `mac/Info.plist` (the native part
  already makes itself an accessory in code), make the native part's
  fallback in `sessionApplication` skip itself, pass a Dock "Quit" on to the
  session, and handle files opened from Finder in the Mac half as well,
  because with two processes of one app it is not known which of them macOS
  hands them to.
- The Option-key maintenance menu and the maker chooser window have not been
  confirmed on a real Mac.
- Audit for 1.0 (findings fixed): descriptors opened with `O_CLOEXEC` and the
  launcher spawned with `POSIX_SPAWN_CLOEXEC_DEFAULT`, so no pipe end reaches
  Wine or the helper; a side command (`--plugins`, `--report`) is stopped when
  Audition exits; `ui_send` checks the native part is alive before writing;
  `launcher.log` and `setup.log` trimmed past 1 MB; `.setup-unfinished` marks
  an import or installer run that did not finish, so the next start offers
  setup again; time limits on `wineserver -w` and the plugin `--list` calls;
  backups of a started-over prefix kept to the newest two; the bridge port
  per user (`47815 + uid % 1000`); in the helper, plugin input read only
  within the buffer, the shared memory's sizes taken from what this side made,
  an autorelease pool per shared block, the window's observer removed with
  it, a wait instead of a spin when out of descriptors, the descriptor limit
  raised, and the main-thread watch not ending the helper while a plugin's
  own question keeps the main thread turning; in the stand-in, its timer, log
  and Winsock let go when a host unloads it, and settings that grew between
  two asks refused; in autosave, files over 64 MB not compared byte by byte
  and the answer to a save request not raced; menu announcements skipped for
  a second after the program did not answer one; `start.c` frees the
  injected path only once the thread has finished; `package-install.ps1`
  works on 32-bit Windows, includes what Windows kept in VirtualStore, writes
  each key under both WOW6432Node and the plain path, and no longer puts the
  Windows user name in the manifest.
- The report summary reads only `wine.log`; a failed run may be in
  `wine.1.log` if Audition was reopened.

## Road to 1.0

The owner wants one deliberate first public release, 1.0, that feels like a
Mac app, with every Mac plugin reachable and no visible trace of Wine.

1. In-app shim (menu bar, no window menu strip, title bar colour, Dock icon,
   plugins by maker, Mac file window, right-click menus): built, passing on
   GitHub's Macs (macOS 26 and 15) with the stand-in program. Needs a run
   with Audition on the owner's Mac.
2. Native first-run setup, progress and launch splash in place of the script
   dialogs: built (`mac/app/`), every window checked from pictures taken on
   GitHub's Mac. Needs a run on the owner's Mac.
3. Setting up straight from the owner's Audition 1.5 installer and serial
   number, as on the setup screen design: not started. Needs the installer
   to be tried under Wine on the owner's Mac; the transfer package route
   stays as the one known to work.
4. Double-click an audio file or session in Finder to open it: built end to
   end (document types, cold start through the launcher's arguments, a
   running Audition through `--open` and the shim). The hand-over inside the
   program passes with the stand-in; which of its ways Audition takes is for
   the owner's test run to show. Dropping a file on the running Dock tile is
   not handled.
5. From the owner's first run with Audition (rc1: "works, looks great, a
   bit sluggish"): the plugin path made fast and safe against a plugin that
   hangs, menus without a pause, plugins by maker for Audition's real
   layout, a quicker start, and the first entries of the app's own in the
   AuditionM menu. In 1.0.0-rc2, which the owner found working and faster.
6. From the owner's run of rc2, for rc3: long plugin lists in parts that fit
   the screen, a choice of fonts with Bold, and autosave of the sound being
   edited. All pass with the stand-in; none has run with Audition yet.
   Still asked for and not built: autosave for sessions of many tracks
   (Audition has no Save Copy As for them; thinkable: its own Save Session
   on a timer with the file from before kept as a copy, which changes the
   person's own file and so needs their say); a plugin manager that hides
   single plugins, not only makers; a settings window in place of the menus;
   more speed in general. What exactly feels slow outside plugins is not
   known; the logs carry times to find out.
7. For 1.0 (asked for after rc3, where the owner found the lists in parts
   and autosave working): the running tile with the app's icon, Favourite and
   Recent Plugins, recent files in the Dock menu, Sharper Text, setup from
   Adobe's installer or disc, and the audit above. The owner's words about
   right-click menus and opening from Finder ("max out right click menus,
   double clicking the sound session finder") were read as those working;
   the owner later confirmed both, and the installer route, on 1.0.
8. Then: one Dock tile (see "Known behaviour and gaps"), autosave of
   sessions, a plugin manager for single plugins.
9. For 1.1, asked for by the owner: the setup windows in other languages
   (setup form, progress steps, launch splash only; languages not chosen
   yet), following the Mac's language setting, English where untranslated.
   What needs it: the text in `AMSetup.m` and `AMSplash.m`; the "Setting up
   AuditionM" heading, which is a picture (`settingup-white`, EB Garamond,
   which has no Japanese or Chinese); the `setup-error` lines the launcher
   sends (about ten, near `ui_send phase`), which the native part could look
   up by their English text; the splash's status words in `AMApp.m`
   (`shortStatus:`, "Plugins: %ld of %ld"); and `NSMicrophoneUsageDescription`
   (an `InfoPlist.strings` per language). `build.sh` copies no `.lproj` yet.
   The pictures workflow can take each window per language with
   `-AppleLanguages`; check them for text that no longer fits, since views
   are placed by hand.

Wine is LGPL: its name may disappear from everyday use, but the credits
(About window, README) must keep naming it and where its source is. The
project's own code is under the MIT licence (`LICENSE`), the owner's choice
for 1.0. The README's pictures are in `docs/screenshots/`, taken from the
pictures workflow (our own windows) and the shim test (the stand-in
program); no picture of Adobe's own windows goes in the repository.

## Working conventions

- `main` is the working branch; larger pieces are built on `feature/...`
  branches and tested with a manual run of the workflow on that branch
  (`gh workflow run build.yml --ref <branch>`). A build for the owner to try:
  `gh workflow run build.yml --ref main -f draft=v1.0.0-rc1` builds, tests
  and makes a draft release of that name, which only the owner can see and
  download (signed in to GitHub). A draft made this way has no tag in the
  repository; GitHub makes the tag when the owner publishes the draft, and
  the workflow does not start for tags. Do not push tags: a tag is public the
  moment it is pushed. Nothing is public yet by the owner's choice: the first
  public release is to be a deliberate one, published by the owner or on
  their word. Earlier public test releases and their tags were removed.
  Drafts for the owner so far: `v1.0.0-rc1` (from `ac54ed1`, tried with
  Audition), `v1.0.0-rc2` after the owner's first report (tried too),
  `v1.0.0-rc3` (from `7c33a7c`, tried), then `v1.0.0`, meant by the owner as
  the first public release once they publish it themselves. On the owner's
  word the rc drafts and the three old "Audition '04" releases were deleted
  on 2026-12-10, so v1.0.0 is the only release.
- GitHub allows 5000 API requests an hour per account, and other tools using
  the same account draw on it too. Watch builds sparingly: one request a
  minute, never `gh run watch`. When a call is refused, wait for the reset.
- `-f tests=bridge` or `-f tests=shim` runs one test alone, which is the
  quick way to try a change on a real Mac. A run can wait ten minutes and
  more for a machine.
- GitHub's Apple silicon runners are sometimes out of capacity ("job was not
  acquired by Runner"); rerun. Intel runners do not work: Wine setup hangs.
  The workflow builds on `macos-26`, whose Xcode 26 is the first that can
  compile the layered icon; `macos-15` builds with the plain icon, and a tag
  build refuses to go on without the layered one. The `macos-14` label no
  longer exists; a run asked for it is cancelled by GitHub. The account gets
  about two Macs at a time, so runs of two branches queue behind each other.
- The build draws every look of the icon with Xcode's own `ictool` and
  uploads the pictures as the `icon-previews` artifact. On macOS 26 the Dock
  follows System Settings > Appearance > Icon & widget style (Default, Dark,
  Clear, Tinted), not dark mode alone: with Default, Apple's own icons stay
  light in dark mode too, and so does this one. That setting is
  `AppleIconAppearanceTheme` in the global defaults (`RegularDark` for Dark;
  the Dock has to be restarted to pick it up); the shim test switches it for
  one picture, `9-dark-icon-style.png`, where the app's tile is seen dark
  among Apple's dark icons.
- A push that changes only documents does not start a build.
- Every app change costs a user a 300 MB download and a reinstall. Batch
  fixes, and get diagnostic data before building when one command can give it.
- Commands typed into a shell heredoc have had doubled backslashes halved on
  the way in, which has also turned an intended `\0` or `\u2026` into the
  real character. Write such text with the file tools, not through a
  heredoc, and check the bytes afterwards.
- Commit messages end with a `Co-Authored-By` line for Claude.
