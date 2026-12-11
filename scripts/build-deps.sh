#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "${1:-.deps}"
DEPS=$(CDPATH= cd -- "${1:-.deps}" && pwd)
NPROC=$(sysctl -n hw.ncpu)
[ "$NPROC" -le 8 ] || NPROC=8
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-27.2}
export OPENSSL_SOURCE="$DEPS/openssl-3.5.10"

fetch() {
    url=$1
    archive=$2
    sha=$3
    if [ ! -f "$DEPS/$archive" ]; then
        curl --fail --location --silent --show-error --retry 2 --proto '=https' \
            "$url" -o "$DEPS/$archive.part"
        mv "$DEPS/$archive.part" "$DEPS/$archive"
    fi
    printf '%s  %s\n' "$sha" "$DEPS/$archive" | shasum -a 256 -c -
}

fetch https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2 \
    libusb-1.0.30.tar.bz2 fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
fetch https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz \
    openssl-3.5.10.tar.gz 809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03

if [ ! -d "$OPENSSL_SOURCE" ]; then
    tar -xzf "$DEPS/openssl-3.5.10.tar.gz" -C "$DEPS"
fi
# OpenSSL embeds its configuration search path even when linked statically.
# Never point a distributed helper at the build user's home directory.
# Only build archives here. No files are installed under this prefix.
openssl_prefix=/Library/Printers/M1520D/openssl
if [ ! -f "$OPENSSL_SOURCE/libssl.a" ] || [ ! -f "$OPENSSL_SOURCE/libcrypto.a" ] ||
    ! grep -Fqx "INSTALLTOP=$openssl_prefix" "$OPENSSL_SOURCE/Makefile" 2>/dev/null; then
    (cd "$OPENSSL_SOURCE"
     if [ -f Makefile ]; then make clean; fi
     ./Configure darwin64-arm64-cc no-shared no-tests --prefix="$openssl_prefix"
     make -j "$NPROC" build_libs)
fi

if [ ! -d "$DEPS/libusb-1.0.30" ]; then
    tar -xjf "$DEPS/libusb-1.0.30.tar.bz2" -C "$DEPS"
fi
if [ ! -f "$DEPS/libusb-1.0.30/libusb/.libs/libusb-1.0.a" ]; then
    (cd "$DEPS/libusb-1.0.30"
     ./configure --disable-shared --enable-static --disable-examples-build
     make -j "$NPROC")
fi

if [ ! -d "$DEPS/pappl" ]; then
    git -c advice.detachedHead=false clone --depth 1 --branch v1.4.13 \
        https://github.com/michaelrsweet/pappl.git "$DEPS/pappl"
fi
[ "$(git -C "$DEPS/pappl" rev-parse HEAD)" = '33e5c2fd340d4b65631e60df235ae744551df8d5' ]
newest_first=
for patch in pappl-listener.patch pappl-bonjour.patch pappl-raster.patch pappl-tone.patch pappl-spool-raster.patch pappl-custom-media.patch pappl-queue-recovery.patch pappl-impression-count.patch pappl-activation.patch pappl-restore-admission.patch pappl-validate-media.patch pappl-copy-limit.patch; do
    newest_first="$patch $newest_first"
done
# The patches are applied as an ordered series. Newer patches can change the
# context of older ones, so find the installed prefix from the newest end.
pending=
for patch in $newest_first; do
    if git -C "$DEPS/pappl" apply --reverse --check "$ROOT/scripts/$patch" 2>/dev/null; then
        break
    fi
    pending="$patch $pending"
done
rebuild_marker="$DEPS/pappl/.m1520d-clean-rebuild"
if [ -n "$pending" ]; then
    touch "$rebuild_marker"
fi
for patch in $pending; do
    git -C "$DEPS/pappl" apply "$ROOT/scripts/$patch"
done
(cd "$DEPS/pappl"
 if [ ! -f Makedefs ]; then
     PKGCONFIG="$ROOT/scripts/pkg-config-openssl" ./configure --disable-libusb \
         --disable-libjpeg --disable-libpng --enable-static --disable-shared --with-tls=openssl
 fi
 if [ -f "$rebuild_marker" ]; then make -C pappl clean; fi
 make -C pappl -j "$NPROC" libpappl.a
 if [ -f "$rebuild_marker" ]; then rm "$rebuild_marker"; fi)
