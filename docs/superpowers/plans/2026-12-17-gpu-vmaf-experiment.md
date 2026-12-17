# mkv-shrink: measuring on the GPU (libvmaf_cuda), an experiment — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

> **Status 2026-12-17: not started.**
>
> **Run this on the Fedora PC with the NVIDIA GPU.** It was written on a MacBook
> that cannot run any of it. Nothing here has been run yet. The user starts it by
> telling the agent in a Fedora session.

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

- [ ] **Step 1: Write the script**

  Block selection like `ce_block`/`ce_score` (`lib/chunk-encode.sh`): input `-ss START -i SRC` (no `-ss` when START is 0), `LEN` = round(SECONDS × fps from ffprobe's `r_frame_rate`), cut on both sides with `trim=end_frame=LEN,setpts=N/FRAME_RATE/TB`. Model chosen by the source height as in the script. Time each command with `date +%s.%N` around it; run each scoring mode twice.

  Modes:
  - `encode`: `$FFMPEG_ENC -nostdin -v error -y [-ss START] -i SRC -map 0:v:0 -frames:v LEN -c:v hevc_nvenc NVENC_OPTS -cq CQ -b:v 0 [HDR_NVENC_ARGS] -f matroska OUTDIR/enc.qCQ.mkv`, once per CQ (every other mode needs the encodes and creates them first if missing; an existing one is reused).
  - `cpu-vmaf`: `libvmaf` with the model, `n_threads=$(nproc):n_subsample=EVERY:log_fmt=json`, no CAMBI, on the prepared frames.
  - `cpu-cambi`: `libvmaf=model=''` with only `feature=name=cambi` (`\:eotf=pq` with `--hdr`) on `format=yuv420p10le` frames.
  - `cpu-both`: **today's exact code**: source `lib/chunk-encode.sh` (and `lib/hdr.sh` with `--hdr`), define the `log` and `quiet` it needs (`ce_commit` comes with the library), set `CE_LEN CE_IN VHEIGHT THREADS CE_MEASURE_EVERY CE_SCORE_PREP CE_CAMBI_EOTF` like `set_encoder` does, and call `ce_score OUTDIR/enc.mkv OUTDIR/cpu-both.runN.json`. This mode always uses the `ffmpeg` in `PATH` (the system one), as `ce_score` does.
  - The GPU modes (`gpu-vmaf`, `gpu-vmaf-nvdec`, `hybrid`) are added in Task 3.

  The `results.tsv` line reads `vmaf_mean` from `.pooled_metrics.vmaf.mean` and `cambi_mean` from `.pooled_metrics.cambi.mean` (`-` when absent). `same_both_runs` compares `jq -S '{frames, pooled_metrics}'` of the two runs (the `fyi` part holds a speed and always differs).

  `loss` and `stretch` exactly as `ce_try` computes them (`lib/chunk-encode.sh`, `ce_try`): `loss` = self pooled VMAF mean − the encode's; `stretch` = the worst mean, over windows of `w = int(fps × 2 / EVERY + 0.5)` frames (at least 1, `CE_STRETCH_SECONDS=2`), of the per-frame self − encode VMAF. For `cpu-both`, the self run is `ce_score "" JSON`, as `ce_self` does.

- [ ] **Step 2: Smoke test on a fixture**

  ```bash
  . lib/tests/fixtures.sh; d=$(mktemp -d); fx_sdr "$d"; fx_hdr10 "$d"
  lib/tests/bench-measure.sh -t 8 -o "$d/sdr" "$d/sdr.mkv" 0
  lib/tests/bench-measure.sh --hdr -t 8 -o "$d/hdr" "$d/hdr10.mkv" 0
  column -t "$d/sdr/results.tsv" "$d/hdr/results.tsv"
  ```
  Expected: an `encode` line per CQ, and per scoring mode a `self` line plus one per CQ; frames = `ceil(LEN/3)` on every scoring line, `same_both_runs` = `yes`, and `cpu-both` VMAF equal to `cpu-vmaf` VMAF (same filters).

- [ ] **Step 3: The frame-count check**

  The script exits non-zero, naming the mode, when a JSON's `.frames | length` differs from `ceil(LEN / EVERY)`. Check: `EVERY=1 lib/tests/bench-measure.sh -t 8 …` on `sdr.mkv` → frames = LEN on every scoring line.

- [ ] **Step 4: Shellcheck and commit**

  Run `shellcheck lib/tests/bench-measure.sh` (clean, or only the warnings `mkv-shrink.sh` already tolerates).
  ```bash
  git add lib/tests/bench-measure.sh
  git commit -m "feat(bench): time one mkv-shrink block's encode and measuring, mode by mode"
  ```

- [ ] **Step 5: CPU baseline on real media**

  On every block of the **Test media** list below, run `lib/tests/bench-measure.sh` (add `--hdr` for the HDR film). Put in **Results**: the system info from Global Constraints and, per block, encode / VMAF / CAMBI / both seconds. Then the projection per 24-min SDR episode: `24 × (3 × encode + 4 × both)` (each block: the original scored against itself plus ~3 tries) and the share of it that is measuring.

- [ ] **Step 6: Gate**

  If measuring (`cpu-both`) is under ~60% of the projected time, or `cpu-cambi` alone is most of `cpu-both` (then CAMBI, which stays on the CPU, is the bottleneck), stop here: write the conclusion in **Results**, commit (`docs(plan): GPU measuring experiment, CPU baseline`), and report to the user. Otherwise go on to Task 2.

### Task 2: Build libvmaf (CUDA + zimg) and a nonfree ffmpeg in `~/.local/opt/vmaf-gpu`

**Files:**
- Modify: this plan's **Results** section (commits, versions, any build fix needed)

**Interfaces:**
- Produces: `~/.local/opt/vmaf-gpu/bin/ffmpeg` with the filters `libvmaf` and `libvmaf_cuda`, linked to `~/.local/opt/vmaf-gpu/lib64/libvmaf.so*`. Task 3 uses it as `FFMPEG_SCORE`.

- [ ] **Step 1: Dependencies**

  `sudo dnf install git gcc gcc-c++ meson ninja-build nasm pkgconf xxd zimg-devel nv-codec-headers` (`nv-codec-headers` from RPM Fusion; if it is missing, build it: `git clone https://git.videolan.org/git/ffmpeg/nv-codec-headers.git && make -C nv-codec-headers install PREFIX=$HOME/.local/opt/vmaf-gpu`). The CUDA Toolkit (`nvcc`, CUDA ≥ 11) from NVIDIA's repository for this Fedora release. Check: `nvcc --version`.

- [ ] **Step 2: Know the gotcha before it bites**

  `nvcc` accepts only some host gcc versions, and Fedora's is often newer. If the build fails with an "unsupported GNU version" error, install an older gcc that this CUDA supports and pass it with `export NVCC_PREPEND_FLAGS='-ccbin /usr/bin/g++-NN'`. Write in **Results** what was needed.

- [ ] **Step 3: libvmaf**

  ```bash
  PREFIX=$HOME/.local/opt/vmaf-gpu
  git clone https://github.com/Netflix/vmaf.git ~/src/vmaf && cd ~/src/vmaf && git rev-parse HEAD
  cd libvmaf && meson setup build --prefix=$PREFIX --buildtype=release -Denable_cuda=true -Denable_zimg=true
  ninja -C build install
  ```
  Record the commit.

- [ ] **Step 4: ffmpeg**

  ```bash
  git clone https://git.ffmpeg.org/ffmpeg.git ~/src/ffmpeg && cd ~/src/ffmpeg && git rev-parse HEAD
  PKG_CONFIG_PATH=$PREFIX/lib64/pkgconfig:$PREFIX/lib/pkgconfig ./configure --prefix=$PREFIX \
    --enable-nonfree --enable-ffnvcodec --enable-cuda --enable-cuvid --enable-nvdec --enable-libvmaf \
    --disable-doc --extra-ldflags="-Wl,-rpath,$PREFIX/lib64"
  make -j"$(nproc)" && make install
  ```
  Record the commit. (No encoders are needed here: the system ffmpeg encodes.)

- [ ] **Step 5: The filters exist**

  Run: `$PREFIX/bin/ffmpeg -hide_banner -filters | grep -E ' libvmaf(_cuda)? '`
  Expected: both `libvmaf` and `libvmaf_cuda` listed.

- [ ] **Step 6: Nothing leaks into the system**

  Run: `ldd $PREFIX/bin/ffmpeg | grep vmaf` → a path under `$PREFIX`. Run: `which -a ffmpeg` → only `/usr/bin/ffmpeg`. Run: `ffmpeg -hide_banner -filters | grep -c libvmaf_cuda` → `0` (the system ffmpeg is unchanged).

### Task 3: GPU modes and the comparison

**Files:**
- Modify: `lib/tests/bench-measure.sh`
- Modify: this plan's **Results** section

**Interfaces:**
- Consumes: Task 1's script and `results.tsv` columns; Task 2's `~/.local/opt/vmaf-gpu/bin/ffmpeg`.
- Produces: modes `gpu-vmaf`, `gpu-vmaf-nvdec`, `hybrid`, and per CQ a `compare A B` line appended to `results.tsv`: `compare A B cq max_abs_frame_diff mean_diff dloss dstretch verdict`, with `dloss = loss_B − loss_A`, `dstretch = stretch_B − stretch_A` and `verdict` = `same` (both under 0.01 in size), `stricter` (both ≥ −0.01, one ≥ 0.01) or `LOOSER` (either below −0.01). B is always the GPU side.

- [ ] **Step 1: Add the GPU modes** (all with `-init_hw_device cuda=gpu -filter_hw_device gpu`, run through `$FFMPEG_SCORE`)
  - `gpu-vmaf`: same prepared frames as `cpu-vmaf`, then `hwupload_cuda`, into `libvmaf_cuda` with the model, `n_subsample=EVERY`, `log_fmt=json`. If `libvmaf_cuda` rejects `n_subsample`, retry without it, mark the line `every=1`, and say so in **Results**.
  - `gpu-vmaf-nvdec` (SDR only; skipped with `--hdr`): `-hwaccel cuda -hwaccel_output_format cuda` on both inputs, the cut, then `scale_cuda=format=yuv420p` (NVIDIA's own example), into `libvmaf_cuda`.
  - `hybrid`: one command: `split` after the cut; one branch prepared + `hwupload_cuda` into `libvmaf_cuda` (VMAF), the other into CPU `libvmaf=model=''` with CAMBI exactly as `cpu-cambi`; the two JSONs merged like `ce_score` does for HDR. This is the candidate replacement for `cpu-both`.
  - `compare A B`: per CQ, from the `run2` JSONs (self and encode) of A and B, the largest per-frame `|vmaf_A − vmaf_B|`, the difference of the pooled means, and `dloss`/`dstretch`/`verdict` (D8). The script exits non-zero after printing if any verdict is `LOOSER`.

- [ ] **Step 2: Run on the fixtures, then on the real blocks**

  For every block of the **Test media**: `FFMPEG_SCORE=$HOME/.local/opt/vmaf-gpu/bin/ffmpeg MODES='cpu-vmaf gpu-vmaf gpu-vmaf-nvdec hybrid' lib/tests/bench-measure.sh -o <same OUTDIR as Task 1> …`, then `compare` for: `cpu-vmaf` (GPU build) vs `gpu-vmaf`, `cpu-vmaf` (system, Task 1) vs `cpu-vmaf` (GPU build), and `cpu-vmaf` vs `gpu-vmaf-nvdec`. Keep the Task 1 JSONs: write the GPU build's `cpu-vmaf` under a different OUTDIR so they do not overwrite each other.

- [ ] **Step 3: Record and commit**

  In **Results**: per block, seconds for `cpu-both` vs `hybrid`, the compare lines, `same_both_runs` for every GPU mode, and the projection per 24-min SDR episode with `hybrid` in place of `cpu-both`. 4K HDR film: the same with `--hdr`.
  ```bash
  git add lib/tests/bench-measure.sh docs/superpowers/plans/2026-12-17-gpu-vmaf-experiment.md
  git commit -m "feat(bench): GPU measuring modes (libvmaf_cuda), results of the experiment"
  ```

### Task 4: Report and the user's decision

**Files:**
- Modify: `README.md` (status snapshot row of this experiment; the "Files not covered above" row of `lib/tests/bench-measure.sh`)

- [ ] **Step 1: Write the conclusion at the top of Results**, as numbers, against these suggested bars (the user decides; they are not rules):
  - **Speed:** `hybrid` saves at least ~25% of the projected time per episode.
  - **Same or stricter (required, D8):** every `compare` of the GPU build's `cpu-vmaf` against `gpu-vmaf` and `hybrid` reads `same` or `stricter`. One `LOOSER` fails the experiment, whatever the speed. Report how much stricter: a stricter GPU makes bigger files than today (fewer CQ levels pass), so give the average `dloss` and `dstretch` in points.
  - **Repeatable:** `same_both_runs` = `yes` for every GPU mode (the script promises the same result every time).
  - **Every 3rd frame works** on the GPU.
- [ ] **Step 2: Update the README** status snapshot ("Waiting: the user's decision on GPU measuring", with the headline numbers) and add `lib/tests/bench-measure.sh` to the files table.
- [ ] **Step 3: Commit** (`docs(plan): GPU measuring experiment, conclusion`) and **ask the user** whether to plan the change to `lib/chunk-encode.sh`. Do not start it.

## Test media

Copy each to the internal disk first. Use originals, never files already carrying the `MKV_SHRINK` tag (those are encodes already).

| # | What | Why | Blocks (START, 60 s each) |
| --- | --- | --- | --- |
| M1 | A typical **1080p SDR H.264 episode** (~24 min) from the library, not yet shrunk | What the "~1 h per episode" figure is about: the main number | 3: a dark scene, a busy/grainy action scene, a calm dialogue scene (pick by eye) |
| M2 | **Animation** (anime or cartoon), 1080p SDR | Flat colours and soft gradients: banding, so CAMBI works hardest here | 1–2 with large gradients (sky, backgrounds) |
| M3 | **4K HDR10 film**: the original 30-min Blade Runner 2049 cut on the flash drive labelled TEMP | 4K costs ~4× per frame; tests the PU21 path and `hwupload_cuda` of 10-bit frames | 14:06 and 5:05 (most banding in the HDR tests), 6:04 (closest to the quality limit) |
| — | `lib/tests/fixtures.sh` `fx_sdr`, `fx_hdr10` | Seconds-long smoke tests of the script itself | whole file (`-t 8`) |

## Results

_(Filled in on the Fedora PC.)_
