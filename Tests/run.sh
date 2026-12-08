#!/bin/zsh
# Builds and runs the cleanup tests. Extra arguments go to the runner (e.g. replay <transcript>).
set -e
cd "${0:A:h}/.."
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk
SDKARG=(); [ -d "$SDK" ] && SDKARG=(-sdk "$SDK")
mkdir -p build
swiftc "${SDKARG[@]}" -O -swift-version 5 -target arm64-apple-macosx14.4 Sources/Cleanup.swift Tests/main.swift -o build/cleanup-tests
build/cleanup-tests "$@"
