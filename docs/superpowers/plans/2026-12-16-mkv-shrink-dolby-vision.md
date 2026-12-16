# mkv-shrink: keep Dolby Vision and HDR10+ — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

> **Status 2026-12-16: Tasks 1–5 done; Task 6 (the user's check on the TV's own player) open.** `dovi_tool` 2.3.4 and
> `hdr10plus_tool` 1.7.2 installed (built from their GitHub tags with cargo,
> into `~/.cargo/bin`; neither is on crates.io), with the user's go.

**Goal:** With `--hdr`, a Dolby Vision file whose base layer is HDR10 comes out as Dolby Vision profile 8.1 with its original metadata (RPU) kept, and an HDR10+ file keeps its HDR10+ metadata, instead of being skipped or (with `--drop-dynamic`) losing it. An HDR10+ file with no Dolby Vision also gets a Dolby Vision 8.1 RPU generated from its HDR10+ metadata. Players without either play the HDR10 base as before.

**Why:** decided with the user on 2026-12-16. Profile 8.1 carries HDR10 and Dolby Vision in one file, the RPU costs a few kB/s, and once dropped it cannot be got back. The user's LG C2 plays Dolby Vision (its own player); Kodi on Fedora plays the HDR10 base.

**Architecture:** the block analysis is untouched: blocks are encoded and measured on the HDR10 base exactly as today, so the settings key and existing block work stay valid. Dolby Vision is a step after the join: the RPU is extracted from the original once, injected into the joined video stream, and the file remuxed so the track carries the Dolby Vision configuration record. The result check then verifies the record and one RPU per frame.

**Tech Stack:** as the HDR plan, plus `dovi_tool` and `hdr10plus_tool` (quietvoid/dovi_tool, quietvoid/hdr10plus_tool; not on crates.io: `cargo install --locked --git https://github.com/quietvoid/dovi_tool --tag 2.3.4 dovi_tool`, same for `hdr10plus_tool --tag 1.7.2`; into `~/.cargo/bin`) and `mkvmerge`.

**Spec:** the decisions below; they came from the conversation of 2026-12-16.

## Decisions (the spec)

| # | Decision |
| --- | --- |
| V1 | With `--hdr`, Dolby Vision with an HDR10 base is **kept by default**: profile 8.1 as it is, profile 7 (dual-layer, UHD Blu-ray) converted to 8.1 (`dovi_tool -m 2`; the enhancement layer is lost, said in the log and tag). Profile 5 (no HDR10 base), 8.2 (SDR base) and 8.4 (HLG base) stay skipped. |
| V2 | `--drop-dynamic` keeps its meaning: drop all dynamic metadata (DV and HDR10+), encode plain HDR10. |
| V3 | `dovi_tool` is needed only by a file that keeps Dolby Vision. Missing → that file is skipped: "keeping Dolby Vision needs dovi_tool; --drop-dynamic drops it". Not a startup error. |
| V4 | Measuring and block work are unchanged and do not depend on keep/drop: the key stays as today, so a file's block work is reused whichever is chosen. |
| V5 | RPU extracted once per file into the chunk folder (`rpu.bin`, via `ce_commit`), so a resume does not redo it. Its frame count must equal the source's; mismatch → FAILED, original kept. |
| V6 | After the join: the joined video stream (Annex B) gets the RPU injected, then is remuxed with every other track of the joined file, the joined file's timestamps, track name and language, so nothing else changes. Done in `ce_dir` (analysis) or beside the file (fixed modes), within the space check: D4's need grows by twice the video bytes. |
| V7 | Result check, for a kept file: a DOVI configuration record with profile 8 and base-layer compatibility 1, and RPU count = frame count (counted with `dovi_tool` on the result). Still PQ + BT.2020 + mastering display, as HDR10. For a dropped file the check stays "no DOVI record". |
| V8 | The tag says what happened: `HDR10, Dolby Vision 8.1 kept`, `… 8.1 kept (from profile 7, enhancement layer dropped)`, or as today `HDR10, dropped dolbyvision`. |
| V9 | The RPU is not edited: no crop is made, so L5 (active area) stays right; L6 (MaxCLL/MaxFALL) stays the source's. |
| V10 | HDR10+ (decided 2026-12-16): with `--hdr`, its metadata is **kept**: extracted once (`hdr10plus_tool extract`, JSON, into the chunk folder like `rpu.bin`) and injected into the joined stream (`hdr10plus_tool inject`). Frame count checked as V5. Needs `hdr10plus_tool` (missing → skip, as V3). |
| V11 | An HDR10+ file **without** Dolby Vision also gets a DV 8.1 RPU generated from that JSON (`dovi_tool generate --hdr10plus-json`, with the source's mastering display and MaxCLL/MaxFALL as L6), injected next to the HDR10+. The tag says `Dolby Vision 8.1 from HDR10+`. It has the shot brightness (L1) but no trims (L2/L8): a real DV grade has those, HDR10+ does not. |
| V12 | A file with both keeps both as they are; nothing is generated. DV to HDR10+ and HDR10 to DV are not done. |
| V13 | Remux (from the probe): `mkvmerge --timestamps` with `mkvextract timestamps_v2` keeps every timestamp exact, but makes the track's default duration up from the rounded ms (42 ms for 23.976 fps: `r_frame_rate` 500/21, a wrong refresh rate for Kodi's switching, and duplicate-timestamp warnings when decoding). The joined file's default duration is set back on the track with `mkvpropedit` (with the HDR10 values, which `mkvmerge` does not carry from a raw stream either). The check compares the default duration and the first packets' timestamps with the joined file. |

## Tasks

### Task 1: Install and probe (with the user's go)

- [x] `dovi_tool` 2.3.4 and `hdr10plus_tool` 1.7.2 built from their GitHub tags (not on crates.io).
- *Results on the 30-min cut (2026-12-16):* extract from stdin works, 14 s, 43157 RPUs (= frames), profile 8, CM v4.0, 317 shots, 6.9 MB. Encode's HEVC out 2 s, inject 7 s, timestamps 2 s, remux 21 s. `mkvmerge` writes the DOVI record itself (profile 8, level 6, compat 1, RPU + BL, no EL); all tracks, poster, chapters and tags kept; the RPU read back from the result is byte-identical to the source's; 43157 frames. Not carried: the track's HDR10 values and its default duration (V13), fixed with `mkvpropedit`.
- [x] On the 30-min cut: `ffmpeg -i CUT -map 0:v:0 -c copy -bsf:v hevc_mp4toannexb -f hevc - | dovi_tool extract-rpu - -o rpu.bin`; `dovi_tool info -s -i rpu.bin`: profile, frame count (expect 43157), whether stdin input works.
- [x] Inject into the finished HDR10 encode (`Filmes/teste/BR2049-30min.mkv`, same frames): extract its HEVC, `dovi_tool inject-rpu`, remux with `mkvmerge` using `mkvextract timestamps_v2` timestamps. Check ffprobe shows `DOVI configuration record` (profile 8, compat 1) and RPU side data on frames; `dovi_tool info` on the result counts 43157.
- [x] Note whether `mkvmerge` writes the DOVI record by itself from the RPUs (expected, mkvtoolnix ≥ 65), or it needs to be set.
- [x] That injected file is the real-film result for Task 6 (no 5.5 h re-encode: the blocks would be the same, V4).

### Task 2: Fixture

- [x] `fx_dv81 DIR`: the `hdr10` fixture plus an RPU made with `dovi_tool generate` (profile 8.1, one per frame, a few L1 shot values), injected and remuxed. Cached like the others.
- [x] `fx_dv81` that fails when `dovi_tool` is missing, and tests that need it are skipped with a note, not failed.

- [x] `fx_hdr10plus DIR`: the `hdr10` fixture encoded with x265 `--dhdr10-info` (a small HDR10+ JSON), cached; and `fx_dv_hdr10plus` with both.

### Task 3: `lib/hdr.sh` helpers (tests in `test-hdr.sh`)

- [x] `hdr_dv_info SRC`: profile, compatibility id (from the existing probe), and whether it can be kept (V1).
- [x] `hdr_dv_extract SRC OUT [CONVERT]` (with `-m 2` for profile 7), `hdr_dv_count RPU`, `hdr_dv_inject MKV RPU OUT` (extract, inject, remux keeping the rest, V6, V13).
- [x] `hdr_hdr10plus_extract SRC JSON`, its frame count, `hdr_dv_from_hdr10plus JSON STATIC OUT` (V11); the inject step takes an RPU, a JSON, or both.

### Task 4: `mkv-shrink.sh` wiring

- [x] Skip table: DV 8.1/7 with `--hdr` and without `--drop-dynamic` → keep (needs `dovi_tool`, V3); HDR10+ without `--drop-dynamic` → skipped as today.
- [x] RPU extract into the chunk folder before the blocks (V5); fixed modes: beside the temp file.
- [x] After the join (analysis) or the encode (fixed): inject, replacing TMP (V6). Space: D4 need + 2 × video bytes.
- [x] Tag (V8), result check (V7), help text.

### Task 5: Tests (`test-mkv-shrink.sh`)

- [x] `t_dv_kept`: DOVI record profile 8 compat 1, RPU count = frames, HDR10 metadata, tag.
- [x] `t_dv_drop`: `--drop-dynamic` still gives plain HDR10 and no record.
- [x] `t_dv_no_tool`: PATH without `dovi_tool` → skipped with the message, original untouched.
- [x] `t_dv_reuses_drop_work`: block work from a drop run (kept by a failed check), reused by a keep run: no block encoded again (V4).
- [x] Also: `t_dv_fixed` (`--crf`), `t_dv_no_tool`; and in `test-hdr.sh` the inject keeps every audio and subtitle packet (streamhash) and track names/languages, the 2026-12-14 interleaving bug's area. On the real film the remux keeps audio and subtitles within 0.27 s of the video and byte-identical.
- *Not covered:* profile 7 to 8.1 end to end (dovi_tool cannot generate a profile 7 fixture; the conversion is dovi_tool's mode 2, tested on 8.1 input only).
- [x] `t_hdr10plus_kept`: HDR10+ metadata in the result (frame count), a generated DV 8.1 record, tag `from HDR10+`.
- [x] `t_dv_and_hdr10plus`: both kept, nothing generated.
- [x] SDR baseline and HDR10 results unchanged.

### Task 6: Real film, with the user

- [ ] Task 1's injected film onto the flash drive; the user plays it on the C2's own player (Kodi on Fedora shows only HDR10): the C2 should offer its Dolby Vision picture modes.
- [ ] README (row, Needs: `dovi_tool` for DV, gotchas: profile 7 loses its enhancement layer; HDR10+ still dropped), status snapshot.

## Not in this plan

- Profile 7 with its full enhancement layer: not possible with a re-encoded base.
- Dolby Vision from scratch (generating an RPU for an HDR10-only source): no.
