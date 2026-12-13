#!/usr/bin/env bash
# Cross-builds two arm64 Debian packages for the CardputerZero (Pi CM0, Debian trixie arm64)
# on an x86-64 PC without root, Docker or qemu:
#
#   zero-link_<VERSION>_arm64.deb - Zero Link (LVGL fbdev + evdev) + its link host
#
# Toolchain: Zig 0.13 (`zig cc` / `zig c++`, target aarch64-linux-gnu.2.38; libc++ linked
# statically into velvet, so no libstdc++ dependency). Sysroot: Debian trixie arm64 .debs fetched
# straight from deb.debian.org (checksums from the signed-by-Release Packages.xz) and unpacked
# with dpkg-deb -x. glibc headers/stubs come from Zig itself, so libc6-dev is NOT in the sysroot.
# fmt is built from Debian's fmtlib source tarball (deb.debian.org) and linked statically.
#
# Usage:   tools/build-cpz-debs.sh            (everything)
# Env:     WORK=<dir>        scratch dir (default ~/.cache/cpzdeb); debs land in $WORK/out
#          ZIG=<path>        zig 0.13 binary
#          OPTIC_DE_SRC=<d>  Optic DE sources (copied, never built in place)
#          LVGL_SRC=<d>      a local LVGL v9.5 checkout (optional; else fetched)
#          VELVET=<d>        the Velvet source tree (default: this script's parent)
#          JOBS=<n>
# Nothing here needs root; nothing is published or installed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VELVET="${VELVET:-$(cd "$HERE/.." && pwd)}"
WORK="${WORK:-$HOME/.cache/cpzdeb}"
ZIG="${ZIG:-$(command -v zig || echo zig)}"
OPTIC_DE_SRC="${OPTIC_DE_SRC:-$HOME/build/opticsuite/runtime/src/main/assets/optic-de}"
LVGL_SRC="${LVGL_SRC:-}"   # a local LVGL v9.5 checkout; empty = CMake fetches it
JOBS="${JOBS:-$(nproc)}"
VERSION="${VERSION:-0.1.0}"   # VERSION=2.1.1~dev1 for a test build
MAINT="Zedward <273751795+zedward856-spec@users.noreply.github.com>"
TARGET=aarch64-linux-gnu.2.38
MA=aarch64-linux-gnu
DEB_MIRROR=https://deb.debian.org/debian
SUITE=trixie

DL="$WORK/dl"            # downloads only (indexes, .debs, source tarball)
SYSROOT="$WORK/sysroot"  # unpacked .debs
TC="$WORK/toolchain"     # our wrappers + CMake toolchain file
OUT="$WORK/out"
BUILD_V="$VELVET/build/arm64"
export ZIG_GLOBAL_CACHE_DIR="$WORK/zig-cache" ZIG_LOCAL_CACHE_DIR="$WORK/zig-cache"

log() { printf '\n==> %s\n' "$*"; }
mkdir -p "$DL/debs" "$DL/src" "$TC" "$OUT"

# ---------------------------------------------------------------------------------------------
# 1. Sysroot from trixie arm64 .debs
# ---------------------------------------------------------------------------------------------
ROOT_PKGS=(
  # velvet (device path: freetype, libpng, zlib; libjpeg only satisfies the CMake check, LVGL
  # decodes JPEG with its built-in TJPGD, so --as-needed drops it from NEEDED)
  libfreetype-dev libpng-dev zlib1g-dev libjpeg62-turbo-dev
  # Optic DE
  libx11-dev libxft-dev libxext-dev libxcursor-dev libxrender-dev libxcomposite-dev
  libxdamage-dev libxfixes-dev libxtst-dev libxi-dev libfontconfig-dev libdbus-1-dev
)
# never pulled into the sysroot: glibc/kernel headers + gcc runtime come from Zig, and
# tooling packages carry nothing to link against
EXCLUDE='^(libc6|libc6-dev|libc-dev-bin|libc-bin|linux-libc-dev|libgcc-s1|libstdc\+\+6|gcc-.*|cpp.*|libcrypt1|libcrypt-dev|rpcsvc-proto|libnsl.*|libtirpc.*|pkgconf.*|pkg-config|debconf.*|dpkg|perl.*|init-system-helpers|x11-common|xorg-sgml-doctools|libpython.*|python3.*|sensible-utils|tzdata|install-info|uuid-dev|libmd0|libbsd0|libbsd-dev|libmd-dev)$'

if [[ ! -s "$DL/Packages.xz" ]]; then
  log "fetch $SUITE arm64 Packages.xz + Sources.xz"
  curl -fsSL -o "$DL/Packages.xz" "$DEB_MIRROR/dists/$SUITE/main/binary-arm64/Packages.xz"
  curl -fsSL -o "$DL/Sources.xz" "$DEB_MIRROR/dists/$SUITE/main/source/Sources.xz"
fi

if [[ ! -f "$SYSROOT/.done" ]]; then
  log "resolve sysroot packages"
  # prints "<filename> <sha256>" for the root packages and their library dependencies
  python3 -I - "$DL/Packages.xz" "$EXCLUDE" "${ROOT_PKGS[@]}" > "$DL/sysroot.list" <<'PY'
import lzma, re, sys
idx, excl, roots = sys.argv[1], re.compile(sys.argv[2]), sys.argv[3:]
pk, provides, cur = {}, {}, {}
for line in lzma.open(idx, 'rt', encoding='utf-8', errors='replace').read().split('\n'):
    if not line.strip():
        if 'Package' in cur and cur['Package'] not in pk:
            pk[cur['Package']] = cur
            for p in cur.get('Provides', '').split(','):
                p = p.strip().split(' ')[0]
                if p: provides.setdefault(p, cur['Package'])
        cur = {}; continue
    if line[0] in ' \t': continue
    k, _, v = line.partition(':'); cur[k] = v.strip()
seen, todo = set(), list(roots)
while todo:
    n = todo.pop()
    if n not in pk: n = provides.get(n, n)
    if n in seen or excl.match(n): continue
    if n not in pk: sys.exit(f'missing package {n}')
    seen.add(n)
    for dep in (pk[n].get('Depends', '') + ',' + pk[n].get('Pre-Depends', '')).split(','):
        dep = dep.strip()
        if dep: todo.append(re.split(r'[ (:]', dep.split('|')[0].strip())[0])
for n in sorted(seen):
    print(pk[n]['Filename'], pk[n]['SHA256'], n, pk[n]['Version'])
PY
  log "download $(wc -l < "$DL/sysroot.list") .debs from $DEB_MIRROR"
  rm -rf "$SYSROOT"; mkdir -p "$SYSROOT"
  while read -r fn sha name ver; do
    f="$DL/debs/$(basename "$fn")"
    [[ -s "$f" ]] || curl -fsSL -o "$f" "$DEB_MIRROR/$fn"
    echo "$sha  $f" | sha256sum -c --quiet - || { echo "checksum mismatch: $f" >&2; exit 1; }
    dpkg-deb -x "$f" "$SYSROOT"
  done < "$DL/sysroot.list"
  # make absolute symlinks (e.g. lib*.so -> /usr/lib/...) relative to the sysroot
  find "$SYSROOT" -type l | while read -r l; do
    t="$(readlink "$l")"
    if [[ "$t" == /* ]]; then ln -sfn "$SYSROOT$t" "$l"; fi
  done
  touch "$SYSROOT/.done"
fi

# fmt: Debian's fmtlib source, built static by velvet's CMake (FetchContent source override)
FMT_TGZ="$DL/src/fmtlib_10.1.1+ds1.orig.tar.gz"
FMT_SHA=7000f214d2628f04174822f8048c573f1608194408d7931121595a03f1c18a17
if [[ ! -s "$FMT_TGZ" ]]; then
  log "fetch fmtlib source"
  curl -fsSL -o "$FMT_TGZ" "$DEB_MIRROR/pool/main/f/fmtlib/$(basename "$FMT_TGZ")"
fi
echo "$FMT_SHA  $FMT_TGZ" | sha256sum -c --quiet -
FMT_SRC="$WORK/fmt-src"
if [[ ! -f "$FMT_SRC/CMakeLists.txt" ]]; then
  rm -rf "$FMT_SRC"; mkdir -p "$FMT_SRC"
  tar -xzf "$FMT_TGZ" -C "$FMT_SRC" --strip-components=1
fi

# ---------------------------------------------------------------------------------------------
# 2. Zig wrappers, pkg-config setup, CMake toolchain file
# ---------------------------------------------------------------------------------------------
SYS_INC="-isystem $SYSROOT/usr/include/$MA -isystem $SYSROOT/usr/include"
SYS_LIB="-L$SYSROOT/usr/lib/$MA -L$SYSROOT/lib/$MA"
for t in cc c++; do
  cat > "$TC/zig-$t" <<EOF
#!/bin/sh
exec "$ZIG" $t -target $TARGET "\$@"
EOF
done
for t in ar ranlib; do
  printf '#!/bin/sh\nexec "%s" %s "$@"\n' "$ZIG" "$t" > "$TC/zig-$t"
done
chmod +x "$TC"/zig-*

cat > "$TC/aarch64-zig.cmake" <<EOF
# generated by build-cpz-debs.sh
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CM0_MULTIARCH $MA CACHE STRING "")
set(CM0_SDK_ROOT "$SYSROOT" CACHE PATH "")
set(CMAKE_C_COMPILER "$TC/zig-cc")
set(CMAKE_CXX_COMPILER "$TC/zig-c++")
set(CMAKE_AR "$TC/zig-ar" CACHE FILEPATH "")
set(CMAKE_RANLIB "$TC/zig-ranlib" CACHE FILEPATH "")
set(CMAKE_C_FLAGS_INIT "-isystem $SYSROOT/usr/include/$MA")
set(CMAKE_CXX_FLAGS_INIT "-isystem $SYSROOT/usr/include/$MA")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-Wl,--as-needed -Wl,--allow-shlib-undefined")
set(CMAKE_FIND_ROOT_PATH "$SYSROOT")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
EOF

export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/$MA/pkgconfig:$SYSROOT/usr/share/pkgconfig"
export PKG_CONFIG_PATH=

check_elf() {  # aarch64 + every NEEDED lib exists in the trixie sysroot (or is glibc)
  local f="$1" n
  file "$f" | grep -q 'ARM aarch64' || { echo "NOT aarch64: $f" >&2; return 1; }
  for n in $(readelf -d "$f" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'); do
    case "$n" in libc.so.6|libm.so.6|libdl.so.2|libpthread.so.0|librt.so.1|ld-linux-aarch64.so.1) continue ;; esac
    [[ -e "$SYSROOT/usr/lib/$MA/$n" || -e "$SYSROOT/lib/$MA/$n" ]] || { echo "$f needs $n, not in sysroot" >&2; return 1; }
  done
  local g; g=$(readelf -V "$f" | grep -o 'GLIBC_2\.[0-9]*' | sort -Vu | tail -1)
  echo "  ok $(basename "$f"): $(readelf -d "$f" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' ')(max ${g:-none})"
}

# Debian package(s) shipping the given sonames, looked up in the unpacked sysroot's file index
soname_pkgs() {
  local n p out=()
  if [[ ! -s "$DL/files.idx" ]]; then
    while read -r fn sha name ver; do
      dpkg-deb -c "$DL/debs/$(basename "$fn")" | awk -v p="$name" '{f=$6; sub(/^\./,"",f); print p, f}'
    done < "$DL/sysroot.list" > "$DL/files.idx"
  fi
  for n in "$@"; do
    case "$n" in libc.so.6|libm.so.6|libdl.so.2|libpthread.so.0|librt.so.1|ld-linux-aarch64.so.1) out+=(libc6); continue ;; esac
    p=$(awk -v n="$n" '$2 ~ ("/" n "$") {print $1; exit}' "$DL/files.idx")
    [[ -n "$p" ]] || { echo "no package ships $n" >&2; return 1; }
    out+=("$p")
  done
  printf '%s\n' "${out[@]}" | sort -u
}

# 100x100 launcher icon like the stock APPLaunch ones (dark rounded tile): the white Optic logo,
# with an optional small caption. Falls back to <fallback> without ImageMagick or the logo.
OPTIC_LOGO="${OPTIC_LOGO:-$HOME/Optic logo/optic-white/optic-transparent.png}"
make_icon() {  # <out.png> <caption or ""> <fallback.png>
  # No caption: the logo alone, drawn from its outline at the icon's size, edge to edge and sharp,
  # on a transparent background (M5's launcher draws the tile behind it). A plate of our own with a
  # shrunken logo inside looked small and soft next to the stock icons.
  if [[ -z "$2" ]] && python3 -c 'import PIL' 2>/dev/null && python3 "$HERE/make-optic-icon.py" "$1" 100 7; then   # 7 px each side: inside the launcher's own frame line
    return
  fi
  if command -v magick >/dev/null 2>&1 && [[ -f "$OPTIC_LOGO" ]]; then
    local sz=72 y=0
    [[ -n "$2" ]] && { sz=60; y=-10; }
    magick -size 100x100 xc:none -fill '#111318' -draw 'roundrectangle 0,0 99,99 22,22' \
      \( "$OPTIC_LOGO" -resize ${sz}x${sz} \) -gravity center -geometry +0+$y -composite \
      ${2:+-fill white -font DejaVu-Sans-Bold -pointsize 15 -gravity south -annotate +0+8 "$2"} \
      -strip -depth 8 "PNG32:$1"
  else
    cp "$3" "$1"
  fi
}

build_deb() {  # <stage> <outfile>
  find "$1" -type d -exec chmod 0755 {} +
  find "$1" -path "$1/DEBIAN" -prune -o -type f -perm /111 -exec chmod 0755 {} + \
       -o -type f -exec chmod 0644 {} +
  find "$1/DEBIAN" -type f ! -name 'post*' ! -name 'pre*' -exec chmod 0644 {} +
  dpkg-deb --root-owner-group -Zxz -b "$1" "$2" >/dev/null
  echo "built $2 ($(du -h "$2" | cut -f1))"
}

# ---------------------------------------------------------------------------------------------
# 3. Package 1: CardputerZero UI (velvet)
# ---------------------------------------------------------------------------------------------
V_PKG=zero-link
V_APPDIR=/usr/share/APPLaunch/apps/$V_PKG      # AppBuilder's APP_INSTALL_DIR convention
log "app: configure $BUILD_V"
cmake -S "$VELVET" -B "$BUILD_V" -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$TC/aarch64-zig.cmake" \
  -DCMAKE_BUILD_TYPE=Release \
  -DUSE_DESKTOP=OFF -DAPP_USE_DRM=OFF \
  -DCM0_SDK_ROOT="$SYSROOT" \
  -DCM0_ALLOW_FETCH_DEPS=ON \
  -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
  ${LVGL_SRC:+"-DFETCHCONTENT_SOURCE_DIR_LVGL=$LVGL_SRC"} \
  -DFETCHCONTENT_SOURCE_DIR_FMT="$FMT_SRC" \
  -DFETCHCONTENT_BASE_DIR="$BUILD_V/_deps" \
  -DAPP_NAME=zero_link \
  -DAPP_ASSETS_ROOT="$V_APPDIR" \
  -DAPP_CONFIG_FILE=/etc/zero-link.conf \
  -DAPP_DISPLAY_NAME=ZeroLink \
  -DAPP_INSTALL_SYSTEMD_SERVICE=OFF \
  -DPTHREAD_LIBRARY=pthread -DM_LIBRARY=m \
  -DBUILD_SHARED_LIBS=OFF -Wno-dev >"$WORK/velvet-configure.log"
log "app: build"
cmake --build "$BUILD_V" --target zero_link -j "$JOBS" >"$WORK/velvet-build.log"

VS="$WORK/stage-zero-link"; rm -rf "$VS"
mkdir -p "$VS/DEBIAN" "$VS/usr/share/APPLaunch/bin" "$VS/usr/share/APPLaunch/applications" \
         "$VS/usr/share/APPLaunch/share/images" "$VS$V_APPDIR" "$VS/etc" "$VS/usr/share/doc/$V_PKG" "$VS/usr/bin"
"$ZIG" objcopy --strip-all "$BUILD_V/zero_link" "$VS/usr/share/APPLaunch/bin/$V_PKG" 2>/dev/null \
  || cp "$BUILD_V/zero_link" "$VS/usr/share/APPLaunch/bin/$V_PKG"
chmod 0755 "$VS/usr/share/APPLaunch/bin/$V_PKG"
for d in audio fonts; do cp -r "$VELVET/assets/$d" "$VS$V_APPDIR/"; done
find "$VS$V_APPDIR" -name .DS_Store -delete
mkdir -p "$VS/usr/lib/zero-link" "$VS/usr/lib/systemd/system"
install -m 755 "$VELVET/host/zero-link-host" "$VS/usr/lib/zero-link/zero-link-host"
install -m 644 "$VELVET/host/zero-link.service" "$VS/usr/lib/systemd/system/zero-link.service"
# launcher icon: in the shared APPLaunch images dir, so it gets a package-unique name
install -m 644 "$VELVET/brand/icon-100.png" "$VS/usr/share/APPLaunch/share/images/$V_PKG.png"
install -m 644 "$VELVET/config/template-app.conf" "$VS/etc/zero-link.conf"
install -m 644 "$VELVET/assets/fonts/LICENSE.txt" "$VS/usr/share/doc/$V_PKG/third-party-assets-license.txt"
[[ -f "$VELVET/LICENSE" ]] && install -m 644 "$VELVET/LICENSE" "$VS/usr/share/doc/$V_PKG/copyright"
cat > "$VS/usr/share/APPLaunch/applications/$V_PKG.desktop" <<DESKTOP
[Desktop Entry]
Name=Zero Link
Exec=/usr/share/APPLaunch/bin/$V_PKG
Terminal=false
Sysplause=true
Icon=share/images/$V_PKG.png
Type=Application
DESKTOP
echo /etc/zero-link.conf > "$VS/DEBIAN/conffiles"
cat > "$VS/DEBIAN/postinst" <<'SH'
#!/bin/sh
set -e
systemctl daemon-reload >/dev/null 2>&1 || true
# an upgrade while the link is on: run the new host
systemctl try-restart zero-link.service >/dev/null 2>&1 || true
SH
cat > "$VS/DEBIAN/prerm" <<'SH'
#!/bin/sh
set -e
[ "$1" = remove ] && systemctl stop zero-link.service >/dev/null 2>&1 || true
SH
chmod 755 "$VS/DEBIAN/postinst" "$VS/DEBIAN/prerm"

log "app: verify ELF"
check_elf "$VS/usr/share/APPLaunch/bin/$V_PKG"
mapfile -t V_NEEDED < <(readelf -d "$VS/usr/share/APPLaunch/bin/$V_PKG" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
V_DEPS="$(soname_pkgs "${V_NEEDED[@]}" | paste -sd, | sed 's/,/, /g')"
cat > "$VS/DEBIAN/control" <<CONTROL
Package: $V_PKG
Version: $VERSION
Architecture: arm64
Maintainer: $MAINT
Section: APPLaunch
Priority: optional
Depends: $V_DEPS, python3
Recommends: sudo
Description: Zero Link - the CardputerZero's screen on an R36S
 Shows the CPZ screen on an R36S handheld connected by USB cable, and types
 the R36S's buttons into the CPZ: A = OK, B = Esc, D-pad = F/Z/X/C, sticks
 = arrows. The link runs as zero-link.service, started from the app only.
CONTROL
build_deb "$VS" "$OUT/${V_PKG}_${VERSION}_arm64.deb"
log "done: $OUT/${V_PKG}_${VERSION}_arm64.deb"
