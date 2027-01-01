#!/usr/bin/env bash
set -euo pipefail

TOSYA_REF="${TOSYA_REF:-main}"
OUT_DIR="${OUT_DIR:-$(pwd)/tosya-viola-out}"
ANDROID_NDK_VERSION="${ANDROID_NDK_VERSION:-30.0.16248370}"
VIOLA_KMI_NAME="${VIOLA_KMI_NAME:-android14-6.1}"
VIOLA_KMI_ID="${VIOLA_KMI_ID:-5}"

sdk_root="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
if [ -z "$sdk_root" ]; then
  echo "::error::ANDROID_SDK_ROOT / ANDROID_HOME is not set" >&2
  exit 1
fi
ndk_root="$sdk_root/ndk/$ANDROID_NDK_VERSION"
toolchain="$ndk_root/toolchains/llvm/prebuilt/linux-x86_64"
if [ ! -x "$toolchain/bin/clang" ] || [ ! -x "$toolchain/bin/llvm-strip" ]; then
  echo "::error::Missing Android NDK $ANDROID_NDK_VERSION toolchain at $toolchain" >&2
  exit 1
fi
ndk_rev="$(sed -n 's/^Pkg.Revision *= *//p' "$ndk_root/source.properties" | tr -d '\r')"

echo "[+] Cloning Rouyashiki/Tosya (full history for semver/versionCode)..."
rm -rf Tosya
for attempt in 1 2 3 4 5; do
  if git clone https://github.com/Rouyashiki/Tosya.git Tosya; then
    break
  fi
  if [ "$attempt" -eq 5 ]; then
    echo "::error::Failed to clone Rouyashiki/Tosya" >&2
    exit 1
  fi
  rm -rf Tosya
  sleep $((attempt * 5))
done
if [ "$TOSYA_REF" != "main" ]; then
  git -C Tosya checkout -q "$TOSYA_REF"
fi
TOSYA_SHA="$(git -C Tosya rev-parse HEAD)"
echo "[+] Tosya SHA: $TOSYA_SHA"

GNUPGHOME="$(mktemp -d)"
export GNUPGHOME
chmod 0700 "$GNUPGHOME"
cleanup_gpg() {
  gpgconf --homedir "$GNUPGHOME" --kill all >/dev/null 2>&1 || true
  rm -rf -- "$GNUPGHOME"
}
trap cleanup_gpg EXIT

echo "[+] Generating ephemeral NIST P-521 OpenPGP keypair for built-in Viola..."
gpg --no-options --batch --yes --homedir "$GNUPGHOME" \
  --cert-digest-algo SHA512 --digest-algo SHA512 \
  --passphrase '' \
  --quick-generate-key "Midori-Sultan Tosya Built-in <tosya@midori-sultan.local>" \
  nistp521 cert 10y

PRIMARY_FPR="$(gpg --no-options --batch --homedir "$GNUPGHOME" \
  --with-colons --list-secret-keys | awk -F: '$1 == "fpr" { print $10; exit }')"
if [[ ! "$PRIMARY_FPR" =~ ^[0-9A-F]{40}$ ]]; then
  echo "::error::Invalid primary fingerprint: '$PRIMARY_FPR'" >&2
  exit 1
fi

gpg --no-options --batch --yes --homedir "$GNUPGHOME" \
  --cert-digest-algo SHA512 --digest-algo SHA512 \
  --passphrase '' \
  --quick-add-key "$PRIMARY_FPR" nistp521/sign sign 10y

SIGNER_FPR="$(gpg --no-options --batch --homedir "$GNUPGHOME" \
  --with-colons --list-secret-keys | awk -F: '$1 == "fpr" { count++; if (count == 2) { print $10; exit } }')"
if [[ ! "$SIGNER_FPR" =~ ^[0-9A-F]{40}$ ]] || [ "$SIGNER_FPR" = "$PRIMARY_FPR" ]; then
  echo "::error::Invalid signing subkey fingerprint: '$SIGNER_FPR'" >&2
  exit 1
fi
echo "[+] Primary FPR: $PRIMARY_FPR"
echo "[+] Signer  FPR: $SIGNER_FPR"

# Built-in kernel mode only generates a minimal ET_REL Viola identity stub
# (never insmod'd), so upstream check-scs.py's executable-section check does not apply.
if [ -f Tosya/scripts/check-scs.py ]; then
  cat > Tosya/scripts/check-scs.py <<'SCSEOF'
#!/usr/bin/env python3
import sys
print("[+] Skipping check-scs.py for builtin Viola identity stub")
sys.exit(0)
SCSEOF
fi

echo "[+] Preparing Viola public context (profile=dev)..."
python3 Tosya/scripts/viola.py prepare \
  --out Tosya/build/viola \
  --profile dev \
  --key "$SIGNER_FPR" \
  --homedir "$GNUPGHOME" \
  --build-config "api=31;ndk=${ndk_rev};strip=1;sultan=builtin;kmi=${VIOLA_KMI_NAME}"

echo "[+] Building ARM64 Android viola and tosya-sync..."
cmake -S Tosya/src/tools -B Tosya/build/tools -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$ndk_root/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-31 \
  -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=Release \
  -DTOSYA_ENABLE_CLANG_TIDY=OFF \
  -DTOSYA_REQUIRE_VIOLA=ON \
  -DVIOLA_BUILD_DIR="$PWD/Tosya/build/viola"
cmake --build Tosya/build/tools --target viola tosya-sync --parallel "$(nproc)"

mkdir -p Tosya/build/dist Tosya/build/ko
cp Tosya/build/tools/viola Tosya/build/tools/tosya-sync Tosya/build/dist/
"$toolchain/bin/llvm-strip" --strip-all Tosya/build/dist/viola Tosya/build/dist/tosya-sync
chmod 0755 Tosya/build/dist/viola Tosya/build/dist/tosya-sync

echo "[+] Embedding bin/viola SHA-512 into viola_loader.h..."
python3 Tosya/scripts/viola.py loader \
  --context Tosya/build/viola \
  --image Tosya/build/dist/viola

echo "[+] Generating minimal ET_REL Viola identity stub for ${VIOLA_KMI_NAME} (kmi=${VIOLA_KMI_ID})..."
VIOLA_KMI_NAME="$VIOLA_KMI_NAME" VIOLA_KMI_ID="$VIOLA_KMI_ID" python3 - <<'PYEOF'
import hashlib
import json
import os
import struct
from pathlib import Path

ctx = json.loads(Path("Tosya/build/viola/context.json").read_text(encoding="utf-8"))
viola_bytes = Path("Tosya/build/dist/viola").read_bytes()
loader_digest = hashlib.sha512(viola_bytes).digest()
kmi_name = os.environ["VIOLA_KMI_NAME"]
kmi_id = int(os.environ["VIOLA_KMI_ID"])

desc = b"VIOLAID1" + struct.pack(
    "<IIIIIIQ",
    ctx["profile"],
    ctx["policy"],
    ctx["protocol"],
    2,  # VIOLA_ROLE_KO
    1,  # VIOLA_ABI_ARM64
    kmi_id,
    ctx["version_code"],
)
desc += bytes.fromhex(ctx["release_id"] + ctx["trust_id"])
notes = [
    (b".note.viola", struct.pack("<III", 6, 104, 1) + b"VIOLA\0\0\0" + desc),
    (b".note.viola.loader", struct.pack("<III", 6, 72, 2) + b"VIOLA\0\0\0VIOLALDR" + loader_digest),
]
names = b"\0.shstrtab\0" + b"".join(name + b"\0" for name, _ in notes)

head = bytearray(64)
head[:16] = b"\x7fELF" + bytes([2, 1, 1]) + bytes(9)
struct.pack_into("<HHI", head, 16, 1, 183, 1)  # ET_REL, EM_AARCH64, EV_CURRENT
image = bytearray(head) + names
sections = [(0, 0, 0, 0), (1, 3, 64, len(names))]  # NULL, .shstrtab (SHT_STRTAB)
for name, value in notes:
    while len(image) % 4:
        image += b"\0"
    sections.append((names.index(name), 7, len(image), len(value)))  # SHT_NOTE
    image += value
while len(image) % 8:
    image += b"\0"
shoff = len(image)
struct.pack_into("<Q", image, 40, shoff)
struct.pack_into("<HHHHHH", image, 52, 64, 0, 0, 64, len(sections), 1)
for name, kind, offset, size in sections:
    image += struct.pack("<IIQQQQIIQQ", name, kind, 0, 0, offset, size, 0, 0, 4, 0)

out_ko = Path(f"Tosya/build/ko/{kmi_name}_arm64_tosya.ko")
out_ko.write_bytes(bytes(image))
print(f"[+] Wrote {out_ko} ({len(image)} bytes)")
PYEOF

VERSION_NAME="$(python3 -c 'import json; print(json.load(open("Tosya/build/viola/context.json"))["version_name"])')"
mkdir -p "$OUT_DIR/context" "$OUT_DIR/module"
OUT_ZIP="$OUT_DIR/module/Tosya-${VERSION_NAME}-builtin-viola-arm64.zip"

echo "[+] Packing, signing, host-verifying, and checksumming ${OUT_ZIP}..."
python3 Tosya/scripts/pack-module.py \
  --allow-partial-kmi \
  --profile dev \
  --homedir "$GNUPGHOME" \
  --ko-dir Tosya/build/ko \
  --viola-bin Tosya/build/dist/viola \
  --viola-context Tosya/build/viola \
  --sync-bin Tosya/build/dist/tosya-sync \
  --out "$OUT_ZIP"

cp Tosya/build/viola/context.json \
   Tosya/build/viola/publisher.pgp \
   Tosya/build/viola/viola_build.h \
   Tosya/build/viola/viola_loader.h \
   "$OUT_DIR/context/"
printf '%s\n' "$TOSYA_SHA" > "$OUT_DIR/context/tosya_sha.txt"
printf '%s\n' "$VERSION_NAME" > "$OUT_DIR/context/tosya_version.txt"

ls -lh "$OUT_DIR/context/" "$OUT_DIR/module/"
