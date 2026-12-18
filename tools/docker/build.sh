#!/bin/bash
# Builds, tests and installs the client for one platform, or all, in containers (compose.yaml, docs/ci.md
# "Builds in containers").
#   tools/docker/build.sh linux-x64|linux-arm64|windows-x64|all [--no-test]
# The install lands in dist/<platform>/hailstone, ready for tools/make_update.py --dist (docs/updater.md
# "Making a release"); the build folder is build-<platform>/.
#   CPUS        the containers' CPU limit (default 8); JOBS, the parallel jobs, follows it unless set
#   CMAKE_ARGS  extra configure options, split at whitespace (an option cannot hold a space)
#   SYMBOLS_DIR where each build's symbol files are kept, as <version>/<platform>/ (default release-symbols; docs/
#               hardening.md "Crash reports"): never part of dist/, so never in a download
#   MSVC_DIR    msvc-wine's install (default ~/opt/msvc when it has bin/x64/cl, else .docker/msvc, or ~/opt/msvc when
#               the checkout cannot hold symlinks); with no install there, windows-x64 downloads one only when
#               MSVC_ACCEPT_LICENSE=1
#   WINE_HOME   Wine's home folder for the Windows build (default .docker/wine-home, or a folder of the checkout's own
#               under ~/.cache/hailstone/wine-home when the checkout cannot hold symlinks)
#   BUILD_TARGETS  only these targets (space-separated), as an add-on's release builds its plugin (a plugin cloned into
#               plugins/, its library in build-<platform>/hailstone/plugins/<name>/): no tests and no install then
#   REBUILD_IMAGES=1  build the images even when they are up to date with their Dockerfiles (.docker/images/)
# Triune additions (not upstream):
#   BUILD_TAG   a server's own build: its build folders are build-<platform>-<tag> and its installs
#               dist/<tag>/<platform>/hailstone, apart from every other server's; CMAKE_ARGS holds its settings
#   PLUGIN_DIR, PLUGIN_NAME   a server plugin built in: the clone at PLUGIN_DIR is copied to plugins/<PLUGIN_NAME>
#               (ignored by git, built by the client's CMakeLists.txt when the folder is there) and its built
#               folder is copied into the install, which has no install rule for plugins
#               PLUGIN_COPIED=1 skips the copy (set for the second platform when two are built at once)
#   Docker Compose v1 (docker-compose) is used when v2 (docker compose) is not installed.
set -euo pipefail
cd "$(dirname "$0")/../.."
usage="usage: tools/docker/build.sh linux-x64|linux-arm64|windows-x64|all [--no-test]"
what=${1:?$usage}
test=1
if [ "${2:-}" = --no-test ]; then test=0; elif [ -n "${2:-}" ]; then echo "$usage"; exit 1; fi
# Part of a build: the tests and the install need all of it.
targets=${BUILD_TARGETS:-}
if [ -n "$targets" ]; then test=0; fi

SRC_DIR=$(pwd -P)
GIT_COMMON_DIR=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
CPUS=${CPUS:-8}
JOBS=${JOBS:-$CPUS}
# The containers run as the checkout's owner, also when root starts this: Chromium (the browser tests) refuses to run
# as root, and nothing in the checkout should end up owned by root.
HOST_UID=${HOST_UID:-$(stat -c %u .)}
HOST_GID=${HOST_GID:-$(stat -c %g .)}
mkdir -p .docker/ccache/linux-x64 .docker/ccache/linux-arm64 dist
# MSVC's unpack and Wine's home are full of symlinks, which a checkout on a network share (CIFS, as one shared with
# Windows) cannot hold ("Operation not permitted"): those two then go on the local disk.
links=1
rm -f .docker/.symlink-test
if ln -s . .docker/.symlink-test 2>/dev/null; then rm -f .docker/.symlink-test; else links=0; fi
if [ -z "${MSVC_DIR:-}" ]; then
    if [ -x "${HOME:-}/opt/msvc/bin/x64/cl" ] || [ $links = 0 ]; then MSVC_DIR=$HOME/opt/msvc
    else MSVC_DIR=$SRC_DIR/.docker/msvc; fi
fi
if [ -z "${WINE_HOME:-}" ]; then
    if [ $links = 1 ]; then WINE_HOME=$SRC_DIR/.docker/wine-home
    else WINE_HOME=${XDG_CACHE_HOME:-$HOME/.cache}/hailstone/wine-home/$(printf '%s' "$SRC_DIR" | sha1sum | cut -c1-12); fi
fi
export SRC_DIR GIT_COMMON_DIR CPUS JOBS HOST_UID HOST_GID MSVC_DIR WINE_HOME
if [ "$HOST_UID" = 0 ]; then echo "warning: the checkout belongs to root, so the browser tests will fail (Chromium refuses root)"; fi
mkdir -p "$WINE_HOME"
tag=${BUILD_TAG:+-$BUILD_TAG}
out=dist${BUILD_TAG:+/$BUILD_TAG}
mkdir -p "$out"
# PLUGIN_COPIED=1: another build.sh running beside this one already made the copy (two platforms built at the
# same time must not replace the folder under each other).
if [ -n "${PLUGIN_NAME:-}" ] && [ "${PLUGIN_COPIED:-}" != 1 ]; then
    case $PLUGIN_NAME in *[!A-Za-z0-9_-]*) echo "PLUGIN_NAME may only hold letters, digits, - and _"; exit 1 ;; esac
    [ -f "${PLUGIN_DIR:-}/CMakeLists.txt" ] || { echo "PLUGIN_DIR (${PLUGIN_DIR:-unset}) has no CMakeLists.txt"; exit 1; }
    # A copy, not a link: the containers only see this checkout. .git stays behind.
    rm -rf "plugins/$PLUGIN_NAME"
    mkdir -p "plugins/$PLUGIN_NAME"
    (cd "$PLUGIN_DIR" && tar --exclude=.git --exclude=build -cf - .) | tar -xf - -C "plugins/$PLUGIN_NAME"
    echo "plugin $PLUGIN_NAME copied from $PLUGIN_DIR ($(git -C "$PLUGIN_DIR" rev-parse --short HEAD 2>/dev/null || echo 'no git'))"
fi
# Started by root, the folders it just made are still root's: hand them to the containers' user (Wine refuses a home
# folder it does not own).
if [ "$(id -u)" = 0 ]; then
    chown "$HOST_UID:$HOST_GID" .docker .docker/ccache .docker/ccache/* "$WINE_HOME" dist "$out"
    if [ -n "${PLUGIN_NAME:-}" ]; then chown -R "$HOST_UID:$HOST_GID" plugins; fi
fi
# Whitespace-split on purpose; ${cmake_args[@]+...} below keeps an empty array from tripping set -u in old bash.
read -ra cmake_args <<< "${CMAKE_ARGS:-}"

if docker compose version >/dev/null 2>&1; then dc() { docker compose "$@"; }
elif docker-compose version >/dev/null 2>&1; then
    # Compose v1 refuses build.provenance (compose.yaml turns the attestation off; v1 never makes one) and the
    # top-level name: it reads a copy without those lines, beside compose.yaml so its relative paths stay the same,
    # and gets the same project name with -p.
    grep -v -e '^[[:space:]]*provenance:' -e '^name:' compose.yaml > .compose-v1.yaml
    dc() { docker-compose -p hailstone -f .compose-v1.yaml "$@"; }; export DOCKER_BUILDKIT=1 COMPOSE_DOCKER_CLI_BUILD=1
else echo "needs Docker Compose (docker compose, or docker-compose)"; exit 1; fi

# A service's image is built only when it is missing or its Dockerfiles changed since it was built (REBUILD_IMAGES=1
# builds it anyway). Building one with every layer cached still needs the network when Docker's build cache has
# dropped a layer (its own clean-up does): the packages are installed again from Ubuntu's snapshot server, which was
# down for the night of 2026-12-10 and failed the nightly's Windows package. A good build stamps the image's ID and
# a hash of both Dockerfiles in .docker/images/<service>; an image whose stamp still matches is used as it is, and so
# is one when a build fails.
image_stamp() { # <service>: "<Dockerfiles' hash> <image ID>", the ID "none" when there is no image
    local id
    id=$(docker image inspect -f '{{.Id}}' "$(dc config --images "$1")" 2>/dev/null) || id=none
    echo "$(cat tools/docker/linux.Dockerfile tools/docker/msvc.Dockerfile | sha256sum | cut -d' ' -f1) $id"
}
build_image() { # <service>
    local stamp=.docker/images/$1 now
    now=$(image_stamp "$1")
    if [ "${REBUILD_IMAGES:-}" != 1 ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$now" ]; then
        echo "build.sh: the $1 image is up to date with its Dockerfiles, not rebuilt"
        return 0
    fi
    if dc build "$1"; then
        mkdir -p .docker/images
        image_stamp "$1" > "$stamp"
        return 0
    fi
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$now" ]; then
        echo "build.sh: building the $1 image failed; using the one already built from these Dockerfiles" >&2
        return 0
    fi
    return 1
}

install_tree() { # <platform> <service>
    rm -rf "$out/$1"
    dc run --rm --no-deps "$2" cmake --install "build-$1$tag" --prefix "$out/$1/hailstone"
    if [ -n "${PLUGIN_NAME:-}" ]; then
        [ -d "build-$1$tag/hailstone/plugins/$PLUGIN_NAME" ] || { echo "plugin $PLUGIN_NAME was not built for $1"; exit 1; }
        mkdir -p "$out/$1/hailstone/plugins"
        cp -a "build-$1$tag/hailstone/plugins/$PLUGIN_NAME" "$out/$1/hailstone/plugins/"
        echo "with plugin $PLUGIN_NAME"
    fi
    echo "installed $out/$1/hailstone"
    keep_symbols "$1"
}

# The debug information HAILSTONE_SEPARATE_SYMBOLS (release_options.sh) kept out of the install, in a folder per
# version, to name a crash report's frames later (tools/symbolize_crash.py).
keep_symbols() { # <platform>
    local from="build-$1$tag/symbols" version to
    version=$(cat "$from/version.txt" 2>/dev/null) || { echo "warning: no $from/version.txt, symbols not kept"; return; }
    to="${SYMBOLS_DIR:-release-symbols}/$version/$1"
    rm -rf "$to"
    mkdir -p "$to"
    find "$from" -maxdepth 1 -type f \( -name '*.debug' -o -name '*.pdb' -o -name '*.exe' -o -name '*.dll' \) \
        -exec cp -p {} "$to/" \;
    echo "kept symbols in $to"
}

linux() { # <platform>
    if [ "$1" = linux-arm64 ] && [ "$(uname -m)" != aarch64 ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
        # Registering QEMU changes the host's kernel settings (until the next reboot), so it is left to you.
        echo "linux-arm64 on this host needs QEMU registered for arm64; once per boot, run:"
        echo "  docker run --privileged --rm tonistiigi/binfmt:qemu-v10.2.3@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0 --install arm64"
        exit 1
    fi
    build_image "$1"
    dc run --rm --no-deps -e BUILD_TARGETS="$targets" "$1" tools/docker/linux_build.sh "build-$1$tag" \
        ${cmake_args[@]+"${cmake_args[@]}"}
    if [ $test = 1 ]; then dc run --rm --no-deps -e EQ_GAME_DIR= "$1-test" "build-$1$tag/hailstone_tests"; fi
    if [ -z "$targets" ]; then install_tree "$1" "$1"; fi
}

windows() {
    build_image linux-x64
    build_image windows-x64
    if [ ! -x "$MSVC_DIR/bin/x64/cl" ]; then
        if [ "${MSVC_ACCEPT_LICENSE:-}" != 1 ]; then
            echo "no MSVC in $MSVC_DIR: set MSVC_DIR to an install, or MSVC_ACCEPT_LICENSE=1 to accept Microsoft's"
            echo "license and download one there (about 3.3 GB)"
            exit 1
        fi
        mkdir -p "$MSVC_DIR"
        dc --profile setup run --rm --no-deps msvc-setup
    fi
    dc run --rm --no-deps -e BUILD_TARGETS="$targets" windows-x64 tools/docker/msvc_build.sh . "build-windows-x64$tag" \
        ${cmake_args[@]+"${cmake_args[@]}"}
    if [ $test = 1 ]; then
        # Microsoft's runtime DLLs next to the tests: Wine's own msvcp140_atomic_wait lacks __std_calloc_crt and the
        # run crashes.
        cp -f "$MSVC_DIR"/VC/Redist/MSVC/*/x64/Microsoft.VC143.CRT/*.dll "build-windows-x64$tag/"
        # Left out here because they fail only under Wine; this script does not run them, so run them on Windows by
        # hand (docs/ci.md "Builds in containers"): the browser tests (Chromium does not run under Wine), "cancelled
        # ends a transfer stalled..." (Wine's WinHTTP never ends the call), allow_url (Wine's WinHTTP reports another
        # address to the check), the two WebSocket cases with a ping mid-transfer (Wine's WinHTTP answers a ping with
        # an empty pong and reads its payload as the next frame, which breaks the connection).
        # Triune addition: the two character import tests that make directory links. Where Wine can make the link
        # (this host's image can), it then resolves it differently from Windows and both fail; where it cannot,
        # they skip themselves. Run them on Windows by hand like the others.
        dc run --rm --no-deps -e EQ_GAME_DIR= \
            -e WINEDLLOVERRIDES="msvcp140,msvcp140_1,msvcp140_2,msvcp140_atomic_wait,msvcp140_codecvt_ids,vcruntime140,vcruntime140_1,concrt140=n,b" \
            windows-x64 wine "build-windows-x64$tag/hailstone_tests.exe" '-sfe=*browser_host_test*' \
            '-tce=*stalled?waiting?for?the?answer*,*allow_url?refuses?an?empty*,*ping?in?the?middle?of?a?large?upload*,*ping?between?the?fragments*,Character?import?refuses?a?missing?target?under?a?linked*,Character?import?refuses?link?escapes*'
    fi
    if [ -n "$targets" ]; then return; fi
    install_tree windows-x64 windows-x64
    # The default Windows install also writes zlib's bin/, include/ and lib/ (docs/updater.md "Making a release").
    rm -rf "$out/windows-x64/hailstone/bin" "$out/windows-x64/hailstone/include" "$out/windows-x64/hailstone/lib"
}

case $what in
    linux-x64|linux-arm64) linux "$what" ;;
    windows-x64) windows ;;
    all) linux linux-x64; windows; linux linux-arm64 ;;
    *) echo "$usage"; exit 1 ;;
esac
