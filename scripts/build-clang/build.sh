#!/usr/bin/env bash
#
# Build the std::embed-patched clang/LLVM toolchain for common platforms.
#
# The LLVM source is a llvm-project checkout that already contains the
# std::embed implementation (default: ~/llvm-toolchain). That is the
# `std-embed` branch of github.com/alexios-angel/llvm-project, which carries
# the four std::embed/std::fetch patches on top of upstream main; this script
# clones it if LLVM_SRC does not exist.
#
# It used to say "apply patches/0002-... onto upstream ced9fa3584...". Do not:
# that base is thousands of commits stale and three patches short. The
# patches/ directory is the record of what the branch contains, not the way to
# reconstruct it.
#
# Native builds (run on the machine you are targeting):
#   ./build.sh native            autodetect host: linux-x86_64, linux-aarch64,
#                                macos-arm64 or macos-x86_64
#   ./build.sh macos-universal   macOS only: one arm64+x86_64 fat toolchain
#
# Cross builds (run on Linux/WSL x86_64):
#   ./build.sh linux-aarch64     needs: sudo apt install g++-aarch64-linux-gnu
#   ./build.sh windows-x86_64    needs: sudo apt install mingw-w64
#
# Native Windows/MSVC builds: use build.ps1 instead.
#
# Environment overrides:
#   LLVM_SRC        llvm-project checkout            (default: ~/llvm-toolchain)
#   BUILD_ROOT      where build trees go             (default: $LLVM_SRC/build-dist)
#   DIST_DIR        install trees + archives go here (default: <embed repo>/dist)
#   JOBS            compile parallelism              (default: all cores)
#   LINK_JOBS       link parallelism; links are RAM-hungry, ~4 GB each (default: 2)
#   ASSERTIONS      ON/OFF LLVM assertions           (default: OFF)
#   CONFIGURE_ONLY  1 = stop after the CMake configure step
#   CC / CXX        host compiler for native builds  (default: CMake's pick)
#   EXTRA_CMAKE_ARGS  appended last, so it wins over anything set below

set -euo pipefail

usage() {
    sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {
    echo "error: $*" >&2
    exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

LLVM_SRC="${LLVM_SRC:-$HOME/llvm-toolchain}"
BUILD_ROOT="${BUILD_ROOT:-$LLVM_SRC/build-dist}"
DIST_DIR="${DIST_DIR:-$REPO_DIR/dist}"
JOBS="${JOBS:-$( (nproc || sysctl -n hw.ncpu) 2>/dev/null )}"
LINK_JOBS="${LINK_JOBS:-2}"
ASSERTIONS="${ASSERTIONS:-OFF}"
CONFIGURE_ONLY="${CONFIGURE_ONLY:-0}"

TARGET="${1:-}"
case "$TARGET" in
    -h|--help|"") usage; exit 0 ;;
esac

LLVM_REPO="${LLVM_REPO:-https://github.com/alexios-angel/llvm-project.git}"
LLVM_BRANCH="${LLVM_BRANCH:-std-embed}"

if [ ! -f "$LLVM_SRC/llvm/CMakeLists.txt" ]; then
    [ -e "$LLVM_SRC" ] && die "$LLVM_SRC exists but is not an llvm-project checkout"
    echo "== Cloning $LLVM_REPO ($LLVM_BRANCH) into $LLVM_SRC =="
    git clone --depth 1 --branch "$LLVM_BRANCH" "$LLVM_REPO" "$LLVM_SRC"
fi
command -v cmake >/dev/null || die "cmake not found"
command -v ninja >/dev/null || die "ninja not found"

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"
[ "$HOST_ARCH" = "arm64" ] && HOST_ARCH=aarch64

host_target() {
    case "$HOST_OS-$HOST_ARCH" in
        Linux-x86_64)   echo linux-x86_64 ;;
        Linux-aarch64)  echo linux-aarch64 ;;
        Darwin-aarch64) echo macos-arm64 ;;
        Darwin-x86_64)  echo macos-x86_64 ;;
        *) die "unsupported host $HOST_OS/$HOST_ARCH (use build.ps1 on Windows)" ;;
    esac
}

if [ "$TARGET" = "native" ]; then
    TARGET="$(host_target)"
fi

CROSS=0
if [ "$TARGET" != "$(host_target 2>/dev/null || true)" ] && [ "$TARGET" != "macos-universal" ]; then
    CROSS=1
fi

# WHAT GOES IN. Not every project exists on every platform, so the default is
# the maximal set that actually builds for the target, and both are
# overridable: PROJECTS='clang;lld' ./build.sh native
#
#   lldb    needs swig and python3-dev; no Windows/MinGW support
#   flang   Fortran; not supported on a MinGW cross
#   bolt    x86_64/aarch64 Linux only
#   mlir    builds for MinGW in principle, but is the first thing to drop
#           if the cross configure rejects it
case "$TARGET" in
    windows-*)
        # mlir is NOT here: MLIR's ArmSMEStubs.cpp does not compile for a
        # Windows target ("dllimport cannot be applied to non-inline function
        # definition"), which stops the whole build several thousand objects in.
        : "${PROJECTS:=clang;clang-tools-extra;lld;polly}"
        ;;
    linux-*)
        if [ "$CROSS" = 1 ]; then
            # Two projects come out when cross-building, both for hard reasons:
            #
            # flang - enabling it appends flang-rt to LLVM_ENABLE_RUNTIMES,
            #   flang-rt calls enable_language(Fortran), and the cross configure
            #   passes an EMPTY -DCMAKE_Fortran_COMPILER= because no aarch64
            #   Fortran compiler exists here. The runtimes configure then fails
            #   after clang has already linked - 1846 of 1894 targets in.
            #
            # mlir - with LLVM_TARGETS_TO_BUILD=all, mlir-opt statically links
            #   every dialect and every backend, and the aarch64 link dies with
            #   "relocation truncated to fit: R_AARCH64_CALL26". That is the
            #   ±128 MB branch range, not a flag we forgot: the binary is
            #   simply too big for the small code model. Keeping mlir here
            #   would mean a dylib build, which changes the artifact shape.
            : "${PROJECTS:=clang;clang-tools-extra;lld;lldb;polly;bolt}"
        else
            : "${PROJECTS:=clang;clang-tools-extra;lld;lldb;polly;mlir;flang;bolt}"
        fi
        ;;
    *)  # macOS: no bolt, and lldb wants the Apple SDK's frameworks
        : "${PROJECTS:=clang;clang-tools-extra;lld;polly;mlir;flang}"
        ;;
esac
# libunwind comes out of the CROSS runtimes. LLVM 24's
# libunwind/src/Registers.hpp uses __attribute__((target("pauth-lr"))), which
# neither cross gcc 13 nor 14 accepts ("pragma or attribute ... is not valid") -
# it expects to be compiled by clang, which is how LLVM builds its own runtimes.
# libcxxabi falls back to libgcc's unwinder, and compiler-rt - the sanitizers,
# the reason any of this is being rebuilt - is unaffected.
if [ "$CROSS" = 1 ] && [ "${TARGET#linux-}" != "$TARGET" ]; then
    : "${RUNTIMES=compiler-rt;libcxx;libcxxabi}"
    CROSS_RUNTIME_ARGS=(-DLIBCXXABI_USE_LLVM_UNWINDER=OFF)
else
    : "${RUNTIMES=compiler-rt;libcxx;libcxxabi;libunwind}"
    CROSS_RUNTIME_ARGS=()
fi

CMAKE_ARGS=(
    -DCMAKE_BUILD_TYPE=Release
    -DLLVM_ENABLE_PROJECTS="$PROJECTS"
    -DLLVM_ENABLE_RUNTIMES="$RUNTIMES"
    # Every backend, so the shipped clang can target anything - not just the
    # host. Costs roughly 30-40% build time and ~150 MB in the archive.
    -DLLVM_TARGETS_TO_BUILD="all"
    -DLLVM_ENABLE_ASSERTIONS="$ASSERTIONS"
    -DLLVM_INCLUDE_TESTS=OFF
    -DLLVM_INCLUDE_EXAMPLES=OFF
    -DLLVM_INCLUDE_BENCHMARKS=OFF
    -DLLVM_INCLUDE_DOCS=OFF
    -DCLANG_INCLUDE_TESTS=OFF
    # OFF, not ON: toolchain-only installs clang and drops the mlir/flang/lldb
    # tools this build spends hours producing.
    -DLLVM_INSTALL_TOOLCHAIN_ONLY=OFF
    -DLLVM_ENABLE_ZSTD=OFF
    -DLLVM_ENABLE_CURL=ON   # __builtin_std_fetch: compile-time HTTP via libcurl
    -DLLVM_ENABLE_LIBXML2=OFF
    -DLLVM_PARALLEL_LINK_JOBS="$LINK_JOBS"
)
CMAKE_ARGS+=(${CROSS_RUNTIME_ARGS[@]+"${CROSS_RUNTIME_ARGS[@]}"})

if command -v ccache >/dev/null; then
    CMAKE_ARGS+=(
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    )
fi

# Cross builds run TableGen on the host, so a small native build of the
# generators has to exist first. LLVM_NATIVE_TOOL_DIR points the cross
# configure at them.
ensure_native_tools() {
    local ntdir="$BUILD_ROOT/native-tools"
    if [ ! -x "$ntdir/bin/llvm-tblgen" ] || [ ! -x "$ntdir/bin/clang-tblgen" ]; then
        echo "== Building native TableGen tools (one-time) =="
        cmake -S "$LLVM_SRC/llvm" -B "$ntdir" -G Ninja \
            -DCMAKE_BUILD_TYPE=Release \
            -DLLVM_ENABLE_PROJECTS=clang \
            -DLLVM_TARGETS_TO_BUILD=Native \
            -DLLVM_INCLUDE_TESTS=OFF \
            -DLLVM_INCLUDE_EXAMPLES=OFF \
            -DLLVM_INCLUDE_BENCHMARKS=OFF
        ninja -C "$ntdir" llvm-tblgen clang-tblgen
        # Present in recent LLVM; harmless to skip if the target is gone.
        ninja -C "$ntdir" llvm-min-tblgen || true
    fi
    CMAKE_ARGS+=(-DLLVM_NATIVE_TOOL_DIR="$ntdir/bin")
}

cross_common_args() {
    CMAKE_ARGS+=(
        -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY
        -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY
        -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY
        -DLLVM_ENABLE_ZLIB=OFF
        # lldb probes for libxml2 ITSELF and does not honour
        # LLVM_ENABLE_LIBXML2, so a cross build happily links the HOST's
        # /usr/lib/x86_64-linux-gnu/libxml2.so into an aarch64 lldb-server and
        # fails at the last link with "file in wrong format" - 93% of the way
        # through, which is an expensive place to find out.
        -DLLDB_ENABLE_LIBXML2=OFF
        # Same shape of problem, same cheap insurance.
        -DLLDB_ENABLE_CURSES=OFF
        -DLLDB_ENABLE_LZMA=OFF
    )
}

ARCHIVE=tar
case "$TARGET" in
    linux-x86_64|linux-aarch64|macos-arm64|macos-x86_64|macos-universal)
        if [ "$CROSS" = 0 ]; then
            # Native build: CMake picks CC/CXX from the environment as usual.
            if [ "$TARGET" = "macos-universal" ]; then
                [ "$HOST_OS" = Darwin ] || die "macos-universal must be built on macOS"
                CMAKE_ARGS+=(-DCMAKE_OSX_ARCHITECTURES="arm64;x86_64")
            fi
            case "$TARGET" in
                macos-*) CMAKE_ARGS+=(-DCMAKE_OSX_DEPLOYMENT_TARGET=11.0) ;;
            esac
        else
            case "$TARGET" in
                linux-aarch64)
                    [ "$HOST_OS" = Linux ] || die "cross build for $TARGET must run on Linux"
                    # gcc 14, not 13. The runtimes (libunwind in particular)
                    # are compiled by THIS compiler, and LLVM 24's
                    # libunwind/src/Registers.hpp uses target("pauth-lr"),
                    # which gcc 13 rejects outright:
                    #   error: pragma or attribute 'target("pauth-lr")' is not valid
                    # Fall back to the unversioned one only if 14 is absent.
                    if command -v aarch64-linux-gnu-g++-14 >/dev/null; then
                        XCC=aarch64-linux-gnu-gcc-14
                        XCXX=aarch64-linux-gnu-g++-14
                    elif command -v aarch64-linux-gnu-g++ >/dev/null; then
                        XCC=aarch64-linux-gnu-gcc
                        XCXX=aarch64-linux-gnu-g++
                        echo "warning: only the default aarch64 gcc found; if it is 13 or older" >&2
                        echo "         the libunwind runtime will not compile" >&2
                    else
                        die "no aarch64 cross g++ (sudo apt install g++-14-aarch64-linux-gnu)"
                    fi
                    ensure_native_tools
                    cross_common_args
                    CMAKE_ARGS+=(
                        -DCMAKE_SYSTEM_NAME=Linux
                        -DCMAKE_SYSTEM_PROCESSOR=aarch64
                        -DCMAKE_C_COMPILER="$XCC"
                        -DCMAKE_CXX_COMPILER="$XCXX"
                        -DLLVM_HOST_TRIPLE=aarch64-linux-gnu
                    )
                    ;;
                macos-*)
                    die "macOS toolchains must be built on macOS (needs the Apple SDK); run this script there"
                    ;;
                *)
                    die "cannot cross-build $TARGET from this host"
                    ;;
            esac
        fi
        ;;

    windows-x86_64)
        [ "$HOST_OS" = Linux ] || die "windows-x86_64 (MinGW) cross build must run on Linux; for MSVC use build.ps1 on Windows"
        # Prefer the posix-threads flavour: LLVM needs working std::thread.
        MINGW_CC="$(command -v x86_64-w64-mingw32-gcc-posix || command -v x86_64-w64-mingw32-gcc || true)"
        MINGW_CXX="$(command -v x86_64-w64-mingw32-g++-posix || command -v x86_64-w64-mingw32-g++ || true)"
        [ -n "$MINGW_CXX" ] || die "MinGW toolchain not found (sudo apt install mingw-w64)"
        ensure_native_tools
        cross_common_args
        CMAKE_ARGS+=(
            -DCMAKE_SYSTEM_NAME=Windows
            -DCMAKE_C_COMPILER="$MINGW_CC"
            -DCMAKE_CXX_COMPILER="$MINGW_CXX"
            -DCMAKE_RC_COMPILER=x86_64-w64-mingw32-windres
            -DLLVM_HOST_TRIPLE=x86_64-w64-windows-gnu
            -DCMAKE_EXE_LINKER_FLAGS="-static -static-libgcc -static-libstdc++"
        )
        ARCHIVE=zip
        ;;

    *)
        usage
        die "unknown target '$TARGET'"
        ;;
esac

# Use lld for host links when the host compiler is clang and lld is around;
# it cuts link times drastically. GCC hosts keep their default linker.
if [ "$CROSS" = 0 ] && [ "$HOST_OS" = Linux ] && command -v ld.lld >/dev/null; then
    case "${CXX:-}${CC:-}" in
        *clang*) CMAKE_ARGS+=(-DLLVM_USE_LINKER=lld) ;;
    esac
fi

LLVM_REV="$(git -C "$LLVM_SRC" rev-parse --short HEAD 2>/dev/null || echo local)"
NAME="clang-std-embed-$LLVM_REV-$TARGET"
BUILD_DIR="$BUILD_ROOT/$TARGET"
STAGE_DIR="$DIST_DIR/$NAME"

# Appended last so a caller can override any decision above without editing
# this script - which is how the cross-build workarounds were found.
read -r -a EXTRA_ARGS <<< "${EXTRA_CMAKE_ARGS:-}"

echo "== Configuring $TARGET (build dir: $BUILD_DIR) =="
cmake -S "$LLVM_SRC/llvm" -B "$BUILD_DIR" -G Ninja "${CMAKE_ARGS[@]}" ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}

if [ "$CONFIGURE_ONLY" = 1 ]; then
    echo "== Configure-only requested; stopping. Build with: ninja -C $BUILD_DIR =="
    exit 0
fi

echo "== Building (jobs: $JOBS, link jobs: $LINK_JOBS) =="
ninja -C "$BUILD_DIR" -j "$JOBS"

echo "== Installing to $STAGE_DIR =="
rm -rf "$STAGE_DIR"
cmake --install "$BUILD_DIR" --prefix "$STAGE_DIR" --strip

echo "== Packaging =="
mkdir -p "$DIST_DIR"
if [ "$ARCHIVE" = zip ] && command -v zip >/dev/null; then
    (cd "$DIST_DIR" && rm -f "$NAME.zip" && zip -qry "$NAME.zip" "$NAME")
    echo "Done: $DIST_DIR/$NAME.zip"
else
    tar -C "$DIST_DIR" -cJf "$DIST_DIR/$NAME.tar.xz" "$NAME"
    echo "Done: $DIST_DIR/$NAME.tar.xz"
fi

if [ "$CROSS" = 0 ]; then
    echo
    echo "Point the embed repo at it, e.g. in CMakeUserPresets.json:"
    echo "  \"CMAKE_CXX_COMPILER\": \"$STAGE_DIR/bin/clang++\""
fi
