# mkv-shrink: `--hdr` mode, disk-space guard, 1-minute blocks — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

> **Status 2026-12-15: Tasks 1–6 done on the Linux PC; Task 7 (calibration) open.**
>
> **Run this on the Linux PC with the NVIDIA GPU.** The plan was written on a
> MacBook that cannot run `mkv-shrink.sh` (no NVENC, Linux-only tools such as
> `df --output`, `stat -c`, `nproc`). Nothing here has been run yet.

**Goal:** Let `mkv-shrink.sh` shrink HDR10 video (4K UHD remuxes included) under the same measured-quality logic it uses for SDR, refuse to start a file when the disk cannot hold the work, default to ~1-minute blocks, and keep its block work safe across a power cut.

**Architecture:** HDR handling lives in a new sourced library `lib/hdr.sh` (detection, static metadata, encoder and mkvpropedit arguments, the PU21 measuring filter). `lib/chunk-encode.sh` gains two caller-set knobs for scoring (a prep filter and a separate PQ-aware CAMBI pass) whose defaults reproduce today's commands exactly, so `bd-encode.sh` and SDR files are unaffected. `mkv-shrink.sh` wires it together per file and checks the HDR metadata in the result before replacing the original.

**Tech Stack:** bash 4+, ffmpeg with `hevc_nvenc`, `libx265`, `libvmaf` (VMAF + CAMBI), `ffprobe`, `jq`, `mkvpropedit` (mkvtoolnix), GNU coreutils `df`.

**Spec:** No separate spec file. The decisions below came from the conversation of 2026-12-15 and are the spec; when this plan and the code disagree after implementation, the code and README win.

## Decisions (the spec)

| # | Decision |
| --- | --- |
| D1 | Default `BLOCK_SECONDS` goes from 180 to **60** (blocks of 30–90 s, ending on a shot cut). `bd-encode.sh` keeps its own value. |
| D2 | Disk guard, per file, before any work: free bytes in the file's folder (where `.NAME.chunks/` and `NAME.shrink-tmp.mkv` go) must be ≥ the need below. Short → the file is counted **FAILED**, untouched, no chunk folder made; the run goes on to the next file. |
| D3 | Need, analysis mode: `src_size × 2 × (100 − MIN_SAVING) / 100 + MARGIN − bytes already in the file's chunk folder`. Fixed modes (`--crf`, `--kbps`): `src_size + MARGIN`. `MARGIN` = 2 GiB, overridable by env `MKV_SHRINK_SPACE_MARGIN` (bytes). |
| D4 | Second check right before the join: free ≥ `sum of chosen block bytes + (src_size − original video bytes) + MARGIN`, original video bytes = `vbps × dur / 8`, or 0 when `vbps` is unknown. Short → FAILED, chunk work kept so a rerun resumes. |
| D5 | HDR is detected on **every** file. Without `--hdr`, any HDR file is skipped (today an HDR H.264 would be encoded with SDR metrics and lose its metadata). |
| D6 | `--hdr` handles **HDR10 (PQ)** only, from any codec but AV1 — HEVC sources are allowed when HDR10 (UHD discs are HEVC). SDR HEVC stays skipped. HLG is skipped. |
| D7 | Dolby Vision and HDR10+ are skipped unless `--drop-dynamic` (needs `--hdr`): then the HDR10 base layer is encoded and the dynamic metadata is dropped, said in the log and the tag. Re-injecting RPU/HDR10+ is a later plan. |
| D8 | HDR measuring: both sides go through PQ → linear nits (clamped to 0.005–`HDR_PEAK`) → **PU21** (`banding_glare` parameters) → 10-bit full-scale code `round(1023 × PU21(L) / PU21(HDR_PEAK))`, chroma set to 512, then libvmaf. `HDR_PEAK` = 1000 nits, a constant. |
| D9 | HDR banding: CAMBI runs in a second libvmaf on the untouched 10-bit PQ frames with CAMBI's PQ EOTF option (name confirmed in Task 1). If this ffmpeg's libvmaf has no such option, `--hdr` refuses to start. |
| D10 | HDR quality limits start equal to the SDR defaults; Task 7 (manual, on a real film and an HDR TV) decides whether `--hdr` needs its own defaults. |
| D11 | HDR10 static metadata (primaries BT.2020, PQ, matrix BT.2020nc, limited range, mastering display, MaxCLL/MaxFALL) is written by the encoder where it can (x265 `hdr10` params; NVENC colour VUI) **and** on the Matroska track with `mkvpropedit`, which becomes required for `--hdr`. A source without mastering/CLL data is still processed; only what exists is written. |
| D12 | The result check gains, for HDR: PQ transfer + BT.2020 primaries on the output stream, and mastering display data present when the source had it. |
| D13 | A file that already carries the `MKV_SHRINK` tag but still has a `.NAME.chunks/` folder (power lost between the final `mv` and the cleanup) gets that folder removed when it is skipped; `-n` only says it would. |
| D14 | Every file in the chunk folder that a resume trusts (`frames`, `cuts`, `plan`, `b<I>.self.json`, `b<I>.q<Q>.mkc`, `b<I>.q<Q>.res`, `b<I>.done`) is written to a `.tmp` name, flushed to disk with `sync -- FILE`, then renamed. Today `.res` and `.done` are written in place, and nothing is flushed, so after a power cut a renamed block could hold lost data: the final check would then fail and throw away the file's whole block work, or a failing join would fail again on every rerun. |

## Global Constraints

- Linux only (Fedora). bash 4+ features (`mapfile`, arrays under `set -u`) are fine here, like the rest of `mkv-shrink.sh`. The README's "bash 3.2" working rule does not apply to this script (README contradiction, flagged, not fixed).
- `mkv-shrink.sh` log messages stay in **English**, matching the script (README rule says Portuguese: flagged, not fixed).
- With `lib/chunk-encode.sh` knobs unset, every ffmpeg command it runs must be byte-for-byte what it runs today (`bd-encode.sh` depends on it).
- Same file + options + ffmpeg + GPU → same result (determinism). Anything that changes results goes into `SETTINGS` so old chunk work is not reused.
- The original is replaced only after every check passes (one `mv`); any failure keeps it.
- Every behaviour change updates the `mkv-shrink.sh` row of the README Commands table and the `--help` text in the same commit.
- Commits: `feat(mkv-shrink): ...` / `test(mkv-shrink): ...`, ending with the Co-Authored-By trailer the session gives.

## Review Focus

1. **SDR files and `bd-encode.sh` behave exactly as before** → Task 1 records a baseline CQ list for the SDR fixture; Tasks 4 and 5 assert it is unchanged.
2. **HDR10 with no mastering/CLL metadata** (common in web rips) → processed, colour tags written, no bogus mastering values → test in Task 5.
3. **HDR video in a non-HEVC codec, run without `--hdr`** → skipped and untouched (today it would be ruined) → test in Task 5.
4. **Dolby Vision / HDR10+ without `--drop-dynamic`** → skipped, untouched → unit test of `hdr_kind` in Task 3 (no DV/HDR10+ video fixture can be made with ffmpeg alone); the skip branch in Task 5 is one `case` on that result.
5. **Not enough disk** → FAILED, original byte-identical, no `.chunks` folder left, the next file still processed → test in Task 2.

## Files

| File | Change | Responsibility |
| --- | --- | --- |
| `mkv-shrink.sh` | Modify | Options `--hdr`, `--drop-dynamic`; default blocks 60 s; disk guard; per-file encoder settings; HDR skip rules, metadata write, result check, tag |
| `lib/chunk-encode.sh` | Modify | `ce_dir_for`; scoring knobs `CE_SCORE_PREP`, `CE_CAMBI_EOTF` (defaults = today); `ce_commit` (flush, then rename) for every work file |
| `lib/hdr.sh` | Create | Pure HDR helpers (detection, metadata, arguments, PU21 filter) |
| `lib/tests/assert.sh` | Create | Minimal assertion helpers |
| `lib/tests/fixtures.sh` | Create | Builds the synthetic test videos |
| `lib/tests/data/*.json` | Create | Hand-written ffprobe JSON for DV / HDR10+ / HDR10 detection |
| `lib/tests/test-hdr.sh` | Create | Unit tests for `lib/hdr.sh` |
| `lib/tests/test-mkv-shrink.sh` | Create | Integration tests (runs the script on fixtures) |
| `README.md` | Modify | Commands row, Tests section, Layout, status snapshot |

---

### Task 1: Probe the PC, test harness, fixtures, SDR baseline

**Files:**
- Create: `lib/tests/assert.sh`, `lib/tests/fixtures.sh`, `lib/tests/test-mkv-shrink.sh`
- Modify: this plan's "Probe results" section (bottom), `README.md` (Tests section, Layout)

**Interfaces:**
- Produces (`assert.sh`): `assert_eq EXPECTED ACTUAL MSG`, `assert_near EXPECTED ACTUAL TOL MSG`, `assert_ok MSG CMD...`, `assert_fail MSG CMD...`, `assert_contains HAYSTACK NEEDLE MSG`, `t_done` (prints `N passed, M failed`, exits 1 if any failed).
- Produces (`fixtures.sh`), each writes into DIR and prints the path:
  - `fx_sdr DIR` → `sdr.mkv`: `testsrc2` 640x360, 24 fps, 20 s, libx264 `-crf 4`, plus a 48 kHz `sine` AAC track.
  - `fx_hdr10 DIR [nomaster]` → `hdr10.mkv` (or `hdr10-nomaster.mkv`): `testsrc2` 1280x720, 24 fps, 10 s, libx265 `yuv420p10le -crf 4`, `-color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc`, x265 params `hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400` (without `master-display`/`max-cll` for `nomaster`); same AAC track.
  - `fx_hdr_ffv1 DIR` → `hdr-ffv1.mkv`: 2 s of `testsrc2` 320x180, `-c:v ffv1 -pix_fmt yuv420p10le` with the same three colour flags (an HDR file that is not HEVC).
- Produces (`test-mkv-shrink.sh`): runs each `t_*` function in a fresh `mktemp -d` work folder, copies fixtures from a cache folder `${XDG_CACHE_HOME:-~/.cache}/mkv-shrink-tests` (built once), calls `mkv-shrink.sh` with `--block-seconds 5`.

- [x] **Step 1: Probe the environment and record the answers** in "Probe results" at the bottom of this plan:
  - `ffmpeg -version | head -1`, `nvidia-smi --query-gpu=name,driver_version --format=csv,noheader`, `mkvpropedit --version`.
  - CAMBI PQ option: run `ffmpeg -h filter=libvmaf` and libvmaf's CAMBI docs for the installed version; then confirm by running a 1-frame `libvmaf=feature=name=cambi\\:eotf=pq` (try `eotf=pq`, then any other spelling the docs give). Record the working spelling, or "none" (then `--hdr` will refuse to start, per D9).
  - `mkvpropedit -l | grep -iE 'colour|chromaticity|white|luminance|light'`: record the exact property names for primaries, transfer, matrix, range, the 8 chromaticity coordinates, max/min luminance, max content light, max frame light.
  - Whether hevc_nvenc writes mastering SEI: encode 1 s of `fx_hdr10` with `hevc_nvenc` and check `ffprobe -show_frames -read_intervals %+#1` for "Mastering display metadata". Record yes/no (informational; D11 writes it with mkvpropedit either way).
- [x] **Step 2: Write `assert.sh` and `fixtures.sh`** with the interfaces above.
- [x] **Step 3: Write `test-mkv-shrink.sh` with one test** `t_sdr_baseline`: runs `mkv-shrink.sh --block-seconds 5 sdr.mkv`, reads the `MKV_SHRINK` tag, extracts the text after `CQ per block: ` up to `;`, prints it.
- [x] **Step 4: Run it on the current code** — `bash lib/tests/test-mkv-shrink.sh` — and paste the printed CQ list into the test as `SDR_BASELINE_QS="..."`; change the test to `assert_eq "$SDR_BASELINE_QS" "$qs" "SDR CQs unchanged"`. Expected now: PASS.
- [x] **Step 5: README** — Tests section gets the two new commands (`bash lib/tests/test-hdr.sh`, `bash lib/tests/test-mkv-shrink.sh`, Linux + NVIDIA only, first run builds fixtures); Layout gets `lib/hdr.sh` and `lib/tests/`.
- [x] **Step 6: Commit** `test(mkv-shrink): fixtures and SDR baseline`

### Task 2: 1-minute blocks and the disk-space guard

**Files:**
- Modify: `mkv-shrink.sh` (defaults, `usage`, `process`, `analyse`), `lib/chunk-encode.sh` (`ce_open`), `README.md`, `lib/tests/test-mkv-shrink.sh`

**Interfaces:**
- Produces (`lib/chunk-encode.sh`): `ce_dir_for SRC [PARENT]` → prints the chunk folder path `ce_open` uses (`${PARENT:-dirname SRC}/.${base%.*}.chunks`); `ce_open` calls it.
- Produces (`mkv-shrink.sh`): `SPACE_MARGIN` (bytes, D3), `free_bytes DIR` → integer from `df -B1 --output=avail -- DIR | tail -n 1`; `space_ok NEED DIR WHAT` → 0 if enough, else logs `  FAILED: not enough free space in DIR for WHAT: needs X, has Y; original kept` (sizes via `human`) and returns 1.

- [x] **Step 1: Write the failing tests**
  - `t_default_blocks`: `mkv-shrink.sh -n sdr.mkv` (no `--block-seconds`) on a 20 s fixture → log contains `blocks of ~60 s`.
  - `t_no_space`: `MKV_SHRINK_SPACE_MARGIN=$((1 << 60)) mkv-shrink.sh --block-seconds 5 sdr.mkv` → exit status 1; `md5sum` unchanged; log contains `not enough free space`; no `.sdr.chunks` folder; and with two files given (`sdr.mkv` and a copy `sdr2.mkv`) both are reported FAILED (the run goes on after the first).
- [x] **Step 2: Run** `bash lib/tests/test-mkv-shrink.sh` → both FAIL (`~180 s`; file gets encoded).
- [x] **Step 3: Implement**: `BLOCK_SECONDS=60`; `ce_dir_for`; `free_bytes`, `space_ok`; in `process`, after the skip checks and before `analyse`/the fixed encode, the D3 check (skipped under `-n`; under `-n` log `  would need X free, has Y` instead); in `analyse`, the D4 check right before `ce_join` (return 1, chunk work kept). Update `--help` (block default, a line on the space check and `MKV_SHRINK_SPACE_MARGIN`) and the README row ("blocks of ~1 min", the space check).
- [x] **Step 4: Run** the test file → all PASS, `t_sdr_baseline` included (it passes `--block-seconds 5`, so D1 does not move it).
- [x] **Step 5: Commit** `feat(mkv-shrink): 1-minute blocks, check free space before each file`

### Task 3: `lib/hdr.sh` — detection and metadata helpers

**Files:**
- Create: `lib/hdr.sh`, `lib/tests/test-hdr.sh`, `lib/tests/data/{vjson-hdr10,vjson-dv,vjson-hlg,vjson-sdr,frames-hdr10,frames-hdr10plus,frames-none}.json`

**Interfaces:**
- Produces (all read JSON strings, print to stdout, no side effects):
  - `hdr_kind VJSON FRAMES_JSON` → `sdr` | `hdr10` | `hlg` | `hdr10plus` | `dolbyvision`. VJSON = one ffprobe stream object; FRAMES_JSON = `ffprobe -select_streams v:0 -read_intervals %+#5 -show_frames -show_entries frame=side_data_list -of json`. Priority: `dolbyvision` (stream `side_data_list` has `side_data_type == "DOVI configuration record"`) > `hdr10plus` (any frame side data type containing `SMPTE2094-40`) > `hlg` (`color_transfer == "arib-std-b67"`) > `hdr10` (`color_transfer == "smpte2084"`) > `sdr`.
  - `hdr_probe_frames SRC` → the FRAMES_JSON above.
  - `hdr_static VJSON FRAMES_JSON` → `{"master": {"rx","ry","gx","gy","bx","by","wx","wy","lmax","lmin"} | null, "cll": {"max_content","max_average"} | null}`; chromaticities as decimals 0–1, luminances in nits; taken from the first frame's side data, else the stream's `side_data_list`.
  - `hdr_x265_params STATIC_JSON` → `hdr10=1:hdr10-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:range=limited` + `:master-display=G(gx,gy)B(bx,by)R(rx,ry)WP(wx,wy)L(lmax,lmin)` (chromaticity × 50000, luminance × 10000, rounded) when master is set + `:max-cll=C,A` when cll is set.
  - `hdr_mkvpropedit_args STATIC_JSON` → one argument per line, starting `--edit` `track:v1`, then `--set` `NAME=VALUE` pairs with the property names recorded in Task 1: primaries 9, transfer 16, matrix 9, range 1 (broadcast), then mastering and CLL values when present.
  - `HDR_NVENC_ARGS` (array): `-color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -color_range tv`.

- [x] **Step 1: Write the JSON fixtures.** Mastering side data object, used by `vjson-hdr10`/`frames-hdr10`: `{"side_data_type":"Mastering display metadata","red_x":"34000/50000","red_y":"16000/50000","green_x":"13250/50000","green_y":"34500/50000","blue_x":"7500/50000","blue_y":"3000/50000","white_point_x":"15635/50000","white_point_y":"16450/50000","min_luminance":"50/10000","max_luminance":"10000000/10000"}`; CLL: `{"side_data_type":"Content light level metadata","max_content":1000,"max_average":400}`. `vjson-dv` adds `{"side_data_type":"DOVI configuration record","dv_profile":7}` to an hdr10 stream; `frames-hdr10plus` has a frame with `{"side_data_type":"HDR Dynamic Metadata SMPTE2094-40 (HDR10+)"}`.
- [x] **Step 2: Write the failing tests** in `test-hdr.sh` (sources `lib/hdr.sh` and `assert.sh`):
  - `hdr_kind`: sdr→`sdr`, hdr10→`hdr10`, hlg→`hlg`, dv (with hdr10plus frames too)→`dolbyvision`, hdr10 + hdr10plus frames→`hdr10plus`.
  - `hdr_static` on hdr10: `.master.rx` = 0.68, `.master.lmax` = 1000, `.master.lmin` = 0.005, `.cll.max_content` = 1000; with `frames-none` and a stream lacking side data → `{"master":null,"cll":null}`.
  - `hdr_x265_params` on that → contains `master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50)` and `max-cll=1000,400`; on the null one → contains neither.
  - `hdr_mkvpropedit_args` on hdr10 → contains `--edit`, `track:v1`, the transfer property `=16`, and the max-content-light property `=1000`.
- [x] **Step 3: Run** `bash lib/tests/test-hdr.sh` → FAIL (`lib/hdr.sh` missing).
- [x] **Step 4: Implement `lib/hdr.sh`** with jq for parsing; fractions `"a/b"` evaluated in jq.
- [x] **Step 5: Run** → PASS.
- [x] **Step 6: Commit** `feat(mkv-shrink): HDR detection and metadata helpers`

### Task 4: PU21 measuring and PQ CAMBI in the block scorer

**Files:**
- Modify: `lib/hdr.sh`, `lib/chunk-encode.sh` (`ce_score`, header comment), `lib/tests/test-hdr.sh`

**Interfaces:**
- Consumes: Task 1's recorded CAMBI option spelling.
- Produces (`lib/hdr.sh`): `HDR_PEAK=1000`; `hdr_pu21_prep` → the filter chain string `format=yuv420p10le,lutyuv=y='EXPR':u=512:v=512` (D8); `hdr_cambi_supported` → 0 if this ffmpeg's libvmaf takes the PQ option.
- Produces (`lib/chunk-encode.sh`, caller-set, documented in the header's "caller provides" list):
  - `CE_SCORE_PREP` — filter applied to each side before libvmaf; default `format=yuv420p` (today's value).
  - `CE_CAMBI_EOTF` — empty (default): CAMBI as today, inside the one libvmaf. `pq`: the VMAF libvmaf runs without the cambi feature on the prepped frames, and a second libvmaf in the same graph (inputs `split` before prep, `format=yuv420p10le`) runs `feature=name=cambi:<option>=pq`; its log is merged so the result JSON has `.pooled_metrics.cambi` and per-frame `.frames[].metrics.cambi` exactly where `ce_try` reads them today.

The LUT, per 10-bit input code `val` (limited range):

```
E  = clip((val - 64) / 876, 0, 1)
L  = 10000 * (max(E^(1/m2) - c1, 0) / (c2 - c3 * E^(1/m2)))^(1/m1)        # PQ EOTF, nits
     m1 = 0.1593017578125  m2 = 78.84375  c1 = 0.8359375  c2 = 18.8515625  c3 = 18.6875
L  = clip(L, 0.005, HDR_PEAK)
PU = p7 * (((p1 + p2 * L^p4) / (1 + p3 * L^p4))^p5 - p6)                  # PU21, banding_glare
     p = [0.353487901, 0.3734658629, 8.277049286e-05, 0.9062562627,
          0.09150303166, 0.9099517204, 596.3148142]
out = clip(round(1023 * PU / PU(HDR_PEAK)), 0, 1023)
```

Before using the `p` values, check them against `pu21_encoder` in https://github.com/gfxdisp/pu21 (type `banding_glare`) and note the commit in a comment. Sanity anchors: PU(100) ≈ 256.4, PU(1000) ≈ 420.1, PU(10000) ≈ 595.5.

- [x] **Step 1: Write the failing tests** in `test-hdr.sh`, feeding one flat 10-bit frame through the chain (`nullsrc=s=16x16,format=yuv420p10le,geq=lum=CODE:cb=512:cr=512,<prep>`, `-f rawvideo`, read the first luma sample with `od -An -tu2 -N2`):
  - code 64 → 0; code 509 (≈100 nits) → 620–630; code 723 (≈1000 nits) → 1023; code 940 → 1023; codes 100, 300, 500, 700 strictly increasing.
- [x] **Step 2: Run** → FAIL (no `hdr_pu21_prep`).
- [x] **Step 3: Implement** `hdr_pu21_prep` (build the expression with `printf` from the constants; single-quote it inside the graph so its commas survive) and `hdr_cambi_supported`; add the two knobs to `ce_score`. With both knobs at their defaults, the ffmpeg argument list must equal today's.
- [x] **Step 4: Run** `bash lib/tests/test-hdr.sh` and `bash lib/tests/test-mkv-shrink.sh` → PASS, `t_sdr_baseline` unchanged. That baseline runs `ce_score` with the knobs unset, the same path `bd-encode.sh` takes, so it also guards `bd-encode.sh` (which needs a disc in the drive to run end to end).
- [x] **Step 5: Commit** `feat(mkv-shrink): PU21 and PQ-CAMBI scoring for HDR in chunk-encode`

### Task 5: Wire `--hdr` into `mkv-shrink.sh`

**Files:**
- Modify: `mkv-shrink.sh`, `README.md`, `lib/tests/test-mkv-shrink.sh`

**Interfaces:**
- Consumes: everything from Tasks 2–4.
- Produces:
  - Options `--hdr`, `--drop-dynamic` (dies `--drop-dynamic needs --hdr` without it). With `--hdr`, startup dies when `mkvpropedit` is missing or `hdr_cambi_supported` fails, naming what is missing.
  - `set_encoder KIND` (`sdr` | `hdr10`; also needs `STATIC_JSON` set): sets `CE_ENC_OPTS`, `CE_SCORE_PREP`, `CE_CAMBI_EOTF` and `SETTINGS` for the file. HDR: NVENC gets `HDR_NVENC_ARGS`; x265's `-x265-params` gets `hdr_x265_params` appended after today's params; `SETTINGS` gains `hdr10 peak=$HDR_PEAK pu21 cambi=pq`. SDR: exactly today's values.
  - Skip rules in `process`, replacing the `hevc|av1` case (D5–D7):

    | Source | no `--hdr` | `--hdr` | `--hdr --drop-dynamic` |
    | --- | --- | --- | --- |
    | SDR, HEVC or AV1 | skip (as today) | skip | skip |
    | SDR, other | encode | encode | encode |
    | HDR10, AV1 | skip `HDR video (hdr10); --hdr handles it` | skip (AV1) | skip (AV1) |
    | HDR10, other codec | skip, same message | encode HDR | encode HDR |
    | HLG | skip | skip `HLG is not supported` | skip |
    | DV / HDR10+ | skip | skip `Dolby Vision / HDR10+; --drop-dynamic keeps the HDR10 base` | encode HDR, log `dropping KIND dynamic metadata` |

  - After the join or the fixed encode, and after the track-statistics `mkvpropedit`: `mkvpropedit "$TMP" $(hdr_mkvpropedit_args)` for HDR files.
  - Result check (D12): output stream `color_transfer == smpte2084`, `color_primaries == bt2020`, and a "Mastering display metadata" in its stream side data when `STATIC_JSON.master` is set. Failure message `HDR metadata missing in the encode`.
  - Tag: `ENC_TITLE` part becomes e.g. `NVENC (GPU), HDR10` and gains `, dropped dolbyvision` when D7 applied.

- [x] **Step 1: Write the failing tests**
  - `t_hdr10`: `--hdr --block-seconds 5 hdr10.mkv` → exit 0; output codec hevc; `color_transfer` smpte2084; stream side data has mastering display with `max_luminance` 10000000/10000; tag contains `HDR10`; audio track count 1.
  - `t_hdr10_nomaster`: same on `hdr10-nomaster.mkv` → exit 0, colour tags present, no mastering side data.
  - `t_hdr_without_flag`: `hdr10.mkv` and `hdr-ffv1.mkv` without `--hdr` → both skipped (`HDR video`), md5 unchanged.
  - `t_hdr_ffv1`: `--hdr hdr-ffv1.mkv` → encoded (non-HEVC HDR source is taken).
  - `t_drop_dynamic_needs_hdr`: `--drop-dynamic` alone → exit non-zero, message `--drop-dynamic needs --hdr`.
  - `t_sdr_baseline` stays.
- [x] **Step 2: Run** → the new tests FAIL.
- [x] **Step 3: Implement** per the interfaces; update `--help` (`--hdr`, `--drop-dynamic`, the HDR skip rules, mkvpropedit needed for `--hdr`) and the README row (HDR10 support, the skip rules, Needs column `mkvtoolnix` required with `--hdr`).
- [x] **Step 4: README beyond the row**: status snapshot says `--hdr` is done but **not calibrated** (Task 7 pending) and this plan stays the live plan until then; Known gotchas get: HDR limits are on a PU21 scale, not comparable with SDR VMAF numbers; DV/HDR10+ are dropped only with `--drop-dynamic`; `.chunks` folders made with 3-minute blocks are rebuilt, not resumed (the settings key changed). Glossary gets PQ, HDR10, HDR10+, DV, PU21, CAMBI, MaxCLL/MaxFALL.
- [x] **Step 5: Run** both test files → all PASS.
- [x] **Step 6: Commit** `feat(mkv-shrink): --hdr mode for HDR10, --drop-dynamic`

### Task 6: Survive power loss: flushed block work, orphan chunk folders

**Files:**
- Modify: `lib/chunk-encode.sh` (`ce_scan`, `ce_plan`, `ce_score`, `ce_encode`, `ce_try`, `ce_search`), `mkv-shrink.sh` (`process`, the done-tag skip), `README.md`, `lib/tests/test-mkv-shrink.sh`

**Interfaces:**
- Consumes: `ce_dir_for SRC [PARENT]` (Task 2).
- Produces (`lib/chunk-encode.sh`): `ce_commit TMP FINAL` → `sync -- TMP && mv -- TMP FINAL`; returns non-zero (and leaves FINAL untouched) if either fails. Every write listed in D14 goes through it; `.res` and `.done` are first written to `.tmp` names.

- [x] **Step 1: Write the failing tests**
  - `t_orphan_chunks`: shrink `sdr.mkv` (`--block-seconds 5`); then `mkdir .sdr.chunks && touch .sdr.chunks/b0.q20.mkc`; run again → exit 0, log contains `skip: done already` and `removing leftover block work`, `.sdr.chunks` gone. Same setup with `-n` → folder still there, log contains `would remove leftover block work`.
  - `t_resume`: start `mkv-shrink.sh --block-seconds 5 sdr.mkv` in the background; once `.sdr.chunks/b0.done` exists, send it SIGINT and wait; assert the original md5 is unchanged and `.sdr.chunks/b0.done` is still there; run again to the end → log contains `resuming earlier work`, and the tag's CQ list equals `SDR_BASELINE_QS`. (Resume had no test before; this pins it.)
- [x] **Step 2: Run** → `t_orphan_chunks` FAILS (folder left behind); `t_resume` should already PASS (it guards the refactor in Step 3).
- [x] **Step 3: Implement** D13 in the done-tag skip of `process` (`rm -rf` the folder from `ce_dir_for`, only when it exists, only without `-n`), and D14 with `ce_commit`.
- [x] **Step 4: Check the flushes happen**, if `strace` is installed: `strace -f -e trace=fsync,fdatasync,syncfs -o /tmp/st.log mkv-shrink.sh --block-seconds 5 sdr.mkv` on a fresh copy → `/tmp/st.log` shows at least one flush per block encode. Without `strace`, say so in the task report; do not install it.
- [x] **Step 5: Run** both test files → all PASS, `t_sdr_baseline` unchanged (the bytes written do not change, only when they reach the disk).
- [x] **Step 6: README**: the mkv-shrink row says interrupted work survives a power cut, and a done file's leftover block folder is removed on the next run.
- [x] **Step 7: Commit** `fix(mkv-shrink): flush block work before trusting it, clean orphan chunk folders`

### Task 7: Calibrate on a real film (manual, with the user)

Not for a subagent: needs a person watching an HDR TV.

- [ ] **Step 1:** Pick one HDR10 UHD remux (dark scenes and sky gradients) and one SDR 1080p Blu-ray remux. Run each with defaults and `--measure-every 3`, on a **copy**. Record time, size before/after, the CQ list from the tag.
  - *2026-12-16, first run:* Blade Runner 2049 (UHD, Dolby Vision 8.1, HDR10 base, MaxCLL 1000/400), first 30 min cut with mkvmerge (`Filmes/` holds the cut, `Filmes/teste/` the copy encoded), `--hdr --drop-dynamic`, defaults, NVENC on the GTX 1650 Ti: 31 blocks, 335 min (≈2 min a try: 27 s encode, ≈100 s 4K VMAF + CAMBI; the scan 10 min). Video 51.6 → ≈17.2 Mb/s (3.7 GB for 30 min). CQ per block: 21 29 25 23 29 31 28 24 21 27 26 23 22 19 25 23 24 26 25 25 25 27 23 24 24 25 26 19 23 23 23. The final check then failed on the poster attachment coming back as a video track (fixed in 9eb59c0); the block work went with it, and the rerun started 01:05.
  - Blocks closest to a limit (start, length, CQ, worst 2 s loss of 5, banding of 4): 7 (6:04, 60 s, CQ 28, 4.97, 2.7), 4 (2:53, 69 s, CQ 23, 4.86, 2.5), 5 (4:02, 63 s, CQ 29, 4.75, 2.4), 28 (26:25, 60 s, CQ 19, 4.74, 0.6), 17 (15:59, 55 s, CQ 24, 4.68, 0.8), 1 (0:00, 47 s, CQ 21, 4.52, 1.3); most banding: 15 (14:06, 3.4), 6 (5:05, 3.3). Average loss is at its limit (1.3–1.5) in almost every block, so loss, not banding, is what sets the size.
  - *Rerun (01:05–06:15, with the cover fix):* stopped by design at 06:15 (Ctrl-C equivalent) after 28 of 31 blocks; the CQ chosen for blocks 1–28 is identical to the first run (determinism on real footage), the original untouched, the block work kept in `Filmes/teste/.BR2049-30min.chunks/`. Rerunning the same command finishes the last 3 blocks and the join (≈35 min).
  - *Finished 2026-12-16 18:50* (resumed after a reboot, same ffmpeg and driver): 34 min for the last 3 blocks, the join and the check. 12.0 → 4.8 GB (video 3.7 GB, 17.2 Mb/s); CQ list identical to the first run; PQ, BT.2020, mastering display and MaxCLL/MaxFALL in the stream and on the track; no DOVI record; poster still an attachment; all 6 tracks. The encode is in `Filmes/teste/BR2049-30min.mkv` (copied to a flash drive for the TV), the original 30-min cut in `Filmes/`. Next: Step 2, watching it.
  - *1-minute blocks vs 3-minute, SDR anime (D1), 2026-12-16:* Demon Slayer S01E01 (1080p H.264 remux, 34.8 Mb/s, 23:41), same limits: 3-min blocks (2026-12-14) 3.27 GB, CQ 19 23 21 18 17 17 20 11 13 31; 1-min blocks 3.15 GB (−3.7 %), 74 min, CQ 19 22 22 24 23 19 20 23 20 18 17 16 18 18 17 16 19 19 22 17 11 13 31. The CQ-11 scene now costs ~1.5 min of high bitrate instead of a whole 3-min block.
- [ ] **Step 2:** Watch the worst-scoring blocks (from the log's `worst 2s` column) of the HDR result next to the original on the TV, plus 2–3 dark scenes. The user judges: invisible / visible on close look / visible.
- [ ] **Step 3:** If visible: rerun those blocks with lower `--max-loss`/`--max-low-loss`/`--cambi-max` until invisible; if invisible with room to spare, try higher. Decide whether `--hdr` gets its own defaults (`HDR_MAX_LOSS` etc.), and record the numbers and the reasoning in the README.
- [ ] **Step 4:** If defaults change: implement, update the README row and `--help`, mark this plan done in the status snapshot, commit `feat(mkv-shrink): HDR quality defaults from calibration`.

---

## Probe results

*(Filled in by Task 1, Step 1, on the PC.)*

| Item | Value |
| --- | --- |
| ffmpeg version | 8.1.4 (Fedora `ffmpeg-8.1.4-1.fc44`), libvmaf 3.0.0 |
| GPU / driver | NVIDIA GeForce GTX 1650 Ti, 620.85.02 |
| mkvpropedit version | v104.0 ('Chimera') |
| CAMBI PQ option spelling | `eotf=pq` (libvmaf option list: `bt1886`, `pq`). In a graph: `feature='name=cambi\:eotf=pq'`. Note: the Bash tool's shell here is zsh, where `$1:l...` is a modifier; probe from bash scripts. |
| mkvpropedit property names | `color-primaries`, `color-transfer-characteristics`, `color-matrix-coefficients`, `color-range`, `chromaticity-coordinates-{red,green,blue}-{x,y}`, `white-coordinates-{x,y}`, `max-luminance`, `min-luminance`, `max-content-light`, `max-frame-light` |
| hevc_nvenc writes mastering SEI | yes: ffmpeg 8 hands the decoded frames' mastering and CLL side data to the encoder, and the Matroska muxer also writes them as track colour elements. |
| Other | ffmpeg 8 ignores `-color_trc`/`-color_primaries` output flags for lavfi sources: colour properties come from the frames (`setparams`). x265 with `hdr10=1` and no `max-cll` writes a CLL SEI of 0,0 (treated as "no CLL"). x265 into Matroska keeps mastering only in-band (frame side data), not on the track. |
