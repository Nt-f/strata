#!/bin/sh
# Keep CI logs readable: errors, warnings in our sources, and the final verdict.
grep -E "error:|/App/Sources/.*warning:|/Packages/.*warning:|\*\* (BUILD|ARCHIVE|EXPORT) |Uploaded|Upload succeeded|failed" || true
