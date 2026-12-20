# sourced by deploy-local.sh and gitops.sh. passwords are generated once per
# checkout into .cache (gitignored) and never go near git
secrets=.cache/local-secrets.env
if [ ! -f "$secrets" ]; then
  mkdir -p .cache
  gen() { head -c 18 /dev/urandom | base64 | tr -d '/+=' ; }
  {
    echo "PG_ADMIN=$(gen)"; echo "PG_CONVEYOR=$(gen)"; echo "PG_LEDGER=$(gen)"; echo "LEDGER_ADMIN_TOKEN=$(gen)"
  } > "$secrets"
  chmod 600 "$secrets"
fi
# shellcheck disable=SC1090
. "$secrets"
