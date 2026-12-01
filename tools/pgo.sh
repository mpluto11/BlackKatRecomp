#!/usr/bin/env bash
# Profile-guided optimisation for the linux-release blackkat binary.
#
# The default linux-release preset is unchanged. This script reconfigures the
# existing Release tree (build/linux-release) with -DBLACKKAT_PGO=generate|use
# and writes profiles under that tree's pgo/ (or $BLACKKAT_PGO_DIR). Only the
# runtime, IOP, launcher, and hand-written overrides are instrumented, so an
# incremental rebuild is minutes, not hours. The live binary is copied to
# $PGO_DIR/blackkat.pre-pgo before the first generate. Nothing here is committed.
#
#   tools/pgo.sh generate     configure + build the instrumented binary
#   tools/pgo.sh train        hidden runs on the four dumps (stand, walk, crab)
#   tools/pgo.sh merge        llvm-profdata merge (Clang) or no-op (GCC)
#   tools/pgo.sh use          configure + build the optimised 'use' binary
#   tools/pgo.sh all          generate, train, merge, use
#   tools/pgo.sh install      copy the 'use' binary over build/linux-release/bin/blackkat
#                             (does not overwrite /tmp/bk/checkpoint_0330)
#
# Environment:
#   PGO_BUILD_DIR   default: <repo>/build/linux-release
#   BLACKKAT_PGO_DIR  default: $PGO_BUILD_DIR/pgo
#   DUMP_DIR        default: /tmp/bk/slow1130
#   ISO             default: /mnt/Media3TB/PS2 GAMES/Pirates - Legend of Black Kat.iso
#   MC              default: /tmp/bk/vk22/mc0
#   PULSE_SINK      default: bk_cgr6  (create a null sink first)
#   TRAIN_SECS      default: 20
#
# Builds run under nice -n 19 ionice -c3. Training uses PS2X_TEST_WINDOW=hidden.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
build=${PGO_BUILD_DIR:-"$root/build/linux-release"}
pgo=${BLACKKAT_PGO_DIR:-"$build/pgo"}
dump_dir=${DUMP_DIR:-/tmp/bk/slow1130}
iso=${ISO:-"/mnt/Media3TB/PS2 GAMES/Pirates - Legend of Black Kat.iso"}
mc=${MC:-/tmp/bk/vk22/mc0}
game_src="$root/game"
bin_out="$build/bin/blackkat"
train_secs=${TRAIN_SECS:-20}
jobs=${PGO_JOBS:-0}
sink=${PULSE_SINK:-bk_cgr6}

cmake_base=(
  -S "$root" -B "$build" -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_COMPILER=clang
  -DCMAKE_CXX_COMPILER=clang++
  -DCMAKE_EXPORT_COMPILE_COMMANDS=ON
  -DPS2X_BUILD_STUDIO=OFF
  -DPS2X_BUILD_TEST=OFF
  -DBKR_ENABLE_LTO=OFF
  -DBLACKKAT_PGO_DIR="$pgo"
  -DBLACKKAT_PGO_FILE="$pgo/default.profdata"
)

nbuild() {
  mkdir -p "$build" "$pgo"
  if [[ -x "$bin_out" && ! -e "$pgo/blackkat.pre-pgo" ]]; then
    cp -a "$bin_out" "$pgo/blackkat.pre-pgo"
    echo "Backed up current binary to $pgo/blackkat.pre-pgo"
  fi
  echo "=== cmake $* ==="
  nice -n 19 ionice -c3 cmake "${cmake_base[@]}" "$@"
  echo "=== ninja blackkat ==="
  if [[ "$jobs" == "0" ]]; then
    nice -n 19 ionice -c3 cmake --build "$build" --target blackkat
  else
    nice -n 19 ionice -c3 cmake --build "$build" --target blackkat -j "$jobs"
  fi
}

cmd_generate() {
  nbuild -DBLACKKAT_PGO=generate
  echo "Instrumented binary: $bin_out"
}

cmd_merge() {
  mkdir -p "$pgo"
  # GCC writes .gcda next to objects / in BLACKKAT_PGO_DIR; nothing to merge.
  local raw
  raw=$(find "$pgo" -name '*.profraw' 2>/dev/null | wc -l)
  if [[ "$raw" -eq 0 ]]; then
    if find "$pgo" -name '*.gcda' 2>/dev/null | grep -q .; then
      echo "GCC profiles present in $pgo; no merge step."
      return 0
    fi
    echo "No .profraw files in $pgo. Did tools/pgo.sh train run?" >&2
    exit 1
  fi
  local pd
  pd=$(command -v llvm-profdata)
  echo "=== llvm-profdata merge ($raw raw files) -> $pgo/default.profdata ==="
  # Paths may contain spaces (e.g. "PS2 recomps"); collect in an array.
  local -a raws
  mapfile -d '' raws < <(find "$pgo" -name '*.profraw' -print0)
  nice -n 19 ionice -c3 "$pd" merge -output="$pgo/default.profdata" "${raws[@]}"
  ls -lh "$pgo/default.profdata"
}

cmd_use() {
  if [[ ! -f "$pgo/default.profdata" ]] && ! find "$pgo" -name '*.gcda' 2>/dev/null | grep -q .; then
    echo "Missing $pgo/default.profdata (and no GCC .gcda). Run train + merge first." >&2
    exit 1
  fi
  nbuild -DBLACKKAT_PGO=use -DBLACKKAT_PGO_FILE="$pgo/default.profdata"
  echo "PGO-use binary: $bin_out"
}

# One hidden training run. Uses a throwaway cwd/game like /tmp/bk/slow1130/run.sh.
train_one() {
  local tag=$1 dump=$2 secs=$3; shift 3
  if /usr/bin/pgrep -x blackkat >/dev/null; then
    echo "GAME RUNNING - abort train $tag" >&2
    exit 9
  fi
  if [[ ! -x "$bin_out" ]]; then
    echo "missing instrumented binary $bin_out" >&2
    exit 1
  fi
  if [[ ! -f "$dump" ]]; then
    echo "missing dump $dump" >&2
    exit 1
  fi
  local P=$dump_dir
  local G=$P/game_pgo_$tag
  local C=$P/cwd_pgo_$tag
  rm -rf "$G" "$C"
  mkdir -p "$G" "$C/mc0" "$C/mc1" "$P/shots" "$pgo"
  local f b
  for f in "$game_src"/*; do
    b=$(basename "$f")
    case "$b" in mc0*|mc1) ;; *) ln -s "$f" "$G/$b";; esac
  done
  cp -a "$mc" "$G/mc0"
  mkdir -p "$G/mc1"
  for f in "$root"/*; do
    b=$(basename "$f")
    case "$b" in *.txt|*.bak|*.bin|mc0|mc1) ;; *) ln -s "$f" "$C/$b";; esac
  done
  cd "$C" || exit 1
  echo "=== train $tag secs=$secs dump=$(basename "$dump") extras=$* ==="
  # %p_%m: unique filename. The instrumented binary flushes the profile on
  # SIGTERM/SIGINT (and before std::_Exit); timeout therefore collects .profraw.
  LLVM_PROFILE_FILE="$pgo/${tag}_%p_%m.profraw" \
  env -u PS2X_SAVESTATE_PATH -u KEYS -u BURST \
    PS2X_TEST_WINDOW=hidden \
    PS2X_HOST_AUDIO=1 PULSE_SINK="$sink" PIPEWIRE_NODE="$sink" SDL_AUDIODRIVER=pulse \
    PS2X_GS_GPU=1 PS2X_IOP_QUANTUM=32 \
    PS2X_GS_BACKEND=vulkan PS2X_VK_SCALE=3 PS2X_GS_SCALE=1 \
    PS2X_VK_AA=off PS2X_VK_TEXT_FILTER=sharp PS2X_VK_RIPPLE=0.4 PS2X_VK_FONT=imfell \
    BLACKKAT_WIDESCREEN=1 \
    PS2X_SAVESTATE_LOAD="$dump" \
    PS2X_TICK=60 BLACKKAT_FRAMELOG=1 PS2X_PROF=1 \
    "$@" \
    nice -n 19 ionice -c3 timeout -k 5 "$secs" "$bin_out" "$G/SLUS_203.65" "$iso" \
    > "$P/pgo_${tag}.log" 2>&1 || true
  echo "--- $tag ---"
  grep -E '\[savestate\] loaded|\[framelog\]|\[prof\] t=5 |\[prof\] t=10 |\[keyscript\]' "$P/pgo_${tag}.log" | tail -20 || true
  echo "profraw now: $(find "$pgo" -name '*.profraw' | wc -l) files"
}

cmd_train() {
  local d4690=$dump_dir/dump_4690.bkss
  local d1061=$dump_dir/dump_1061.bkss
  local d2687=$dump_dir/dump_2687.bkss
  local d2863=$dump_dir/dump_2863.bkss
  train_one 4690stand "$d4690" "$train_secs"
  train_one 4690walk "$d4690" "$((train_secs + 4))" BLACKKAT_KEYSCRIPT="2000:right:${train_secs}000"
  train_one 1061crab "$d1061" "$train_secs"
  train_one 1061crabwalk "$d1061" "$((train_secs + 4))" BLACKKAT_KEYSCRIPT="2000:right:${train_secs}000"
  train_one 2687stand "$d2687" "$train_secs"
  train_one 2863stand "$d2863" "$train_secs"
}

cmd_install() {
  local dest="$root/build/linux-release/bin/blackkat"
  if [[ ! -x "$bin_out" ]]; then
    echo "missing $bin_out" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$dest")"
  # Never touch /tmp/bk/checkpoint_0330; that stays the restore point.
  cp -a "$bin_out" "$dest"
  echo "Installed $bin_out -> $dest"
  ls -lh "$dest"
}

cmd_all() {
  cmd_generate
  cmd_train
  cmd_merge
  cmd_use
}

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

cmd=${1:-}
shift || true
case "$cmd" in
  generate) cmd_generate "$@" ;;
  train) cmd_train "$@" ;;
  merge) cmd_merge "$@" ;;
  use) cmd_use "$@" ;;
  install) cmd_install "$@" ;;
  all) cmd_all "$@" ;;
  -h|--help|help|"") usage; exit 0 ;;
  *) echo "unknown command: $cmd" >&2; usage; exit 2 ;;
esac
