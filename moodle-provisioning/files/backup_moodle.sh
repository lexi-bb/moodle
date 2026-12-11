#!/bin/bash

# Configuration
rootfolder="/opt/backup"
backup_folder_name="backups"
backupfolder="$rootfolder/$backup_folder_name"
logfile="$rootfolder/site_backup.log"
s3_bucket="s3://moodle-site-backup-792967988841-us-west-2-an"
# Validation round trips set BACKUP_S3_DEST to a prefix inside the bucket
# (e.g. .../validation) so a test backup never becomes the "newest backup"
# that moodle-restore.sh picks by default (it lists the bucket root only).
s3_dest="${BACKUP_S3_DEST:-$s3_bucket}"

# MySQL credentials file (mode 600) — see Phase 1
defaults_file="$rootfolder/.my.cnf"

# Stack detection: the same script runs on the legacy Bitnami instance (until
# cutover) and on the self-managed stack. Paths and binaries differ; the
# archive layout (moodle/, moodledata/, database.tar.gz) does not.
if [ -d /bitnami/moodle ]; then
  stack="bitnami"
  moodle_data_dir="/bitnami/moodledata"
  moodle_code_dir="/bitnami/moodle"
  dump_bin="/opt/bitnami/mariadb/bin/mariadb-dump"
  php_bin="/opt/bitnami/php/bin/php"
  web_user="daemon"
else
  stack="self-managed"
  moodle_data_dir="/var/moodledata"
  moodle_code_dir="/var/www/moodle"
  dump_bin="/usr/bin/mariadb-dump"
  php_bin="/usr/bin/php"
  web_user="www-data"
fi
moodle_config="$moodle_code_dir/config.php"

# cron's PATH is minimal, so find the AWS CLI explicitly.
aws_bin=""
for c in /snap/bin/aws /usr/local/bin/aws /usr/bin/aws; do
  [ -x "$c" ] && { aws_bin=$c; break; }
done

# Naming
timestamp=$(date +%Y-%m-%d_%H-%M-%S)
temp_dir="$backupfolder/tmp_$timestamp"
final_archive_name="moodle-full-backup-$timestamp.tar"
final_archive_path="$backupfolder/$final_archive_name"

mkdir -p "$temp_dir"
echo "Starting Full Backup [$timestamp] ($stack stack)" >> "$logfile"

# Remove the temp directory on ANY exit, including failure. Without this, each
# failed run leaves 100-255MB behind and the accumulation eventually fills the
# disk — which is itself a common cause of backup failure.
trap 'rm -rf "$temp_dir"' EXIT

# Fail fast, with a reason, on anything that would make a later step fail.
for need in "$dump_bin" "$moodle_data_dir" "$moodle_code_dir" "$defaults_file"; do
  [ -e "$need" ] || { echo "[error] missing: $need" >> "$logfile"; exit 1; }
done
[ -n "$aws_bin" ] || { echo "[error] AWS CLI not found (looked in /snap/bin, /usr/local/bin, /usr/bin)" >> "$logfile"; exit 1; }

# 1. Database Dump
sql_filename="database-$timestamp.sql"
# stderr goes to the log: without it a failure records only "dump failed".
"$dump_bin" --defaults-extra-file="$defaults_file" \
  --all-databases --single-transaction > "$temp_dir/$sql_filename" 2>> "$logfile"

if [ $? -eq 0 ]; then
  tar -czf "$temp_dir/database.tar.gz" -C "$temp_dir" "$sql_filename"
  rm "$temp_dir/$sql_filename"
  echo "Database dump and compression successful" >> "$logfile"
else
  echo "[error] MariaDB dump failed" >> "$logfile"
  exit 1
fi

# 1b. Plugin inventory: every non-core component with its on-disk version, in
#     the format make-manifest.py reads. Rebuilds files/plugins.manifest from
#     any backup, and lets a restore tell whether the AMI's plugins match the
#     data. Non-fatal: a failure here must not cost the night's backup.
sudo -u "$web_user" "$php_bin" -r '
define("CLI_SCRIPT", true);
require "'"$moodle_config"'";
echo "# moodle ", $CFG->release, " ", $CFG->version, " - plugin inventory, ", date("c"), "\n";
foreach (core_plugin_manager::instance()->get_plugins() as $ps)
  foreach ($ps as $p) if (!$p->is_standard())
    echo $p->component, " ", $p->versiondisk, " ", $p->release, "\n";
' > "$temp_dir/plugins.unsorted" 2>> "$logfile"
if [ $? -eq 0 ] && grep -q '^# moodle ' "$temp_dir/plugins.unsorted"; then
  { grep '^#' "$temp_dir/plugins.unsorted"; grep -v '^#' "$temp_dir/plugins.unsorted" | sort; } > "$temp_dir/plugins.txt"
  echo "Plugin inventory written ($(grep -vc '^#' "$temp_dir/plugins.txt") components)" >> "$logfile"
else
  echo "[warning] Plugin inventory failed; backup continues without plugins.txt" >> "$logfile"
fi
rm -f "$temp_dir/plugins.unsorted"

# 2. Backup Moodledata (excluding regenerable caches and sessions)
sudo tar -czf "$temp_dir/moodledata.tar.gz" \
  --exclude='cache' --exclude='localcache' --exclude='sessions' --exclude='temp' \
  -C "$(dirname $moodle_data_dir)" "$(basename $moodle_data_dir)"
if [ $? -eq 0 ]; then
  echo "Moodledata compression successful" >> "$logfile"
else
  echo "[error] Moodledata compression failed" >> "$logfile"
  exit 1
fi

# 3. Backup Moodle Source
sudo tar -czf "$temp_dir/moodle_source.tar.gz" -C "$(dirname $moodle_code_dir)" "$(basename $moodle_code_dir)"
if [ $? -eq 0 ]; then
  echo "Moodle source compression successful" >> "$logfile"
else
  echo "[error] Moodle source compression failed" >> "$logfile"
  exit 1
fi

# 4. Create Root Bundle
sudo tar -cf "$final_archive_path" -C "$temp_dir" .
if [ $? -eq 0 ]; then
  echo "Root bundle created: $final_archive_name" >> "$logfile"
  rm -rf "$temp_dir"
else
  echo "[error] Root bundle creation failed" >> "$logfile"
  exit 1
fi

# 5. Upload to S3
"$aws_bin" s3 cp --no-progress "$final_archive_path" "$s3_dest/$final_archive_name" >> "$logfile" 2>&1
if [ $? -eq 0 ]; then
  echo "Upload to S3 successful" >> "$logfile"
  rm "$final_archive_path"
else
  echo "[error] S3 upload failed" >> "$logfile"
  exit 1
fi

echo "Backup complete [$timestamp]" >> "$logfile"
