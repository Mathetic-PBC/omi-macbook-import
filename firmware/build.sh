#!/usr/bin/env bash
#
# Builds the tap-to-mute firmware for the Omi CV1 pendant (nRF5340).
#
#   firmware/build.sh            fetch upstream, apply patches, build, package
#   firmware/build.sh prepare    fetch upstream and apply patches only
#   firmware/build.sh sim        run upstream's simulator on the patched source
#                                (after "prepare"; report in $WORK_DIR/sim)
#
# Needs git and a running Docker. Nothing here talks to a pendant.
#
# Settings (environment):
#   UPSTREAM_COMMIT  upstream commit to build from (default: pinned below)
#   SIGN_VERSION     version in the signed image header (default: the firmware
#                    version in upstream's omi.conf). The bootloader refuses an
#                    image whose header version is lower than the installed one.
#   PATCHES          1 (default) applies patches/*.patch. 0 builds upstream's
#                    source unchanged, e.g. to go back to an older upstream
#                    version under a header version the bootloader accepts.
#   WORK_DIR         scratch directory (default: firmware/.build)
#
# Output: $WORK_DIR/out/
#
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

UPSTREAM_URL=https://github.com/BasedHardware/omi.git
# Omi_CV1_v3.0.24 plus upstream's fix for its battery drain while a phone is
# connected (5d74b2bed and 1b1cfbf82). See README.md, "Base version".
: "${UPSTREAM_COMMIT:=1b1cfbf8254e683629575f50a6538696dade0bf0}"
: "${SIGN_VERSION:=}"
: "${PATCHES:=1}"
: "${WORK_DIR:=$HERE/.build}"

# Same build image and SDK revision as upstream's firmware_release.yml.
CI_IMAGE=ghcr.io/zephyrproject-rtos/ci:v0.26.13@sha256:b0ac6334d1926cd0971a0a444f7adc6dd020e88ee3ce865aa070b6475a3ac4eb
NCS_VERSION=v2.9.0
NCS_REVISION=7787b264984022cda64d9629278942053e6462a5
BOARD=omi/nrf5340/cpuapp
# SHA-256 of the public key that CV1 bootloaders check images against. It is
# the MCUboot sample key, which is public and is the key in upstream's repo.
EXPECTED_KEY_HASH=fc5701dc6135e1323847bdc40f04d2e5bee5833b23c29f93593d00018cfa9994

UPSTREAM_DIR=$WORK_DIR/upstream
NCS_DIR=$WORK_DIR/ncs-$NCS_VERSION
OUT_DIR=$WORK_DIR/out

log() { printf '\n== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Host: fetch the pinned upstream commit and apply the patches.
# ---------------------------------------------------------------------------
prepare() {
  command -v git >/dev/null || die "git is required"
  [[ $UPSTREAM_COMMIT =~ ^[0-9a-f]{40}$ ]] || die "UPSTREAM_COMMIT must be a full 40-character commit id"

  log "Fetching upstream $UPSTREAM_COMMIT"
  mkdir -p "$UPSTREAM_DIR"
  if [ ! -d "$UPSTREAM_DIR/.git" ]; then
    git -C "$UPSTREAM_DIR" init -q
    git -C "$UPSTREAM_DIR" remote add origin "$UPSTREAM_URL"
    # Only the firmware tree is needed; the repository is large.
    git -C "$UPSTREAM_DIR" sparse-checkout init --no-cone
    git -C "$UPSTREAM_DIR" sparse-checkout set '/omi/firmware/'
  fi
  git -C "$UPSTREAM_DIR" fetch -q --depth 1 --filter=blob:none origin "$UPSTREAM_COMMIT"
  git -C "$UPSTREAM_DIR" checkout -q -f --detach FETCH_HEAD
  git -C "$UPSTREAM_DIR" clean -q -fdx
  [ "$(git -C "$UPSTREAM_DIR" rev-parse HEAD)" = "$UPSTREAM_COMMIT" ] || die "upstream checkout is not $UPSTREAM_COMMIT"

  if [ "$PATCHES" != 1 ]; then
    log "PATCHES=$PATCHES: building upstream's source unchanged"
    return
  fi
  log "Applying patches"
  local patch
  for patch in "$HERE"/patches/*.patch; do
    echo "  $(basename "$patch")"
    git -C "$UPSTREAM_DIR" apply --check "$patch" || die "$(basename "$patch") does not apply to $UPSTREAM_COMMIT"
    git -C "$UPSTREAM_DIR" apply "$patch"
  done
  git -C "$UPSTREAM_DIR" --no-pager diff --stat
}

# ---------------------------------------------------------------------------
# Host: run the compile and packaging inside the build image.
# ---------------------------------------------------------------------------
build() {
  command -v docker >/dev/null || die "docker is required"
  docker info >/dev/null 2>&1 || die "Docker is not running"

  rm -rf "$OUT_DIR" "$WORK_DIR/zephyr-build"
  mkdir -p "$NCS_DIR" "$OUT_DIR" "$WORK_DIR/zephyr-build"

  log "Building in $CI_IMAGE"
  docker run --rm \
    -v "$UPSTREAM_DIR/omi/firmware:/omi/firmware" \
    -v "$NCS_DIR:/omi/firmware/$NCS_VERSION" \
    -v "$WORK_DIR/zephyr-build:/zephyr-build" \
    -v "$OUT_DIR:/out" \
    -v "$HERE:/tapmute:ro" \
    -e CMAKE_PREFIX_PATH=/opt/toolchains \
    -e UPSTREAM_COMMIT="$UPSTREAM_COMMIT" \
    -e SIGN_VERSION="$SIGN_VERSION" \
    -e PATCHES="$PATCHES" \
    -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    "$CI_IMAGE" \
    bash /tapmute/build.sh --in-container

  log "Done. Files in $OUT_DIR"
  ls -l "$OUT_DIR"
}

# ---------------------------------------------------------------------------
# Container: west workspace, compile, sign, package. Mirrors upstream's
# omi/firmware/scripts/ci/build-cv1.sh and omi/firmware/omi/BUILD.md.
# ---------------------------------------------------------------------------
in_container() {
  local fw=/omi/firmware
  local conf=$fw/omi/omi.conf

  # The mounted trees belong to the host user; the container runs as root.
  git config --global --add safe.directory '*'
  # Hand every file back to the host user, also when the build fails.
  trap 'chown -R "$HOST_UID:$HOST_GID" /out /zephyr-build /omi/firmware 2>/dev/null || true' EXIT

  # MCUboot image signing needs the ecdsa package (upstream BUILD.md).
  pip3 install --quiet ecdsa==0.19.0 2>/dev/null || pip3 install --quiet --break-system-packages ecdsa==0.19.0

  # Upstream's own check on the notification size contract (newer trees only).
  if [ -f "$fw/scripts/check_cv1_mtu.py" ]; then
    python3 "$fw/scripts/check_cv1_mtu.py" "$fw/omi/src/lib/core/transport.c"
  fi

  local fw_version
  fw_version=$(sed -n 's/^CONFIG_BT_DIS_FW_REV_STR="\(.*\)"$/\1/p' "$conf")
  [ -n "$fw_version" ] || die "no CONFIG_BT_DIS_FW_REV_STR in omi.conf"
  : "${SIGN_VERSION:=$fw_version}"
  [[ $SIGN_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "SIGN_VERSION must look like 3.0.24"

  # Upstream's release step writes the header version into omi.conf the same
  # way (scripts/ci/cv1_release.py, "prepare"). The Bluetooth version string
  # stays exactly as upstream has it.
  sed -i '/^CONFIG_MCUBOOT_IMGTOOL_SIGN_VERSION=/d' "$conf"
  printf '\nCONFIG_MCUBOOT_IMGTOOL_SIGN_VERSION="%s"\n' "$SIGN_VERSION" >>"$conf"
  # Zephyr builds prj.conf by default (upstream BUILD.md).
  cp "$conf" "$fw/omi/prj.conf"

  cd "$fw/$NCS_VERSION"
  if [ ! -d .west ]; then
    log "Initialising nRF Connect SDK $NCS_VERSION"
    west init -m https://github.com/nrfconnect/sdk-nrf --mr "$NCS_VERSION" .
  fi
  git -C nrf fetch --depth=1 origin "$NCS_REVISION"
  git -C nrf checkout --detach "$NCS_REVISION"
  log "Updating west modules (shallow)"
  west update -o=--depth=1 -n
  west zephyr-export

  log "Building $BOARD with sysbuild (firmware $fw_version, signed as $SIGN_VERSION)"
  west build -b "$BOARD" "$fw/omi" --sysbuild -d /zephyr-build --pristine always \
    -- -DBOARD_ROOT="$fw"

  test -s /zephyr-build/omi/zephyr/zephyr.elf
  test -s /zephyr-build/dfu_application.zip

  log "Packaging"
  FW_VERSION=$fw_version SIGN_VERSION=$SIGN_VERSION EXPECTED_KEY_HASH=$EXPECTED_KEY_HASH \
    NCS_REVISION=$NCS_REVISION \
    python3 - <<'PY'
import hashlib, json, os, struct, subprocess, zipfile
from pathlib import Path

build, out = Path("/zephyr-build"), Path("/out")
fw_version, sign_version = os.environ["FW_VERSION"], os.environ["SIGN_VERSION"]
patched = os.environ["PATCHES"] == "1"
name = f"omi-cv1-{'tapmute' if patched else 'upstream'}-{fw_version}.zip"

def need(ok, message):
    if not ok:
        raise SystemExit(f"packaging check failed: {message}")

# 1. The app image from the unchanged sysbuild output.
with zipfile.ZipFile(build / "dfu_application.zip") as archive:
    manifest = json.loads(archive.read("manifest.json"))
    need(manifest.get("format-version") == 1, "unknown manifest format")
    apps = [f for f in manifest["files"] if str(f.get("image_index")) == "0"]
    need(len(apps) == 1 and apps[0]["file"] == "omi.signed.bin", "expected one app image named omi.signed.bin")
    image = archive.read("omi.signed.bin")
need(apps[0]["size"] == len(image), "manifest size does not match the image")

# 2. Read the MCUboot header and the hash, key and signature records after it.
magic, _, hdr_size, prot_size, img_size, _, major, minor, rev, build_num = struct.unpack_from("<IIHHIIBBHI", image)
need(magic == 0x96F3B83D, "not an MCUboot image")
need(f"{major}.{minor}.{rev}" == sign_version and build_num == 0, "signed header version is not SIGN_VERSION")
signed_end = hdr_size + img_size + prot_size
tlv, offset = {}, hdr_size + img_size
while offset < len(image):
    area_magic, area_len = struct.unpack_from("<HH", image, offset)
    if area_magic not in (0x6907, 0x6908):
        break
    cursor = offset + 4
    while cursor < offset + area_len:
        kind, length = struct.unpack_from("<HH", image, cursor)
        tlv[kind] = image[cursor + 4:cursor + 4 + length]
        cursor += 4 + length
    offset += area_len
image_hash = hashlib.sha256(image[:signed_end]).hexdigest()
need(tlv.get(0x10, b"").hex() == image_hash, "image hash record does not match the image")
need(tlv.get(0x01, b"").hex() == os.environ["EXPECTED_KEY_HASH"],
     "image is not signed with the key CV1 bootloaders accept")
need(len(image) <= 0xF0000, "image does not fit the 960 KiB slot")

# 3. Full signature check with MCUboot's own tool and upstream's key file.
imgtool = Path("/omi/firmware/v2.9.0/bootloader/mcuboot/scripts/imgtool.py")
key = Path("/omi/firmware/bootloader/mcuboot/root-rsa-2048.pem")
signed = out / "omi.signed.bin"
signed.write_bytes(image)
verify = subprocess.run(["python3", str(imgtool), "verify", "-k", str(key), str(signed)],
                        capture_output=True, text=True)
print(verify.stdout.strip() or verify.stderr.strip())
need(verify.returncode == 0, "imgtool verify failed")
signed.unlink()

# 4. App-only package, as upstream releases it since 3.0.23 (the network core
#    is left as it is on the pendant).
manifest["files"] = apps
with zipfile.ZipFile(out / name, "w", compression=zipfile.ZIP_DEFLATED) as package:
    package.writestr("omi.signed.bin", image)
    package.writestr("manifest.json", json.dumps(manifest, indent=4) + "\n")

# 5. What was built, for the record.
config = (build / "omi/zephyr/.config").read_text().splitlines()
wanted = ("BT_DIS_FW_REV_STR", "MCUBOOT_IMGTOOL_SIGN_VERSION", "MCUMGR_TRANSPORT_BT_PERM_RW",
          "MCUMGR_TRANSPORT_BT_PERM_RW_ENCRYPT", "MCUMGR_TRANSPORT_BT_PERM_RW_AUTHEN",
          "MCUMGR_GRP_ZBASIC_STORAGE_ERASE", "BT_SETTINGS", "OMI_ENABLE_BUTTON", "OMI_ENABLE_HAPTIC",
          "OMI_ENABLE_USB")
settings = [line for name in wanted for line in config
            if line.startswith(f"CONFIG_{name}=") or line == f"# CONFIG_{name} is not set"]
patches = sorted(Path("/tapmute/patches").glob("*.patch")) if patched else []
lines = [
    "Omi CV1 tap-to-mute firmware" if patched else "Omi CV1 upstream firmware, no patches",
    f"install file:        {name}",
    f"install file sha256: {hashlib.sha256((out / name).read_bytes()).hexdigest()}",
    f"firmware version:    {fw_version}   (Bluetooth Device Information, as upstream)",
    f"signed version:      {major}.{minor}.{rev}+{build_num}   (MCUboot header; downgrade check)",
    f"image hash:          {image_hash}",
    "                     (what an MCUmgr app shows for slot 0 once this is installed)",
    f"signed image sha256: {hashlib.sha256(image).hexdigest()}   ({len(image)} bytes)",
    f"signing key sha256:  {tlv[0x01].hex()}   (public MCUboot sample key)",
    f"upstream commit:     {os.environ['UPSTREAM_COMMIT']}",
    f"nRF Connect SDK:     v2.9.0 at {os.environ['NCS_REVISION']}",
    "patches:" if patched else "patches:             none",
    *[f"  {hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}" for p in patches],
    "build configuration:",
    *[f"  {line}" for line in settings],
]
(out / "build-info.txt").write_text("\n".join(lines) + "\n")
print("\n".join(lines))
PY

  # Kept for fault analysis only. Never an install file.
  cp /zephyr-build/omi/zephyr/zephyr.elf /out/omi-app.elf
  (cd /out && sha256sum -- *.zip *.txt *.elf >SHA256SUMS)
}

# ---------------------------------------------------------------------------
# Host: upstream's native simulator over the patched source. It links the real
# main.c, button.c, settings.c and capture_mute.c; drivers and BLE are stubs.
# ---------------------------------------------------------------------------
sim() {
  command -v docker >/dev/null || die "docker is required"
  docker info >/dev/null 2>&1 || die "Docker is not running"
  [ -d "$UPSTREAM_DIR/omi/firmware/omi/sim" ] || die "run '$0 prepare' first"
  mkdir -p "$WORK_DIR/sim"
  # Extra arguments go to upstream's runner, e.g. --fuzz-seeds 40 or --only 'led/*'.
  python3 "$UPSTREAM_DIR/omi/firmware/omi/sim/scenario_runner.py" \
    --cache "$WORK_DIR/sim" --jobs 4 "$@"
}

case "${1:-all}" in
  all) prepare; build ;;
  prepare) prepare ;;
  build) build ;;
  sim) shift; sim "$@" ;;
  --in-container) in_container ;;
  *) die "usage: $0 [all|prepare|build|sim]" ;;
esac
