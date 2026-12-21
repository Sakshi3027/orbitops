# sourced by deploy-local.sh and gitops.sh. passwords are generated once per
# checkout into .cache (gitignored) and never go near git. keys missing from
# an older file get added, existing ones are never rotated
secrets=.cache/local-secrets.env
mkdir -p .cache
touch "$secrets"
chmod 600 "$secrets"
gen() { head -c 18 /dev/urandom | base64 | tr -d '/+=' ; }
for key in PG_ADMIN PG_CONVEYOR PG_LEDGER PG_REPLICATOR LEDGER_ADMIN_TOKEN \
           STG_PG_ADMIN STG_PG_CONVEYOR STG_PG_LEDGER STG_LEDGER_ADMIN_TOKEN; do
  grep -q "^$key=" "$secrets" || echo "$key=$(gen)" >> "$secrets"
done
# shellcheck disable=SC1090
. "$secrets"
