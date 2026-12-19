# mkv-shrink: fewer and faster CQ tries, an experiment

> **Status 2026-12-19: done; decided.** Secant saves 19-25% of the time
> with the same CQ on every block; overlapping the GPU encode with the CPU
> measuring saves little or nothing. The user's decision: the secant search
> goes into `ce_search` (`lib/chunk-encode.sh`), no overlap. In the bench the
> former search is now called `steps`; the secant strategy calls
> `ce_secant_next`, and replaying both runs with `--cached` through it gave
> the same tries, in the same order, on all 34 blocks. Results at the end.

**Goal:** Find out, with numbers, how much of mkv-shrink's time per episode
(~40 min, almost all of it tries: one NVENC encode and one measuring of a
1-minute block at one CQ) a different CQ search, or running the GPU encode
and the CPU measuring at the same time, would save. The plan ends at a
decision the user makes, **not** at a change to `mkv-shrink.sh`.

**Architecture:** `lib/tests/bench-search.sh` runs mkv-shrink's own block
code (`lib/chunk-encode.sh`: `ce_scan`, `ce_plan`, `ce_encode`, `ce_try`)
with the script's NVENC options and default limits on real files, and
replays several search strategies block by block, each from its own previous
choice. Every try is measured once and cached, so a strategy is charged for
every CQ it asks for, but the machine measures only the union. With
`--overlap` it also times a block's first encode run during the block's
self-score. `--replay` checks its copy of the current search against an
mkv-shrink work folder.

**Spec:** the conversation of 2026-12-18/19.

## Decisions (the spec)

| # | Decision |
| --- | --- |
| D1 | Strategies: **current** (`ce_search`: start at the previous block's CQ, steps of 2, then 1), **binary** (CQ 4-32, no warm start, ~5 tries always), **secant** (from the previous block's CQ, predicts where the try's ratio crosses 1 with a line on log(ratio) through the two tries nearest the crossing; stops when a pass sits next to a fail). |
| D2 | The **ratio** of a try is the largest of loss/`--max-loss`, worst-2-s/`--max-low-loss` and banding/its limit: a try passes when it is ≤ 1, exactly as `ce_try` decides. log(ratio) rises nearly evenly with CQ (smoke test and E22's recorded tries); ratio itself bends upwards, and a straight line on it overshot. |
| D3 | Two encodes at once do not help: the GTX 1650 Ti has one NVENC engine, at 100% during an encode. What can overlap is the **GPU encode with the CPU measuring**: (1) the first try's encode during the self-score, no wasted work; (2) the next try's encode during the current try's measuring, a guess. Timed: one encode and one self-score apart and at once. |
| D4 | Material: **Demon Slayer S01E23** (1080p SDR H.264 Blu-ray, every block) and **Blade Runner 2049**, 5:00-15:00 of the 30-min test cut (4K HDR10 + Dolby Vision, measured as `--hdr`). Copy-on-write copies in `temp/bench-search/src/`; nothing is written beside the originals. |
| D5 | The machine runs nothing else meanwhile (the Demon Slayer run is stopped), or the times mean nothing. |
| D6 | A strategy that chooses a different CQ than the current search is not wrong in itself (scores are not always in order with CQ: the test clip scored better at CQ 11 than at 10): the difference in size is reported. |

## Checks done before the runs

- `--replay` on E22's work folder (4 blocks of the stopped run): the copy of the current search asks for the same CQs, in the same order, and chooses the same CQ as mkv-shrink (23, 23, 14, 24) on every block.
- Smoke test on the synthetic clip (`fx_sdr`, one 20 s block): all three choose CQ 26; current 6 tries, binary 5, secant 4 (6 with a straight line on ratio, hence D2).

## Results

Runs: E23 (24 blocks) took 1 h 26 min, the Blade Runner stretch (10 blocks)
3 h 10 min, both measuring the union of every strategy's tries. Raw data in
`temp/bench-search/{ds-e23,br}/results.tsv`, not committed.

**Every strategy chose the same CQ on all 34 blocks**, so the files are the
same size (E23 1053.1 MB, BR 1450.6 MB): only the time differs.

Time is the sum of the strategy's tries (encode + measuring) plus the
blocks' self-scores (405 s for E23, 879 s for BR), the same for all.

| | E23 tries | E23 time | BR tries | BR time |
| --- | --- | --- | --- | --- |
| current | 86 | 45.5 min | 46 | 114.1 min |
| binary | 120 | 62.8 min (+38%) | 50 | 123.8 min (+9%) |
| **secant** | **66** | **36.8 min (-19%)** | **33** | **85.4 min (-25%)** |

- **Binary** always pays ~5 tries; the current search starts at the previous
  block's CQ, which is usually right or one step off, and finishes in 3.
- **Secant** takes 2-3 tries on most blocks, and gains most where the CQ
  moves: BR's blocks go 31, 28, 24, 21, 27, ..., where the current search
  walks in steps of 2 (BR block 1, from CQ 20 to 31: 8 tries against 5).
  Its weak spot: BR block 10 (19 and 21 pass, the line jumps to 29, a fail,
  then 23, 25, 26), 6 tries, as many as the current search.
- Measuring is the slow part: about 1.8x (E23) and 2.4x (BR) the encode
  time, on the CPU.

**Overlap (D3) does not pay.** The first encode run during the self-score:

| | encode alone + self alone | together | saved |
| --- | --- | --- | --- |
| E23, 24 blocks | 633 s | 534 s | 98 s (1.6 min an episode) |
| BR, 10 blocks | 1271 s | 1278 s | -7 s (slower) |

The NVENC encode is not GPU-only: decoding the source and converting its
pixels run on the CPU too, and compete with libvmaf for the same 12
threads (the runs sat at 9-10 cores busy). At 4K the two together take as
long as one after the other. Option (2), the next try's encode during the
current try's measuring, meets the same wall: on E23 it could hide at most
~40% of the later encodes, ~3 min an episode with secant, minus the
encodes thrown away on wrong guesses, for a pipeline in the search.

**Not tried, an idea only:** decoding on the GPU (NVDEC) for the encode
would free CPU for the measuring, and could make overlap pay.

**For the decision:** secant in `ce_search` (with the floor, the ±8 cap
and the bracket of D1, and mkv-shrink's tests), no overlap. Or keep the
current search, simpler, and ~20% slower.
