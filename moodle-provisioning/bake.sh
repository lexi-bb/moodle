#!/bin/bash
#
# bake.sh — turn a stock Ubuntu 24.04 LTS instance into the basilicabio-moodle
# base image (doc Part 1, Phases 1-2). Run as root from a checkout of this repo:
#
#   sudo ./bake.sh            # provision (idempotent; safe to re-run)
#   sudo ./bake.sh --seal     # provision, verify no secrets/data, prep for snapshot
#
# Then create the AMI named basilicabio-moodle-<moodle>-<yyyymmdd>-<git-sha>
# (printed at the end of --seal).
#
# The image contains NO database, NO moodledata, NO config.php, NO credentials.
# Per-instance state is added by moodle-restore.sh (installed to
# /usr/local/sbin). Apache is left DISABLED so a fresh instance never exposes
# Moodle's web installer; `moodle-restore.sh restore` enables it.
#
# Pinned checksums: if a *_SHA256 below is empty, the script prints the
# computed hash and stops. Paste it in and re-run. ALLOW_UNPINNED=1 skips the
# stop (for experiments only — never for a real bake).

set -euo pipefail

# ---------------------------------------------------------------- pins
MOODLE_VERSION="5.1.10"
MOODLE_BRANCH="stable501"
MOODLE_URL="https://download.moodle.org/download.php/direct/${MOODLE_BRANCH}/moodle-${MOODLE_VERSION}.tgz"
# Published at .../moodle-5.1.10.tgz.sha256 on download.moodle.org; matches a fresh download (2026-12-10).
# Production runs 5.1.3: moodle-restore.sh's upgrade.php step takes restored data from 5.1.3 to 5.1.10.
MOODLE_SHA256="82dc9e97cdebc2a118b420729a64d808ffa30076afb343205f89883b2256f0d1"

MARIADB_SERIES="12.3"
MARIADB_REPO_SETUP_URL="https://r.mariadb.com/downloads/mariadb_repo_setup"
# Script version 2026-12-01; sha256 matches the value published in the Versions
# table at mariadb.com/docs/.../mariadb-package-repository-setup-and-usage.
# MariaDB replaces the script in place at the same URL, so when they publish a
# new version this check fails: look up the new hash in that table and update.
MARIADB_REPO_SETUP_SHA256="8481e29c97100ed53465c0444e35eba044085dd7cea9c20f2484d12e73528d16"

PHP="8.3"

# Bespoke theme (doc Phase 0.1). Leave THEME_REPO empty to bake stock Moodle.
THEME_REPO="git@github.com:lexi-bb/moodle.git"
# Pinned commit (a tag also works). Bump this to ship theme changes.
# 04a65f0 = "Add provisioning scripts" (2026-12-11). Its basilicabio-theme/ is
# byte-identical to the repo root at 4f637e7, the theme baked into v11-v17.
THEME_REF="04a65f0e2bc77c7feb626abc226fe2cddbb29c59"
# Directory inside the repo that holds the theme (its version.php). Only this
# directory is installed: the rest of the repo (moodle-provisioning/, CI
# config) must never reach the web-served theme directory. Commits before
# c33dc2d had the theme at the repo root; set THEME_SUBDIR="" to bake one.
THEME_SUBDIR="basilicabio-theme"
# SSH access: if this SecureString exists it is used as a read-only GitHub
# deploy key, for the duration of the clone only (never left on disk). If it
# does not exist, a github.com SSH URL is cloned over anonymous HTTPS instead,
# which works while the repository is public.
THEME_DEPLOY_KEY_PARAM="/moodle/theme-deploy-key"
# GitHub's SSH host key, from https://api.github.com/meta (checked 2026-10-02).
GITHUB_HOSTKEY="github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
# Repo files that are not part of the theme. Removed from the installed copy
# because public/theme/academi/ is web-served (db-settings.sql would be
# downloadable). They stay in git.
THEME_NON_RUNTIME=(.git .github .gitattributes BB-PROMPT.md CHANGESBYBB.md HOW-TO-UPDATE-THEME.md doc.md db-settings.sql db-assets)

# ---------------------------------------------------------------- paths
HERE=$(cd "$(dirname "$0")" && pwd)
FILES="$HERE/files"
MOODLE_DIR="/var/www/moodle"
DATAROOT="/var/moodledata"
CACHE="/var/cache/moodle-bake"

log() { echo "[bake $(date '+%T')] $*" >&2; }
die() { echo "[bake] ERROR: $*" >&2; exit 1; }

# verify <file> <expected-sha256> <VARNAME>
verify() {
  local actual; actual=$(sha256sum "$1" | awk '{print $1}')
  if [ -z "$2" ]; then
    log "$3 is not pinned. Computed: $actual"
    [ "${ALLOW_UNPINNED:-0}" = 1 ] || die "set $3=\"$actual\" in bake.sh (after checking it against the publisher), then re-run"
  elif [ "$actual" != "$2" ]; then
    die "$1: sha256 mismatch (expected $2, got $actual)"
  fi
}

[ "$(id -u)" = 0 ] || die "run as root"
. /etc/os-release
[ "$VERSION_CODENAME" = noble ] || die "expected Ubuntu 24.04 (noble), found $PRETTY_NAME"
SEAL=0; [ "${1:-}" = --seal ] && SEAL=1
export DEBIAN_FRONTEND=noninteractive
# Never stop on a "config file changed" prompt during upgrade/re-run: keep
# the existing file unless the package default is untouched.
APT_OPTS=(-y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
mkdir -p "$CACHE"

# ---------------------------------------------------------------- 1. OS packages
log "System packages"
apt-get update -q
apt-get "${APT_OPTS[@]}" upgrade
apt-get "${APT_OPTS[@]}" install \
  apache2 "php$PHP" "libapache2-mod-php$PHP" \
  "php$PHP"-{mysql,curl,zip,gd,intl,mbstring,xml,soap,opcache,readline} \
  certbot python3-certbot-apache unattended-upgrades git unzip curl ca-certificates composer

# ---------------------------------------------------------------- 2. MariaDB 12.3 LTS
if ! grep -rqs "mariadb-server/$MARIADB_SERIES" /etc/apt/sources.list.d/; then
  log "MariaDB $MARIADB_SERIES repository"
  curl -fsSL -o "$CACHE/mariadb_repo_setup" "$MARIADB_REPO_SETUP_URL"
  verify "$CACHE/mariadb_repo_setup" "$MARIADB_REPO_SETUP_SHA256" MARIADB_REPO_SETUP_SHA256
  bash "$CACHE/mariadb_repo_setup" --mariadb-server-version="mariadb-$MARIADB_SERIES" --skip-maxscale
  apt-get update -q
fi
apt-get "${APT_OPTS[@]}" install mariadb-server mariadb-client
grep -q "from $MARIADB_SERIES\." <<<"$(mariadb --version)" \
  || die "installed MariaDB is not $MARIADB_SERIES: $(mariadb --version)"
systemctl enable --now mariadb

# ---------------------------------------------------------------- 3. AWS CLI
if [ ! -x /snap/bin/aws ]; then
  log "AWS CLI (snap)"
  snap install aws-cli --classic
fi

# ---------------------------------------------------------------- 4. PHP settings
log "PHP settings"
for sapi in apache2 cli; do
  cat > "/etc/php/$PHP/$sapi/conf.d/99-moodle.ini" <<'INI'
; Managed by bake.sh
memory_limit = 256M
max_input_vars = 5000
post_max_size = 100M
upload_max_filesize = 100M
INI
done

# ---------------------------------------------------------------- 5. Moodle source
if [ ! -f "$MOODLE_DIR/.baked-version" ] || [ "$(cat "$MOODLE_DIR/.baked-version")" != "$MOODLE_VERSION" ]; then
  log "Moodle $MOODLE_VERSION"
  [ ! -e "$MOODLE_DIR/config.php" ] || die "$MOODLE_DIR/config.php exists — refusing to replace a live site's code"
  curl -fsSL -o "$CACHE/moodle.tgz" "$MOODLE_URL"
  verify "$CACHE/moodle.tgz" "$MOODLE_SHA256" MOODLE_SHA256
  rm -rf "$MOODLE_DIR.new"; mkdir -p "$MOODLE_DIR.new"
  tar -xzf "$CACHE/moodle.tgz" -C "$MOODLE_DIR.new" --strip-components=1
  [ -d "$MOODLE_DIR.new/public" ] || die "tarball has no public/ directory — not the Moodle 5.1 layout"
  # 5.1 keeps CLI scripts OUTSIDE the web root: admin/cli/, not public/admin/cli/.
  # The cron entry and moodle-restore.sh depend on this path.
  [ -f "$MOODLE_DIR.new/admin/cli/cron.php" ] || die "no admin/cli/cron.php — CLI layout changed; update cron and moodle-restore.sh"
  # The release tarball does NOT ship vendor/. Moodle 5.1's composer.lock has no
  # runtime packages (only require-dev), so this downloads nothing: it generates
  # the optimised autoloader that the Environment page checks for
  # (\core\environment::check_composer_*, level "optional").
  log "composer install --no-dev --classmap-authoritative"
  ( cd "$MOODLE_DIR.new" && COMPOSER_ALLOW_SUPERUSER=1 COMPOSER_HOME="$CACHE/composer" \
      composer install --no-dev --classmap-authoritative --no-interaction --no-progress -q )
  [ -f "$MOODLE_DIR.new/vendor/autoload.php" ] && [ -f "$MOODLE_DIR.new/vendor/composer/installed.php" ] \
    || die "composer did not produce vendor/autoload.php and vendor/composer/installed.php"
  echo "$MOODLE_VERSION" > "$MOODLE_DIR.new/.baked-version"
  rm -rf "$MOODLE_DIR"; mv "$MOODLE_DIR.new" "$MOODLE_DIR"
fi

# ---------------------------------------------------------------- 6. Plugins
log "Third-party plugins"
n=0
while read -r path url sha; do
  case $path in ''|\#*) continue ;; esac
  dest="$MOODLE_DIR/public/$path"
  # Name by full path: three plugins share the basename "embedquestion".
  zip="$CACHE/${path//\//_}.zip"
  curl -fsSL -o "$zip" "$url"
  [ -n "$sha" ] || die "plugins.manifest: no sha256 for $path"
  verify "$zip" "$sha" "sha256 for $path"
  tmp=$(mktemp -d); unzip -q "$zip" -d "$tmp"
  [ "$(ls "$tmp" | wc -l)" = 1 ] || die "$zip: expected one top-level directory"
  rm -rf "$dest"; mkdir -p "$(dirname "$dest")"; mv "$tmp"/* "$dest"; rm -rf "$tmp"
  comp=$(grep -oE "component *= *'[a-z0-9_]+'" "$dest/version.php" | cut -d"'" -f2)
  ver=$(grep -oE 'plugin->version *= *[0-9.]+' "$dest/version.php" | grep -oE '[0-9.]+$')
  log "  $comp $ver -> public/$path"
  n=$((n + 1))
done < "$FILES/plugins.manifest"
if [ "$n" -gt 0 ]; then
  log "  $n plugin(s) installed, all sha256-verified"
else
  log "WARNING: plugins.manifest is empty — stock Moodle only. A production restore needs all nine."
fi

# ---------------------------------------------------------------- 7. Theme
THEME_DIR="$MOODLE_DIR/public/theme/academi"
if [ -n "$THEME_REPO" ]; then
  [ -n "$THEME_REF" ] || die "THEME_REPO set without THEME_REF — pin a tag or commit"
  log "theme_academi @ $THEME_REF from $THEME_REPO"
  clone_url=$THEME_REPO
  keydir=$(mktemp -d); chmod 700 "$keydir"
  # shellcheck disable=SC2064
  trap "rm -rf '$keydir'" EXIT          # the deploy key never outlives this step
  if [[ $THEME_REPO == git@* || $THEME_REPO == ssh://* ]]; then
    region=$(curl -sf -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
      | xargs -I{} curl -sf -H 'X-aws-ec2-metadata-token: {}' http://169.254.169.254/latest/meta-data/placement/region) || region=""
    if [ -n "$region" ] && /snap/bin/aws ssm get-parameter --region "$region" --with-decryption --name "$THEME_DEPLOY_KEY_PARAM" \
         --query Parameter.Value --output text > "$keydir/key" 2>/dev/null && [ -s "$keydir/key" ]; then
      chmod 600 "$keydir/key"
      echo "$GITHUB_HOSTKEY" > "$keydir/known_hosts"
      export GIT_SSH_COMMAND="ssh -i $keydir/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$keydir/known_hosts -o StrictHostKeyChecking=yes"
      log "  using deploy key from $THEME_DEPLOY_KEY_PARAM"
    elif [[ $THEME_REPO =~ ^git@github\.com:(.+)$ ]]; then
      clone_url="https://github.com/${BASH_REMATCH[1]}"
      log "  no $THEME_DEPLOY_KEY_PARAM in Parameter Store; cloning anonymously from $clone_url"
    else
      die "SSH theme URL needs a deploy key in $THEME_DEPLOY_KEY_PARAM"
    fi
  fi
  # Clone OUTSIDE the web root, then copy in only the theme directory.
  src="$keydir/src"
  GIT_TERMINAL_PROMPT=0 git clone -q "$clone_url" "$src" \
    || die "theme clone failed ($clone_url). If the repo is now private, add a read-only deploy key as $THEME_DEPLOY_KEY_PARAM"
  git -C "$src" -c advice.detachedHead=false checkout -q "$THEME_REF" || die "THEME_REF $THEME_REF not found in $clone_url"
  theme_sha=$(git -C "$src" rev-parse HEAD)
  unset GIT_SSH_COMMAND; rm -f "$keydir/key"
  theme_src="$src${THEME_SUBDIR:+/$THEME_SUBDIR}"
  [ -f "$theme_src/version.php" ] && grep -q "theme_academi" "$theme_src/version.php" \
    || die "$THEME_REPO @ $THEME_REF has no theme_academi version.php in '${THEME_SUBDIR:-<repo root>}' — check THEME_SUBDIR"
  rm -rf "$THEME_DIR"; mkdir -p "$THEME_DIR"
  cp -a "$theme_src/." "$THEME_DIR/"
  rm -rf "$keydir"; trap - EXIT
  for f in "${THEME_NON_RUNTIME[@]}"; do rm -rf "${THEME_DIR:?}/$f"; done
  echo "$THEME_REPO $theme_sha" > "$MOODLE_DIR/.baked-theme"
  log "  installed theme_academi $(grep -oE "release *= *'[^']*'" "$THEME_DIR/version.php" | cut -d"'" -f2) at ${theme_sha:0:12}"
else
  log "WARNING: THEME_REPO empty — theme_academi not installed"
fi

# ---------------------------------------------------------------- 8. Ownership
log "Ownership and moodledata"
# Code is owned by root and read-only to Apache/PHP (www-data): a compromised
# PHP process cannot rewrite config.php or plant a backdoor in the code tree.
# Plugins and upgrades come from a new bake, never from Moodle's web installer.
# Security checks > "Writable config.php" probes public/config.php (5.1's stub).
# Only moodledata is writable by www-data.
chown -R root:root "$MOODLE_DIR"
find "$MOODLE_DIR" -type d -exec chmod 755 {} + ; find "$MOODLE_DIR" -type f -exec chmod 644 {} +
install -d -o www-data -g www-data -m 770 "$DATAROOT"

# ---------------------------------------------------------------- 9. Apache
log "Apache vhost"
install -m 644 "$FILES/moodle.conf" /etc/apache2/sites-available/moodle.conf
a2dissite -q 000-default || true
a2ensite -q moodle
a2enmod -q rewrite headers >/dev/null
apache2ctl configtest
# Disabled until moodle-restore.sh restore writes config.php (no open web installer).
systemctl disable --now apache2

# ---------------------------------------------------------------- 10. Moodle cron
log "Moodle cron (www-data)"
# `crontab -u www-data -` REPLACES www-data's whole crontab with stdin (it does
# not append), so re-running leaves exactly this one line. www-data owns
# nothing else on this host; add any future entries here, not by hand.
echo "* * * * * [ -f $MOODLE_DIR/config.php ] && /usr/bin/php $MOODLE_DIR/admin/cli/cron.php >/dev/null" \
  | crontab -u www-data -

# ---------------------------------------------------------------- 11. Journal cap
log "Journal cap 100M"
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=100M\n' > /etc/systemd/journald.conf.d/size.conf
systemctl restart systemd-journald
journalctl --vacuum-size=100M -q

# ---------------------------------------------------------------- 12. unattended-upgrades
log "unattended-upgrades (Ubuntu security + MariaDB)"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/51mariadb-unattended <<'EOF'
Unattended-Upgrade::Origins-Pattern {
        "origin=MariaDB,archive=${distro_codename},label=MariaDB";
};
EOF
# Capture first: `cmd | grep -q` under pipefail fails spuriously when grep
# exits early and the (verbose) dry run dies of SIGPIPE.
uu_out=$(unattended-upgrade --dry-run --debug 2>&1 || true)
grep -q "origin=MariaDB,archive=noble" <<<"$uu_out" \
  || die "unattended-upgrades did not pick up the MariaDB origin"

# ---------------------------------------------------------------- 13. DNS updater (installed, NOT enabled)
log "DNS updater (disabled)"
install -d -m 755 /opt/dns
install -m 755 "$FILES/update-dns.sh" /opt/dns/update-dns.sh
install -m 644 "$FILES/update-dns.service" /etc/systemd/system/update-dns.service
systemctl daemon-reload
systemctl disable update-dns.service 2>/dev/null || true

# ---------------------------------------------------------------- 14. Backup script (no credentials, no cron)
log "Backup script (no .my.cnf, no cron)"
install -d -m 700 /opt/backup /opt/backup/backups
install -m 700 "$FILES/backup_moodle.sh" /opt/backup/backup_moodle.sh

# ---------------------------------------------------------------- 15. Restore script + provenance
install -m 750 "$HERE/moodle-restore.sh" /usr/local/sbin/moodle-restore.sh
# A copy of the exact provisioning tree that built this image, so any instance
# can answer "what built me?" and rebuild its plugins.manifest locally.
PROV_VERSION=$(cat "$HERE/VERSION" 2>/dev/null || echo unversioned)
rm -rf /opt/moodle-provisioning
mkdir -p /opt/moodle-provisioning
(cd "$HERE" && tar --exclude=.git -cf - .) | tar -xf - -C /opt/moodle-provisioning
chown -R root:root /opt/moodle-provisioning; chmod -R go-w /opt/moodle-provisioning
cat > /etc/basilicabio-moodle-image <<EOF
provisioning=$PROV_VERSION
moodle=$MOODLE_VERSION
mariadb=$(mariadb --version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+-MariaDB' | head -1)
theme=$(cat "$MOODLE_DIR/.baked-theme" 2>/dev/null || echo none)
baked=$(date -u +%FT%TZ)
EOF

log "Provisioning complete."
[ "$SEAL" = 1 ] || { log "Re-run with --seal before creating the AMI."; exit 0; }

# ---------------------------------------------------------------- seal: verify, then clean
log "Sealing"
fail=0
check() { if eval "$2"; then log "  ok   $1"; else log "  FAIL $1"; fail=1; fi; }
check "no config.php"               "[ ! -e $MOODLE_DIR/config.php ]"
check "code not writable by www-data" "[ -z \"\$(find $MOODLE_DIR \\( -user www-data -o -perm /022 \\) -print -quit)\" ] && ! sudo -u www-data test -w $MOODLE_DIR/public/config.php"
check "moodledata empty"            "[ -z \"\$(ls -A $DATAROOT)\" ]"
check "no moodle database"          "! mariadb -N -e 'SHOW DATABASES' | grep -qvE '^(information_schema|mysql|performance_schema|sys)$'"
check "no non-system DB users"      "! mariadb -N -e \"SELECT user FROM mysql.user\" | grep -qvE '^(root|mysql|mariadb.sys|PUBLIC)$'"
check "no backup credentials"       "[ ! -e /opt/backup/.my.cnf ]"
check "no root crontab"             "! crontab -l 2>/dev/null | grep -q backup_moodle"
check "update-dns not enabled"      "! systemctl is-enabled -q update-dns"
check "apache not enabled"          "! systemctl is-enabled -q apache2"
check "no letsencrypt certs"        "[ ! -d /etc/letsencrypt/live ]"
check "no deploy key left on disk"   "! compgen -G '/tmp/tmp.*/key' >/dev/null && [ -z \"\$(ls /root/.ssh/id_* 2>/dev/null | grep -v '\.pub$')\" ]"
if [ -n "$THEME_REPO" ]; then
  check "theme_academi installed"     "[ -f $THEME_DIR/version.php ] && [ -s $MOODLE_DIR/.baked-theme ]"
  if [[ $THEME_REF =~ ^[0-9a-f]{40}$ ]]; then
    check "theme at pinned commit"    "grep -q ' $THEME_REF\$' $MOODLE_DIR/.baked-theme"
  fi
  check "no db-settings.sql in web root" "[ ! -e $THEME_DIR/db-settings.sql ] && [ ! -e $THEME_DIR/.git ]"
  check "no provisioning in web root"  "[ -z \"\$(find $MOODLE_DIR/public \\( -name bake.sh -o -name moodle-restore.sh -o -name moodle-provisioning \\) -print -quit)\" ]"
fi
missing_plugins() { grep -vE '^\s*(#|$)' "$FILES/plugins.manifest" | while read -r path _; do
  [ -f "$MOODLE_DIR/public/$path/version.php" ] || echo "$path"; done; }
check "every manifest plugin installed" "[ -z \"\$(missing_plugins)\" ]"
[ "$fail" = 0 ] || die "seal checks failed — do not snapshot"

apt-get "${APT_OPTS[@]}" autoremove; apt-get -q clean
rm -rf "$CACHE"
rm -f /etc/ssh/ssh_host_*            # cloud-init regenerates per instance
rm -f /root/.bash_history /home/*/.bash_history
cloud-init clean --logs

sha=$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo nogit)
[ "$sha" != nogit ] && ! git -C "$HERE" diff --quiet 2>/dev/null && sha="$sha-dirty"
# Not a git checkout (e.g. unpacked from a release archive): name by VERSION.
[ "$sha" = nogit ] && [ "$PROV_VERSION" != unversioned ] && sha=$PROV_VERSION
log "Sealed. Stop the instance and create the AMI:"
log "  basilicabio-moodle-$MOODLE_VERSION-$(date +%Y%m%d)-$sha"
[[ $sha != *dirty && $sha != nogit ]] || log "WARNING: no git commit or VERSION file — the AMI name will not trace to a provisioning version"
