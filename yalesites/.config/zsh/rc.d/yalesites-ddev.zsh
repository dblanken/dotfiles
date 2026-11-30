# YaleSites: DDEV aliases and functions (the local tool for yalesites-project)
#
# Sourced before yalesites.zsh, whose shared functions use the `l` alias below.
# Tool-independent functions (llogin, gyst, siteid, clone-multidev, ...) live in
# yalesites.zsh.
#
# Pantheon source: DDEV 1.25 reads DDEV_PANTHEON_SITE / DDEV_PANTHEON_ENVIRONMENT
# (the unprefixed names in the committed .ddev/config.yaml are deprecated but
# still work as a fallback). Per-checkout overrides go in the ignored
# .ddev/config.local.yaml; one-off pulls pass --environment instead.

alias l="ddev"
alias lcr="l drush cr"
alias lrs="l restart"
alias lrb="l restart"
alias ldr='l drush'
alias recompose="rm composer.lock; ddev composer update"
alias vlando="v .ddev/config.local.yaml"
alias vddev="v .ddev/config.local.yaml"

_YS_DDEV_LOCAL=".ddev/config.local.yaml"

# Restart the project. Use `ddev debug rebuild` instead for image changes.
rebuild() {
  ddev restart
}

ysopen() {
  local url
  url=$(ddev describe -j 2>/dev/null | jq -r '.raw.primary_url // empty')
  if [ -z "$url" ]; then
    echo "No running DDEV project here. Run ddev start first."
    return 1
  fi
  open_file "$url"
}

# Give this checkout its own DDEV project name (the folder name) so several
# checkouts and worktrees can run side by side. Written to the ignored
# config.local.yaml, never to the tracked config.yaml.
replace_name_with_folder() {
  local folder_name=$(basename "$(pwd)")

  if [ ! -f .ddev/config.yaml ]; then
    echo "No .ddev/config.yaml in $(pwd)"
    return 1
  fi

  if [ -f "$_YS_DDEV_LOCAL" ] && grep -q '^name:' "$_YS_DDEV_LOCAL"; then
    sed -i '' "s/^name: .*/name: $folder_name/" "$_YS_DDEV_LOCAL"
  else
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/ddev-local.XXXXXX") || return 1
    printf 'name: %s\n' "$folder_name" > "$tmp"
    [ -f "$_YS_DDEV_LOCAL" ] && cat "$_YS_DDEV_LOCAL" >> "$tmp"
    mv "$tmp" "$_YS_DDEV_LOCAL"
  fi
  echo "DDEV project name: $folder_name"
}

# Point this checkout at a Pantheon site.
# Usage: ysite <site-name>[.<environment>] [-f]   (-f refreshes the cached site id)
ysite() {
  if [ $# -eq 0 ]; then
    echo "Usage: ysite <site-name>[.<environment>] [-f]"
    return 1
  fi

  local input="$1"
  local force_flag=""
  [ "${2}" = "-f" ] && force_flag="-f"

  local site_name="${input%%.*}"
  local site_id
  site_id=$(siteid "$site_name" $force_flag)

  # siteid prints an error string for unknown sites; this keeps a typo from
  # being written into the config.
  if ! [[ "$site_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
    echo "Error: unexpected response from siteid: ${site_id:-<empty>}"
    return 1
  fi

  local env_suffix="${input#*.}"
  [ "$env_suffix" = "$input" ] && env_suffix="dev"

  # Keep the project name line if replace_name_with_folder already wrote one.
  local name_line=""
  [ -f "$_YS_DDEV_LOCAL" ] && name_line=$(grep '^name:' "$_YS_DDEV_LOCAL")

  {
    [ -n "$name_line" ] && echo "$name_line"
    echo "web_environment:"
    echo "  - DDEV_PANTHEON_SITE=$site_name"
    echo "  - DDEV_PANTHEON_ENVIRONMENT=$env_suffix"
  } > "$_YS_DDEV_LOCAL"

  echo "Updated $_YS_DDEV_LOCAL:"
  echo "  site:        $site_name"
  echo "  environment: $env_suffix"
  echo "Run ddev restart for the container to pick it up."
}
alias landosite="ysite"

# NOTE: the npm scripts always pull from dev; these take any multidev.
# DDEV_PANTHEON_ENVIRONMENT has to reach the container, so it goes through
# --environment, not a host env prefix.
_ys_pull() {
  local multidev="$1"; shift
  ddev pull pantheon -y --environment="DDEV_PANTHEON_ENVIRONMENT=$multidev" "$@"
}

# Database and files from a multidev
dbandfiles() {
  _ys_pull "${1:-dev}" && lcr
}

# Database only. No CAS cert override here: confim's config:import reverts it
# (cas.settings is tracked in config/sync). Run fixcas after confim if needed.
# Usage:
#   dbget [multidev]            fresh dump from Pantheon (default, slowest)
#   dbget -b [multidev]         Pantheon's latest existing backup (faster)
#   dbget -l [file.sql.gz]      re-import a local dump, no download. Default
#                               file: .ddev/.downloads/db.sql.gz (the last pull)
dbget() {
  case "$1" in
    -b|--backup)
      shift
      ddev pull pantheon -y --skip-files \
        --environment="DDEV_PANTHEON_ENVIRONMENT=${1:-dev},DDEV_USE_PANTHEON_BACKUP=true" || return 1
      ;;
    -l|--local)
      shift
      local file="${1:-$(git rev-parse --show-toplevel 2>/dev/null)/.ddev/.downloads/db.sql.gz}"
      [ -f "$file" ] || { echo "dbget: no dump at $file" >&2; return 1; }
      echo "Importing $file ($(date -r "$file" '+%Y-%m-%d %H:%M'))"
      ddev import-db --file="$file" || return 1
      ;;
    -*)
      echo "Usage: dbget [-b|--backup] [multidev] | dbget -l|--local [file]" >&2
      return 1
      ;;
    *)
      _ys_pull "${1:-dev}" --skip-files || return 1
      ;;
  esac
  l drush config:set ai_engine_embedding.settings enable 0 -y
  lcr
}

# Files only
filesget() {
  _ys_pull "${1:-dev}" --skip-db && lcr
}

dbport() {
  ddev describe -j | jq '.raw.dbinfo.published_port' | sed 's/[^0-9]//g' | clipboard_copy
  echo "Database port copied to clipboard"
}

# Recover from a corrupted local database: delete the DDEV project (this drops
# the DB volume, not code or files), start it again, re-pull and deploy.
# gyst clones, symlinks and npm links live in the checkout and are untouched.
# Run from the yalesites-project root. Usage: ys-reset-db [multidev]  (default: dev)
ys-reset-db() {
  local multidev="${1:-dev}"

  if [ ! -f .ddev/config.yaml ]; then
    echo "Run this from the yalesites-project root (no .ddev/config.yaml here)."
    return 1
  fi

  local gyst_note=""
  [ -L atomic ] && gyst_note=" Your gyst cross-repo clones/symlinks/links are NOT affected."

  echo "This DELETES the local DDEV project and its database volume, then re-pulls"
  echo "and deploys the '$multidev' database from Pantheon. Code is NOT affected.${gyst_note}"
  echo -n "Continue? [y/N] "
  read -r reply
  [[ "$reply" =~ ^[Yy]$ ]] || { echo "Aborted."; return 1; }

  ddev delete -Oy || return 1
  ddev start      || return 1
  _ys_pull "$multidev" --skip-files || return 1

  # npm run confim == drush deploy (updatedb + config import + cr + deploy hooks).
  confim || return 1

  # Local-only overrides go after confim so its config import does not revert them.
  fixcas
  l drush config:set ai_engine_embedding.settings enable 0 -y
  lcr
}

rmys() {
  local dirname

  if [ -f composer.json ]; then
    dirname=$(pwd)
  else
    dirname=$1
  fi

  if [ ! -d "$dirname" ]; then
    echo "Invalid directory: $dirname"
    return
  fi

  cd "$dirname"
  ddev delete -Oy
  cd ..
  rm -rfI "$dirname"
}

running-yalesites() {
  ddev list --active-only 2>/dev/null | grep -v '^$'
}

function yalesites_nuke() {
  find . -name 'node_modules' -type d -prune | grep -i -E "\.\/node_modules|atomic|ys_admin_theme" | xargs rm -rf
  find . -name 'package-lock.json' -type f -prune | grep -i -E "\.\/package-lock.json|atomic" | xargs rm -rf
  ddev delete -Oy
  rm composer.lock
  rm -rf vendor
  npm run setup
}
