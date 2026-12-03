#!/bin/zsh
# Builds Meeting Recorder.app and installs it in ~/Applications.
set -e
cd "${0:A:h}"
APP="build/Meeting Recorder.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk -O -swift-version 5 -target arm64-apple-macosx14.4 Sources/main.swift -o "$APP/Contents/MacOS/MeetingRecorder"
cp Info.plist "$APP/Contents/Info.plist"
cp Icons/*.svg "$APP/Contents/Resources/"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
mkdir -p ~/Applications
rm -rf ~/Applications/"Meeting Recorder.app"
cp -R "$APP" ~/Applications/
echo "Installed to ~/Applications/Meeting Recorder.app"
