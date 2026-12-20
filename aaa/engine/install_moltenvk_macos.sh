#!/usr/bin/env sh
# Installs a pinned, checksummed MoltenVK for the macOS engine build and prints the path to give SCons as
# vulkan_sdk_path. Godot links MoltenVK statically; it needs only MoltenVK.xcframework.
#
# Source: Homebrew's molten-vk 1.4.2 bottle for arm64_sonoma. Version and sha256 come from
# Homebrew/homebrew-core at 40bab7895fde8f01b87f9b5c003204a30103c9ff (Formula/m/molten-vk.rb). Homebrew builds
# it from the MoltenVK v1.4.2 tag; the formula pins that tarball's sha256 too. To update: take the new
# version and arm64 bottle sha256 from the formula at a newer commit and change the three values below.
# The bottle targets macOS 14+, so the editor built with it needs macOS 14 or later.
#
#   aaa/engine/install_moltenvk_macos.sh <folder to install into>
set -eu

version=1.4.2
bottle=arm64_sonoma
sha256=69674ab4252fb0ce4c7369565105a06665af8e0c4df4c6bc251050ea012d3ece

[ "$(uname -s)" = Darwin ] || { echo "install_moltenvk_macos.sh runs on macOS only" >&2; exit 1; }
folder=${1:?usage: install_moltenvk_macos.sh <folder>}
mkdir -p "$folder"
archive="$folder/molten-vk-$version.$bottle.bottle.tar.gz"
if [ ! -f "$archive" ] || ! echo "$sha256  $archive" | shasum -a 256 -c - >/dev/null 2>&1; then
	# ghcr.io serves Homebrew bottles to anonymous clients with this fixed token.
	curl -fsSL --retry 3 -H "Authorization: Bearer QQ==" -o "$archive" \
		"https://ghcr.io/v2/homebrew/core/molten-vk/blobs/sha256:$sha256" >&2
fi
echo "$sha256  $archive" | shasum -a 256 -c - >&2 || { echo "MoltenVK bottle checksum mismatch" >&2; exit 1; }
rm -rf "$folder/molten-vk"
tar -xzf "$archive" -C "$folder"
framework="$folder/molten-vk/$version/Frameworks/MoltenVK.xcframework"
found=$(find "$framework" -name libMoltenVK.a -path '*macos-arm64*' | head -1)
[ -n "$found" ] || { echo "no macOS libMoltenVK.a in $framework" >&2; exit 1; }
echo "$framework"
