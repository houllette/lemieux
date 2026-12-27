#!/bin/sh
# Run the checks CI runs for example projects, against this checkout.
#
#     scripts/check_example.sh NAME...        (e.g. verifier review security)
#
# External projects run at a reviewed commit. The test-only override
# exercises this checkout. Only a verified build ever gets installed.
#
# The checks run in MIX_ENV=test, as they do in CI. `mix cmd` does not hand
# an alias's preferred environment to its children, so under `mix
# precommit.full` the `check` aliases (which end in `test`) used to start in
# :dev and stop with "mix test is running in the dev environment", a failure
# CI never showed because its workflows export MIX_ENV=test. One environment
# also compiles each example's dependencies once instead of twice.
set -eu
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)

if [ "$#" -eq 0 ]; then
  echo "usage: scripts/check_example.sh NAME..." >&2
  exit 2
fi

for name in "$@"; do
  (
    source_dir=""
    scratch=""
    temporary_nifs=""
    lock_backup=""
    had_lock=false
    repo=""
    case "$name" in
      systemone_compaction)
        repo=lemieux_systemone_compaction
        revision=fc74edadb4d11d98cc8a9bc0aa234cec7a52f620
        ;;
      relations_memory)
        repo=lemieux_relations_memory
        revision=2acd27f42419a762a6bf13636d5aceb350a0fd73
        ;;
      hello)
        repo=lemieux_word_count
        revision=95f4824ad97708ae5416ea638f1fe91703b67ab8
        ;;
    esac

    # shellcheck disable=SC2317,SC2329
    cleanup() {
      if [ -n "$lock_backup" ]; then
        if [ "$had_lock" = true ] && [ -f "$lock_backup" ]; then
          cp "$lock_backup" mix.lock
        elif [ "$had_lock" != true ]; then
          rm -f mix.lock
        fi
        rm -f "$lock_backup"
        lock_backup=""
      fi
      if [ -n "$scratch" ]; then rm -rf "$scratch"; scratch=""; fi
      if [ -n "$temporary_nifs" ]; then rm -rf "$temporary_nifs"; temporary_nifs=""; fi
      if [ -n "$source_dir" ]; then rm -rf "$source_dir"; source_dir=""; fi
    }
    trap cleanup EXIT HUP INT TERM

    if [ -n "$repo" ]; then
      source_dir=$(mktemp -d "${TMPDIR:-/tmp}/lemieux-${repo}.XXXXXXXX")
      echo "==> $repo ($revision)"
      git -C "$source_dir" init -q
      git -C "$source_dir" fetch --no-tags --depth=1 -q "https://github.com/houllette/$repo.git" "$revision"
      git -C "$source_dir" checkout --detach -q "$revision"
      cd "$source_dir"
      # The source checkout must be fresh, including its lock and any
      # package it produces. Give only Mix's reusable inputs stable paths.
      if [ -n "${LEMIEUX_EXAMPLE_CACHE:-}" ]; then
        # Match Mix's physical paths for relative priv/ links on macOS.
        mkdir -p "$LEMIEUX_EXAMPLE_CACHE"
        cache_root=$(CDPATH='' cd "$LEMIEUX_EXAMPLE_CACHE" && pwd -P)
        export MIX_DEPS_PATH="$cache_root/deps" MIX_BUILD_ROOT="$cache_root/_build"
      fi
    else
      if [ ! -f "$root/examples/extensions/$name/mix.exs" ]; then
        echo "no example project named $name" >&2
        exit 2
      fi
      echo "==> examples/extensions/$name"
      cd "$root/examples/extensions/$name"
    fi
    export LEMIEUX_EXTENSION_BASE="$root" LMX_CONFIG=none MIX_ENV=test

    # `deps.get` against this checkout writes a mix.lock that pins a local
    # path. On the way out the example's own lock is put back, or the new one
    # removed, so a local run never leaves a lock that must not be committed.
    lock_backup=$(mktemp "${TMPDIR:-/tmp}/lemieux-lock.XXXXXXXX")
    had_lock=false
    if [ -f mix.lock ]; then
      cp mix.lock "$lock_backup"
      had_lock=true
    fi
    mix deps.get

    # GitHub release headers can exceed httpc's fixed download limit. Curl
    # fills this job-owned cache with the exact package checksum; Rustler
    # still verifies that checksum itself before extracting/loading the NIF.
    if [ "${CI:-}" = "true" ]; then
      # Match the directory restored by .github/actions/setup. Only
      # remove a private fallback that this process created itself.
      if [ -n "${RUNNER_TEMP:-}" ]; then
        nif_cache="$RUNNER_TEMP/lemieux-terminal-nifs"
      else
        temporary_nifs=$(mktemp -d "${TMPDIR:-/tmp}/lemieux-nifs.XXXXXXXX")
        nif_cache="$temporary_nifs"
      fi
      elixir "$root/scripts/cache_terminal_nif.exs" "${MIX_DEPS_PATH:-deps}/ex_ratatui" "$nif_cache"
      export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$nif_cache"
    fi

    case $name in
      relations_memory)
        mix format --check-formatted
        mix compile --force --warnings-as-errors
        mix test --warnings-as-errors
        mix run "$root/examples/agents/standing/relationship_report.exs"
        ;;
      computer_use)
        mix check
        ;;
      systemone_compaction)
        # The fixture warms one model before timing its loopback endpoint.
        # With llm_db 2026.12.3 that lookup leaves the full catalog lazy.
        # ReqLLM rebuilds it for each local alias and can spend the entire
        # 750 ms deadline before connecting. Load it once in the test VM.
        # Mix runs compile only once, so keep the alias's warnings gate.
        mix 'do' compile --force --warnings-as-errors + run -e '{:ok, _} = LLMDB.load()' + check
        ;;
      # The tutorial also proves the documented bundle build still works,
      # including package metadata and a clean, offline load in the host.
      hello)
        mix format --check-formatted
        mix test --warnings-as-errors
        scratch=$(mktemp -d "${TMPDIR:-/tmp}/lemieux-hello.XXXXXXXX")
        mix lmx.extension.build --package --lemieux '~> 1.4'
        MIX_ENV=prod mix hex.build
        export LMX_CONFIG="$scratch/config.json" LMX_EXTENSIONS_DIR="$scratch/extensions"
        echo '{"version":1}' >"$LMX_CONFIG"
        archive="$PWD/lemieux_word_count-0.1.0.tar"
        # Load in a different VM and project. The example itself has no
        # registry client, and its own modules would already be on the path.
        (
          cd "$root"
          # This is a separate consumer with its own dependency graph.
          if [ -n "${LEMIEUX_EXAMPLE_CACHE:-}" ]; then
            unset MIX_DEPS_PATH MIX_BUILD_ROOT
          fi
          if [ "${CI:-}" = true ]; then
            mix deps.get --check-locked
            elixir scripts/cache_terminal_nif.exs deps/ex_ratatui "$nif_cache"
          fi
          mix lmx extension add lemieux_word_count@0.1.0 --archive "$archive" --yes
          mix lmx extension doctor
          mix lmx explain --no-project-mcp --no-delegate >"$scratch/explain.json"
          grep -q 'word_count' "$scratch/explain.json"
        )
        ;;
      *)
        if [ -f .formatter.exs ]; then mix format --check-formatted; fi
        # Force recompilation of the example app itself (not cached deps) so
        # Elixir's incremental type checker cannot read a stale struct signature
        # from a restored CI `_build` after `lemieux` adds or updates a field.
        mix compile --force --warnings-as-errors
        if [ -d test ]; then mix test --warnings-as-errors; fi
        ;;
    esac
  )
done
