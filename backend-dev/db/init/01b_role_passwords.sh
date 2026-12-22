#!/bin/bash
set -e

# Sets the database role passwords from the environment (see
# 01_db_users_roles.sql for why they are not in the sql file). A role whose
# variable is empty in .env keeps no password and cannot log in with one.
# Values must be url-safe, e.g. `openssl rand -hex 24`.

set_pw() { # set_pw ROLE VARIABLE
  local role=$1 var=$2 value="${!2:-}"
  if [ -z "$value" ]; then
    echo "  ${role}: ${var} is not set, the role gets no password"
    return
  fi
  case "${value}" in
    *[!A-Za-z0-9._~-]*) echo "  ${role}: ${var} contains characters that are not url-safe" >&2; exit 1;;
  esac
  printf "ALTER ROLE %s WITH PASSWORD '%s';\n" "${role}" "${value}" | psql --username "${POSTGRES_USER}" --dbname=ae -X -q
  echo "  ${role}: password set"
}

echo "setting database role passwords from the environment"
set_pw postgres POSTGRES_PASSWORD
set_pw authenticator AUTHENTICATOR_PASSWORD
set_pw fdw_user FDW_USER_PASSWORD
