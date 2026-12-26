# Source this in zsh or bash before any work on the port on a Mac: everything the tools write goes to `.scratch` in this
# worktree. Their own defaults are in the home folder and the system's temporary folder, on the system disk.
_env_file="${BASH_SOURCE[0]:-${(%):-%x}}"
INDIUM_ROOT="$(cd "$(dirname "$_env_file")/../.." && pwd)"
unset _env_file
export INDIUM_ROOT INDIUM_SCRATCH="$INDIUM_ROOT/.scratch"

export TMPDIR="$INDIUM_SCRATCH/tmp/"
export XDG_CACHE_HOME="$INDIUM_SCRATCH/cache"
export CLANG_MODULE_CACHE_PATH="$INDIUM_SCRATCH/cache/clang"

# Foundation does not look at TMPDIR on a Mac: it asks the system for the user's temporary folder. This has the system
# answer with a folder inside it, which is a link to here.
export DIRHELPER_USER_DIR_SUFFIX=indium-android
mkdir -p "$INDIUM_SCRATCH/tmp/system" "$INDIUM_SCRATCH/cache/system"
for _kind in TEMP:tmp CACHE:cache; do
    _link="$(env -u DIRHELPER_USER_DIR_SUFFIX getconf "DARWIN_USER_${_kind%%:*}_DIR")$DIRHELPER_USER_DIR_SUFFIX"
    # (Several scripts may do this at the same time.)
    [ "$(readlink "$_link")" = "$INDIUM_SCRATCH/${_kind#*:}/system" ] && continue
    [ -L "$_link" ] || rmdir "$_link" 2> /dev/null || true
    ln -sfn "$INDIUM_SCRATCH/${_kind#*:}/system" "$_link"
done
unset _kind _link

# The emulator: the program and its image (ANDROID_HOME), its virtual devices and settings.
export ANDROID_HOME="$INDIUM_SCRATCH/android-sdk"
export ANDROID_USER_HOME="$INDIUM_SCRATCH/android-home"
export ANDROID_EMULATOR_HOME="$ANDROID_USER_HOME"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"

mkdir -p "$TMPDIR" "$XDG_CACHE_HOME" "$CLANG_MODULE_CACHE_PATH" "$ANDROID_HOME" "$ANDROID_AVD_HOME"

# SwiftPM takes its folders as options only. `spm test DMKit --filter Firewall`
spm() {
    local command="$1" package="$2"
    shift 2
    swift "$command" --package-path "$INDIUM_ROOT/Packages/$package" --scratch-path "$INDIUM_SCRATCH/build/$package" \
        --cache-path "$INDIUM_SCRATCH/cache/swiftpm" --config-path "$INDIUM_SCRATCH/swiftpm/config" \
        --security-path "$INDIUM_SCRATCH/swiftpm/security" "$@"
}
