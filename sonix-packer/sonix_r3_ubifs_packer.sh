#!/bin/bash
#
# Builds a safe UBIFS firmware image (r3.upt) for the HiBy R3 (Gen 1, Bar
# version) on top of official HiBy firmware 3.7 (Bar).
#
# Safety properties:
#   - Refuses anything other than the verified official 3.7 Bar r3.upt
#     (never flashes a Bar kernel onto a Slash R3).
#   - Keeps the stock kernel (UIMAGE.BIN) byte-for-byte untouched.
#   - Keeps the stock HiByOS player and UI completely intact; installs Sonix
#     alongside it via /ui_data/player with automatic crash-loop fallback and
#     SD-card /mnt/sd_0/hiby_stock escape hatch.
#   - Verifies the repacked ISO and MD5s before writing the output file.
#
# Usage:
#   ./sonix_r3_ubifs_packer.sh <official_r3_3.7_bar.upt> <output_r3.upt> [ssh_pubkey.pub]
#
# Required tools (Linux / Debian container):
#   isoinfo, genisoimage, mkfs.ubifs (mtd-utils), fakeroot, python3, ubireader_extract_files

set -euo pipefail
umask 022

EXPECTED_SHA256="38f646749055c640f65c959770dbf8b0244623a9d5f677cf3b552e20fae46dd1"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLAYER_BIN="${PLAYER_BIN:-$SCRIPT_DIR/sonix_player}"
R3_ASSETS="$SCRIPT_DIR/assets/R3"
SHARED_RES="$SCRIPT_DIR/assets/R3PII/usr/resource/sonix"

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
	echo "Usage: $0 <official_r3_3.7_bar.upt> <output_r3.upt> [ssh_pubkey.pub]" >&2
	exit 2
fi

SRC_UPT="$(readlink -f "$1")"
OUT_UPT="$(readlink -m "$2")"
PUBKEY="${3:--}"
[ "$PUBKEY" = "-" ] || PUBKEY="$(readlink -f "$PUBKEY")"

export PATH="$PATH:/usr/sbin:/sbin"
UBIX="${UBIX:-$(command -v ubireader_extract_files || true)}"

if [ -z "${SONIX_R3_STAGE2:-}" ]; then
	[ -f "$SRC_UPT" ] || { echo "Error: stock firmware not found: $SRC_UPT" >&2; exit 1; }
	[ -f "$PLAYER_BIN" ] || { echo "Error: sonix_player binary not found: $PLAYER_BIN" >&2; exit 1; }
	[ -n "$UBIX" ] && [ -x "$UBIX" ] || { echo "Error: ubireader_extract_files not found (install ubi_reader)" >&2; exit 1; }

	for tool in isoinfo genisoimage mkfs.ubifs fakeroot python3 md5sum sha256sum; do
		command -v "$tool" >/dev/null || { echo "Error: missing required tool: $tool" >&2; exit 1; }
	done

	got_sha="$(sha256sum "$SRC_UPT" | awk '{print $1}')"
	if [ "$got_sha" != "$EXPECTED_SHA256" ]; then
		echo "Error: input is NOT the verified official HiBy R3 3.7 Bar firmware!" >&2
		echo "  expected: $EXPECTED_SHA256" >&2
		echo "  got:      $got_sha" >&2
		exit 1
	fi

	sh -n "$R3_ASSETS/ui_data/player"
	if [ "$PUBKEY" != "-" ]; then
		[ -f "$PUBKEY" ] || { echo "Error: SSH public key not found: $PUBKEY" >&2; exit 1; }
	fi

	SONIX_R3_STAGE2=1 UBIX="$UBIX" PLAYER_BIN="$PLAYER_BIN" exec fakeroot -- "$0" "$SRC_UPT" "$OUT_UPT" "$PUBKEY"
fi

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

mkdir -p "$WORK/orig" "$WORK/stage" "$WORK/iso" "$WORK/verify"

echo "==> Extracting stock R3 3.7 Bar .upt..."
for f in SYSTEM.UBI UIMAGE.BIN UPDATE.TXT VERSION.TXT _GITIGNO.; do
	isoinfo -i "$SRC_UPT" -x "/$f;1" > "$WORK/orig/$f" 2>/dev/null || true
	if [ "$f" != "_GITIGNO." ] && [ ! -s "$WORK/orig/$f" ]; then
		echo "Error: $f missing from stock .upt" >&2
		exit 1
	fi
done

echo "==> Extracting stock UBIFS rootfs..."
"$UBIX" -k -o "$WORK/stage" "$WORK/orig/SYSTEM.UBI" >/dev/null
S="$WORK/stage"
[ -x "$S/usr/bin/hiby_player.sh" ] || { echo "Error: unexpected rootfs layout in $S" >&2; exit 1; }
EXTRACTED_COUNT="$(find "$S" | wc -l)"
if [ "$EXTRACTED_COUNT" -lt 3000 ]; then
	echo "Error: ubireader_extract_files extracted only $EXTRACTED_COUNT entries (expected >= 3000); use Python 3.9+ / current ubi_reader!" >&2
	exit 1
fi

echo "==> Installing Sonix Player + R3 resources (keeping stock HiByOS intact)..."
install -d -m 0755 -o 0 -g 0 "$S/ui_data"
install -d -m 0755 -o 0 -g 0 "$S/var/empty"
install -m 0755 -o 0 -g 0 "$PLAYER_BIN" "$S/usr/bin/sonix_player"
install -m 0755 -o 0 -g 0 "$R3_ASSETS/ui_data/player" "$S/ui_data/player"
if [ -f "$SCRIPT_DIR/assets/R3PII/etc/ssl/cert.pem" ]; then
	install -d -m 0755 -o 0 -g 0 "$S/etc/ssl"
	install -m 0644 -o 0 -g 0 "$SCRIPT_DIR/assets/R3PII/etc/ssl/cert.pem" "$S/etc/ssl/cert.pem"
fi
if [ -n "${R3_SYSLIBS_DIR:-}" ] && [ -d "$R3_SYSLIBS_DIR" ]; then
	for so in libfdk-aac.so.2 libcrypto.so.1.1 libssl.so.1.1 libsndfile.so.1; do
		if [ -f "$R3_SYSLIBS_DIR/$so" ]; then
			install -m 0755 -o 0 -g 0 "$R3_SYSLIBS_DIR/$so" "$S/usr/lib/$so"
		fi
	done
fi
if [ "$PUBKEY" != "-" ]; then
	install -m 0600 -o 0 -g 0 "$PUBKEY" "$S/ui_data/authorized_keys"
fi

# Resource tree: languages, runtime GUI assets, system-info.json, and symlinks
# to the stock R3 fonts so we keep stock HiByOS intact and stay well inside UBIFS.
SONIX_RES="$S/usr/resource/sonix"
install -d -m 0755 -o 0 -g 0 "$SONIX_RES/components" "$SONIX_RES/fonts" "$SONIX_RES/gui" "$SONIX_RES/language"
cp -a "$SHARED_RES/language/." "$SONIX_RES/language/"
cp -a "$SHARED_RES/gui/." "$SONIX_RES/gui/"
install -m 0644 -o 0 -g 0 "$R3_ASSETS/usr/resource/sonix/components/system-info.json" "$SONIX_RES/components/system-info.json"

BUILD_STAMP="$(date -u +%Y%m%d%H%M)"
python3 - "$SONIX_RES/components/system-info.json" "$BUILD_STAMP" "${OS_VERSION:-}" <<'EOF'
import json, sys
p, stamp, os_ver = sys.argv[1], sys.argv[2], sys.argv[3]
with open(p, "r", encoding="utf-8") as f:
    data = json.load(f)
assert data.get("device-name") == "HiBy R3", f"unexpected device-name: {data.get('device-name')}"
data["build_version"] = stamp
if os_ver:
    data["OS_version"] = os_ver
with open(p, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4)
    f.write("\n")
EOF

# Copy Sonix's own MiSans default.otf so vertical metrics match the UI without
# clipping descenders (g/p/q/y); omit bold.otf in this dual-boot image so stock
# HiByOS stays intact within the 480-LEB UBIFS ceiling (fonts.c falls back to
# default.otf for bold). Symlink Korean/Thai from stock R3.
install -m 0644 -o 0 -g 0 "$SHARED_RES/fonts/default.otf" "$SONIX_RES/fonts/default.otf"
[ -f "$S/usr/resource/fonts/Korean.ttf" ] && ln -sfn /usr/resource/fonts/Korean.ttf "$SONIX_RES/fonts/korean.otf"
[ -f "$S/usr/resource/fonts/Thai.ttf" ] && ln -sfn /usr/resource/fonts/Thai.ttf "$SONIX_RES/fonts/thai.otf"

# Fix ownership across added files
chown -R 0:0 "$SONIX_RES" "$S/ui_data"

echo "==> Repacking UBIFS (stock R3 geometry: -m 2048 -e 126976 -c 480)..."
mkfs.ubifs -r "$S" -m 2048 -e 126976 -c 480 -o "$WORK/iso/SYSTEM.UBI"
UBI_SIZE="$(stat -c%s "$WORK/iso/SYSTEM.UBI")"
UBI_MAX=$((480 * 126976))
echo "    SYSTEM.UBI size: $((UBI_SIZE / 1024 / 1024)) MB ($UBI_SIZE / $UBI_MAX bytes)"
if [ "$UBI_SIZE" -gt "$UBI_MAX" ]; then
	echo "Error: SYSTEM.UBI exceeds 480-LEB UBIFS ceiling!" >&2
	exit 1
fi

echo "==> Updating UPDATE.TXT MD5 (keeping UIMAGE.BIN untouched)..."
for f in UIMAGE.BIN VERSION.TXT _GITIGNO.; do
	[ -e "$WORK/orig/$f" ] && cp -p "$WORK/orig/$f" "$WORK/iso/$f"
done

NEW_MD5="$(md5sum "$WORK/iso/SYSTEM.UBI" | awk '{print $1}')"
python3 - "$WORK/orig/UPDATE.TXT" "$WORK/iso/UPDATE.TXT" "$NEW_MD5" <<'EOF'
import re, sys
src, dst, md5 = sys.argv[1:4]
text = open(src, "rb").read().decode("utf-8")
m = re.search(r"(rootfs=\{[^}]*?md5=)([0-9a-f]{32})", text, flags=re.S)
assert m, "rootfs md5 block not found in UPDATE.TXT"
out = text[:m.start(2)] + md5 + text[m.end(2):]
open(dst, "wb").write(out.encode("utf-8"))
EOF

echo "==> Packing ISO 9660 .upt image..."
genisoimage -quiet -V CDROM -sysid LINUX -o "$WORK/r3.upt" "$WORK/iso"

echo "==> Verifying produced .upt..."
for f in SYSTEM.UBI UIMAGE.BIN UPDATE.TXT VERSION.TXT; do
	isoinfo -i "$WORK/r3.upt" -x "/$f;1" > "$WORK/verify/$f"
	cmp "$WORK/verify/$f" "$WORK/iso/$f"
done
cmp "$WORK/verify/UIMAGE.BIN" "$WORK/orig/UIMAGE.BIN"
VERIFY_MD5="$(md5sum "$WORK/verify/SYSTEM.UBI" | awk '{print $1}')"
grep -q "$VERIFY_MD5" "$WORK/verify/UPDATE.TXT" || { echo "Error: UPDATE.TXT MD5 mismatch!" >&2; exit 1; }

mkdir -p "$(dirname "$OUT_UPT")"
mv "$WORK/r3.upt" "$OUT_UPT"
echo "==> Done! Verified safe R3 image written to: $OUT_UPT"
ls -lh "$OUT_UPT"
sha256sum "$OUT_UPT"
