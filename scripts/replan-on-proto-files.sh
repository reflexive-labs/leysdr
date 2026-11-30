#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Makes SwiftPM plan the build of `engine` or `app` again when a file has been added to or removed
# from swift/LeylineProto since that package's last build (docs/dev/setup.md, "Stale builds").
#
#   scripts/replan-on-proto-files.sh app
#
# SwiftPM keeps the plan of a build in .build and plans again when the root package's manifest or
# the file lists of its own targets change, not when a local dependency gains or loses a file. A
# regenerated contract with a new .proto (automation.pb.swift on 2026-11-29) then failed with
# "cannot find type 'Leyline_V1_Automation'", the old plan compiling LeylineProto without the new
# files, and a checkout going back failed with "missing inputs". The generated files are listed
# here and compared with the list the last run saw; on a difference the manifest is touched, which
# every build directory of the package reads as a reason to plan again.
set -euo pipefail

pkg=${1:?usage: replan-on-proto-files.sh engine|app}
root=$(cd "$(dirname "$0")/.." && pwd)
list=$(cd "$root/swift/LeylineProto/Sources/LeylineProto" && ls)
stamp="$root/$pkg/.build/leylineproto-files"

if [ "$(cat "$stamp" 2>/dev/null)" != "$list" ]; then
    touch "$root/$pkg/Package.swift"
    mkdir -p "$root/$pkg/.build"
    printf '%s\n' "$list" >"$stamp"
fi
