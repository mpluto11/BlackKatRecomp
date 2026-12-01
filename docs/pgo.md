# Profile-guided optimisation

The `linux-release` CMake preset is unchanged. PGO is opt-in via `BLACKKAT_PGO=generate` or `BLACKKAT_PGO=use`, plus a profile directory. The default compiler on Linux is Clang; the same options also accept GCC and pick the matching flags.

## CMake

```bash
# Instrumented incremental rebuild of the existing linux-release tree
# (Clang writes .profraw under the profile dir; GCC writes .gcda)
cmake --preset linux-release -DBLACKKAT_PGO=generate
cmake --build --preset linux-release --target blackkat

# After training and, for Clang, llvm-profdata merge:
cmake --preset linux-release -DBLACKKAT_PGO=use \
  -DBLACKKAT_PGO_FILE=$PWD/build/linux-release/pgo/default.profdata
cmake --build --preset linux-release --target blackkat
```

Cache variables:

- `BLACKKAT_PGO` — empty (off), `generate`, or `use`
- `BLACKKAT_PGO_DIR` — raw profile directory, default `${CMAKE_BINARY_DIR}/pgo`
- `BLACKKAT_PGO_FILE` — merged Clang `.profdata` for `use`, default `${BLACKKAT_PGO_DIR}/default.profdata`

Flags apply only to `ps2_runtime`, `ps2_iop`, `blackkat_launcher`, `src/main.cpp`, and `src/overrides/blackkat_slus_20365.cpp` — not the ~37k generated EE functions, so a rebuild of an existing `linux-release` tree is incremental. `tools/pgo.sh` defaults to that tree and copies the current binary to `$BLACKKAT_PGO_DIR/blackkat.pre-pgo` before the first generate. A fresh build directory still has to compile every generated file once (without instrumentation) and is much slower.

## Helper script

`tools/pgo.sh` runs the same steps under `nice -n 19 ionice -c3`, trains with a hidden window, and keeps profiles out of `$HOME`:

```bash
# Needs a Pulse null sink (e.g. pactl load-module module-null-sink sink_name=bk_cgr6)
# and the four savestates in $DUMP_DIR (default /tmp/bk/slow1130).
tools/pgo.sh all        # generate, train, merge, use
tools/pgo.sh install    # copy use-binary to build/linux-release/bin/blackkat
```

Training coverage: dump_4690 stand and a right-walk, dump_1061 crab stand and walk, dump_2687 stand, dump_2863 stand. Override `DUMP_DIR`, `ISO`, `MC`, `TRAIN_SECS`, `PULSE_SINK`.

The process finishes with `std::_Exit` and training is stopped with `timeout` (SIGTERM), both of which skip atexit dumps. `src/main.cpp` flushes Clang `__llvm_profile_write_file` / GCC `__gcov_dump` on SIGINT/SIGTERM and just before `_Exit`.

`tools/pgo.sh install` is a no-op when the build tree is already `build/linux-release` (the default). It never touches `/tmp/bk/checkpoint_0330`, which remains the restore point for the pre-PGO Release binary. The pre-generate copy is `$BLACKKAT_PGO_DIR/blackkat.pre-pgo`.

## Profiles and git

`*.profraw`, `*.profdata`, and everything under `build/` are gitignored. Do not copy profiles into the repo or `$HOME`.

## Installing a use binary

Only replace `build/linux-release/bin/blackkat` with the use binary when measurements show a clear, stable win (same protocol as `tools/pgo.sh train`: hidden window, `PS2X_PROF=1`, `BLACKKAT_FRAMELOG=1`, no `PS2X_VU1_BC_CHECK` for the perf compare). Keep `/tmp/bk/checkpoint_0330/blackkat` as the restore point; `tools/pgo.sh` also copies the pre-generate binary to `$BLACKKAT_PGO_DIR/blackkat.pre-pgo`.

Runtime-only PGO (the default of this option: runtime, IOP, launcher, overrides — not the ~37k generated EE files) is typically a few percent on VU1 at most when flip is already capped at 30, not the 8–13% rac-rs saw on a full-profile build. A 2026-12-01 train on the four dumps produced a use binary with `PS2X_VU1_BC_CHECK=1` at 0 mismatches over 80k–140k runs, but no clear CPU or flip win against the pre-PGO Release binary, so it was not installed. The use binary was kept as `$BLACKKAT_PGO_DIR/blackkat.pgo-use` for later A/B. To retry after a longer train, or to instrument the generated EE tree as well (a fresh build directory, ~90 min × two stages), change `bkr_apply_pgo()` in `CMakeLists.txt` and budget accordingly.

