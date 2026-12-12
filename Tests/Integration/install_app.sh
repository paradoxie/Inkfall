#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d -t inkfall-install-test)"
cleanup() {
    local stamp version pid
    for stamp in "$work"/{target,other,empty,upgrade}/running; do
        if [[ -s "$stamp" ]]; then
            read -r version pid < "$stamp"
            case "$(ps -p "$pid" -o comm= || true)" in *"$work"*/*.app/Contents/MacOS/Fixture) kill "$pid" 2>/dev/null || true ;; esac
        fi
    done
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work"/{target,other,empty,upgrade}
app=Fixture.app
target="$work/target/$app"
cat > "$work/main.swift" <<'SWIFT'
import AppKit
let app = NSApplication.shared
let version = Bundle.main.infoDictionary!["CFBundleVersion"] as! String
let marker = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("running")
try "\(version) \(getpid())\n".write(to: marker, atomically: true, encoding: .utf8)
if version == "3" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { app.terminate(nil) } }
app.run()
SWIFT
xcrun swiftc "$work/main.swift" -o "$work/Fixture"
xcrun swiftc "$project/scripts/install_app.swift" -o "$work/install"
identifier="local.inkfall.install-test.$(uuidgen)"
for version in 1 2 3; do
    bundle="$work/$version/$app"
    mkdir -p "$bundle/Contents/MacOS"
    cp "$work/Fixture" "$bundle/Contents/MacOS/"
    info="$bundle/Contents/Info.plist"
    plutil -create xml1 "$info"
    plutil -insert CFBundleIdentifier -string "$identifier" "$info"
    plutil -insert CFBundleExecutable -string Fixture "$info"
    plutil -insert CFBundlePackageType -string APPL "$info"
    plutil -insert CFBundleVersion -string "$version" "$info"
    plutil -insert LSUIElement -bool YES "$info"
    codesign --force --sign - "$bundle"
done
"$work/install" "$work/1/$app" "$target"
"$work/install" "$work/1/$app" "$work/other/$app"
read -r version other_pid < "$work/other/running"
legacy="$work/target/.$app-$(uuidgen)"
unrelated="$work/target/.$app-$(uuidgen)"
mkdir -m 700 "$legacy" "$unrelated"
ditto "$work/1/$app" "$legacy/$app"
touch "$unrelated/retain"
"$work/install" "$work/2/$app" "$target" &
upgrade_pid=$!
for ((i=0; i<500; i++)); do
    read -r version current_pid < "$work/target/running"
    [[ "$version" == 2 ]] && break
    sleep 0.02
done
[[ "$version" == 2 ]]
kill -TERM "$upgrade_pid"
wait "$upgrade_pid" || true
[[ -d "$work/target/.$app-transaction/$app" ]]
"$work/install" "$work/2/$app" "$target"
[[ ! -e "$legacy" && ! -e "$work/target/.$app-transaction" && -f "$unrelated/retain" ]]
read -r version current_pid < "$work/target/running"
[[ "$version" == 2 ]]
kill -0 "$other_pid"
original="$work/upgrade/ChromecastRemoteBridge.app"
renamed="$work/upgrade/Inkfall.app"
"$work/install" "$work/1/$app" "$original"
if "$work/install" "$work/3/$app" "$renamed"; then exit 1; fi
[[ ! -e "$renamed" && -d "$original" ]]
read -r version original_pid < "$work/upgrade/running"
[[ "$version" == 1 ]]
kill -0 "$original_pid"
"$work/install" "$work/2/$app" "$renamed"
[[ ! -e "$original" && -d "$renamed" ]]
read -r version renamed_pid < "$work/upgrade/running"
[[ "$version" == 2 && "$original_pid" != "$renamed_pid" ]]
kill -0 "$renamed_pid" "$other_pid"
plutil -replace CFBundleVersion -string invalid "$work/1/$app/Contents/Info.plist"
if "$work/install" "$work/1/$app" "$target"; then exit 1; fi
kill -0 "$current_pid"
if "$work/install" "$work/3/$app" "$target"; then exit 1; fi
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == 2 ]]
for ((i=0; i<50; i++)); do
    read -r version restored_pid < "$work/target/running"
    [[ "$version" == 2 && "$restored_pid" != "$current_pid" ]] && break
    sleep 0.1
done
[[ "$version" == 2 && "$restored_pid" != "$current_pid" ]]
kill -0 "$restored_pid" "$other_pid"
if "$work/install" "$work/3/$app" "$work/empty/$app"; then exit 1; fi
[[ ! -e "$work/empty/$app" ]]
echo "首次安装、改名升级、中断恢复、遗留备份清理、签名拒绝、回滚及同名副本隔离通过"
