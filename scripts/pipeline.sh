#!/usr/bin/env bash
# =============================================================================
# pipeline.sh — single entry point for local development and CI
#
#   ./scripts/pipeline.sh up                     start Postgres (docker compose)
#   ./scripts/pipeline.sh deploy                 apply migrations/routines/seeds
#   ./scripts/pipeline.sh extract 2024-01 ...    download + land months as CSV
#   ./scripts/pipeline.sh load-reference [csv]   refresh zones (SCD2)
#   ./scripts/pipeline.sh load <csv> [--force]   load one landed file
#   ./scripts/pipeline.sh load-all [--force]     load every landed file in order
#   ./scripts/pipeline.sh run 2024-01 2024-02    up+deploy+extract+reference+load
#   ./scripts/pipeline.sh test                   run SQL test suite
#   ./scripts/pipeline.sh ci                     hermetic run on committed fixtures
#   ./scripts/pipeline.sh status                 run history
#   ./scripts/pipeline.sh query <file.sql>       run any SQL file (e.g. analytics)
#   ./scripts/pipeline.sh docs                   regenerate docs/DATA_DICTIONARY.md
#   ./scripts/pipeline.sh psql                   interactive shell
#   ./scripts/pipeline.sh down | nuke            stop | stop and drop volume
#
# psql runs *inside* the container; the repo is mounted at /workspace, so no
# local Postgres client is needed. Works on Linux, macOS and Git Bash/Windows.
# =============================================================================
set -Eeuo pipefail

# Git Bash on Windows rewrites args that look like POSIX paths (/workspace/...)
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ -f .env ]]; then set -a; . ./.env; set +a; fi
POSTGRES_USER="${POSTGRES_USER:-tlc_admin}"
POSTGRES_DB="${POSTGRES_DB:-tlc_dw}"
CONTAINER_ROOT=/workspace
FIXTURES=tests/fixtures

log() { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

python_bin() {
    local p
    for p in "${PYTHON:-}" python3 python; do
        [[ -n "$p" ]] && "$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null && { echo "$p"; return; }
    done
    die "python >= 3.10 not found (set PYTHON=...)"
}

psql_c() {   # psql in the container, non-interactive, stop on first error
    docker compose exec -T db psql -X -q -v ON_ERROR_STOP=1 \
        -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"
}

container_path() {   # host path (inside repo) -> /workspace/...
    local abs
    abs="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
    [[ "$abs" == "$ROOT"/* ]] || die "$1 is outside the repository (not mounted in the container)"
    printf '%s/%s' "$CONTAINER_ROOT" "${abs#"$ROOT"/}"
}

manifest_get() {   # manifest_get <file> <key>
    local v
    v="$(sed -n "s/^$2=//p" "$1" | tr -d '\r')"
    [[ -n "$v" ]] || die "$1: key '$2' missing"
    printf '%s' "$v"
}

# ----------------------------------------------------------------- commands
cmd_up() {
    log "starting postgres"
    docker compose up -d --wait db
}

cmd_deploy() {
    log "deploying database objects"
    psql_c -f "$CONTAINER_ROOT/sql/deploy.sql"
}

cmd_extract() {
    (($#)) || die "usage: extract YYYY-MM [YYYY-MM ...]"
    log "extracting ${*}"
    "$(python_bin)" ingestion/extract_tlc.py --months "$@"
}

cmd_load_reference() {
    local csv="${1:-data/reference/taxi_zone_lookup.csv}"
    [[ -f "$csv" ]] || die "$csv not found (run extract first)"
    log "loading reference zones from $csv"
    psql_c -f "$CONTAINER_ROOT/sql/pipeline/load_reference.sql" \
           -v zones_csv="$(container_path "$csv")" ${EFFECTIVE_TS:+-v effective_ts="$EFFECTIVE_TS"}
}

cmd_load() {
    local csv="${1:-}" force=false
    [[ -n "$csv" ]] || die "usage: load <file.csv> [--force]"
    [[ "${2:-}" == "--force" ]] && force=true
    [[ -f "$csv" ]] || die "$csv not found"
    local manifest="${csv%.csv}.manifest"
    [[ -f "$manifest" ]] || die "manifest $manifest not found"

    log "loading $(basename "$csv") (force=$force)"
    psql_c -f "$CONTAINER_ROOT/sql/pipeline/load_batch.sql" \
        -v csv_path="$(container_path "$csv")" \
        -v file_name="$(manifest_get "$manifest" file_name)" \
        -v file_sha256="$(manifest_get "$manifest" file_sha256)" \
        -v service_month="$(manifest_get "$manifest" service_month)" \
        -v expected_rows="$(manifest_get "$manifest" expected_rows)" \
        -v force="$force"
}

cmd_load_all() {
    local f found=0
    for f in data/landing/*.csv; do
        [[ -e "$f" ]] || continue
        found=1
        cmd_load "$f" "${1:-}"
    done
    ((found)) || die "nothing in data/landing (run extract first)"
}

cmd_test() {
    log "running SQL test suite"
    psql_c -f "$CONTAINER_ROOT/tests/run_tests.sql"
}

cmd_query() {
    [[ -f "${1:-}" ]] || die "usage: query <file.sql>"
    psql_c -P pager=off -f "$(container_path "$1")"
}

cmd_docs() {
    log "regenerating docs/DATA_DICTIONARY.md from catalog comments"
    psql_c -f "$CONTAINER_ROOT/sql/tools/generate_data_dictionary.sql" | tr -d '\r' > docs/DATA_DICTIONARY.md
}

cmd_status() {
    psql_c -P footer=off -c "SELECT * FROM meta.v_run_summary ORDER BY run_id DESC LIMIT 20;"
}

cmd_run() {
    (($#)) || die "usage: run YYYY-MM [YYYY-MM ...]"
    cmd_up
    cmd_deploy
    cmd_extract "$@"
    cmd_load_reference
    local m
    for m in "$@"; do cmd_load "data/landing/green_tripdata_${m}.csv"; done
    cmd_status
}

cmd_ci() {
    # Hermetic: committed real-data samples only, no network.
    cmd_up
    cmd_deploy
    cmd_deploy                                   # deploy must be re-runnable
    cmd_load_reference "$FIXTURES/taxi_zone_lookup.csv"
    cmd_load "$FIXTURES/green_tripdata_2024-01.csv"
    cmd_load "$FIXTURES/green_tripdata_2024-02.csv"
    cmd_load "$FIXTURES/green_tripdata_2024-01.csv"           # same checksum -> SKIPPED
    cmd_load "$FIXTURES/green_tripdata_2024-01.csv" --force   # forced -> no-op MERGE
    cmd_load "$FIXTURES/republished/green_tripdata_2024-01.csv" # new version -> supersede
    log "loading a file the DQ gate must reject (an error below is expected)"
    if cmd_load "$FIXTURES/failing/green_tripdata_2024-03.csv"; then
        die "DQ gate did not reject failing/green_tripdata_2024-03.csv"
    fi
    cmd_test
    cmd_status
}

cmd_psql() { docker compose exec db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"; }
cmd_down() { docker compose down; }
cmd_nuke() { docker compose down -v; }

main() {
    local cmd="${1:-}"; shift || true
    case "$cmd" in
        up|deploy|extract|test|status|query|docs|run|ci|psql|down|nuke|load) "cmd_$cmd" "$@" ;;
        load-reference) cmd_load_reference "$@" ;;
        load-all)       cmd_load_all "$@" ;;
        *) sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 64 ;;
    esac
}

main "$@"
