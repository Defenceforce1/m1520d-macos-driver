#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "${1:-.deps}"
DEPS=$(CDPATH= cd -- "${1:-.deps}" && pwd)
NPROC=$(sysctl -n hw.ncpu)
[ "$NPROC" -le 8 ] || NPROC=8
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-27.2}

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
for patch in pappl-listener.patch pappl-bonjour.patch pappl-raster.patch pappl-tone.patch pappl-spool-raster.patch pappl-custom-media.patch pappl-queue-recovery.patch pappl-impression-count.patch pappl-activation.patch pappl-restore-admission.patch pappl-validate-media.patch pappl-copy-limit.patch pappl-default-duplex.patch pappl-external-dnssd.patch pappl-cups-transport.patch pappl-print-policy.patch pappl-ipv6-uri.patch pappl-printer-status.patch; do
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
if ! cmp -s "$ROOT/src/airprint-policy.h" "$DEPS/pappl/pappl/m1520d-policy.h"; then
    touch "$rebuild_marker"
    cp "$ROOT/src/airprint-policy.h" "$DEPS/pappl/pappl/m1520d-policy.h"
fi
if [ -n "$pending" ]; then
    touch "$rebuild_marker"
fi
for patch in $pending; do
    git -C "$DEPS/pappl" apply "$ROOT/scripts/$patch"
done
(cd "$DEPS/pappl"
 # IPP uses system libcups. The optional PAPPL web certificate editor is
 # never exposed by this driver, so it needs no separate crypto provider.
 if [ ! -f Makedefs ] || [ ! -f config.h ] || ! ./config.status --config | grep -q -- '--with-tls=cups'; then
     touch "$rebuild_marker"
     PKGCONFIG=/usr/bin/false ./configure --disable-libusb \
         --disable-libjpeg --disable-libpng --enable-static --disable-shared --with-tls=cups
 fi
 if [ -f "$rebuild_marker" ]; then make -C pappl clean; fi
 make -C pappl -j "$NPROC" libpappl.a
 if [ -f "$rebuild_marker" ]; then rm "$rebuild_marker"; fi)
