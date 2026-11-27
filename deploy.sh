#!/usr/bin/env bash
set -euo pipefail

run() {
    set -euo pipefail
    local team=$1 prefix=$2 gpfdist_host=$3
    local source=/srv/gpfdist/taxi_small.csv
    local staged header source_rows csv_bytes cleanup

    staged=$(mktemp --suffix=.csv "/srv/gpfdist/$team/${prefix}_XXXXXXXX")
    printf -v cleanup 'rm -f -- %q' "$staged"
    trap "$cleanup" EXIT
    cp -- "$source" "$staged"
    chmod 0644 "$staged"

    IFS= read -r header < "$staged"
    header=${header%$'\r'}
    header=${header#$'\xef\xbb\xbf'}
    if [[ $header != pickup_day,pickup_zone_id,passenger_count,trip_distance,amount_cents,vendor_id,pickup_at,dropoff_at ]]; then
        printf 'Unexpected CSV header: %s\n' "$header" >&2
        return 1
    fi

    source_rows=$(awk 'END { print NR - 1 }' "$staged")
    csv_bytes=$(wc -c < "$staged")
    csv_bytes=${csv_bytes//[[:space:]]/}

    local -a connection=(-U "$team" -d idp)
    if ! command -v psql >/dev/null ||
        ! psql -X -w "${connection[@]}" -Atqc 'SELECT 1' >/dev/null 2>&1; then
        set +u
        source /usr/cloudberry-db/cloudberry-env.sh
        set -u
        connection+=(-h team-05-nn)
    fi

    psql -X -w "${connection[@]}" -v ON_ERROR_STOP=1 -P pager=off \
        -v team="$team" -v ext="${prefix}_ext" -v taxi="${prefix}_taxi" \
        -v daily="${prefix}_daily" -v source_rows="$source_rows" \
        -v csv_bytes="$csv_bytes" -v gpfdist_uri="gpfdist://$gpfdist_host:8081/$team/${staged##*/}" \
        -f -

    rm -- "$staged"
    [[ ! -e $staged ]]
    trap - EXIT
    printf 'csv_removed=true\n'
}

print_remote=false
if [[ ${1:-} == --print-remote ]]; then
    print_remote=true
    shift
fi

team=${1:-team28}
prefix=${2:-$team}
gpfdist_host=${GPFDIST_HOST:-team-05-en}

if [[ ! $team =~ ^team[0-9]+[a-z]?$ ||
      ! $prefix =~ ^${team}(_[a-z0-9_]+)?$ || ${#prefix} -gt 57 ||
      ! $gpfdist_host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]; then
    printf 'Invalid team, table prefix or GPFDIST_HOST\n' >&2
    exit 2
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ -r $script_dir/load.sql ]]
remote_script() {
    printf "bash <<'DEPLOY_SCRIPT'\n"
    declare -f run
    printf "run '%s' '%s' '%s' <<'LOAD_SQL'\n" "$team" "$prefix" "$gpfdist_host"
    cat -- "$script_dir/load.sql"
    printf 'LOAD_SQL\nDEPLOY_SCRIPT\n'
}

if "$print_remote"; then
    remote_script
else
    remote_script | ssh -T "$team@171.22.73.82" bash -s
fi
