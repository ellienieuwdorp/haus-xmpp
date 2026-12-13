#!/usr/bin/env bash
# Prints the Swift packages a CI run should test, as a JSON array such as ["OMEMO","MessagingCore"].
#
# Run from the repository root:
#   changed-packages.sh pull_request <base sha>   the packages the pull request changes
#   changed-packages.sh push <before sha>         the packages the push changes
#   changed-packages.sh <any other event>         every package (a manual run)
# A push whose previous commit isn't known (a new branch, a rewritten history) tests every package too.
# A package's dependents are tested with it, and a change to the CI itself tests everything.
set -euo pipefail

event=${1:-}
since=${2:-}
# Derive the matrix from this checkout so a removed package never gets a job.
# Until a new package's dependencies are known, run the full graph.
all=()
full=0
for manifest in Packages/*/Package.swift; do
  [ -f "$manifest" ] || continue
  package=${manifest%/*}
  package=${package#Packages/}
  [[ $package =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "Invalid package directory: $package" >&2; exit 1; }
  all+=("$package")
  case "$package" in
    XMPPProtocol | MessageStore | MessagingCore | OMEMOCrypto | OMEMO | MediaImport) ;;
    *) full=1 ;;
  esac
done

# Count both sides of a move, even when its destination is outside Packages.
if [ "$event" = pull_request ]; then
  changed=$(git diff --no-renames --name-only "$since...HEAD")
elif [ "$event" = push ] && [ -n "$since" ] && git cat-file -e "$since^{commit}" 2>/dev/null; then
  changed=$(git diff --no-renames --name-only "$since" HEAD)
else
  changed=""
  full=1
fi

want=" "
add() { for p in "$@"; do case "$want" in *" $p "*) ;; *) want="$want$p ";; esac; done; }
while IFS= read -r f; do
  case "$f" in
    .github/workflows/swift-packages.yml | .github/scripts/changed-packages.sh) full=1 ;;
    # Git quotes paths containing special characters. Never lose a test to quoting.
    '"Packages/'*) full=1 ;;
    Packages/MediaImport/*) add MediaImport ;;
    Packages/XMPPProtocol/*) add XMPPProtocol MessageStore OMEMO MessagingCore ;;
    Packages/MessageStore/*) add MessageStore OMEMO MessagingCore ;;
    Packages/OMEMOCrypto/*) add OMEMOCrypto OMEMO MessagingCore ;;
    Packages/OMEMO/*) add OMEMO MessagingCore ;;
    Packages/MessagingCore/*) add MessagingCore ;;
    Packages/*) full=1 ;;
  esac
done <<< "$changed"

json=""
for p in ${all[@]+"${all[@]}"}; do
  if [[ $full == 1 || $want == *" $p "* ]]; then
    json="$json${json:+,}\"$p\""
  fi
done
echo "[$json]"
