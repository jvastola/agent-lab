# The remote Mac ("air")

Second MacBook Air used for training, evals, model downloads and hosting Inkling. Reached as `ssh air`
(Thunderbolt Bridge; `~/.ssh/air-addr.sh` finds its link-local address). Read this before putting
anything big on it: the disk is nearly full and several mistakes below cost hours.

| | |
|---|---|
| Machine | MacBook Air M1 (MacBookAir10,1), 16 GB, macOS 26.2, 460 GB disk |
| User / home | `johnathan`, `/Users/johnathan` |
| Runs | `jobq.sh run` worker (GPU queue), `dashboard.py :8765`, Inkling LaunchAgent (`inkling_host.sh`) |
| GPU limit | **must be the macOS default** (see lesson 11); `inkling_host.sh undo` resets it and removes the LaunchDaemon |

## Storage audit (2026-12-01)

Disk: 400 GiB used, **24 GiB free (95%)**.

| Where | Size | What it is |
|---|---:|---|
| `~/.cache/huggingface/hub` | 206 GB | 92 repos from `models.txt` + Inkling + a stray Gemma GGUF. Files live in the shared `hub/blobs/` store; no orphaned blobs |
| `~/Documents` | 33 GB | `GodotPhysicsRig 2.zip` 8.0, `untitled folder` (x1rig variants, no git) 7.9, `scene-tree-(copy)` 7.9, others |
| `~/.Trash` | 28 GB | ~24 GB of GodotPhysicsRig copies/zips/builds, old Godot.app, apks |
| `~/Library` | 25 GB | Android SDK 8.1, Caches 6.3, Godot app data 3.8 |
| `~/corpora.noindex` | 23 GB | training corpora (linux 8.3, lean4 5.8, godot 5.0, rust 1.5, ...) |
| `~/.ollama` | 8.9 GB | `gemma4` / `gemma4-instruct` (one 8.9 GB blob) |
| `~/projects/GodotPhysicsRig` | 8.5 GB | **live work: 19 unpushed commits, 113 uncommitted changes** |
| `~/chat-sources.noindex` | 6.5 GB | mirror of this Mac's chat sources (`remote.sh sync-chat`) + `archive/` |
| `~/.cache/uv`, `~/.gradle` | 3.6 + 3.6 GB | caches |
| `~/Downloads` | 3.5 GB | installers (two identical Discord dmgs, Quest Hub dmg + zip, Blender, Godot templates) |
| `~/nanogpt-chat` | 3.2 GB | `.venv` 1.8, `out` (v1) 0.3, `data-v3` 0.3, `shards-*` 0.5, `out-v3` 0.2 |
| `~/Desktop/dotfiles` | 2.1 GB | old `~/.claude` + `~/.codex` backup; the new parts are now in `~/chat-archive` |
| Homebrew | ~3.7 GB | leftovers from a failed oMLX install (below) + 1.2 GB download cache |

Duplication inside the HF cache:
- **`pytorch_model.bin` next to `.safetensors`** (same weights twice): 8.3 GB across 16 repos, e.g.
  clip-vit-large 1.7, mms-300m aligner 1.3, owlv2 0.6, clap 0.6, clipseg 0.6, grounding-dino 0.7.
  Cause: `fetch_models.sh` excluded ONNX/GGUF/etc. but not `.bin`. **Fixed**: it now skips
  `pytorch_model*.bin` when the repo has `.safetensors`.
- **Dia-1.6B**: `.pth` + `.safetensors` (6.4 GB each; `pytorch_model.bin` links to the `.pth` blob).
  Which one the runtime loads needs checking before deleting either.
- **`unsloth/gemma-4-12b-it-GGUF`** 15.7 GB: not in `models.txt`, two revisions (7.1 + 7.4 GB) and three
  abandoned `.downloadInProgress` files (0.9 GB) from June. Ollama has its own, different Gemma 4 (8.9 GB).
- Only 0.8 GB is shared between repos, so nothing else to dedupe there.

## Cleanup log (2026-12-01)

Free space 24 GB → 47 GB with backups in place; emptying the Trash (31 GB) is left for you to run.
- HF cache: 16 `pytorch_model*.bin` duplicates removed (8.3 GB). Dia untouched.
- HF cache: **the whole `unsloth/gemma-4-12b-it-GGUF` was removed (15.7 GB), not one revision as planned.**
  Its `refs/main` pointed at `3f09de2`, an abandoned June download with no snapshot, and the script
  kept only `main`'s files. Re-download with `hf download unsloth/gemma-4-12b-it-GGUF <file>` if wanted.
- Homebrew: oMLX leftovers autoremoved (llvm, rust, python@3.11, z3, libgit2, libssh2, pkgconf), tap removed,
  cache cleaned. App caches cleared (Kiro ShipIt, Quest Hub updater, Firefox cache2).
- Moved to Trash: `Desktop/dotfiles`, installers of installed apps (Blender, Codex, Discord ×2, Quest Hub dmg + zip).
- Not done: `uv cache prune` (queue jobs hold the uv lock; run it when `jobq` is idle).

GodotPhysicsRig backups now live in `~/Backups/GodotPhysicsRig/` on the Air:
- `GodotPhysicsRig-2026-12-01-23de7404.zip`: full copy of this Mac's repo **including `.git` (19 unpushed
  commits, stashes) and gitignored files** (LiveKit/voxel binaries, apks, Nakama Postgres data, profile
  captures, hospital captures). Left out only what rebuilds: `.godot/`, Rust `target/`, `node_modules`,
  `.venv*`, `android/build/build`, `android/build/.gradle`.
- `trash-salvage-2026-12-01.zip` (0.43 GB): every file from the 5 old copies in the Trash (Feb–Jun 2026,
  ~24 GB) that is in neither the current repo nor git history, by source, plus the 5 distinct old
  `libgodot_livekit.dylib` builds. Everything else in those copies was redundant.

## Cleanup plan

Expected free space before the cleanup: 24 GB, **~75 GB after tier 1**, ~100+ GB after tier 2.

**Tier 1: safe (regenerable, superseded, or duplicates). About 50 GB.**

| Action | Frees |
|---|---:|
| Empty `~/.Trash` | 28 GB |
| `rm` the 16 `pytorch_model*.bin` duplicates (blob + snapshot link) except Dia | 8.3 GB |
| `brew autoremove` (llvm, rust, python@3.11, z3, libgit2, libssh2, pkgconf; nothing else uses them) + `brew untap jundot/omlx` + `brew cleanup -s` | ~3.7 GB |
| `uv cache prune` | up to 3.6 GB |
| Delete the Gemma GGUF partials and its older revision (keep one) | 8.0 GB |
| `~/Desktop/dotfiles` (new transcripts saved in `~/chat-archive/dotfiles-2026-08`; the rest duplicates `chat-sources`) | 2.1 GB |
| Installers in `~/Downloads` for apps already installed | ~2.5 GB |
| App caches: Kiro ShipIt 1.0, Quest Hub updater 0.7, Firefox 1.5 | ~3 GB |

**Tier 2: needs a decision first.**
- `Documents/scene-tree-(copy)` (7.9 GB): an April clone with **1 unpushed commit and 18 dirty files**.
  Push or save the patch, then delete.
- `Documents/GodotPhysicsRig 2.zip` (8.0 GB, Aug 7) and `Documents/untitled folder` (7.9 GB of x1rig
  variants, not in git): keep only if those rig versions matter.
- Gemma 4 twice (Ollama 8.9 GB + GGUF 7.4 GB): keep one runtime's copy.
- Dia `.pth` vs `.safetensors` (6.4 GB) once the loader is known.
- `nanogpt-chat/out` and `data` (v1, 0.4 GB): superseded by `out-v3`/`data-v3` unless a queued job uses them.

**Keep:** `projects/GodotPhysicsRig` (push those 19 commits!), `corpora.noindex`, `chat-sources.noindex`,
the Inkling model, Android SDK + `.gradle` (Quest builds), `nanogpt-chat`.

## Lessons (don't repeat these)

1. **Homebrew `python@3.11` is broken on macOS 26.2**: its `pyexpat` needs a newer `/usr/lib/libexpat`
   (`_XML_SetAllocTrackerActivationThreshold`), so `ensurepip` fails and so does every formula that
   builds a venv (e.g. `jundot/omlx`). Install Python tools with `uv tool install --managed-python`.
2. **`pgrep -f NAME` inside a `bash -c` job matches the job itself.** The queue job
   `until ! pgrep -f fetch_models.sh; do sleep 30; done; ...` waited on itself for 6.5 h and blocked the
   whole `jobq`. Use `pgrep -f '[f]etch_models.sh'` or wait on a pid file.
3. **Pushing code to the remote mid-run doesn't change the running process.** `ablate.py run` crashed in
   `report()` (KeyError `fp32_chat_agent`) on code that was already fixed on disk. All runs were saved;
   `uv run python ablate.py report` rebuilt `ablations/REPORT.md`.
4. **New HF cache layout**: weights live in `~/.cache/huggingface/hub/blobs/` and repos only hold links.
   `du` on a `models--*` folder shows a few KB; measure with `du -shL .../snapshots`.
5. **`remote.sh sync-chat` mirrors with `--delete`**: anything added inside `chat-sources/claude-projects`
   or `codex-sessions` on the Air is wiped. Extra transcripts go in `~/chat-archive/<name>/` on this
   Mac (synced to `chat-sources/archive/`), which `prepare.py` reads by default.
6. **The GPU is single-tenant at 16 GB.** Inkling (12.7 GiB) yields to `train/ablate/sft.py` and to any
   running or pending `jobq` job; don't start other model servers next to training.
7. **Codex ≥ 0.172 rejects `--profile X`** while `~/.codex/config.toml` still has `[profiles.*]` tables.
   Profiles are now `~/.codex/<name>.config.toml` files.
8. **HF cache deletes: never trust `refs/main` alone.** It can point at a revision that was never fully
   downloaded. Delete per file, then remove only blobs that no remaining snapshot links to. Removing a
   snapshot link frees nothing by itself: each repo's `blobs/` keeps its own link to the shared blob.
9. **Gitignored native binaries are the fragile part of GodotPhysicsRig.** The Air's Trash held
   `libgodot_livekit.dylib` 10 times (5 distinct builds, Dec 2025 to Feb 2026; the Feb 21 build trashed 5×
   in 40 min while swapping plugin builds). Those builds existed nowhere else. Before replacing a plugin
   binary, copy the old one to `~/Backups/GodotPhysicsRig/plugins/<name>-<date>-<sha12>`. The repo also
   carries two different LiveKit dylibs (`addons/` Sep 27, `multiplayer/plugins/` Jul 14).
10. **Whole-project copies are mostly redundant.** 5 copies (~24 GB) held only 0.43 GB that wasn't in
    the current repo or git history. Keep one dated full zip including `.git` and gitignored files,
    minus caches, instead of copying the folder around.
11. **Never raise `iogpu.wired_limit_mb` globally on a 16 GB Mac.** Kernel panic 2026-12-01 15:22
    ("watchdog timeout: no checkins from watchdogd in 91 seconds"): with the cap at 14336 MB for Inkling,
    the MLX SFT job (`run_sft.sh mix`) wired exactly 14,336 MB; system wired 15.4 GiB, free 14 MB,
    `memoryPressure: False` (wired memory is invisible to the compressor and jetsam), so the OS starved
    and the watchdog rebooted it. The cap applies to every GPU process, not just the one you raised it for,
    and the boot-time LaunchDaemon made it permanent. Keep the macOS default (~2/3 of RAM). Models whose
    weights need more than that (Inkling-2-Mini, 12.7 GiB) don't belong on a 16 GB Mac.
12. **Size SFT examples in tokens with the trainer's own template, never in characters.** `build_sft.py`
    windowed by characters (up to 9,000) while training cut at 2,048 tokens; code and tool output tokenize
    densely, so 18 `personal` and 8 `mix` examples had their whole reply truncated away. With
    `--batch-size 1` that batch's loss is `sum / ntoks` = 0/0 = NaN, one NaN gradient poisons the LoRA
    adapter, and every later step is NaN (`personal` val loss was NaN at step 1; both runs were wasted,
    `personal` scored gsm8k 0.0). `build_sft.py` now ends with `Cleaner` (token-exact fit, min target
    tokens, dedup); `--clean-existing` re-cleans data in place. Tool-call-only replies were *not* the
    problem: their targets render fine.
13. **Check how established trainers handle a problem before building a fix.** Axolotl already filters
    "long sequences" and "samples with zero trainable tokens"; LLaMA-Factory budgets truncation so the
    response survives; `mlx_lm` warns "Some sequences are longer than N tokens". On MLX we keep
    `mlx_lm_lora`, so the guards live in our wrappers: `posttrain/check_sft.py` (preflight, run by
    `run_sft.sh`) and `posttrain/mlx_capped.py` (per-process memory/cache caps, and it clamps the trainer's
    own `mx.set_wired_limit(max_recommended_working_set_size)` call, `sft_trainer.py:459`, which is how the
    panic job asked for exactly 14,336 MB). Queue: `jobq.sh` is a weaker pueue (no persistence across
    reboots); migrate with `brew install pueue && brew services start pueue`, then a `gpu` group with one
    slot (`pueue group add gpu && pueue parallel 1 -g gpu`).
