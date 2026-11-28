#!/bin/sh
# Fetches the sources this project builds on into vendor/ (not committed).
#   build/fetch-vendor.sh           Anki 26.09.4 (needed to build the helper)
#   build/fetch-vendor.sh --tests   also KOReader v2025.10 for Linux, which
#                                   the tests in tests/ run the plugin with
set -e
cd "$(dirname "$0")/.."
mkdir -p vendor

if [ ! -d vendor/anki ]; then
    git clone --depth 1 --branch 26.09.4 https://github.com/ankitects/anki.git vendor/anki
    # translations, which Anki's Rust code compiles in
    git -C vendor/anki submodule update --init --depth 1 ftl/core-repo ftl/qt-repo
fi

if [ "$1" = "--tests" ] && [ ! -d vendor/koreader-linux ]; then
    mkdir -p vendor/koreader-linux
    curl -L https://github.com/koreader/koreader/releases/download/v2025.10/koreader-linux-x86_64-v2025.10.tar.xz |
        tar -xJ -C vendor/koreader-linux
fi
