#!/usr/bin/env bash
# External PostgreSQL in charts/axera: the pods wait for this chart's newest migrations before they start, at most
# 5 minutes (1 when the database can't be reached), and a migrate Job runs only this chart's SQL. The scripts of the
# rendered containers run here against a psql, a clock and a sleep of this test, so what they do is checked.
#
#   tests/external-db-wait.sh
#
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster and no database is
# contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera"
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-external-db-wait.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

newest() { grep -oE "'[0-9]{14}_[A-Za-z0-9_]+'" "$CHART/sql/$1-init.sql" | tr -d "'" | sort | tail -1; }
APP=$(newest app); RADAR=$(newest radar)

EXTERNAL=(--set postgres.external=true --set-string postgres.appDbConnString=Host=x --set-string postgres.radarConnString=Host=x)
render() { helm template x "$CHART" --set expose.frontend.host=axera.example.test --set allowDropMonitor.enabled=true "$@"; }

# container <render> <kind> <name prefix> <initContainers|containers> <container>: that container.
container() {
  yq -o=json "select(.kind == \"$2\" and (.metadata.name | test(\"^$3\"))) | .spec.template.spec.$4[] | select(.name == \"$5\")" "$1"
}
script() { container "$@" | yq -p=json '.command[2]'; }

# The fakes. psql writes down where it was sent and answers with line N of "answers" at its Nth call (the last line
# from then on): the exit status, a space, the text. A sleep moves the clock, and "next.sql" into place: the kubelet
# that updates a mounted ConfigMap.
mkdir "$WORK/bin"
cat > "$WORK/bin/psql" <<'FAKE'
#!/bin/sh
echo "$PGHOST $PGPORT $PGDATABASE $PGUSER $PGPASSWORD ${PGSSLMODE:-} $*" >> "$FAKE_DIR/calls"
n=$(grep -c . "$FAKE_DIR/calls")
line=$(sed -n "${n}p" "$FAKE_DIR/answers"); [ -n "$line" ] || line=$(tail -1 "$FAKE_DIR/answers")
rc=${line%% *}; text=${line#* }
if [ "$rc" = 0 ]; then echo "$text"; else echo "$text" >&2; fi
exit "$rc"
FAKE
# A psql that ends with 124 is one that never came back: its time limit has passed then.
cat > "$WORK/bin/timeout" <<'FAKE'
#!/bin/sh
limit=$1; shift
echo "$limit" >> "$FAKE_DIR/limits"
"$@"; rc=$?
if [ "$rc" = 124 ]; then echo $(( $(cat "$FAKE_DIR/clock") + limit )) > "$FAKE_DIR/clock"; fi
exit "$rc"
FAKE
printf '#!/bin/sh\ncat "$FAKE_DIR/clock"\n' > "$WORK/bin/date"
cat > "$WORK/bin/sleep" <<'FAKE'
#!/bin/sh
echo $(( $(cat "$FAKE_DIR/clock") + $1 )) > "$FAKE_DIR/clock"
if [ -f "$FAKE_DIR/next.sql" ]; then mv "$FAKE_DIR/next.sql" "$FAKE_DIR/init.sql"; fi
FAKE
chmod +x "$WORK/bin/"*

# run <script> <answers...>: OUT, RC, CALLS (lines) and SLEPT (seconds). init.sql / next.sql come from $WORK/sql.
run() {
  local text=$1 dir="$WORK/run"; shift
  rm -rf "$dir"; mkdir "$dir"; echo 0 > "$dir/clock"; : > "$dir/calls"; printf '%s\n' "$@" > "$dir/answers"
  for f in "$WORK"/sql/*.sql; do [ -f "$f" ] && cp "$f" "$dir/"; done
  RC=0
  OUT=$(env -i PATH="$WORK/bin:$PATH" FAKE_DIR="$dir" PGPASSWORD=fallback PGUSER=fallback PGDATABASE=fallback \
    APP_DB_NAME=fallback RADAR_DB_NAME=fallback PG_CONNSTR="$APP_CONNSTR" APP_DB_CONNSTR="$APP_CONNSTR" \
    RADAR_DB_CONNSTR='Server=radar-db;Database=radar;User Id=axera2;Password=pass2' \
    sh -c "${text//\/sql\/init.sql/$dir/init.sql}" 2>&1) || RC=$?
  CALLS=$(cat "$dir/calls"); COUNT=$(grep -c . "$dir/calls" || true); SLEPT=$(cat "$dir/clock")
  LIMITS=$(cat "$dir/limits" 2> /dev/null || true)
}
expect() { # <label> <exit> <psql calls> <seconds slept> [<text in the output>]
  if [ "$RC" = "$2" ] && [ "$COUNT" = "$3" ] && [ "$SLEPT" = "$4" ] && [[ "$OUT" == *"${5:-}"* ]]; then ok "$1"
  else bad "$1: exit $RC, $COUNT psql runs, $SLEPT s; want $2, $3, $4 and [${5:-}]"; printf '%s\n' "$OUT" | tail -5; fi
}

APP_CONNSTR='Host=app-db;Port=6432;Database=app;Username=axera;Password=p*a ss=1;SSL Mode=Require'
NOT_THERE='1 ERROR:  relation "__EFMigrationsHistory" does not exist'
REFUSED='psql: error: connection to server at "app-db", port 6432 failed: Connection refused'
mkdir "$WORK/sql"
render "${EXTERNAL[@]}" > "$WORK/external.yaml"

for d in api allowdropmonitor networkpolicywatcher; do
  run "$(script "$WORK/external.yaml" Deployment "$d\$" initContainers wait-for-db-migrations)" "$NOT_THERE" '0 ' '0 1'
  expect "$d waits until the Job has applied the newest migration" 0 3 10 "DB schema ready ($APP)"
  case "$CALLS" in "app-db 6432 app axera p*a ss=1 require "*"'$APP'"*) ok "$d asks the connection string's database" ;; *) bad "$d: psql was sent to: $CALLS" ;; esac
done
RADAR_WAIT=$(script "$WORK/external.yaml" Deployment 'radar$' initContainers wait-for-db-migrations)
run "$RADAR_WAIT" "$NOT_THERE" '0 1' '0 ' '0 1'
expect "radar waits for both databases" 0 4 10 "DB schema ready ($RADAR)"
case "$(tail -1 <<< "$CALLS")" in "radar-db  radar axera2 pass2 "*"'$RADAR'"*) ok "radar asks its own database last" ;; *) bad "radar: $CALLS" ;; esac

API_WAIT=$(script "$WORK/external.yaml" Deployment 'api$' initContainers wait-for-db-migrations)
run "$API_WAIT" '0 '
expect "a migration that never comes: the pod starts after 5 minutes" 0 61 300 "starting anyway"
run "$RADAR_WAIT" '0 '
expect "radar's two databases share the 5 minutes" 0 62 300 "starting anyway"
run "$API_WAIT" "2 $REFUSED"
expect "a database that can't be reached: the pod starts after 1 minute and says why" 0 13 60 "$REFUSED"
# A server that takes the connection and never answers: the limit is on each question, not only between two.
run "$API_WAIT" '124 '
expect "a question that is never answered: the pod starts after 5 minutes and that question's 20 s" 0 13 320 "starting anyway"
if [ "$(sort -u <<< "$LIMITS")" = 20 ] && [ "$(grep -c . <<< "$LIMITS")" = 13 ]; then ok "each question has 20 s"; else bad "the questions' limits: $LIMITS"; fi
case "$CALLS" in *"-c SET LOCAL statement_timeout = 10000 -c SELECT 1 "*) ok "the server gives up by itself too" ;; *) bad "no statement_timeout: $CALLS" ;; esac
run "$RADAR_WAIT" '0 1' '124 '
expect "radar's second database never answers: the same end" 0 14 320 "starting anyway"

good=$APP_CONNSTR; APP_CONNSTR='Host=app-db;Database=app;SslMode=Wrong'
run "$API_WAIT" '0 1'
expect "an SslMode that isn't one doesn't hold the pod" 0 0 0 "is not one of"

# The pods' wait and the Job reach the database Axera itself runs on, however its connection string is written.
APP_JOB=$(script "$WORK/external.yaml" Job 'axera-db-migrate-' containers migrate)
echo "INSERT INTO x VALUES ('$APP', '10.0.0');" > "$WORK/sql/init.sql"
while IFS='|' read -r conn want; do
  APP_CONNSTR=$conn
  for who in API_WAIT APP_JOB; do
    run "${!who}" '0 1'
    if [ "$RC" = 0 ] && [[ "$CALLS" == "$want "* ]]; then ok "$who: $conn"; else bad "$who: [$conn] went to [$CALLS], want [$want]"; fi
  done
done <<'STRINGS'
host=db.test;port=6432;database=real;username=axera;password=pass|db.test 6432 real axera pass
Server = db.test ; Port = 6432 ; Database = real ; User Id = axera ; Password = pass|db.test 6432 real axera pass
HOST=db.test;PORT=6432;DB=real;UID=axera;PWD=pass;SSL Mode=VerifyFull|db.test 6432 real axera pass verify-full
Host='db.test';Port=6432;Database="real";Username=axera;Password='pass'|db.test 6432 real axera pass
Host=db.test;Port=6432;Username=axera;Password=pass|db.test 6432 axera axera pass
STRINGS
rm "$WORK/sql/init.sql"
APP_CONNSTR=$good

# A Job that is done never runs again: another database must be another Job, a rotated password the same one.
job_names() { # <app connection string>
  render --set postgres.external=true --set-string "postgres.appDbConnString=${1//;/\\;}" --set-string 'postgres.radarConnString=Host=r\;Database=radar' > "$WORK/target.yaml"
  if grep -q 'db\.test\|Password=p' <(yq 'select(.kind == "Job")' "$WORK/target.yaml"); then bad "a migrate Job shows where the database is, or its password"; fi
  yq 'select(.kind == "Job" and .metadata.labels.app == "db-migrate") | .metadata.name' "$WORK/target.yaml" | grep -v '^---$' | sort | paste -sd ' ' -
}
first=$(job_names 'Host=db.test;Port=5432;Database=app;Username=axera;Password=p1')
if [ "$(wc -w <<< "$first" | tr -d ' ')" = 2 ]; then ok "two migrate Jobs: $first"; else bad "migrate Jobs: $first"; fi
if [ "$(job_names 'Host=db.test;Port=5432;Database=app;Username=axera;Password=p2')" = "$first" ]; then ok "a rotated password: the same Jobs"; else bad "a rotated password renamed a Job"; fi
if [ "$(job_names 'Host=db.test;Port=5432;Database=app;Username=axera2;Password=p1')" = "$first" ]; then ok "another user of the same database: the same Jobs"; else bad "another user of the same database renamed a Job"; fi
# Without a database the user's name is the database's.
unnamed=$(job_names 'Host=db.test;Port=5432;User Id=axera;Database= ;Password=p1')
if [ "$(job_names 'Host=db.test;Port=5432;User Id=axera;Database= ;Password=p2')" = "$unnamed" ]; then ok "no database named, a rotated password: the same Jobs"; else bad "no database named: a rotated password renamed a Job"; fi
if [ "$(job_names 'Host=db.test;Port=5432;User Id=axera2;Database= ;Password=p1')" != "$unnamed" ]; then ok "no database named, another user: a Job of its own"; else bad "no database named: another user's database would keep its schema"; fi
for other in 'Host=db2.test;Port=5432;Database=app' 'Host=db.test;Port=6432;Database=app' 'Host=db.test;Port=5432;Database=app2'; do
  now=$(job_names "$other;Username=axera;Password=p1")
  if [ "${now% *}" != "${first% *}" ] && [ "${now#* }" = "${first#* }" ]; then ok "$other: its own app Job, the same radar Job"; else bad "$other: [$now], before [$first]"; fi
done

render "${EXTERNAL[@]}" --set postgres.runMigrations=false > "$WORK/by-hand.yaml"
if grep -q 'name: wait-for-db-migrations' "$WORK/by-hand.yaml"; then bad "runMigrations=false: a pod waits for migrations no Job applies"; else ok "runMigrations=false: nothing waits"; fi

render "${EXTERNAL[@]}" --set postgres.caSecret=db-ca > "$WORK/ca.yaml"
for d in api allowdropmonitor networkpolicywatcher radar; do
  c=$(container "$WORK/ca.yaml" Deployment "$d\$" initContainers wait-for-db-migrations)
  if [[ "$c" == *'"/etc/axera/pg-ca/ca.crt"'* && "$c" == *'"mountPath": "/etc/axera/pg-ca"'* ]]; then ok "$d's wait trusts postgres.caSecret"; else bad "$d's wait has no postgres.caSecret"; fi
done
render "${EXTERNAL[@]}" --set secrets.source=Files --set secrets.files.directory=/var/run/secrets/axera > "$WORK/files.yaml"
files=$(script "$WORK/files.yaml" Deployment 'radar$' initContainers wait-for-db-migrations)
for key in PGPASSWORD PGUSER APP_DB_CONNSTR APP_DB_NAME RADAR_DB_CONNSTR RADAR_DB_NAME; do
  if [[ "$files" == *"$key=\"\$(cat /var/run/secrets/axera/"* ]]; then ok "secrets.source=Files: $key is read from its file"; else bad "secrets.source=Files: $key isn't read from its file"; fi
done

# The migrate Jobs: only this chart's SQL, inside and outside the cluster.
render > "$WORK/internal.yaml"
for shape in internal external; do
  for target in axera radar; do
    want=$APP; [ "$target" = radar ] && want=$RADAR
    job=$(script "$WORK/$shape.yaml" Job "$target-db-migrate-" containers migrate)
    old="INSERT INTO x VALUES ('20200101000000_Older', '10.0.0');"
    current="$old
INSERT INTO x VALUES ('$want', '10.0.0');"
    rm -f "$WORK"/sql/*.sql; echo "$old" > "$WORK/sql/init.sql"
    run "$job" '0 '
    expect "$shape $target Job, the last version's SQL: fails without running it" 1 0 180 "ERROR: "
    echo "$current" > "$WORK/sql/next.sql"
    run "$job" '0 '
    expect "$shape $target Job, SQL that arrives: runs it once" 0 1 10 "done."
    rm "$WORK/sql/next.sql"; echo "$current" > "$WORK/sql/init.sql"
    run "$job" '0 '
    expect "$shape $target Job, this version's SQL: runs at once" 0 1 0 "done."
    run "$job" '3 psql:init.sql:9: ERROR:  x'
    expect "$shape $target Job, a psql error is the Job's" 3 1 0
    policy=$(container "$WORK/$shape.yaml" Job "$target-db-migrate-" containers migrate | yq -p=json '.terminationMessagePolicy')
    if [ "$policy" = FallbackToLogsOnError ]; then ok "$shape $target Job leaves its error as the pod's message"; else bad "$shape $target Job: terminationMessagePolicy $policy"; fi
  done
done
exit "$fail"
