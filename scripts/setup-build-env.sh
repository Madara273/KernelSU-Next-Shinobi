#!/usr/bin/env bash
# Sourced by build.sh so discovered toolchain paths remain in its environment.
setup_build_environment() {
    local ROOT=$1
    local CACHE=${BUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ksunext-build}
    [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || {
        echo 'Supported host: Linux x86_64' >&2; return 1;
    }
    mkdir -p "$CACHE"
    as_root() {
        if ((EUID == 0)); then "$@"; else
            command -v sudo >/dev/null || { echo 'Install sudo or run as root to install OS dependencies.' >&2; return 1; }
            sudo "$@"
        fi
    }
    # Check host tools before using curl/unzip or invoking Rust build scripts.
    missing=0
    for tool in curl unzip tar git make cc pkg-config clang python3; do
        command -v "$tool" >/dev/null || missing=1
    done
    compgen -G '/usr/lib/llvm-*/lib/libclang.so*' >/dev/null || compgen -G '/usr/lib/libclang.so*' >/dev/null || compgen -G '/usr/lib64/libclang.so*' >/dev/null || [[ -n ${LIBCLANG_PATH:-} ]] || missing=1
    pkg-config --exists openssl 2>/dev/null || missing=1
    if ((missing)); then
        if command -v apt-get >/dev/null; then
            as_root apt-get update
            as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl unzip zip tar git build-essential pkg-config libssl-dev clang libclang-dev python3
        elif command -v dnf >/dev/null; then
            as_root dnf install -y ca-certificates curl unzip zip tar git gcc gcc-c++ make pkgconf-pkg-config openssl-devel clang clang-libs python3
        elif command -v pacman >/dev/null; then
            as_root pacman -Syu --needed --noconfirm ca-certificates curl unzip zip tar git base-devel openssl clang python
        else
            echo 'Automatic OS setup supports apt, dnf and pacman.' >&2; exit 1
        fi
    fi
    fetch() { curl --fail --location --retry 3 --output "$2.part" "$1"; mv "$2.part" "$2"; }
    # Prefer an existing JDK 21. Download a private JDK when none is installed.
    for jdk in "${JAVA_HOME:-/nonexistent}" /usr/lib/jvm/java-21-openjdk-amd64 "$CACHE/jdk"; do
        if [[ -x $jdk/bin/java ]] && "$jdk/bin/java" -version 2>&1 | grep -q 'version "21\.'; then
            export JAVA_HOME=$jdk; break
        fi
    done
    if [[ ! -x ${JAVA_HOME:-/nonexistent}/bin/java ]] || ! "$JAVA_HOME/bin/java" -version 2>&1 | grep -q 'version "21\.'; then
        fetch 'https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jdk/hotspot/normal/eclipse' "$CACHE/jdk.tar.gz"
        mkdir -p "$CACHE/jdk"
        tar -xzf "$CACHE/jdk.tar.gz" --strip-components=1 -C "$CACHE/jdk"
        export JAVA_HOME="$CACHE/jdk"
    fi
    export PATH="$JAVA_HOME/bin:$HOME/.cargo/bin:$PATH"
    if ! command -v rustup >/dev/null; then
        fetch https://sh.rustup.rs "$CACHE/rustup.sh"
        bash "$CACHE/rustup.sh" -y --profile minimal --default-toolchain stable
    fi
    rustup toolchain install stable --profile minimal
    rustup target add --toolchain stable aarch64-linux-android
    export ANDROID_HOME=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/.local/android-sdk}}
    export ANDROID_SDK_ROOT=$ANDROID_HOME
    SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
    if [[ ! -x $SDKMANAGER ]]; then
        fetch https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip "$CACHE/cmdline-tools.zip"
        sdk_tmp=$(mktemp -d "$CACHE/sdk.XXXXXX")
        unzip -q "$CACHE/cmdline-tools.zip" -d "$sdk_tmp"
        mkdir -p "$ANDROID_HOME/cmdline-tools"
        mv "$sdk_tmp/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
        rmdir "$sdk_tmp"
    fi
    # yes can receive SIGPIPE after sdkmanager finishes; retain sdkmanager's status.
    set +o pipefail
    yes | "$SDKMANAGER" --sdk_root="$ANDROID_HOME" --licenses >/dev/null
    license_status=${PIPESTATUS[1]}
    set -o pipefail
    ((license_status == 0))
    NDK_VERSION=$(sed -n 's/^ndk = "\([^"]*\)"/\1/p' "$ROOT/manager/gradle/libs.versions.toml")
    "$SDKMANAGER" --sdk_root="$ANDROID_HOME" 'platforms;android-36' 'build-tools;36.1.0' "ndk;$NDK_VERSION" 'cmake;3.22.1'
    export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$NDK_VERSION"
    export ANDROID_NDK_ROOT=$ANDROID_NDK_HOME
    LLVM_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin"
    export PATH="$LLVM_BIN:$PATH"
    # Select the runtime that the build will actually use.
    local runtime_package=
    local rootfs=${DDK_ROOTFS:-$HOME/.cache/shinobi/ddk/${KMI:-android16-6.12}-${DDK_RELEASE:-20260828}}
    if [[ -d $rootfs && -z ${CONTAINER_ENGINE:-} ]]; then
        command -v bwrap >/dev/null || runtime_package=bubblewrap
    elif ! command -v docker >/dev/null && ! command -v podman >/dev/null; then
        runtime_package=docker
    fi
    if [[ -n $runtime_package ]]; then
        if command -v apt-get >/dev/null; then
            [[ $runtime_package != docker ]] || runtime_package=docker.io
            as_root apt-get install -y "$runtime_package"
        elif command -v dnf >/dev/null; then
            [[ $runtime_package != docker ]] || runtime_package=moby-engine
            as_root dnf install -y "$runtime_package"
        elif command -v pacman >/dev/null; then
            as_root pacman -S --needed --noconfirm "$runtime_package"
        fi
    fi
}
