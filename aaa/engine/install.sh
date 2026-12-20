#!/usr/bin/env bash
# Installs a package from build.sh (a folder or its .zip) as a self-contained editor: the editor, GodotSharp
# and the export templates all live under one folder, with settings kept beside the editor (._sc_), so it never
# mixes with a stock Godot. Prints the editor path to use as GODOT / AAA_GODOT.
#
#   aaa/engine/install.sh <package dir or zip> [install dir, default ~/tools/godot-aaa]
set -euo pipefail

source=$1
target=${2:-$HOME/tools/godot-aaa}
scratch=""
if [ -f "$source" ]; then
	scratch=$(mktemp -d)
	unzip -q "$source" -d "$scratch"
	source=$(find "$scratch" -mindepth 1 -maxdepth 1 -type d | head -1)
fi
editor=$(find "$source" -maxdepth 1 -name 'godot.*.editor.*' ! -name '*.console.*' | head -1)
[ -n "$editor" ] || { echo "no editor in $source" >&2; exit 1; }
version=$(cat "$source/templates/version.txt" 2>/dev/null || true)

name=$(basename "$source")
destination="$target/$name"
rm -rf "$destination.partial" && mkdir -p "$destination.partial"
cp -R "$source/." "$destination.partial/"
if [ -n "$version" ]; then
	mkdir -p "$destination.partial/editor_data/export_templates/$version"
	mv "$destination.partial/templates/"* "$destination.partial/editor_data/export_templates/$version/"
	rmdir "$destination.partial/templates"
fi
# Check the new editor starts before touching the current install; a bad build leaves the old one in place.
if ! "$destination.partial/$(basename "$editor")" --headless --version >/dev/null; then
	rm -rf "$destination.partial"
	echo "the new editor does not start; the current install is unchanged" >&2
	exit 1
fi
rm -rf "$destination.old"
if [ -d "$destination" ]; then mv "$destination" "$destination.old"; fi
mv "$destination.partial" "$destination"
rm -rf "$destination.old"
if [ -n "$scratch" ]; then rm -rf "$scratch"; fi
installed="$destination/$(basename "$editor")"
ln -sfn "$installed" "$target/godot"
echo "AAA ENGINE INSTALLED $installed (templates: ${version:-none}); $target/godot points to it"
