#!/usr/bin/env bash
# Build rkpvb.ko for one phone's kernel, from the kernel info that phone dumped
# (WebUI: Settings > Kernel patch > Dump kernel info) and that kernel's source.
# Run by .github/workflows/custom-lkm.yml in your fork; see docs/custom-lkm.md.
#
#   build.sh plan   read the dump and settings, check them, pick the toolchain;
#                   prints key=value lines (TOOLCHAIN_ID for the cache, ...)
#   build.sh build  fetch the source and toolchain, configure, build, check;
#                   leaves out/rkpvb.ko and out/build-info.txt
#
# Settings come from custom-lkm/build.conf, and the workflow's inputs (IN_*)
# override them. Nothing from the dump or the settings is ever run as code: the
# dump is read as key=value text and MAKE_ARGS only as NAME=value words.
#
# Why each step is what it is:
#   * The config is the phone's own /proc/config.gz when it has one: struct
#     layouts follow it, and a module built with another layout reads the wrong
#     fields. The module checks this at load (layout_ok) and refuses to start.
#   * Only modules_prepare runs, never a kernel build, so there is no
#     Module.symvers: the object carries no symbol CRCs (not even
#     module_layout), which the kernel accepts with a warning, so CRCs that a
#     slightly different source would compute differently cannot stop it.
#   * UTS_RELEASE is set to the phone's uname -r, so the vermagic matches
#     exactly and the loader can tell the object belongs to this kernel.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=${WORK:-$ROOT/.custom-lkm}
OUT=${OUT:-$ROOT/out}
TC_DIR=${TC_DIR:-$WORK/toolchains}
CONF=${CONF:-$ROOT/custom-lkm/build.conf}

note()  { echo "::notice::$*"; }
warn()  { echo "::warning::$*"; WARNINGS+=("$*"); }
die()   { echo "::error::$*"; exit 1; }
WARNINGS=()

# ---- the dump ----------------------------------------------------------------
DUMP=${DUMP:-}
if [[ -z "$DUMP" ]]; then
  DUMP=$(grep -l '^RKPVB_DUMP=1' "$ROOT"/custom-lkm/*.txt 2>/dev/null | head -n 1 || true)
fi
dval() { sed -n "s/^$1=//p" "$DUMP" | head -n 1 | tr -d '\r'; }
cval() { [[ -f "$CONF" ]] || return 0; sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" "$CONF" | head -n 1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

load_settings() {
  RELEASE=$(dval RELEASE); VERSION=$(dval VERSION); MACHINE=$(dval MACHINE)
  BLOCKERS=$(dval BLOCKERS); DONOR_VERMAGIC=$(dval DONOR_VERMAGIC); MODEL=$(dval MODEL)
  KERNEL_SOURCE=${IN_KERNEL_SOURCE:-$(cval KERNEL_SOURCE)}
  KERNEL_REF=${IN_KERNEL_REF:-$(cval KERNEL_REF)}
  KERNEL_DIR=${IN_KERNEL_DIR:-$(cval KERNEL_DIR)}
  DEFCONFIG=${IN_DEFCONFIG:-$(cval DEFCONFIG)}
  MAKE_ARGS=${IN_MAKE_ARGS:-$(cval MAKE_ARGS)}
  TOOLCHAIN=${IN_TOOLCHAIN:-$(cval TOOLCHAIN)}; TOOLCHAIN=${TOOLCHAIN:-auto}
}

# What the phone's kernel was compiled with, from /proc/version:
#   "... (Android (6443078 based on r383902) clang version 11.0.1 (...), LLD 11.0.1) #1 SMP PREEMPT ..."
#   "... (gcc version 4.9.x 20150123 (prerelease) (GCC) ) #1 SMP PREEMPT ..."
pick_toolchain() {
  CC_FAMILY=gcc; CLANG_REV=""; USES_LLD=0
  [[ "$VERSION" == *"clang version"* ]] && CC_FAMILY=clang
  [[ "$VERSION" =~ based\ on\ (r[0-9]+[a-z0-9]*) ]] && CLANG_REV=${BASH_REMATCH[1]}
  [[ "$VERSION" =~ LLD\ [0-9] ]] && USES_LLD=1
  case "$TOOLCHAIN" in
    auto)   if [[ $CC_FAMILY == clang ]]; then TOOLCHAIN_ID=${CLANG_REV:+aosp-clang-$CLANG_REV}; TOOLCHAIN_ID=${TOOLCHAIN_ID:-system-clang}
            else TOOLCHAIN_ID=aosp-gcc-4.9; fi ;;
    system|system-clang) CC_FAMILY=clang; TOOLCHAIN_ID=system-clang ;;
    gcc|system-gcc)      CC_FAMILY=gcc;   TOOLCHAIN_ID=system-gcc ;;
    clang-r*|r*)         CC_FAMILY=clang; CLANG_REV=r${TOOLCHAIN#*r}; TOOLCHAIN_ID=aosp-clang-$CLANG_REV ;;
    *) die "TOOLCHAIN must be auto, system-clang, system-gcc or clang-rNNNNNN (got '$TOOLCHAIN')" ;;
  esac
}

# MAKE_ARGS are handed to make as separate NAME=value words: no $ (make would expand $(shell ...)), no quotes, no
# shell or make metacharacters.
check_make_args() {
  local w re='^[A-Za-z_][A-Za-z0-9_]*=[^;&|`$<>()"'"'"'\\*?]*$' words=()
  read -r -a words <<< "$MAKE_ARGS"            # split on blanks, no globbing
  for w in "${words[@]}"; do
    [[ "$w" =~ $re ]] || die "MAKE_ARGS takes NAME=value words only, without \$, quotes or brackets (got '$w')"
  done
}

# Why a kernel cannot take any module like this one; the phone wrote these.
explain_blocker() {
  case "$1" in
    arch)           echo "the kernel is not arm64" ;;
    modules)        echo "the kernel was built without loadable module support (CONFIG_MODULES)" ;;
    signed-only)    echo "the kernel only loads modules signed with its own key (module.sig_enforce)" ;;
    lkmauth)        echo "Samsung's LKM authentication (CONFIG_TIMA_LKMAUTH) only lets Samsung's modules load" ;;
    hw-breakpoints) echo "the kernel has no hardware breakpoint support (CONFIG_HAVE_HW_BREAKPOINT / PERF_EVENTS)" ;;
    hooks)          echo "the kernel has neither kprobes nor tracepoints to hook" ;;
    *)              echo "$1" ;;
  esac
}

cmd_plan() {
  if [[ -z "$DUMP" || ! -f "$DUMP" ]]; then
    note "No kernel info yet: upload rkpvb-kernel-info.txt (WebUI: Settings > Kernel patch > Dump kernel info) to the custom-lkm folder, then this builds."
    echo "READY=0"; return 0
  fi
  load_settings
  [[ -n "$RELEASE" ]] || die "$DUMP has no RELEASE line: dump it again from the WebUI."
  [[ "$MACHINE" == aarch64 ]] || die "This phone's kernel is '$MACHINE'; the object is arm64 only."
  if [[ -n "$BLOCKERS" ]]; then
    for b in $BLOCKERS; do echo "::error::No module can load on this kernel: $(explain_blocker "$b")."; done
    die "Building would not help on this kernel (see docs/custom-lkm.md, 'Kernels that cannot load it')."
  fi
  [[ -n "$KERNEL_SOURCE" ]] || die "Set KERNEL_SOURCE in custom-lkm/build.conf (or the workflow input) to your kernel's source: see docs/custom-lkm.md, 'Find your kernel source'."
  if [[ "$(dval CONFIG)" != gzip-base64 && -z "$DEFCONFIG" ]]; then
    die "This kernel has no /proc/config.gz, so set DEFCONFIG in custom-lkm/build.conf (the defconfig your kernel is built from)."
  fi
  check_make_args
  pick_toolchain
  echo "READY=1"
  echo "RELEASE=$RELEASE"
  echo "TOOLCHAIN_ID=$TOOLCHAIN_ID"
}

# ---- toolchains --------------------------------------------------------------
# AOSP clang by the revision in /proc/version (r383902, r416183b, ...). The
# prebuilts repository keeps only current revisions on main, so release
# branches are tried too, and suffix-less names (r383902b1 -> r383902b -> r383902).
get_aosp_clang() {
  local rev=$1 dir="$TC_DIR/clang-$1" r ref url
  [[ -x "$dir/bin/clang" ]] && { echo "$dir"; return 0; }
  local revs=("$rev") base=$rev
  while [[ "$base" =~ ^(r[0-9]+[a-z0-9]*)[a-z0-9]$ ]]; do base=${BASH_REMATCH[1]}; revs+=("$base"); done
  for r in "${revs[@]}"; do
    for ref in main master android16-release android15-release android14-release android13-release \
               android12L-release android12-release android11-release android10-release; do
      url="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/$ref/clang-$r.tar.gz"
      if curl -fsSL --retry 2 --connect-timeout 20 -o "$WORK/clang.tgz" "$url" 2>/dev/null; then
        mkdir -p "$dir" && tar -xzf "$WORK/clang.tgz" -C "$dir" && rm -f "$WORK/clang.tgz"
        if [[ -x "$dir/bin/clang" ]]; then echo "::notice::AOSP clang $r from $ref" >&2; echo "$dir"; return 0; fi
      fi
    done
  done
  rm -rf "$dir" "$WORK/clang.tgz"
  return 1
}

# AOSP GCC 4.9 (what pre-clang Android kernels were built with), from LineageOS' copy on GitHub.
get_aosp_gcc() {
  local dir="$TC_DIR/aarch64-linux-android-4.9"
  [[ -x "$dir/bin/aarch64-linux-android-gcc" ]] && { echo "$dir"; return 0; }
  rm -rf "$dir"
  git clone -q --depth 1 -b lineage-19.1 \
    https://github.com/LineageOS/android_prebuilts_gcc_linux-x86_aarch64_aarch64-linux-android-4.9 "$dir" 2>/dev/null \
    && [[ -x "$dir/bin/aarch64-linux-android-gcc" ]] && { echo "$dir"; return 0; }
  rm -rf "$dir"; return 1
}

system_clang_dir() {
  local v
  for v in 20 19 18 17 16 15 14; do [[ -x /usr/lib/llvm-$v/bin/clang ]] && { echo "/usr/lib/llvm-$v"; return 0; }; done
  command -v clang >/dev/null && { dirname "$(dirname "$(command -v clang)")"; return 0; }
  return 1
}

# GNU binutils for clang builds, in a folder of their own. Kernels before 5.10 point clang at the folder of
# $(CROSS_COMPILE)elfedit with --prefix, and a newer clang takes a plain "as" from there first: in /usr/bin that is
# the runner's x86 assembler ("unrecognized option '-EL'"). A folder holding only the prefixed tools leaves it the
# cross assembler.
cross_dir() {
  local d="$WORK/cross" f
  mkdir -p "$d"
  for f in /usr/bin/aarch64-linux-gnu-* /usr/bin/arm-linux-gnueabi-*; do
    [[ -e "$f" ]] && ln -sf "$f" "$d/${f##*/}"
  done
  echo "$d"
}

# Fills MAKEV (the make variables) and PATH for the chosen toolchain.
setup_toolchain() {
  local d
  MAKEV=(ARCH=arm64 "HOSTCFLAGS=-fcommon")
  if [[ $CC_FAMILY == clang ]]; then
    d=""
    if [[ $TOOLCHAIN_ID == aosp-clang-* ]]; then
      d=$(get_aosp_clang "$CLANG_REV") || { warn "AOSP clang $CLANG_REV could not be downloaded; using the runner's clang instead (fine for most kernels)."; d=""; }
    fi
    if [[ -z "$d" ]]; then d=$(system_clang_dir) || die "no clang on this runner"; TOOLCHAIN_USED="system clang ($("$d/bin/clang" --version | head -n 1))"
    else TOOLCHAIN_USED="AOSP clang $CLANG_REV"; fi
    export PATH="$d/bin:$PATH"
    # GNU binutils for kernels that still assemble and link with them (most 4.x clang kernels)
    local x; x=$(cross_dir)
    MAKEV+=(CC=clang CLANG_TRIPLE=aarch64-linux-gnu- "CROSS_COMPILE=$x/aarch64-linux-gnu-")
    if (( USES_LLD )); then
      if (( KVER >= 507 )); then MAKEV=(ARCH=arm64 "HOSTCFLAGS=-fcommon" LLVM=1 CLANG_TRIPLE=aarch64-linux-gnu- "CROSS_COMPILE=$x/aarch64-linux-gnu-")
      else MAKEV+=(LD=ld.lld AR=llvm-ar NM=llvm-nm OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump STRIP=llvm-strip); fi
    fi
    STRIP_BIN=llvm-strip
  else
    if [[ $TOOLCHAIN_ID == aosp-gcc-4.9 ]] && d=$(get_aosp_gcc); then
      export PATH="$d/bin:$PATH"; MAKEV+=(CROSS_COMPILE=aarch64-linux-android-); STRIP_BIN=aarch64-linux-android-strip
      TOOLCHAIN_USED="AOSP GCC 4.9"
    else
      [[ $TOOLCHAIN_ID == aosp-gcc-4.9 ]] && warn "AOSP GCC 4.9 could not be downloaded; using the runner's GCC instead."
      MAKEV+=(CROSS_COMPILE=aarch64-linux-gnu-); STRIP_BIN=aarch64-linux-gnu-strip
      TOOLCHAIN_USED="system GCC ($(aarch64-linux-gnu-gcc --version | head -n 1))"
    fi
  fi
  # No 32-bit (compat) vDSO: a module never needs it, and a compiler newer than the tree's fails on it. Left unset,
  # CROSS_COMPILE_ARM32 / CROSS_COMPILE_COMPAT make the kernel skip it with a warning; MAKE_ARGS can still set them.
  # Vendor trees add -Werror; a newer compiler than theirs must not fail on their own warnings.
  MAKEV+=("KCFLAGS=-Wno-error")
  # MAKE_ARGS: extra NAME=value variables some trees need (Samsung: ANDROID_MAJOR_VERSION=..., PLATFORM_VERSION=...)
  check_make_args
  local words=()
  read -r -a words <<< "$MAKE_ARGS"
  MAKEV+=("${words[@]}")
}

# ---- source ------------------------------------------------------------------
fetch_source() {
  SRC="$WORK/src"
  if [[ -d "$KERNEL_SOURCE" ]]; then
    SRC=$KERNEL_SOURCE                                   # a local tree (testing)
  elif [[ "$KERNEL_SOURCE" =~ \.(tar\.gz|tgz|tar\.xz|txz|tar\.bz2|tbz2|tar|zip)(\?.*)?$ ]]; then
    rm -rf "$SRC"; mkdir -p "$SRC"
    curl -fL --retry 3 -o "$WORK/src.arc" "$KERNEL_SOURCE" || die "could not download $KERNEL_SOURCE"
    case "$KERNEL_SOURCE" in
      *.zip*) unzip -q "$WORK/src.arc" -d "$SRC" ;;
      *)      tar -xf "$WORK/src.arc" -C "$SRC" ;;
    esac
    rm -f "$WORK/src.arc"
    # OEM bundles (Samsung) wrap the kernel in its own Kernel.tar.gz next to the platform part
    if ! find "$SRC" -maxdepth 3 -name Makefile -exec grep -l '^PATCHLEVEL = ' {} + >/dev/null 2>&1; then
      local inner; inner=$(find "$SRC" -maxdepth 2 -iname 'kernel*.tar*' | head -n 1)
      [[ -n "$inner" ]] && tar -xf "$inner" -C "$SRC"
    fi
  else
    rm -rf "$SRC"
    if ! git clone -q --depth 1 ${KERNEL_REF:+--branch "$KERNEL_REF"} "$KERNEL_SOURCE" "$SRC" 2>/dev/null; then
      [[ -n "$KERNEL_REF" ]] || die "could not clone $KERNEL_SOURCE"
      # KERNEL_REF may be a commit rather than a branch or tag
      rm -rf "$SRC"; git init -q "$SRC"
      git -C "$SRC" fetch -q --depth 1 "$KERNEL_SOURCE" "$KERNEL_REF" && git -C "$SRC" checkout -q FETCH_HEAD \
        || die "could not fetch $KERNEL_REF from $KERNEL_SOURCE"
    fi
  fi
  if [[ -n "$KERNEL_DIR" ]]; then
    KSRC="$SRC/$KERNEL_DIR"
  else
    # the top Makefile of a kernel tree says VERSION / PATCHLEVEL; take the shallowest
    KSRC=$(find "$SRC" -maxdepth 3 -name Makefile -print0 | xargs -0 grep -l '^PATCHLEVEL = ' 2>/dev/null \
      | awk '{ print length($0) " " $0 }' | sort -n | head -n 1 | cut -d' ' -f2-)
    KSRC=${KSRC%/Makefile}
  fi
  [[ -n "$KSRC" && -f "$KSRC/Makefile" ]] || die "no kernel Makefile found in the source; set KERNEL_DIR in custom-lkm/build.conf"
  local v p s
  v=$(sed -n 's/^VERSION = //p' "$KSRC/Makefile"); p=$(sed -n 's/^PATCHLEVEL = //p' "$KSRC/Makefile"); s=$(sed -n 's/^SUBLEVEL = //p' "$KSRC/Makefile")
  SRC_VER="$v.$p.$s"; KVER=$(( v * 100 + p ))
  local rel=${RELEASE%%[-+]*}
  if [[ "${rel%.*}" != "$v.$p" ]]; then
    die "The source is Linux $SRC_VER but the phone runs $RELEASE: that is another kernel. Check KERNEL_SOURCE / KERNEL_REF."
  elif [[ "$rel" != "$SRC_VER" ]]; then
    warn "The source is Linux $SRC_VER, the phone runs $rel: close, but structures can differ between the two. Use the exact source if the object does not load."
  fi
}

# ---- configure, build, check -------------------------------------------------
build_config() {
  O="$WORK/obj"; rm -rf "$O"; mkdir -p "$O"
  if [[ "$(dval CONFIG)" == gzip-base64 ]]; then
    sed -n '/^-----BEGIN CONFIG-----$/,/^-----END CONFIG-----$/p' "$DUMP" | sed '1d;$d' | tr -d '\r' | base64 -d | gunzip > "$O/.config" \
      || die "the config in the dump is damaged: dump it again"
    cp "$O/.config" "$WORK/config.phone"
    CONFIG_FROM="the phone (/proc/config.gz)"
  else
    make -s -C "$KSRC" O="$O" "${MAKEV[@]}" "$DEFCONFIG" || die "make $DEFCONFIG failed"
    CONFIG_FROM="$DEFCONFIG"
  fi
  make -s -C "$KSRC" O="$O" "${MAKEV[@]}" olddefconfig >/dev/null 2>&1 || make -s -C "$KSRC" O="$O" "${MAKEV[@]}" oldconfig </dev/null >/dev/null 2>&1 || true
  # Options the toolchain here could not keep (olddefconfig drops what a compiler cannot do): any that shape
  # task_struct or the calling convention can make the object refuse to load (layout check) or misbehave.
  if [[ -f "$WORK/config.phone" ]]; then
    CONFIG_CHANGED=$(diff <(grep -E '^CONFIG_[A-Z0-9_]+=' "$WORK/config.phone" | grep -vE '^CONFIG_(CC_|CLANG_|GCC_|LD_|AS_|LLD_|TOOLS_|PAHOLE_|RUSTC_|RUST|PLUGIN_|KASAN_STACK)' | sort) \
                         <(grep -E '^CONFIG_[A-Z0-9_]+=' "$O/.config" | grep -vE '^CONFIG_(CC_|CLANG_|GCC_|LD_|AS_|LLD_|TOOLS_|PAHOLE_|RUSTC_|RUST|PLUGIN_|KASAN_STACK)' | sort) \
                    | sed -n 's/^< //p' | head -n 40 || true)
    if [[ -n "$CONFIG_CHANGED" ]]; then
      warn "Some of the phone's config did not survive this toolchain (first ones: $(echo "$CONFIG_CHANGED" | head -n 5 | tr '\n' ' ')). If the object does not load, set TOOLCHAIN to the exact clang revision."
    fi
  fi
  # The phone's config keeps the absolute whitelist path from the kernel CI
  # runner that built it. That file is not here. The Pixel 4.19 tree ships the
  # same list as android/abi_gki_aarch64_redbull; flatten it and point the
  # config at the copy, or modules_prepare stops with "whitelist file not found".
  local wl src raw n
  wl=$(sed -n 's/^CONFIG_UNUSED_KSYMS_WHITELIST=//p' "$O/.config" | head -n 1 | tr -d '"')
  [[ -n "$wl" ]] || return 0
  [[ "$wl" == /* ]] || wl="$KSRC/$wl"
  [[ -f "$wl" ]] && return 0
  src="$KSRC/android/abi_gki_aarch64_redbull"
  [[ -f "$src" ]] || die "KMI whitelist is missing ($(basename "$wl")), and $src is not in this kernel source"
  raw="$O/abi_symbollist.raw"
  n=$(python3 - "$src" "$raw" << 'PY'
import configparser, sys
sl = configparser.ConfigParser(allow_no_value=True, strict=False)
sl.optionxform = str
with open(sys.argv[1]) as fh:
    sl.read_file(fh)
ksyms = set()
for section in sl.sections():
    if section.endswith(("whitelist", "symbol_list")):
        ksyms.update(sl[section])
with open(sys.argv[2], "w") as out:
    out.write("\n".join(sorted(ksyms)) + "\n")
print(len(ksyms))
PY
)
  "$KSRC/scripts/config" --file "$O/.config" --set-str UNUSED_KSYMS_WHITELIST "$raw"
  make -s -C "$KSRC" O="$O" "${MAKEV[@]}" olddefconfig >/dev/null
  note "KMI whitelist was not on this runner; using $src ($n symbols)"
}

build_module() {
  make -s -C "$KSRC" O="$O" "${MAKEV[@]}" -j"$(nproc)" modules_prepare || die "modules_prepare failed (see the log above); MAKE_ARGS or TOOLCHAIN may need setting"
  # vermagic = this exact kernel: UTS_RELEASE is what modules_prepare generated from the source; use the phone's
  printf '#define UTS_RELEASE "%s"\n' "$RELEASE" > "$O/include/generated/utsrelease.h"
  printf '%s\n' "$RELEASE" > "$O/include/config/kernel.release"
  MOD="$WORK/mod"; rm -rf "$MOD"; cp -r "$ROOT/lkm/kernel" "$MOD"
  make -C "$KSRC" O="$O" "${MAKEV[@]}" M="$MOD" -j"$(nproc)" modules 2>&1 | grep -vE 'WARNING: modpost: .* undefined!|Module.symvers is missing|unresolved symbol warnings|may not have dependencies|suppressed [0-9]+ unresolved' || true
  [[ -f "$MOD/rkpvb.ko" ]] || die "the module did not build (see the log above)"
  $STRIP_BIN --strip-debug "$MOD/rkpvb.ko" 2>/dev/null || true
}

check_module() {
  local info vm name
  local oc
  for oc in aarch64-linux-gnu-objcopy llvm-objcopy objcopy; do command -v "$oc" >/dev/null && break; done
  info=$("$oc" -O binary -j .modinfo "$MOD/rkpvb.ko" /dev/stdout 2>/dev/null | tr '\0' '\n' || true)
  [[ -n "$info" ]] || info=$(strings -a "$MOD/rkpvb.ko")
  vm=$(printf '%s\n' "$info" | sed -n 's/^vermagic=//p' | head -n 1)
  name=$(printf '%s\n' "$info" | sed -n 's/^name=//p' | head -n 1)
  [[ "$vm" == "$RELEASE "* ]] || die "the object's vermagic '$vm' does not start with '$RELEASE'"
  [[ -z "$name" || "$name" == rkpvb ]] || die "the object is named '$name', not rkpvb"
  VERMAGIC=$vm
  if [[ -n "$DONOR_VERMAGIC" && "${DONOR_VERMAGIC#* }" != "${vm#* }" ]]; then
    warn "This kernel's own modules say '${DONOR_VERMAGIC#* }' after the release, this object '${vm#* }': the module loader patches the vermagic, but the difference means the config is not the phone's."
  fi
}

write_output() {
  mkdir -p "$OUT"
  cp "$MOD/rkpvb.ko" "$OUT/rkpvb.ko"
  {
    echo "rkpvb.ko for $RELEASE${MODEL:+ ($MODEL)}"
    echo "vermagic: $VERMAGIC"
    echo "source: $KERNEL_SOURCE${KERNEL_REF:+ @ $KERNEL_REF}${KERNEL_DIR:+ ($KERNEL_DIR)}, Linux $SRC_VER"
    echo "config: $CONFIG_FROM"
    echo "toolchain: $TOOLCHAIN_USED"
    echo "module source: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo '?')"
    if ((${#WARNINGS[@]})); then echo "warnings:"; printf '  - %s\n' "${WARNINGS[@]}"; fi
  } > "$OUT/build-info.txt"
  cat "$OUT/build-info.txt"
  sha256sum "$OUT/rkpvb.ko"
}

cmd_build() {
  [[ -n "$DUMP" && -f "$DUMP" ]] || { note "No kernel info to build from."; return 0; }
  load_settings
  pick_toolchain
  mkdir -p "$WORK" "$TC_DIR"
  fetch_source
  setup_toolchain
  echo "Linux $SRC_VER from $KSRC, phone runs $RELEASE; toolchain: $TOOLCHAIN_USED"
  echo "make variables: ${MAKEV[*]}"
  build_config
  build_module
  check_module
  write_output
}

case "${1:-}" in
  plan)  cmd_plan ;;
  build) cmd_build ;;
  *) echo "usage: build.sh plan|build" >&2; exit 2 ;;
esac
