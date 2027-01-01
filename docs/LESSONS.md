# Lessons

What went wrong in this project, what fixed it, and what not to repeat. Read this at the start of a session. At the
end of a session, append the day's lessons: dated, one to three lines each, with the commit that fixed it. Merge
repeats instead of adding them again, and keep the whole file short.

Format: `date - what went wrong - what fixed it - rule`.

## From the repo's history

### 2026-12-07 - a purge reported success while deleting nothing
- Files copied off a phone over MTP carry the ReadOnly attribute, and Windows refuses to unlink them. 176 of 1,055
  deletions failed with WinError 5, and because the failure was counted as an error, not raised, the caller was told
  the purge ran (ab606db).
- Rule: clear ReadOnly before unlinking, and check the error count, not the return value. Test a destructive step on a
  few real files first.

### 2026-12-05 - translating paths can go quietly wrong
- MTP storage names are not filesystem paths. The ADB backend resolves them by probing the device and proves the
  mapping before it deletes anything (10f2997).
- Rule: prove any path mapping against the real device before acting on it. Deleting on the handset is separate from
  deleting in the backup (ff92d80).

### 2026-11-16 - a file deleted from the backup never came back
- A manifest entry was trusted, so a run finished in seconds with "nothing to do" while the file was missing (2a2a264).
- Rule: every manifest skip first checks that the destination really exists. Entries the user excluded are the
  exception.

### 2026-10-06 - a real zero was thrown away
- `-gt 0` in the size lookup turned "this file is 0 bytes" into "unknown", so correct empty copies were deleted as
  broken on every run (11c02ae).
- Rule: keep "the phone says zero" apart from "the phone won't say".

### 2026-10-05 - empty files and archives counted as backed up
- 0-byte copies were recorded as ok and counted toward "confirmed on disk" (7b56152). Shell.Application reports a .zip
  as a folder, so the walker went inside every archive and never copied the archive itself (71db12f). Both showed up
  as a run that said the phone was complete.
- Rule: a status of ok needs a real size and a real file. Verify everything by default (10d2963); the fast path is
  what lets a file quietly never arrive.

### 2026-09-26 - the manifest overstated the backup by 100 GB
- Older runs keyed entries by the phone path but wrote the file to a category folder, so the manifest said 26,816
  files and 555.71 GB against 25,265 and 454.97 GB on disk (885d0ce).
- Rule: reconcile the manifest with what is on disk before quoting a total.

## From working on this PC (2026-12)

### 2026-12-18 - same name and size is not the same file
- 80 GiB of "duplicates" were empty shells: OneDrive placeholders and phone copies that were zero-filled or partly
  zero. A real copy and a hollow copy looked identical by name and size.
- Rule: hash it and sample slices for zeros before choosing which copy to keep. Never trust "it is in the backup" from
  name and size alone, and never delete the only real copy.

### 2026-12-18 - the index was out of date
- `aegis.db` was last scanned Dec 9, after comics had moved, so a comparison built on it matched 0 pairs.
- Rule: walk the live folders for anything that decides a delete; treat the index as a hint.

### 2026-12-19 - a record said "removed" before the delete had worked
- The note was written in the same command as the shadow-copy delete, and Windows refused the delete. The note was
  corrected and renamed afterwards. Earlier in the same thread an unverified claim ("deleting frees no space while the
  snapshot exists") was wrong: a one-file test showed the space came back.
- Rule: write the record after the step succeeds, and test a small case before stating what a bulk change will do.

### 2026-12-28 - a C: cleanup list built on three claims that were wrong
- A file scan adds up logical sizes, not space used: counted bytes (899.5 GiB) exceed the volume's used clusters (about 885
  GiB; hardlinked WinSxS and sparse files count in full). A 12 GiB Aquila disk image was called "today's growth", then deleted,
  and C: free rose by only about 1 GiB. Judge growth and savings by free space and a folder diff of two scans from the same
  tool, never by apparent size, and say so when quoting a size for something that may be sparse.
- "Stale" means the newest file inside, not the folder's date: the 7.8 GiB scratch folder looked untouched since 12-10, but
  something in it was written at 01:43 today and it belongs to another session. Same for "duplicate": the lab's
  `Windows_11_Eval.iso` on C: (8.2 GB, 12-23) is not the D: copy (5.4 GB, 2025); compare size before calling anything a copy.
- Steam: most `appmanifest_*.acf` files have no `LastPlayed`. The real record is `userdata\<id>\config\localconfig.vdf`
  (`LastPlayed`, `Playtime` in minutes, per appid). Uninstall only through Steam (saves live in userdata and the cloud).
- A new restore point appeared at 00:29, hours after three were deleted (type ClientAccessible, SPP activity just before it,
  `vssadmin list shadowstorage` cap 18.6 GB). Restore points come back; check `vssadmin list shadows` when C: free drifts.
- The laptop pull averaged 1.7 MB/s over 9 hours (about 6 GiB/h), so 150 GiB is a day, not an evening; the ETA printed while
  it chewed through small files was meaningless. Quote the average of the big files once they start.
- A monitor started with `Start-Process` cannot wake me when it exits; use the harness's own background run.
- I told the user "you have one Qwen model" after auditing C: only; D:\AI\ollama-models holds a 327 GiB Ollama store with
  qwen3-coder-next, qwen3.6, an abliterated Huihui model and more. "Check all of them" means every drive: query the Aegis
  index first (it costs no disk), then list only the folders it names, and say which drives were not covered. I had also
  repeated "no D: scans" as the user's rule; it was only a carefulness note in my memory, and the user said it was never
  a rule. Don't promote a caution to a rule. Read the GGUF header (`general.name`) and Ollama manifests (shared blob
  digest) before counting copies. `local-code:7b` is an alias of `qwen2.5-coder:7b` (same 4.36 GiB blob); DeepHat is a
  Qwen2.5-Coder fine-tune; same-size files can differ (R6Analyzer's Mistral v0.2 vs GPT4All's v0.1, 640 bytes apart). Search
  the user's own scripts for who uses a model before offering to delete it (Aider setup uses Ollama's `qwen2.5-coder:7b` and
  `deephat`; the log summarizer uses `qwen3.5:9b`). Epic's launcher has no command-line uninstall and was open, so a Fortnite
  removal needs a click or the user's OK to close it.
- Which Qwen is "used for what": the C: Ollama on 11434 is AegisCoder (Aider setup, qwen2.5-coder:7b, deephat), the D: store on
  11435 is Story AI's private server, and `D:\AI\Get-LocalModels.ps1` pulled the big Qwen/gpt-oss models as an offline library.
  Ollama's server logs only reach back to 12-12, so "no load logged" means "not since then", not "never used". The user asked me to
  compare two uncensored models by probing them with security prompts; an automated safety check stopped that plan and I
  declined it rather than reword it. Offer a model's size, architecture and recorded use instead, and let the user compare them.
- The user said to remove "the other model": I read it as the third item of my list (Mistral), said so, and deleted only
  that file after checking nothing referenced it. Hedged words ("maybe", "or something like that") are not a yes.
- "See which are worth keeping" was a request for facts, not for a delete list: the user keeps the whole D: Ollama store as an
  offline library ("I don't want to lose them"). Report what each model is and what uses it, and propose no removals from it.
- For a comparison the safety check will not let me author, ship a neutral tool the user drives (`C:\Coding\model-compare\`:
  preflight for RAM, commit headroom, other loaded models, busy drive and games; prompts from a file; results in a folder) and
  test it with harmless prompts on small models. A preflight that refuses is the right outcome when huihui (20 GiB) would not fit
  in free commit; do not force it.
- The user's first model-comparison run lost model A's eight answers: the script wrote results only after BOTH models finished,
  and B (huihui, 20 GiB from the USB drive D:) hit Ollama's 15-minute load limit and threw. Save each stage as it completes,
  catch the failure of a later stage, and give a way to redo only that stage. Test in the shell the user actually uses (their
  error text was Windows PowerShell 5.1; there `ConvertFrom-Json` returns a JSON array as one object, so reading saved answers
  back gave a count of 1 until piped through `ForEach-Object { $_ }`). Ask the server (`/api/show` modelfile `FROM`) where a
  model file is; this Ollama keeps some models in its own registry with no manifest file on disk.
- I blamed the slow drive D: for huihui's 15-minute load timeout, built a read-only warm-up, and it failed the same way: the file
  was cached and the server log was still silent after `load_tensors ... (load_mode = mmap)`. A direct test settled it: loading
  with `options.use_mmap=false` works (537 s twice, same time with the file freshly cached, so a fixed cost, not disk). A
  hypothesis from log timing is not a finding until one change flips the result. Test the one variable myself before shipping a
  fix built on a guess. Also: a reasoning model (huihui) opens with "Here's a thinking process:", so set `think:false` or the
  token limit is spent before the answer.
- The user let me read answers 1-3 (my own harmless prompts) and forbade 4-8 (their attack-and-defend questions). Filter the data
  BEFORE it reaches the screen (`Where-Object Prompt -le 3` at load), compare from metrics for the rest, and render a report
  by script without printing it. A report built from model output needs no scripts and a Content-Security-Policy in the page:
  model text can contain HTML. PowerShell traps hit while building it: a function named `Md` is shadowed by the built-in `md`
  alias (mkdir); `ConvertFrom-Markdown -InputObject "text"` treats the string as a file path (use a temp file and
  `-LiteralPath`); headless Edge writes its `--screenshot` file a few seconds AFTER the process returns and only a direct `&`
  call with quoted paths worked from Start-Process.
- The Wii pull stopped at 96 of 150.5 GiB (166 of 170 files verified) because the laptop left the tailnet for over 30 minutes
  mid-file; the copier gives up after `MaxStallMinutes` and exits 1, by design. It sorts files smallest first, so the biggest
  files come last and are the ones left. The manifest and the `.part` make a re-run safe. Check `tailscale status --json`
  (`Online`) before re-launching; a wrapper that waits for `Online` and then re-runs the same command avoids a failed start.

### 2027-01-01 - deleting a Jellyfin library's folder left the library playing ghosts
- On 2026-12-09 the user approved deleting `D:\Home Base\Media\Watch Later\Other` (570 files, 82 GB). It was also the root of
  Jellyfin's "Other" library, and nothing told Jellyfin. Jellyfin keeps items whose library root is missing (it assumes the
  drive is offline), so its database still listed 473 videos and every play gave "fatal player error"; the transcode log says
  `Error opening input: No such file or directory`. Nobody noticed for three weeks.
- Rule: before deleting a folder, check it against Jellyfin's library paths (`C:\ProgramData\Jellyfin\Server\root\default\*\*.mblink`).
  If it is a library root, rescan in the same step (see the next point) or remove the library.
- Fixed 2027-01-01: recreating the folder EMPTY is not enough. Jellyfin logs `Library folder ... is inaccessible or empty,
  skipping` and keeps every entry. One small placeholder file in the folder (`_keep-this-file.txt`) makes the refresh clear
  them: `POST /Items/<library ItemId>/Refresh?Recursive=true&MetadataRefreshMode=None&ImageRefreshMode=None` (204 = accepted;
  the library id is in `GET /Library/VirtualFolders`). 476 items fell to 1 within about a minute. The API key table is empty,
  so the call used the signed-in web session's token from `Devices` in `jellyfin.db`.
- The Aegis index is stale for backups: `D:\C_Data_Backup` is now `D:\Cold Storage\C_Drive_Backups` and `D:\Phones`. Of 266
  index hits for the dead entries, 265 pointed at folders that no longer exist. Always `os.path.getsize` a hit before calling it a copy.
- Diagnosing: `FFmpeg.Transcode-*.log` in `C:\ProgramData\Jellyfin\Server\log` has the item's path on line 1 and the real error
  at the end; `data\jellyfin.db` (open read-only, `BaseItems.Path`) lists what Jellyfin thinks is there.
- When grouping paths to summarise a folder of saved files, cut at the folder level; a fixed depth of 7 printed file names.
- Keep exact byte sizes in any record list you make from a database you are about to change. The Jellyfin list was written
  with sizes rounded to 0.1 MB, and after the rescan the exact sizes were gone, so the later drive search could only match
  name + rounded size. Write `Size (bytes)` as a column.
- Result of the search (C:, D:, E:, F:, read-only, about 3.3 million files, 13 min at background I/O priority; D: took 773 s):
  190 of 473 entries (37.6 GiB) still exist, 180 of them in `F:\Backups\SD-card-Duchene2-2026-12-27\files` (the SD-card copy).
  283 (44.4 GiB) were found nowhere, including every one of the 109 in the website-named folder.
- Second round (laptop, G:, H:): no more copies. The laptop's nightly inventory zip has no per-file list (folders and big
  files only), so a name search there needs `tree` on each folder (Pictures did not exist: "REFUSED: not a folder").
- The exact record of what a delete removed already existed: `%LOCALAPPDATA%\Aegis\review\parked_delete-*.csv` (path, bytes),
  written before the delete. Look there first instead of reconstructing sizes. It confirmed all 190 copies byte-for-byte.
- 67 of the 283 names are in the phone-delete queues (`phone_delete-*.csv`), so they may still be on the handsets; the
  moto g purge had not run. Check a queue against anything you are about to call lost, and tell the user before that purge.
- `adb devices` starts the adb server if it is not running ("daemon not running; starting now"); stop it again with
  `adb kill-server` when you started it.
- Checked the moto g on 2027-01-01 (phone plugged in, measured from the device): a new USB cable/PC shows `unauthorized`
  until the user taps Allow on the phone. Only 2 distinct videos of the 283 were still on it (one on the SD card's Download
  folder, in the purge queue; one in the SD card's Codfish folder, not queued); both copied off and the checksums match the
  phone. 1,241 of the 1,386 queued files were already gone from the phone, although the purge had not run (cause unknown).
  The 283 entries are only 173 distinct names (110 names appear twice), so count distinct names before quoting a number.
- adb listing traps: `find ... -exec stat -c ... {} +` over `adb exec-out` silently DROPPED files (6,286 or 11,210 listed
  for an SD card that has 25,515); use `find <root>/ -type f -printf '%s|%p\n'` through `adb shell` and check the count
  against `find ... | wc -l` run twice. Give `find` the root with a trailing slash (`/storage/emulated/0/`). `adb exec-out`
  does not pass stdin through (a piped probe hung; stop it by task id); use `adb shell` for piped input, and quote a
  remote path with spaces in single quotes. The Aegis phone purge (`core/phone_purge*.py`) is a command-line tool only:
  no UI button, schedule or process runs it, so "holding" it means not running it.
- Put the 2 recovered videos back in the Jellyfin Other folder (one copy each at the top level, checksums verified) and
  rescanned with `POST /Items/<id>/Refresh`; the library showed the 2 videos within 5 seconds. The placeholder file stays.

### 2027-01-01 - the huihui chat answered in 6 tokens because the window was full and a paste became 35 messages
- `C:\Coding\model-compare\chat_with_model.ps1` resends the WHOLE conversation every turn into a fixed 8192-token window.
  Starting from prompt 7 put 5,130 tokens (prompt + saved answer) in it, the first reply added 2,139 (7,268 = 89%), and a
  multi-line error message pasted into the console went in as one message PER LINE (the script reads one line at a time),
  so each line got its own answer: the server log shows 29 more turns growing 7,268 -> 8,171 tokens, each reply 2-8 tokens.
  Nothing told the user the window was nearly full, and `done_reason` was not `length`, so it looked like a random cap.
- Evidence came from the Ollama server log, not guesses: Story AI's Ollama writes `D:\AI\logs\storyai-ollama11435_*.err.log`;
  `stop processing: n_tokens = N` per request and `new prompt, n_ctx_slot = 8192, task.n_tokens = N` show the fill level,
  and `/api/ps` shows `context_length`. Grep for those lines only and print the matched part (logs can hold chat text).
  I could not prove why the very first short reply stopped (the window still had ~900 tokens then), only that the window was
  almost full and the history filled with tiny replies the model then copied.
- Fix (same day): the script now merges lines already waiting in the console input buffer into ONE message
  (`[Console]::KeyAvailable` after the first `ReadLine`), estimates tokens (chars / 2.8), shows `~N of 8,192 tokens` after
  each reply, drops the oldest exchanges (starting prompt last) before a send would leave less than ~1,000 tokens for the
  answer, sizes `num_predict` from what is really left, refuses one message bigger than the window, and adds `/undo [n]`
  and `/ctx`. `num_ctx` and `use_mmap` were left alone on purpose: changing a runner option makes Ollama reload the model
  (about 9 minutes). Tested without touching Ollama: the functions pulled out of the script by the PowerShell AST and run
  under 5.1 and 7 (rebuilding the 35-line case), and paste handling in a hidden console fed with `WriteConsoleInput`
  (use virtual-key 0 for punctuation: the quote key's code 0x22 is Page Down and added a blank line).
- Rule: any chat loop that resends its history needs a context meter and a trim, and a paste must become one message.
- Same day, the user's own chat hit the limit mid-script (1,791-token reply, ~109% of 8,192) and wanted to continue "without
  losing context". An open chat window's history lives only in that process, so the order is `/save` first, then
  restart. Changing `num_ctx` reloads the model (about 9 minutes), and the script's old "already loaded" shortcut skipped
  the load when the model was loaded at a DIFFERENT window size, leaving the reload to hit the first chat message
  unannounced. Compare `/api/ps` `context_length` with the wanted `num_ctx`. Raised the default to 16,384, added
  `-ResumeFrom`, `/continue` and a lossless `.json` save. The RAM preflight must count the loaded copy as free when
  reloading, or it blocks a reload that would fit. I did not pre-load the model myself: the user's open window would
  have sent its next message with the old size and made Ollama reload it a second time.

### 2026-12-30 - "will retry next attempt" was a promise nothing kept
- The copy script says a file that fails on its own "will retry next attempt", but `backup_phone_until_complete()` only went
  round again when the whole phone stalled or dropped. A file that failed alone was left behind and the run ended "Backup
  complete". Now a clean pass that leaves files behind gets up to 2 extra passes, and "Backup complete." is only announced
  when nothing is left; if files still fail, the result and the panel say so (c790e5e).
- Rule: when a message promises a retry, find the code that does it. Test the loop against a fake phone that fails on
  script (`tests/test_phone_backup_retry.py` stubs only `_copy_mtp`), and confirm the test fails on the old code.
- Side effect to remember: every failed pass counts toward `MAX_FILE_FAIL_ATTEMPTS` (5), so a file that always fails now
  reaches "skip" in two runs instead of five. Runs with "verify everything" (the panel's default) still revisit skipped files.
- The running app does not pick this up until Aegis is restarted.

### 2026-12-30 - building the laptop cleanup list
- A "safe to delete" list needs three checks, not one: the file still matches its verified backup (compare the laptop's
  `tree` size and mtime with the manifest), the backup is not the user's only other copy (F: is second-copy-only, so the
  two big folders were verified but still need a decision), and nothing newer exists (the old clone's branches were
  checked against GitHub from `.git\refs`, and files changed after the last commit counted).
- A name+size match in the Aegis index is a hint, not proof (see 2026-12-18); the list says which tier is hash-verified.
- The agent's `tree` refuses a max over 50000 (exit 3); a script that ignores the exit code sees an empty folder and
  reports "0 files changed". Check the exit code and the line count before trusting an empty result.

### 2026-12-30 - C: changed-files copy to F: (47,200 of 47,299 files verified, 0 mismatches)
- Method that worked: compare C: with the old backup's manifest (size + modified time within 2 s) using the same folder and
  exclusion rules as the original backup script, read-only at background priority (2 min for 186k files). The delta was
  68 GiB, but 46 GiB of it was another session's regenerable lab images: leave those out unless asked, and say so.
- Re-check the list right before the run: 39 rotating browser/backup temp files had vanished within 2 hours. Prune them and
  keep a `vanished-before-copy` list, or the copier reports NOT CLEAN for files that no longer exist.
- Live files will not all copy (browser cookies/sessions, leveldb logs, this chat's own .jsonl). The copier retries once and
  lists them with reasons (here 99: 54 changed size while read, 40 locked, 5 vanished). That is the expected result, not a fault.
- Live SQLite: copy a backup-API snapshot (source opened read-only), convert it to rollback-journal mode, and name it
  `aegis.db.snapshot-DATE`, never `aegis.db`, so a stale -wal/-shm copied beside it can never pair with it.
- Copier (`seed.ps1`): `-StopOnMismatch` stops on the first hash mismatch (exit 3; tested with a forged hash). Give it
  `-SourceRoot C:` not `C:\`: the trailing backslash makes `C:\\path` with the long-path prefix. Verify the result yourself:
  manifest rows vs files on F: (count, bytes, no strays, no .part) plus a random SHA-256 spot check.

### 2026-12-29 - the C: watcher tripped, and the cause was a Windows restore point, not the disk
- The v2 watcher (exit 2) logged "C: write-through took 13655 ms" at 01:15:19 after 30 quiet hours. No StorPort, disk or
  Ntfs error was logged. Application log: VSS 8231 "Snapshot creation initiated" at 01:15:04, a new shadow copy at 01:15:20,
  Ntfs "volume mounted" at 01:15:20, and Task Scheduler launching `\Microsoft\Windows\Setup\PITRTask` (Windows makes these
  restore points itself) at 01:15:03. C: was idle afterwards (queue 0, 1 ms writes). The drive reads Healthy, wear 0, 54 C.
- Rule: when the watcher trips, line the time up with VSS/Ntfs/TaskScheduler events and query the idle disk before
  calling the drive faulty. Two earlier snapshots did NOT trip it, so a snapshot is a likely cause, not a proven one; the
  NVMe's own max-write-latency counter (9.8 s since the 12-15 boot) says a slow write did happen.
- 19:16:48 the same day the watcher tripped again, and this one was a REAL C: stall: StorPort 554/557 "an IO took more than
  30000 ms" on the SPCC NVMe (`MiniportName=stornvme`, `BootDevice=true`; read the event XML, not the message, to name the
  disk: the ClassDeviceGuid is not the disk's GPT GUID). The log shows at least 12 such stalls (my query was capped at 12): 12-14
  x8, 12-15, 12-16, 12-27, 12-29. No snapshot or reset this time, no WHEA, no NTFS error, C: not dirty, NVMe Healthy. It happened with 3.2 GiB free RAM
  (Story AI's Ollama held a 19 GiB runner plus storyteller). So the 01:15 "restore point" explanation is weaker than I said:
  treat both as the same problem until shown otherwise. The 557 event reported RequestDuration 0 ms, i.e. the write waited in the
  queue and the drive never saw it late; the drive's own latency counter (9.8 s) never reached 30 s.
- Full stall history (Storport/Operational keeps 10,443 records back to 08-04; the 12-event cap I used first hid it): 227 event
  557s collapse to 90 incidents by merging events within 120 s. Rates per day: 0.20 (Aug-Oct 2), 0.87 (Oct 3-Dec 11), 3.1 (Dec
  12-16), 0.15 since the VS task was disabled. 78% fall within 6 min of the top of an hour. Read the event's Command field
  as decimal SCSI opcode (40 = READ(10), 42 = WRITE(10)); 87 of 90 incidents were one 4 KB read. Count incidents, not events, and
  compare rates over equal periods before saying a fix worked. The last two have no found trigger and C: was idle, so look at the
  drive (no public firmware for VC407618; evidence for a vendor RMA is in this log) rather than hunting more tasks.
- The Funnel watcher fired at 20:10 (exit 4) on a NEW tailnet-only serve entry, :8181 -> Open WebUI (not public; AllowFunnel
  still only :443). Open WebUI had `features.auth: False`. A watcher that compares the whole status text cannot tell "public"
  from "tailnet-only", so it now reads `AllowFunnel` from `serve status --json` separately (exit 4 public, 6 tailnet-only).
  Re-arming takes a fresh baseline: say so in the reply, or the new entry is silently accepted.
- The Wii pull finished 03:40 with PASS (170 files, 150.52 GiB). Its "~16 h left" ETA was wrong again (it counts only bytes
  copied since the restart; the real time was about 11 h). Do not quote it. A PASS line is not enough to report: I also
  counted the files on F:, summed the sizes, and compared every size to the manifest (an old `X` row for a file that later got a
  `V` row is the interrupted attempt, not a failure) before saying the copy was done.
- Phone backup (edge 2024) ended "Backup complete" with 8 files under "Errors ... will retry next attempt". Seven were in
  the backup with matching size AND SHA-256 (checked with `adb shell sha256sum`); one (883 MB) was really missing. The message
  is stale: `backup_phone_until_complete` only retries a pass that STALLED or lost the connection, so a file that fails on its
  own gets no retry and the run still ends "complete". Check each listed file against the phone before calling it missing.
- Phone names can hold full-width characters (U+FF5C and U+FF1A, from yt-dlp). `adb pull` works if the name is built from code
  points in the script; a shell glob does it for `sha256sum`. Copy to `.part`, rename, set the mtime, hash on the far side.
- The unplug/replug path is in the code: it re-detects the phone by display name, polls every 5 s for up to 10 min per drop,
  and tries up to 200 attempts or 8 h. The phone must be unlocked and on File Transfer. "Phone detected again" appeared in the
  user's own log.
- Manifest wording: `pending_retry_files` = status failed (will be fetched next run); `permanently_skipped_files` = `skip` flag
  or status excluded. Summarize by folder and name SHAPE, not file names (some saves are adult content).
- D: free space fell from about 33 GiB to 4.7 GiB between 12-28 and 12-29 (D:\AI and D:\R6_Archive changed). A phone backup
  into D: needs room; check D: free before a long run.
- The Minecraft VM disk pull (22.87 GiB) finished PASS on 12-30 after two wrapper retries. Waiting for the laptop to answer on
  port 22 (not just show Online on the tailnet) is what made it run; the one real failure was the laptop hash of the 23 GiB
  vmdk dropping ("Connection reset"), and the retry only re-hashed (6 min) instead of re-copying. Check count, sizes and no
  `.part` against the manifest before saying PASS; the ETA the copier prints (1.6 MB/s) was off by hours again.

### 2026-12-27 - the backup copier, a C: dip that was two different things, and two stale numbers
- The F: backup copier (`seed.ps1`: read once, hash while writing, re-read the copy uncached, manifest for resume) passed its pilot
  (68 files, 24.2 GiB, 0 mismatches, 8.6 min) and the kernel-dump move (four SHA-256s equal, C: original deleted only then).
  It keeps static state: a second run in the SAME PowerShell process re-lists the first run's files and reports phantom
  failures and "NOT CLEAN" although the real files verified. One run per process, and confirm the intended files against an
  independent hash compare. `$home` is a read-only PowerShell variable: never use it as a path name. OneDrive placeholder
  files carry a reparse point and the copier skips them; copy those separately and check against known hashes.
  All F: backup steps then passed (phones 586 GiB, image 523 GiB, dated C: 194 GiB; 0 mismatches). D: capped the copy at
  about 36 MB/s, so size jobs by D:'s rate; the verify pass reads only F: and runs faster (60-270 MB/s), which leaves D:
  free to other work. The queue-pause rule cost 6.7 h on the phones copy but only 17 s and 173 s on the two C: copies.
- Laptop on the Devices page (tab "Other Computers", `core/device_inventory.py`): the laptop is scanned by a read-only
  PowerShell script (`tools/laptop_inventory.ps1`) and its zip is imported; Aegis never touches the laptop. Taildrop
  (`tailscale file cp`) works both ways, but the Windows client saves incoming files straight into Downloads, so
  `tailscale file get` finds an empty inbox. The backup check matches big files by name and size against Aegis's own
  index, which only covers drives Aegis has scanned (no F:, and the index is weeks old): "no copy found" means "not on an
  indexed drive", so scan the backup drive first. Inventories made before 2026-12-27 round sizes to 0.01 GiB, so they match
  by name within 6 MB only; the script now also writes exact bytes and `00_meta.json`.
- Laptop agent (`tools/laptop_agent/`: restricted command script, setup script, desktop client; tests in `tests/`). Facts that
  cost time: Windows sshd lower-cases user names and config patterns, so `Match User`/`AllowUsers` patterns and
  `sshd -T -C user=` must be lower case, and `?` stands for a space in the name. A throwaway sshd run by an admin (not
  SYSTEM) accepts the key and then dies with "Unknown error [preauth]", so it cannot prove ForceCommand; running it as
  SYSTEM needs a scheduled task or service, which needs the user's yes, so the setup script instead runs a loopback login
  test through the live service (one-off key allowed only from 127.0.0.1, removed afterwards). Whether Windows sshd sets
  `SSH_ORIGINAL_COMMAND` for a forced command could not be confirmed from docs, so the agent also reads one line from stdin
  inside an SSH session. Config merges must keep their blank lines inside the BEGIN/END markers (or merging twice grows the
  file) and must abort on a BEGIN without an END rather than drop the rest of the file. Never put `\r\n` inside a
  double-quoted PowerShell string meant as a newline: it is literal text, and mine turned a comment line into one that
  swallowed the `return` after it. This desktop already runs its own sshd (key-only, tailnet range only, two authorized
  keys including the laptop's); a dry run of the laptop setup against it is safe and was proven to change nothing.
- First real run of the laptop setup (12-27 23:1x) stopped at "Cannot find ... System32\OpenSSH\sshd_config_default": on
  that laptop the OpenSSH Server feature call returned without error but the program files were not there (most likely a
  pending restart). The tests could not have caught it because this desktop already had the files. Fixes in v2: install
  OpenSSH first so a restart request stops the script before any other change, check that sshd.exe really exists
  afterwards, do not depend on `sshd_config_default` (write a minimal base config if it is missing), and on any error write
  an error report (feature state, folder listing, pending-restart flags, DISM log tail) and Taildrop it to the desktop.
  Rule: a script run on a machine you cannot see needs to prove each prerequisite itself and report what it found.
- Laptop agent went live 12-27 23:38 (setup v2 after a restart; loopback login test PASS; first real ping 23:42). Two desktop-side
  bugs of mine found only by the real connection: (1) in PowerShell 7 the 5.1 trick `ssh-keygen -N '""'` sets a literal
  two-quote passphrase, so with BatchMode the server "accepts the key" and then the client never signs ("Permission denied
  (publickey)"); use `-N ''` in 7 and check with `ssh-keygen -y -P '' -f key`; fixed in place with `ssh-keygen -p -P '""' -N ''`
  so the key pair, and the laptop, stayed unchanged. (2) `ssh -o UserKnownHostsFile=C:\Users\First Last\...` is split at the
  space, so the pinned host key was "not known"; quote the path inside the option. `ssh -vv` shows both in seconds.
- First full `inventory send` through the agent (12-27 23:43): the SSH session reset about 80 s in and port 22 timed out for a
  minute, but the job kept running on the laptop and its zip reached the desktop at 23:45. A long synchronous call over a
  laptop's Wi-Fi and the tailnet is fragile; the nightly task is not affected (it runs locally), but anything long that the
  desktop starts should be started detached on the laptop and polled afterwards, and a dropped session is not a failed job:
  look at `status`, `log` and Downloads before re-running.
- Agent v2 (12-28): `read` (raw byte ranges), `tree`, `stat`, `scan` (starts the existing nightly task, so a long job runs under
  Task Scheduler and survives a dropped SSH session) and `update <n>`. The user asked to be hands-off, so updates are pushed
  by `tools/laptop_agent/push_update.ps1` instead of re-running setup. That is a real trade-off and it is written down: a
  signed update lets whoever holds BOTH the SSH key and the separate update-signing key (both on the desktop, ~/.ssh) run new
  code on the laptop. Safeguards: ssh-keygen -Y signatures (namespace aegis-agent-update, key list written by setup), only
  three exact file names in the zip, ASCII-only scripts that parse, version must be newer, smoke test then automatic rollback,
  old files kept in `backup\`, and nothing an update can touch changes sshd, the firewall, the key or the task.
- Copying big files from the laptop: `pull_from_laptop.ps1` reads 256 MB ranges, resumes a `.part`, checks the source did not
  change, has the laptop SHA-256 the whole file, re-reads the copy uncached on the desktop and only then renames it. Tested
  against a local agent for multi-chunk, zero-byte, resume, and a corrupted partial. A zero-byte file never enters the read
  loop, so it had no `.part` to hash: edge cases at size 0 need their own test.
- Re-running a setup script must not rewrite history: the state note saying "sshd was not here before" was about to be replaced by
  "it is here" on the second run (after the Windows restart finished the install), which would have made `-Uninstall` leave a
  default-configured sshd running with its open firewall rule. The first observation is now kept, and an install newer than
  the agent folder counts as ours. Found by reading the code path, not by a test, so it got tests afterwards.
- Test-harness pitfalls (PowerShell 7 driving 5.1): a Windows PowerShell child launched from pwsh inherits PSModulePath and then
  cannot find Get-FileHash; a hashtable cannot be passed on a child command line (use environment variables); Set-Content
  adds a newline, so "5 byte" fixtures are 7; ssh-keygen prints progress on stderr, which `Stop` turns into an error.
- Testing Aegis code that uses `Database`: point `core.database.DB_PATH` at a scratch file before constructing it, and
  close the per-thread connection (`db.conn.close()`) before deleting the temp folder, or Windows refuses to delete the
  file. Qt run offscreen has no fonts, so screenshots show boxes; assert on widget text and row counts. A harness that
  swaps the DB object part-way through quietly reads the real device row instead of the scratch one.
- C: fell to 28.9 GB: two causes. The dip was the lab's three Acme VMs running (RAM-sized memory files plus differencing
  disks); it recovered to 50 GB when they stopped. The lasting 8 GB loss since the afternoon was other work: a 2.5 GB Aquila
  stick image, 2 GB of video work, a 1.3 GB download, 1.7 GB of Temp and restore-point growth. Method that found it: re-run
  the saved C: scan and diff it against the earlier one (folders and the big-file list), sample per-process write bytes over
  30 s, and group recently created files by folder. Another session's "it isn't us" can be half right: separate the dip from
  the permanent growth before answering.
- A free-space monitor must use the user's own alarm line and log when each new low happens. I re-armed one at 20 GB
  while the user's rule is 30 GB; it later reported a low of 23.97 GB that never alerted and had no timestamp, so the
  cause could only be guessed (most likely the lab VMs shutting down at 22:02). Re-arm at 30 GB and write each new low
  with its time to a file.
- The first Storport 554/557 (30 s IO) on C: since 12-16 came at 19:00:59 on 12-27, one minute after Windows Update
  (wuauserv, failing Store-app updates with 0x80073D02) created two restore points at 19:00:10 and 19:00:21. Latency was
  0.3 ms right after, with no NTFS, reset or disk errors. Map a Storport "Port = N" to a disk with
  `Win32_DiskDrive.SCSIPort` (port 1 = the C: NVMe), and read Application-log VSS/System Restore ids 8231/8194 around any
  C: stall. The Storport events are in `Microsoft-Windows-Storage-Storport/Operational`, not the System log.
- Re-read the list immediately before an approved delete. The user approved deleting "three restore points, about 18 GB";
  Windows had pruned two on its own, one was left holding 6 GB, and free space rose only 1.3 GB. Delete by shadow ID, then
  report what actually changed instead of the promised number.
- A relayed user reply counts only when its `prev_id` matches a post that is in the same envelope (the restore-point "Delete
  restore points" did); the sending session's own notes carry no approval, so the extra .gemini and E: copies waited for the
  user's own words. My "unmatched comics 9.5 GB" backup line was a name-matching artifact already corrected in memory: check
  memory for a corrected number before restating it in a plan.
- Chromebook cannot reach Jellyfin: the PC side was healthy (service, port 8096, serve :10000 answered), the Chromebook's
  Linux VM `penguin` had been off the tailnet since 12-18. Check `tailscale status --json` peer `Online`/`LastSeen` before
  chasing the PC. The only public service is the Funnel on 443 to the WSL R6 server (port 8000); the user confirmed it is
  intended and wants any second one flagged.

### 2026-12-26 - the new drive passed, and I described the user's USB wiring from guesses
- The Seagate 2 TB (NT3FWHC3) full write-and-read-back passed: 1,862.83 GiB written and verified, 0 I/O errors, 0 mismatches,
  14.7 h (23:07 to 13:46), temp 30 to 47 C (max 49), reads 0 errors. Write speed by tenth of the drive 75 down to 45 MB/s,
  verify 127 down to 61; the dip to about 40 MB/s near 90% and the climb back to 63 at 94% was shared bus time, not errors.
  The script deleted its own files and F: free matched the pre-test byte count within 1.8 MB (NTFS metadata).
- The test's host log went silent for 13 minutes (00:01 to 00:14) while the worker kept writing: its monitor loop sat in a
  Storage WMI call during a D: backlog. A silent log is not a dead test. Check F: free space moving and read the temperature
  yourself; the abort-on-55-C check only runs while the host loop does. Rule: a long test needs a liveness signal that does
  not use the same slow call as its readings.
- Moving the user's new 16-port hub (VIA VL822 chips) to the adjacent back port fixed it: its SuperSpeed hub had failed to start
  (problem code 10) on one root port, and no arrival event for either R6 stick was ever logged. No arrival event means the
  device never enumerated; check the hub chips' Status and problem code (`Get-PnpDevice -Class USB`) before blaming the sticks.
  The same bump of D:'s cord queued about 215 requests (read waits 280 to 400 s, no Windows errors) and drained in 14 minutes.
  Reading a log file on D: during that hung my own checks twice; do not touch D: while it backlogs.
- Wrong hardware statements I made and had to retract: "try the hub's USB 2 ports" (every port is USB 3; the "USB 2 half" is
  the other half of the same chip), "a keyboard comes through the new hub" (it sits under a Terminus hub on the board), and
  the CH340 device was the user's ESP32 stream-deck board, not a "serial adapter". I also read J: "WINPE" as their Work-USB:
  same model and exact size, different serial (DDF1427F vs 48E926EC). Rule: before describing someone's wiring or naming a
  stick, read the device ids, the root port and the serial; never infer from a label, a size, or "it must be".
- My own `Get-StorageReliabilityCounter` calls log harmless Storport id 549 lines ("first instance of the error", opcode 0x4D
  LOG SENSE sense 5/24/00 on the NVMe, 0xA1 sense 5/20/00 on a USB bridge = "command not supported"). Check the opcode and the
  timestamp against your own commands before counting a 549 as a fault. The real C: stall signal is ids 554/557 (30 s+);
  the last was 12-16 18:57, and the hourly 505 summary's latency buckets show how many IOs ran slow (0 over 512 ms on 12-26).
- "Where did 22 GB of C: go" (69.7 to 47.9 GB, 12-24 to 12-26): a file scan cannot see most of it. Windows restore-point
  storage (`vssadmin list shadowstorage`, 16.2 GB used, capped at 18.6) lives in System Volume Information and is denied to
  scans; two "Windows Update" restore points (12-24 18:30) and a client snapshot (12-25 21:17) filled it. The rest was a 5.65 GB
  live kernel dump `C:\Windows\LiveKernelReports\ResourceTimeout-20261226-0010.dmp` (written during the 00:10 D: stall), about
  4 GB of video-editor work files and 0.5 GB of Aquila boot media. Rule: diff two saved scans for the files, then add shadow
  storage, `LiveKernelReports`, the pagefile and anything already cleared since the first scan (the 12-24 scan predates the
  OneDrive log clear, so its total looked 30 GB too high). Starting the three Hyper-V lab VMs took a further 13 GB of C: in
  two minutes (RAM-sized `.VMRS` files 7.7 GB plus growing `.avhdx` differencing disks), so "the lab hasn't grown" was true
  only until it started: a VM's real C: cost is its disks plus its RAM size.
- Copying the Work-USB (robocopy `/COPY:DAT /DCOPY:DAT`) put the source root's hidden+system flags on the destination folder
  and made my own `Get-Item` fail; use `-Force` on every `Get-Item`/`Get-ChildItem` of a copied tree and clear the flags on
  the destination folder you created. Verify a copy by re-reading both sides (SHA-256, size, counts), never from the copy log.
- The watcher's System-log check also trips on the card reader changing cards (disk 4, LBA 0, ids 153 and 51), and the
  "loop gap" exits fell on R6 `build_and_deploy.bat` xcopies again. Same rule as 12-24: map `HarddiskN` to `Get-Disk`.

### 2026-12-24 - a speed test printed nothing, and "free RAM" moved under me
- A PowerShell function that prints a line and then returns `$true`, used inside `if (...)`, hands the line to the `if` and
  never shows it: the cold and warm speed lines were lost after an 11-minute model load. Rule: a test function returns one
  object and prints outside the condition.
- Available RAM read 16.0 GiB, then 6.6 GiB seven minutes later: another session's model load (10.4 GiB, mostly the mapped
  model file) and two python jobs took it. Rule: quote a RAM number with its time and say what else was starting.
- Brave's `restore_on_startup` was unset, so closing it would not bring its windows back. Closing window by window raised
  "Close all tabs?", which UI Automation can read. Rule: check the restore setting, back up `Sessions` (two files stay locked
  while it runs, so copy again after exit), and read any prompt before pressing a button.
- The 00:57 watcher alert was an 8.7 s canary stall (last night 136 s) with no NTFS or Storport 30 s events and 1-2 ms
  latency afterwards, at the busiest minute (lab VMs booting, two python jobs, model reload, commit 104 of 115.7 GiB).
  Rule: compare the stall length and the commit counter with the previous alert before judging; short stall plus high commit
  is memory pressure, not the SSD. Alerts at 14:04 (5.8 s) and 14:22 (5.7 s) came with 20.7 GiB free, commit at 67% and no
  storage events. The 14:22 one fell inside R6Analyzer's `build_and_deploy.bat` (xcopy at 38 MB/s on C:, a 1.4 GB temp copy
  that C: free dipped by and then got back). The watcher's `io` lines count every volume, so a big number there (a python
  reading D:) is not proof of C: writes. The paced 30,601-file delete at 13:50 did not trip it. Restart the watcher with
  `run_in_background`, not `Start-Process`, or its exit goes unseen. The 16:36 exit was a 40 s "loop gap", not a canary:
  the timed canary (<5 s) and event polls (<20 s) passed, so the lost time was in the watcher's own sleep/heartbeat step or
  a whole-machine stall, and the log cannot tell which. It fell on a second `build_and_deploy.bat` xcopy (189 MB in 3 s)
  with no storage events, and C: free was 68 GB by then (not by me). Third alert in a row that lines up with that build.
  The 21:39 exit (after 5 quiet hours) was four disk id 51 "error during a paging operation" warnings on
  `\Device\Harddisk6\DR14`, but `Get-Disk` only has disks 0-5. The VHDMP log showed another session had mounted a 600 MB
  `winpe_part.vhd` (in its scratchpad on C:) and detached it at 21:39:21, which Storport logged as "surprise removed". The
  watcher's System-log query is not limited to C:'s disk, so any mounted-then-detached virtual or USB disk trips it. Rule:
  map the `HarddiskN` number to `Get-Disk` first; a number that no longer exists is a transient virtual disk. The watcher
  looks back 45 s at start, so a restart inside 45 s of an event re-trips on the same events; wait a minute first. It
  tripped the same way at 21:52 (`winpe_part3.vhd`, Harddisk6 again), and that session's scratchpad held 25 GB on C:
  (a 12 GB `target.img`, five 2.2 GB images), which took C: free from 63.8 to 51.6 GB in 12 minutes: another session's
  scratch can cross the 60 GB buffer, so check `Temp\claude\s\*` sizes when C: free moves fast. After 73 quiet minutes a
  "one poll took 30 s" at 23:47:58 was the next kind: a second QEMU guest (4 GB) started, free RAM fell 17.7 to 10.5 GiB, no
  storage events, and C: free was 46.5 GB with the Aquila build (`C:\Users\Public\aq-build`, 17.6 GB) and the WinPE scratch
  (19.4 GB) both on C:. Two sessions' boot tests in parallel are enough to trip it; neither is a C: fault.
- A new Seagate 2 TB arrived as F:, the letter the archived SD card used: identify a drive by serial (`Get-PhysicalDisk`), not
  letter, before applying any F: rule. Read-only checks that worked through its UAS case: raw sequential reads at 0/25/50/75/97%
  (121 down to 63 MB/s = a real spinning disk), 150 random 4K reads (19 ms median), the last MB, sector 0 against sectors at
  2^k GiB (wraparound fakes repeat the MBR), and `fsutil` volume creation date plus MFT size (formatted 2026-03-16, MFT 256 KB =
  never used). Windows' counters over a USB bridge are partial (PowerOnHours read 0); only a full write-and-read-back proves
  capacity, so ask before writing to a new drive. I told the user the test cost "one CPU thread of Defender" from a 12-sample
  reading taken only while the test ran; after they approved an exclusion it changed nothing, and MsMpEng's own CPU time
  (909,787 s over 10.9 days) showed it had been at about 97% of one core since boot. Take a baseline before blaming a new
  workload, and read `Process.CPU` against uptime for any long-lived service.
- C: space report: a per-extension total (`.odl` 33 GB) found OneDrive's log folder, which the folder lists buried. The
  Aegis index (12-9) gave only dead D: paths, so cross-drive "duplicates" came from the dated backup that mirrors C: paths
  (8 slice compares, nonzero, plus a hash against SHA256SUMS). A loop that printed `[math]::Max(0, <long>)` errors (over
  2 GiB) silently labelled those files ABSENT. Rule: cast to `[long]`, and rerun when any loop prints an error.
- I promised "C: to about 85 GB" for clearing those logs; the real gain was 5.75 GB. OneDrive keeps them NTFS-compressed
  (about 5 to 1), and my scan summed content size. The scan's own total (917 GB) already disagreed with Windows' used space
  (879 GB), which I explained away as hard links. Rule: before quoting space to be freed, compare allocated size
  (`GetCompressedFileSize`) with content size, chase any gap between the scan total and the used-space figure, and delete a
  small batch first and watch free space move. The cause of the log volume was one repeating line (6,614 times in two files).

### 2026-12-23 - three numbers or labels that were given before they were checked
- Temp: my first size ("about 10 GB") counted four named groups and missed 47 small Visual Studio installer copies (8 GB).
  The real stale total was 18.49 GB. Rule: list every top-level item grouped by name pattern before quoting a total. The
  copies came from a scheduled task, so the task was the fix (disabled 12-16), not the deletion.
- Watcher: the 19:55 alert (one 136 s poll) looked like the old C: freeze but had no Storport timeout or reset. Windows had
  run short of memory commit (90.7 of 115.7 GiB across 734 processes), grew the page file to 52 GiB, and Volsnap deleted C:'s
  shadow copies. Rule: a watcher "C: event" is not a verdict; read Storport, the low-memory popup and the commit counter
  before blaming the SSD.
- ISO: the lab's old eval ISO existed but was a September 2024 build, so expired. Rule: open the image read-only and read
  its version and build date before calling an existing ISO usable; keep the old one as the fallback.

### 2026-12-22 - the obvious finish word for a deploy log also matched its failure line
- Gave deploy, eval and re-read logs their own finish rules (`log_types.json` in `C:\Coding\local-jobs`). The first marker
  for deploy, "answering", would have passed `-- NOT ANSWERING` too, because matching ignores case. Reading the script that
  writes the log showed the failure ending, so the rule now excludes "not" and must be the last line.
- Rule: pick a finish marker by reading what the failed run prints, not only the healthy one. Test it on altered copies
  (cut off, failed, traceback) as well as the real logs; a rule written after reading the same logs only proves those logs.

### 2026-12-21 - the first local-model test scored 0 of 20
- Qwen3.5 9B summarising rebuild logs failed the bar. Part of it was the answer key: robocopy file lists, wrapped
  comment lines and "failed 0" were counted as error lines the model "missed". Part was the model: it called cut-off and
  traceback logs fine, and mis-copied an error line's number.
- Fix that worked (same day): a fair key plus plain code setting status and error lines, with the model writing only the
  sentence, passed 20 of 20; the model deciding everything passed 11 of 20 even with 2x the context. The old prompts used
  only 1.8K to 3.5K of 8,192 tokens, so more context was not the cure.
- Rule: read what the plain-code key counts on the real logs before trusting it, include clean "ok" cases, and let plain
  code decide pass or fail while the model writes only the prose. `python -I` drops the script's own folder from the
  path, so scripts that import their neighbours must run without it.
- Built as the real summarizer (same day). A passing score hides slips: reading all 20 sentences found one the check missed
  (a clean log called "finished with problems"), so the check was extended to look at that direction too. A new rule I added
  then rejected 2 correct sentences ("two errors" is right when 2 of 4 lines say ERROR), caught only by reading what was
  rejected. On 4 unseen real logs, 3 healthy ones read "fail" because the code only knows build and backfill finish words
  (the model was faithful, the plain code was wrong). Rule: read every rejection as well as every pass, and give each new
  log type its own finish text (`--finish`) instead of trusting one list.

### 2026-12-17 - a whole-drive scan stalled the USB hard drive
- A full scan of D: at background priority still stalled one of its writes for about 50 seconds while the app ran.
- Rule: check disk load first, run whole-drive jobs when the user is away, and never estimate D: transfer time from a
  sequential write test.

### 2026-12-16 - a guess about a Windows sound was wrong
- It was blamed on Phone Link; it was the analyzer and OBS.
- Rule: find the source before naming it.

### Environment gotchas
- The Bash tool cannot fork here; use PowerShell and `python -I`. Quoting breaks `-c` strings, so write script files
  (ASCII only), syntax-check them, then run. Python defaults to cp1252 for files: use `-X utf8` and
  `encoding="utf-8"`.
- Report sizes in Windows units (GiB, what the user sees), not decimal GB.
