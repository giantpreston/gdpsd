#!/usr/bin/env bash
set -euo pipefail

target="native"
install_toolchain=false

while (($#)); do
    case "$1" in
        --target)
            (($# >= 2)) || { echo "--target requires a value" >&2; exit 2; }
            target="$2"
            shift 2
            ;;
        --target=*)
            target="${1#*=}"
            shift
            ;;
        --install-toolchain)
            install_toolchain=true
            shift
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/build.sh [--target native|linux-x86_64|windows-x86_64] [--install-toolchain]

Cross builds use LDC2 and require LDC_CC and LDC_SYSROOT. DUB fetches missing
project dependencies during the build.
USAGE
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

case "$target" in
    native)
        case "$(uname -s)" in
            Linux*) target="linux-x86_64" ;;
            *) echo "Native builds are supported by this script on Linux only." >&2; exit 2 ;;
        esac
        ;;
    linux-x86_64|windows-x86_64) ;;
    *) echo "Unsupported target '$target'." >&2; exit 2 ;;
esac

host_target="linux-x86_64"
cross_compile=false
[[ "$target" == "$host_target" ]] || cross_compile=true

install_packages() {
    local packages=(dub ldc)
    if [[ "$target" == "windows-x86_64" ]]; then
        packages+=(gcc-mingw-w64-x86-64)
    fi

    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y "${packages[@]}"
    elif command -v dnf >/dev/null 2>&1; then
        packages=(dub ldc)
        [[ "$target" != "windows-x86_64" ]] || packages+=(mingw64-gcc)
        sudo dnf install -y "${packages[@]}"
    elif command -v pacman >/dev/null 2>&1; then
        packages=(dub ldc)
        [[ "$target" != "windows-x86_64" ]] || packages+=(mingw-w64-gcc)
        sudo pacman -Sy --needed "${packages[@]}"
    else
        echo "No supported package manager found; install DUB, LDC2, and the target C toolchain manually." >&2
        return 1
    fi
}

need_install=false
command -v dub >/dev/null 2>&1 || need_install=true
if "$cross_compile"; then
    command -v "${LDC2:-ldc2}" >/dev/null 2>&1 || need_install=true
elif ! command -v dmd >/dev/null 2>&1 && ! command -v ldc2 >/dev/null 2>&1; then
    need_install=true
fi

if "$need_install"; then
    if ! "$install_toolchain"; then
        echo "Required build tools are missing. Rerun with --install-toolchain to allow package-manager installation." >&2
        exit 1
    fi
    read -r -p "Install missing D build tools with the system package manager? [y/N] " answer
    [[ "$answer" =~ ^([yY]|[yY][eE][sS])$ ]] || { echo "Installation declined." >&2; exit 1; }
    install_packages
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
compiler="dmd"
config="application"
dub_args=(build "--config=$config" "--arch=x86_64" "--build=release" "--dest=$root/build/$target")

if "$cross_compile"; then
    compiler="${LDC2:-ldc2}"
    command -v "$compiler" >/dev/null 2>&1 || {
        echo "LDC2 '$compiler' was not found." >&2
        exit 1
    }
    target_cc="${LDC_CC:-}"
    if [[ -z "$target_cc" && "$target" == "windows-x86_64" ]]; then
        target_cc="x86_64-w64-mingw32-gcc"
    fi
    [[ -n "$target_cc" ]] || {
        echo "Set LDC_CC to the target C compiler or a wrapper for it." >&2
        exit 1
    }
    command -v "$target_cc" >/dev/null 2>&1 || {
        echo "Target C compiler '$target_cc' was not found." >&2
        exit 1
    }
    sysroot="${LDC_SYSROOT:-}"
    if [[ -z "$sysroot" ]]; then
        sysroot="$("$target_cc" -print-sysroot 2>/dev/null || true)"
    fi
    [[ -n "$sysroot" && -d "$sysroot" ]] || {
        echo "Set LDC_SYSROOT to an existing target sysroot containing SQLite and OpenSSL libraries." >&2
        exit 1
    }

    triple="${LDC_TARGET_TRIPLE:-}"
    if [[ -z "$triple" ]]; then
        if [[ "$target" == "linux-x86_64" ]]; then
            triple="x86_64-unknown-linux-gnu"
        else
            triple="x86_64-w64-windows-gnu"
        fi
    fi
    config="cross"
    dub_args=(build "--config=$config" "--compiler=$compiler" "--arch=x86_64" "--dest=$root/build/$target")
    tls_config="openssl-3.0"
    core_config="winapi"
    if [[ "$target" == "linux-x86_64" ]]; then
        tls_config="openssl"
        core_config="epoll"
    fi
    dub_args+=(
        "--override-config=d2sqlite3/without-lib"
        "--override-config=vibe-core/$core_config"
        "--override-config=vibe-stream:tls/$tls_config"
        "--override-config=openssl/library-manual-link"
        "--override-config=openssl-static/none"
    )
    export DFLAGS="${DFLAGS:+$DFLAGS }-O -release -boundscheck=off -mtriple=$triple -gcc=\"$target_cc\" -L--sysroot=\"$sysroot\" -L-lsqlite3 -L-lssl -L-lcrypto -L-lz"
    if [[ "$target" == "windows-x86_64" ]]; then
        export DFLAGS="$DFLAGS -L-lws2_32 -L-lcrypt32"
    fi
else
    if command -v dmd >/dev/null 2>&1; then
        compiler="dmd"
    else
        compiler="ldc2"
    fi
    dub_args+=( "--compiler=$compiler" )
fi

mkdir -p "$root/build/$target"
(
    cd "$root"
    dub "${dub_args[@]}"
)

output="$root/build/$target"
if [[ "$target" == "windows-x86_64" ]]; then
    if [[ -f "$output/gdpsd" && ! -f "$output/gdpsd.exe" ]]; then
        mv "$output/gdpsd" "$output/gdpsd.exe"
    fi
    artifact="$output/gdpsd.exe"
else
    if [[ -f "$output/gdpsd.exe" && ! -f "$output/gdpsd" ]]; then
        mv "$output/gdpsd.exe" "$output/gdpsd"
    fi
    artifact="$output/gdpsd"
fi
[[ -f "$artifact" ]] || { echo "DUB succeeded, but $artifact was not produced." >&2; exit 1; }
echo "Built $target executable: $artifact"
