#!/bin/bash
#
# Smart Mover - Package Builder
# Creates a Slackware .txz package for Unraid plugin installation.
#
# Usage: ./pkg_build.sh [version_suffix]
#   version_suffix: optional, e.g. "a" for same-day releases

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN="smart.mover"
VERSION="$(date +%Y.%m.%d)${1:-}"
ARCHIVE_DIR="${DIR}/../../archive"
TMPDIR=$(mktemp -d)

echo "Building ${PLUGIN} v${VERSION}..."

# Update version in default.cfg
sed -i "s/^version=.*/version=\"${VERSION}\"/" \
    "${DIR}/usr/local/emhttp/plugins/${PLUGIN}/default.cfg" 2>/dev/null || true

# Copy source files preserving directory structure
mkdir -p "${TMPDIR}/usr/local/emhttp/plugins/${PLUGIN}"
cp -a "${DIR}/usr/local/emhttp/plugins/${PLUGIN}/"* \
    "${TMPDIR}/usr/local/emhttp/plugins/${PLUGIN}/"

# Set permissions
chmod +x "${TMPDIR}/usr/local/emhttp/plugins/${PLUGIN}/smart_mover"
chmod +x "${TMPDIR}/usr/local/emhttp/plugins/${PLUGIN}/smart_mover.php"

# Ensure Unix line endings
find "${TMPDIR}" -type f -exec sed -i 's/\r$//' {} +

# Create package description
mkdir -p "${TMPDIR}/install"
cat > "${TMPDIR}/install/slack-desc" << EOF
${PLUGIN}: Smart Mover - I/O-Aware Cache Draining for Unraid
${PLUGIN}:
${PLUGIN}: Moves files from cache to array only when target disks are idle.
${PLUGIN}: Uses iostat to monitor disk activity in real-time and backs off
${PLUGIN}: during heavy read workloads (AI/ML, Plex, NVR, etc).
${PLUGIN}:
EOF

# Build the .txz
mkdir -p "${ARCHIVE_DIR}"
cd "${TMPDIR}"
makepkg -l y -c y "${ARCHIVE_DIR}/${PLUGIN}-${VERSION}-x86_64-1.txz"
cd /

# Calculate MD5
MD5=$(md5sum "${ARCHIVE_DIR}/${PLUGIN}-${VERSION}-x86_64-1.txz" | cut -d' ' -f1)

# Cleanup
rm -rf "${TMPDIR}"

echo ""
echo "============================================"
echo " Package: ${PLUGIN}-${VERSION}-x86_64-1.txz"
echo " MD5:     ${MD5}"
echo "============================================"
echo ""
echo "Update the PLG file:"
echo "  <!ENTITY version   \"${VERSION}\">"
echo "  <!ENTITY md5       \"${MD5}\">"
