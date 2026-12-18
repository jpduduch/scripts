# mkv-shrink: measuring on the GPU (libvmaf_cuda), an experiment — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

> **Status 2026-12-18: done.** Tasks 1–4 ran; conclusion at the top of
> Results. The GPU passed D8 but is no faster than the new build's CPU
> libvmaf. The script measured with the new build for a day (1c3958c); the
> user then chose the system ffmpeg only (reverted, see the conclusion): the
> speed-up comes with Fedora 45's libvmaf 3.2.1.

**Goal:** Find out, with numbers, whether measuring mkv-shrink's blocks on the GPU would save enough time to be worth changing the script. The plan ends at a decision the user makes, **not** at a change to `mkv-shrink.sh`.

**Architecture:** A small benchmark script, `lib/tests/bench-measure.sh`, times one block's encode and its measuring, mode by mode, and keeps the score logs. It first runs on the system ffmpeg (CPU, today's exact measuring code) to learn where the ~1 h per 24-min 1080p episode goes. Then libvmaf (CUDA + zimg) and an ffmpeg with `libvmaf_cuda` are built into `~/.local/opt/vmaf-gpu`, apart from the system, and the same blocks are measured on the GPU. Scores, speed and repeatability are compared; the results go at the end of this file.

**Tech Stack:** bash 4+, ffmpeg (system: RPM Fusion, `hevc_nvenc` + `libvmaf`), libvmaf from git (meson, `-Denable_cuda=true -Denable_zimg=true`), ffmpeg from git (`--enable-nonfree --enable-ffnvcodec --enable-libvmaf`), CUDA Toolkit (`nvcc`), `jq`.

**Spec:** No separate spec file. The conversation of 2026-12-17 is the spec; its decisions are in the table below.

## Decisions (the spec)

| # | Decision |
| --- | --- |
| D1 | First learn where the time goes **on the CPU, as the script runs today**: one block's NVENC encode vs its VMAF vs its CAMBI. If measuring is not most of the time, stop after Task 1 and report: the GPU cannot help much. |
| D2 | Only VMAF can move to the GPU. CAMBI has no CUDA version (none found in libvmaf's docs or NVIDIA's) and stays on the CPU. The realistic replacement is the **hybrid**: VMAF on `libvmaf_cuda`, CAMBI on `libvmaf`, in one ffmpeg command. |
| D3 | The GPU build lives in `~/.local/opt/vmaf-gpu` with an rpath to its own libvmaf. It never goes in `PATH`, and no system package is replaced. The system `ffmpeg` keeps doing every encode. |
| D4 | libvmaf is built from git master at a pinned commit, with zimg too, so the same build can later test Netflix's HDR VMAF (`hdr_vmaf_v1.1.8_*`, see the README's status snapshot). HDR VMAF itself is **not** part of this plan. |
| D5 | `libvmaf_cuda` needs CUDA frames: frames are prepared on the CPU exactly as today (cut, `format=yuv420p`, or the PU21 filter for HDR), then `hwupload_cuda`. GPU decoding (NVDEC + `scale_cuda`) is tried too, for SDR only (PU21 has no GPU version). |
| D6 | Questions the experiment must answer: does `libvmaf_cuda` take `n_subsample` (one frame in 3)? Do its scores equal the CPU's from the **same** libvmaf build (and from the system one)? Are they the same on every run? Is the GPU the same or stricter (D8)? How much faster is a block, all in? |
| D7 | No change to `mkv-shrink.sh` or `lib/chunk-encode.sh` in this plan. If the user decides to go ahead, that is a new plan. |
| D8 | **Success criterion (the user's, 2026-12-17): the GPU measuring must score the same as the CPU, or stricter.** Compared as the script decides, not as raw scores: for every block and every CQ tried, the VMAF loss against the block's own self-score and the worst-2-second loss measured on the GPU must be ≥ the CPU's (same libvmaf build). Differences under 0.01 point, the precision the script logs, count as the same. One case where the GPU loss is lower (the GPU would pass an encode the CPU might fail) fails the experiment. CAMBI stays on the CPU, so banding is unchanged by construction. |

## Global Constraints

- Fedora, the PC with the NVIDIA GPU. The script comments name a **GTX 1650** (`mkv-shrink.sh`, above `NVENC_OPTS`); check with `nvidia-smi`. A small GPU: NVIDIA's speed-ups (2.5–2.8× in ffmpeg) were measured on an L4 against two Xeons and will not carry over as they are.
- Measuring settings as in the script: one frame in 3 (`MEASURE_EVERY=3`), `n_threads=$(nproc)`, model `vmaf_v0.6.1`, or `vmaf_4k_v0.6.1` above 1440 lines; SDR prep `format=yuv420p`; HDR prep `hdr_pu21_prep` (`lib/hdr.sh`, `HDR_PEAK=1000`) and CAMBI `eotf=pq` on the untouched 10-bit frames.
- Encode settings as in the script: `hevc_nvenc` with `NVENC_OPTS` (copy the array from `mkv-shrink.sh`, with a comment pointing there), `-cq 20 -b:v 0` (`Q_START`), plus `HDR_NVENC_ARGS` (`lib/hdr.sh`) for HDR.
- Media is copied to the internal disk before timing (a USB stick's read speed would be measured instead of the decoder).
- Record exact versions: libvmaf and ffmpeg commits, the system's `ffmpeg -version` first line, the CUDA version, the NVIDIA driver, `nvidia-smi` GPU name, the CPU model (`lscpu`).
- Commits: `feat(bench): …` / `docs(plan): …`, ending with the attribution line in use.

## Review Focus

1. **`n_subsample` silently ignored by `libvmaf_cuda`** → it would score every frame and look slower than it is, or more frames would be compared than the CPU's. Every mode checks its JSON has `ceil(LEN / 3)` frames (Task 1, Step 3).
2. **Version drift mistaken for a GPU difference** (master libvmaf vs the system's v3.2.x) → the GPU build's own CPU `libvmaf` is measured too, and the GPU is compared against that (Task 3, Step 2).
3. **Timing noise** (another program on the CPU/GPU, a cold disk cache) → every mode runs twice and the second time is the one reported; both JSONs must agree (repeatability, Task 1, Steps 1–2).
4. **The build linking the system libvmaf** instead of its own → `ldd` check in Task 2, Step 6.
5. **The system ffmpeg shadowed** by the new one → `which -a ffmpeg` must still show only `/usr/bin/ffmpeg` (Task 2, Step 6).

---

### Task 1: Benchmark script and the CPU baseline

**Files:**
- Create: `lib/tests/bench-measure.sh`
- Modify: this plan's **Results** section

**Interfaces:**
- Produces: `lib/tests/bench-measure.sh [--hdr] [-t SECONDS] [--cq N[,N...]] [-o OUTDIR] SRC START_SECONDS`. Environment: `FFMPEG_ENC` (default `ffmpeg`, must have `hevc_nvenc`), `FFMPEG_SCORE` (default `ffmpeg`), `MODES` (default `encode cpu-vmaf cpu-cambi cpu-both`), `EVERY` (default 3). Defaults: `-t 60`, `--cq 16,20,24,28` (across `Q_MIN 10`..`Q_MAX 32`, so D8 is checked where the search really lands), `-o` a new folder under `${TMPDIR:-/tmp}`. Writes `OUTDIR/enc.q<N>.mkv`, per scoring mode and run `OUTDIR/<mode>.self.run<1|2>.json` (the original against itself) and `OUTDIR/<mode>.q<N>.run<1|2>.json`, and appends to `OUTDIR/results.tsv` one line per mode and CQ: `mode cq seconds(2nd run) frames vmaf_mean cambi_mean loss stretch same_both_runs(yes|no)` (`cq` = `self` and `loss`/`stretch` = `-` on the self line).

- [x] **Step 1: Write the script**

  Block selection like `ce_block`/`ce_score` (`lib/chunk-encode.sh`): input `-ss START -i SRC` (no `-ss` when START is 0), `LEN` = round(SECONDS × fps from ffprobe's `r_frame_rate`), cut on both sides with `trim=end_frame=LEN,setpts=N/FRAME_RATE/TB`. Model chosen by the source height as in the script. Time each command with `date +%s.%N` around it; run each scoring mode twice.

  Modes:
  - `encode`: `$FFMPEG_ENC -nostdin -v error -y [-ss START] -i SRC -map 0:v:0 -frames:v LEN -c:v hevc_nvenc NVENC_OPTS -cq CQ -b:v 0 [HDR_NVENC_ARGS] -f matroska OUTDIR/enc.qCQ.mkv`, once per CQ (every other mode needs the encodes and creates them first if missing; an existing one is reused).
  - `cpu-vmaf`: `libvmaf` with the model, `n_threads=$(nproc):n_subsample=EVERY:log_fmt=json`, no CAMBI, on the prepared frames.
  - `cpu-cambi`: `libvmaf=model=''` with only `feature=name=cambi` (`\:eotf=pq` with `--hdr`) on `format=yuv420p10le` frames.
  - `cpu-both`: **today's exact code**: source `lib/chunk-encode.sh` (and `lib/hdr.sh` with `--hdr`), define the `log` and `quiet` it needs (`ce_commit` comes with the library), set `CE_LEN CE_IN VHEIGHT THREADS CE_MEASURE_EVERY CE_SCORE_PREP CE_CAMBI_EOTF` like `set_encoder` does, and call `ce_score OUTDIR/enc.mkv OUTDIR/cpu-both.runN.json`. This mode always uses the `ffmpeg` in `PATH` (the system one), as `ce_score` does.
  - The GPU modes (`gpu-vmaf`, `gpu-vmaf-nvdec`, `hybrid`) are added in Task 3.

  The `results.tsv` line reads `vmaf_mean` from `.pooled_metrics.vmaf.mean` and `cambi_mean` from `.pooled_metrics.cambi.mean` (`-` when absent). `same_both_runs` compares `jq -S '{frames, pooled_metrics}'` of the two runs (the `fyi` part holds a speed and always differs).

  `loss` and `stretch` exactly as `ce_try` computes them (`lib/chunk-encode.sh`, `ce_try`): `loss` = self pooled VMAF mean − the encode's; `stretch` = the worst mean, over windows of `w = int(fps × 2 / EVERY + 0.5)` frames (at least 1, `CE_STRETCH_SECONDS=2`), of the per-frame self − encode VMAF. For `cpu-both`, the self run is `ce_score "" JSON`, as `ce_self` does.

- [x] **Step 2: Smoke test on a fixture**

  ```bash
  . lib/tests/fixtures.sh; d=$(mktemp -d); fx_sdr "$d"; fx_hdr10 "$d"
  lib/tests/bench-measure.sh -t 8 -o "$d/sdr" "$d/sdr.mkv" 0
  lib/tests/bench-measure.sh --hdr -t 8 -o "$d/hdr" "$d/hdr10.mkv" 0
  column -t "$d/sdr/results.tsv" "$d/hdr/results.tsv"
  ```
  Expected: an `encode` line per CQ, and per scoring mode a `self` line plus one per CQ; frames = `ceil(LEN/3)` on every scoring line, `same_both_runs` = `yes`, and `cpu-both` VMAF equal to `cpu-vmaf` VMAF (same filters).

- [x] **Step 3: The frame-count check**

  The script exits non-zero, naming the mode, when a JSON's `.frames | length` differs from `ceil(LEN / EVERY)`. Check: `EVERY=1 lib/tests/bench-measure.sh -t 8 …` on `sdr.mkv` → frames = LEN on every scoring line.

- [x] **Step 4: Shellcheck and commit**

  Run `shellcheck lib/tests/bench-measure.sh` (clean, or only the warnings `mkv-shrink.sh` already tolerates).
  ```bash
  git add lib/tests/bench-measure.sh
  git commit -m "feat(bench): time one mkv-shrink block's encode and measuring, mode by mode"
  ```

- [x] **Step 5: CPU baseline on real media**

  On every block of the **Test media** list below, run `lib/tests/bench-measure.sh` (add `--hdr` for the HDR film). Put in **Results**: the system info from Global Constraints and, per block, encode / VMAF / CAMBI / both seconds. Then the projection per 24-min SDR episode: `24 × (3 × encode + 4 × both)` (each block: the original scored against itself plus ~3 tries) and the share of it that is measuring.

- [x] **Step 6: Gate**

  If measuring (`cpu-both`) is under ~60% of the projected time, or `cpu-cambi` alone is most of `cpu-both` (then CAMBI, which stays on the CPU, is the bottleneck), stop here: write the conclusion in **Results**, commit (`docs(plan): GPU measuring experiment, CPU baseline`), and report to the user. Otherwise go on to Task 2.

### Task 2: Build libvmaf (CUDA + zimg) and a nonfree ffmpeg in `~/.local/opt/vmaf-gpu`

**Files:**
- Modify: this plan's **Results** section (commits, versions, any build fix needed)

**Interfaces:**
- Produces: `~/.local/opt/vmaf-gpu/bin/ffmpeg` with the filters `libvmaf` and `libvmaf_cuda`, linked to `~/.local/opt/vmaf-gpu/lib64/libvmaf.so*`. Task 3 uses it as `FFMPEG_SCORE`.

- [x] **Step 1: Dependencies**

  `sudo dnf install git gcc gcc-c++ meson ninja-build nasm pkgconf xxd zimg-devel nv-codec-headers` (`nv-codec-headers` from RPM Fusion; if it is missing, build it: `git clone https://git.videolan.org/git/ffmpeg/nv-codec-headers.git && make -C nv-codec-headers install PREFIX=$HOME/.local/opt/vmaf-gpu`). The CUDA Toolkit (`nvcc`, CUDA ≥ 11) from NVIDIA's repository for this Fedora release. Check: `nvcc --version`.

- [x] **Step 2: Know the gotcha before it bites**

  `nvcc` accepts only some host gcc versions, and Fedora's is often newer. If the build fails with an "unsupported GNU version" error, install an older gcc that this CUDA supports and pass it with `export NVCC_PREPEND_FLAGS='-ccbin /usr/bin/g++-NN'`. Write in **Results** what was needed.

- [x] **Step 3: libvmaf**

  ```bash
  PREFIX=$HOME/.local/opt/vmaf-gpu
  git clone https://github.com/Netflix/vmaf.git ~/src/vmaf && cd ~/src/vmaf && git rev-parse HEAD
  cd libvmaf && meson setup build --prefix=$PREFIX --buildtype=release -Denable_cuda=true -Denable_zimg=true
  ninja -C build install
  ```
  Record the commit.

- [x] **Step 4: ffmpeg**

  ```bash
  git clone https://git.ffmpeg.org/ffmpeg.git ~/src/ffmpeg && cd ~/src/ffmpeg && git rev-parse HEAD
  PKG_CONFIG_PATH=$PREFIX/lib64/pkgconfig:$PREFIX/lib/pkgconfig ./configure --prefix=$PREFIX \
    --enable-nonfree --enable-ffnvcodec --enable-cuda --enable-cuvid --enable-nvdec --enable-libvmaf \
    --disable-doc --extra-ldflags="-Wl,-rpath,$PREFIX/lib64"
  make -j"$(nproc)" && make install
  ```
  Record the commit. (No encoders are needed here: the system ffmpeg encodes.)

- [x] **Step 5: The filters exist**

  Run: `$PREFIX/bin/ffmpeg -hide_banner -filters | grep -E ' libvmaf(_cuda)? '`
  Expected: both `libvmaf` and `libvmaf_cuda` listed.

- [x] **Step 6: Nothing leaks into the system**

  Run: `ldd $PREFIX/bin/ffmpeg | grep vmaf` → a path under `$PREFIX`. Run: `which -a ffmpeg` → only `/usr/bin/ffmpeg`. Run: `ffmpeg -hide_banner -filters | grep -c libvmaf_cuda` → `0` (the system ffmpeg is unchanged).

### Task 3: GPU modes and the comparison

**Files:**
- Modify: `lib/tests/bench-measure.sh`
- Modify: this plan's **Results** section

**Interfaces:**
- Consumes: Task 1's script and `results.tsv` columns; Task 2's `~/.local/opt/vmaf-gpu/bin/ffmpeg`.
- Produces: modes `gpu-vmaf`, `gpu-vmaf-nvdec`, `hybrid`, and per CQ a `compare A B` line appended to `results.tsv`: `compare A B cq max_abs_frame_diff mean_diff dloss dstretch verdict`, with `dloss = loss_B − loss_A`, `dstretch = stretch_B − stretch_A` and `verdict` = `same` (both under 0.01 in size), `stricter` (both ≥ −0.01, one ≥ 0.01) or `LOOSER` (either below −0.01). B is always the GPU side.

- [x] **Step 1: Add the GPU modes** (all with `-init_hw_device cuda=gpu -filter_hw_device gpu`, run through `$FFMPEG_SCORE`)
  - `gpu-vmaf`: same prepared frames as `cpu-vmaf`, then `hwupload_cuda`, into `libvmaf_cuda` with the model, `n_subsample=EVERY`, `log_fmt=json`. If `libvmaf_cuda` rejects `n_subsample`, retry without it, mark the line `every=1`, and say so in **Results**.
  - `gpu-vmaf-nvdec` (SDR only; skipped with `--hdr`): `-hwaccel cuda -hwaccel_output_format cuda` on both inputs, the cut, then `scale_cuda=format=yuv420p` (NVIDIA's own example), into `libvmaf_cuda`.
  - `hybrid`: one command: `split` after the cut; one branch prepared + `hwupload_cuda` into `libvmaf_cuda` (VMAF), the other into CPU `libvmaf=model=''` with CAMBI exactly as `cpu-cambi`; the two JSONs merged like `ce_score` does for HDR. This is the candidate replacement for `cpu-both`.
  - `compare A B`: per CQ, from the `run2` JSONs (self and encode) of A and B, the largest per-frame `|vmaf_A − vmaf_B|`, the difference of the pooled means, and `dloss`/`dstretch`/`verdict` (D8). The script exits non-zero after printing if any verdict is `LOOSER`.

- [x] **Step 2: Run on the fixtures, then on the real blocks**

  For every block of the **Test media**: `FFMPEG_SCORE=$HOME/.local/opt/vmaf-gpu/bin/ffmpeg MODES='cpu-vmaf gpu-vmaf gpu-vmaf-nvdec hybrid' lib/tests/bench-measure.sh -o <same OUTDIR as Task 1> …`, then `compare` for: `cpu-vmaf` (GPU build) vs `gpu-vmaf`, `cpu-vmaf` (system, Task 1) vs `cpu-vmaf` (GPU build), and `cpu-vmaf` vs `gpu-vmaf-nvdec`. Keep the Task 1 JSONs: write the GPU build's `cpu-vmaf` under a different OUTDIR so they do not overwrite each other.

- [x] **Step 3: Record and commit**

  In **Results**: per block, seconds for `cpu-both` vs `hybrid`, the compare lines, `same_both_runs` for every GPU mode, and the projection per 24-min SDR episode with `hybrid` in place of `cpu-both`. 4K HDR film: the same with `--hdr`.
  ```bash
  git add lib/tests/bench-measure.sh docs/superpowers/plans/2026-12-17-gpu-vmaf-experiment.md
  git commit -m "feat(bench): GPU measuring modes (libvmaf_cuda), results of the experiment"
  ```

### Task 4: Report and the user's decision

**Files:**
- Modify: `README.md` (status snapshot row of this experiment; the "Files not covered above" row of `lib/tests/bench-measure.sh`)

- [x] **Step 1: Write the conclusion at the top of Results**, as numbers, against these suggested bars (the user decides; they are not rules):
  - **Speed:** `hybrid` saves at least ~25% of the projected time per episode.
  - **Same or stricter (required, D8):** every `compare` of the GPU build's `cpu-vmaf` against `gpu-vmaf` and `hybrid` reads `same` or `stricter`. One `LOOSER` fails the experiment, whatever the speed. Report how much stricter: a stricter GPU makes bigger files than today (fewer CQ levels pass), so give the average `dloss` and `dstretch` in points.
  - **Repeatable:** `same_both_runs` = `yes` for every GPU mode (the script promises the same result every time).
  - **Every 3rd frame works** on the GPU.
- [x] **Step 2: Update the README** status snapshot ("Waiting: the user's decision on GPU measuring", with the headline numbers) and add `lib/tests/bench-measure.sh` to the files table.
- [x] **Step 3: Commit** (`docs(plan): GPU measuring experiment, conclusion`) and **ask the user** whether to plan the change to `lib/chunk-encode.sh`. Do not start it.

## Test media

Copy each to the internal disk first. Use originals, never files already carrying the `MKV_SHRINK` tag (those are encodes already).

| # | What | Why | Blocks (START, 60 s each) |
| --- | --- | --- | --- |
| M1 | A typical **1080p SDR H.264 episode** (~24 min) from the library, not yet shrunk | What the "~1 h per episode" figure is about: the main number | 3: a dark scene, a busy/grainy action scene, a calm dialogue scene (pick by eye) |
| M2 | **Animation** (anime or cartoon), 1080p SDR | Flat colours and soft gradients: banding, so CAMBI works hardest here | 1–2 with large gradients (sky, backgrounds) |
| M3 | **4K HDR10 film**: the original 30-min Blade Runner 2049 cut on the flash drive labelled TEMP | 4K costs ~4× per frame; tests the PU21 path and `hwupload_cuda` of 10-bit frames | 14:06 and 5:05 (most banding in the HDR tests), 6:04 (closest to the quality limit) |
| — | `lib/tests/fixtures.sh` `fx_sdr`, `fx_hdr10` | Seconds-long smoke tests of the script itself | whole file (`-t 8`) |

## Results

### Conclusion (2026-12-18)

**The GPU passes every bar but does not pay on this machine; the newer
libvmaf does.** Against the bars of Task 4:

- **Same or stricter (D8): yes, the same.** `gpu-vmaf` and `hybrid` read
  `same` on all 32 compares each (SDR and 4K HDR), largest frame difference
  0.0010 point, mean dloss and dstretch 0.0000: no bigger files than today.
- **Repeatable: yes**, but only by scoring every frame on the GPU: with
  `n_subsample` libvmaf 3.2.0's CUDA motion score changes from run to run.
- **Every 3rd frame on the GPU:** accepted, not usable (above); scored every
  frame and thinned in the log instead, so the GPU does 3× the CPU's work.
- **Speed:** `hybrid` saves 25% per SDR episode (39.4 min vs 52.5), but the
  same libvmaf build **on the CPU, today's `ce_score` unchanged, saves 28%**
  (37.7 min) with CAMBI identical and VMAF the same (all 32 compares `same`,
  4K included), 25% on 4K HDR (`hybrid` 13%). The gain is libvmaf 3.2 +
  ffmpeg master over the system's libvmaf 3.0.0 + ffmpeg 8.1.4, not the GPU:
  on a GTX 1650 Ti, VMAF on the GPU (13.9 s) is no faster than on the new
  CPU build (13.4 s), and slower on 4K (90 s vs 73 s).

**What was done, under the user's go-ahead** (18% or more, D8 passed):
`mkv-shrink.sh` measures with `~/.local/opt/vmaf-gpu/bin/ffmpeg` (or
`MKV_SHRINK_MEASURE_FFMPEG`) when it is there and its libvmaf scores VMAF
with CAMBI, on the CPU, with the same code as before (`CE_FFMPEG` in
`lib/chunk-encode.sh`); otherwise the system ffmpeg, as before.
`--system-measure` forces the system ffmpeg. Encoding stays on the system
ffmpeg. SDR and HDR both, since the 4K compares are all `same`. The measuring
ffmpeg is not part of the settings key: block work and verdicts from earlier
runs stay valid (the scores are the same). No GPU code went into the script:
`hybrid` would be slower than what went in. Test: `t_measure_ffmpeg`.

**The user's decision (2026-12-18): the system ffmpeg only.** Versions stay
in Fedora's hands; the user upgrades to Fedora 45 (libvmaf 3.2.1, ffmpeg
9.0), which has most of the speed-ups (batch threading, motion v2, CAMBI and
ADM AVX2; the master-only ones are the CAMBI row pipeline and motion on
16-bit lanes). The `mkv-shrink.sh` part of 1c3958c (`--system-measure`,
`MKV_SHRINK_MEASURE_FFMPEG`, `t_measure_ffmpeg`) was reverted; kept: the
`cambi_eotf_pq` fix (needed with Fedora 45's libvmaf) and `CE_FFMPEG`
(default `ffmpeg`, used by `bench-measure.sh`).

**Left to the user (before the decision above):**
- Keep the change (commits not pushed). The build is from git master at the
  commits in Task 2, not a release: it does not update with the system, and a
  rebuild should be checked with `bench-measure.sh`'s `compare` before use.
- **The VMAF-first search** (CAMBI only on the candidate) is not worth it now:
  on the new build VMAF alone is 13.4 s vs 14.6 s with CAMBI (~2 min an
  episode). Not done.
- The same build is the one D4 wanted for Netflix's HDR VMAF; that switch is
  still its own decision (README status snapshot).

### Decisions taken while running (2026-12-17, with the user)

- **Test media.** The library has no live-action series: M1 and M2 are both
  the Demon Slayer S01E01 "Cruelty" original (1080p SDR H.264, 23:42, no
  `MKV_SHRINK` tag), 5 blocks chosen from a contact sheet: 0:00 fog and sky
  gradients, 4:10 calm village dialogue, 5:40 dark night interior, 16:40 sword
  fight in snow (busy), 18:40 red-gradient flashback. M3: `BR2049-30min
  (original).mkv` (3840×2160 HEVC 10-bit PQ, Dolby Vision base layer), blocks
  14:06, 5:05, 6:04. All in `temp/` on the internal NVMe; outputs in
  `temp/bench/`.
- **`cpu-cambi` measures CAMBI as `ce_score` does**: SDR on the
  `format=yuv420p` frames (not `yuv420p10le` as Task 1 says), HDR on
  `yuv420p10le` with `eotf=pq`. Otherwise `hybrid` would not leave banding
  unchanged by construction (D8).
- **Gate (Step 6).** Measuring is 73% of the projected time (above 60%), but
  `cpu-cambi` alone is 55% of `cpu-both`, which by the letter of the gate is a
  stop. Its time includes decoding both sides, which every mode pays: the
  decode floor below shows CAMBI's own share is ~4–5 s of ~24. The ceiling
  for `hybrid` was ~30% of an episode, over the 25% bar, so the user chose to
  go on to Tasks 2–3.
- **The user's idea: search with VMAF, check CAMBI only on the candidate.**
  `ce_search` picks the highest CQ that passes all three limits, scoring CAMBI
  on every try. With pass/fail monotonic in CQ (the search already assumes
  it), the same CQ comes out if the tries score VMAF only and CAMBI is scored
  on the original (for its limit) and on the chosen candidate, stepping down
  one CQ while CAMBI fails. In every CPU baseline line CAMBI was far under its
  limit (4; at most 3.44, the BR2049 14:06 block at CQ 28): the worst 2 s of
  VMAF decided every failure. On the CPU this saves little (VMAF alone 21.8 s
  vs both 23.9 s); with VMAF on the GPU it removes CAMBI from most measures.
- **The user's go-ahead for the script (2026-12-17):** if the GPU passes D8
  and the projected time per 24-min SDR episode drops by at least 18%, change
  the script; the GPU ffmpeg used only when present and working, the CPU path
  unchanged otherwise; HDR stays on the CPU until the 4K blocks pass D8.

### System

| | |
| --- | --- |
| Machine | laptop, Intel Core i7-10750H (6 cores, 12 threads), Fedora 44, kernel 7.3.9 |
| GPU | NVIDIA GeForce GTX 1650 Ti, 4 GiB (Turing, sm_75); driver 620.85.02, CUDA 13.5 (driver) |
| System ffmpeg | 8.1.4 (RPM Fusion `ffmpeg-8.1.4-1.fc44`), `hevc_nvenc` + `libvmaf` |
| System libvmaf | 3.0.0 (Fedora `libvmaf-3.0.0-5.fc44`; not v3.2.x as assumed above) |
| CUDA Toolkit | 13.5 (`cuda-nvcc-13-5` 13.5.79 from NVIDIA's fedora44 repo, installed once with `--repofrompath`, the repo not added); `nvcc` accepts Fedora's GCC 16 |

### Task 1: CPU baseline

Seconds per 60 s block (1439 frames, 480 scored), mean over the CQs 16, 20,
24, 28 (and self for the scoring modes), each the second of two runs; every
run's scores were the same twice (`same_both_runs` = `yes` on all 120 scoring
lines). `floor`: both sides decoded, cut and prepared as for scoring, no
libvmaf, mean of self and CQ 20 (`temp/bench/floor.tsv`).

| Block | encode | cpu-vmaf | cpu-cambi | cpu-both | floor |
| --- | ---: | ---: | ---: | ---: | ---: |
| DS 0:00 | 15.5 | 23.8 | 14.9 | 26.2 | 8.5 |
| DS 4:10 | 9.3 | 21.6 | 11.8 | 22.8 | 7.6 |
| DS 5:40 | 8.7 | 20.7 | 12.6 | 23.2 | 8.0 |
| DS 16:40 | 14.0 | 21.9 | 13.5 | 24.0 | 9.3 |
| DS 18:40 | 11.9 | 21.2 | 13.3 | 23.5 | 8.8 |
| **SDR mean** | **11.9** | **21.8** | **13.2** | **23.9** | **8.4** |
| BR 14:06 (HDR) | 34.3 | 91.6 | 58.8 | 99.2 | 30.4 |
| BR 5:05 (HDR) | 39.6 | 103.9 | 69.1 | 101.8 | 41.9 |
| BR 6:04 (HDR) | 37.1 | 99.4 | 62.8 | 98.5 | 37.2 |
| **HDR mean** | **37.0** | **98.3** | **63.6** | **99.8** | **36.5** |

(DS 5:40 was run again: its first run overlapped a `dnf install` and its
`cpu-both` lines were 3–6 s slow; the first run is kept in
`temp/bench/cpu-ds-5m40.disturbed`.)

**Projection per 24-min SDR episode**, `24 × (3 × encode + 4 × both)`:
24 × (35.7 + 95.6) = **3151 s ≈ 52.5 min**, of which measuring is **73%**
(the user's "~1 h" includes the scan, join and checks). The bar of 18% less
is ≈ 43 min: a measure must fall from 23.9 s to ≈ 16 s on average.

What the GPU can take: VMAF and CAMBI run side by side today (both 23.9 s vs
VMAF alone 21.8 s). With VMAF on the GPU, a measure cannot beat the CPU's
CAMBI with its decoding (13.2 s), so `hybrid` is at best ≈ 13–14 s: ≈ 36 min
an episode (−32%). A try that scores VMAF only on the GPU cannot beat the
decode floor (8.4 s). 4K HDR: VMAF is nearly all of `cpu-both`, CAMBI alone
64 s, the floor 37 s (decoding 4K HEVC on the CPU and the PU21 filter).

### Task 2: the build

| | |
| --- | --- |
| libvmaf | git `97c395bc68d82cec5681d2af901c6b7fd79e2e61` (2026-12-17, "feature/cambi: per-row pipelined implementation"), reports 3.2.0; meson `-Denable_cuda=true -Denable_zimg=true`, `gencode` with `sm_75`; in `~/src/vmaf` |
| ffmpeg | git `45b88225fdacb139e4b11bc7c33093688d590a2d` (N-130125, 2026-12-17), static libav*, in `~/src/ffmpeg`: `--enable-nonfree --enable-ffnvcodec --enable-cuda --enable-cuvid --enable-nvdec --enable-libvmaf --enable-cuda-nvcc --extra-cflags=-I/usr/local/cuda/include --extra-ldflags="-L/usr/local/cuda/lib64 -Wl,-rpath,$PREFIX/lib64" --disable-doc` (`--enable-cuda-nvcc`: no clang here, and `scale_cuda` needs one of the two), `NVCCFLAGS` for `compute_75` |
| Prefix | `~/.local/opt/vmaf-gpu` (`bin/ffmpeg`, `lib64/libvmaf.so.3`) |
| Checks | `-filters` lists `libvmaf`, `libvmaf_cuda`, `scale_cuda`, `hwupload_cuda`; `ldd` finds `libvmaf.so.3` in the prefix; `which -a ffmpeg` still only `/usr/bin/ffmpeg`; the system ffmpeg has no `libvmaf_cuda` |

### Task 3: GPU modes and the comparison

**Findings while building the modes** (fixtures first, then the real blocks):

- **`n_subsample` and `libvmaf_cuda`:** accepted, the JSON has `ceil(LEN/3)`
  frames, but with it the CUDA motion feature (`integer_motion2`) changes from
  run to run (a race in libvmaf 3.2.0's CUDA code), so VMAF does too. With
  every frame scored it is the same every run and equals the CPU's to ~0.001.
  The GPU modes therefore score every frame and keep frames 0, 3, 6… in the
  log, the pooled scores computed again from them as libvmaf pools them
  (`GPU_SUB=post`, the default; `GPU_SUB=lib` passes `n_subsample`). The GPU
  then does 3× the work of the CPU.
- **HDR frames:** `libvmaf_cuda` takes only `yuv420p` and `yuv444p16`; the
  10-bit PU21 frames are widened with `format=yuv444p16` (VMAF reads luma
  only): the same scores.
- **CAMBI's name:** libvmaf 3.2 logs CAMBI with the PQ curve as
  `cambi_eotf_pq` (3.0: `cambi`), same values. `ce_score`'s HDR merge looked
  for `cambi` only and would have failed every HDR block on the new build;
  fixed (`_ce_merge_cambi` takes either).
- **The new build's CPU libvmaf is much faster than the system's** (3.2.0 at
  that commit + ffmpeg master vs 3.0.0 + ffmpeg 8.1.4): VMAF alone 13.4 s vs
  21.8 s, CAMBI alone 9.3 s vs 13.2 s, today's whole measure (`cpu-both`,
  `ce_score` itself) 14.6 s vs 23.9 s, the same scores. So today's measuring
  was also run on the new build, all on the CPU (`temp/bench/newcpu/`), to tell
  the GPU's gain from the newer libvmaf's.
- **`gpu-vmaf-nvdec`** is the fastest (7.8 s) but **stricter, not the same**:
  `scale_cuda`'s 10→8-bit conversion is not `format=yuv420p`'s (frames differ
  by up to 1.36 points), and one of its 25 lines (DS 4:10, CQ 20) was not the
  same twice.

**Seconds per block** (mean of self and CQ 16, 20, 24, 28; second of two runs).
`system` is Task 1; `new` is the new build, all on the CPU; `hybrid` is VMAF
on the GPU (every frame) + CAMBI on the new build's CPU, one command.

| Block | cpu-both system | cpu-both new | cpu-vmaf new | cpu-cambi new | gpu-vmaf | gpu-vmaf-nvdec | hybrid |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DS 0:00 | 26.2 | 14.9 | 13.9 | 9.9 | 14.4 | 8.1 | 16.0 |
| DS 4:10 | 22.8 | 13.7 | 12.9 | 8.1 | 13.0 | 7.9 | 13.6 |
| DS 5:40 | 23.2 | 14.4 | 12.7 | 9.1 | 13.3 | 7.9 | 15.6 |
| DS 16:40 | 24.0 | 15.3 | 14.2 | 9.8 | 14.9 | 7.6 | 16.8 |
| DS 18:40 | 23.5 | 14.9 | 13.5 | 9.5 | 14.0 | 7.4 | 16.6 |
| **SDR mean** | **23.9** | **14.6** | **13.4** | **9.3** | **13.9** | **7.8** | **15.7** |
| BR 14:06 (HDR) | 99.2 | 66.1 | 64.4 | 42.6 | 81.0 | – | 81.3 |
| BR 5:05 (HDR) | 101.8 | 70.9 | 79.6 | 53.5 | 97.4 | – | 87.1 |
| BR 6:04 (HDR) | 98.5 | 66.2 | 74.5 | 48.7 | 92.2 | – | 81.7 |
| **HDR mean** | **99.8** | **67.7** | **72.8** | **48.3** | **90.2** | – | **83.4** |

**Compares** (D8; per CQ 16, 20, 24, 28; `temp/bench/gpu/*/results.tsv`,
`temp/bench/newcpu/*/results.tsv`):

| A vs B | Lines | same | stricter | LOOSER | Largest frame diff | Mean dloss / dstretch |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| cpu-vmaf new vs gpu-vmaf (SDR + HDR) | 32 | 32 | 0 | 0 | 0.0010 | 0.0000 / 0.0000 |
| cpu-vmaf new vs hybrid (SDR + HDR) | 32 | 32 | 0 | 0 | 0.0010 | 0.0000 / 0.0000 |
| cpu-vmaf system vs cpu-vmaf new | 32 | 32 | 0 | 0 | 0.0005 | 0.0000 / 0.0000 |
| cpu-both system vs cpu-both new | 32 | 32 | 0 | 0 | 0.0005 | 0.0000 / 0.0000 |
| cpu-vmaf new vs gpu-vmaf-nvdec (SDR) | 20 | 0 | 20 | 0 | 1.3552 | 0.0406 / 0.1149 |

CAMBI: `cpu-both` new equals `cpu-both` system to the 4 decimals logged, on
all 40 lines (self and every CQ, SDR and HDR). Repeatable (`same_both_runs`):
`cpu-vmaf`, `gpu-vmaf`, `hybrid`, `cpu-both`, `cpu-cambi` 40/40 each;
`gpu-vmaf-nvdec` 24/25.

**Projection per 24-min SDR episode**, `24 × (3 × encode + 4 × measure)`,
against today's 3151 s ≈ 52.5 min:

| Measuring with | Measure | Episode | Saving |
| --- | ---: | ---: | ---: |
| today (system, CPU) | 23.9 s | 52.5 min | – |
| `hybrid` (GPU VMAF + new-build CPU CAMBI) | 15.7 s | 39.4 min | −25% |
| **new build, all CPU (today's `ce_score`)** | **14.6 s** | **37.7 min** | **−28%** |

4K HDR, per 60 s block (`3 × 37.0 + 4 × measure`): today 510 s; new build
on the CPU 382 s (−25%); `hybrid` 445 s (−13%).
