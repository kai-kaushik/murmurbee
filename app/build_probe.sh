#!/bin/zsh
# MurmurBee with the speaker probe (experiment M15, SpeakerProbe.swift) built in and installed on this Mac only. The
# same as the release otherwise, and signed the same, so it keeps the permissions you gave MurmurBee. The probe can't
# reach a release: it has its own build folder and app copy, and make_dmg.sh refuses an app that has it.
# To go back: ./build.sh
set -euo pipefail
cd "${0:A:h}"
MB_DD=build.noindex/dd-probe MB_APP=build.noindex/probe/MurmurBee.app \
  MB_FLAGS='SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SPEAKER_PROBE' exec ./build.sh
