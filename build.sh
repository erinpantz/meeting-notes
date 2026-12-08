#!/bin/zsh
# Builds Meeting Notes.app and installs it in /Applications.
# ./build.sh --no-install only builds it (build/Meeting Notes.app).
set -e
cd "${0:A:h}"
APP="build/Meeting Notes.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Use the macOS 15.5 SDK when present (newer SDKs can be too new for the installed Swift compiler).
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk
SDKARG=(); [ -d "$SDK" ] && SDKARG=(-sdk "$SDK")
swiftc "${SDKARG[@]}" -framework ScriptingBridge -O -swift-version 5 -target arm64-apple-macosx14.4 Sources/*.swift -o "$APP/Contents/MacOS/MeetingNotes"
cp Info.plist "$APP/Contents/Info.plist"
cp Icons/*.svg "$APP/Contents/Resources/"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
if [[ "$1" == "--no-install" ]]; then echo "Built $APP (not installed)"; exit 0; fi
# Install in the main Applications folder (and clear out the old copy in ~/Applications, if any).
rm -rf "/Applications/Meeting Notes.app" "$HOME/Applications/Meeting Notes.app"
cp -R "$APP" /Applications/
echo "Installed to /Applications/Meeting Notes.app"
