# Sourced by the other scripts: loads <db_import>/.env if it exists.
# Variables already set in the environment win over .env, so one-off
# overrides still work, e.g.  MYSQL_DATABASE=test_db scripts/import_chunks.sh ...
ENV_FILE="$(dirname "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")/.env"
if [ -f "$ENV_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    key="${line%%=*}"
    val="${line#*=}"
    # strip one pair of surrounding quotes
    case "$val" in \"*\") val="${val:1:${#val}-2}" ;; \'*\') val="${val:1:${#val}-2}" ;; esac
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # environment overrides .env; empty values are left unset so tools
    # like the aws CLI don't see e.g. an empty AWS_SESSION_TOKEN
    if [ -z "${!key+x}" ] && [ -n "$val" ]; then
      export "$key=$val"
    fi
  done < "$ENV_FILE"
fi
