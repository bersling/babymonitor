#!/usr/bin/env bash
# Tests Shared/FeedbackGuard.swift on this Mac against a simulated room. Takes some ten minutes; `ONLY=apart` and the like run one part.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build/feedback
swiftc -O BabyMonitor/Shared/Wire.swift BabyMonitor/Shared/Routes.swift BabyMonitor/Shared/FeedbackGuard.swift tests/feedback/main.swift -o build/feedback/test
exec build/feedback/test "$@"
