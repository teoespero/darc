# darc — Dropbox Archive & Recovery Console

**Technical documentation • User guide • Version 3.3.0**

| Project | Details |
|---|---|
| Author | Teo Espero |
| Release | 3.3.0 |
| Document date | December 30, 2026 |
| Program | `darc.sh` |
| Platform | GNU/Linux (Ubuntu/Debian recommended) |
| Architecture | Bash + embedded Python 3 + rclone + SQLite |
| Interface | Full-screen cyberpunk terminal grid |

> **Purpose:** Create an independent, browsable copy of selected Dropbox files and folders on an external drive, without downloading unchanged files again or automatically deleting historical backups.

This guide describes the actual darc 3.3.0 source. The script is the complete application; the HTML and Markdown versions of this guide are documentation, not additional runtime dependencies.

## 1. Quick start

1. Save `darc.sh` in a directory you own.
2. Open a regular Linux terminal, ideally maximized. Run:

   ```bash
   chmod +x darc.sh
   ./darc.sh
   ```

3. Allow the dependency checker to finish. If missing packages are found, approve installation only if you want darc to install them.
4. Press **S** to select a configured rclone remote, or **N** inside the source dialog to connect a new Dropbox account. Complete Dropbox's official browser authorization.
5. Wait for the read-only inventory to finish. Press **B** to browse and select files or folders, or **A** inside the picker for the entire configured remote. Press **S** inside the picker and confirm.
6. Connect the external drive. Press **M** to mount it if needed. Press **E** to explore it and choose an existing writable folder, or **D** to enter the destination path.
7. Press **R** to start the backup. Watch the current file and overall progress.
8. Press **P** whenever you need to stop. Wait for the paused status before unplugging or unmounting the drive.
9. Press **R** later to resume. After a successful run, press **V** to verify.
10. Press **L** to inspect the log and **Q** to exit. Before disconnecting a removable disk, use the drive manager to unmount and safely eject it.

Run darc as your normal user, not with `sudo ./darc.sh`. Administrator permission is needed only for certain package-management or device operations; the backup itself should use your normal account and its rclone configuration.

```bash
./darc.sh --version    # Show application version
./darc.sh --history    # Show authorship and revision history
./darc.sh --help       # Show command-line usage
```

## 2. System requirements and dependencies

### Required environment

- GNU/Linux with Bash 4 or newer, GNU core utilities and an interactive terminal. The script expects Linux mount and device tools; it is not a native Windows or macOS application.
- Python 3 with the SQLite module available (normally included in Ubuntu/Debian's Python installation).
- A working rclone installation that supports Dropbox, JSON listings and logs, and the configuration commands used by this release.
- Internet access for Dropbox and package installation; a browser for the integrated Dropbox OAuth sign-in.
- A writable destination. An external disk with a suitable filesystem and enough free space is recommended. The free-space guard requires at least 30% user-available space.
- A terminal of at least 36 columns by 22 rows; a wider terminal makes the file grid and full shortcut labels much easier to read.

### Dependency reference

| Dependency / package | Commands or modules used | Purpose |
|---|---|---|
| Bash (`bash`) | Shell builtins, arrays, traps, functions, command substitution | Startup, hotkeys, settings, job lifecycle and dashboard |
| rclone (`rclone`) | `listremotes`, `config`, `lsjson`, `copy`, `check` | Connect to Dropbox, enumerate, copy and verify |
| Python (`python3`) | `python3`; `sqlite3`, `json`, `subprocess`, `signal`, `threading`, `pathlib`, and other standard modules | Embedded worker, inventory, dialogs, drive discovery, state and progress |
| GNU coreutils (`coreutils`) | `fold`, `tac`, `head`, `ln`, `realpath`, `sha256sum`, `date`, `tail`, `tr`, `wc`, `df`, `mktemp`, `mkdir`, `mv`, `chmod`, `cut`, `rm`, `sleep`, `env` | Paths, logs, disk space, hashes, safe temporary files and shell utilities |
| util-linux (`util-linux`) | `findmnt`, `lsblk`, `flock` | Mount identity, disk detection and single-instance lock |
| ncurses utilities (`ncurses-bin`) | `tput` | Terminal dimensions and color capability |
| GNU grep (`grep`) | `grep` | Match remote names and filter shell output |
| UDisks2 (`udisks2`, optional) | `udisksctl` | Mount, unmount, unlock/lock LUKS and safely power off removable disks |
| APT and sudo (conditional) | `apt-get`, `sudo` | Install missing packages on Debian/Ubuntu with administrator approval |

No pip installation, separate Python source file, standalone SQLite command-line program or Dropbox desktop client is required. All Python code is embedded in the Bash script.

### Automatic dependency installation

On startup, `discover_dependencies()` checks the required commands using `command -v`, maps missing commands to packages and removes duplicate package names. A Bash-only dialog works even before Python or rclone is available. If you agree to install missing packages, `bootstrap()` uses APT; it displays stages for updating the package index, installing packages and checking the result. A masked password dialog requests sudo authentication only if needed. These progress percentages represent installation stages, not measured download completion.

If you decline, APT is unavailable, or installation fails, the application stops with a readable message. UDisks2 is checked and offered separately on first use of drive-management features.

For a manual Ubuntu/Debian installation:

```bash
sudo apt update
sudo apt install bash python3 rclone coreutils util-linux ncurses-bin grep
# Optional: external-drive management
sudo apt install udisks2
```

On other Linux distributions, use the appropriate package manager. Automatic installation in this release specifically uses APT.

## 3. Interface and keyboard controls

The dashboard uses the available terminal width and height, framed panels, a folder/file list, a transfer/error panel and one footer row. Its cyan, magenta, yellow, green, grey and red colors distinguish information, shortcuts and processing states. Smaller terminals get abbreviated footer labels rather than a wrapping menu.

The display can follow the folder currently being processed, or let you inspect other folders while work continues. The transfer panel shows the current folder, file, FILE progress, DROPBOX progress, counts, speed and estimated time when available. During metadata crawling, the total is unknown until the crawl finishes.

### File color and status legend

| Marker | Color | Meaning |
|---|---|---|
| `[ .. ]` | Grey | Pending; discovered but not yet processed |
| `[ > ]` | Yellow | Currently transferring or checking |
| `[OK]` | Green | Copy or verification completed |
| `[==]` | Green | Already backed up; unchanged |
| `[!!]` | Red | File encountered an error |

Inventory alone does not establish that a file is already backed up. Green completion is reported from actual rclone events during copy or verification.

### Main shortcuts

| Key | Action |
|---|---|
| **R** or 1 | Run / resume backup |
| **P** or 2 | Pause current backup or verification; pause inventory if that is running |
| **D** or 3 | Destination dialog |
| **M** | Mount and removable-drive manager |
| **E** | Destination folder explorer |
| **S** or 4 | Dropbox/source connection dialog |
| **B** | Browse and select Dropbox files/folders |
| **T** | Refresh the read-only Dropbox inventory, then open the picker |
| **V** or 5 | Verify the selected files against Dropbox |
| **L** or 6 | Toggle newest-first activity log |
| **H** or 7 | Toggle help view |
| **Q** or 8 | Quit safely |
| **F** | Follow the active folder automatically |
| **J / K** or Down / Up | Scroll files in the current folder |
| **[ / ]** or Left / Right | Move to the previous / next folder |
| **X**, Enter or Esc | Dismiss the error panel |

The transfer and error panels do not prevent normal dashboard shortcuts. Source, destination, drive management, selection changes and new jobs are guarded while a backup or verification is active. Pause first and wait for the job to stop. Context-specific dialogs have their own keys: for example, **S** saves a selection when browsing, rather than opening the source connection dialog.

For terminals with limited Unicode or color support:

```bash
DARC_ASCII=1 ./darc.sh
NO_COLOR=1 ./darc.sh
```

The first uses ASCII borders; the second disables dashboard color. Use a UTF-8, color-capable terminal for the intended appearance.

## 4. Connect to Dropbox and select content

### Connect the source

Press **S** on the main grid. darc lists configured rclone remotes in a centered dialog. Use Up/Down or J/K to choose one.

| Key | Action |
|---|---|
| Enter | Check read-only access to the highlighted remote and select it |
| N | Create a new Dropbox remote with a unique name |
| C | Renew authorization of the highlighted Dropbox remote |
| F | Refresh the remote list |
| Q / Esc | Close the dialog |

A new remote can be named `dropbox`. rclone uses OAuth (an authorization flow) in your browser. Sign in and approve access with Dropbox itself, including any required MFA. You should never enter your Dropbox account password directly into darc. Connection progress indicates the authorization and verification stages; it is not a file-transfer progress bar.

If the browser does not open, follow the authorization instructions displayed by the connection dialog, or configure rclone separately before selecting its remote:

```bash
rclone config
rclone listremotes
```

Once access is verified, darc saves the source name and starts a **read-only inventory**. The listing fetches file and folder metadata, not file contents. A destination is not required to perform this scan. On a first connection, when no saved selection exists, the selection dialog opens after the inventory completes. The saved source is scanned again on subsequent launches.

### Select a file, folder, multiple items or everything

Press **B** to open the picker after the inventory is ready. If the inventory is still running, darc opens the picker when it finishes. **T** forces a fresh inventory.

| Key | Action |
|---|---|
| J / K or Up / Down | Move the highlight |
| Space | Toggle the highlighted file or folder |
| Enter | Open a highlighted folder |
| Backspace | Go up one folder; exit search |
| A | Select the entire configured remote, including root-level files |
| C | Clear all selections |
| F | Find names or paths throughout the inventory |
| S | Confirm and save the selection |
| Q / Esc | Cancel without saving changes |

A checked folder includes all its descendants, even deeply nested files and empty subfolders. A checked individual file includes only that file while preserving its relative directory path. Multiple folders and individual files may be combined. Items inherited through a selected parent are included automatically; there is no exclusion mechanism inside a checked parent. To exclude something, uncheck the parent and select the desired children instead.

Selections are saved separately for each rclone remote. A missing or invalid selection never silently means “all.” Choosing all or explicitly selecting a parent means newly discovered descendants can be included when the next backup performs its fresh crawl. If an explicitly selected item disappears or changes between file and folder, darc stops before transfer and requests refreshed selections.

Example: select the folder `Documents/Taxes` and the file `Photos/family.jpg`. darc backs up every item under `Documents/Taxes` and just that photograph; it does not back up the entire `Photos` folder.

## 5. External drive manager and destination explorer

### Mount and safely remove drives

Connect the drive, press **M**, and select the appropriate USB/removable device or partition. The dialog presents device and filesystem information, mount status and capacity when available.

| Key | Action |
|---|---|
| Enter | Browse a mounted filesystem |
| M | Mount the selected filesystem |
| U | Unmount the selected filesystem |
| L | Unlock a LUKS container or lock an eligible unlocked container |
| E | Safely power off/eject the selected physical drive |
| F | Refresh devices |
| Q / Esc | Return to the dashboard |

darc uses `lsblk` and `findmnt` to identify devices, and `udisksctl` to perform supported storage operations. It does not format or partition disks, create LUKS containers, mount arbitrary system disks or force unmount. Non-removable system devices, swap, nested mounts and protected mount paths are guarded. Linux policy authorization and device capabilities still determine whether operations succeed.

LUKS is Linux disk encryption. An already encrypted removable volume can be unlocked using a masked passphrase dialog. The passphrase is supplied to UDisks through standard input rather than a command-line argument. An unlocked volume behaves as a normal mounted filesystem.

### Select and manage destination folders

Press **D** to enter an existing writable path directly, or **E** to browse using the destination explorer. A path such as `/media/teo/ARCHIVE` is only an example; your actual mount point depends on your machine. The application requests explicit `LOCAL` confirmation if selecting the root or home filesystem rather than a separate filesystem.

| Key | Action inside the explorer |
|---|---|
| J / K or Up / Down | Navigate the highlighted directory |
| Enter | Open a folder |
| Backspace | Move to its parent within the permitted filesystem |
| N | Create a new folder |
| R | Rename the highlighted folder without overwriting another |
| D | Permanently delete the highlighted folder after typing DELETE |
| S | Select the current folder as the backup destination |
| F | Refresh the listing |
| Q / Esc | Cancel / return |

**Warning:** Explorer deletion is a deliberate destructive operation, not a move to Trash. Review the folder contents before confirming. This feature cannot be used to delete the managed backup tree or the saved destination through the protected explorer paths. The backup operation itself never propagates Dropbox deletions.

The explorer guards its root, does not follow arbitrary symlinks, prevents traversal into nested mounts and uses a no-overwrite rename operation. darc remembers the canonical destination, mount target, source device and filesystem UUID. If the same drive is remounted at a different location, darc can recognize the UUID and attempt to rebind the saved relative destination. Reconnect the original disk before resuming, not a different drive that happens to have the same mount path.

## 6. Backup layout, resume and verification

### Where your backup is stored

For each configured source, darc constructs a separate archive under your selected destination. The source label is sanitized, and a 12-character SHA-256 prefix differentiates remotes with otherwise similar names.

```text
<chosen destination>/
└── Dropbox-Vault/
    └── <remote-label>-<12-character hash>/
        ├── Files/
        │   ├── Documents/
        │   └── Photos/
        └── Versions/
            └── <backup run timestamp>/
                └── Documents/
                    └── report.pdf
```

- **Files/** contains ordinary file copies, preserving their relative folder structure. Read them directly with your file manager, without darc or an active Dropbox subscription.
- **Versions/** receives older destination versions when a changed source file replaces them. Each run uses a unique timestamp, including nanoseconds.
- A Dropbox deletion is **not** propagated to the archive. A previously backed-up file may remain in Files even when it is no longer in Dropbox or selected.
- Versions are not full snapshots. They contain prior copies of replaced files; unused data is not pruned automatically. Plan for growth and manage archive retention independently.

### Why the app remembers completed backups

darc does not rely on a fragile “downloaded files” list to decide what to transfer. Every run asks rclone to compare the current source with the existing destination. rclone skips files it determines are unchanged, ordinarily using file size, modification time and available backend capabilities. New or changed files are copied and completed unchanged files are not downloaded again under normal comparison behavior.

The SQLite database records what happened during the current job, and the settings persist across launches, but the **existing Files directory** is the durable basis for incremental backup. Moving to a different empty destination naturally requires new downloads.

### Pause, resume, and recovery

**P** sends a graceful stop request to the worker, which relays termination to the active rclone process. darc retains completed copies and marks interrupted active rows as pending. When you press **R**, a new run performs a fresh crawl and compares the files already in place. There is no promise of resuming an individual download at the same byte offset; a partially transferred file may restart.

Quit using **Q** for orderly shutdown. If the application or machine is unexpectedly stopped, startup recognizes a saved Running, Verifying or Stopping status as interrupted. Reconnect the correct drive, then run again. Wait for active work to stop before unmounting or powering off.

### Verify the archive

After copying, press **V**. Verification uses `rclone check --one-way` with the current selection against the Files tree. It compares supported hashes and sizes according to the available backend features. Source files missing from or differing in the backup are problems; extra destination files are allowed because darc retains previous content and does not synchronize deletions.

If verification fails, review the error dialog and log. Correct the cause, rerun the backup and verify again. Verification is not a proof that every historic version is intact, nor a substitute for a test restore.

### Recover a file

Open the appropriate file under Files on the backup drive. For an older retained version, locate it under Versions and the relevant run timestamp. Copy that file to a separate recovery folder before editing or uploading it. darc does not provide an automatic restore-to-Dropbox function, so restoration to the cloud is a separate intentional operation.

## 7. Drive-space protection

The guard measures available space with GNU `df -B1 --output=size,avail` and uses bytes available to the normal user, excluding filesystem-reserved blocks.

```text
Available percentage = available bytes / total bytes × 100
Allow backup only when available bytes × 100 >= total bytes × 30
```

For a 1 TB volume, a minimum of roughly 300 GB must be available. The exact comparison uses bytes, so 30% is allowed but anything below is blocked. The displayed percentage may be rounded.

Before a copy starts, darc blocks it if the available-space reading is below 30% or cannot be obtained reliably. A worker-side monitor checks again during the crawl and backup, approximately once per second, and requests termination if the guard trips. The dialog explains how much space remains and what to do next. Free space or use a larger disk, then press **R**.

This is a protective reserve, not an advance calculation of whether every selected file will fit. A large transfer or another process can consume space before the next check and stop request takes effect. A drive at exactly 30% may fall below the threshold as soon as data is written. Version retention also consumes additional space. Verification and metadata inventory do not copy data into the archive and are not subject to the backup-space preflight.

## 8. Logs, error dialogs and local state

### Activity log format

All user-facing job and drive-manager log events use local date and time:

```text
date/time: action: result
```

Illustrative entries (newest first):

```text
2026-12-30 21:45:18: BACKUP: Completed successfully
2026-12-30 21:45:15: COPY Documents/report.pdf: Copied (new)
2026-12-30 21:45:12: SKIP Photos/family.jpg: Already backed up; unchanged
2026-12-30 21:45:03: SCAN: Started listing remote folders and files
```

Press **L** for the activity-log view. The stable `darc.log` link refers to the latest backup, verification or space-guard log, when available. A metadata scan has its own inventory log. The worker appends to a chronological private journal and publishes a reversed version with `tac` and an atomic replacement. Publication is batched during large jobs (roughly every 2, 10 or 30 seconds according to journal size), with a final publication at job completion. It is therefore not an exact instant-by-instant feed of every event.

### Stored files

For standard XDG defaults, darc uses the following locations. The inherited name `dropbox-vault` is intentional for compatibility with earlier releases.

| Location | Purpose |
|---|---|
| `~/.config/dropbox-vault/settings` | Saved source, destination, mount target, mount source and filesystem UUID; five literal lines |
| `~/.local/state/dropbox-vault/last-run` | Last status, job log path, source and destination |
| `~/.local/state/dropbox-vault/selections/<hash>.json` | Saved per-remote selection; full source-name SHA-256 hash |
| `~/.local/state/dropbox-vault/inventory/<hash>.sqlite3` | Read-only metadata inventory cache; refreshed on a new scan |
| `~/.local/state/dropbox-vault/inventory/<hash>.log` | Metadata crawl activity log |
| `~/.local/state/dropbox-vault/logs/<run>-backup.log` | Individual backup activity log |
| `~/.local/state/dropbox-vault/logs/<run>-verify.log` | Individual verification activity log |
| `~/.local/state/dropbox-vault/logs/<run>-space-guard.log` | Refused backup due to insufficient or unknown free space |
| `~/.local/state/dropbox-vault/logs/<run>-backup.sqlite3` | Per-job inventory, progress and file state (verification has its own database as well) |
| `~/.local/state/dropbox-vault/darc.log` | Stable link to latest job or guard activity log |
| `~/.local/state/dropbox-vault/drive-manager.log` | Device, connection and explorer actions |
| `~/.local/state/dropbox-vault/ui-diagnostics.log` | Unexpected application diagnostics |
| `~/.local/state/dropbox-vault/lock` | Single-instance lock file |

Other generated files include job/inventory `.diagnostics`, temporary filter and journal files, and SQLite WAL/SHM files. Do not delete or modify them during a job. When XDG_CONFIG_HOME or XDG_STATE_HOME is set, darc uses the corresponding base path instead.

For the default state path, use these from a separate terminal:

```bash
head -n 30 ~/.local/state/dropbox-vault/darc.log
ls -lt ~/.local/state/dropbox-vault/logs/
head -n 30 ~/.local/state/dropbox-vault/drive-manager.log
```

Detailed logs can contain filenames, paths, remote names and error messages. Inspect and redact them before sharing.

### Common problems and next actions

| Error / symptom | What to do |
|---|---|
| Dropbox listing failed or folders do not appear | Use T to refresh, or S to recheck the source; reconnect with C if authorization expired. Make sure the configured remote exposes the required root. |
| Remote authorization expired | Reconnect the Dropbox remote in the source dialog or repair it via rclone config. Complete browser login and MFA. |
| No selection | Press B, mark desired items, then S to save and confirm. |
| Selected item changed or is missing | Press T, check the new inventory, then B/S to save a corrected selection. |
| Drive unavailable, changed identity or read-only | Pause, reconnect the correct disk, use M to mount, then D or E to choose a writable destination if necessary. |
| Below 30% free space / cannot measure space | Free space or connect a larger drive; ensure df can read it, then R. |
| Network timeout or rate limit | Check connectivity; allow rclone retries or retry later. |
| Access blocked | Check Dropbox permissions and destination ownership/write access. |
| Verification mismatch or missing copy | Inspect the log and file; retry the backup or repair the copy, then V again. |
| Another instance is running | Close the other darc process normally; do not arbitrarily delete the lock file. |
| Installation / authorization failure | Read the startup dialog and indicated installer log. Install dependencies manually or ask the system administrator. |
| Display is too small / corrupted | Maximize the terminal; use DARC_ASCII=1 if Unicode borders do not display properly. |

Error dialogs translate common rclone or Linux error patterns into a title, plain-language detail, suggested action and affected item. Unrecognized errors use a fallback message; consult the technical diagnostics as needed.

## 9. Code architecture and execution flow

darc is one Bash script containing a Python heredoc named `DARC_ENGINE`. The shell acts as the application controller; the Python process handles structured data, background work and local storage dialogs. The following map describes the relationship between these components.

```text
                      darc.sh
                         |
           +-------------+--------------+
           |                            |
    Bash controller              Embedded Python 3
    startup / hotkeys            engine() / DARC_ENGINE
    state / dashboard                   |
           |                +-----------+------------+
           |                |                        |
           |            Worker process          Dialog process
           |            scan/copy/check         picker/drive/source
           |                |                        |
           +------- SQLite snapshots          lsblk / findmnt /
                            |                 udisksctl / rclone config
                           rclone
                            |
                      Dropbox remote
                            |
                       External disk
                   Files/ and Versions/
```

### Main code sections

| Code section | Responsibility |
|---|---|
| Header and global variables | Author, revisions, APP/VERSION, XDG paths, source/destination, state flags and color configuration |
| `engine()` / `DARC_ENGINE` | Launch embedded Python via standard input, dispatch internal operations |
| `usage()` and argument dispatch | Help, version, revision history and internal worker/dialog entry points |
| `bootstrap()`, `discover_dependencies()`, `boot_sudo()`, `apt_stage()` | Detect dependencies; request permission, authenticate and install |
| `unlock_rclone_config()` | Detect encrypted rclone configuration; prompt for password locally |
| `save_config()`, `load_config()`, `save_state()`, `load_state()` | Persist settings and restart status using literal text and atomic replacement |
| `destination_ok()`, `refresh_preferred_mount()`, `prepare_tree()` | Check correct drive identity and safely prepare archive directories |
| `choose_source()`, `source_dialog()` | Configure/verify a remote, save it and trigger an inventory |
| `start_inventory()`, `poll_inventory()`, `browse_selection()` | Start and monitor source scan; load the selection picker |
| `folder_picker()`, `read_selection()`, `make_selection_filter()` | Browse folders, store selections, validate them, construct rclone rules |
| `start_job()`, `worker()`, `request_pause()`, `poll_job()` | Create, run, stop and monitor backup or verify jobs |
| `space_status()`, `space_preflight()` | Calculate available space; refuse or stop unsafe copy jobs |
| `open_db()`, `insert_item()`, `set_file()`, `snapshot()` | Maintain the SQLite inventory and convert data to UI-friendly snapshots |
| `explain_error()`, `report_error()`, `raise_error()` | Map technical failures to useful error dialogs |
| `Terminal`, `storage_ui()`, `drive_manager()` | Render dialogs and operate allowed local storage devices |
| `show_grid()`, `present_grid()`, `footer_menu()`, `draw_dialog()` | Render responsive full-screen terminal, one-row menu and progress panels |
| `stop_and_wait()`, `cleanup()` | Shut down background work and restore terminal state |

### Step 1 — Bootstrap and persistent settings

The source begins with:

```bash
set -u
set -o pipefail
umask 077
APP="darc"
VERSION="3.3.0"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/dropbox-vault"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dropbox-vault"
```

`set -u` detects unexpected references to unset shell variables; `pipefail` makes pipeline failures visible. `umask 077` restricts newly created private state files to the owner by default. darc checks that standard input and output are interactive terminal devices, installs only approved missing packages, creates private state directories and uses `flock` to avoid concurrent instances using the same state. It restores existing settings and an interrupted run status without executing settings as shell code.

### Step 2 — Source inventory

The Bash controller launches the same script in its internal worker mode with the operation `scan`. That dispatches to Python's `worker()` and uses a separate per-remote database and log. The underlying read-only command is equivalent to:

```bash
rclone lsjson dropbox: --recursive --no-mimetype --no-modtime --log-level ERROR
```

`listing_records()` incrementally decodes the JSON array instead of needing to hold the entire listing in memory. It rejects incomplete or malformed listings. `insert_item()` creates rows for discovered entries and their parent folders. The worker periodically commits batches to SQLite; the UI can read them while discovery continues.

The entire configured remote is inventoried during source browsing. During a backup or verification, a fresh crawl applies the saved selection's filters and checks that explicitly chosen paths still exist with the expected type.

### Step 3 — Selection persistence and recursive filtering

A simplified example of the actual per-remote JSON format is:

```json
{
  "source": "dropbox:",
  "mode": "items",
  "items": [
    {"path": "Documents/Taxes", "dir": true},
    {"path": "Photos/family.jpg", "dir": false}
  ]
}
```

For a full remote selection the mode is `all`, with an empty items list. Selected paths are relative to the remote root. The script rejects malformed paths and selections for a different source. The picker atomically replaces the selection file when saving.

The selected example becomes the following rclone filter rules:

```text
+ /Documents/Taxes/
+ /Documents/Taxes/**
+ /Photos/family.jpg
- **
```

The leading slash anchors matches to the remote root, the recursive rule includes folder contents, and the final rule excludes the unselected remainder. The real code escapes glob metacharacters and whitespace when constructing these rules. Each filtered job uses a private temporary file passed to `--filter-from`; the same rules govern the job's crawl, copy and verification. For mode `all`, no filter file is applied.

### Step 4 — Validate the destination, then transfer

`start_job()` checks the source, destination identity, saved selection and free space before creating an archive. The worker holds the destination as its working directory to discourage accidental normal unmount and rechecks mount identity following the crawl. A distinct named run supplies the backup-version directory.

This command illustrates the rclone copy operation used in the worker (substitute the actual paths and timestamp):

```bash
rclone copy dropbox: "/path/to/profile/Files" \
  --backup-dir "/path/to/profile/Versions/RUN_TIMESTAMP" \
  --create-empty-src-dirs \
  --transfers 4 --checkers 8 \
  --use-json-log --log-level DEBUG --stats 1s --stats-one-line
```

For a selective job, it additionally supplies `--filter-from`. `copy` makes additions and updates without removing unmatched destination files. `--backup-dir` retains replaced versions; `--create-empty-src-dirs` preserves selected empty directories where supported. Four concurrent transfers and eight checkers may operate, so work is not necessarily in strict folder-by-folder order. The UI follows one reported active file and folder, not a serial queue of every transfer.

The verification path substitutes:

```bash
rclone check dropbox: "/path/to/profile/Files" \
  --one-way --checkers 8 \
  --use-json-log --log-level DEBUG --stats 1s --stats-one-line
```

Use the application's R and V actions for normal operations; the examples explain the internal commands rather than replace the app's safety checks.

### Step 5 — Database schema and progress

Each job's SQLite database is opened in write-ahead logging (WAL) mode so that the worker can update state while the dashboard reads it.

| Table | Fields | Meaning |
|---|---|---|
| entries | path (primary key), parent, name, is_dir, size, state, percent | One row per discovered file/folder, hierarchy, byte size, processing status and percentage |
| meta | key (primary key), value (JSON) | Current phase, source, focused folder/file, latest statistics, errors, crawl completion |

The worker parses rclone JSON statistics and logs. Transfer/check events update ACTIVE states; messages beginning with Copied mark successful copies DONE; Unchanged skipping marks SKIP; verification OK marks checked files DONE. Errors mark affected entries ERROR and update the latest error metadata. Interrupted active entries become pending. An overall successful process does not fabricate missing individual file events.

The dashboard's two progress measures have distinct meanings:

- **FILE** is the percentage and processed bytes of the current reported file, when available.
- **DROPBOX** is the accounted bytes of the selected inventory divided by its total byte size. It includes DONE and SKIP bytes plus the reported fraction of active file bytes. If all files are zero-size, completed file count is used instead. It is not the amount freshly downloaded, or the total account's quota if you selected a subset.

The total remains unknown until the crawl finishes. A 100% bar is not displayed merely because a metadata scan finished. During verification, statistics describe checking rather than downloading. The overall display may not reach 100% if individual events were unobserved; review the job result and verification log as well.

### Step 6 — Non-flickering terminal rendering

`show_grid()` builds a frame using `tput` dimensions. `present_grid()` compares the new rows against the previous frame and cursor-addresses only changed rows, instead of clearing the screen on every refresh. Full repaint is reserved for changes such as terminal resize or dialog transitions. The Python dialog renderer also manages overlays and restores the saved background. This reduces flicker and reflow, though resizing, animated progress or different terminal emulators can still cause visible changes.

The main loop uses timed single-key reads while supervising the independent worker. This allows the interface to process Pause, Follow, Log and other allowed actions while transfers continue. Worker-side space monitoring runs in a Python thread. Source, destination and storage dialogs are intentionally guarded during active jobs to avoid changing a running job's configuration.

### Step 7 — Error handling and cleanup

Signals (SIGTERM, SIGINT, SIGHUP) set the worker's stop flag and terminate the active child. The worker commits final state, publishes logs and cleans its temporary filter. `poll_job()` interprets the exit status: normal completion, a requested pause, a space-guard stop or failure. `cleanup()` waits for active jobs, restores cursor and terminal state and leaves the backup and persistent settings available for the next launch.

## 10. Security, reliability and limitations

- Dropbox login takes place through the official browser-based OAuth flow. rclone stores the authorization in its own configuration, not darc's five-line settings file. The scope and security of that authorization depend on rclone's configuration.
- The application masks sudo, encrypted rclone configuration and LUKS password inputs. The rclone configuration password is used through the session environment when necessary. Do not expose that environment to untrusted software or run the program as another user.
- New app state is private by default. The filesystem holding the archive ultimately controls access to backed-up files. Files on a conventional external drive are not encrypted by darc; use an appropriately encrypted filesystem or configured encryption workflow if required.
- Device discovery, mount identity checks and protection against symlinks reduce accidental writes to the wrong storage. They do not make a forced disconnect or damaged disk safe. Do not unplug a working drive.
- The program copies content exposed through the selected remote. It does not guarantee export of every Dropbox-specific feature such as shared-link metadata, comments, cloud-only document features, permissions, account settings or cloud version history. Team folders or access-limited content depend on the remote's configuration.
- A backup is not an atomic cloud snapshot: files may change between the crawl and the transfer. Choose a quiet period and verify; rerun if necessary.
- File and directory names, filesystem capabilities, local modification times, backend differences, network errors and rclone version differences may affect behavior. A compatibility error should be corrected rather than bypassed.
- darc keeps older versions of replaced copies and does not automatically prune them. It does not include a retention scheduler, automatic restore, continuous monitoring or a scheduled unattended backup service.
- Maintain another independent backup where practical. Disconnect an external backup when not in use, and periodically open or restore sample files to confirm recoverability. A verification pass checks the selected current source, not every archived older version.
- This guide documents source behavior; real Dropbox authorization, hardware compatibility and filesystem policies must be verified on your own machine.

## 11. Revision history

All listed program revisions are attributed to **Teo Espero**, as specified in the script header.

| Date | Version | Changes |
|---|---|---|
| 2026-12-30 | 1.0.0 | Incremental backup, remembered destination, pause/resume |
| 2026-12-30 | 2.0.0 | Folder crawl, live file states, cyberpunk terminal interface |
| 2026-12-30 | 2.2.0 | Progress/error dialogs, single-row hotkeys, newest-first logs |
| 2026-12-30 | 2.4.0 | 30% reserve guard, dependency installer, password dialogs |
| 2026-12-30 | 3.0.0 | Drive manager, LUKS unlock, safe eject, destination explorer, create/rename/delete, UUID recognition, audit log |
| 2026-12-30 | 3.1.0 | Full-screen box grid, differential redraw, resize-aware layout |
| 2026-12-30 | 3.2.0 | Centered destination, mount, explorer and source dialogs; in-dialog input, browser OAuth and progress; prompts and shutdown in UI |
| 2026-12-30 | 3.3.0 | Read-only source inventory on connection, multi-select files/folders, saved per-remote selection, selective recursive backups |

**Documentation release:** 3.3.0 — December 30, 2026.

**darc** — Dropbox Archive & Recovery Console • Author: Teo Espero
