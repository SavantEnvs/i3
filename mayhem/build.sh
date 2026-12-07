#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# i3 is built with meson. Two build trees, both under /build (gitignored upstream, so
# `git clean -ffdX` removes them): build/fuzz (sanitized + SanCov, the fuzzed objects) and
# build/test (normal flags, upstream's parser test binaries + i3 for test.sh).
OUT="$SRC/build/bin"
mkdir -p "$OUT"

DEPS="libstartup-notification-1.0 xcb xcb-xkb xcb-xinerama xcb-randr xcb-shape xcb-util
      xcb-cursor xcb-keysyms xcb-icccm xcb-xrm xkbcommon xkbcommon-x11 yajl libpcre2-8
      cairo pangocairo glib-2.0 gobject-2.0"
# shellcheck disable=SC2086
DEP_CFLAGS="$(pkg-config --cflags $DEPS)"
# shellcheck disable=SC2086
DEP_LIBS="$(pkg-config --libs $DEPS) -lev -lm -lpthread"

# 1) The project, sanitized and coverage-instrumented. buildtype=plain so only our flags apply
#    (DEBUG_FLAGS after SANITIZER_FLAGS: DWARF 3).
FUZZ_CFLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -fsanitize=fuzzer-no-link"
if [ ! -f build/fuzz/build.ninja ]; then
  meson setup build/fuzz -Dbuildtype=plain -Db_lundef=false -Ddocs=false -Dmans=false \
    -Dc_args="$FUZZ_CFLAGS" -Dc_link_args="$SANITIZER_FLAGS"
fi
ninja -C build/fuzz -j"$MAYHEM_JOBS" i3 libi3.a

$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o build/fuzz/lsan_off.o

INC="-Iinclude -Ibuild/fuzz $DEP_CFLAGS -D_GNU_SOURCE -std=c11"
# i3's globals (conn, root, ...) live in src/main.c: compile it with main() renamed.
$CC $FUZZ_CFLAGS $INC -Dmain=i3_upstream_main -c src/main.c -o build/fuzz/main_nomain.o
I3_OBJS=$(ls build/fuzz/i3.p/*.o | grep -v '/src_main\.c\.o$')
# The command parser exactly as upstream's test.commands_parser builds it (-DTEST_PARSER).
$CC $FUZZ_CFLAGS $INC -DTEST_PARSER -Dmain=cmdparser_upstream_main \
  -c src/commands_parser.c -o build/fuzz/commands_parser_test.o
$CC $FUZZ_CFLAGS $INC -c src/parser_util.c -o build/fuzz/parser_util_test.o

link_both() {  # name, objects...
  local name="$1"; shift
  # shellcheck disable=SC2086
  $CC $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$@" build/fuzz/lsan_off.o \
    build/fuzz/libi3.a $DEP_LIBS -lstdc++ -o "$OUT/$name"
  # shellcheck disable=SC2086
  $CC $SANITIZER_FLAGS $DEBUG_FLAGS "$STANDALONE_FUZZ_MAIN" "$@" build/fuzz/lsan_off.o \
    build/fuzz/libi3.a $DEP_LIBS -lstdc++ -o "$OUT/$name-standalone"
}

# config `include` calls wordexp() without WRDE_NOCMD: wrap it so command substitution in a
# fuzzed config fails instead of running a shell (mayhem/harnesses/wordexp_nocmd.c).
$CC $FUZZ_CFLAGS -c mayhem/harnesses/wordexp_nocmd.c -o build/fuzz/wordexp_nocmd.o
for h in config layout; do
  $CC $FUZZ_CFLAGS $INC -c "mayhem/harnesses/fuzz_$h.c" -o "build/fuzz/fuzz_$h.o"
  # shellcheck disable=SC2086
  link_both "fuzz_$h" "build/fuzz/fuzz_$h.o" build/fuzz/wordexp_nocmd.o -Wl,--wrap=wordexp \
    build/fuzz/main_nomain.o $I3_OBJS
done
$CC $FUZZ_CFLAGS $INC -c mayhem/harnesses/fuzz_commands.c -o build/fuzz/fuzz_commands.o
link_both fuzz_commands build/fuzz/fuzz_commands.o build/fuzz/commands_parser_test.o \
  build/fuzz/parser_util_test.o

# 2) Upstream's own parser test binaries and i3 (for `i3 -C`), with the project's normal flags.
if [ ! -f build/test/build.ninja ]; then
  env -u CFLAGS -u LDFLAGS meson setup build/test -Ddocs=false -Dmans=false \
    -Dc_args="$COVERAGE_FLAGS" -Dc_link_args="$COVERAGE_FLAGS"
fi
ninja -C build/test -j"$MAYHEM_JOBS" i3 test.commands_parser test.config_parser
