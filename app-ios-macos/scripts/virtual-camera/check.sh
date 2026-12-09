#!/bin/bash
# Checks the virtual camera's accessory server end to end, without the app and
# without an iPhone: builds the same Swift files into a command-line harness,
# starts a clock camera on a spare port, and has an independent controller pair
# with it, open a session and fetch a picture.
#
# Needs Homebridge installed globally for the controller's libraries; see
# controller.js. Unit tests that need nothing extra: `swift test`.
set -euo pipefail
cd "$(dirname "$0")"
SOURCES=../../Sources/VirtualCamera
WORK="$(mktemp -d)"
trap 'kill "${SERVER:-0}" 2>/dev/null || true; rm -rf "$WORK"' EXIT

xcrun swiftc -O -o "$WORK/harness" "$SOURCES"/*.swift LiveStill.swift main.swift
# The live-video experiment (LiveStill.swift): its keys against RFC 3711, and a
# picture encoded, packetised, reassembled and decoded again.
"$WORK/harness" "$WORK/state" --srtp-self-test
"$WORK/harness" "$WORK/state" --stream-self-test "$WORK/decoded.png"

"$WORK/harness" "$WORK/state" 51930 > "$WORK/server.log" 2>&1 &
SERVER=$!
for _ in $(seq 1 20); do grep -q "listening" "$WORK/server.log" && break; sleep 0.5; done

CODE="$(awk '/^Setup code:/ {print $3}' "$WORK/state/PAIRING.txt")"
mkdir -p "$WORK/out"
node controller.js 127.0.0.1 51930 "$CODE" --state "$WORK/controller.json" --out "$WORK/out"
