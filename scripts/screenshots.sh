#!/usr/bin/env bash
#
# App Store screenshots for Today, from the simulator.
#
# Launches the app in screenshot mode (see Today/Utilities/ScreenshotMode.swift): a demo
# library in an in-memory store, no sync, and the screen named by -ScreenshotScene. Your
# real library is never shown and never touched.
#
# Usage (from the repo root, in your own Terminal — the simulator must be able to launch apps):
#   ./scripts/screenshots.sh
#
# Options, as environment variables:
#   LANGS="en de ja es"         languages to capture (App Store needs one set per localisation)
#   SCENES="today article feeds ai"
#   IPHONE="iPhone 17 Pro Max"  6.9" display class; any available simulator name works
#   IPAD="iPad Pro 13-inch (M5)" 13" display class
#   APPEARANCE=light|dark       simulator appearance (default light)
#   OUT=Screenshots/AppStore    output folder
#
# Output: $OUT/<lang>/<device>-<n>-<scene>.png
#
# Mac screenshots are not covered: the Mac app does not run in a simulator. Launch the Mac
# app from Xcode with -ScreenshotMode -ScreenshotScene <scene> in the scheme's arguments and
# capture the window with ⌘⇧4, then Space.

set -euo pipefail
cd "$(dirname "$0")/.."

LANGS=${LANGS:-"en de ja es"}
SCENES=${SCENES:-"today article feeds ai"}
APPEARANCE=${APPEARANCE:-light}
OUT=${OUT:-Screenshots/AppStore}
BUNDLE_ID=jakespurlock.Today
DERIVED=build/screenshots
SETTLE_SECONDS=${SETTLE_SECONDS:-4}

# Simulator to use for a display class: the name given, else the first available device
# whose name matches the pattern.
find_device() {
    local wanted="$1" pattern="$2"
    xcrun simctl list devices available -j | python3 -c '
import json, re, sys
wanted, pattern = sys.argv[1], sys.argv[2]
devices = [d for runtime in json.load(sys.stdin)["devices"].values() for d in runtime]
exact = [d for d in devices if d["name"] == wanted]
match = exact or [d for d in devices if re.search(pattern, d["name"])]
if match:
    print(match[0]["udid"] + "\t" + match[0]["name"])
' "$wanted" "$pattern"
}

locale_for() {
    case "$1" in
        en) echo en_US ;;
        de) echo de_DE ;;
        ja) echo ja_JP ;;
        es) echo es_ES ;;
        *) echo "$1" ;;
    esac
}

echo "▶ Building Today for the simulator…"
xcodebuild build \
    -project Today.xcodeproj -scheme Today -configuration Debug \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO -quiet
APP="$DERIVED/Build/Products/Debug-iphonesimulator/Today.app"
[ -d "$APP" ] || { echo "✘ Build produced no app at $APP"; exit 1; }

capture_device() {
    local label="$1" wanted="$2" pattern="$3"
    local found udid name
    found=$(find_device "$wanted" "$pattern")
    if [ -z "$found" ]; then
        echo "✘ No simulator matching '$wanted' or /$pattern/. Available:"
        xcrun simctl list devices available | grep -E "iPhone|iPad" | sed 's/^/    /'
        return 1
    fi
    udid=${found%%$'\t'*}
    name=${found#*$'\t'}
    echo "▶ $label: $name"

    xcrun simctl boot "$udid" 2>/dev/null || true
    xcrun simctl bootstatus "$udid" -b >/dev/null
    xcrun simctl ui "$udid" appearance "$APPEARANCE"
    # Apple's own screenshots use 9:41 and a full battery.
    xcrun simctl status_bar "$udid" override \
        --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 \
        --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
    xcrun simctl install "$udid" "$APP"

    for lang in $LANGS; do
        mkdir -p "$OUT/$lang"
        local n=0
        for scene in $SCENES; do
            n=$((n + 1))
            xcrun simctl terminate "$udid" "$BUNDLE_ID" 2>/dev/null || true
            xcrun simctl launch "$udid" "$BUNDLE_ID" \
                -ScreenshotMode -ScreenshotScene "$scene" \
                -AppleLanguages "($lang)" -AppleLocale "$(locale_for "$lang")" >/dev/null
            sleep "$SETTLE_SECONDS"
            local file="$OUT/$lang/$label-$n-$scene.png"
            xcrun simctl io "$udid" screenshot "$file" >/dev/null
            echo "   ✓ $file"
        done
    done

    xcrun simctl terminate "$udid" "$BUNDLE_ID" 2>/dev/null || true
    xcrun simctl status_bar "$udid" clear
}

capture_device iphone "${IPHONE:-iPhone 17 Pro Max}" 'iPhone.*Pro Max'
capture_device ipad "${IPAD:-iPad Pro 13-inch (M5)}" 'iPad Pro.*13'

echo "✔ Screenshots in $OUT"
