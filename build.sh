#!/bin/bash

# Copyright (c) 2026 Alex313031

# Abort on errors, unset variables, and failed pipes so a broken build can
# never silently fall through to zipping/cleanup and exit 0.
set -euo pipefail

YEL='\033[1;33m' # Yellow
CYA='\033[1;96m' # Cyan
RED='\033[1;31m' # Red
GRE='\033[1;32m' # Green
c0='\033[0;00m'  # Reset Text
bold='\033[1;37m' # Bold Text
underline='\033[4m' # Underline Text

# Error handling
yell() { echo -e "$0: $*" >&2; }
die()  { yell "${RED}$* ${c0}"; exit 1; }
try() { "$@" || die "${RED}Failed $*"; }

SCRIPTNAME=$(basename "$0")
SCRIPTVER="2.2.0"

export HERE=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# configure.py and the ./ninja_bootstrap paths are relative, so run from the
# repo root regardless of where the script was invoked from.
cd "$HERE" || die "Failed to cd into $HERE"

JOB_COUNT=$(getconf _NPROCESSORS_ONLN)

WANT_DEBUG=0
WANT_I386=0
WANT_ARM=0
WANT_ALL=0
WANT_TEST=0
WANT_TARGET=""
VFLAG=""

show_help() {
  cat <<EOF
Usage:
  $SCRIPTNAME [options]

A script to build Ninja on Linux for Linux or Windows.

Options:
  -h, --help    Show this help
  --version     Show script version
  -c, --clean   Remove build artifacts
  --deps        Install build dependencies
  --i386        Make a 32 bit build (i386 on Linux, win32 on Windows)
  --arm         Cross compile a 64 bit ARM build: Linux arm64 by default,
                or Windows on ARM with --win. Defaults to --linux if no
                target is given
  -l, --linux   Build Ninja for Linux
  -w, --win     Build Ninja for Windows
  --all         Build all 6 combos: Linux x64/x86/arm64 and Windows
                x64/x86/arm64
  -t, --test    Build a native Linux ninja + ninja_test and run the unit
                tests and the misc/ output and jobserver tests. Needs the
                GoogleTest sources: set GTEST_SOURCE_DIR, or install the
                'googletest' package (--deps does) for /usr/src/googletest
  -d, --debug   Make a debug build
  -v, --verbose Verbose build output

EOF

  exit 0
}

show_version() {
  printf "\n ${bold} %s Version %s \n\n" "$SCRIPTNAME" "$SCRIPTVER"
  exit 0
}

install_deps() {
  if ! command -v apt-get >/dev/null; then
    die "--deps only supports apt-based systems (Ubuntu/Debian); install the prerequisites manually"
  fi
  # use sudo only when not already root (e.g. plain CI containers lack sudo).
  # An if-block (not `&& sudo=...`) so the root case doesn't trip `set -e`.
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then sudo="sudo"; fi

  printf "${GRE}Installing dependencies for %s...${c0}\n" "$SCRIPTNAME"
  # build-essential: gcc, g++, make for the Linux build. The unversioned
  # gcc/g++-multilib metapackages declare Conflicts: with every cross gcc, so
  # install the versioned multilib package (32-bit libs for --i386), which is
  # co-installable with g++-aarch64-linux-gnu (the --arm cross toolchain).
  # mingw-w64 provides the *-w64-mingw32-* cross toolchains for Windows builds.
  $sudo apt-get update || die "apt-get update failed"
  local gxx_ver
  gxx_ver=$(apt-cache depends g++ | sed -n 's/.*Depends: g++-\([0-9][0-9]*\)$/\1/p' | head -n1)
  [ -n "$gxx_ver" ] || die "Could not determine the default g++ major version"
  # googletest: the GoogleTest sources in /usr/src/googletest, for --test.
  $sudo apt-get install build-essential "g++-${gxx_ver}-multilib" python3 re2c zip unzip \
        googletest \
        mingw-w64 mingw-w64-i686-dev mingw-w64-x86-64-dev mingw-w64-tools \
        g++-aarch64-linux-gnu \
      || die "Failed to install dependencies"
  # gcc-multilib normally ships /usr/include/asm -> x86_64-linux-gnu/asm; the
  # versioned multilib package does not, and -m32 builds need it to reach the
  # kernel uapi headers (e.g. asm/errno.h).
  if [ ! -e /usr/include/asm ] && [ -d /usr/include/x86_64-linux-gnu/asm ]; then
    $sudo ln -s x86_64-linux-gnu/asm /usr/include/asm \
      || die "Failed to create /usr/include/asm symlink"
  fi
  printf "${GRE}Done installing dependencies!${c0}\n"
}

build_linux() {
  # Build using system GCC, not clang
  export CC=gcc
  export CXX=g++
  export AR=ar
  export LD=g++
  # 32- vs 64-bit vs arm64 Linux. The bootstrap ninja is built host-native (it
  # runs on the build host to drive the final build); only the FINAL ninja gets
  # the arch flags, via set_final_env below. So a 64-bit host needs only
  # g++-multilib's 32-bit libs (or the aarch64 cross toolchain), not a matching
  # runtime.
  local arch="_x64" mflag="-m64" arch_label="x64" cross=""
  if [ "$WANT_I386" == "1" ]; then
    arch="_i386"
    mflag="-m32"
    arch_label="x86"
  elif [ "$WANT_ARM" == "1" ]; then
    arch="_arm64"
    arch_label="arm64"
    cross="aarch64-linux-gnu"
  fi
  # Env for the FINAL build only. For arm64, point configure.py at the aarch64
  # cross toolchain and swap its default x86 SSE2 SIMD flags for NEON via
  # SIMD_FLAGS; aarch64 gcc rejects -m64/-m32, so no mflag is passed.
  set_final_env() {
    if [ -n "$cross" ]; then
      export CC="$cross-gcc" CXX="$cross-g++" AR="$cross-ar" LD="$cross-g++"
      export SIMD_FLAGS="-march=armv8-a+simd"
    else
      export CFLAGS="$mflag" CXXFLAGS="$mflag" LDFLAGS="$mflag"
    fi
  }
  local zipname="ninja_linux${arch}"
  if [ "$WANT_DEBUG" == "1" ]; then
    printf "${GRE}Building Ninja for Linux ${arch_label} using GCC (Debug)...${c0}\n"
    printf "${CYA}Making bootstrap build...${c0}\n"
    try python3 configure.py --bootstrap --host=linux --platform=linux --debug $VFLAG
    try mv -fv ninja ninja_bootstrap
    printf "${CYA}Making final build...${c0}\n"
    set_final_env
    try python3 configure.py --host=linux --platform=linux --debug $VFLAG
    try ./ninja_bootstrap -j"$JOB_COUNT"
    try mv -fv ninja ninja_debug
    zipname+="_debug"
    printf "${GRE}Zipping up ninja_debug...${c0}\n"
    try zip "$zipname.zip" ninja_debug
    rm -fv ./ninja_bootstrap
  else
    printf "${GRE}Building Ninja for Linux ${arch_label} using GCC...${c0}\n"
    printf "${CYA}Making bootstrap build...${c0}\n"
    try python3 configure.py --bootstrap --host=linux --platform=linux $VFLAG
    try mv -fv ninja ninja_bootstrap
    printf "${CYA}Making final build...${c0}\n"
    set_final_env
    try python3 configure.py --host=linux --platform=linux $VFLAG
    try ./ninja_bootstrap -j"$JOB_COUNT"
    printf "${GRE}Zipping up ninja... ${c0}\n"
    try zip "$zipname.zip" ninja
    rm -fv ./ninja_bootstrap
  fi
  printf "${GRE}Done! Zip at ${CYA}${zipname}.zip ${c0}\n"
}

# Build a host-native ninja and ninja_test, then run the GoogleTest unit
# tests and the Python end-to-end tests. Native only: the tests have to run on
# the build host, so there is no cross/Windows variant of this.
run_tests() {
  # configure.py compiles GoogleTest from source (gtest-all.cc) into
  # ninja_test, so it needs a source tree, not a prebuilt libgtest.
  local gtest_dir="${GTEST_SOURCE_DIR:-/usr/src/googletest}"
  [ -f "$gtest_dir/googletest/src/gtest-all.cc" ] || \
    die "GoogleTest sources not found in $gtest_dir.\n       Install the 'googletest' package ($SCRIPTNAME --deps) or set GTEST_SOURCE_DIR\n       to a googletest checkout"
  export CC=gcc CXX=g++ AR=ar LD=g++
  local debug_flag=""
  if [ "$WANT_DEBUG" == "1" ]; then debug_flag="--debug"; fi
  printf "${GRE}Building native Ninja and ninja_test using GCC...${c0}\n"
  try python3 configure.py --bootstrap --host=linux --platform=linux \
      --gtest-source-dir="$gtest_dir" $debug_flag $VFLAG
  try ./ninja -j"$JOB_COUNT" ninja_test
  printf "${CYA}Running unit tests (ninja_test)...${c0}\n"
  try ./ninja_test
  # Both scripts drive ./ninja from the current directory.
  printf "${CYA}Running output tests...${c0}\n"
  try python3 misc/output_test.py
  printf "${CYA}Running jobserver tests...${c0}\n"
  try python3 misc/jobserver_test.py
  printf "${GRE}All tests passed!${c0}\n"
}

clean_out() {
  printf "${YEL}Cleaning build artifacts...${c0}\n"
  rm -fv "${HERE}"/ninja_*.zip \
         "${HERE}"/ninja "${HERE}"/ninja.exe \
         "${HERE}"/ninja_test \
         "${HERE}"/ninja_bootstrap \
         "${HERE}"/ninja_debug "${HERE}"/ninja_debug.exe
}

build_windows() {
  local zipname="" cross="" arch_label="" win_simd_flags=""
  # Pick the cross toolchain prefix and artifact name by target arch. The
  # bootstrap ninja built below is a *native Linux* binary (it compiles POSIX
  # code like browse.cc's fork/pipe), so it MUST use the host g++ -- only the
  # final mingw build uses $cross. For the same reason $win_simd_flags is
  # applied to the final build only; armv8 flags would break the x86 host
  # bootstrap.
  if [ "$WANT_ARM" == "1" ]; then
    # Windows on ARM. Unlike the x86/x64 targets this is not an XP-capable
    # platform at all - ARM64 Windows starts at Windows 10 - so configure.py
    # detects the target arch from the compiler and picks the Windows
    # baseline, the PE subsystem version and -Wno-attributes to match.
    # The distro mingw-w64 packages only ship i686/x86_64 targets, so --deps
    # cannot provide this one; it comes from the mingw-build release zips.
    command -v aarch64-w64-mingw32-gcc >/dev/null || \
      die "aarch64-w64-mingw32-gcc not found. Unzip mingw_gcc_linux_arm64.zip from\n       https://github.com/Alex313031/mingw-build/releases and add its bin/ to PATH"
    cross="aarch64-w64-mingw32"
    zipname="ninja_win_arm64"
    arch_label="arm64"
    # configure.py's SIMD default (-mfpmath=sse -msse2) is x86-only; use the
    # NEON baseline instead.
    win_simd_flags="-march=armv8-a+simd"
  elif [ "$WANT_I386" == "1" ]; then
    cross="i686-w64-mingw32"
    zipname="ninja_win32"
    arch_label="x86"
  else
    cross="x86_64-w64-mingw32"
    zipname="ninja_win64"
    arch_label="x64"
  fi
  # Host toolchain for the bootstrap build.
  export CC=gcc CXX=g++ AR=ar LD=g++
  if [ "$WANT_DEBUG" == "1" ]; then
    printf "${GRE}Building Ninja for Windows ${arch_label} using MinGW (Debug)...${c0}\n"
    printf "${CYA}Making bootstrap Linux build...${c0}\n"
    try python3 configure.py --bootstrap --host=linux --platform=linux --debug $VFLAG
    try mv -fv ninja ninja_bootstrap
    printf "${CYA}Making final build...${c0}\n"
    # Cross-compile for Windows. configure.py defaults the mingw toolchain to
    # plain g++/ar (the host compiler), so point it at the cross compiler.
    export CC="$cross-gcc" CXX="$cross-g++" AR="$cross-ar" LD="$cross-g++" WINDRES="$cross-windres"
    [ -n "$win_simd_flags" ] && export SIMD_FLAGS="$win_simd_flags"
    try python3 configure.py --host=linux --platform=mingw --debug $VFLAG
    try ./ninja_bootstrap -j"$JOB_COUNT"
    try mv -fv ninja.exe ninja_debug.exe
    zipname+="_debug"
    printf "${GRE}Zipping up ninja_debug.exe... ${c0}\n"
    try zip "$zipname.zip" ninja_debug.exe
    rm -fv ./ninja_bootstrap
  else
    printf "${GRE}Building Ninja for Windows ${arch_label} using MinGW...${c0}\n"
    printf "${CYA}Making bootstrap Linux build...${c0}\n"
    try python3 configure.py --bootstrap --host=linux --platform=linux $VFLAG
    try mv -fv ninja ninja_bootstrap
    printf "${CYA}Making final build...${c0}\n"
    export CC="$cross-gcc" CXX="$cross-g++" AR="$cross-ar" LD="$cross-g++" WINDRES="$cross-windres"
    [ -n "$win_simd_flags" ] && export SIMD_FLAGS="$win_simd_flags"
    try python3 configure.py --host=linux --platform=mingw $VFLAG
    try ./ninja_bootstrap -j"$JOB_COUNT"
    printf "${GRE}Zipping up ninja.exe... ${c0}\n"
    try zip "$zipname.zip" ninja.exe
    rm -fv ./ninja_bootstrap
  fi
  printf "${GRE}Done! Zip at ${CYA}${zipname}.zip ${c0}\n"
}

# Build every OS/arch combo in one shot: Linux x64/x86/arm64 and Windows
# x64/x86/arm64. Each build runs in a subshell so its per-build env exports
# (CFLAGS/-m*, SIMD_FLAGS, the cross CC/CXX, ...) cannot leak into the next
# build. WANT_DEBUG/VFLAG are inherited, so --all --debug makes 6 debug zips.
build_all() {
  ( WANT_I386=0 WANT_ARM=0; build_linux )   || die "Linux x64 build failed"
  ( WANT_I386=1 WANT_ARM=0; build_linux )   || die "Linux x86 build failed"
  ( WANT_I386=0 WANT_ARM=1; build_linux )   || die "Linux arm64 build failed"
  ( WANT_I386=0 WANT_ARM=0; build_windows ) || die "Windows x64 build failed"
  ( WANT_I386=1 WANT_ARM=0; build_windows ) || die "Windows x86 build failed"
  ( WANT_I386=0 WANT_ARM=1; build_windows ) || die "Windows arm64 build failed"
  printf "${GRE}All 6 builds complete!${c0}\n"
}

while :; do
  case ${1:-} in
    -h|--help)
        show_help
        ;;
    --version)
        show_version
        ;;
    --deps)
        install_deps
        exit 0
        ;;
    -v|--verbose)
        VFLAG="--verbose"
        ;;
    -c|--clean)
        clean_out
        exit 0
        ;;
    --i386)
        WANT_I386=1
        ;;
    --arm)
        WANT_ARM=1
        ;;
    --all)
        WANT_ALL=1
        ;;
    -t|--test)
        WANT_TEST=1
        ;;
    -d|--debug)
        WANT_DEBUG=1
        ;;
    -l|--linux)
        [ -n "$WANT_TARGET" ] && [ "$WANT_TARGET" != "linux" ] && die "Cannot specify both linux and win"
        WANT_TARGET="linux"
        ;;
    -w|--win)
        [ -n "$WANT_TARGET" ] && [ "$WANT_TARGET" != "windows" ] && die "Cannot specify both linux and win"
        WANT_TARGET="windows"
        ;;
    --)
        shift
        break
        ;;
    -?*)
        die "Unknown option '$1'"
        ;;
    *)
        break
  esac
  shift
done

# Validate --arm combos after parsing so flag order doesn't matter. --arm now
# selects the arm64 variant of whichever target was asked for: Linux arm64 by
# default, or Windows on ARM with --win.
if [ "$WANT_ARM" == "1" ]; then
  [ "$WANT_I386" == "1" ] && die "Cannot specify both --i386 and --arm"
  [ "$WANT_ALL" == "1" ] && die "--all already builds both arm64 targets; drop --arm"
fi

# --test is its own mode: always a native build, so it takes no target/arch.
if [ "$WANT_TEST" == "1" ]; then
  if [ -n "$WANT_TARGET" ] || [ "$WANT_ALL$WANT_I386$WANT_ARM" != "000" ]; then
    die "--test builds and tests a native Ninja; drop the target/arch flags"
  fi
  run_tests
  exit 0
fi

# --all overrides individual target/arch selection and builds every combo.
if [ "$WANT_ALL" == "1" ]; then
  build_all
  exit 0
fi

case "$WANT_TARGET" in
  linux)
      build_linux
      ;;
  windows)
      build_windows
      ;;
  *)
      yell "${YEL}No build target specified (use -l/--linux or -w/--win).${c0}\n"
      show_help
      ;;
esac

exit 0
