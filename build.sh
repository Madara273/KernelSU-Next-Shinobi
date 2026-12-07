#!/usr/bin/env bash
set -Eeuo pipefail

if [[ ${1:-} == --help ]]; then
    cat <<'HELP'
Build the ARM64 Shinobi release manager and its components from source.

Usage: ./build.sh

Automatically installs host dependencies, JDK 21, Rust, Android SDK/NDK
and Docker on Linux x86_64 (apt/dnf/pacman). Requires Internet and sudo
for missing system packages. Android SDK licenses are accepted automatically.
The private signing files listed below must be supplied separately.

Environment:
 JAVA_HOME          Full JDK 21+ (autodetected from javac or /usr/lib/jvm)
 ANDROID_HOME       Android SDK (default: $HOME/.local/android-sdk)
 ANDROID_NDK_HOME   NDK (default: $ANDROID_HOME/ndk/29.0.14206865)
 KEY_DIR            Signing files (default: $HOME/HyperKeys/KernelSU-Next-Shinobi)
                    manager.p12, store.pass, key.alias
 KMI                LKM target (default: android16-6.12)
 DDK_RELEASE        Official DDK image release (default: 20260828)
 CONTAINER_ENGINE   docker or podman (autodetected)
 DDK_ROOTFS         Extracted DDK image for bubblewrap (optional; cached images
                    in $HOME/.cache/shinobi/ddk/<KMI>-<release> are detected)
 OUT_DIR            Build output (default: ./out)
 JOBS               Parallel jobs (default: nproc --all)

The APK also supports ARM64 kernels with built-in KernelSU, including Sakura.
The repository supplies the bundled bootctl, busybox and waitsys helpers.
Nothing is installed on a phone. Private signing files stay outside the source.
HELP
    exit 0
fi
[[ $# == 0 ]] || { echo 'Usage: ./build.sh [--help]' >&2; exit 2; }

fail() { echo "Error: $*" >&2; exit 1; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
# shellcheck source=scripts/setup-build-env.sh
source "$root/scripts/setup-build-env.sh"
setup_build_environment "$root"
usable_jdk() {
    [[ -x $1/bin/java && -x $1/bin/javac && -x $1/bin/keytool ]] || return 1
    local runtime_major compiler_major
    runtime_major=$("$1/bin/java" -XshowSettings:properties -version 2>&1 |
        awk '$1 == "java.specification.version" {print $3}') || return 1
    compiler_major=$("$1/bin/javac" -version 2>&1 |
        awk '$1 == "javac" {sub(/[.-].*/, "", $2); print $2}') || return 1
    [[ $runtime_major =~ ^[0-9]+$ && $compiler_major == "$runtime_major" ]] &&
        (( runtime_major >= 21 ))
}
if [[ -n ${JAVA_HOME:-} ]]; then
    usable_jdk "$JAVA_HOME" || fail "JAVA_HOME must point to a full JDK 21+ with javac: $JAVA_HOME"
else
    compiler_home=
    if compiler_path=$(command -v javac); then
        compiler_home=$(dirname "$(dirname "$(readlink -f "$compiler_path")")")
    fi
    for candidate in "$compiler_home" /usr/lib/jvm/* "$HOME/.sdkman/candidates/java/current"; do
        if [[ -n $candidate ]] && usable_jdk "$candidate"; then
            JAVA_HOME=$candidate
            break
        fi
    done
    [[ -n ${JAVA_HOME:-} ]] || fail 'Install a full JDK 21+ or set JAVA_HOME to one (java and javac are required)'
fi
JAVA_HOME=$(cd "$JAVA_HOME" && pwd -P)
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
export ANDROID_HOME=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/.local/android-sdk}}
export ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-$ANDROID_HOME/ndk/29.0.14206865}}
key_dir=${KEY_DIR:-$HOME/HyperKeys/KernelSU-Next-Shinobi}
out=${OUT_DIR:-$root/out}
kmi=${KMI:-android16-6.12}
jobs=${JOBS:-$(nproc --all)}
image="ghcr.io/ylarod/ddk-min:$kmi-${DDK_RELEASE:-20260828}"
if [[ -z ${DDK_ROOTFS:-} && -z ${CONTAINER_ENGINE:-} && -d $HOME/.cache/shinobi/ddk/$kmi-${DDK_RELEASE:-20260828} ]]; then
    DDK_ROOTFS="$HOME/.cache/shinobi/ddk/$kmi-${DDK_RELEASE:-20260828}"
fi
[[ $kmi =~ ^android[0-9]+-[0-9]+\.[0-9]+$ ]] || fail 'Invalid KMI name'
[[ $jobs =~ ^[1-9][0-9]*$ ]] || fail 'JOBS must be a positive integer'
for tool in git tar cargo rustc java keytool python3 sha256sum tee; do
    command -v "$tool" >/dev/null || fail "Missing tool: $tool"
done
llvm="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
[[ -x $llvm/bin/aarch64-linux-android26-clang ]] || fail "Install NDK r29 or set ANDROID_NDK_HOME: $ANDROID_NDK_HOME"
[[ -f $ANDROID_HOME/platforms/android-36/android.jar ]] || fail 'Install Android SDK platform android-36'
signers=("$ANDROID_HOME"/build-tools/*/lib/apksigner.jar)
[[ -f ${signers[-1]} ]] || fail 'Install Android SDK build-tools (apksigner.jar not found)'
[[ -d $(rustc --print target-libdir --target aarch64-linux-android) ]] || fail 'Run: rustup target add aarch64-linux-android'
for name in manager.p12 store.pass key.alias; do
    [[ -s $key_dir/$name ]] || fail "Missing signing file: $key_dir/$name"
done
key_dir=$(cd "$key_dir" && pwd)
engine=${CONTAINER_ENGINE:-}
if [[ -n ${DDK_ROOTFS:-} ]]; then
    command -v bwrap >/dev/null || fail 'DDK_ROOTFS requires bubblewrap (bwrap)'
    DDK_ROOTFS=$(cd "$DDK_ROOTFS" && pwd)
    [[ -f $DDK_ROOTFS/opt/ddk/kdir/$kmi/Makefile ]] || fail 'DDK_ROOTFS does not contain the selected KMI'
    ddk_clang=("$DDK_ROOTFS"/opt/ddk/clang/*/bin)
    [[ ${#ddk_clang[@]} == 1 && -x ${ddk_clang[0]}/clang ]] || fail 'Expected one Clang toolchain in DDK_ROOTFS'
else
    if [[ -z $engine ]]; then
        for candidate in podman docker; do
            if command -v "$candidate" >/dev/null; then engine=$candidate; break; fi
        done
    fi
    [[ $engine == docker || $engine == podman ]] || fail 'Install Docker/Podman, or set DDK_ROOTFS to an extracted official DDK image'
    engine_cmd=("$engine")
    if ! "$engine" info >/dev/null 2>&1; then
        if [[ $engine == docker ]]; then
            if command -v systemctl >/dev/null; then as_root systemctl start docker; fi
            engine_cmd=(as_root docker)
        fi
        "${engine_cmd[@]}" info >/dev/null || fail "$engine is not ready"
    fi
fi

mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "$out/.build.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
# Build an isolated snapshot so generated LKMs and JNI assets cannot leak
# into another build or modify the developer's source files.
git ls-files -z | tar --null -T - -cf - | tar -xf - -C "$work"
printf 'gitdir: %s\n' "$(git rev-parse --absolute-git-dir)" > "$work/.git"
password=$(<"$key_dir/store.pass")
alias=$(<"$key_dir/key.alias")
KEYSTORE_PASSWORD="$password" keytool -exportcert -keystore "$key_dir/manager.p12" \
    -storepass:env KEYSTORE_PASSWORD -alias "$alias" > "$work/signer.der"
expected_hash=$(awk '/^KSU_NEXT_MANAGER_HASH2 :=/ {print $3}' "$work/kernel/Kbuild")
expected_size=$(awk '/^KSU_NEXT_MANAGER_SIZE2 :=/ {print $3}' "$work/kernel/Kbuild")
actual_hash=$(sha256sum "$work/signer.der" | cut -d ' ' -f 1)
[[ $actual_hash == "$expected_hash" ]] || fail 'Signing certificate is not trusted by this source tree'
[[ $(wc -c < "$work/signer.der") == $((expected_size)) ]] || fail 'Signing certificate size differs from Kbuild'

exec > >(tee "$out/build.log") 2>&1
printf 'Building Shinobi ARM64: %s (%s jobs)\nJDK: %s\n' "$kmi" "$jobs" "$JAVA_HOME"

# Use exactly the prepared DDK and module targets used by upstream CI.
# Variables are expanded by the shell inside the DDK environment.
# shellcheck disable=SC2016
ddk_build='
set -euo pipefail
cd "$1/kernel"
make CONFIG_KSU=m CC=clang -j"$3"
make -C "$KDIR" M="$PWD/susfs" ARCH=arm64 CC=clang LLVM=1 LLVM_IAS=1 modules -j"$3"
llvm-strip -d kernelsu.ko susfs/susfs_guard_lkm.ko
cp kernelsu.ko "../userspace/ksud/bin/aarch64/${2}_kernelsu.ko"
cp susfs/susfs_guard_lkm.ko "../userspace/ksud/bin/aarch64/${2}_susfs_guard_lkm.ko"
'
if [[ -n ${DDK_ROOTFS:-} ]]; then
    bwrap --die-with-parent --unshare-user --uid 0 --gid 0 \
        --bind "$DDK_ROOTFS" / --dev /dev --proc /proc --tmpfs /tmp \
        --ro-bind "$root" "$root" --bind "$work" "$work" --chdir "$work" \
        --setenv PATH "${ddk_clang[0]#"$DDK_ROOTFS"}:/usr/bin:/bin" \
        --setenv KDIR "/opt/ddk/kdir/$kmi" --setenv ARCH arm64 \
        --setenv LLVM 1 --setenv LLVM_IAS 1 --setenv CROSS_COMPILE aarch64-linux-gnu- \
        --setenv GIT_CONFIG_COUNT 1 --setenv GIT_CONFIG_KEY_0 safe.directory \
        --setenv GIT_CONFIG_VALUE_0 "$work" \
        /bin/bash -c "$ddk_build" -- "$work" "$kmi" "$jobs"
else
    "${engine_cmd[@]}" run --rm --user "$(id -u):$(id -g)" \
        -e HOME=/tmp -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory \
        -e "GIT_CONFIG_VALUE_0=$work" \
        -v "$root:$root:ro" -v "$work:$work" -w "$work" \
        "$image" /bin/bash -c "$ddk_build" -- "$work" "$kmi" "$jobs"
fi

export CARGO_TARGET_DIR="$out/cargo"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$llvm/bin/aarch64-linux-android26-clang"
export CC_aarch64_linux_android="$CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER"
export CXX_aarch64_linux_android="$llvm/bin/aarch64-linux-android26-clang++"
export AR_aarch64_linux_android="$llvm/bin/llvm-ar"
builtins="$("$CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER" --print-resource-dir)/lib/linux/libclang_rt.builtins-aarch64-android.a"
RUSTFLAGS="-C target-feature=+crt-static -C link-arg=-Wl,-z,max-page-size=16384 -C link-arg=$builtins" \
    cargo build --locked --release --target aarch64-linux-android -j "$jobs" \
        --manifest-path "$work/userspace/ksuinit/Cargo.toml"
cp "$CARGO_TARGET_DIR/aarch64-linux-android/release/ksuinit" "$work/userspace/ksud/bin/aarch64/ksuinit"

export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=$llvm/sysroot -I$llvm/sysroot/usr/include/aarch64-linux-android -I$llvm/sysroot/usr/include"
# rust-embed compresses assets at compile time; explicitly rebuild this crate
# after replacing LKMs even if Cargo considers the Rust sources unchanged.
cargo clean --release --target aarch64-linux-android -p ksud \
    --manifest-path "$work/userspace/ksud/Cargo.toml"
RUSTFLAGS='-C link-arg=-Wl,-z,max-page-size=16384' \
    cargo build --locked --release --target aarch64-linux-android -j "$jobs" \
        --manifest-path "$work/userspace/ksud/Cargo.toml"
mkdir -p "$work/manager/app/src/main/jniLibs/arm64-v8a"
cp "$CARGO_TARGET_DIR/aarch64-linux-android/release/ksud" \
    "$work/manager/app/src/main/jniLibs/arm64-v8a/libksud.so"

(
    cd "$work/manager"
    export ORG_GRADLE_PROJECT_KEYSTORE_FILE="$key_dir/manager.p12"
    export ORG_GRADLE_PROJECT_KEYSTORE_PASSWORD="$password"
    export ORG_GRADLE_PROJECT_KEY_ALIAS="$alias"
    export ORG_GRADLE_PROJECT_KEY_PASSWORD="$password"
    env -u JDK_JAVA_OPTIONS -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS ./gradlew --no-daemon --console=plain -Dorg.gradle.java.home="$JAVA_HOME" \
        -PmanagerAbis=arm64-v8a assembleRelease
)

apks=("$work"/manager/app/build/outputs/apk/release/*-release.apk)
[[ ${#apks[@]} == 1 && -f ${apks[0]} ]] || fail 'Expected one release APK'
java -jar "${signers[-1]}" verify --verbose --print-certs "${apks[0]}" > "$out/apk-signature.txt"
grep -Eq "^(Signer #1|V2 Signer:) certificate SHA-256 digest: $actual_hash$" "$out/apk-signature.txt" \
    || fail 'APK signer differs from the trusted certificate'
grep -Fq 'Verified using v2 scheme (APK Signature Scheme v2): true' "$out/apk-signature.txt" \
    || fail 'APK must have a v2 signature for KernelSU authentication'
python3 - "${apks[0]}" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as apk:
    abis = {p.split('/')[1] for p in apk.namelist() if p.startswith('lib/')}
    assert abis == {'arm64-v8a'}, f'Unexpected APK architectures: {abis}'
    for lib in ('libksud.so', 'libkernelsu.so', 'libadbroot.so'):
        assert f'lib/arm64-v8a/{lib}' in apk.namelist(), f'Missing {lib}'
PY
mkdir -p "$out/arm64"
cp "$work/userspace/ksud/bin/aarch64/$kmi"_*.ko "$out/arm64/"
cp "$work/userspace/ksud/bin/aarch64/ksuinit" "$out/arm64/"
cp "$CARGO_TARGET_DIR/aarch64-linux-android/release/ksud" "$out/arm64/"
cp "${apks[0]}" "$out/"
cp "$out/apk-signature.txt" "$out/arm64/"
(cd "$out" && sha256sum "$(basename "${apks[0]}")" arm64/*.ko arm64/ksuinit arm64/ksud > SHA256SUMS)
printf '\nRelease APK: %s/%s\nComponents: %s/arm64/\nLog: %s/build.log\n' \
    "$out" "$(basename "${apks[0]}")" "$out" "$out"
