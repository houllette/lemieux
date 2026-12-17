#!/bin/sh
# Scripted qualification preflight. The supplied directory retains all evidence.
set -eu
if [ "$#" -ne 1 ] || [ -e "$1" ]; then
  echo 'usage: scripts/check_qualification.sh NEW_EVIDENCE_DIRECTORY' >&2
  exit 2
fi

root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)
umask 077
mkdir -p "$(dirname "$1")"
mkdir "$1"
output=$(CDPATH='' cd "$1" && pwd -P)
cd "$root"
export MIX_ENV=test LMX_CONFIG=none

mix lemieux.eval --suite eval/corpus/v1/manifest.json --fixture-set eval/fixture_sets/v1.json \
  --baseline eval/baselines/v1-smoke.json --tag smoke --format console --output "$output/eval.json"
mix test.fast test/lemieux/learning/qualification_test.exs test/lemieux/learning/qualification \
  test/lemieux/cli/learning/projects_test.exs test/lemieux/cli/learning/study_planning_test.exs
# Recompute the recorded local comparisons with the current evaluator.
# The verifier accepts only the exposed development claim and runs offline.
mix run --no-start docs/qualification/2026-12-15-local-learning/verify.exs
# Check the completed review against the original registration and cutoff.
# This uses only the anonymous records and never collects new feedback.
mix run --no-start docs/qualification/2026-12-15-feedback-cohort/verify.exs
mix run scripts/qualify_learning_study.exs --research --stage mechanism --plan-only \
  --output "$output/registration"
