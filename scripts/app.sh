#!/usr/bin/env bash
# Per-app bucket and credentials, so apps never get the root key.
#
#   scripts/app.sh add <name> [reset]   bucket + policy + user, prints env vars
#   scripts/app.sh rm <name>            remove user + policy (bucket is kept)
#
# Runs the engine's own CLI inside the container, where the alias "local" is
# preconfigured with root credentials (MC_HOST_local / RC_HOST_local).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

action="${1:-}"
name="${2:-}"
reset="${3:-}"
engine="${ENGINE:?ENGINE is not set}"

case "$action" in add | rm) ;; *) die "usage: app.sh add <name> [reset] | rm <name>" ;; esac
# Valid as an S3 bucket name and as an IAM user/policy name.
[[ "$name" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] ||
  die "NAME must be 3-63 lowercase letters, digits or '-' (got '$name')"
[[ "$name" != "${S3_ROOT_USER:-}" ]] || die "NAME must differ from S3_ROOT_USER"

[[ -n "$(docker ps -q -f "name=^${engine}\$" -f status=running)" ]] ||
  die "$engine is not running. Start it: make up ENGINE=$engine"

x() { docker exec -i "$engine" "$@"; }

# Full access to its own bucket, nothing else.
policy() {
  cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:*"],
    "Resource": ["arn:aws:s3:::$name", "arn:aws:s3:::$name/*"]
  }]
}
EOF
}

user_exists() {
  case "$engine" in
    silo) x mc admin user info local "$name" >/dev/null 2>&1 ;;
    rustfs) x rc admin user info local "$name" >/dev/null 2>&1 ;;
  esac
}

if [[ "$action" == rm ]]; then
  user_exists || die "no app user '$name'"
  case "$engine" in
    silo)
      x mc admin user rm local "$name" >/dev/null
      x mc admin policy rm local "$name" >/dev/null || true
      ;;
    rustfs)
      x rc admin user rm local "$name" >/dev/null
      x rc admin policy rm local "$name" >/dev/null || true
      ;;
  esac
  echo "Removed user and policy '$name'. Bucket '$name' and its objects are kept."
  exit 0
fi

if user_exists && [[ "$reset" != 1 ]]; then
  die "user '$name' already exists. New secret (breaks the running app until updated): make app NAME=$name RESET=1"
fi

secret="$(openssl rand -hex 24)"

# Secrets go over stdin or env, never on a command line (visible in `ps`).
case "$engine" in
  silo)
    x mc mb --ignore-existing "local/$name" >/dev/null
    policy | x sh -c 'cat > /tmp/policy.json && mc admin policy create local "$0" /tmp/policy.json >/dev/null; rc=$?; rm -f /tmp/policy.json; exit $rc' "$name"
    # With no keys given, `mc admin user add` reads them from stdin; on an
    # existing user it replaces the secret.
    printf '%s\n%s\n' "$name" "$secret" | x mc admin user add local >/dev/null
    x mc admin policy attach local "$name" --user "$name" >/dev/null 2>&1 || true
    ;;
  rustfs)
    x rc bucket create --ignore-existing "local/$name" >/dev/null
    policy | x sh -c 'cat > /tmp/policy.json && rc admin policy create local "$0" /tmp/policy.json >/dev/null; rc=$?; rm -f /tmp/policy.json; exit $rc' "$name"
    if ! user_exists; then
      # `user add` only takes the secret as an argument: create with a
      # throwaway one, then set the real secret from env below.
      x sh -c 'exec rc admin user add local "$0" "$(head -c 24 /dev/urandom | od -An -tx1 | tr -d " \n")"' "$name" >/dev/null
    fi
    APP_SECRET="$secret" docker exec -i -e APP_SECRET "$engine" \
      rc admin user passwd local "$name" --password-from-env APP_SECRET >/dev/null
    x rc admin policy attach local "$name" --user "$name" >/dev/null 2>&1 || true
    ;;
esac

port="${API_PORT:-9000}"
cat <<EOF
# App '$name' on $engine. Add to the app's env (shown once, not stored here):
S3_ENDPOINT=http://127.0.0.1:$port
S3_REGION=us-east-1
S3_BUCKET=$name
S3_ACCESS_KEY_ID=$name
S3_SECRET_ACCESS_KEY=$secret
S3_FORCE_PATH_STYLE=true
# From an app container use http://172.17.0.1:$port${S3_DOMAIN:+, from outside https://$S3_DOMAIN}
EOF
