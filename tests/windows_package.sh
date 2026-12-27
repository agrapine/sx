#!/usr/bin/env bash
# Builds a Windows package, and installs, starts, replaces and removes it in
# Wine, in a prefix of its own.
# Usage: SX=<sx> tests/windows_package.sh
set -euo pipefail
cd "$(dirname "$0")/.."
SX=${SX:-sx}
command -v wine >/dev/null || { echo 'windows_package: this host has no wine' >&2; exit 2; }
export SX_STDLIB_PATH="$PWD/library"
work=$(mktemp -d "${TMPDIR:-/tmp}/sx-windows-package.XXXXXX")
export WINEPREFIX="$work/prefix" WINEDEBUG=-all WINEDLLOVERRIDES='mscoree,mshtml='
export SX_PROBE_SIGNED="$work/signed" SX_PROBE_LOG="Z:${work//\//\\}\\log"
trap 'wineserver -k 2>/dev/null || true; wineserver -w 2>/dev/null || true; rm -rf "$work"' EXIT

fail() { echo "windows_package: $*" >&2; [ ! -f "$work/log" ] || cat "$work/log" >&2; exit 1; }
quiet() { timeout 60 "$@" >"$work/out" 2>&1 || { cat "$work/out" >&2; fail "failed: $*"; }; }
# Waits until the log has $1 lines.
lines() {
    local i
    for i in $(seq 200); do
        [ "$(cat "$work/log" 2>/dev/null | wc -l)" -lt "$1" ] || return 0
        sleep 0.1
    done
    fail "the app wrote no line $1"
}

build() {
    "$SX" build tests/windows_package_app.sx --target win64-gnu --self-contained -o "$work/$1/probe.exe" \
        --bundle "$work/$1/probe.msi" --bundle-id co.example.probe --app-version "$1" >"$work/out" 2>&1 \
        || { cat "$work/out" >&2; fail "no package of version $1"; }
}
# The program that writes the package, on Windows.
printf '@import "modules/platform/windows_tool.sx";\nmain :: () -> i32 { windowsTool.main("told") }\n' >"$work/tool.sx"
"$SX" build "$work/tool.sx" --target win64-gnu --self-contained -o "$work/tool.exe" >"$work/tool.out" 2>&1 &
# A program that runs itself, by the command that starts the compiler.
cat >"$work/again.sx" <<'SX'
@import "modules/std.sx";
@import "modules/std/cli.sx";
@import "modules/std/process.sx";
@import "modules/build.sx";
@import "modules/platform/windows_package.sx";
main :: () -> i32 {
    args := cli.osArgs();
    if args.len > 1 { print("{}|{}", args[1], args[2]); return 0; }
    opts : @BuildOptions = @default;
    opts.compilerPath = "it's again.exe";
    opts.compilerOnWindows = true;
    r := process.run(windowsToolCommand(*opts, "a b's.sx")) catch return 1;
    print("{}", r.stdout);
    r.exitCode
}
SX
"$SX" build "$work/again.sx" --target win64-gnu --self-contained -o "$work/it's again.exe" >"$work/again.out" 2>&1 &
build 2.0.0 & build 1.5.0 & (
    wineboot -i
    # The driver that shows nothing lets an app have windows without a display.
    wine reg add 'HKCU\Software\Wine\Drivers' /v Graphics /d null /f
    wineserver -w
) >/dev/null 2>&1 &
wait
[ -f "$work/2.0.0/probe.msi" ] && [ -f "$work/1.5.0/probe.msi" ] || fail 'a package is missing'
[ "$(sort "$work/signed" | sed "s#$work/##" | tr '\n' ' ')" = '1.5.0/probe.exe 1.5.0/probe.msi 2.0.0/probe.exe 2.0.0/probe.msi ' ] \
    || fail 'the command signs the program and the package'

icon=library/modules/platform/testdata/icons/icon.svg
printf '%s\0' step package id co.example.probe binary "$work/2.0.0/probe.exe" package "$work/windows.msi" version 2.0.0 \
    publisher Example icon "$PWD/$icon" scheme sxprobe assetSource "$PWD/library/modules/platform/testdata/assets" assetPlace assets >"$work/told"
(cd "$work" && quiet wine tool.exe)
cmp "$work/windows.msi" "$work/2.0.0/probe.msi" || fail 'the package that Windows writes differs'

(cd "$work" && quiet wine "it's again.exe")
[ "$(tr -d '\r' <"$work/out")" = "run|a b's.sx" ] || { cat "$work/out" >&2; fail 'the command that starts the compiler does not start it'; }

programs=$(echo "$WINEPREFIX"/drive_c/users/*/AppData/Local)/Programs
installed="$programs/co.example.probe"
quiet wine msiexec /i "$work/2.0.0/probe.msi" /qn
cmp "$work/2.0.0/probe.exe" "$installed/probe.exe" || fail 'the program is not installed'
shortcut() { find "$WINEPREFIX/drive_c/users" -path '*/Start Menu/Programs/probe.lnk' | grep -q .; }
shortcut || fail 'the Start menu has no entry'
listed() { { wine reg query 'HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall' /s; wine reg query 'HKLM\Software\Microsoft\Windows\CurrentVersion\Uninstall' /s; } 2>/dev/null | tr -d '\r' | awk '$1 == "DisplayVersion" { print $3 }' | tr '\n' ' '; }
[[ " $(listed)" = *' 2.0.0 '* ]] || fail 'the list of apps lacks version 2.0.0'

command=$(wine reg query 'HKCU\Software\Classes\sxprobe\shell\open\command' /ve 2>/dev/null | tr -d '\r' | sed -n 's/.*REG_SZ *//p')
program=$(winepath -w "$installed/probe.exe" 2>/dev/null | tr -d '\r')
[ "$command" = "\"$program\" \"%1\"" ] || fail "the scheme starts $command, and not $program"

# The first link starts the app, and the later starts go to it. The shell of
# Wine does not see a scheme that is registered for one user.
wine "$installed/probe.exe" sxprobe:///tasks/5 >/dev/null 2>&1 &
lines 2
quiet wine "$installed/probe.exe" 'sxprobe:a b' sxprobe:ü
lines 4
quiet wine "$installed/probe.exe" sxprobe:end
lines 5
wineserver -w
quiet wine "$installed/probe.exe" sxprobe:end
diff - "$work/log" <<'LOG' || fail 'the app heard something else'
starts with a mark of the bundle
opens sxprobe:///tasks/5, minimized true
opens sxprobe:a b, minimized false
opens sxprobe:ü, minimized false
opens sxprobe:end, minimized false
starts with a mark of the bundle
opens sxprobe:end, minimized true
LOG

# An earlier version takes the place of a later one.
quiet wine msiexec /i "$work/1.5.0/probe.msi" /qn
cmp "$work/1.5.0/probe.exe" "$installed/probe.exe" || fail 'version 1.5.0 is not installed'
now=" $(listed)"
[[ "$now" = *' 1.5.0 '* && "$now" != *' 2.0.0 '* ]] || fail "the list of apps has$now"

quiet wine msiexec /x "$work/1.5.0/probe.msi" /qn
[ ! -e "$installed" ] || fail 'the folder of the app is still there'
! shortcut || fail 'the Start menu still has the entry'
! wine reg query 'HKCU\Software\Classes\sxprobe' >/dev/null 2>&1 || fail 'the scheme is still registered'
[[ " $(listed)" != *' 1.5.0 '* ]] || fail 'the list of apps still has the app'
echo 'windows_package: ok'
