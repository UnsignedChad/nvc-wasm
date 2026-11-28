#!/bin/bash
# nvc-wasm top-level build.
#
# Requires:
#   - emsdk installed and active (source emsdk_env.sh)
#   - autotools (autoreconf / automake / autoconf), flex, bison
#   - the 3rdparty/nvc submodule initialised
#
# Produces build/wasm/bin/nvc{.js,.wasm}, runnable via Node:
#   node build/wasm/bin/nvc -L build/wasm/lib -a foo.vhd -e foo -r
#
# NVC_WASM_THREADS=0 ./build.sh builds without Emscripten pthreads into
# build/wasm-nothreads instead (nvc then runs single-threaded and the
# module does not need SharedArrayBuffer).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
NVC="$ROOT/3rdparty/nvc"
BUILD="$ROOT/build/wasm"
THREADS="${NVC_WASM_THREADS:-1}"
[ "$THREADS" = 0 ] && BUILD="$ROOT/build/wasm-nothreads"
DEPS="$ROOT/build/wasm-deps"

if ! command -v emcc >/dev/null 2>&1; then
   echo "error: emsdk environment is not active (emcc not on PATH)" >&2
   echo "       run: source /path/to/emsdk/emsdk_env.sh" >&2
   exit 1
fi

if [ ! -f "$NVC/configure.ac" ]; then
   echo "error: $NVC/configure.ac not found; did you 'git submodule update --init 3rdparty/nvc'?" >&2
   exit 1
fi

# 1. Apply the nvc-wasm patch (idempotent).
cd "$NVC"
if ! git apply --check --reverse "$ROOT/patches/nvc-wasm.patch" >/dev/null 2>&1; then
   echo "[1/5] applying patches/nvc-wasm.patch"
   git apply "$ROOT/patches/nvc-wasm.patch"
else
   echo "[1/5] patch already applied"
fi

# 2. Generate src/jit/wasm_symtab.c from symbols.txt.
echo "[2/5] generating wasm symbol lookup table"
"$ROOT/scripts/gen_wasm_symtab.sh" "$NVC"

# 3. Build wasm-compatible deps (libzstd, stub libffi).
echo "[3/5] building wasm dependencies"
PREFIX="$DEPS" "$ROOT/scripts/build_deps.sh"

# 4. autoreconf + emconfigure.
echo "[4/5] configuring nvc for wasm32-emscripten"
cd "$NVC"
# Always re-run autogen: upstream's committed Makefile.in can lag the .am
# files (e.g. the deleted nvc.{08,19} ieee_support targets in 1.21-devel),
# and the stale rules cause make to fail looking for nonexistent sources.
./autogen.sh
mkdir -p "$BUILD"
cd "$BUILD"
if [ ! -f Makefile ]; then
   if [ "$THREADS" = 0 ]; then
      # Non-empty values make AX_PTHREAD accept Emscripten's pthread stubs
      # instead of adding -pthread.
      export PTHREAD_CFLAGS="-DNVC_WASM_NO_THREADS" PTHREAD_LIBS=" "
   fi
   # The default 64 KB stack is too small for deeply recursive designs
   # (e.g. nvc's regression test vests12 fails with "Maximum call stack
   # size exceeded"); 4 MB is enough.
   zlib_CFLAGS="-sUSE_ZLIB=1" zlib_LIBS="-sUSE_ZLIB=1" \
   libffi_CFLAGS="-I$DEPS/include"  libffi_LIBS="-L$DEPS/lib -lffi" \
   libzstd_CFLAGS="-I$DEPS/include" libzstd_LIBS="-L$DEPS/lib -lzstd" \
   ac_cv_func_fpurge=no ac_cv_func_gettid=no ac_cv_func_tcgetwinsize=no \
   emconfigure "$NVC/configure" \
      --disable-llvm --without-system-cc --disable-lto \
      --host=wasm32-unknown-emscripten \
      CFLAGS="-O2 -sUSE_ZLIB=1" \
      LDFLAGS="-sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=64MB -sMAXIMUM_MEMORY=2GB -sSTACK_SIZE=4MB -sNODERAWFS=1 -sEXIT_RUNTIME=1"
fi

# 5. Build. The compiler itself is built in parallel; the standard
# library must then be built serially: every library unit runs bin/nvc,
# which serialises access to the work library with flock(), but under
# NODERAWFS flock() is a no-op, so parallel runs corrupt the _index
# files ("ZSTD decompress failed", "not a valid compressed data file").
# Generated headers (BUILT_SOURCES) are not prerequisites of bin/nvc, so
# name them explicitly.
echo "[5/5] building nvc.wasm and standard library"
BUILT_SOURCES=$(make -s -f Makefile \
   -f <(printf 'print-built-sources:\n\t@echo $(BUILT_SOURCES)\n') \
   print-built-sources)
emmake make -j"$(nproc)" $BUILT_SOURCES bin/nvc
emmake make -j1

if [ -f bin/nvc.wasm ]; then
   echo
   echo "built: $BUILD/bin/nvc.wasm"
   echo "run:   node $BUILD/bin/nvc -L $BUILD/lib -a your.vhd -e top -r"
else
   echo "build failed" >&2
   exit 1
fi
