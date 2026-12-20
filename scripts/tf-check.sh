#!/usr/bin/env bash
# fmt, validate and test every terraform root and module. same script locally and in ci.
set -euo pipefail
cd "$(dirname "$0")/.."

terraform fmt -check -recursive -diff terraform

fail=0
for dir in $(find terraform -name '*.tf' -not -path '*/.terraform/*' -exec dirname {} \; | sort -u); do
  printf '%-45s ' "$dir"
  # modules don't commit lock files, so let them pick the newest allowed
  # provider; envs stay pinned to their committed locks
  upgrade=; case "$dir" in terraform/modules/*) upgrade=-upgrade ;; esac
  if ! (cd "$dir" && terraform init -backend=false -input=false $upgrade >/dev/null 2>&1 && terraform validate -no-color >/dev/null); then
    echo "invalid"; (cd "$dir" && terraform validate -no-color) || true; fail=1; continue
  fi
  if [ -d "$dir/tests" ]; then
    if out=$(cd "$dir" && terraform test -no-color 2>&1); then
      echo "valid, $(echo "$out" | tail -1 | sed 's/Success! //')"
    else
      echo "TESTS FAILED"; echo "$out" | tail -20; fail=1
    fi
  else
    echo "valid"
  fi
done
exit $fail
