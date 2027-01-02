# scripts

Personal command-line scripts, consolidated from what used to be six separate
repositories (`tvbox-autorun`, `bd-burn`, `md-to-epub`, `font-fetcher`,
`url-to-md`, `dotfiles`).

Everything at the top level is meant to be called directly from the terminal
once this folder is on your `PATH`.

## Setup

```sh
./bootstrap.sh    # creates the shared Python venv and adds this folder to PATH
```

`bootstrap.sh` appends an `export PATH=...` line to `~/.zshrc` (zsh) or
`~/.bashrc` (bash; `~/.bash_profile` on macOS), unless one is already there.
If that file is a symlink (e.g. into a dotfiles repo), the line goes into the
real file and the link is kept. Other shells get the line printed to add by
hand. It is safe to re-run.

## Commands

| Command | What it does | Needs |
| --- | --- | --- |
| `url-to-md.sh <url>` | Converts an online article to Markdown or RTF. Consolidates same-prefix deeplinks into one file. Opens the output folder when done (Finder on macOS, `xdg-open` on Linux); `--no-open` skips that. | venv, `pandoc` (RTF only) |
| `fetch-fonts.sh <url>` | Downloads the `@font-face` fonts a page uses, one folder per family. `--convert` decompresses woff/woff2 to `.otf`/`.ttf`. | venv |
| `md-to-epub.sh` | Interactive Markdown to Kindle-friendly EPUB, with JetBrains Mono embedded and Mermaid blocks rendered to images. Opens the folder of the EPUBs when at least one was made (Finder on macOS, `xdg-open` on Linux); `--no-open` skips that. | `pandoc`, `magick` |
| `fetch-subtitle.sh <movie\|folder>...` | Finds a subtitle for a movie online (OpenSubtitles.com, Podnapisi, BSPlayer, via subliminal; a folder is searched recursively for videos, and the folder names from it down to each video are searched along with the file name; a subtitle whose episode title is another episode's in the folder is not used, and a doubtful one is saved beside the video, not embedded; `--partial-match N`, 0.1 to 1 or 0 for the default 0.8, asks instead: videos whose subtitles' titles match by less than N, or are filed under another episode, wait until the others are done, then their candidates are listed to preview and choose from; `--subs-folder NAME` uses the subtitle files in a folder of that name beside the video or above it first, and searches online only for a language missing there), syncs it (with ffsubsync against the movie's own Blu-ray PGS subtitle timings when it has any; otherwise by matching the lines with the moments voices start in its audio, or with ffsubsync's speech detection when those are unclear) and **embeds it in the file** as a selectable, default track; nothing is re-encoded. An OCR text track of the same language left by `dvd-to-mkv.sh` is replaced. The rewritten file is checked (duration, track counts, size) before it replaces the original, which needs free space for one copy of the movie. MKV goes through `mkvmerge` (keeps Dolby Vision, chapters, attachments), MP4/M4V/MOV through ffmpeg; other formats, or `--no-embed`, keep `<movie>.<lang>.srt` beside the file instead. Default language pt-BR; `-l en` (repeatable) picks others. OpenSubtitles.com needs a free account: see `--help`. | venv, `ffmpeg`, `mkvtoolnix` (MKV) |
| `dvd-to-mkv.sh [ORIGIN [DEST]]` | Converts DVDs (an `.iso`, a folder of them, a `VIDEO_TS` folder or `/dev/sr0`) into MKVs with every audio and subtitle track, their languages and the chapters, without re-encoding (DVD LPCM audio becomes lossless FLAC). Asks for the origin and the destination (default `~/Videos`) when not given. Converts the main (longest) title; `--title N` picks another, `--all` every title of `--min` minutes or more, leaving out a series disc's "play all" title. `--series NAME --season N` (`--first-episode N`, default 1) names the MKVs after the episodes, looked up on TVmaze (no key): `Series - S01E05 - Episode name.mkv`; it shows which title gets which episode first, and opens a picture of how each one starts (the title cards), since a disc often follows another order than TVmaze's (air date); lines are then corrected (several at once, another season's episode, a double one, a name of your own, or left out) or confirmed. Several discs are numbered on from one to the next; `--yes` asks nothing. `--split-chapters` makes each chapter of `--min` minutes or more an MKV, for discs with all the episodes in one title (SpongeBob season 2). Each DVD subtitle (a picture) is also read with OCR (subtile-ocr + Tesseract) into a text track named `<Language> (OCR)`, kept beside the original picture track; `fetch-subtitle.sh` later replaces it with a downloaded subtitle. The OCR step is not tested yet. Nothing is overwritten; an interrupted run leaves no half-made file. Keeps the machine awake meanwhile. Encrypted discs are not decrypted. Needs an ffmpeg with DVD support, which Fedora's lacks: `--help` shows how to install one for this script only. **Linux only.** | ffmpeg with `libdvdnav`, `mkvtoolnix`, `jq`, `curl`, `tesseract` + language packs, `subtile-ocr` |
| `mkv-strip-tracks.sh <file.mkv\|folder>...` | Keeps only the movie's **original-language audio** and the **English subtitles** (or those from `--sub-lang pt,en`) in MKV files (a folder means the files directly in it; `-r` for subfolders too), in place, and **removes commentary tracks** (audio and subtitles, flagged as commentary or with "comment" in the name; `--keep-commentary` keeps them); video, chapters and attachments are kept and nothing is re-encoded. `--audio-lang ja,pt` keeps those audio languages instead of the original. Without it, the original language comes from the tracks the file flags as original, else a Wikidata lookup by the title and year in the file name (no account needed). Files whose audio is all one language skip the lookup. The result is checked (track counts, duration) before it replaces the original, which needs free space for one copy. A file whose language is unknown, or that has no audio in it, is left untouched; `--keep-und` also keeps tracks with no language set; `-n` only shows what would change. | venv, `mkvtoolnix`, `jq` |
| `bd-burn.sh <file-or-folder> [device] [label]` | Burns a file or a folder's contents to BD-R/DVD/CD, then reads the disc back and checks every file against the MD5 recorded with it. Checks the fit first (filesystem overhead included); a used disc gets a new session and nothing on it is overwritten. `--yes` asks nothing, `--name` renames a file on the disc, `--speed 4` caps the burn speed (safer on USB drives), `--free`/`--check` only report. `--each FILE...` burns one file per disc (the `bd-split.sh` volumes), waiting for each next blank disc: it asks, or with `--yes` watches the drive and sends a notification; labels end in the volume number. Exit 3 means it does not fit. Messages in Portuguese. **Linux only.** | `xorriso` |
| `mkv-shrink.sh [folder\|file.mkv]...` | Re-encodes the video of every MKV in the current folder (or the folders/files given; `-r` for subfolders too) to **10-bit HEVC as small as measured quality allows**, on the GPU (NVENC; `--x265` for the CPU). Up to 9 samples of 10 s are tried first (a minute or two at 1080p): a film they show far from saving `--min-saving` (25 % over) is left alone at once, with limits that might do suggested (`--no-sample` analyses it anyway; videos under 5 min are not sampled). The video is split at shot changes and chapters into blocks of ~1 min; each block is encoded and compared, whole, with the original: VMAF points lost against the original scored against itself (`--max-loss`; `--max-low-loss` for the worst 2-second stretch) and CAMBI banding (`--cambi-max`). Each block keeps the smallest encode that passes (a secant search: from the previous block's setting, each try's distance from the limits points at the next, usually 2-3 tries a block), so hard scenes (dark, busy, grainy) keep their bits, down to CQ 4 (x265: CRF 6) and bigger than the original if need be: only the file's total must save `--min-saving`; a block that fails even there is rescued with looser limits (`--rescue-loss`, 3 points on average, and 6 in its worst 2 s; at most 5 % of the blocks, at least one; named in the tag) instead of costing the whole film; `--flexible` raises `--max-loss` for a film that would not save `--min-saving` otherwise, by as little as it takes and to 5.8 at most (`--max-low-loss` with it, to 8 at most), told in the tag; the blocks are joined without encoding again. Same file and options, same result. `--crf N` or `--kbps N` skip the analysis. **Only the video changes**: every audio and subtitle track, chapters and attachments (cover pictures included, kept as attachments) are copied as they are; run `mkv-strip-tracks.sh` first to choose the tracks. The result is checked (HEVC, every frame, same tracks, duration, audio stored next to its video, decodes cleanly, smaller) and only then **replaces the original**, tagged `MKV_SHRINK` with how it was made; tagged files are skipped on the next run, and an interrupted file resumes at its block (work kept in `.NAME.chunks/`, each piece flushed to disk before it is trusted, so the work survives a power cut); a done file's leftover block folder is removed on the next run. When the result fails its check the block work is kept (unless the video does not decode), so a rerun after a fix only joins again; when the analysis leaves a file alone (a block that cannot be rescued, under `--min-saving`, or hopeless by its samples), only the verdict is kept in `.NAME.chunks/`, and later runs with the same settings skip the file at once (a lower `--min-saving` is checked again; remove the folder to analyse it again). Skips SDR video already HEVC/AV1. **HDR**: every file is checked for HDR, and without `--hdr` HDR files are skipped; `--hdr` encodes HDR10 (PQ) from any codec but AV1 (HEVC UHD remuxes included), measuring on a PU21 scale and banding on the PQ curve, and writes the HDR10 metadata (BT.2020, PQ, mastering display, MaxCLL/MaxFALL) in the stream and on the track (checked in the result). Dolby Vision and HDR10+ are **kept**: the HDR10 base is encoded and the dynamic metadata put back into the new stream frame for frame (`dovi_tool`/`hdr10plus_tool`, checked in the result): Dolby Vision as profile 8.1 (profile 7 made 8.1, losing its enhancement layer), HDR10+ as it was plus Dolby Vision 8.1 made from it; `--drop-dynamic` drops them instead (said in the tag). DV without an HDR10 base, HLG and HDR AV1 are always skipped. Before each file it checks the folder has room for the work (about twice the file, less `--min-saving`, plus 2 GiB; three times when Dolby Vision / HDR10+ is kept; `MKV_SHRINK_SPACE_MARGIN` in bytes to change; the file size plus 2 GiB with `--crf`/`--kbps`), and again before the join; short of it the file is counted failed, left untouched, and the run goes on. `-n` shows the blocks without encoding. After each block the log estimates the time left for the file's blocks, at the pace of the blocks this run has searched. The run ends with the skipped files grouped by reason (HDR without `--hdr`, already HEVC, …; files done already only counted). Made to run overnight (`--night` keeps it quiet: the system's power-saver profile is held while it runs, same result, measuring ~3x slower; ~1 h a 24-min 1080p episode with libvmaf 3.0, most of it measuring; ~40 min with libvmaf 3.2, Fedora 45; ~20% less with the secant search); keeps the machine awake. | `ffmpeg` with `hevc_nvenc` (or `libx265`) and `libvmaf`, `jq`; `mkvtoolnix` optional, required with `--hdr` (as is libvmaf 3.0+); `dovi_tool` and `hdr10plus_tool` (github.com/quietvoid, not on crates.io: `cargo install --locked --git https://github.com/quietvoid/dovi_tool --tag 2.3.4 dovi_tool`, same for `hdr10plus_tool`) to keep Dolby Vision / HDR10+ |
| `bd-encode.sh <video>` | Shrinks a video just enough to fill a Blu-ray disc, as 10-bit HEVC, writes it to `~/Videos/temp` and prints its path. Asks the disc size (25, 50 or 100 GB; `--disc 25` skips the question), so no disc is needed and nothing is burned; `--disc drive` reads the disc in the drive instead and counts burning it in the times shown. Audio and subtitles are copied untouched. Times each encoder on a short clip, shows how long each would take and when it would be done, and asks which to use, from the best picture to the fastest: x265 *slow*, NVENC by blocks, plain NVENC (GPU); short samples of the film (up to 9 of 10 s) tell how much picture NVENC by blocks would lose at that size. NVENC by blocks cuts the film at shot changes into ~1-minute blocks, measures each against the original (VMAF) at a few quality levels and gives each the level that brings its worst 2 seconds to one common loss, the lowest the disc allows, so intense and dark scenes keep their bits; its work in `~/Videos/temp/.NAME.chunks/` resumes after an interruption; `--estimate` only shows the times, `--preset` skips them and the question. `--night` keeps it quiet: the system's power-saver profile is held while it runs, CPU work ~3x slower, which the times shown count. A video that takes several discs as it is is shrunk onto one disc fewer (76 GB: 4 discs → 3), ready for `bd-split.sh`; `--discs N` picks the count. Before encoding it shows the plan: what each disc count would give (size, video bitrate) and the chosen one disc by disc. A video that already fits is left alone (exit 3); an HDR one that does not (HDR10, HDR10+, HLG, Dolby Vision) is refused, since it encodes and measures SDR only; an encode left by an earlier run is reused. **Linux only.** | `ffmpeg` with `libx265` (NVENC and `libvmaf` optional), `jq`, `bd-burn.sh`, `bd-split.sh` |
| `bd-split.sh <file>` | Splits a file too big for one disc into stored zip volumes (`NAME.zip.001`, `.002`, ...), each one filling the disc in the drive, the set `usb-autorun` collects and extracts. They land, tested, in a folder `NAME.discs` of their own (so `usb-autorun`, which collects parts in `~/Videos/temp`, never mistakes them for an incoming set). Every disc is taken to be blank and the same size as the one in the drive. The volumes are tested before their paths are printed; the file is kept. `--name` sets the file's name inside the zip (default: `movie.bd.mkv` goes in as `movie.mkv`); `--first-size` makes the first volume smaller, to fill a disc already in use (what `bd-pack.sh --split-files` asks for); `--payload N` prints how much fits on N discs, zip headers included, which is what `bd-encode.sh` asks. A file that fits on one disc is left alone (exit 3). Keeps the machine awake while it splits. **Linux only.** | `7z`, `bd-burn.sh` |
| `bd-pack.sh [folder]` | Sorts the files of a folder, at any depth, (default: the current one) into numbered folders, one per Blu-ray disc, ready for `bd-burn.sh`. Asks the disc size (25 GB single layer, 50 GB dual layer, 100 GB BDXL), the order and the first folder's number. Best fit gives each disc the items that fill it the most (a subset-sum search); sequential fills them in natural name order (Episode 2 before Episode 10), one disc after the other. `--sequential` (or `--keep-order`) and `--best-fit` skip the order question. Folders are split across discs file by file, and every file keeps its path inside the disc folder (`Show/S1/E1.mkv` → `1/Show/S1/E1.mkv`), so a folder that spans two discs has the same layout on both; in sequential order a folder goes on as far as it fits and the rest carries over. `--whole-folders` keeps each subfolder intact on one disc instead. `--split-files` (or choice 3) is sequential order that also splits files with `bd-split.sh` to fill each disc: a file that does not fit what is left becomes `NAME.zip.001`, `.002`, ... at its path on each disc (the first volume fills the current disc), and `usb-autorun` joins them back; files too big for one disc are split the same way. The split files are kept in `FOLDER/.split-originals` until you remove them or undo (which deletes the volumes). Shows the plan and asks before moving anything; `-n` only shows it. When numbered folders already exist, it asks whether to pack or to **undo** (move their contents back, merging folders that already exist, and remove them); undo only runs when chosen. Nothing is overwritten. | `bd-split.sh` and `7z` for `--split-files` |
| `bd-overnight.sh <video>` | The overnight job, wrapping the two above: asks the disc label and the encoder (`bd-encode.sh` shows how long each would take, burn included; `--preset` skips it; `--night` encodes quietly, as in `bd-encode.sh`), moves the video off an external drive into `~/Videos/temp` (then powers the drive down), runs `bd-encode.sh`, burns with `bd-burn.sh`, deletes the encode once the burn is verified and powers the computer off. A video that already fits is not burned, and the computer stays on. After a failed burn the encode is kept and the next run burns it without encoding again. A video that takes several discs is shrunk onto one fewer, split with `bd-split.sh` and burned with `bd-burn.sh --each`: the first disc overnight, the rest as blank discs go in (a notification asks); each volume is deleted once its disc is verified, and a rerun carries on with the discs still to burn. **Linux only.** | `bd-encode.sh`, `bd-split.sh`, `bd-burn.sh`, `rsync`, `udisks2` |
| `bd-catalog.sh` | Adds every file on the disc in the drive to one shared CSV catalog (default `~/Documents/bd-catalog.csv`, `--output` to change): one row per file, `id,path`, the disc label and the file's path relative to the disc. Mounts the disc if needed; a disc whose id is already in the catalog is refused (exit 4, with a desktop notification) and nothing is written. Ejects the disc when done (`--no-eject` keeps it in); `--label` overrides the id. **Linux only.** | `udisks2` |
| `usb-mount.sh [DEVICE...]` | Mounts every removable drive (USB hard drives, flash drives, card readers, optical drives) through UDisks, closing an empty optical tray and waiting for the disc. `--off` unmounts everything, locks encrypted volumes and powers the drives off, ready to unplug; the next plain run powers them back on by switching their USB port off and on (sudo). `--rescan` does that to every empty port, for a drive powered off some other way. `--list` shows the drives, `-n` only shows what it would do. The system's own disk is never touched. **Linux only.** | `udisks2` |
| `svc-nice.sh [QUERY] [up\|down\|=N\|reset]` | Finds a systemd service from loose text (case, spaces, `-`, `_`, `.` and the `.service` suffix ignored; a numbered menu when several match) and raises or lowers its CPU priority (nice) by 5, sets it to `=N`, or resets it. `--session` (renices the running processes only; lasts until the service restarts) or `--permanent` (a drop-in `Nice=` in `<unit>.d/50-svc-nice.conf`, the running processes reniced too; a user service below nice 0 also gets `LimitNICE=` on `user@UID.service`, since `systemd --user` otherwise starts it at nice 0 without a word: from the next login). `--user` limits it to user services. sudo only for system units or when lowering nice. `-n` is a dry run. CPU only: ionice is ignored by the NVMe `none` scheduler. **Linux only.** | `systemd` |
| `sudo sagemcom-host.sh [--eth IF] [--wifi IF] [--undo]` | Sets up the Sunshine host for a dedicated Wi-Fi link to the HTPC through the Sagemcom F@st 3890 (an AP with no internet): static `192.168.0.2/24` on the cable, never the default route, firewalld zone `trusted`; IPv4 forwarding; a firewalld policy `htpc-out` that NATs the cable out through the Wi-Fi's zone. Safe to re-run; `--undo` removes it all. Whole setup: `docs/moonlight-sagemcom.md`. **Linux only.** | NetworkManager, firewalld |
| `wifi-failover.sh [--install\|--uninstall\|--status\|--sagemcom\|--telenor\|--run]` | The HTPC side of `sagemcom-host.sh`: a systemd service that switches the HTPC's Wi-Fi from the Sagemcom (`Outer Heaven 5G`, internet only through the host) to the ISP router (`TN-UZ7383`) after 3 missed pings to the host (`192.168.0.2`, every 5 s), and back once the host answers on the ISP network as `outerheaven.local` (mDNS). Going back is held off 60 s, doubling up to 30 min, when the Sagemcom fails again within 5 min. `--sagemcom` / `--telenor` switch by hand; the service still applies its rules afterwards. Settings by environment variables, written into the unit by `--install` (sudo). **Linux only.** | NetworkManager, systemd, avahi (mDNS) |
| `watch-downloads.sh [ACTION] [FOLDER]` | Waits for the incomplete downloads in a folder (default: the user's downloads folder; subfolders included) to finish, then runs the action chosen at the start, from a menu or an option: `1`/`--poweroff`, `2`/`--reboot`, `3`/`--suspend` or `4`/`--nothing`, which exits 0 so another command can follow with `&&`. A download is incomplete while its temporary file exists (`.crdownload`, `.part`, `.partial`, `.opdownload`, `.!qB`, `.aria2`). The action runs after 60 s (`--grace N`) with no new download; Ctrl-C cancels. With nothing incomplete at the start it exits 1 and does nothing. A cancelled download counts as finished; a paused one is still waited for, with a warning after 5 minutes. Keeps the machine awake meanwhile. Messages in Portuguese. **Linux only.** | `systemd` |
| `copy-videos.sh [FOLDER...]` | Copies every video on the removable drives (mounting them first with `usb-mount.sh`) straight into `~/Videos`, with no subfolders, whatever folder each video sat in on the drive. Never overwrites: a video copied before is skipped, a different one with the same name gets ` (2)`; free space is checked first. Copies with `cp` straight under the final name, so Kodi can play a video while it is still copying; a copy that fails or is interrupted is deleted (after a crash or power loss, on the next run) and copied again. `-n` lists, `-d DIR` copies elsewhere, `--off` powers the drives off when every copy worked. Videos split across discs by `bd-split.sh` (`NAME.zip.001`, `.002`, ...) are collected disc by disc in `~/Videos/temp` (where `usb-autorun` collects too) and joined back into `~/Videos` once the last volume arrives, the volumes then deleted; until then it names the volume still missing. Only video sets are taken (the `.001`'s zip must hold a video), so insert the discs in order. Folders given are searched instead of the drives. Keeps the machine awake meanwhile. **Linux only.** | `udisks2`; `7z` to join split videos |
| `usb-autorun-installer.sh` | Copies videos off USB drives and discs into `~/Videos` after GNOME mounts them normally. Triggered by a `watch.txt` at the drive root, the label `TEMP`, or any disc; multi-part zip sets collect in `~/Videos/temp` and are extracted once complete. Ejects the disc or powers the drive down afterwards. **Linux only, needs `sudo`. Never replaces existing files.** | Fedora, GNOME/Wayland |
| `migrate-fedora-settings.sh` | Exports dnf packages, flatpaks, GNOME extensions and dconf settings from one Fedora box and reinstalls them on another. **Linux only. Must be run from a pendrive** — it refuses to run from disk, and writes its export next to itself. | Fedora, `util-linux` |

Run any of them with `--help` where supported.

## Layout

```
scripts/
├── bootstrap.sh              # one-time venv setup
├── url-to-md.sh              # wrapper -> lib/python/convert-url-to-md.py
├── fetch-fonts.sh            # wrapper -> lib/python/fetch-fonts.py
├── fetch-subtitle.sh         # wrapper -> lib/python/fetch-subtitle.py
├── md-to-epub.sh             # bash, self-contained
├── mkv-strip-tracks.sh       # bash; asks lib/python/original-language.py
├── mkv-shrink.sh             # bash; uses lib/chunk-encode.sh, lib/hdr.sh, lib/night.sh
├── dvd-to-mkv.sh             # bash, self-contained (own DVD-capable ffmpeg)
├── bd-burn.sh                # bash, self-contained
├── bd-encode.sh              # bash; asks bd-split.sh (and bd-burn.sh, for the drive) about the discs; uses lib/chunk-encode.sh, lib/disc-size.sh, lib/hdr.sh, lib/night.sh
├── bd-split.sh               # bash; asks bd-burn.sh about the disc
├── bd-catalog.sh             # bash, self-contained
├── bd-pack.sh                # bash; uses lib/disc-size.sh, bd-split.sh for --split-files
├── bd-overnight.sh           # bash; wraps bd-encode.sh + bd-split.sh + bd-burn.sh
├── usb-mount.sh              # bash; uses lib/removable.sh
├── watch-downloads.sh       # bash, self-contained
├── copy-videos.sh            # bash; uses lib/removable.sh and usb-mount.sh
├── usb-autorun-installer.sh  # bash, self-contained
├── migrate-fedora-settings.sh # bash, self-contained (copy to a pendrive to use)
└── lib/
    ├── preflight.sh           # shared dependency check for the wrappers
    ├── chunk-encode.sh       # shot-change blocks, per-block quality search, join
    ├── disc-size.sh          # Blu-ray sizes and the question asking which, for bd-pack/bd-encode
    ├── night.sh              # --night: the power-saver profile while a script runs, for mkv-shrink/bd-encode
    ├── power-saver-hold.py   # holds that profile, for night.sh
    ├── hdr.sh                # HDR10 detection, metadata, PU21 measuring filter, for mkv-shrink; detection for bd-encode too
    ├── tests/                # bash tests for mkv-shrink.sh, lib/hdr.sh (assert.sh, fixtures.sh)
    ├── open-folder.sh        # opens a folder in Finder / xdg-open, for url-to-md and md-to-epub
    ├── removable.sh          # finds removable drives, for usb-mount/copy-videos
    ├── fonts/                # JetBrains Mono, embedded by md-to-epub.sh
    ├── autorun/              # usb-autorun docs + test suite
    ├── font-fetcher/         # fetch-fonts reference docs
    └── python/
        ├── .venv/            # shared virtualenv (git-ignored)
        ├── requirements.txt  # declared deps (human-edited)
        ├── requirements.lock # exact versions + hashes (what bootstrap installs)
        ├── convert-url-to-md.py
        ├── x_extract.py      # X/Twitter extractor, imported by the above
        ├── fetch-fonts.py
        ├── fetch-subtitle.py
        └── original-language.py # movie's original language via Wikidata
```

The Python scripts keep their PEP 723 inline metadata, so they still run
standalone under `uv run --script` if you ever need them outside this folder.

## Tests

```sh
lib/python/.venv/bin/python -m unittest discover -s lib/autorun/tests -v
bash lib/tests/test-hdr.sh          # lib/hdr.sh unit tests
bash lib/tests/test-mkv-shrink.sh   # mkv-shrink.sh on synthetic videos
bash lib/tests/test-bd-encode.sh    # bd-encode.sh --night and the encoder question, on a synthetic video
```

The bash suites are Linux + NVIDIA (NVENC) only. The first run of
`test-mkv-shrink.sh` builds its fixtures into
`${XDG_CACHE_HOME:-~/.cache}/mkv-shrink-tests`; pass test names to run only
those (`bash lib/tests/test-mkv-shrink.sh t_hdr10`), and `KEEP=1` keeps a
failing test's work folder.

## External tools

`pandoc` and `imagemagick` come from `brew install pandoc imagemagick`.
`xorriso` is Linux-only (`sudo dnf install xorriso`) — `bd-burn.sh`,
`bd-encode.sh`, `bd-overnight.sh` and `usb-autorun-installer.sh` are not usable
on macOS.

## Dependency locking

`bootstrap.sh` installs from `lib/python/requirements.lock` with
`--require-hashes`, so rebuilding the venv always reproduces the exact set that
was tested — it can never silently pull a newer, broken library. The venv is
pinned to Python 3.12.

`requirements.txt` holds the loose, human-edited declarations. To take new
versions deliberately:

```sh
cd lib/python
uv pip compile requirements.txt --generate-hashes \
    --python-version 3.12 --output-file requirements.lock
cd ../.. && ./bootstrap.sh          # then re-test before committing
```

## For agents

### Status snapshot

| State | What |
| --- | --- |
| Done | Every command in the table above works on its listed platforms. `url-to-md.sh` and `md-to-epub.sh` open their output folder on macOS and Linux (2026-12-09). |
| Waiting | `dvd-to-mkv.sh`: the OCR step is not tested yet. |
| Waiting | **`mkv-shrink.sh --hdr` still needs a test by eye on an HDR TV** (the user, LG C2). On the flash drive labelled TEMP: the original 30-min Blade Runner 2049 cut and its encodes (HDR10, and Dolby Vision 8.1). Compare the encode with the original at 6:04, 2:53 and 4:02 (closest to the quality limit) and 14:06, 5:05 (most banding); then loosen or tighten the HDR limits (Task 7 of `docs/superpowers/plans/2026-12-15-mkv-shrink-hdr.md`). Also open: Dolby Vision played on the TV's own player (Task 6 of `docs/superpowers/plans/2026-12-16-mkv-shrink-dolby-vision.md`). The test files on disk were deleted; the flash drive holds the only copies of the encodes. |
| Waiting | **`mkv-shrink.sh --hdr` measuring stays PU21 + SDR VMAF until Netflix's HDR VMAF can be used from ffmpeg** (decided 2026-12-17). The HDR models (`hdr_vmaf_v1.1.8_*`, on libvmaf master since 2026-10-26) would replace `hdr_pu21_prep`. Switch only when both are true: (1) a tagged libvmaf release ships them, built with `-Denable_zimg=true` (newest release v3.2.1 predates them); (2) an ffmpeg release built against that libvmaf reaches Fedora. ffmpeg master already passes each input's colours (range, primaries, transfer, matrix) to libvmaf in `vf_libvmaf.c` (`color_map()`, merged around 2026-10-30, Netflix/vmaf issue #1714), but only when built with a libvmaf that has the colour conversion; without the colours the HDR model refuses to run. Using it sooner means building libvmaf and ffmpeg from source. The switch changes the scale (VMAF v1), so the HDR limits must be calibrated again. ColorVideoVDP and Vship were looked at too: slower, not reliably the same score every run, or HDR handling undocumented. |
| Done | **Measuring experiment** (`docs/superpowers/plans/2026-12-17-gpu-vmaf-experiment.md`, 2026-12-18). The GPU (`libvmaf_cuda`, GTX 1650 Ti) scores the same as the CPU but is no faster; libvmaf 3.2 on the CPU measures in ~40% less time than 3.0 (a 24-min SDR episode ~52.5 → ~37.7 min), the same scores. **The user's decision: `mkv-shrink.sh` measures with the system ffmpeg only**; the speed comes with Fedora's libvmaf (3.2.1 from Fedora 45). `lib/chunk-encode.sh` reads libvmaf 3.2's `cambi_eotf_pq` (HDR CAMBI), so `--hdr` works on Fedora 45. |
| Done | **`mkv-shrink.sh` searches down to CQ 4** (x265: CRF 6; was CQ 10 / CRF 12), 2026-12-18. A grainy dark shot in a Demon Slayer Blu-ray episode (S01E09, 2:31) failed the worst-2-seconds limit at CQ 10 (5.12 against 5) and so skipped the whole file; it passes at CQ 9 (4.51, ~58 Mb/s against the original's ~35). The user's decision: keep the limits, let such blocks take the bits, and let the file's total (`--min-saving`) decide. The floor is in the settings key, so earlier verdicts and block work are redone. |
| Done | **`mkv-shrink.sh` searches with a secant search** (`ce_search` in `lib/chunk-encode.sh`), 2026-12-19, the user's decision after the experiment in `docs/superpowers/plans/2026-12-19-search-speed-experiment.md`: on Demon Slayer S01E23 and 10 min of Blade Runner 2049 (4K HDR) it chose the same CQ as the steps-of-2 search on all 34 blocks in 19-25% less time; binary search was slower than both, and encoding on the GPU while the CPU measures saved little (1080p) or nothing (4K). `search=secant` is in the settings key, so earlier block work is redone. The log now gives the time left for each file's blocks. |
| In progress | `mkv-shrink.sh`: 1-minute blocks, the free-space check and `--hdr`/`--drop-dynamic` are done (2026-12-15), Dolby Vision / HDR10+ kept (2026-12-16, `docs/superpowers/plans/2026-12-16-mkv-shrink-dolby-vision.md`), but `--hdr` is **not calibrated**: its quality limits are the SDR ones until Task 7 of the live plan, `docs/superpowers/plans/2026-12-15-mkv-shrink-hdr.md`, is done on a real film and an HDR TV. That plan stays the live plan until then. |

### Files not covered above

| File | What it is | When to read it |
| --- | --- | --- |
| `converter_ps1_ps2.sh` | Converts PS1/PS2 games (`.zip`/`.7z`/`.rar`/`.iso`/`.cue`, searched recursively) to `.chd` beside the source, then deletes the archive and folders left empty. Takes a folder or one file. Messages in Portuguese. | Before you change it; its header comment is the spec. |
| `lib/open-folder.sh` | `open_folder DIR`: `open` on macOS, `xdg-open` (or `gio open`) on Linux, started detached. In an SSH session, with no X11/Wayland display, or with no opener installed, it only prints the path. It never fails the caller. | Before you add "open when done" to another script. |
| `lib/autorun/README.md` | usb-autorun design notes and tests. | Before you change `usb-autorun-installer.sh`. |
| `lib/font-fetcher/README.md` | fetch-fonts reference. | Before you change `fetch-fonts.py`. |
| `docs/superpowers/plans/2026-12-15-mkv-shrink-hdr.md` | Implementation plan for `mkv-shrink.sh --hdr`, the disk-space guard and 1-minute blocks (Tasks 1–6 done; Task 7, calibration on an HDR TV, pending). | Before working on `mkv-shrink.sh` or `lib/chunk-encode.sh`. |
| `docs/superpowers/plans/2026-12-16-mkv-shrink-dolby-vision.md` | Implementation plan for keeping Dolby Vision and HDR10+ in `mkv-shrink.sh --hdr` (built 2026-12-16; the user's check on the TV's own player open). | Before changing how `mkv-shrink.sh` handles Dolby Vision or HDR10+. |
| `docs/superpowers/plans/2026-12-17-gpu-vmaf-experiment.md` | The experiment on the Fedora PC (done 2026-12-18): mkv-shrink's measuring timed on the CPU, libvmaf (CUDA + zimg) and a nonfree ffmpeg built in `~/.local/opt/vmaf-gpu` (commits and flags in its Results), `libvmaf_cuda` compared with the CPU. Conclusion at the top of its Results. | Before changing how `mkv-shrink.sh` measures. |
| `docs/superpowers/plans/2026-12-19-search-speed-experiment.md` | The CQ search experiment (done 2026-12-19): steps of 2, binary and secant search replayed on real blocks, and GPU encode overlapped with CPU measuring; results and why the secant search was chosen. | Before changing how `ce_search` picks the next CQ. |
| `lib/tests/bench-search.sh` | Replays search strategies on real files (every try measured once and cached; `--cached` measures nothing), times the overlap, and `--replay` checks the secant search against an mkv-shrink work folder. | Before changing `ce_search`: replay a cached run with `--cached` to see what the change does to tries and chosen CQs. |
| `lib/tests/bench-measure.sh` | Times one mkv-shrink block's NVENC encode and its measuring, mode by mode (CPU, GPU, hybrid), on real media, and compares the score logs of two modes or builds as the script decides (`same` / `stricter` / `LOOSER`). | Before trusting a new ffmpeg or libvmaf build for measuring: `compare` it with the system's. |
| `docs/moonlight-sagemcom.md` | Step-by-step (in Portuguese) for the Sunshine → Moonlight link through the Sagemcom: why, the router settings done on 2026-12-21, host script, HTPC profile, tests, options weighed. | Before you change `sagemcom-host.sh` or the home streaming network. |
| `converted/` | Default output folder of `url-to-md.sh` when it runs from this folder (git-ignored). | Never; it is user output. |

### Key IDs

None: no Figma files or external IDs.

### Glossary

| Term | Meaning |
| --- | --- |
| venv | The shared Python virtualenv at `lib/python/.venv`, made by `bootstrap.sh`. |
| wrapper | A top-level `.sh` that only runs preflight and then a script in `lib/python/`. |
| preflight | `lib/preflight.sh`: lists every missing dependency at once, with the install command for the OS. |
| BD | Blu-ray disc (`bd-*` scripts). |
| CHD | MAME's compressed disc image format, used by emulators. |
| PQ | Perceptual Quantizer (SMPTE ST 2084), the HDR10 transfer curve: code values to light up to 10000 nits. |
| HDR10 | HDR video with PQ, BT.2020 colours and static metadata (mastering display, MaxCLL/MaxFALL). |
| HDR10+ / DV | HDR10+ and Dolby Vision: HDR10 plus per-scene (dynamic) metadata; DV may also have no HDR10 base (profile 5). |
| PU21 | Mantiuk & Azimi 2021 encoding of light to perceptually uniform values; lets VMAF, made for SDR, measure HDR. |
| CAMBI | Netflix's banding detector in libvmaf (0 = none, ~5 visible); `eotf=pq` makes it judge PQ video. |
| MaxCLL / MaxFALL | Brightest pixel / brightest frame average in a video, in nits (the "content light level"). |

### Working rules

- Add new user-facing messages in Portuguese, like the existing ones; code comments may be in English.
- When you change a command's behaviour, update its row in the Commands table in the same commit.
- Scripts must run on macOS's bash 3.2: no `mapfile`, no `${var,,}`, no empty arrays under `set -u`.
- Commit messages follow `feat(script): ...` / `fix(script): ...`.

### Known gotchas

- `url-to-md.sh` finds the folder to open from the Python script's final `Salvo: <path>` line on stdout. Keep progress output on stderr and keep that line's wording.
- `md-to-epub.sh` finds `lib/` from `dirname "$0"` without following symlinks, unlike the wrappers. A symlink to it from elsewhere breaks the font and `open-folder.sh` lookups.
- `mkv-shrink.sh --hdr` limits are on a PU21 scale: its VMAF loss numbers are not comparable with SDR VMAF numbers.
- `mkv-shrink.sh --hdr` keeps Dolby Vision and HDR10+ by default (since 2026-12-16; before, they were skipped or dropped). Dolby Vision from HDR10+ has the shot brightness (L1) but no trims (L2/L8). Profile 7 conversion is untested on a real disc (no fixture can make one). Linux PCs cannot output Dolby Vision over HDMI: Kodi or mpv there show the HDR10 base; the TV's own player (or a server like Jellyfin with the TV's app) shows Dolby Vision.
- `mkvmerge` remuxing a raw HEVC with `--timestamps` makes the track's default duration up from the rounded timestamps (42 ms for 23.976 fps, so `r_frame_rate` 500/21); `hdr_dynamic_inject` sets the original back with `mkvpropedit`.
- `mkvmerge -J` takes no `--` before the file name (it returns an error object instead).
- `mkv-shrink.sh` `.chunks` folders made with 3-minute blocks (before 2026-12-15) are rebuilt, not resumed: the settings key changed.
- libvmaf 3.2+ (Fedora 45 on) logs HDR CAMBI (`eotf=pq`) as `cambi_eotf_pq`; 3.0 logs `cambi`. `lib/chunk-encode.sh` `_ce_merge_cambi` takes either (since 2026-12-18). A copy of the scripts older than that fails every `--hdr` block on Fedora 45 ("scored N frames, expected N").
- **Upgrading Fedora** (a new release changes ffmpeg, libvmaf and the NVIDIA driver): first finish or delete the `.NAME.chunks` folders of files half analysed (the settings key holds no versions, so a resumed file would mix blocks measured by both); then run `bash lib/tests/test-hdr.sh` and `bash lib/tests/test-mkv-shrink.sh`. `t_sdr_baseline` fails if the new libvmaf or NVENC choose other CQs (`SDR_BASELINE_QS`); the `--hdr` tests catch renamed scores like the one above. To see a release's versions before upgrading: `dnf repoquery --disablerepo='*' --repofrompath=rN,https://dl.fedoraproject.org/pub/fedora/linux/releases/N/Everything/x86_64/os/ --setopt=rN.gpgcheck=0 libvmaf ffmpeg-free`.
- ffmpeg reads a Matroska image attachment (a poster) as a cover-picture video stream and, stream-copied, writes it back as a video track. `lib/chunk-encode.sh` `ce_covers` maps no source video and re-attaches covers with `-attach`.
- ffprobe's `csv` output of a stream with HDR side data adds fields (`181,`): read stream values as JSON.
- `converter_ps1_ps2.sh` has no row in the Commands table (stale; not fixed yet).
