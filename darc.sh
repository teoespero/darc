#!/usr/bin/env bash
# darc — a non-destructive, restartable Dropbox archive console.
# Author: Teo Espero
#
# REVISION HISTORY (author: Teo Espero)
# 2026-12-30  1.0.0  Incremental backup, persistent destination, pause/resume.
# 2026-12-30  2.0.0  Folder crawl, live file states, cyberpunk terminal UI.
# 2026-12-30  2.2.0  Progress/error dialogs, single-row hotkeys, newest-first logs.
# 2026-12-30  2.4.0  30% free-space guard, dependency installer, password dialogs.
# 2026-12-30  3.0.0  Drive manager, LUKS unlock, safe ejection, destination explorer,
#                     folder creation/rename/deletion, UUID recognition and audit log.
# 2026-12-30  3.1.0  Full-screen box grid, differential redraw, resize-aware layout.
# 2026-12-30  3.2.0  Centered destination, mount, explorer and Dropbox connection dialogs;
#                     secure in-dialog input, browser OAuth and connection progress;
#                     all application prompts, logs, errors and shutdown stay in the UI.
# 2026-12-30  3.3.0  Read-only Dropbox inventory at connection, multi-select folders/files,
#                     persistent per-remote selections and selective recursive backups.
#
# ARCHITECTURE: Bash manages the terminal, configuration and job lifecycle.
# Embedded Python uses only the standard library to supervise rclone, maintain
# an SQLite crawl inventory, calculate progress, and manage the local explorer.
# Existing backups remain independent files, readable without darc.
# Requires Bash 4+, Python 3 (standard library only), rclone and GNU/Linux.
set -u
set -o pipefail
umask 077

APP="darc"
VERSION="3.3.0"
SCRIPT_PATH="${BASH_SOURCE[0]}"
# Keep the original Dropbox Vault settings and data layout for seamless upgrades.
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/dropbox-vault"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dropbox-vault"
CONFIG="$CONFIG_DIR/settings"
STATE="$STATE_DIR/last-run"
SOURCE=""
DEST=""
MOUNT_TARGET=""
MOUNT_SOURCE=""
MOUNT_UUID=""
STATUS="Ready"
JOB_PID=""
JOB_KIND=""
JOB_LOG=""
JOB_RUN=""
# Inventory is independent of the backup job and does not need a destination.
SCAN_PID=""
SCAN_LOG=""
SCAN_STATUS="Not scanned"
SCAN_VIEW=0
OPEN_PICKER=0
SELECTION_FILE=""
SELECTION_LABEL="Not selected"
PAUSE_REQUESTED=0
NOTICE=""
WIDTH=80
CYAN='' GREEN='' YELLOW='' RED='' RESET='' BOLD='' MAGENTA='' GREY='' BLUE='' DIM=''
FOLLOW=1
FOLDER_INDEX=0
FOLDER_OFFSET=0
VIEW=tree
ERROR_VISIBLE=0
ERROR_TITLE=""
ERROR_DETAIL=""
ERROR_ACTION=""
ERROR_ITEM=""
LAST_ERROR=""

# Internal worker and snapshot use an embedded Python standard-library helper.
# The user still runs one Bash script; no pip packages or separate files needed.
engine() {
  exec python3 - "$@" <<'DARC_ENGINE'
# Embedded Python 3 standard-library companion: crawl, supervise rclone,
# persist file state in SQLite, and render compact machine-readable snapshots.
import os, sys, json, sqlite3, subprocess, signal, time, math, datetime, unicodedata, threading
from pathlib import Path

def clean(value):
    return "".join(c if c.isprintable() and c not in "\t\r\n" else "?" for c in str(value))

def human_bytes(value):
    value = max(0, float(value or 0))
    for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
        if value < 1024 or unit == "PiB":
            return (f"{value:.0f}" if unit == "B" else f"{value:.1f}") + " " + unit
        value /= 1024

def space_status(path):
    """Use actual user-available bytes (excluding filesystem reserved blocks).
    Compare integer bytes exactly, so 30% is allowed but 29.999% is not.
    """
    try:
        raw=subprocess.check_output(["df","-B1","--output=size,avail","--",path],
            text=True,stderr=subprocess.DEVNULL,timeout=3,env={**os.environ,"LC_ALL":"C"})
        total,available=map(int,raw.strip().splitlines()[-1].split())
        if total<=0 or available<0: return ("unknown","--","--")
        percent=min(100,available*100//total)
        return ("low" if available*100<total*30 else "ok",str(percent),human_bytes(available))
    except (OSError,ValueError,IndexError,subprocess.SubprocessError):
        return ("unknown","--","--")

def space_error(status, percent, amount):
    if status=="low":
        return ("Backup drive below 30% free",f"Only {percent}% ({amount}) is available. At least 30% is required.",
                "Free space or choose a larger destination, then press R to resume.")
    return ("Cannot confirm free drive space","darc could not reliably measure available space.",
            "Check the destination drive, then press R to resume.")

def eta(value):
    if value is None: return "--"
    seconds = max(0, int(value))
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{h}h {m:02}m" if h else f"{m:02}m {s:02}s"

def open_db(path):
    conn = sqlite3.connect(path, timeout=4)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.executescript("""
      CREATE TABLE IF NOT EXISTS entries (
       path TEXT PRIMARY KEY, parent TEXT NOT NULL, name TEXT NOT NULL,
       is_dir INTEGER NOT NULL, size INTEGER NOT NULL DEFAULT 0,
       state TEXT NOT NULL, percent INTEGER NOT NULL DEFAULT 0);
      CREATE INDEX IF NOT EXISTS idx_parent ON entries(parent,is_dir,path);
      CREATE INDEX IF NOT EXISTS idx_state ON entries(state,is_dir);
      CREATE INDEX IF NOT EXISTS idx_dirs ON entries(is_dir,path);
      CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
    """)
    conn.commit()
    return conn

def set_meta(db, key, value):
    db.execute("INSERT OR REPLACE INTO meta VALUES (?,?)", (key, json.dumps(value)))

def get_meta(db, key, default=None):
    row = db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
    return json.loads(row[0]) if row else default

def insert_item(db, path, directory, size=0):
    parent, _, name = path.rpartition("/")
    # Root is a separate virtual folder; ancestors make new file events browsable.
    if path and parent:
        insert_item(db, parent, True)
    db.execute("INSERT OR IGNORE INTO entries VALUES (?,?,?,?,?,?,?)",
               (path, parent, name or "/", int(directory), max(0, int(size or 0)),
                "DIR" if directory else "PENDING", 0))

def set_file(db, path, state, percentage=0, size=None):
    if not isinstance(path, str) or not path or path.startswith("/") or "\0" in path:
        return
    exists = db.execute("SELECT is_dir,state FROM entries WHERE path=?", (path,)).fetchone()
    if exists and exists[0]: return
    if not exists: insert_item(db, path, False, size or 0)
    elif isinstance(size,(int,float)) and size>=0:
        db.execute("UPDATE entries SET size=? WHERE path=?",(int(size),path))
    if state == "ACTIVE" and exists and exists[1] in ("DONE", "SKIP"): return
    db.execute("UPDATE entries SET state=?,percent=? WHERE path=? AND is_dir=0",
               (state, max(0, min(100, int(percentage))), path))
    set_meta(db, "focus", path.rpartition("/")[0]); set_meta(db, "file", path)

def explain_error(message, kind="backup"):
    """Translate common rclone/Linux errors into plain language and a next step."""
    m=str(message).casefold()
    if any(x in m for x in ("no space left", "disk full", "enospc", "not enough space", "insufficient disk")):
        return ("Backup drive is full", "There is not enough free space on the selected drive.",
                "Free up space or choose a larger drive, then press R to resume.")
    if any(x in m for x in ("invalid_grant", "invalid_access_token", "expired_access_token", "invalid token", "token expired", "oauth", "unauthorized", "authentication failed", "401 unauthorized")):
        return ("Dropbox login needs attention", "The remote rejected the saved sign-in.",
                "Reconnect the remote using rclone config, then press R to resume.")
    if any(x in m for x in ("permission denied", "access denied", "403 forbidden", "read-only file system", "operation not permitted", "insufficient_scope")):
        return ("Access blocked", "A file or folder cannot be accessed with the current permissions.",
                "Check remote permissions and whether the backup drive is writable.")
    if any(x in m for x in ("too many requests", "rate limit", "ratelimit", "429", "too_many_requests")):
        return ("Remote is busy", "The cloud service is limiting how quickly requests can be made.",
                "Allow automatic retries or wait a few minutes before resuming.")
    if any(x in m for x in ("timeout", "timed out", "connection reset", "connection refused", "no such host", "network is unreachable", "temporary failure", "502", "503", "504", "i/o timeout")):
        return ("Connection problem", "The network or remote service is not responding reliably.",
                "Check your internet connection and allow retries, or press R later.")
    if any(x in m for x in ("hash mismatch", "sizes differ", "size mismatch", "hashes differ", "corrupted on transfer", "different hash", "differ")) and kind=="verify":
        return ("Backup file does not match", "A backup file differs from the remote version.",
                "Review the log for the file, then repair the copy and verify again.")
    if any(x in m for x in ("not found", "no such file", "does not exist", "directory missing", "path/not_found")):
        if kind=="verify":
            return ("Backup file missing", "A file required for verification is missing.",
                    "Resume the backup, then run verification again.")
        return ("File or folder missing", "A file or folder may have moved or been removed.",
                "Check the selected drive and remote folder, then resume.")
    if any(x in m for x in ("input/output error", "i/o error", "device not configured", "stale file handle", "filesystem")):
        return ("Drive or filesystem problem", "The storage device could not reliably read or write data.",
                "Safely check the drive and reconnect it before resuming.")
    if "quota" in m:
        return ("Storage limit reached", "The cloud service or storage account reported a quota limit.",
                "Check available space or account limits, then retry.")
    return ("Backup needs attention" if kind=="backup" else "Verification needs attention",
            "A file or folder could not be processed. Completed copies are retained.",
            "Press L for the technical details, correct the cause, then retry.")

def report_error(db, message, kind, item=""):
    title, detail, action=explain_error(message,kind)
    if kind=="scan":
        title="Dropbox listing failed"
        action="Press T to retry the listing, or S to reconnect Dropbox."
    last=get_meta(db,"error",{})
    current={"title":title,"detail":detail,"action":action,"item":str(item or "")}
    if any(last.get(key)!=value for key,value in current.items()):
        current["id"]=str(time.time_ns())
        set_meta(db,"error",current)
    db.commit()

def tail_text(path):
    try:
        with open(path,"rb") as stream:
            stream.seek(0,2); stream.seek(max(0,stream.tell()-8192))
            return stream.read().decode("utf-8","replace")
    except OSError: return ""

def read_selection(path,source):
    """Read a literal, per-remote selection. Invalid/missing never means all."""
    with open(path,encoding="utf-8") as f: data=json.load(f)
    if not isinstance(data,dict) or data.get("source")!=source:raise ValueError("Selection belongs to a different remote.")
    if data.get("mode")=="all":return True,{}
    items=data.get("items")
    if data.get("mode")!="items" or not isinstance(items,list) or not items:
        raise ValueError("No files or folders selected.")
    chosen={}
    for item in items:
        if not isinstance(item,dict):raise ValueError("Invalid selection.")
        name=item.get("path");directory=item.get("dir")
        if (not isinstance(name,str) or not name or not isinstance(directory,bool) or
            any(x in name for x in ("\r","\n","\0")) or
            any(part in ("",".","..") for part in name.split("/"))):
            raise ValueError("Invalid or unsupported selected path.")
        chosen[name]=directory
    return False,chosen
def selection_label(path,source):
    all_items,items=read_selection(path,source)
    if all_items:return "ALL Dropbox"
    dirs=sum(items.values())
    return f"{dirs} folder(s), {len(items)-dirs} file(s)"
def literal_glob(path):
    # rclone filter patterns are not shell paths. Quote glob metacharacters;
    # bracket whitespace so a trailing space survives filter-file trimming.
    return "".join("["+c+"]" if c in (" ","\t") else "\\"+c if c in "\\*?[]{}" else c for c in path)
def make_selection_filter(path,source,filter_path):
    all_items,items=read_selection(path,source)
    if all_items:return [],items
    # Anchored exact paths preserve the original tree. Selected directories
    # include their entire subtree and empty folders; files match only themselves.
    with open(filter_path,"x",encoding="utf-8") as f:
        for name,directory in sorted(items.items()):
            pattern="/"+literal_glob(name)
            if directory:f.write("+ "+pattern+"/\n+ "+pattern+"/**\n")
            else:f.write("+ "+pattern+"\n")
        f.write("- **\n")
    return ["--filter-from",filter_path],items

def listing_records(stream):
    """Incrementally parse rclone's JSON array (including multiline/minified
    output). No silent 'empty folder' if the returned JSON is malformed."""
    decoder=json.JSONDecoder();buf="";started=False;ended=False
    for line in stream:
        buf+=line
        if len(buf)>64*1024*1024:raise ValueError("Remote listing returned an excessively large JSON record.")
        while True:
            buf=buf.lstrip()
            if not buf:break
            if not started:
                if buf[0]!="[":raise ValueError("Remote listing is not a JSON array.")
                started=True;buf=buf[1:];continue
            if ended:
                if buf.strip():raise ValueError("Unexpected content in remote listing.")
                break
            if buf[0]==",":buf=buf[1:];continue
            if buf[0]=="]":ended=True;buf=buf[1:];continue
            try:item,idx=decoder.raw_decode(buf)
            except json.JSONDecodeError:break
            buf=buf[idx:]
            if not isinstance(item,dict) or "Path" not in item:raise ValueError("Remote listing returned an invalid entry.")
            yield item
    if not started or not ended or buf.strip():raise ValueError("Remote listing was incomplete.")

def worker(kind, source, root, run, log_path, db_path, dest, target, device, uuid, selection_path=""):
    db = open_db(db_path)
    active = None
    stop = False
    filter_path=log_path+".filter";filter_args=[];selected_items={}
    space_stop=None
    monitor_done=threading.Event()
    monitor=None
    # SIGTERM arrives from the Bash UI. Relay it even during the folder crawl.
    def stop_handler(signum, frame):
        nonlocal stop
        stop = True
        if active is not None and active.poll() is None:
            try: active.terminate()
            except ProcessLookupError: pass
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, stop_handler)
    # Append efficiently to a private chronological journal. Publish a newest-first
    # human log with an atomic rename, never rewriting the whole file for every event.
    journal_path=log_path+".journal"
    diagnostic_path=log_path+".diagnostics"
    log=open(journal_path,"a",encoding="utf-8",buffering=1)
    diagnostics=open(diagnostic_path,"a",encoding="utf-8",buffering=1)
    last_publish=0.0
    def publish(force=False):
        nonlocal last_publish
        log.flush()
        size=log.tell()
        interval=2 if size<1024*1024 else 10 if size<20*1024*1024 else 30
        now=time.monotonic()
        if not force and now-last_publish<interval: return
        tmp=log_path+".tmp"
        try:
            with open(tmp,"wb") as out:
                subprocess.run(["tac","--",journal_path],stdout=out,check=True)
            os.replace(tmp,log_path); last_publish=now
        except (OSError,subprocess.SubprocessError) as exc:
            last_publish=0.0
            diagnostics.write("Log publication error: "+str(exc)+"\n")
            try: os.unlink(tmp)
            except OSError: pass
    def event(action, result):
        # Full local date/time and exact date/time: action: result layout.
        log.write(datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
                  +": "+clean(action)+": "+clean(result)+"\n")
        publish()

    def run_child(args, stderr):
        nonlocal active
        if stop: return None
        active = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=stderr,
                                  text=True, encoding="utf-8", errors="replace", bufsize=1,
                                  stdin=subprocess.DEVNULL)
        if stop and active.poll() is None: active.terminate()
        return active
    def check_space():
        nonlocal stop,space_stop
        if kind!="backup" or stop: return not stop
        state,percent,amount=space_status(dest)
        if state=="ok": return True
        space_stop=space_error(state,percent,amount)
        stop=True
        child=active
        if child is not None and child.poll() is None:
            try: child.terminate()
            except ProcessLookupError: pass
        return False
    def watch_space():
        # A worker-side check continues even if the dashboard exits unexpectedly.
        while not monitor_done.wait(1):
            if not check_space(): return
    def paused_result(message):
        if space_stop is not None:
            title,detail,action=space_stop
            set_meta(db,"error",{"id":str(time.time_ns()),"title":title,"detail":detail,
                                "action":action,"item":dest})
            finalize("PAUSED")
            event("SPACE GUARD",detail+" Backup paused; completed copies retained.")
            return 76 if title.startswith("Cannot confirm") else 75
        finalize("PAUSED"); event("PAUSE",message); return 143
    def mount_ok():
        try:
            if os.path.realpath(dest) != dest or not os.path.isdir(dest): return False
            vals = [subprocess.check_output(["findmnt","-n","-r","-o",field,"--target",dest],
                                            text=True, stderr=subprocess.DEVNULL).strip()
                    for field in ("TARGET","SOURCE","UUID")]
            return vals[0] == target and (vals[2] == uuid if uuid and uuid != "-" else vals[1] == device)
        except (OSError, subprocess.SubprocessError): return False
    def finalize(phase):
        # An interrupted or failed transfer is not left looking active.
        db.execute("UPDATE entries SET state='PENDING',percent=0 WHERE state='ACTIVE'")
        set_meta(db, "phase", phase)
        if phase=="COMPLETE": db.execute("DELETE FROM meta WHERE key='error'")
        db.commit()
    try:
        insert_item(db, "", True)
        set_meta(db,"source",source)
        if kind!="scan":
            filter_args,selected_items=make_selection_filter(selection_path,source,filter_path)
        set_meta(db, "kind", kind); set_meta(db, "phase", "CRAWL")
        set_meta(db, "focus", ""); set_meta(db, "file", ""); db.commit()
        if kind=="backup":
            if not check_space(): return paused_result("Stopped before folder scan")
            monitor=threading.Thread(target=watch_space,daemon=True)
            monitor.start()
        event("SCAN", "Started listing remote folders and files")
        child = run_child(["rclone","lsjson",source,"--recursive","--no-mimetype","--no-modtime",
                           "--log-level","ERROR"]+filter_args, diagnostics)
        if child is None: return paused_result("Stopped before starting rclone")
        last_commit = time.monotonic(); count=0
        for item in listing_records(child.stdout):
            if stop: break
            path=item["Path"]; directory=bool(item.get("IsDir"))
            if not isinstance(path,str) or not path: continue
            insert_item(db,path,directory,item.get("Size",0))
            if directory: event("FOLDER /"+path,"Discovered")
            set_meta(db,"focus",path if directory else path.rpartition("/")[0])
            set_meta(db,"file","" if directory else path)
            count+=1
            if count==1 or count%100==0 or time.monotonic()-last_commit>0.2:
                db.commit(); last_commit=time.monotonic()
        child.stdout.close()
        rc=child.wait(); active=None; db.commit()
        if stop: return paused_result("Stopped during folder scan; no files were deleted")
        if rc:
            raw=tail_text(diagnostic_path)
            report_error(db,raw,kind)
            event("SCAN ERROR",explain_error(raw,kind)[1]+" Details: "+(raw.splitlines()[-1] if raw.splitlines() else f"exit {rc}"))
            finalize("FAILED"); return rc
        if kind=="scan":
            set_meta(db,"crawl_complete",True);set_meta(db,"focus","");set_meta(db,"file","")
            finalize("INVENTORY")
            event("SCAN",f"Read-only inventory complete: {db.execute('SELECT count(*) FROM entries WHERE is_dir=0').fetchone()[0]} files")
            return 0
        # Validate selected paths against a fresh crawl, not stale cached metadata.
        for name,is_dir in selected_items.items():
            found=db.execute("SELECT is_dir FROM entries WHERE path=?",(name,)).fetchone()
            if found is None or bool(found[0])!=is_dir:
                set_meta(db,"error",{"id":str(time.time_ns()),"title":"Selected Dropbox item changed",
                    "detail":"A selected file or folder is missing or changed type.","action":"Press T to refresh Dropbox, then B to review selections.","item":name})
                finalize("FAILED");event("SELECTION","Selected item missing or changed: "+name);return 1
        if not mount_ok():
            set_meta(db,"error",{"id":str(time.time_ns()),"title":"Backup drive disconnected",
                "detail":"The selected drive is not the same mounted device.",
                "action":"Reconnect the original drive or choose a different one, then resume.","item":dest})
            finalize("FAILED"); event("DRIVE","Disconnected or changed; backup stopped"); return 1
        if kind=="backup" and not check_space(): return paused_result("Stopped before copying")
        set_meta(db,"crawl_complete",True); set_meta(db,"phase","COPY" if kind=="backup" else "VERIFY"); db.commit()
        event("SCAN",f"Finished; {db.execute('SELECT count(*) FROM entries WHERE is_dir=0').fetchone()[0]} files discovered")
        if kind=="backup":
            args=["rclone","copy",source,root+"/Files","--backup-dir",root+"/Versions/"+run,
                  "--create-empty-src-dirs","--transfers","4","--checkers","8"]
        else:
            args=["rclone","check",source,root+"/Files","--one-way","--checkers","8"]
        # DEBUG contains rclone's 'Unchanged skipping' and verification events.
        # Keep only relevant human-readable events; never dump arbitrary debug logs.
        child=run_child(args+filter_args+["--use-json-log","--log-level","DEBUG","--stats","1s","--stats-one-line"],
                        subprocess.STDOUT)
        if child is None: return paused_result("Stopped before starting rclone")
        last_commit=time.monotonic()
        for line in child.stdout:
            try: data=json.loads(line)
            except (ValueError,TypeError):
                if line.strip(): diagnostics.write(line)
                continue
            msg=str(data.get("msg","")); obj=data.get("object")
            stats=data.get("stats")
            if isinstance(stats,dict):
                set_meta(db,"stats",stats)
                db.execute("UPDATE entries SET state='PENDING',percent=0 WHERE state='ACTIVE'")
                for transfer in stats.get("transferring") or []:
                    if not isinstance(transfer,dict): continue
                    set_file(db,transfer.get("name"),"ACTIVE",transfer.get("percentage",0) or 0,transfer.get("size"))
                for check in stats.get("checking") or []:
                    name=check.get("name") if isinstance(check,dict) else check
                    set_file(db,name,"ACTIVE",0)
                event("PROGRESS",msg.strip())
                db.commit(); last_commit=time.monotonic()
            elif isinstance(obj,str) and msg.startswith("Copied"):
                # Version moves have separate log messages. Copied (new/replaced)
                # indicates that rclone finished its actual file copy.
                set_file(db,obj,"DONE",100); event("COPY "+obj,msg)
            elif isinstance(obj,str) and "Unchanged skipping" in msg:
                set_file(db,obj,"SKIP",100); event("SKIP "+obj,"Already backed up; unchanged")
            elif kind=="verify" and isinstance(obj,str) and msg=="OK":
                set_file(db,obj,"DONE",100); event("VERIFY "+obj,"Matches the remote")
            elif data.get("level") in ("error","fatal"):
                if isinstance(obj,str) and db.execute("SELECT 1 FROM entries WHERE path=? AND is_dir=0",(obj,)).fetchone():
                    set_file(db,obj,"ERROR",0)
                event("ERROR"+(" "+str(obj) if obj else ""),explain_error(msg,kind)[1]+" Technical: "+msg)
                if not stop:
                    # Do not replace a useful file-level diagnosis with a generic retry summary.
                    if not msg.casefold().startswith(("attempt ", "failed to copy:", "failed to check:")) or not get_meta(db,"error"):
                        report_error(db,msg,kind,obj)
            elif data.get("level") in ("warning","notice"):
                event("WARNING",msg)
            if time.monotonic()-last_commit>0.15:
                db.commit(); last_commit=time.monotonic()
        child.stdout.close(); rc=child.wait(); active=None
        if stop: return paused_result("Stopped safely; completed files remain on the drive")
        if rc:
            if not get_meta(db,"error"): report_error(db,tail_text(diagnostic_path) or tail_text(journal_path),kind)
            finalize("FAILED"); event(kind.upper(),f"Stopped with an error (exit {rc}); completed copies retained"); return rc
        # Do not invent completion for files whose individual log event was
        # not observed (for example a file disappeared after the crawl).
        finalize("COMPLETE"); event(kind.upper(),"Completed successfully")
        return 0
    except (OSError,sqlite3.Error,ValueError,TypeError) as exc:
        if active is not None and active.poll() is None:
            active.terminate(); active.wait()
        event("ERROR",explain_error(str(exc),kind)[1]+" Technical: "+str(exc))
        if stop: return paused_result("Stopped safely; completed files remain on the drive")
        report_error(db,tail_text(diagnostic_path) or str(exc),kind)
        finalize("FAILED")
        return 1
    finally:
        monitor_done.set()
        if monitor is not None: monitor.join(timeout=4)
        publish(force=True)
        log.close(); diagnostics.close(); db.close()
        if filter_args:
            try:os.unlink(filter_path)
            except OSError:pass
        # The newest-first log is the durable user-facing record; retain the
        # journal only if the final publication failed.
        if os.path.isfile(log_path) and last_publish:
            try: os.unlink(journal_path)
            except OSError: pass

def snapshot(db_path, status, follow, folder_idx, offset, limit):
    # Fields are one line each; rows use a tab separator. No filename can
    # inject terminal control bytes or reshape the output protocol.
    phase="IDLE"; overall=data_pct=-1; summary="No inventory yet"; data_label="No transfer statistics"
    speed="Speed --  ETA --"; folder_idx=0 if folder_idx<0 else folder_idx
    folder_count=1; folder_label="/"; count=0; offset=0 if offset<0 else offset
    rows=[]; tally="Pending --  Active --  Done --"
    current_folder="/"; current_file="No file currently being processed"; current_state="Idle"; error={}
    if Path(db_path).is_file():
        try:
            db=sqlite3.connect(Path(db_path).resolve().as_uri()+"?mode=ro",uri=True,timeout=1)
            db.execute("BEGIN")
            meta={k:json.loads(v) for k,v in db.execute("SELECT key,value FROM meta")}
            phase=meta.get("phase","CRAWL"); stats=meta.get("stats",{})
            stale=status.startswith(("Interrupted","Paused","Failed")) and phase in ("CRAWL","COPY","VERIFY")
            counts=dict(db.execute("SELECT state,count(*) FROM entries WHERE is_dir=0 GROUP BY state"))
            total=sum(counts.values()); completed=counts.get("DONE",0)+counts.get("SKIP",0)
            pending=counts.get("PENDING",0); active=counts.get("ACTIVE",0); errors=counts.get("ERROR",0)
            if stale: pending+=active; active=0; phase="INTERRUPTED"
            # Overall Dropbox progress includes files already present, finished files,
            # and the reported fraction of active files. Unknown until inventory is ready.
            inventory_ready=bool(meta.get("crawl_complete",phase in ("COPY","VERIFY","COMPLETE")))
            total_bytes, done_bytes, active_bytes=db.execute("""SELECT
              COALESCE(SUM(CAST(size AS REAL)),0),
              COALESCE(SUM(CASE WHEN state IN ('DONE','SKIP') THEN CAST(size AS REAL) ELSE 0 END),0),
              COALESCE(SUM(CASE WHEN state='ACTIVE' THEN CAST(size AS REAL)*percent/100 ELSE 0 END),0)
              FROM entries WHERE is_dir=0""").fetchone()
            accounted=done_bytes+(0 if stale else active_bytes)
            if not inventory_ready:
                summary=f"Discovering files: {total:,} (total not known yet)"
            else:
                if total_bytes>0:
                    overall=max(0,min(100,int(accounted*100/total_bytes)))
                    # Never present 100% while an unprocessed zero-byte file remains.
                    if completed<total and overall==100: overall=99
                else:
                    overall=int(completed*100/total) if total else (100 if phase=="COMPLETE" else -1)
                summary=f"{human_bytes(accounted)} / {human_bytes(total_bytes)} | {completed:,}/{total:,} files"
            tally=f"Pending {pending:,} | Active {active:,} | Done {completed:,} | Err {errors:,}"
            speed=f"{human_bytes(stats.get('speed',0))}/s  ETA {eta(stats.get('eta'))}"
            focus=meta.get("file","")
            active_item=None
            if not stale and phase in ("COPY","VERIFY"):
                active_item=db.execute("""SELECT path,state,percent,size FROM entries
                  WHERE is_dir=0 AND state='ACTIVE' ORDER BY (path=?) DESC,path LIMIT 1""",(focus,)).fetchone()
            item=active_item or (db.execute("SELECT path,state,percent,size FROM entries WHERE path=? AND is_dir=0",(focus,)).fetchone() if focus else None)
            current_folder="/"+meta.get("focus","")
            current_state={"CRAWL":"Crawling","COPY":"Waiting","VERIFY":"Checking","COMPLETE":"Finished","PAUSED":"Paused","FAILED":"Failed","INTERRUPTED":"Interrupted"}.get(phase,"Idle")
            if item:
                path,state,pct,size=item
                current_folder="/"+path.rpartition("/")[0]; current_file=path.rpartition("/")[2]
                if active_item:
                    current_state="Copying" if meta.get("kind")=="backup" else "Checking"
                    data_pct=max(0,min(100,pct))
                    transfer=next((v for v in stats.get("transferring",[]) or [] if isinstance(v,dict) and v.get("name")==path),{})
                    amount=transfer.get("bytes",size*pct/100)
                    data_label=f"{human_bytes(amount)} / {human_bytes(size)}"
                elif state in ("DONE","SKIP"):
                    current_state="Already backed up" if state=="SKIP" else "Finished file"
                    data_pct=100; data_label=f"{human_bytes(size)} / {human_bytes(size)}"
                elif phase=="CRAWL":
                    data_label=f"Discovering file ({human_bytes(size)})"
                else:
                    if phase=="COPY": current_state="Waiting"
                    if state=="ERROR": current_state="File error"
                    data_pct=0; data_label=f"0 B / {human_bytes(size)}"
            elif phase=="COMPLETE":
                current_state="Finished"; current_file="No remaining active files"; data_pct=-1
                data_label="No individual file in progress"
            if phase=="COMPLETE" and completed==total:
                overall=100
            if meta.get("kind")=="scan":
                overall=-1;data_pct=-1
                speed="Read-only listing | no file contents downloaded"
                if phase=="INVENTORY":
                    n_dirs=max(0,db.execute("SELECT count(*) FROM entries WHERE is_dir=1").fetchone()[0]-1)
                    summary=f"{n_dirs:,} folders | {total:,} files | {human_bytes(total_bytes)}"
                    current_state="Inventory ready";current_file="Press B to select files and folders";data_label="Backup status not checked"
                elif phase=="CRAWL":current_state="Listing Dropbox"
                elif phase=="PAUSED":current_state="Inventory paused"
                elif phase=="FAILED":current_state="Inventory failed"
                tally=f"Discovered: {total:,} files"
            error=meta.get("error",{})
            folder_count=db.execute("SELECT count(*) FROM entries WHERE is_dir=1").fetchone()[0] or 1
            if follow:
                folder=meta.get("focus","")
                if not db.execute("SELECT 1 FROM entries WHERE path=? AND is_dir=1",(folder,)).fetchone(): folder=""
                folder_idx=db.execute("SELECT count(*) FROM entries WHERE is_dir=1 AND path<?",(folder,)).fetchone()[0]
            else:
                folder_idx=max(0,min(folder_count-1,folder_idx))
                found=db.execute("SELECT path FROM entries WHERE is_dir=1 ORDER BY path LIMIT 1 OFFSET ?",(folder_idx,)).fetchone()
                folder=found[0] if found else ""
            folder_label="/"+folder
            count=db.execute("SELECT count(*) FROM entries WHERE parent=? AND path<>''",(folder,)).fetchone()[0]
            if follow:
                focus=meta.get("file","")
                focus_row=db.execute("SELECT is_dir,path FROM entries WHERE path=? AND parent=?",(focus,folder)).fetchone()
                if focus_row and focus:
                    idx=db.execute("""SELECT count(*) FROM entries WHERE parent=? AND path<>'' AND
                       (is_dir>? OR (is_dir=? AND path<?))""",(folder,focus_row[0],focus_row[0],focus)).fetchone()[0]
                    offset=max(0,idx-limit//2)
                else: offset=0
            offset=max(0,min(max(0,count-limit),offset))
            for name, directory, state, pct, size in db.execute("""SELECT name,is_dir,state,percent,size FROM entries
                 WHERE parent=? AND path<>'' ORDER BY is_dir DESC,path LIMIT ? OFFSET ?""",(folder,limit,offset)):
                if directory: rows.append(("DIR",name+"/"))
                elif state=="ACTIVE" and not stale: rows.append((state,f"{name}  [{pct}%]  {human_bytes(size)}"))
                elif state=="ACTIVE": rows.append(("PENDING",f"{name}  [{human_bytes(size)}]"))
                else: rows.append((state,f"{name}  [{human_bytes(size)}]"))
            db.close()
        except (sqlite3.Error,ValueError,TypeError,OSError):
            phase="LOADING"
    elif status=="Backup complete":
        phase="COMPLETE"; overall=100; summary="Previous backup completed"; current_state="Finished"
    for value in (phase,overall,summary,data_pct,data_label,speed,tally,folder_idx,folder_count,folder_label,offset,count,
                  current_folder,current_file,current_state,error.get("id",""),error.get("title",""),error.get("detail",""),error.get("action",""),error.get("item","")):
        print(clean(value))
    for key,value in rows: print(key+"\t"+clean(value))

# ---------------------------------------------------------------------------
# DRIVE MANAGER / DESTINATION EXPLORER - Teo Espero
# Runs as the logged-in user, using UDisks desktop authorization. Never uses
# sudo mount/umount, formats a disk, changes partitions, or forces an eject.
# ---------------------------------------------------------------------------
import re, shutil, stat, select, termios, tty, textwrap, codecs

def cmd_output(args, timeout=5):
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL,
                                   timeout=timeout, env={**os.environ,"LC_ALL":"C"})

def raw_mount(field, path):
    """Match the shell's saved findmnt identity (including escaped spaces)."""
    return cmd_output(["findmnt","-n","-r","-o",field,"--target",path]).rstrip("\n")

def unescape_mount(raw):
    """findmnt --raw quotes unsafe characters as hexadecimal byte escapes."""
    return os.fsdecode(re.sub(rb"\\x([0-9a-fA-F]{2})",
          lambda m: bytes([int(m.group(1),16)]),os.fsencode(raw)))

def within(path, root):
    try: return os.path.commonpath([path,root])==root
    except ValueError: return False

def mount_identity(path):
    return tuple(raw_mount(field,path) for field in ("TARGET","SOURCE","UUID"))

def mounts_of(row):
    value=row.get("mountpoints")
    if value is None: value=[row.get("mountpoint")]
    elif isinstance(value,str): value=[value]
    return [str(m) for m in value if m]

def walk_blocks(row):
    yield row
    for child in row.get("children") or []: yield from walk_blocks(child)

def external_disk(row):
    """Conservative classification: USB or removable physical disk only."""
    return row.get("type")=="disk" and (str(row.get("tran") or "").lower()=="usb"
        or str(row.get("rm")).lower() in ("true","1","yes"))

def standard_external_mount(path):
    return os.path.isabs(path) and any(within(path,p) and path!=p for p in
                                       ("/media","/run/media","/mnt"))

def get_blocks():
    columns="NAME,PATH,TYPE,FSTYPE,LABEL,UUID,SIZE,RM,TRAN,MOUNTPOINTS,MAJ:MIN,SERIAL"
    try: data=cmd_output(["lsblk","--json","--bytes","--output",columns])
    except subprocess.CalledProcessError:
        # Older util-linux releases expose only MOUNTPOINT rather than MOUNTPOINTS.
        data=cmd_output(["lsblk","--json","--bytes","--output",columns.replace("MOUNTPOINTS","MOUNTPOINT")])
    return json.loads(data).get("blockdevices",[])

def inventory(preferred_uuid="", saved_mount=""):
    """Flatten each removable disk and its children, retaining physical ancestry.

    A USB boot disk is protected in its entirety if any descendant appears to
    contain swap, a system filesystem, or a mount outside normal media paths.
    """
    results=[]
    for disk in get_blocks():
        if not external_disk(disk): continue
        nodes=list(walk_blocks(disk))
        protected=any(str(n.get("fstype") or "").lower()=="swap" or
                      any(not standard_external_mount(m) for m in mounts_of(n))
                      for n in nodes)
        # A manually mounted external drive chosen by the user can be browsed
        # separately via E. We deliberately refuse to control system-like mounts.
        for n in nodes:
            path=str(n.get("path") or "")
            if not path.startswith("/dev/"): continue
            fs=str(n.get("fstype") or "")
            mountpoints=mounts_of(n)
            if n is not disk and not fs and n.get("type")!="crypt": continue
            if fs in ("swap","LVM2_member","linux_raid_member"): continue
            results.append({"path":path,"root":disk.get("path"),"type":n.get("type"),
                "uuid":str(n.get("uuid") or ""),"label":str(n.get("label") or n.get("name") or path),
                "size":int(n.get("size") or 0),"fs":fs,
                "serial":str(disk.get("serial") or ""),"major":str(n.get("maj:min") or ""),
                "mounts":mountpoints,"protected":protected,
                "locked":fs=="crypto_LUKS" and not bool(n.get("children")),
                "crypt_open":fs=="crypto_LUKS" and bool(n.get("children")),
                "desc_mounts":[m for x in walk_blocks(n) for m in mounts_of(x)],
                "disk_mounts":[m for x in nodes for m in mounts_of(x)],
                "disk_open_crypt":any(str(x.get("fstype") or "")=="crypto_LUKS" and x.get("children") for x in nodes),
                "preferred":bool(preferred_uuid and str(n.get("uuid") or "")==preferred_uuid)})
    return results

def identity(row):
    # Recheck after confirmation: a different disk may reuse /dev/sdb.
    return tuple(row.get(k) for k in ("path","root","uuid","size","serial","major","type","fs"))

def current_device(row, preferred_uuid="",saved_mount=""):
    fresh=next((x for x in inventory(preferred_uuid,saved_mount) if identity(x)==identity(row)),None)
    if fresh is None: raise ValueError("The selected device changed. Refresh and choose it again.")
    if fresh["protected"]: raise ValueError("This drive contains a system, swap, or non-media mount. It is protected.")
    return fresh

def manager_log(state_dir, action, result):
    """Separate newest-first audit log. No passwords or raw command output."""
    path=Path(state_dir)/"drive-manager.log"
    line=datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")+": "+clean(action)+": "+clean(result)+"\n"
    tmp=path.with_name(path.name+".tmp")
    try:
        with open(tmp,"w",encoding="utf-8") as out:
            out.write(line)
            if path.is_file():
                with open(path,encoding="utf-8",errors="replace") as old: shutil.copyfileobj(old,out)
        os.replace(tmp,path)
    except OSError:
        try: tmp.unlink()
        except OSError: pass

class Terminal:
    """ANSI UI with one-row highlighted shortcuts; uses only stdlib and a TTY."""
    def __init__(self,background=""):
        # Python is launched from an embedded here-document. Reopen the
        # controlling terminal for interactive input instead of reading code.
        fd=os.open("/dev/tty",os.O_RDWR)
        os.dup2(fd,0); os.close(fd)
        sys.stdin=open(0,"r",encoding="utf-8",errors="replace",closefd=False)
        self.colors=not os.environ.get("NO_COLOR") and os.environ.get("TERM")!="dumb"
        self.pink="\033[95m" if self.colors else ""
        self.cyan="\033[96m" if self.colors else ""
        self.green="\033[92m" if self.colors else ""
        self.yellow="\033[93m" if self.colors else ""
        self.red="\033[91m" if self.colors else ""
        self.grey="\033[90m" if self.colors else ""
        self.rev="\033[7m" if self.colors else ""
        self.reset="\033[0m" if self.colors else ""
        self.box="-|++++++" if os.environ.get("DARC_ASCII")=="1" else "─│┌┐├┤└┘"
        # Bash passes an ephemeral rendered dashboard, never its credentials.
        # Reusing its rows lets us restore the exact underlying cells on close
        # instead of clearing or repainting the whole terminal for every dialog.
        self.backdrop=[];self.backdrop_size=(0,0)
        if background:
            try:
                with open(background,encoding="utf-8",errors="replace") as f:
                    self.backdrop_size=tuple(map(int,f.readline().split()))
                    self.backdrop=f.read().splitlines()
            except (OSError,ValueError):pass
        self.previous=[]; self.last_rect=None
        self.last_screen=self.backdrop_size
        self.dimensions()
    def dimensions(self):
        try:size=os.get_terminal_size(0)
        except OSError:size=shutil.get_terminal_size((80,24))
        self.screen_width=max(1,size.columns); self.screen_height=max(1,size.lines)
        # Large explorer/drive dialogs use most of the screen, while keeping
        # the original dashboard, borders and bottom shortcuts visible.
        self.width=min(self.screen_width,max(36,int(self.screen_width*.86)))
        self.height=min(self.screen_height,max(12,int(self.screen_height*.80)))
    def clear(self):
        self.dimensions(); self.rows=[]
    def usable(self):
        if self.width>=36 and self.height>=12:return True
        self.rule("top"); self.line("Resize terminal; Q quits",self.yellow)
        self.rule("bottom"); self.present()
        return False
    @staticmethod
    def cols(ch):
        return 0 if unicodedata.combining(ch) else 2 if unicodedata.east_asian_width(ch) in ("W","F") else 1
    def cell(self,value,n):
        text=clean(value); width=0; out=[]
        total=sum(map(self.cols,text)); limit=max(0,n-3) if total>n and n>=3 else n
        for ch in text:
            w=self.cols(ch)
            if width+w>limit:break
            out.append(ch);width+=w
        if total>n and n>=3:out.append("...");width+=3
        return "".join(out)+" "*max(0,n-width)
    def line(self,value="",color=""):
        if self.width<4:
            self.rows.append(self.cell(value,self.width));return
        v=self.box[1]
        text=self.cell(value,self.width-4)
        self.rows.append(f"{self.pink}{v}{self.reset} {color}{text}{self.reset} {self.pink}{v}{self.reset}")
    def rule(self,kind="mid"):
        if self.width<2:self.rows.append(self.box[0]);return
        h,v,tl,tr,ml,mr,bl,br=self.box
        l,r=(tl,tr) if kind=="top" or not self.rows else (bl,br) if kind=="bottom" else (ml,mr)
        self.rows.append(self.pink+l+h*(self.width-2)+r+self.reset)
    def background_row(self,i):
        # Exact original row at its original geometry. If the window changes
        # while a dialog is open, keep a clipped/padded backdrop and let Bash
        # rebuild the real dashboard as soon as the dialog closes.
        sw,sh=self.screen_width,self.screen_height
        ow,oh=self.backdrop_size
        if (sw,sh)==(ow,oh) and i<len(self.backdrop):return self.backdrop[i]
        if i>=sh-3 and oh>=3:
            idx=oh-(sh-i)
        else:idx=i if i<oh-3 else -1
        raw=self.backdrop[idx] if 0<=idx<len(self.backdrop) else ""
        plain=re.sub(r"\033\[[0-9;]*m","",raw)
        return self.cell(plain,sw)
    def present(self,field_row=None):
        # Cursor-address only the centered rectangle, never the dashboard.
        # Restore the old rectangle's underlying rows when a smaller prompt
        # replaces a larger list, so no stale borders remain.
        body=self.rows[:self.screen_height]
        top=max(1,(self.screen_height-len(body))//2+1)
        left=max(1,(self.screen_width-self.width)//2+1)
        rect=(top,left,len(body),self.width)
        size=(self.screen_width,self.screen_height)
        output=["\033[?25l"]
        if size!=self.last_screen:
            output.append("\033[H\033[2J")
            output.extend(f"\033[{i+1};1H"+self.background_row(i) for i in range(self.screen_height))
            self.last_rect=None
        if rect!=self.last_rect and self.last_rect is not None:
            oldtop,_,oldheight,_=self.last_rect
            output.extend(f"\033[{i};1H"+self.background_row(i-1)
                          for i in range(oldtop,min(self.screen_height+1,oldtop+oldheight)))
        for i,row in enumerate(body):
            if rect!=self.last_rect or i>=len(self.previous) or self.previous[i]!=row:
                output.append(f"\033[{top+i};{left}H"+row)
        # The line editor redraws the text itself; it never lets terminal echo
        # spill a long path or password outside the dialog.
        self.last_screen=size;self.last_rect=rect;self.previous=body
        sys.stdout.write("".join(output));sys.stdout.flush()
    def restore(self):
        if self.last_rect is not None:
            top,_,height,_=self.last_rect
            out="".join(f"\033[{i};1H"+self.background_row(i-1)
                        for i in range(top,min(self.screen_height+1,top+height)))
            sys.stdout.write(out+"\033[0m\033[?25l");sys.stdout.flush()
            self.last_rect=None;self.previous=[]
    def footer(self,variants):
        available=max(0,self.width-4)
        menu=next((v for v in variants if sum(len(a)+len(b) for a,b in v)+len(v)-1<=available),None)
        if menu is None:menu=[("Q","uit"),("F","resh")]
        length=sum(len(a)+len(b) for a,b in menu)+len(menu)-1
        separator=self.rows.pop() if self.rows else None
        while len(self.rows)<self.height-3:self.line("")
        if separator is not None:self.rows.append(separator)
        if length<=available:
            v=self.box[1]
            self.rows.append(self.pink+v+self.reset+" "+
              " ".join(self.pink+a+self.reset+self.cyan+b+self.reset for a,b in menu)
              +" "*(available-length)+" "+self.pink+v+self.reset)
        else:self.line("Q quit")
        self.rule("bottom");self.present()
    def dialog(self,title,body,color=None,field=None):
        # Compact, floating confirmations and progress boxes. List dialogs
        # remain taller; both use the same differential renderer.
        self.clear();self.width=min(self.width,max(36,min(94,int(self.screen_width*.78))))
        if self.screen_width<36:self.width=self.screen_width
        self.rule("top");self.line("darc // "+title,color or self.cyan);self.rule()
        limit=max(0,self.height-(5 if field is not None else 4))
        for value in body:
            for line in textwrap.wrap(clean(value),max(1,self.width-4)) or [""]:
                if limit<=0:break
                self.line(line);limit-=1
        if field is not None:self.line(field,self.yellow)
        self.rule("bottom");self.present()
    def message(self,title,body,error=False):
        self.dialog(title,body,self.red if error else self.green,field="Press any key to return...")
        self.key()
    def key(self):
        fd=0; old=termios.tcgetattr(fd)
        try:
            tty.setcbreak(fd)
            while not select.select([fd],[],[],0.25)[0]:
                try:
                    size=os.get_terminal_size(fd)
                    if (size.columns,size.lines)!=(self.screen_width,self.screen_height):return "resize"
                except OSError:pass
            ch=os.read(fd,1)
            if ch==b"\x1b":
                rest=b""
                while len(rest)<12 and select.select([fd],[],[],0.035)[0]:
                    rest+=os.read(fd,1)
                    if rest and rest[-1:] in b"ABCDHF~": break
                return {b"[A":"up",b"[B":"down",b"[C":"enter",b"[D":"back"}.get(rest,"esc")
            return {b"\r":"enter",b"\n":"enter",b"\x7f":"back",b"\x08":"back"}.get(ch,ch.decode("ascii","ignore").lower())
        finally:termios.tcsetattr(fd,termios.TCSADRAIN,old)
    def ask(self,title,body,label,secret=False):
        # A small UTF-8 line editor with horizontal scrolling and masked
        # passwords. No input echo, secret files, or secret command arguments.
        fd=0;old=termios.tcgetattr(fd);value="";dec=codecs.getincrementaldecoder("utf-8")("replace")
        def draw():
            self.dimensions()
            width=min(self.width,max(36,min(94,int(self.screen_width*.78))))
            if self.screen_width<36:width=self.screen_width
            room=max(0,width-4-sum(map(self.cols,label)))
            shown="*"*len(value) if secret else value
            while shown and sum(map(self.cols,shown))>room:shown=shown[1:]
            self.dialog(title,body,self.yellow,field=label+shown)
        try:
            tty.setcbreak(fd);draw()
            while True:
                if not select.select([fd],[],[],0.25)[0]:
                    sz=os.get_terminal_size(fd)
                    if (sz.columns,sz.lines)!=(self.screen_width,self.screen_height):draw()
                    continue
                ch=os.read(fd,1)
                if not ch or ch in (b"\r",b"\n",b"\x04"):return value
                if ch==b"\x1b":
                    # Consume navigation escape sequences so their trailing
                    # letters cannot become shortcuts in the parent dialog.
                    rest=b""
                    while len(rest)<12 and select.select([fd],[],[],0.035)[0]:
                        rest+=os.read(fd,1)
                        if rest[-1:] in b"ABCDHF~":break
                    if not rest:return ""
                    continue
                if ch in (b"\x7f",b"\x08"):value=value[:-1];dec.reset()
                elif ch==b"\x15":value="";dec.reset()
                elif ch>=b" ":
                    value+="".join(c for c in dec.decode(ch) if c.isprintable())
                draw()
        finally:termios.tcsetattr(fd,termios.TCSADRAIN,old)
    def confirm(self,title,body):
        return self.ask(title,body,"Confirm [y/N]: ").strip().lower()=="y"
    def password(self,title,body,label="LUKS passphrase: "):
        return self.ask(title,body+["Password is hidden. Enter empty to cancel."],label,secret=True)
    def run(self,title,args,secret=None):
        """Show a progress dialog during UDisks operations; no raw polkit prompts."""
        data=secret.encode("utf-8") if secret is not None else None
        p=subprocess.Popen(args,stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL,
                           stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        start=time.monotonic(); first=True
        while True:
            tick=int((time.monotonic()-start)*4)%18
            self.dialog(title,["["+("-"*tick)+">"+("-"*(17-tick))+"]",
                       "Waiting for the storage service. Please do not disconnect the drive."])
            try:
                out,err=p.communicate(input=data if first else None,timeout=0.4)
                break
            except subprocess.TimeoutExpired:
                first=False
                if time.monotonic()-start>60:
                    p.terminate(); out,err=p.communicate(timeout=5)
                    raise ValueError("The drive operation timed out. Refresh the drive list to check its actual state.")
        if p.returncode:
            text=err.decode("utf-8","replace").lower()
            if any(x in text for x in ("not authorized","not authorised","permission","polkit","authentication")):
                raise ValueError("Desktop storage policy denied this operation. Use Ubuntu Files or ask an administrator.")
            if "busy" in text:
                raise ValueError("The drive is in use. Close any application using it and try again.")
            if secret is not None:
                raise ValueError("The encrypted drive could not be unlocked. Check the passphrase or device.")
            raise ValueError("The storage service did not complete the operation. Refresh and check the drive.")
        return out.decode("utf-8","replace")

# Mount information is checked against both the root filesystem identity and
# the directory identity before the explorer opens or mutates any path.
def mountpoints_under(path):
    mounts=[]
    with open("/proc/self/mountinfo","rb") as stream:
        for line in stream:
            fields=line.split()
            if len(fields)>4:
                m=os.fsdecode(re.sub(rb"\\([0-7]{3})",lambda x:bytes([int(x.group(1),8)]),fields[4]))
                if within(m,path): mounts.append(m)
    return mounts

class Explorer:
    def __init__(self,root,current,saved,ui,state_dir):
        self.root=os.path.realpath(root); self.current=os.path.realpath(current); self.saved=os.path.realpath(saved) if saved else ""
        self.ui=ui; self.state_dir=state_dir; self.root_stat=os.stat(self.root,follow_symlinks=False)
        self.mount=mount_identity(self.root)
        self.require_dir(self.current)
    def require_dir(self,path):
        """Reject symlinks, disconnected devices, nested mounts, and paths outside root."""
        if not within(path,self.root) or os.path.realpath(path)!=path: raise ValueError("The path is not a real folder on this selected drive.")
        now=os.stat(self.root,follow_symlinks=False)
        if (now.st_dev,now.st_ino)!=(self.root_stat.st_dev,self.root_stat.st_ino) or mount_identity(self.root)!=self.mount:
            raise ValueError("The original drive is no longer mounted. Reopen the drive manager.")
        st=os.stat(path,follow_symlinks=False)
        if not stat.S_ISDIR(st.st_mode) or st.st_dev!=self.root_stat.st_dev or mount_identity(path)!=self.mount:
            raise ValueError("The folder crosses into a different filesystem or is not a directory.")
        return st
    def directory_fd(self,path):
        checked=self.require_dir(path)
        fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
        actual=os.fstat(fd)
        if (actual.st_dev,actual.st_ino)!=(checked.st_dev,checked.st_ino):
            os.close(fd); raise ValueError("The folder changed. Refresh the explorer.")
        return fd
    def protected(self,path,descendants=False):
        if path==self.root or (self.saved and within(self.saved,path)) or any(x.casefold()=="dropbox-vault" for x in Path(path).parts):
            raise ValueError("The drive root, saved destination, its parent folders, and managed backup trees are protected.")
        if descendants:
            if mountpoints_under(path):
                raise ValueError("This folder contains a mounted filesystem. It cannot be moved or deleted.")
            # A backup may exist in a different destination. Protect any
            # nested managed archive, not just the currently selected one.
            for parent,dirs,files in os.walk(path,followlinks=False,onerror=lambda e: (_ for _ in ()).throw(e)):
                for name in dirs:
                    if name.casefold()=="dropbox-vault":
                        raise ValueError("This folder contains a managed backup tree. It is protected.")
                if os.stat(parent,follow_symlinks=False).st_dev!=self.root_stat.st_dev:
                    raise ValueError("Folder contains a different filesystem.")
    def name(self,value):
        if not value or value in (".","..") or value.casefold()=="dropbox-vault" or "/" in value or any(ord(c)<32 or ord(c)==127 for c in value):
            raise ValueError("Enter a normal folder name, without slashes or control characters.")
        return value
    def entries(self):
        fd=self.directory_fd(self.current)
        try:
            with os.scandir(fd) as items:
                rows=[]
                for e in items:
                    try:
                        st=e.stat(follow_symlinks=False)
                        kind="LINK" if stat.S_ISLNK(st.st_mode) else "DIR" if stat.S_ISDIR(st.st_mode) else "FILE"
                        rows.append((e.name,kind,st.st_size,st.st_dev,st.st_ino))
                    except OSError: continue
            return sorted(rows,key=lambda x:(x[1]!="DIR",x[0].casefold(),x[0]))
        finally: os.close(fd)
    def check_selected(self,row):
        if row is None or row[1]!="DIR": raise ValueError("Select a real folder, not a file or symbolic link.")
        path=os.path.join(self.current,row[0]); st=self.require_dir(path)
        if (st.st_dev,st.st_ino)!=(row[3],row[4]): raise ValueError("The selected folder changed. Refresh the list.")
        return path
    def new(self,name):
        # Mutations are relative to an already-validated open directory fd.
        name=self.name(name)
        if any(x.casefold()=="dropbox-vault" for x in Path(self.current).parts): raise ValueError("The managed backup tree is read-only in this explorer.")
        fd=self.directory_fd(self.current)
        try: os.mkdir(name,dir_fd=fd)
        finally: os.close(fd)
        manager_log(self.state_dir,"CREATE FOLDER",os.path.join(self.current,name))
    def rename(self,row,name):
        path=self.check_selected(row); self.protected(path,True); name=self.name(name)
        fd=self.directory_fd(self.current)
        try:
            st=os.stat(row[0],dir_fd=fd,follow_symlinks=False)
            if (st.st_dev,st.st_ino)!=(row[3],row[4]): raise ValueError("The folder changed. Refresh.")
            # renameat2 RENAME_NOREPLACE makes the no-overwrite promise
            # atomic, even if another process creates the target concurrently.
            import ctypes
            libc=ctypes.CDLL(None,use_errno=True)
            if not hasattr(libc,"renameat2"): raise ValueError("This system does not provide safe no-overwrite rename.")
            rc=libc.renameat2(fd,ctypes.c_char_p(os.fsencode(row[0])),fd,ctypes.c_char_p(os.fsencode(name)),1)
            if rc!=0:
                err=ctypes.get_errno()
                if err==17: raise ValueError("A file or folder already exists with that name.")
                raise OSError(err,os.strerror(err))
        finally: os.close(fd)
        manager_log(self.state_dir,"RENAME FOLDER",path+" -> "+os.path.join(self.current,name))
    def delete(self,row):
        path=self.check_selected(row); self.protected(path,True)
        # fd-based rmtree on Linux does not follow symlinks inside a folder.
        # Explicitly reject systems whose implementation cannot guarantee this.
        if not getattr(shutil.rmtree,"avoids_symlink_attacks",False):
            raise ValueError("This Python version cannot safely delete folder trees.")
        fd=self.directory_fd(self.current)
        try:
            st=os.stat(row[0],dir_fd=fd,follow_symlinks=False)
            if (st.st_dev,st.st_ino)!=(row[3],row[4]): raise ValueError("The folder changed. Refresh.")
            # Recheck mount boundaries immediately before deletion. Use the
            # open parent descriptor on Python versions supporting dir_fd.
            if mountpoints_under(path): raise ValueError("The folder contains a mounted filesystem.")
            if sys.version_info>=(3,11): shutil.rmtree(row[0],dir_fd=fd)
            else: shutil.rmtree(path)
        finally: os.close(fd)
        manager_log(self.state_dir,"DELETE FOLDER",path+" (permanently deleted)")
    def browse(self):
        selected=0
        while True:
            try: rows=self.entries()
            except (OSError,ValueError,subprocess.SubprocessError):
                self.ui.message("DESTINATION UNAVAILABLE",["The folder or drive is no longer available. Reconnect it and reopen the explorer."],True); return None
            selected=max(0,min(selected,len(rows)-1))
            self.ui.clear()
            if not self.ui.usable():
                if self.ui.key() in ("q","esc"):return None
                continue
            self.ui.rule(); self.ui.line("darc // DESTINATION EXPLORER",self.ui.cyan)
            self.ui.line("Drive: "+self.root); self.ui.line("Folder: "+self.current)
            available=space_status(self.current)
            self.ui.line(f"Free: {available[1]}% ({available[2]}) | Minimum for backup: 30%",self.ui.red if available[0]!="ok" else self.ui.green)
            self.ui.rule()
            limit=max(1,self.ui.height-9); offset=max(0,min(len(rows)-limit,selected-limit//2))
            for i,r in enumerate(rows[offset:offset+limit],offset):
                name,kind,size,*_=r
                caption=("> " if i==selected else "  ")+f"[{kind}] "+name+("  "+human_bytes(size) if kind=="FILE" else "")
                self.ui.line(caption,self.ui.rev+self.ui.cyan if i==selected else self.ui.cyan if kind=="DIR" else self.ui.grey)
            if not rows:self.ui.line("(empty folder)")
            self.ui.rule(); self.ui.footer([
                [("Enter",":Open"),("Back",":Parent"),("N","ew"),("R","ename"),("D","elete"),("S","elect"),("F","resh"),("Q","uit")],
                [("↵"," Open"),("←"," Up"),("N","ew"),("R","en"),("D","el"),("S","el"),("F",""),("Q","")],
                [("↵","Open"),("←","Up"),("N",""),("R",""),("D",""),("S",""),("F",""),("Q","")]])
            key=self.ui.key(); r=rows[selected] if rows else None
            try:
                if key in ("q","esc"): return None
                if key in ("j","down"): selected+=1; continue
                if key in ("k","up"): selected-=1; continue
                if key in ("f","resize"): continue
                if key=="back":
                    if self.current!=self.root:self.current=os.path.dirname(self.current);selected=0
                elif key=="enter":
                    self.current=self.check_selected(r); selected=0
                elif key=="n":
                    name=self.ui.ask("CREATE FOLDER",[self.current,"Enter a name; empty input cancels."],"Folder name: ")
                    if name:self.new(name)
                elif key=="r":
                    path=self.check_selected(r); self.protected(path,True)
                    name=self.ui.ask("RENAME FOLDER",[path,"No existing file or folder can be overwritten."],"New name: ")
                    if name:self.rename(r,name)
                elif key=="d":
                    path=self.check_selected(r); self.protected(path,True)
                    confirm=self.ui.ask("PERMANENTLY DELETE FOLDER",[path,"This permanently deletes the folder AND all its contents.","Type DELETE to confirm. This cannot be undone."],"Type DELETE: ")
                    if confirm=="DELETE":self.delete(r)
                elif key=="s":
                    self.require_dir(self.current)
                    if any(x.casefold()=="dropbox-vault" for x in Path(self.current).parts): raise ValueError("Choose a destination outside the managed backup tree.")
                    if not os.access(self.current,os.W_OK): raise ValueError("The current folder is not writable.")
                    if self.ui.confirm("SELECT BACKUP DESTINATION",[self.current,"Use this folder for future backups? Existing data is not moved."]):
                        return self.current
            except (OSError,ValueError,subprocess.SubprocessError) as exc:
                # Never repeat raw storage commands or credentials; provide
                # a useful message and leave the explorer usable.
                message=str(exc) if isinstance(exc,ValueError) else ("Folder operation failed: "+str(getattr(exc,"strerror",None) or "check permissions, available space and device connection.")+" If deletion had started, some files may already be removed.")
                manager_log(self.state_dir,"FOLDER OPERATION",message)
                self.ui.message("FOLDER OPERATION FAILED",[message],True)

def drive_manager(ui,state_dir,saved,uuid,saved_mount):
    index=0
    while True:
        try: rows=inventory(uuid,saved_mount)
        except (OSError,ValueError,subprocess.SubprocessError) as exc:
            ui.message("DRIVES UNAVAILABLE",["Linux could not enumerate block devices. Check that the external drive is connected."],True); return None
        index=max(0,min(index,len(rows)-1))
        ui.clear()
        if not ui.usable():
            if ui.key() in ("q","esc"):return None
            continue
        ui.rule(); ui.line("darc // DRIVE MANAGER",ui.cyan)
        ui.line("USB/removable drives only | System and swap disks are protected.")
        ui.rule()
        limit=max(1,ui.height-8); off=max(0,min(len(rows)-limit,index-limit//2))
        for i,row in enumerate(rows[off:off+limit],off):
            fs=row["fs"] or "physical disk"
            status="PROTECTED" if row["protected"] else "LOCKED" if row["locked"] else "UNLOCKED" if row["crypt_open"] else "MOUNTED" if row["mounts"] else "UNMOUNTED"
            space=""
            if row["mounts"] and not row["protected"]:
                st,pct,_=space_status(row["mounts"][0]); space=f" | {pct}% free" if st!="unknown" else ""
            caption=("> " if i==index else "  ")+row["path"]+" "+row["label"]+" | "+fs+" | "+human_bytes(row["size"])+" | "+status+space+(" *SAVED" if row["preferred"] else "")
            ui.line(caption,ui.rev+ui.cyan if i==index else ui.red if row["protected"] else ui.green if row["mounts"] else ui.yellow)
        if not rows: ui.line("No eligible USB or removable drives found. Connect one and press F.")
        row=rows[index] if rows else None
        if row: ui.line("Mount: "+(", ".join(row["mounts"]) or "Not mounted"))
        ui.rule();ui.footer([
            [("Enter",":Browse"),("M","ount"),("U","nmount"),("L",":(Un)lock"),("E","ject"),("F","resh"),("Q","uit")],
            [("↵","Browse"),("M","ount"),("U","mnt"),("L","ock"),("E","ject"),("F",""),("Q","")]])
        key=ui.key()
        if key in ("q","esc","back"):return None
        if key in ("j","down"):index+=1;continue
        if key in ("k","up"):index-=1;continue
        if key=="f":continue
        if not row:continue
        try:
            # Re-read lsblk before action, and again after any confirmation.
            if key not in ("enter","m","u","l","e"): continue
            fresh=current_device(row,uuid,saved_mount)
            path=fresh["path"]
            if key=="enter":
                if not fresh["mounts"]:raise ValueError("Mount the filesystem with M before opening it. For LUKS, unlock with L first.")
                root=os.path.realpath(fresh["mounts"][0])
                # Do not assume that the textual lsblk mount point is valid.
                # A drive may disappear between inventory and browsing. Require
                # the exact mount point, not just its containing filesystem.
                if unescape_mount(raw_mount("TARGET",root))!=root:
                    raise ValueError("The selected drive is no longer mounted at this location.")
                actual_source=unescape_mount(raw_mount("SOURCE",root)).split("[",1)[0]
                if fresh["uuid"]:
                    if raw_mount("UUID",root)!=fresh["uuid"]:raise ValueError("The mounted filesystem identity changed.")
                elif os.path.realpath(actual_source)!=os.path.realpath(path):
                    raise ValueError("The mounted device identity changed.")
                start=saved if saved and within(saved,root) and os.path.isdir(saved) and os.path.realpath(saved)==saved else root
                chosen=Explorer(root,start,saved,ui,state_dir).browse()
                if chosen:return chosen
            elif key=="m":
                if fresh["locked"] or fresh["crypt_open"]:raise ValueError("Unlock the LUKS container with L and select its filesystem.")
                if not fresh["fs"]:raise ValueError("Select a formatted filesystem partition, not the physical disk.")
                if fresh["mounts"]:raise ValueError("This filesystem is already mounted. Press Enter to browse.")
                if not ui.confirm("MOUNT FILESYSTEM",[path,fresh["label"]]):continue
                fresh=current_device(row,uuid,saved_mount)
                if fresh["mounts"]:raise ValueError("The filesystem is already mounted.")
                ui.run("MOUNTING DRIVE",["udisksctl","mount","--block-device",path,"--no-user-interaction"])
                manager_log(state_dir,"MOUNT "+path,"Mounted")
            elif key=="u":
                if len(fresh["mounts"])!=1:raise ValueError("Select a filesystem with exactly one mount point. Multiple mounts must be handled externally.")
                if not ui.confirm("UNMOUNT FILESYSTEM",[path,fresh["mounts"][0],"Close open files before unmounting."]):continue
                check=current_device(row,uuid,saved_mount)
                if check["mounts"]!=fresh["mounts"]:raise ValueError("The mount points changed. Refresh and retry.")
                ui.run("UNMOUNTING DRIVE",["udisksctl","unmount","--block-device",path,"--no-user-interaction"])
                manager_log(state_dir,"UNMOUNT "+path,"Unmounted")
            elif key=="l":
                if fresh["locked"]:
                    password=ui.password("UNLOCK LUKS DRIVE",[path,"Enter the encryption passphrase."])
                    if not password:continue
                    try:
                        check=current_device(row,uuid,saved_mount)
                        if not check["locked"]:raise ValueError("The encrypted drive is already unlocked.")
                        # No key file is stored on disk. /dev/stdin is the
                        # subprocess's anonymous pipe, containing only the secret.
                        ui.run("UNLOCKING LUKS DRIVE",["udisksctl","unlock","--block-device",path,"--key-file","/dev/stdin","--no-user-interaction"],password)
                    finally: password=""
                    manager_log(state_dir,"UNLOCK "+path,"Unlocked")
                elif fresh["crypt_open"]:
                    if fresh["desc_mounts"]:raise ValueError("Unmount all filesystems inside the encrypted container first.")
                    if not ui.confirm("LOCK LUKS DRIVE",[path,"Disconnect the unlocked mapping."]):continue
                    check=current_device(row,uuid,saved_mount)
                    if check["desc_mounts"]:raise ValueError("A filesystem became mounted. Unmount it first.")
                    ui.run("LOCKING LUKS DRIVE",["udisksctl","lock","--block-device",path,"--no-user-interaction"])
                    manager_log(state_dir,"LOCK "+path,"Locked")
                else:raise ValueError("Select a LUKS encrypted container to unlock or lock.")
            elif key=="e":
                if fresh["path"]!=fresh["root"]:raise ValueError("Select the physical disk row to safely eject the drive.")
                if fresh["disk_mounts"] or fresh["disk_open_crypt"]:raise ValueError("Unmount all filesystems and lock encrypted containers before ejecting.")
                if not ui.confirm("SAFELY EJECT DRIVE",[path,"All partitions must be unmounted. Power-off may affect other disks in the same USB enclosure. Continue?"]):continue
                check=current_device(row,uuid,saved_mount)
                if check["disk_mounts"] or check["disk_open_crypt"]:raise ValueError("The drive is in use again. Do not eject it.")
                ui.run("SAFELY EJECTING DRIVE",["udisksctl","power-off","--block-device",path,"--no-user-interaction"])
                manager_log(state_dir,"EJECT "+path,"Powered off safely")
        except (OSError,ValueError,subprocess.SubprocessError) as exc:
            message=str(exc) if isinstance(exc,ValueError) else "The storage operation failed. Check the device connection and permissions."
            manager_log(state_dir,"DRIVE OPERATION",message)
            ui.message("DRIVE OPERATION FAILED",[message],True)

def manual_destination(ui,saved):
    while True:
        body=["Current: "+(saved or "Not selected"),
              "Enter an existing writable folder. Mount a drive with M first.",
              "Example: /media/"+os.environ.get("USER","you")+"/BackupDrive"]
        entered=ui.ask("SELECT BACKUP DESTINATION",body,"Path (Enter cancels): ")
        if not entered:return None
        try:
            path=os.path.realpath(os.path.expanduser(entered) if entered.startswith("~/") else entered)
            if not os.path.isdir(path) or not os.access(path,os.W_OK):
                raise ValueError("Folder not found or not writable. Mount the drive and choose an existing directory.")
            if any(c in path for c in "\r\n"):raise ValueError("Folder names containing line breaks cannot be saved.")
            identity=mount_identity(path)
            if not identity[0] or not identity[1]:raise ValueError("The filesystem could not be identified.")
            if identity[0] in ("/",raw_mount("TARGET",str(Path.home()))):
                if ui.ask("LOCAL DRIVE WARNING",["This is on the system or home filesystem.","An external drive is recommended."],"Type LOCAL: ")!="LOCAL":return None
            if ui.ask("CONFIRM DESTINATION",["Destination: "+path,"Filesystem: "+identity[0],
                "Device: "+identity[1],"UUID: "+(identity[2] or "unavailable")],"Use this destination? [y/N] ").lower()!="y":return None
            if mount_identity(path)!=identity:raise ValueError("The mounted drive changed. Select it again.")
            return path,identity
        except (OSError,ValueError,subprocess.SubprocessError) as exc:
            ui.message("DESTINATION NOT AVAILABLE",[str(exc) if isinstance(exc,ValueError) else "The filesystem could not be identified. Check the connection."],True)
def storage_ui(mode,result,state_dir,saved,target,device,uuid,background=""):
    ui=Terminal(background)
    try:
        selection=None;expected=None
        if mode=="destination":
            item=manual_destination(ui,saved)
            if item:selection,expected=item
        elif mode=="explorer" and saved and os.path.isdir(saved) and os.path.realpath(saved)==saved:
            identity_now=mount_identity(saved)
            if identity_now!=(target,device,uuid) and not (uuid and uuid!="-" and identity_now[0]==target and identity_now[2]==uuid):
                ui.message("DRIVE CHANGED",["The saved destination is not on the original mounted filesystem."],True)
                selection=drive_manager(ui,state_dir,saved,uuid,target)
            else:
                mounted=unescape_mount(target)
                # Local/internal filesystem selections are limited to the saved
                # folder, never the whole root or home filesystem.
                root=mounted if standard_external_mount(mounted) else saved
                selection=Explorer(root,saved,saved,ui,state_dir).browse()
        else:
            selection=drive_manager(ui,state_dir,saved,uuid,target)
        if selection:
            selected=os.path.realpath(selection)
            if any(c in selected for c in "\r\n"):raise ValueError("Folder names containing line breaks cannot be saved as destinations.")
            values=mount_identity(selected)
            if expected is not None and values!=expected:raise ValueError("The mounted drive changed. Destination not saved.")
            # Bash independently rechecks these literal fields before saving.
            Path(result).write_text("\n".join((selected,*values))+"\n",encoding="utf-8")
            manager_log(state_dir,"DESTINATION",selected)
    except (OSError,ValueError,subprocess.SubprocessError,KeyboardInterrupt) as exc:
        if not isinstance(exc,KeyboardInterrupt):
            ui.message("STORAGE MANAGER",[str(exc) if isinstance(exc,ValueError) else "The selected drive or directory could not be opened."],True)
    finally:
        ui.restore()

def remote_inventory():
    """List names/types only. Do not read or print OAuth tokens/config secrets."""
    raw=cmd_output(["rclone","listremotes","--long","--ask-password=false"],timeout=10)
    rows=[]
    for line in raw.splitlines():
        parts=line.rsplit(None,1)
        if len(parts)==2 and parts[0].endswith(":") and all(c.isprintable() for c in parts[0]):
            rows.append((parts[0],parts[1]))
    return rows

def connection_progress(ui,title,args,remote,oauth=False):
    """Run rclone under a cancellable progress dialog, hiding raw output.

    OAuth uses rclone's own local browser callback. Account passwords and MFA
    are only entered on Dropbox's official login page, not into darc.
    The moving bar means time is unknown, not a made-up completion percentage.
    """
    child=subprocess.Popen(args,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    os.set_blocking(child.stdout.fileno(),False)
    fd=0; old=termios.tcgetattr(fd); start=time.monotonic()
    diagnostic=""; url=""; cancelled=False
    timeout=300 if oauth else 60
    try:
        tty.setcbreak(fd)
        while True:
            tick=int((time.monotonic()-start)*5)%20
            bar="["+"-"*tick+">"+"-"*(19-tick)+"]  Working..."
            body=["Remote: "+remote,bar]
            if oauth:
                body+=["Sign in and approve access in your browser.",
                       "Dropbox credentials and MFA stay in the browser."]
                if url:body+=["If needed, open this local sign-in link:",url]
            else:body+=["Checking remote access; no file contents are downloaded."]
            body+=["Esc / Q: Cancel connection"]
            ui.dialog(title,body)
            ready=select.select([fd,child.stdout],[],[],0.2)[0]
            if child.stdout in ready:
                chunk=os.read(child.stdout.fileno(),8192).decode("utf-8","replace")
                # Keep only transient diagnostics in memory; never echo them,
                # since some rclone config versions print the stored token.
                diagnostic=(diagnostic+chunk)[-16384:]
                if oauth:
                    m=re.search(r"http://(?:127\.0\.0\.1|localhost):[0-9]+/auth\?state=[A-Za-z0-9._~%-]+",diagnostic)
                    if m:url=m.group(0)
            if fd in ready and os.read(fd,1) in (b"\x1b",b"q",b"Q"):
                cancelled=True;break
            if time.monotonic()-start>timeout:
                cancelled=True;break
            if child.poll() is not None:break
        if cancelled:
            return False,"Connection cancelled or timed out. You can retry from the source dialog."
        if child.returncode==0:return True,""
        lower=diagnostic.lower()
        if any(x in lower for x in ("unauthorized","invalid_grant","token","401","oauth")):
            return False,"Dropbox sign-in was not accepted or needs to be renewed. Select Reconnect and try again."
        return False,"rclone could not connect. Check the network, remote configuration and browser sign-in."
    finally:
        termios.tcsetattr(fd,termios.TCSADRAIN,old)
        if child.poll() is None:
            child.terminate()
            try:child.wait(timeout=3)
            except subprocess.TimeoutExpired:child.kill();child.wait()
        child.stdout.close()
        diagnostic="";url=""

def verify_remote(ui,remote):
    return connection_progress(ui,"CONNECTING TO DROPBOX / REMOTE",
        ["rclone","lsf",remote,"--max-depth","1","--ask-password=false",
         "--retries","1","--low-level-retries","2","--contimeout","10s","--timeout","20s"],remote)

def source_dialog(result,state_dir,saved,background):
    ui=Terminal(background);index=0
    try:
        while True:
            try:rows=remote_inventory()
            except (OSError,ValueError,subprocess.SubprocessError):
                ui.message("REMOTE CONFIGURATION UNAVAILABLE",
                    ["rclone could not list the configured accounts.","Reopen darc to unlock the configuration or check rclone config."],True);return
            if saved in [r[0] for r in rows] and not getattr(ui,"source_initialized",False):
                index=next(i for i,r in enumerate(rows) if r[0]==saved)
            ui.source_initialized=True
            index=max(0,min(index,len(rows)-1))
            ui.clear()
            if not ui.usable():
                if ui.key() in ("q","esc"):return
                continue
            ui.rule("top");ui.line("darc // DROPBOX CONNECTION",ui.cyan)
            ui.line("Current source: "+(saved or "Not connected"));ui.rule()
            limit=max(1,ui.height-8);off=max(0,min(len(rows)-limit,index-limit//2))
            for i,(remote,kind) in enumerate(rows[off:off+limit],off):
                ui.line(("> " if i==index else "  ")+remote+"  ["+kind+"]"+("  *CURRENT" if remote==saved else ""),
                    ui.rev+ui.cyan if i==index else ui.grey)
            if not rows:ui.line("No configured remotes. Press N to connect Dropbox.")
            ui.line("Up/Down: select a remote. Enter: check access.")
            ui.rule();ui.footer([
                [("Enter",":Connect"),("N","ew Dropbox"),("C","onnect again"),("F","resh"),("Q","uit")],
                [("↵","Connect"),("N","ew"),("C","Reconnect"),("F","resh"),("Q","uit")],
                [("↵","Connect"),("N",""),("C",""),("F",""),("Q","uit")]])
            key=ui.key()
            if key in ("q","esc"):return
            if key in ("j","down"):index+=1;continue
            if key in ("k","up"):index-=1;continue
            if key in ("f","resize"):continue
            chosen=rows[index] if rows else None
            if key=="n":
                name=ui.ask("NEW DROPBOX ACCOUNT",
                    ["Choose a new rclone remote name (for example, dropbox).",
                     "The official Dropbox sign-in will open in your default browser."],"Remote name (Enter cancels): ")
                if not name:continue
                if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}",name):
                    ui.message("INVALID REMOTE NAME",["Use letters, numbers, underscores, periods or hyphens."],True);continue
                if name+":" in [r[0] for r in remote_inventory()]:
                    ui.message("REMOTE ALREADY EXISTS",["Choose a different name or reconnect the existing remote."],True);continue
                if not ui.confirm("AUTHORIZE DROPBOX",["Create remote "+name+": and authorize it in the browser?"]):continue
                # Recheck after confirmation in case another rclone process
                # configured this name while the user considered the question.
                if name+":" in [r[0] for r in remote_inventory()]:
                    ui.message("REMOTE ALREADY EXISTS",["The remote name is now in use. Refresh and choose another."],True);continue
                ok,detail=connection_progress(ui,"AUTHORIZING DROPBOX",
                    ["rclone","config","create",name,"dropbox","config_is_local=true",
                     "--ask-password=false","--auto-confirm"],name+":",oauth=True)
                if not ok:
                    ui.message("DROPBOX CONNECTION NOT COMPLETED",[detail,
                        "An unfinished remote may remain in rclone; select it and reconnect if necessary."],True);continue
                remote=name+":"
            elif key=="c" and chosen:
                remote,kind=chosen
                if kind!="dropbox":
                    ui.message("RECONNECT DROPBOX ONLY",["Select a Dropbox remote. Other backend logins use rclone config."],True);continue
                if not ui.confirm("RECONNECT DROPBOX",["Renew authorization for "+remote,
                   "The browser will ask you to sign in and approve access."]):continue
                if (remote,"dropbox") not in remote_inventory():
                    ui.message("REMOTE CHANGED",["Refresh the list before reconnecting this remote."],True);continue
                ok,detail=connection_progress(ui,"RECONNECTING DROPBOX",
                    ["rclone","config","update",remote[:-1],"config_refresh_token=true","config_is_local=true",
                     "--ask-password=false","--auto-confirm"],remote,oauth=True)
                if not ok:ui.message("DROPBOX RECONNECT FAILED",[detail],True);continue
            elif key=="enter" and chosen:remote=chosen[0]
            else:continue
            ok,detail=verify_remote(ui,remote)
            if not ok:
                ui.message("REMOTE CONNECTION FAILED",[detail,"Press C on a Dropbox remote to renew login."],True);continue
            ui.message("CONNECTION READY",["Remote: "+remote,"[====================] 100%","Access verified. Your backup source will be remembered."])
            Path(result).write_text(remote+"\n",encoding="utf-8")
            manager_log(state_dir,"SOURCE CONNECTION","Verified "+remote)
            return
    except (OSError,ValueError,subprocess.SubprocessError) as exc:
        ui.message("CONNECTION FAILED",["Unable to finish the connection. Check rclone configuration and try again."],True)
    except KeyboardInterrupt:pass
    finally:ui.restore()

def folder_picker(db_path,source,selection_path,background):
    """Browse all discovered paths; check files or recursive folders.
    A whole-folder check deliberately includes every descendant, including
    files added after inventory. No explicit excludes are synthesized.
    """
    ui=Terminal(background);db=None;folder="";index=0;search=""
    try:
        db=sqlite3.connect(Path(db_path).resolve().as_uri()+"?mode=ro",uri=True)
        if get_meta(db,"source")!=source or get_meta(db,"phase")!="INVENTORY":
            ui.message("INVENTORY NOT READY",["Refresh Dropbox and wait for its listing to finish."],True);return
        try:all_items,chosen=read_selection(selection_path,source)
        except (OSError,ValueError,TypeError):all_items=False;chosen={}
        stale=[name for name,is_dir in chosen.items()
               if db.execute("SELECT 1 FROM entries WHERE path=? AND is_dir=?",(name,int(is_dir))).fetchone() is None]
        for name in stale:chosen.pop(name,None)
        def parent_selected(path):
            parent=path.rpartition("/")[0]
            while parent:
                if chosen.get(parent) is True:return True
                parent=parent.rpartition("/")[0]
            return False
        while True:
            ui.clear()
            if not ui.usable():
                if ui.key() in ("q","esc"):return
                continue
            if search:
                where="path<>'' AND instr(lower(path),lower(?))>0";params=(search,)
            else:where="parent=? AND path<>''";params=(folder,)
            count=db.execute("SELECT count(*) FROM entries WHERE "+where,params).fetchone()[0]
            index=max(0,min(index,max(0,count-1)))
            limit=max(1,ui.height-10);off=max(0,min(max(0,count-limit),index-limit//2))
            rows=list(db.execute("SELECT path,name,is_dir,size FROM entries WHERE "+where+
                       " ORDER BY is_dir DESC,path LIMIT ? OFFSET ?",(*params,limit,off)))
            ui.rule("top");ui.line("darc // SELECT DROPBOX BACKUP ITEMS",ui.cyan)
            ui.line("Browse: "+("/"+folder if not search else "Find: "+search))
            dirs=sum(chosen.values())
            label="ALL Dropbox (includes root files)" if all_items else f"{dirs} folder(s), {len(chosen)-dirs} file(s) selected"
            ui.line(label,ui.green if all_items or chosen else ui.yellow)
            ui.rule()
            for i,(path,name,is_dir,size) in enumerate(rows,off):
                included=all_items or path in chosen or parent_selected(path)
                # Mark partially selected ancestors so nested choices are visible.
                partial=not included and is_dir and any(k.startswith(path+"/") for k in chosen)
                mark="[x]" if included else "[-]" if partial else "[ ]"
                caption=("> " if i==index else "  ")+mark+" "+("[DIR] " if is_dir else "[FILE] ")+(path if search else name)+("/" if is_dir else "  "+human_bytes(size))
                ui.line(caption,(ui.rev if i==index else "")+(ui.green if included else ui.cyan if is_dir else ui.grey))
            if not rows:ui.line("(empty folder or no matches)")
            ui.line(f"Items {min(off+1,count)}-{min(off+len(rows),count)} of {count} | Folder selection includes everything inside.",ui.grey)
            if stale:ui.line(f"{len(stale)} previous item(s) no longer exist; review before saving.",ui.yellow)
            else:ui.line("Space checks item | Enter opens folder | Backspace goes up",ui.grey)
            ui.rule();ui.footer([
                [("Space",":Check"),("Enter",":Open"),("Back",":Up"),("A","ll"),("C","lear"),("F","ind"),("S","ave"),("Q","uit")],
                [("Spc",":Check"),("↵","Open"),("←","Up"),("A","ll"),("C","lr"),("F","ind"),("S","ave"),("Q","uit")],
                [("Spc",""),("↵",""),("←",""),("A",""),("C",""),("F",""),("S",""),("Q","")]])
            key=ui.key()
            if key in ("q","esc"):return
            if key in ("j","down"):index+=1;continue
            if key in ("k","up"):index-=1;continue
            if key=="resize":continue
            if key=="back":
                if search:search=""
                else:folder=folder.rpartition("/")[0]
                index=0;continue
            if key=="a":all_items=True;chosen={};continue
            if key=="c":all_items=False;chosen={};continue
            if key=="f":
                search=ui.ask("FIND DROPBOX ITEMS",["Search names/paths anywhere in the completed inventory.","Empty input returns to folder view."],"Find: ")
                index=0;continue
            if key=="s":
                if not all_items and not chosen:
                    ui.message("NOTHING SELECTED",["Check at least one file or folder, or press A for all Dropbox."],True);continue
                if not ui.confirm("SAVE BACKUP SELECTION",[label,"Folders include every nested file and folder.","Press R in the dashboard to start copying."]):continue
                import tempfile
                data={"source":source,"mode":"all" if all_items else "items",
                      "items":[{"path":name,"dir":is_dir} for name,is_dir in sorted(chosen.items())]}
                fd,temp=tempfile.mkstemp(prefix="selection-",dir=str(Path(selection_path).parent))
                try:
                    with os.fdopen(fd,"w",encoding="utf-8") as f:json.dump(data,f,ensure_ascii=False);f.write("\n")
                    os.replace(temp,selection_path)
                finally:
                    if os.path.exists(temp):os.unlink(temp)
                return
            row=rows[index-off] if rows and 0<=index-off<len(rows) else None
            if not row:continue
            path,name,is_dir,_=row
            if key=="enter" and is_dir:folder=path;search="";index=0;continue
            if key not in (" ","enter"):continue
            if all_items or parent_selected(path):
                ui.message("INCLUDED BY A FOLDER",["All Dropbox or a parent folder is selected.","Clear that selection first if you want individual items."],True);continue
            if any(c in path for c in "\r\n\0"):
                ui.message("UNSUPPORTED INDIVIDUAL PATH",["This name contains a line break. Select its parent folder or all Dropbox."],True);continue
            if path in chosen:del chosen[path]
            else:
                if is_dir:
                    chosen={k:v for k,v in chosen.items() if not k.startswith(path+"/")}
                chosen[path]=bool(is_dir)
    except (OSError,ValueError,sqlite3.Error):
        ui.message("FOLDER LIST UNAVAILABLE",["Refresh Dropbox with T and try again."],True)
    finally:
        if db is not None:db.close()
        ui.restore()

def rebind_preferred(saved,target,uuid):
    """Recognize a remounted UUID at a new location without guessing folders."""
    if not uuid or uuid=="-" or not saved or not target:return
    old=unescape_mount(target)
    if not within(saved,old):return
    relative=os.path.relpath(saved,old)
    try:
        rows=json.loads(cmd_output(["findmnt","--json","--evaluate","--source","UUID="+uuid,"--output","TARGET,SOURCE,UUID"])).get("filesystems",[])
        matches=[]
        for row in rows:
            mount=row.get("target")
            if row.get("uuid")!=uuid or not mount or not standard_external_mount(mount):continue
            candidate=os.path.normpath(os.path.join(mount,relative))
            if within(candidate,mount) and os.path.isdir(candidate) and os.path.realpath(candidate)==candidate and raw_mount("UUID",candidate)==uuid:
                matches.append(candidate)
        if len(set(matches))==1:print(matches[0])
    except (OSError,ValueError,subprocess.SubprocessError):pass

if __name__=="__main__":
    if sys.argv[1]=="storage": storage_ui(*sys.argv[2:]); sys.exit(0)
    if sys.argv[1]=="source": source_dialog(*sys.argv[2:]); sys.exit(0)
    if sys.argv[1]=="picker": folder_picker(*sys.argv[2:]); sys.exit(0)
    if sys.argv[1]=="selection":
        try:print(selection_label(*sys.argv[2:]));sys.exit(0)
        except (OSError,ValueError,TypeError):sys.exit(1)
    if sys.argv[1]=="rebind": rebind_preferred(*sys.argv[2:]); sys.exit(0)
    if sys.argv[1]=="devices": print(json.dumps(inventory(*sys.argv[2:]))); sys.exit(0)
    if sys.argv[1]=="space": print("\t".join(space_status(sys.argv[2]))); sys.exit(0)
    if sys.argv[1]=="worker": sys.exit(worker(*sys.argv[2:]))
    if sys.argv[1]=="snapshot":
        path,status,follow,idx,offset,maxrows=sys.argv[2:]
        snapshot(path,status,follow=="1",int(idx),int(offset),int(maxrows))
    else: sys.exit(2)
DARC_ENGINE
}

usage() {
  cat <<'EOF'
darc 3.3.0 — Dropbox archive and recovery console
Author: Teo Espero
Usage: ./darc.sh [--help | --version | --history]
Interactive Linux terminal backup manager for configured rclone remotes.
Choose a remote and an existing destination directory, then start or resume.
A pause requests a graceful stop; the next run skips unchanged files.
Startup checks required packages, asks before APT installation, and uses
local hidden password prompts for sudo and encrypted rclone configuration.
Shortcuts: r resume, p pause, m drive manager, e destination explorer,
f follow, j/k scroll, [/] folders, x dismiss error, q quit.
Explorer supports folder creation, no-overwrite rename, and confirmed deletion.
The grid uses the terminal's full width and height, repainting only changed rows.
B selects files/folders (Space checks, Enter opens, A all, S saves); T refreshes.
Connecting to a source starts a read-only inventory before any backup.
D, M, E and S open centered dialogs. Source offers new/reconnect Dropbox OAuth
through the official browser login and read-only connection verification.
Set DARC_ASCII=1 for ASCII borders on terminals without Unicode support.
udisks2 is offered on first use of drive management if it is not installed.
Backups never use rclone sync or delete; old versions of replaced files
are kept under Versions. Completed files do not need to be downloaded again.
Backups require at least 30% user-available space on the destination;
new backups are blocked and running backups pause below this limit.
The newest-first log is available at ~/.local/state/dropbox-vault/darc.log
(or the corresponding directory under XDG_STATE_HOME).
EOF
}
case "${1:-}" in
  --internal-storage) shift; engine storage "$@" ;;
  --internal-source) shift; engine source "$@" ;;
  --internal-picker) shift; engine picker "$@" ;;
  --internal-selection) shift; engine selection "$@" ;;
  --internal-rebind) shift; engine rebind "$@" ;;
  --internal-devices) shift; engine devices "$@" ;;
  --internal-space) shift; engine space "$@" ;;
  --internal-worker) shift; engine worker "$@" ;;
  --internal-view) shift; engine snapshot "$@" ;;
  --help|-h) usage; exit 0 ;;
  # Expose the same revision history as the source header without duplicating it.
  --history)
    while IFS= read -r line; do
      [[ "$line" == "# ARCHITECTURE:"* ]] && break
      [[ "$line" == "# "* ]] && printf '%s\n' "${line#\# }"
    done < "$SCRIPT_PATH"
    exit 0 ;;
  --version) printf '%s\n' "$VERSION"; exit 0 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac

if [[ ! -t 0 || ! -t 1 ]]; then
  printf 'Run this script in an interactive terminal.\n' >&2
  exit 1
fi
# Startup uses only Bash builtins until dependencies are installed. This lets
# the installer itself appear even if Python, rclone or ncurses are missing.
boot_width() {
  BOOT_WIDTH=68
  local cols
  if command -v tput >/dev/null 2>&1; then
    cols=$(tput cols 2>/dev/null || printf '68')
    if [[ "$cols" =~ ^[0-9]+$ ]]; then
      BOOT_WIDTH=$((cols < 68 ? cols : 68))
      (( BOOT_WIDTH >= 12 )) || BOOT_WIDTH=12
    fi
  fi
}
boot_line() {
  local value="$1" n=$((BOOT_WIDTH-4))
  value="${value//[[:cntrl:]]/ }"
  (( ${#value} <= n )) || value="${value:0:n-3}..."
  printf '%s%s%s %s%-*s%s %s%s%s\n' "$BOOT_PINK" "$BOOT_V" "$BOOT_RESET" "${2:-}" "$n" "$value" "$BOOT_RESET" "$BOOT_PINK" "$BOOT_V" "$BOOT_RESET"
}
boot_rule() {
  local line l="$BOOT_ML" r="$BOOT_MR"
  case "${1:-mid}" in top) l=$BOOT_TL; r=$BOOT_TR;; bottom) l=$BOOT_BL; r=$BOOT_BR;; esac
  printf -v line '%*s' "$((BOOT_WIDTH-2))" ''
  printf '%s%s%s%s%s\n' "$BOOT_PINK" "$l" "${line// /$BOOT_H}" "$r" "$BOOT_RESET"
}
boot_dialog() {
  local title="$1" pct="$2" detail="$3" extra="${4:-}" field="${5:-}" n filled left a b field_row=6
  boot_width
  local frame
  frame=$(
  boot_rule top
  boot_line "darc // STARTUP CONSOLE v$VERSION" "$BOOT_CYAN"
  boot_rule
  boot_line "$title" "$BOOT_CYAN"
  boot_line "$detail"
  [[ -z "$extra" ]] || { boot_line "$extra"; }
  if [[ "$pct" =~ ^[0-9]+$ ]]; then
    n=$((BOOT_WIDTH-11)); filled=$((n*pct/100)); left=$((n-filled))
    printf -v a '%*s' "$filled" ''; printf -v b '%*s' "$left" ''
    printf '%s%s%s [%s%s%s%s%s] %3d%% %s%s%s\n' "$BOOT_PINK" "$BOOT_V" "$BOOT_RESET" "$BOOT_CYAN" "${a// /=}" "$BOOT_GREY" "${b// /-}" "$BOOT_RESET" "$pct" "$BOOT_PINK" "$BOOT_V" "$BOOT_RESET"
  fi
  [[ -z "$field" ]] || boot_line "$field" "$BOOT_CYAN"
  boot_rule bottom
  )
  # Package install progress updates in-place, without clearing first.
  printf '\e[H\e[?25h%s\n\e[J' "$frame"
  if [[ -n "$field" ]]; then
    # Place keyboard input *inside* the bordered dialog, after the label.
    # No dependencies are needed here, even if Python isn't installed.
    [[ -z "$extra" ]] || field_row=$((field_row+1))
    [[ ! "$pct" =~ ^[0-9]+$ ]] || field_row=$((field_row+1))
    printf '\e[%d;%dH' "$field_row" "$((3+${#field}))"
  fi
}
boot_password() {
  # Read directly from the user's terminal, with echo and shell tracing disabled.
  # Never put the password on a command line or in a file.
  set +x
  BOOT_PASSWORD=""
  boot_dialog "$1" "" "$2" "Password input is hidden. Enter empty to cancel." "Password: "
  if ! IFS= read -r -s BOOT_PASSWORD; then BOOT_PASSWORD=""; return 1; fi
  [[ -n "$BOOT_PASSWORD" ]]
}
boot_error() {
  boot_dialog "ERROR // $1" "" "$2" "$3" "Press Enter to continue or exit... "
  IFS= read -r _ || :
}
BOOT_RESET=''; BOOT_CYAN=''; BOOT_PINK=''; BOOT_GREY=''
BOOT_V='│'; BOOT_H='─'; BOOT_TL='┌'; BOOT_TR='┐'; BOOT_ML='├'; BOOT_MR='┤'; BOOT_BL='└'; BOOT_BR='┘'
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *UTF-8*|*utf8*|*utf-8*|*UTF8*) ;; *) DARC_ASCII=1;; esac
export DARC_ASCII
if [[ "${DARC_ASCII:-0}" == 1 ]]; then
  BOOT_V='|'; BOOT_H='-'; BOOT_TL='+'; BOOT_TR='+'; BOOT_ML='+'; BOOT_MR='+'; BOOT_BL='+'; BOOT_BR='+'
fi
# Clear once when starting up, not each time an install stage is polled.
printf '\e[H\e[2J\e[?25h'
if [[ "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]]; then
  BOOT_RESET=$'\e[0m'; BOOT_CYAN=$'\e[96m'; BOOT_PINK=$'\e[95m'; BOOT_GREY=$'\e[90m'
fi
BOOT_PASSWORD=""
BOOT_CANCELLED=0
BOOT_INSTALL_LOG=""
declare -a DARC_DEPS=(fold tac head ln python3 rclone findmnt lsblk flock realpath sha256sum date tail tr wc df tput mktemp mkdir mv chmod grep cut rm sleep env)
declare -a BOOT_PACKAGES=()
discover_dependencies() {
  local dep pkg
  local -A seen=()
  BOOT_PACKAGES=()
  for dep in "${DARC_DEPS[@]}"; do
    command -v "$dep" >/dev/null 2>&1 && continue
    case "$dep" in
      rclone) pkg=rclone ;;
      udisksctl) pkg=udisks2 ;;
      python3) pkg=python3 ;;
      findmnt|lsblk|flock) pkg=util-linux ;;
      tput) pkg=ncurses-bin ;;
      grep) pkg=grep ;;
      *) pkg=coreutils ;;
    esac
    if [[ -z "${seen[$pkg]:-}" ]]; then BOOT_PACKAGES+=("$pkg"); seen[$pkg]=1; fi
  done
}
boot_sudo() {
  BOOT_SUDO=()
  (( EUID == 0 )) && return 0
  if ! command -v sudo >/dev/null 2>&1; then
    boot_error "Administrator access needed" "sudo is not installed." "Ask an administrator to install: ${BOOT_PACKAGES[*]}."
    return 1
  fi
  BOOT_SUDO=(sudo -n)
  if sudo -n -v >/dev/null 2>&1; then return 0; fi
  local attempt
  for attempt in 1 2 3; do
    boot_password "ADMINISTRATOR AUTHENTICATION" "Enter your Linux sudo password ($attempt/3)." || { BOOT_PASSWORD=""; return 1; }
    # printf is a Bash builtin; the password travels only through stdin to sudo.
    if printf '%s\n' "$BOOT_PASSWORD" | sudo -S -p '' -v >/dev/null 2>&1; then
      BOOT_PASSWORD=""; unset BOOT_PASSWORD; return 0
    fi
    BOOT_PASSWORD=""
  done
  boot_error "Authentication failed" "The password was not accepted or sudo access is unavailable." "Run the installer as an authorized Linux administrator."
  return 1
}
apt_stage() {
  local title="$1" pct="$2"; shift 2
  local pid rc last_line=""
  # apt-get owns package installation. Never discard or forcibly kill dpkg
  # because a UI redraw or a Ctrl-C was requested.
  "$@" >"$BOOT_INSTALL_LOG" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if command -v tail >/dev/null 2>&1; then
      last_line=$(tail -n 1 -- "$BOOT_INSTALL_LOG" 2>/dev/null || :)
    fi
    if (( BOOT_CANCELLED )); then
      boot_dialog "FINISHING SAFE PACKAGE OPERATION" "$pct" "Waiting for the package manager to stop safely." "$last_line"
    else
      boot_dialog "$title" "$pct" "Setup stages (not download percentage)." "${last_line:-Waiting for package manager...}"
    fi
    sleep 0.5
  done
  wait "$pid"; rc=$?
  return "$rc"
}
bootstrap() {
  local choice dep
  boot_dialog "CHECKING DEPENDENCIES" 0 "Checking Linux utilities and rclone..."
  discover_dependencies
  if (( ${#BOOT_PACKAGES[@]} == 0 )); then
    boot_dialog "DEPENDENCIES READY" 100 "All required commands are installed."
    sleep 0.4
    return 0
  fi
  boot_dialog "INSTALL REQUIRED DEPENDENCIES?" 10 "Missing packages: ${BOOT_PACKAGES[*]}" "APT installation needs administrator permission." "Install dependencies? [y/N]: "
  IFS= read -r choice || return 1
  [[ "$choice" =~ ^[Yy]$ ]] || return 1
  if ! command -v apt-get >/dev/null 2>&1; then
    boot_error "APT not available" "Automatic installation supports Ubuntu/Debian." "Install these packages manually: ${BOOT_PACKAGES[*]}."
    return 1
  fi
  if ! command -v mktemp >/dev/null || ! command -v sleep >/dev/null || ! command -v env >/dev/null; then
    boot_error "Core system tools missing" "Automatic installation requires mktemp, sleep and env." "Install GNU coreutils manually, then reopen darc."
    return 1
  fi
  boot_sudo || return 1
  BOOT_INSTALL_LOG=$(mktemp "${TMPDIR:-/tmp}/darc-apt.XXXXXX") || return 1
  BOOT_CANCELLED=0
  trap 'BOOT_CANCELLED=1' INT TERM HUP
  if ! apt_stage "UPDATING PACKAGE INDEX" 25 "${BOOT_SUDO[@]}" apt-get update; then
    trap - INT TERM HUP
    boot_error "Package index update failed" "Check the internet connection and APT repositories." "Installer log: $BOOT_INSTALL_LOG"
    return 1
  fi
  if (( BOOT_CANCELLED )); then trap - INT TERM HUP; return 1; fi
  if ! apt_stage "INSTALLING REQUIRED PACKAGES" 60 "${BOOT_SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${BOOT_PACKAGES[@]}"; then
    trap - INT TERM HUP
    boot_error "Package installation failed" "Check APT or ask an administrator for assistance." "Installer log: $BOOT_INSTALL_LOG"
    return 1
  fi
  trap - INT TERM HUP
  (( BOOT_CANCELLED )) && return 1
  boot_dialog "VERIFYING REQUIRED COMMANDS" 90 "Checking the newly installed packages..."
  discover_dependencies
  if (( ${#BOOT_PACKAGES[@]} )); then
    boot_error "Some dependencies are still missing" "Missing: ${BOOT_PACKAGES[*]}" "Installer log: $BOOT_INSTALL_LOG"
    return 1
  fi
  rm -f -- "$BOOT_INSTALL_LOG"
  boot_dialog "DEPENDENCIES READY" 100 "Installation successful. All requirements are available."
  sleep 0.4
  return 0
}
unlock_rclone_config() {
  local probe attempt lower
  # Suppress rclone's raw terminal password prompt; use this local dialog.
  # Dropbox account login remains the official OAuth browser flow.
  export RCLONE_ASK_PASSWORD=false
  if probe=$(rclone listremotes --ask-password=false 2>&1); then return 0; fi
  lower="${probe,,}"
  case "$lower" in
    *decrypt*|*encrypted*|*password*config*|*config*password*)
      for attempt in 1 2 3; do
        boot_password "UNLOCK RCLONE CONFIGURATION" "Enter the rclone configuration password ($attempt/3)." || { BOOT_PASSWORD=""; return 1; }
        if RCLONE_CONFIG_PASS="$BOOT_PASSWORD" rclone listremotes --ask-password=false >/dev/null 2>&1; then
          export RCLONE_CONFIG_PASS="$BOOT_PASSWORD"
          BOOT_PASSWORD=""; unset BOOT_PASSWORD
          boot_dialog "CONFIGURATION UNLOCKED" 100 "Remote configuration is available for this session."
          return 0
        fi
        BOOT_PASSWORD=""
      done
      boot_error "Configuration locked" "The supplied rclone configuration password was not accepted." "Check the password and reopen darc."
      return 1 ;;
    *)
      boot_error "Remote configuration unavailable" "rclone could not load its configuration." "Run rclone config to repair it, then reopen darc."
      return 1 ;;
  esac
}

bootstrap || { printf '\e[0m\e[?25h\nStartup cancelled or incomplete.\n'; exit 1; }
SCRIPT_PATH="$(realpath -- "${BASH_SOURCE[0]}")" || exit 1
if ! mkdir -p -- "$CONFIG_DIR" "$STATE_DIR/logs" 2>/dev/null || ! chmod 700 -- "$CONFIG_DIR" "$STATE_DIR" "$STATE_DIR/logs" 2>/dev/null; then
  boot_error "Cannot create local settings" "The local configuration or log directory is unavailable." "Check home-directory permissions and free space."
  exit 1
fi
# Route unexpected shell/tool diagnostics away from the visible grid. Primary
# job logs remain human-readable/newest-first; this is a private debug log.
if ! { exec 2>>"$STATE_DIR/ui-diagnostics.log"; }; then
  boot_error "Cannot open local log" "darc could not create its private diagnostic log." "Check local disk space and permissions."
  exit 1
fi
# Only one Vault instance may operate on this user's saved profile at once.
exec 9>"$STATE_DIR/lock"
flock -n 9 || { boot_error "Already running" "Another darc instance is using this profile." "Close the other instance and launch again."; exit 1; }
unlock_rclone_config || exit 1
if [[ "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]]; then
  RESET=$'\e[0m'; BOLD=$'\e[1m'; DIM=$'\e[2m'
  if [[ "$(tput colors 2>/dev/null || echo 0)" =~ ^[0-9]+$ ]] && (( $(tput colors 2>/dev/null || echo 0) >= 256 )); then
    CYAN=$'\e[38;5;51m'; MAGENTA=$'\e[38;5;201m'; GREEN=$'\e[38;5;118m'
    YELLOW=$'\e[38;5;226m'; RED=$'\e[38;5;196m'; GREY=$'\e[38;5;244m'; BLUE=$'\e[38;5;111m'
  else
    CYAN=$'\e[96m'; MAGENTA=$'\e[95m'; GREEN=$'\e[92m'; YELLOW=$'\e[93m'
    RED=$'\e[91m'; GREY=$'\e[90m'; BLUE=$'\e[94m'
  fi
fi

# Store literal lines, not executable shell code. No credentials are stored here.
save_config() {
  local temp
  temp=$(mktemp "$CONFIG_DIR/settings.XXXXXX") || return 1
  if printf '%s\n' "$SOURCE" "$DEST" "$MOUNT_TARGET" "$MOUNT_SOURCE" "$MOUNT_UUID" >"$temp" &&
     mv -f -- "$temp" "$CONFIG"; then
    return 0
  fi
  rm -f -- "$temp"; return 1
}
load_config() {
  local -a lines=()
  [[ -f "$CONFIG" ]] || return 0
  mapfile -t lines <"$CONFIG"
  if (( ${#lines[@]} == 5 )); then
    SOURCE=${lines[0]}; DEST=${lines[1]}; MOUNT_TARGET=${lines[2]}
    MOUNT_SOURCE=${lines[3]}; MOUNT_UUID=${lines[4]}
  else
    NOTICE="Settings file is invalid; choose your source and destination again."
  fi
}
save_state() {
  local temp
  temp=$(mktemp "$STATE_DIR/last-run.XXXXXX") || return 1
  if printf '%s\n' "$STATUS" "$JOB_LOG" "$SOURCE" "$DEST" >"$temp" &&
     mv -f -- "$temp" "$STATE"; then return 0; fi
  rm -f -- "$temp"; return 1
}
load_state() {
  local -a lines=()
  [[ -f "$STATE" ]] || return 0
  mapfile -t lines <"$STATE"
  if (( ${#lines[@]} == 4 )) && [[ "${lines[2]}" == "$SOURCE" && "${lines[3]}" == "$DEST" ]]; then
    STATUS=${lines[0]}
    if [[ "${lines[1]}" == "$STATE_DIR/logs/"* && -f "${lines[1]}" ]]; then
      JOB_LOG=${lines[1]}
    fi
    case "$STATUS" in Running*|Verifying*|Stopping*) STATUS="Interrupted - resume available";; esac
  fi
}
reset_run() { STATUS="Ready"; JOB_LOG=""; ERROR_VISIBLE=0; LAST_ERROR=""; FOLLOW=1; FOLDER_INDEX=0; FOLDER_OFFSET=0; VIEW=tree; save_state || NOTICE="Could not save job status."; }

# findmnt returns the actual filesystem covering a path, not a guessed /media path.
# Compare UUID when available; otherwise use the reported source and mount target.
mount_field() { findmnt -n -r -o "$1" --target "$2" 2>/dev/null; }
destination_ok() {
  [[ -n "$DEST" && -d "$DEST" && -w "$DEST" && -n "$MOUNT_TARGET" ]] || return 1
  [[ "$(realpath -e -- "$DEST" 2>/dev/null)" == "$DEST" ]] || return 1
  local target device uuid
  target=$(mount_field TARGET "$DEST") || return 1
  device=$(mount_field SOURCE "$DEST") || return 1
  uuid=$(mount_field UUID "$DEST") || return 1
  [[ "$target" == "$MOUNT_TARGET" ]] || return 1
  if [[ -n "$MOUNT_UUID" && "$MOUNT_UUID" != "-" ]]; then
    [[ "$uuid" == "$MOUNT_UUID" ]] || return 1
  else
    [[ "$device" == "$MOUNT_SOURCE" ]] || return 1
  fi
}
# One common calculation is used by both the UI and independent worker.
SPACE_STATE=unknown
SPACE_PERCENT=--
SPACE_AMOUNT=--
read_space() {
  local report
  report=$(bash "$SCRIPT_PATH" --internal-space "$DEST" 2>/dev/null) || report=""
  IFS=$'\t' read -r SPACE_STATE SPACE_PERCENT SPACE_AMOUNT <<<"$report"
  [[ "$SPACE_STATE" == ok || "$SPACE_STATE" == low ]] || { SPACE_STATE=unknown; SPACE_PERCENT=--; SPACE_AMOUNT=--; }
}
space_dialog() {
  if [[ "$SPACE_STATE" == low ]]; then
    raise_error "Backup drive below 30% free" "Only $SPACE_PERCENT% ($SPACE_AMOUNT) is available. At least 30% is required." "Free space or choose a larger destination, then press R to resume." "$DEST"
  else
    raise_error "Cannot confirm free drive space" "darc could not reliably measure available space." "Check the destination drive, then press R to resume." "$DEST"
  fi
}
space_preflight() {
  read_space
  [[ "$SPACE_STATE" == ok ]] && return 0
  space_dialog
  STATUS="Paused - low disk space"
  [[ "$SPACE_STATE" == unknown ]] && STATUS="Paused - space unknown"
  NOTICE="Backup not started. At least 30% free space required."
  local run
  stop_inventory; SCAN_VIEW=0
  run=$(date '+%Y-%m-%d_%H%M%S_%N') || return 1
  JOB_LOG="$STATE_DIR/logs/$run-space-guard.log"
  if printf '%s: SPACE GUARD: %s Backup not started.\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$ERROR_DETAIL" >"$JOB_LOG"; then
    if [[ ! -e "$STATE_DIR/darc.log" || -L "$STATE_DIR/darc.log" ]]; then
      ln -sfn -- "$JOB_LOG" "$STATE_DIR/darc.log" || :
    fi
    LAST_ERROR=""; save_state || :
  fi
  return 1
}
# Separate backup trees for different remotes (including encrypted remotes).
# The stable hash prevents two similarly named sources from sharing a backup.
profile_dir() {
  local label digest
  label=$(printf '%s' "$SOURCE" | tr -c 'A-Za-z0-9._-' '_' | cut -c 1-35)
  digest=$(printf '%s' "$SOURCE" | sha256sum)
  printf '%s/Dropbox-Vault/%s-%s' "$DEST" "${label:-remote}" "${digest:0:12}"
}
# Refuse symlinks in our managed directory hierarchy. Do not follow arbitrary
# existing links or accidentally write into a nested mount.
safe_managed_dir() {
  local p="$1"
  [[ ! -L "$p" ]] || return 1
  if [[ -e "$p" ]]; then
    [[ -d "$p" && "$(mount_field TARGET "$p")" == "$MOUNT_TARGET" ]] || return 1
  fi
}
prepare_tree() {
  local root="$1" p
  for p in "$DEST/Dropbox-Vault" "$root" "$root/Files" "$root/Versions"; do
    destination_ok && safe_managed_dir "$p" || return 1
    mkdir -p -- "$p" || return 1
    safe_managed_dir "$p" || return 1
  done
}

# Cyberpunk ANSI grid. Use Unicode box drawing on UTF-8 terminals, with
# an explicit ASCII fallback. All content is measured in terminal columns.
VLINE='│'; HLINE='─'; TL='┌'; TR='┐'; BL='└'; BR='┘'
ML='├'; MR='┤'; TJOIN='┬'; BJOIN='┴'
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
  *UTF-8*|*utf8*|*utf-8*|*UTF8*) ;;
  *) DARC_ASCII=1 ;;
esac
if [[ "${DARC_ASCII:-0}" == 1 ]]; then
  VLINE='|'; HLINE='-'; TL='+'; TR='+'; BL='+'; BR='+'
  ML='+'; MR='+'; TJOIN='+'; BJOIN='+'
fi
# Keep the last painted frame. Clearing the entire terminal on every poll
# creates visible flicker and expensive redraws, even when nothing changed.
declare -a PREVIOUS_FRAME=()
PREVIOUS_WIDTH=0; PREVIOUS_HEIGHT=0; FRAME_INVALID=1
HEIGHT=24
clean() { printf '%s' "${1//[[:cntrl:]]/}"; }
ascii_only() { local LC_ALL=C; [[ "$1" != *[!\ -~]* ]]; }
fit() {
  local s="${1//[[:cntrl:]]/}" n=$2 length pad lo hi mid reduced
  if ascii_only "$s"; then
    length=${#s}
    if (( length > n )); then
      if (( n > 3 )); then s="${s:0:n-3}..."; else s="${s:0:n}"; fi
      length=${#s}
    fi
  else
    # wc -L measures display columns, rather than bytes/codepoints, so wide
    # and combining characters in file names do not shift the right border.
    length=$(printf '%s' "$s" | wc -L)
    if (( length > n )); then
      lo=0; hi=${#s}; reduced=$(( n>3 ? n-3 : n ))
      while (( lo < hi )); do
        mid=$(((lo+hi+1)/2))
        length=$(printf '%s' "${s:0:mid}" | wc -L)
        if (( length <= reduced )); then lo=$mid; else hi=$((mid-1)); fi
      done
      s="${s:0:lo}"; (( n>3 )) && s+="..."
      length=$(printf '%s' "$s" | wc -L)
    fi
  fi
  pad=$((n-length)); (( pad<0 )) && pad=0
  printf -v FITTED '%s%*s' "$s" "$pad" ''
}
# All border and padding construction stays in Bash, avoiding a subprocess
# per cell. The split junctions line up exactly with the two status columns.
span() { printf -v SPAN '%*s' "$1" ''; SPAN="${SPAN// /$HLINE}"; }
rule() {
  local kind="${1:-mid}" leftchar="$ML" rightchar="$MR" joint="" first left
  case "$kind" in
    top) leftchar="$TL"; rightchar="$TR" ;;
    bottom) leftchar="$BL"; rightchar="$BR" ;;
    split) joint="$TJOIN" ;;
    join) joint="$BJOIN" ;;
  esac
  if [[ -n "$joint" ]]; then
    left=$(((WIDTH-7)/2)); span "$((left+2))"; first=$SPAN
    span "$((WIDTH-3-left-2))"; SPAN="$first$joint$SPAN"
  else span "$((WIDTH-2))"; fi
  printf '%s%s%s%s%s\n' "$MAGENTA" "$leftchar" "$SPAN" "$rightchar" "$RESET"
}
full() {
  fit "$1" "$((WIDTH-4))"
  printf '%s%s%s %s%s%s %s%s%s\n' "$MAGENTA" "$VLINE" "$RESET" "${2:-}" "$FITTED" "$RESET" "$MAGENTA" "$VLINE" "$RESET"
}
pair() {
  local left=$(((WIDTH-7)/2)) right a
  right=$((WIDTH-7-left))
  fit "$1" "$left"; a=$FITTED; fit "$2" "$right"
  printf '%s%s%s %s%s%s %s%s%s %s%s%s %s%s%s\n' "$MAGENTA" "$VLINE" "$RESET" "${3:-}" "$a" "$RESET" "$MAGENTA" "$VLINE" "$RESET" "${4:-}" "$FITTED" "$RESET" "$MAGENTA" "$VLINE" "$RESET"
}
legend() {
  local plain="[ .. ] Pending  [ > ] Active  [OK] Done  [==] Skip  [!!] Err" pad
  if (( WIDTH < 65 )); then
    full "Grey pending / yellow active / green done" "$GREY"; return
  fi
  pad=$((WIDTH-4-${#plain})); (( pad<0 )) && pad=0
  printf '%s%s%s %s[ .. ] Pending%s  %s[ > ] Active%s  %s[OK] Done  [==] Skip%s  %s[!!] Err%s%*s %s%s%s\n' "$MAGENTA" "$VLINE" "$RESET" "$GREY" "$RESET" "$YELLOW" "$RESET" "$GREEN" "$RESET" "$RED" "$RESET" "$pad" '' "$MAGENTA" "$VLINE" "$RESET"
}
# Explicit screen transitions (manual source/destination prompts, etc.) may
# clear once; normal dashboard refreshes never call screen_clear.
screen_clear() { FRAME_INVALID=1; printf '\e[H\e[2J\e[?25l'; }
present_grid() {
  local i buffer="" part="" repaint=0 row
  if (( FRAME_INVALID || WIDTH!=PREVIOUS_WIDTH || HEIGHT!=PREVIOUS_HEIGHT )); then
    repaint=1; buffer=$'\e[H\e[2J\e[?25l'
  fi
  for ((i=0;i<HEIGHT;i++)); do
    row="${frame[i]:-}"
    if (( repaint )) || [[ "$row" != "${PREVIOUS_FRAME[i]:-}" ]]; then
      # Cursor-address the changed row. No newline at the right/bottom edge:
      # writing the last row must not cause the terminal to scroll.
      printf -v part '\e[%d;1H%s' "$((i+1))" "$row"
      buffer+="$part"
    fi
  done
  [[ -z "$buffer" ]] || printf '%s' "$buffer"
  PREVIOUS_FRAME=("${frame[@]}"); PREVIOUS_WIDTH=$WIDTH; PREVIOUS_HEIGHT=$HEIGHT; FRAME_INVALID=0
}
progress_bar() {
  local label="$1" percent="$2" color="$3" n filled empty number left track
  # Exactly WIDTH columns including both borders; no wrap at the right edge.
  n=$((WIDTH-20)); (( n < 1 )) && n=1
  [[ "$percent" =~ ^-?[0-9]+$ ]] || percent=-1
  if (( percent >= 0 )); then
    (( percent > 100 )) && percent=100
    filled=$((n * percent / 100)); empty=$((n-filled))
    printf -v track '%*s' "$filled" ''; track="${track// /=}"
    printf -v left '%*s' "$empty" ''; left="${left// /-}"
    printf -v number '%3d%%' "$percent"
  else
    # Idle unknown progress stays still. Only an active job animates the bar.
    if [[ -n "$JOB_PID" || -n "$SCAN_PID" ]]; then
      filled=$(( SECONDS % n )); empty=$((n-filled-1))
      printf -v track '%*s' "$filled" ''; track="${track// /-}>"
    else
      empty=$n; track=""
    fi
    printf -v left '%*s' "$empty" ''; left="${left// /-}"; number='  --'
  fi
  printf '%s%s%s %s%-8s%s [%s%s%s%s%s] %s %s%s%s\n' "$MAGENTA" "$VLINE" "$RESET" "$CYAN" "$label" "$RESET" "$color" "$track" "$GREY" "$left" "$RESET" "$number" "$MAGENTA" "$VLINE" "$RESET"
}
# Dialogs are drawn in the dashboard rather than launching a blocking program.
# Every keyboard shortcut remains accessible even while a dialog is displayed.
raise_error() {
  ERROR_TITLE="$1"; ERROR_DETAIL="$2"; ERROR_ACTION="$3"; ERROR_ITEM="${4:-}"
  ERROR_VISIBLE=1
}
dialog_text() {
  local line n=0
  while IFS= read -r line; do
    (( n >= $3 )) && break
    full "$line" "$2"; n=$((n+1))
  done < <(printf '%s\n' "$1" | fold -s -w "$((WIDTH-4))")
  while (( n < $3 )); do full ""; n=$((n+1)); done
}
draw_dialog() {
  # Keep a fixed-height dialog so the grid and menu do not jump when errors
  # replace transfer details. Use a shorter dialog on short terminals.
  rule
  if (( ERROR_VISIBLE )); then
    full "ERROR // $ERROR_TITLE" "$RED$BOLD"
    full "Item: ${ERROR_ITEM:-Current job}" "$GREY"
    dialog_text "$ERROR_DETAIL" "$RESET" "$((compact ? 1 : 2))"
    dialog_text "What to do: $ERROR_ACTION" "$YELLOW" "$((compact ? 2 : 3))"
    full "X / Enter: Close dialog | L: Log | R: Resume" "$RED$BOLD"
  else
    if (( SCAN_VIEW )); then full "SOURCE SCAN // ${snap[14]:-Idle}" "$CYAN$BOLD"; else full "TRANSFER // ${snap[14]:-Idle}" "$CYAN$BOLD"; fi
    full "Folder: ${snap[12]:-/}" "$BLUE"
    full "File:   ${snap[13]:-No file selected}" "$YELLOW"
    progress_bar FILE "$dpct" "$YELLOW"
    if (( !compact )); then full "${snap[4]:-Waiting for transfer}" "$GREY"; fi
    progress_bar DROPBOX "$fpct" "$GREEN"
    if (( !compact )); then full "${snap[2]:-Waiting for inventory}" "$GREEN"; fi
    full "${snap[5]:-Speed -- ETA --} | ${snap[6]:-Pending --} | ${snap[2]:-}" "$GREY"
  fi
  rule
}
footer_menu() {
  local candidate spec key label plain="" chosen="" pad first
  local -a items=() variants=(
    "R|esume P|ause D|estination M|ounts E|xplorer S|ource B|rowse T|Refresh V|erify L|og H|elp Q|uit J/K|:Scroll []|:Folders F|ollow X|:Close"
    "R|esume P|ause D|est M|ount E|xplore S|rc B|rowse T|Scan V|erify L|og H|elp Q|uit JK|:Scroll []|:Dir F|ollow X|:Close"
    "R|un P|ause D|est M|ount E|xpl S|rc B|rowse T| V|er L|og H|elp Q|uit JK| []| F| X|"
    "R|un P|ause D|est M| E| S| B| T| V| L| H| Q| JK| []| F| X|"
    "R| P| D| M| E| S| B| T| V| L| H| Q| JK| []| F| X|"

  )
  chosen="${variants[-1]}"
  for candidate in "${variants[@]}"; do
    plain="${candidate//|/}"
    if (( ${#plain} <= WIDTH-4 )); then chosen="$candidate"; break; fi
  done
  plain="${chosen//|/}"; pad=$((WIDTH-4-${#plain})); (( pad<0 )) && pad=0
  read -r -a items <<<"$chosen"
  printf '%s%s%s ' "$MAGENTA" "$VLINE" "$RESET"
  first=1
  for spec in "${items[@]}"; do
    (( first )) || printf ' '
    first=0; key="${spec%%|*}"; label="${spec#*|}"
    printf '%s%s%s%s%s%s' "$MAGENTA$BOLD" "$key" "$RESET" "$CYAN" "$label" "$RESET"
  done
  printf '%*s %s%s%s\n' "$pad" '' "$MAGENTA" "$VLINE" "$RESET"
}
# Dashboard views are non-modal: hotkeys still work while a backup is active.
show_grid() {
  local cols lines health free space_color status_color root db maxrows phase fpct dpct i r state name color label
  local compact=0
  local -a snap=() activity=() frame=()
  cols=$(tput cols 2>/dev/null || echo 80); lines=$(tput lines 2>/dev/null || echo 24)
  [[ "$cols" =~ ^[0-9]+$ ]] || cols=80; [[ "$lines" =~ ^[0-9]+$ ]] || lines=24
  WIDTH=$cols; HEIGHT=$lines
  (( WIDTH>0 )) || WIDTH=80; (( HEIGHT>0 )) || HEIGHT=24
  # For really tiny terminals provide a safe resize message; normal windows
  # use every row and column, without the old 140-column/40-file limit.
  if (( WIDTH<36 || HEIGHT<22 )); then
    mapfile -t frame < <(
      if (( WIDTH>=8 && HEIGHT>=3 )); then
        rule top; full "Resize to 36 x 22" "$YELLOW"
        for ((i=3;i<HEIGHT;i++)); do full ""; done
        rule bottom
      else fit 'Resize' "$WIDTH"; printf '%s\n' "$FITTED"; fi
    )
    present_grid
    return
  fi
  (( HEIGHT<29 )) && compact=1
  # Exact count of all fixed rows, including a bottom-anchored menu.
  maxrows=$((HEIGHT-23+compact*2))
  health="Not selected"; free="--"; space_color="$GREY"
  if [[ -n "$DEST" ]]; then
    if destination_ok; then
      health="Connected"
      read_space
      case "$SPACE_STATE" in
        ok) free="$SPACE_PERCENT% free ($SPACE_AMOUNT)"; space_color="$GREEN" ;;
        low) free="$SPACE_PERCENT% free ($SPACE_AMOUNT)"; space_color="$RED"; health="LOW SPACE (<30%)" ;;
        *) free="Unknown"; space_color="$YELLOW" ;;
      esac
    else health="Missing / changed / read-only"; fi
  fi
  local display_log="$JOB_LOG" display_status="$STATUS"
  if (( SCAN_VIEW )); then display_log="$SCAN_LOG"; display_status="$SCAN_STATUS"; fi
  db="${display_log%.log}.sqlite3"
  mapfile -t snap < <(bash "$SCRIPT_PATH" --internal-view "$db" "$display_status" "$FOLLOW" "$FOLDER_INDEX" "$FOLDER_OFFSET" "$maxrows")
  phase="${snap[0]:-IDLE}"; fpct="${snap[1]:--1}"; dpct="${snap[3]:--1}"
  FOLDER_INDEX="${snap[7]:-0}"; FOLDER_OFFSET="${snap[10]:-0}"
  if [[ -n "${snap[15]:-}" && "${snap[15]}" != "$LAST_ERROR" ]]; then
    LAST_ERROR="${snap[15]}"
    raise_error "${snap[16]:-Backup error}" "${snap[17]:-A file could not be processed.}" "${snap[18]:-Open the log and retry.}" "${snap[19]:-}"
  elif [[ "$STATUS" == "Backup complete" || "$STATUS" == "Verification passed" ]] && [[ -n "$LAST_ERROR" && -z "${snap[15]:-}" ]]; then
    ERROR_VISIBLE=0; LAST_ERROR=""
  fi
  if [[ "$STATUS" == Failed* ]]; then status_color="$RED"
  elif [[ "$STATUS" == Paused* || "$STATUS" == Interrupted* || "$STATUS" == Stopping* ]]; then status_color="$YELLOW"
  elif [[ "$STATUS" == Running* || "$STATUS" == Verifying* ]]; then status_color="$CYAN"
  else status_color="$GREEN"; fi
  mapfile -t frame < <(
  rule top; full "$APP  //  DROPBOX ARCHIVE & RECOVERY CONSOLE  v$VERSION" "$CYAN$BOLD"
  rule split
  pair "STATUS: $STATUS" "DRIVE: $health" "$status_color" "$CYAN"
  pair "SOURCE: ${SOURCE:-Not selected}" "SPACE: $free" "$BLUE" "$space_color"
  rule join
  full "Selection: $SELECTION_LABEL | Destination: ${DEST:-Not selected}" "$GREY"
  draw_dialog
  case "$VIEW" in
    tree)
      label="FOLDER $((FOLDER_INDEX+1))/${snap[8]:-1}  ${snap[9]:-/}"; (( FOLLOW )) && label+="  [FOLLOW]" || label+="  [BROWSE]"
      full "$label" "$CYAN$BOLD"
      legend
      if (( ${#snap[@]} <= 20 )); then
        if [[ -z "$SOURCE" ]]; then full "Press S to connect Dropbox." "$GREY"
        elif (( SCAN_VIEW )) && [[ "$SCAN_STATUS" == "Inventory ready" ]]; then full "No items in this folder. Press B to browse." "$GREY"
        else full "Listing folders/files. Press T to refresh or B to select." "$GREY"; fi
        for ((i=1;i<maxrows;i++)); do full ""; done
      else
        for ((i=20;i<${#snap[@]};i++)); do
          r="${snap[i]}"; state="${r%%$'\t'*}"; name="${r#*$'\t'}"
          case "$state" in
            DIR) color="$CYAN"; label="  [+] " ;;
            ACTIVE) color="$YELLOW$BOLD"; label="  [>] " ;;
            DONE) color="$GREEN"; label="  [OK] " ;;
            SKIP) color="$GREEN"; label="  [==] " ;;
            ERROR) color="$RED"; label="  [!!] " ;;
            *) color="$GREY"; label="  [..] " ;;
          esac
          full "$label$name" "$color"
        done
        for ((i=${#snap[@]}-20;i<maxrows;i++)); do full ""; done
      fi
      ;;
    log)
      full "LIVE JOB LOG  //  newest first" "$CYAN$BOLD"
      full "Saved: ${display_log:-No job yet}" "$GREY"
      if [[ -n "$display_log" && -f "$display_log.journal" ]]; then
        mapfile -t activity < <(tail -n "$maxrows" -- "$display_log.journal" | tac)
      elif [[ -n "$display_log" && -f "$display_log" ]]; then
        # Older darc versions used chronological HH:MM:SS logs.
        if [[ "$(head -n 1 -- "$display_log")" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}[[:space:]] ]]; then
          mapfile -t activity < <(tail -n "$maxrows" -- "$display_log" | tac)
        else mapfile -t activity < <(head -n "$maxrows" -- "$display_log"); fi
      fi
      for ((i=0;i<maxrows;i++)); do full "${activity[i]:-}" "$GREY"; done
      ;;
    help)
      full "QUICK HELP  //  H or F returns to folder view" "$CYAN$BOLD"
      full "Hotkeys remain available on this screen." "$GREY"
      activity=("B Browse/select Dropbox items | T Refresh Dropbox inventory" "R Run/resume | P Pause | D Destination | S Source" "M Drive manager | E Destination explorer" "V Verify | L Log | H Help | Q Quit | X Close error" "F follows active folder; [ and ] browse; J/K scroll." "DROPBOX includes copied, skipped and active file bytes." "The total is unknown until the crawl finishes." "Files/ stores copies; Versions/ retains older versions.")
      for ((i=0;i<maxrows;i++)); do full "${activity[i]:-}" "$GREY"; done
      ;;
  esac
  rule
  full "${NOTICE:-${phase} // Ready. Hotkeys are always available.}" "$status_color"
  # Hotkey glyphs are neon magenta; text labels use bright cyan.
  # Choose the longest footer variant that fits, never wrap into a second row.
  footer_menu
  rule bottom
  )
  present_grid
}
choose_source() {
  local result backdrop selected old="$SOURCE"
  [[ -z "$JOB_PID" ]] || { NOTICE="Pause the job before changing its source."; raise_error "Source selection is locked" "A backup or verification is still using the remote." "Press P and wait until Paused before changing the source."; return; }
  result=$(mktemp "$STATE_DIR/source.XXXXXX") || return
  backdrop=$(mktemp "$STATE_DIR/backdrop.XXXXXX") || { rm -f -- "$result"; return; }
  save_backdrop >"$backdrop"
  bash "$SCRIPT_PATH" --internal-source "$result" "$STATE_DIR" "$SOURCE" "$backdrop" || :
  IFS= read -r selected <"$result" || selected=""
  rm -f -- "$result" "$backdrop"
  [[ -n "$selected" ]] || return
  # Verify the reported remote still exists before persisting its literal name.
  if ! rclone listremotes --ask-password=false 2>/dev/null | grep -Fx -- "$selected" >/dev/null; then
    raise_error "Source unavailable" "The verified remote is no longer configured." "Open Source and reconnect it."; return
  fi
  SOURCE="$selected"
  if save_config; then
    [[ "$old" == "$SOURCE" ]] || reset_run
    NOTICE="Connection verified. Source saved: $SOURCE"
    refresh_selection
    start_inventory 1
  else SOURCE="$old";NOTICE="Could not save source.";fi
}
choose_destination() { open_storage_ui destination; }
# Save only the displayed ANSI rows, for restoring the backdrop after a modal.
save_backdrop() {
  printf '%s %s\n' "$PREVIOUS_WIDTH" "$PREVIOUS_HEIGHT"
  printf '%s\n' "${PREVIOUS_FRAME[@]}"
}
# The explorer and drive manager are deliberately unavailable while a backup
# or verification is running. This prevents unmounting a writer's destination.
ensure_drive_tools() {
  command -v udisksctl >/dev/null 2>&1 && return 0
  local -a DARC_DEPS=(udisksctl)
  local rc=0
  bootstrap || rc=$?
  # The bootstrap installer uses its own signal handlers while apt is running.
  # Restore the normal backup console handlers afterwards.
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  return "$rc"
}
save_explorer_destination() {
  local selected="$1" target="$2" device="$3" uuid="$4"
  local od="$DEST" ot="$MOUNT_TARGET" os="$MOUNT_SOURCE" ou="$MOUNT_UUID"
  [[ -d "$selected" && -w "$selected" && "$(realpath -e -- "$selected" 2>/dev/null)" == "$selected" ]] || return 1
  [[ "$target" == "$(mount_field TARGET "$selected")" && "$device" == "$(mount_field SOURCE "$selected")" && "$uuid" == "$(mount_field UUID "$selected")" ]] || return 1
  [[ -n "$target" && -n "$device" ]] || return 1
  DEST="$selected"; MOUNT_TARGET="$target"; MOUNT_SOURCE="$device"; MOUNT_UUID="$uuid"
  if destination_ok && save_config; then
    if [[ "$od" != "$DEST" || "$ot" != "$MOUNT_TARGET" || "$ou" != "$MOUNT_UUID" ]]; then reset_run; fi
    NOTICE="Destination saved from explorer."
    read_space; [[ "$SPACE_STATE" == ok ]] || space_dialog
    return 0
  fi
  DEST="$od"; MOUNT_TARGET="$ot"; MOUNT_SOURCE="$os"; MOUNT_UUID="$ou"
  return 1
}
refresh_preferred_mount() {
  # Persist the previous relative folder under the same unique filesystem UUID
  # if Linux mounts that volume at a different location. Never guess a new disk.
  [[ -z "$JOB_PID" && -n "$DEST" && -n "$MOUNT_UUID" && "$MOUNT_UUID" != "-" ]] || return 1
  destination_ok && return 0
  local candidate target device uuid od="$DEST" ot="$MOUNT_TARGET" os="$MOUNT_SOURCE"
  candidate=$(bash "$SCRIPT_PATH" --internal-rebind "$DEST" "$MOUNT_TARGET" "$MOUNT_UUID" 2>/dev/null) || return 1
  [[ -n "$candidate" && -d "$candidate" && "$(realpath -e -- "$candidate")" == "$candidate" ]] || return 1
  target=$(mount_field TARGET "$candidate") || return 1
  device=$(mount_field SOURCE "$candidate") || return 1
  uuid=$(mount_field UUID "$candidate") || return 1
  [[ "$uuid" == "$MOUNT_UUID" && -n "$target" && -n "$device" ]] || return 1
  DEST="$candidate"; MOUNT_TARGET="$target"; MOUNT_SOURCE="$device"
  if destination_ok && save_config; then
    NOTICE="Preferred drive recognized by UUID; destination restored."
    save_state || :
    return 0
  fi
  DEST="$od"; MOUNT_TARGET="$ot"; MOUNT_SOURCE="$os"
  return 1
}
open_storage_ui() {
  local mode="$1" result backdrop
  [[ -z "$JOB_PID" ]] || { NOTICE="Pause or finish the backup before opening drive management."; raise_error "Drive management is locked" "A backup or verification is still using the destination." "Press P and wait until Paused before opening the drive manager."; return; }
  refresh_preferred_mount || :
  if [[ "$mode" == manager || "$mode" == explorer ]] && { [[ "$mode" == manager ]] || ! destination_ok; } && ! command -v udisksctl >/dev/null 2>&1; then
    ensure_drive_tools || :
    # Installer has its own startup screen. Restore the dashboard once before
    # showing the storage popup.
    FRAME_INVALID=1; show_grid
  fi
  result=$(mktemp "$STATE_DIR/selection.XXXXXX") || { NOTICE="Cannot open destination explorer."; return; }
  # The worker has no job to interrupt here. Its TUI returns literal mount
  # metadata via a private temporary file; it never sources shell commands.
  backdrop=$(mktemp "$STATE_DIR/backdrop.XXXXXX") || { rm -f -- "$result"; return; }
  save_backdrop >"$backdrop"
  bash "$SCRIPT_PATH" --internal-storage "$mode" "$result" "$STATE_DIR" "$DEST" "$MOUNT_TARGET" "$MOUNT_SOURCE" "$MOUNT_UUID" "$backdrop" || :
  local -a chosen=()
  mapfile -t chosen <"$result"; rm -f -- "$result" "$backdrop"
  if (( ${#chosen[@]} == 4 )); then
    if save_explorer_destination "${chosen[0]}" "${chosen[1]}" "${chosen[2]}" "${chosen[3]}"; then
      [[ "$mode" != destination ]] || NOTICE="Destination saved for the next session."
    else
      { NOTICE="The selected drive changed; destination was not saved."; raise_error "Destination not saved" "The selected mounted drive changed or is no longer writable." "Reconnect the drive and select the folder again."; }
    fi
  else
    refresh_preferred_mount || :
  fi
}

source_ok() {
  [[ -n "$SOURCE" ]] || return 1
  rclone listremotes --ask-password=false 2>/dev/null | grep -Fx -- "$SOURCE" >/dev/null
}

# Persistent selections are per remote, not per removable destination. The
# worker only accepts a valid explicit list or all; it never defaults to all.
refresh_selection() {
  local digest
  SELECTION_FILE=""; SELECTION_LABEL="Not selected"
  [[ -n "$SOURCE" ]] || return 0
  digest=$(printf '%s' "$SOURCE" | sha256sum); digest=${digest%% *}
  SELECTION_FILE="$STATE_DIR/selections/$digest.json"
  SELECTION_LABEL=$(bash "$SCRIPT_PATH" --internal-selection "$SELECTION_FILE" "$SOURCE" 2>/dev/null) || SELECTION_LABEL="Not selected"
}
stop_inventory() {
  if [[ -n "$SCAN_PID" ]]; then
    kill -TERM "$SCAN_PID" 2>/dev/null || :
    wait "$SCAN_PID" 2>/dev/null || :
    SCAN_PID=""; SCAN_STATUS="Inventory paused"
  fi
  OPEN_PICKER=0
}
start_inventory() {
  local auto="${1:-0}" digest db
  [[ -z "$JOB_PID" ]] || { NOTICE="Pause or finish the backup before refreshing Dropbox."; return; }
  [[ -n "$SOURCE" ]] || { NOTICE="Press S to connect Dropbox first."; return; }
  stop_inventory
  source_ok || { SCAN_LOG=""; SCAN_VIEW=1; SCAN_STATUS="Inventory failed"; raise_error "Dropbox source unavailable" "The configured remote is unavailable." "Press S to connect Dropbox."; return; }
  digest=$(printf '%s' "$SOURCE" | sha256sum);digest=${digest%% *}
  SCAN_LOG="$STATE_DIR/inventory/$digest.log"
  db="${SCAN_LOG%.log}.sqlite3"
  # Only these private metadata cache files are replaced; no destination or
  # Dropbox files are ever touched by inventory mode.
  rm -f -- "$SCAN_LOG" "$SCAN_LOG.journal" "$SCAN_LOG.diagnostics" "$db" "$db-wal" "$db-shm"
  SCAN_VIEW=1; SCAN_STATUS="Scanning Dropbox"; OPEN_PICKER=$auto
  FOLLOW=0; FOLDER_INDEX=0; FOLDER_OFFSET=0; VIEW=tree
  ERROR_VISIBLE=0; LAST_ERROR=""
  bash "$SCRIPT_PATH" --internal-worker scan "$SOURCE" "" "" "$SCAN_LOG" "$db" "" "" "" "" >>"$SCAN_LOG.diagnostics" 2>&1 &
  SCAN_PID=$!
  NOTICE="Listing Dropbox metadata; no files are being downloaded."
}
poll_inventory() {
  local rc
  [[ -n "$SCAN_PID" ]] || return
  if kill -0 "$SCAN_PID" 2>/dev/null; then return; fi
  wait "$SCAN_PID"; rc=$?; SCAN_PID=""
  if (( rc==0 )); then
    SCAN_STATUS="Inventory ready"; FOLLOW=0; FOLDER_INDEX=0; FOLDER_OFFSET=0
    # A background scan may finish while a destination dialog is open.
    # Do not erase the user's more recent confirmation/command feedback.
    case "$NOTICE" in ""|"Listing Dropbox"*|"Wait for Dropbox scanning"*) NOTICE="Dropbox listing ready. Press B to select files/folders, then R to back up.";; esac
  else
    SCAN_STATUS="Inventory failed"; OPEN_PICKER=0
    NOTICE="Dropbox listing failed. Press T to retry or S to reconnect."
    raise_error "Dropbox listing failed" "The remote inventory could not finish." "Press T to retry or S to reconnect Dropbox."
  fi
}
browse_selection() {
  local backdrop
  [[ -z "$JOB_PID" ]] || { NOTICE="Pause or finish backup before changing selections."; return; }
  if [[ -n "$SCAN_PID" ]]; then OPEN_PICKER=1; NOTICE="Wait for Dropbox scanning to finish; selection will open."; return; fi
  if [[ "$SCAN_STATUS" != "Inventory ready" || ! -f "${SCAN_LOG%.log}.sqlite3" ]]; then start_inventory 1; return; fi
  OPEN_PICKER=0
  backdrop=$(mktemp "$STATE_DIR/backdrop.XXXXXX") || return
  save_backdrop >"$backdrop"
  bash "$SCRIPT_PATH" --internal-picker "${SCAN_LOG%.log}.sqlite3" "$SOURCE" "$SELECTION_FILE" "$backdrop" || :
  rm -f -- "$backdrop"
  refresh_selection
  NOTICE="Selection: $SELECTION_LABEL. Press R to start or B to change."
}

# Every start re-inventories source/destination through rclone copy. Its file
# comparison skips existing unchanged data, so no brittle checkpoint list is needed.
# A unique backup-dir preserves previous versions of replaced files.
start_job() {
  local kind="$1" root run
  [[ -z "$JOB_PID" ]] || { NOTICE="A job is already active."; return; }
  refresh_preferred_mount || :
  source_ok || { NOTICE="Select a configured rclone source first."; raise_error "No remote selected" "No usable rclone remote has been selected." "Press S to select a remote, or run rclone config."; return; }
  destination_ok || { NOTICE="Reconnect the saved drive or choose a destination."; raise_error "Backup drive not available" "The selected drive is missing, changed, or not writable." "Reconnect the saved drive or press D to choose a destination." "$DEST"; return; }
  refresh_selection
  if [[ "$SELECTION_LABEL" == "Not selected" ]]; then
    NOTICE="Select at least one file/folder or all Dropbox first."
    browse_selection
    return
  fi
  root=$(profile_dir)
  if [[ "$kind" == backup ]]; then
    space_preflight || return
    prepare_tree "$root" || { NOTICE="Cannot safely create backup folders."; raise_error "Cannot create backup folders" "The destination is not writable or the backup path is unsafe." "Check the drive, available space, and directory permissions." "$DEST"; return; }
  else
    [[ -d "$root/Files" ]] && safe_managed_dir "$DEST/Dropbox-Vault" &&
      safe_managed_dir "$root" && safe_managed_dir "$root/Files" || { NOTICE="No safe backup folder to verify."; raise_error "No backup to verify" "The selected backup folder is missing or unsafe." "Run a backup first, then press V."; return; }
  fi
  stop_inventory; SCAN_VIEW=0
  run=$(date '+%Y-%m-%d_%H%M%S_%N') || return
  JOB_RUN="$run"
  JOB_LOG="$STATE_DIR/logs/$run-$kind.log"
  : >"$JOB_LOG" || { NOTICE="Cannot open log."; raise_error "Cannot write job log" "darc cannot save the local activity log." "Check local disk space and your home-directory permissions."; return; }
  # Stable convenience link to the newest session's newest-first log.
  if [[ ! -e "$STATE_DIR/darc.log" || -L "$STATE_DIR/darc.log" ]]; then
    ln -sfn -- "$JOB_LOG" "$STATE_DIR/darc.log" || :
  fi
  PAUSE_REQUESTED=0; JOB_KIND="$kind"; ERROR_VISIBLE=0; LAST_ERROR=""
  FOLLOW=1; FOLDER_INDEX=0; FOLDER_OFFSET=0; VIEW=tree
  if [[ "$kind" == backup ]]; then STATUS="Running"; else STATUS="Verifying"; fi
  save_state || { STATUS="Failed - cannot save state"; JOB_KIND=""; NOTICE="$STATUS"; raise_error "Cannot save progress" "darc cannot save its local job settings." "Check free disk space and your home-directory permissions."; return; }
  # Hold the target directory as the worker's cwd so normal unmounts fail
  # while the job is active. SIGTERM (not SIGINT) works for async shell jobs.
  # The worker retains the flock lock if Vault is unexpectedly killed.
  (
    cd -- "$DEST" || exit 1
    destination_ok || { echo "Drive identity changed before transfer."; exit 1; }
    exec bash "$SCRIPT_PATH" --internal-worker "$kind" "$SOURCE" "$root" "$run" "$JOB_LOG" "${JOB_LOG%.log}.sqlite3" "$DEST" "$MOUNT_TARGET" "$MOUNT_SOURCE" "$MOUNT_UUID" "$SELECTION_FILE"
  ) >>"$JOB_LOG.diagnostics" 2>&1 &
  JOB_PID=$!
  NOTICE="Job started. Crawl first; press P to pause at any time."
}
request_pause() {
  if [[ -z "$JOB_PID" ]]; then
    if [[ -n "$SCAN_PID" ]]; then stop_inventory; NOTICE="Dropbox listing paused. Press T to refresh."; else NOTICE="No active job. Press R to start or resume."; fi
    return
  fi
  if (( PAUSE_REQUESTED == 1 )); then NOTICE="Waiting for rclone to stop safely."; return; fi
  PAUSE_REQUESTED=1
  STATUS="Stopping - please wait"
  kill -TERM "$JOB_PID" 2>/dev/null || :
  save_state || :
  NOTICE="Stopping transfer; completed files remain on the drive."
}
poll_job() {
  local rc
  [[ -n "$JOB_PID" ]] || return
  if kill -0 "$JOB_PID" 2>/dev/null; then
    if ! destination_ok && (( PAUSE_REQUESTED == 0 )); then
      request_pause
      NOTICE="Drive disconnected or changed; stopping transfer."
      raise_error "Backup drive disconnected" "The selected mounted device is no longer available." "Reconnect the original drive, then press R to resume." "$DEST"
    fi
    return
  fi
  wait "$JOB_PID"; rc=$?
  JOB_PID=""
  if (( rc == 75 || rc == 76 )); then
    if (( rc == 75 )); then STATUS="Paused - low disk space"; NOTICE="Space guard paused the backup. Free space, then press R."
    else STATUS="Paused - space unknown"; NOTICE="Space guard could not check the drive. Check it, then press R."; fi
  elif (( PAUSE_REQUESTED == 1 )); then
    STATUS="Paused - resume available"
    NOTICE="Paused. Reconnect the drive if needed, then press R to resume."
  elif (( rc == 0 )); then
    if [[ "$JOB_KIND" == backup ]]; then
      STATUS="Backup complete"
      NOTICE="Backup finished. Press 5 to verify or 8 to quit."
    else STATUS="Verification passed"; NOTICE="All source files checked by rclone match."; fi
  else
    STATUS="Failed (exit $rc) - retry available"
    NOTICE="Review the log (6); fix the issue, then retry."
    if (( ERROR_VISIBLE == 0 )) && [[ -z "$LAST_ERROR" ]]; then raise_error "Job could not finish" "The backup or verification stopped before completing." "Press L for details, correct the problem, then retry."; fi
  fi
  JOB_KIND=""; PAUSE_REQUESTED=0
  save_state || NOTICE="Job finished; could not save status."
}
view_log() {
  if [[ "$VIEW" == log ]]; then VIEW=tree; else VIEW=log; fi
}
show_help() {
  if [[ "$VIEW" == help ]]; then VIEW=tree; else VIEW=help; fi
}
stop_and_wait() {
  [[ -n "$JOB_PID" ]] || return
  request_pause
  NOTICE="Waiting for rclone to stop safely. Do not unplug the drive."
  show_grid
  wait "$JOB_PID" 2>/dev/null || :
  JOB_PID=""
  STATUS="Paused - resume available"; JOB_KIND=""; PAUSE_REQUESTED=0
  save_state || :
}
cleanup() {
  stop_and_wait
  stop_inventory
  unset RCLONE_CONFIG_PASS BOOT_PASSWORD
  NOTICE="Settings saved. darc terminated safely."
  show_grid
  # Restore the normal shell cursor only after the last grid is painted.
  printf '%s\e[%d;1H\e[?25h\n' "$RESET" "$HEIGHT"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

load_config
load_state
refresh_preferred_mount || :
LAST_REBIND_CHECK=$SECONDS
# Convenience only: if the user has a Dropbox remote, suggest it by default.
if [[ -z "$SOURCE" ]] && rclone listremotes --ask-password=false 2>/dev/null | grep -Fx 'dropbox:' >/dev/null; then
  SOURCE="dropbox:"; save_config || :
fi
mkdir -p -- "$STATE_DIR/selections" "$STATE_DIR/inventory"
refresh_selection
if [[ -n "$SOURCE" ]]; then
  if [[ "$SELECTION_LABEL" == "Not selected" ]]; then start_inventory 1; else start_inventory 0; fi
fi
while :; do
  poll_job
  poll_inventory
  if [[ -z "$JOB_PID" ]] && (( SECONDS-LAST_REBIND_CHECK >= 5 )); then
    LAST_REBIND_CHECK=$SECONDS; refresh_preferred_mount || :
  fi
  show_grid
  if (( OPEN_PICKER )) && [[ -z "$SCAN_PID" && "$SCAN_STATUS" == "Inventory ready" && -z "$JOB_PID" ]]; then
    browse_selection
    continue
  fi
  key=""
  delay=1; [[ -n "$JOB_PID" || -n "$SCAN_PID" ]] && delay=0.5
  if ! IFS= read -r -s -n 1 -t "$delay" key; then continue; fi
  # Consume arrow-key escape sequences as one key, rather than interpreting
  # their '[' byte as a folder shortcut. A lone Escape dismisses the dialog.
  if [[ "$key" == $'\e' ]]; then
    seq=""; code=""
    if IFS= read -r -s -n 1 -t 0.06 seq && [[ "$seq" == "[" || "$seq" == "O" ]]; then
      IFS= read -r -s -n 1 -t 0.06 code || :
      case "$code" in A) key=k;; B) key=j;; C) key=']';; D) key='[';; *) continue;; esac
    else key=x; fi
  fi
  if (( WIDTH<36 || HEIGHT<22 )) && [[ "$key" != q && "$key" != Q && "$key" != 8 ]]; then continue; fi
  case "$key" in
    1|r|R) start_job backup ;;
    2|p|P) request_pause ;;
    3|d|D) choose_destination ;;
    m|M) open_storage_ui manager ;;
    e|E) open_storage_ui explorer ;;
    4|s|S) choose_source ;;
    b|B) browse_selection ;;
    t|T) start_inventory 1 ;;
    5|v|V) start_job verify ;;
    6|l|L) view_log ;;
    7|h|H) show_help ;;
    8|q|Q) break ;;
    f|F) FOLLOW=1; VIEW=tree; NOTICE="Following the active folder." ;;
    j|J) FOLLOW=0; VIEW=tree; FOLDER_OFFSET=$((FOLDER_OFFSET+1)) ;;
    k|K) FOLLOW=0; VIEW=tree; FOLDER_OFFSET=$((FOLDER_OFFSET>0?FOLDER_OFFSET-1:0)) ;;
    '[') FOLLOW=0; VIEW=tree; FOLDER_INDEX=$((FOLDER_INDEX>0?FOLDER_INDEX-1:0)); FOLDER_OFFSET=0 ;;
    ']') FOLLOW=0; VIEW=tree; FOLDER_INDEX=$((FOLDER_INDEX+1)); FOLDER_OFFSET=0 ;;
    x|X|'') ERROR_VISIBLE=0 ;;
    *) NOTICE="Use a shortcut from the bottom menu." ;;
  esac
done
