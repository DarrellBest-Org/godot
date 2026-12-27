#!/usr/bin/env bash
# Builds the Godot .NET editor and export templates from an engine checkout, the same way locally and in CI
# (.github/workflows/aaa_engine.yml). Output: <out>/godot-<version>-<platform>-dotnet/ with the editor, its
# GodotSharp folder, and templates/ with the release and debug templates.
#
#   aaa/engine/build.sh <engine checkout> <linuxbsd|windows|macos> <out dir> [--editor-only] [--jobs N]
#
# Needs: Python 3 with SCons, a C++ toolchain for the platform, and the .NET 8 SDK. No LTO by default (it
# doubles the build time); set AAA_ENGINE_LTO=full for release builds.
set -euo pipefail

engine=$(cd "$1" && pwd)
platform=$2
out=$(mkdir -p "$3" && cd "$3" && pwd)
shift 3
editor_only=no
jobs=$(nproc 2>/dev/null || sysctl -n hw.ncpu)
while [ $# -gt 0 ]; do
	case $1 in
		--editor-only) editor_only=yes ;;
		--jobs) jobs=$2; shift ;;
		*) echo "unknown option $1" >&2; exit 2 ;;
	esac
	shift
done
case $platform in linuxbsd|windows|macos) ;; *) echo "platform must be linuxbsd, windows or macos" >&2; exit 2 ;; esac

lto=${AAA_ENGINE_LTO:-none}
flags=(platform="$platform" module_mono_enabled=yes production=yes lto="$lto" -j"$jobs")
if [ "$platform" = macos ]; then
	flags+=(arch="${AAA_ENGINE_ARCH:-arm64}")
fi

here=$(cd "$(dirname "$0")" && pwd)
# On Windows `python3` is often the Microsoft Store stub, which only prints "Python was not found": take the first
# name that runs. SCons installed with pip may be a module without a `scons` on PATH.
python=
for candidate in python3 python; do
	if "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 8))' 2>/dev/null; then python=$candidate; break; fi
done
[ -n "$python" ] || { echo "AAA ENGINE: no working Python 3 (tried python3 and python)" >&2; exit 1; }
if command -v scons >/dev/null; then scons=(scons); else scons=("$python" -m SCons); fi
# MSVC cannot write an object file past 259 characters, long paths or not: on a Windows host, refuse a checkout
# too deep to build before downloading anything (check_windows_paths.py says why and how much shallower).
case $(uname -s) in
	MINGW*|MSYS*|CYGWIN*)
		path_args=("$engine")
		if [ "$editor_only" = yes ]; then path_args+=(--editor-only); fi
		"$python" "$here/check_windows_paths.py" "${path_args[@]}"
		;;
esac
cd "$engine"
# Optional SDKs the official builds have, each as upstream CI installs it (.github/workflows/*_builds.yml): the
# screen reader driver everywhere, Direct3D 12 on Windows, ANGLE on Windows and macOS; MoltenVK (Vulkan) on macOS.
# A missing one is left out with a warning, as upstream does, except Direct3D 12 and Vulkan, which the editor
# needs for its default renderer on those platforms: they fail the build.
if ! "$python" misc/scripts/install_accesskit.py; then
	echo "AAA ENGINE warning: no AccessKit SDK, building without screen reader support"
	flags+=(accesskit=no)
fi
if [ "$platform" = windows ]; then
	"$python" misc/scripts/install_d3d12_sdk_windows.py || { echo "AAA ENGINE: Direct3D 12 SDK install failed" >&2; exit 1; }
fi
if [ "$platform" = macos ]; then
	# A pinned, checksummed MoltenVK instead of the engine's script, which installs LunarG's "latest" SDK
	# unverified (and, in 4.7.2, without MoltenVK). See the script's header.
	mvk=$(sh "$here/install_moltenvk_macos.sh" "$engine/bin/build_deps/moltenvk") || { echo "AAA ENGINE: MoltenVK install failed" >&2; exit 1; }
	flags+=(vulkan_sdk_path="$mvk")
fi
if [ "$platform" = windows ] || [ "$platform" = macos ]; then
	if ! "$python" misc/scripts/install_angle.py; then
		echo "AAA ENGINE warning: no ANGLE, building without the OpenGL-over-ANGLE fallback"
		flags+=(angle=no)
	fi
fi
version=$("$python" -c 'import version; print(f"{version.major}.{version.minor}.{version.patch}-{version.status}")' 2>/dev/null \
	|| "$python" -c 'exec(open("version.py").read()); print(f"{major}.{minor}.{patch}-{status}")')
package="$out/godot-$version-$platform-dotnet"
rm -rf "$package" && mkdir -p "$package/templates"
echo "AAA ENGINE building $version for $platform into $package (lto=$lto, jobs=$jobs)"

"${scons[@]}" "${flags[@]}" target=editor
editor=$(ls bin/godot."$platform".editor.*.mono* | grep -v '\.console\.' | head -1)
"$editor" --headless --generate-mono-glue modules/mono/glue
"$python" modules/mono/build_scripts/build_assemblies.py --godot-output-dir=./bin --godot-platform="$platform"

if [ "$editor_only" = no ]; then
	"${scons[@]}" "${flags[@]}" target=template_release
	"${scons[@]}" "${flags[@]}" target=template_debug
	# Names the editor's export dialog expects in its templates folder.
	for kind in release debug; do
		for built in bin/godot."$platform".template_"$kind".*.mono*; do
			arch=$(basename "$built" | sed -E "s/^godot\.$platform\.template_$kind\.([a-z0-9_]+)\.mono.*/\1/")
			case $platform in
				linuxbsd) cp "$built" "$package/templates/linux_${kind}.$arch" ;;
				windows)
					case $built in
						*.console.exe) cp "$built" "$package/templates/windows_${kind}_${arch}_console.exe" ;;
						*) cp "$built" "$package/templates/windows_${kind}_${arch}.exe" ;;
					esac ;;
				macos) cp "$built" "$package/templates/" ;;  # macos.zip packaging: not done yet (no macOS game builds)
			esac
		done
	done
	# The templates folder must be named exactly as the editor's GODOT_VERSION_FULL_CONFIG (core/version.h:
	# "4.7.2.stable.mono", no patch when it is 0). The editor prints it as the start of --version, before the
	# build name, so take it from there instead of rebuilding the rule here.
	"$editor" --headless --version | tail -1 | sed -E 's/^(.*\.mono)\..*$/\1/' > "$package/templates/version.txt"
	grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?\.[a-z0-9_]+\.mono$' "$package/templates/version.txt" \
		|| { echo "unexpected template version: $(cat "$package/templates/version.txt")" >&2; exit 1; }
fi
cp bin/godot."$platform".editor.*.mono* "$package/"
cp -R bin/GodotSharp "$package/"
# Self-contained mode: the editor keeps its settings next to itself, so it never mixes with a stock install.
touch "$package/._sc_"
"$package/$(basename "$editor")" --headless --version | tee "$package/VERSION"
echo "AAA ENGINE OK $package"
