#!/usr/bin/env bash
# Rotates the secrets of an ae stack ON THE SERVER: the jwt signing secret and
# the passwords of the database roles postgres, authenticator and fdw_user.
# Run it in the directory that holds docker-compose.yml and .env (on the
# servers: /root/ae):
#
#   ./rotate-secrets.sh
#
# Afterwards
#  - every user has to log in again (tokens signed with the old secret are
#    rejected),
#  - anything that connected with one of the old passwords stops working until
#    it gets the new one (they are in .env, never printed),
#  - postgREST is recreated and connects as authenticator; the api is
#    unavailable for a few seconds.
#
# A backup of the old .env is kept next to it (mode 600); delete it once
# everything works.
set -euo pipefail
cd "$(dirname "$0")"

ENV_FILE=.env
[ -f "$ENV_FILE" ] || { echo "no $ENV_FILE next to this script" >&2; exit 1; }
umask 077
backup="${ENV_FILE}.bak-$(date +%Y%m%d-%H%M%S)"
cp -p "$ENV_FILE" "$backup"
chmod 600 "$backup"
echo "old values kept in $backup"

# hex is url-safe: nothing to escape in .env or in the connection string
jwt=$(openssl rand -hex 48) # 96 chars; postgREST wants at least 32
pg=$(openssl rand -hex 24)
auth=$(openssl rand -hex 24)
fdw=$(openssl rand -hex 24)

set_var() { # set_var KEY VALUE FILE
  local key=$1 value=$2 file=$3
  if grep -q "^${key}=" "$file"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$file"
  else
    printf '%s=%s\n' "$key" "$value" >> "$file"
  fi
}

set_var JWT_SECRET "$jwt" "$ENV_FILE"
set_var POSTGRES_PASSWORD "$pg" "$ENV_FILE"
set_var AUTHENTICATOR_PASSWORD "$auth" "$ENV_FILE"
set_var FDW_USER_PASSWORD "$fdw" "$ENV_FILE"
# keep host, port and database of the existing connection string
old_url=$(grep -E '^DATABASE_URL=' "$ENV_FILE" | cut -d= -f2-)
set_var DATABASE_URL "$(sed -E "s#^([a-z]+://)[^@]+@#\1authenticator:${auth}@#" <<< "$old_url")" "$ENV_FILE"
chmod 600 "$ENV_FILE"

# the values travel on stdin, never on a command line
printf "ALTER DATABASE ae SET app.jwt_secret TO '%s';\nALTER ROLE postgres WITH PASSWORD '%s';\nALTER ROLE authenticator WITH PASSWORD '%s';\nALTER ROLE fdw_user WITH PASSWORD '%s';\n" \
  "$jwt" "$pg" "$auth" "$fdw" | docker exec -i ae_db psql -U postgres -d ae -X -q -v ON_ERROR_STOP=1
unset jwt pg auth auth_url old_url fdw
echo "database roles and app.jwt_secret updated"

docker compose up -d --force-recreate postgrest >/dev/null
echo "postgrest recreated, waiting for the api..."
# the dev stack has no caddy:   API_URL=http://localhost:8093 ./rotate-secrets.sh
host=$(awk '/^[A-Za-z0-9.-]+ \{/ { print $1; exit }' caddy/Caddyfile 2>/dev/null || true)
api=${API_URL:-https://${host}/postgrest}
code=000
for _ in $(seq 1 30); do
  sleep 2
  code=$(curl -s -o /dev/null -w '%{http_code}' "$api/taxonomy?select=id&limit=1" || true)
  [ "$code" = "200" ] && break
done
if [ "$code" = "200" ]; then
  echo "api answers on $api"
else
  echo "WARNING: $api answered ${code}; check: docker logs --tail 50 ae_postgrest" >&2
  echo "the old .env is in $backup; note that the database passwords have already changed" >&2
  exit 1
fi
