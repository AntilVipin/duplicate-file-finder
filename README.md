# Duplicate File Finder

Find and list exact duplicate files inside a folder on a Mac. Files are compared
by their **contents** (SHA-256), not by name — so `IMG_1234.jpg` and
`IMG_1234 (1).jpg` are caught, while two different files that happen to share a
name or a size are not flagged. Scanning only lists what it finds — the one
exception is the native app's "Move Duplicates to Trash…" button, which acts
only after you confirm, and keeps one copy of every file.

There are three ways to use it. All work fully offline and upload nothing.

## Option 1 — Native Mac app (recommended)

**Duplicate File Finder.app** is a real macOS app (SwiftUI, universal for Apple
Silicon + Intel, macOS 13+). No browser, no "upload" dialog — click
**Select Folder…** or drag a folder onto the window. It lists duplicate groups
with full paths, KEEP/DUPLICATE badges, Reveal in Finder, CSV export, copy
paths, and an optional confirmed move-to-Trash.

Two modes (segmented control at the top):

- **Duplicates in folder** — duplicates among the files inside the selected
  folder and its subfolders.
- **Copies across my Mac** — select a source folder; every file in it and its
  subfolders is checked for exact copies elsewhere on the Mac. Search scope:
  **Whole Mac** (your home folder, /Applications, /Users/Shared, and mounted
  external volumes), **Home folder**, or a folder you choose. Results show
  SOURCE files (in the selected folder, always kept) and COPY files found
  elsewhere, with reclaimable space, CSV export (roles `source` /
  `outside_copy`), and **Move Outside Copies to Trash…**. Sealed system
  folders, app bundles, the Photos library, `node_modules`, and (unless you
  tick "Include Library & app data") `~/Library` are not searched inside —
  duplicates there can't or shouldn't be removed. A whole-Mac scan reads file
  sizes first and only hashes size matches, so it stays fast; progress and
  Cancel are shown while it runs.

Build and install it on your own Mac (needs Xcode Command Line Tools):

```
cd mac-app
bash build-mac-app.sh
```

That compiles the Swift source, bundles the app, ad-hoc signs it, and installs
it into `~/Applications`. Because it is built on your Mac, Gatekeeper lets it
run locally with no warnings. A prebuilt `DuplicateFileFinder-mac.zip` is also
provided; if macOS blocks a downloaded copy, right-click → **Open** once, or
just build it yourself with the command above. First scan of Downloads /
Desktop / Documents may ask for folder access — that is macOS privacy
permission; click Allow.

## Option 2 — Mac double-click scanner (full paths, saved report)

Best for large folders.

1. Unzip the share pack and double-click **`DuplicateFinder.command`**.
   - First time only: macOS may say it can't verify the developer. Right-click
     (or Control-click) the file → **Open** → **Open**. You only do this once.
   - If you downloaded the files from GitHub and double-clicking opens the file
     as text instead of running it, open Terminal, type `chmod +x `, drag
     `DuplicateFinder.command` into the Terminal window, and press Enter.
2. Pick the folder to scan in the window that appears. Subfolders are included.
3. A report opens in your browser when the scan finishes. The report and a CSV
   are saved in `~/Desktop/DuplicateFinderReports/` — one folder per scan.

Each duplicate group shows every copy with its full path. The oldest copy is
marked **KEEP**; the rest are marked **DUPLICATE**.

Command-line use (Terminal):

```
./DuplicateFinder.command --folder ~/Pictures --min-size 1048576
./DuplicateFinder.command --help
```

Options: `--out DIR`, `--no-open`, `--min-size BYTES`, `--include-hidden`,
`--include-empty`. It uses only `perl`, which ships with macOS — nothing to install.

## Option 3 — Single-file web tool (no install, any browser)

Open **`duplicate-file-finder.html`** in Safari, Chrome, or any browser, then
click **Select Folder…** or drag a folder onto the page. It works with Wi-Fi off
and makes zero network requests.

- Chrome asks **"Upload N files to this site?"** when you pick a folder. That is
  Chrome's standard wording for folder access, even for a local file. Clicking
  **Upload** only lets the page read those files on your Mac — the page has no
  network code and sends nothing anywhere. Turn Wi-Fi off and it still works.
- Options: ignore hidden files, ignore empty files, minimum size, and which copy
  to mark as **KEEP** (oldest / shortest path / first A–Z).
- Results can be filtered, exported as CSV or a text list, or copied as a list
  of duplicate paths.
- Honest limit: browsers don't reveal a file's full Mac path, so paths are shown
  relative to the folder you picked, and the page can't delete files or reveal
  them in Finder. Use Option 1 when you need full paths.

## How matching works (both versions)

1. Group files by size — unique sizes can't have duplicates.
2. For same-size files, hash a sample (first + middle + last 64 KB).
3. Only files that still match get a full SHA-256 hash of their contents.

That staging keeps scans fast even with big videos, because most files are never
read in full. Hidden files/folders (`.DS_Store`, `.git`, …) and 0-byte files are
ignored by default. Symlinks are not followed.

## Source

- `mac-app/` — native macOS app: `DuplicateFileFinder.swift` (SwiftUI),
  `Info.plist`, `build-mac-app.sh`, `icon.png`. The app binary also has a
  `--scan <folder>` command-line mode used by the tests.
- `src.html` — readable source of the web tool (it is already self-contained).
- `DuplicateFinder.command` — the Mac scanner (perl).
- `test.js` — tests: SHA-256 vectors, grouping logic, and an end-to-end run of
  the Mac scanner on a fixture folder. Run with `node test.js`.
- `build.py` — builds the deliverables into `../your_files/`. Run with
  `python3 build.py`.

To share it with someone, send the single `duplicate-file-finder.html` file, or
the share-pack zip if they want the Mac scanner too.
