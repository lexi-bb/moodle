# Moodle on AWS — Setup & Maintenance Guide

## Table of Contents

- [Status](#status)
- [How the System Works](#how-the-system-works)
- [Part 1 — Maintainer Runbooks](#part-1--maintainer-runbooks)
  - [The release pipeline](#the-release-pipeline)
  - [R1 — Bake an image](#r1--bake-an-image)
  - [R2 — Validate an image](#r2--validate-an-image)
  - [R3 — Deploy an image to production](#r3--deploy-an-image-to-production)
  - [Scenario 1 — Upgrade Moodle](#scenario-1--upgrade-moodle)
  - [Scenario 2 — Update plugins](#scenario-2--update-plugins)
  - [Scenario 3 — Update the OS](#scenario-3--update-the-os)
  - [Scenario 4 — Respond to a CVE](#scenario-4--respond-to-a-cve)
  - [Scenario 5 — Change the theme](#scenario-5--change-the-theme)
- [Part 2 — Cutover from Bitnami (one-time, pending)](#part-2--cutover-from-bitnami-one-time-pending)
- [Part 3 — Routine Operations](#part-3--routine-operations)
- [Part 4 — AWS Infrastructure Reference](#part-4--aws-infrastructure-reference)
- [Part 5 — Reference](#part-5--reference)
- [Appendix A — STALE: Bitnami Legacy Reference](#appendix-a--stale-bitnami-legacy-reference)
- [Appendix B — STALE: Migration History](#appendix-b--stale-migration-history)

---

## Status

*As of 2026-12-11.*

- **Production** (`learn.basilicabio.org`) still runs on the old **Bitnami** instance (`ip-172-31-54-96`), Moodle **5.1.3**. Its nightly backup works again since 2026-10-05.
- **The replacement image is `basilicabio-moodle-5.1.10-20261211-v18`** (Moodle 5.1.10, MariaDB 12.3.4, PHP 8.3 patched for PHP2SHELL, 9 plugins, Basilica theme), baked from provisioning v18 (commit `8c877e1`). It has not been validated on its own. Its predecessor `…-20261211-v17` (since deregistered) passed a restore of production data, clean *Security checks*, and a full backup-then-restore cycle on the new stack, and v18 differs from v17 only in how `bake.sh` copies the theme out of the repository; the installed theme files were verified identical. The restore at cutover ([R3](#r3--deploy-an-image-to-production) step 3) exercises v18 with production data before users reach it.
- **Cutover has not happened.** See [Part 2](#part-2--cutover-from-bitnami-one-time-pending). `moodle-restore.sh promote` has never run.
- **Urgency:** the Bitnami instance's bundled PHP has probably not been patched for PHP2SHELL (disclosed 2026-10-21), because Bitnami no longer maintains the image. Cut over soon, and check the Bitnami PHP version in the meantime.
- **Deadline:** Moodle 5.1 security support ends **19 April 2027**. The move to 5.3 LTS is [Scenario 1b](#1b-major-upgrade-eg-51--53-lts).

---

## How the System Works

**One EC2 instance** runs Apache 2.4 + mod_php, PHP 8.3, MariaDB 12.3 LTS and Moodle. There is no SSH: access is through SSM Session Manager, and the security group opens only ports 80 and 443. Route 53 points `learn.basilicabio.org` at the instance. Nightly backups go to S3.

**The source of truth is git, not the image.** Everything an instance needs is in [`github.com/lexi-bb/moodle`](https://github.com/lexi-bb/moodle) (public):

- `basilicabio-theme/` — the bespoke `theme_academi` (a fork of vendor Academi v5.1).
- `moodle-provisioning/` — the scripts that build and run an instance:
  - `bake.sh` turns stock Ubuntu 24.04 into the Moodle image.
  - `moodle-restore.sh restore` puts a backup onto an instance launched from the image; `moodle-restore.sh promote` makes that instance production.
  - `files/` — the Apache vhost, the plugin manifest, the backup script, the DNS updater.
  - `make-manifest.py` — rebuilds the plugin manifest.
- `.github/workflows/moodle-ci.yml` — CI for the theme (see [CI](#ci)).

An AMI is a cache of what `bake.sh` produces. Any image can be thrown away and rebuilt from git.

**Every version is pinned.** A change to production is always a change to one of these pins, followed by a new image:

| What | Where | Pinned by |
|---|---|---|
| Moodle | `bake.sh` | `MOODLE_VERSION`, `MOODLE_BRANCH`, `MOODLE_SHA256` |
| Plugins | `files/plugins.manifest` (generated from `prod-plugins.txt`) | exact version + sha256 per plugin |
| Theme | `bake.sh` | `THEME_REF` (full commit SHA), `THEME_SUBDIR` |
| MariaDB | `bake.sh` | `MARIADB_SERIES` (12.3); patch releases come from MariaDB's apt repo |
| PHP, Apache, OS | Ubuntu 24.04 packages | not pinned: each bake installs the current packages, and `unattended-upgrades` patches running instances |
| Provisioning itself | `moodle-provisioning/VERSION` | bump on every change (`v18`, `v19`, …) |

**What an instance contains.** The image has the code, plugins, theme, Apache vhost (disabled), Moodle cron, backup script and DNS updater (disabled). It contains **no** database, moodledata, `config.php`, credentials or certificates; `bake.sh --seal` refuses to finish if any are present. Per-instance state is added by `moodle-restore.sh`, which reads secrets from SSM Parameter Store.

To see which image an instance came from: `cat /etc/basilicabio-moodle-image`. A copy of the provisioning tree that built it is in `/opt/moodle-provisioning/`.

---

## Part 1 — Maintainer Runbooks

### The release pipeline

Every change, whatever triggers it, goes through the same four steps:

1. **Change a pin** in `moodle-provisioning/` (or the theme), bump `VERSION`, commit, push.
2. **[R1 — Bake](#r1--bake-an-image)** a new image from that commit (~30 min).
3. **[R2 — Validate](#r2--validate-an-image)** it with a restore of production data (~45 min).
4. **[R3 — Deploy](#r3--deploy-an-image-to-production)** it with a blue/green swap (~45 min, a short maintenance window).

Nothing is ever upgraded in place on the production instance, with one exception: OS security packages, which `unattended-upgrades` applies automatically ([Scenario 3a](#3a-routine-security-patches--automatic)).

The scenarios below say which pin to change and what to check. R1–R3 are the shared mechanics.

### R1 — Bake an image

1. **Launch a bake instance** from **stock Ubuntu Server 24.04 LTS**:
   - Not the console's default 26.04: it ships only PHP 8.5, which Moodle 5.1 does not support. Never launch from one of our own images either; the bake must start clean.
   - The current image ID: `aws ssm get-parameter --region us-west-2 --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id --query Parameter.Value --output text`
   - Instance type `t3.medium` or larger, no key pair, security group `AllowPublicAccess`, then attach IAM role `EC2_SSM` (see [EC2 launch settings](#ec2-launch-settings)).
2. **Get the provisioning code** onto it, through Session Manager:
   ```bash
   cd ~ && git clone https://github.com/lexi-bb/moodle.git
   cd moodle/moodle-provisioning && git checkout <commit-or-tag>
   cat VERSION
   ```
   The repository is public, so no credentials are needed. Baking from a git checkout makes the image name carry the commit SHA. **Not yet used for a real bake**; check the seal's last line names the image after a commit SHA the first time.

   > Images up to v18 were baked from a release archive (`moodle-provisioning-vNN.tgz`, copied from `s3://moodle-site-backup-792967988841-us-west-2-an/provisioning/` and checked with `sha256sum -c`). That still works; the image is then named by `VERSION` instead of the SHA.
3. **Bake:**
   ```bash
   sudo ./bake.sh
   ```
   It is safe to re-run. Check the log for:
   - `Moodle <version>` and `composer install …`
   - `<n> plugin(s) installed, all sha256-verified` (9 today), one line per plugin with its version
   - `installed theme_academi … at <first 12 characters of THEME_REF>`
   - `Provisioning complete.`

   If a pinned checksum no longer matches, the bake stops with `sha256 mismatch`. See [When a pinned checksum fails](#when-a-pinned-checksum-fails).
4. **Seal:**
   ```bash
   sudo ./bake.sh --seal
   ```
   Every check must print `ok`, including "no config.php", "no moodle database", "no backup credentials", "apache not enabled", "theme at pinned commit", "code not writable by www-data" and "no provisioning in web root". The last line prints the image name, `basilicabio-moodle-<moodle>-<yyyymmdd>-<sha or VERSION>`.
5. **Create the image:** stop the instance, then *EC2 > Actions > Image and templates > Create image* with the printed name. When the image is **Available**, terminate the bake instance.

#### When a pinned checksum fails

- **`MARIADB_REPO_SETUP_SHA256`:** MariaDB replaces `mariadb_repo_setup` at the same URL when it publishes a new version. Take the new hash from the *Versions* table at the bottom of [MariaDB Package Repository Setup and Usage](https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/mariadb-package-repository-setup-and-usage), confirm it matches `curl -fsSL https://r.mariadb.com/downloads/mariadb_repo_setup | sha256sum`, update the pin and the comment's date. Last updated 2026-12-10 (script version 2026-12-01).
- **`MOODLE_SHA256` or a plugin sha256:** a release file changed after it was pinned. Do not just paste the new hash. Find out why first; a silently replaced release file is a supply-chain warning sign.

### R2 — Validate an image

Run this for every new image before it reaches production.

1. **Launch a validation instance** from the new image. Same settings as production ([EC2 launch settings](#ec2-launch-settings)), and a **30 GiB gp3 root volume**: a restore needs room for the archive, the decompressed SQL dump and the growing database at once, and fails on 8 GB with `ERROR 1114 … table 'mdl_logstore_standard_log' is full`.
2. **Restore the newest production backup:**
   ```bash
   sudo moodle-restore.sh restore
   sudo tail -30 /var/log/moodle-restore.log
   ```
   It takes about 20 minutes, mostly the database import. The report must show:
   - `Using backup: moodle-full-backup-<timestamp>.tar` — the backup you expected.
   - `Running upgrade.php` completing without error. When the image has a newer Moodle or plugin than the backup, this is where the data is upgraded.
   - `ok — all 19 non-core components match the backup exactly`, or, if you changed plugins, exactly the differences you intended.
   - `Restore complete. VALIDATION mode: email off, no backups, no DNS.`
   - A `Cron running` warning is expected: the timestamp came from the backup. It clears a few minutes after the instance's own cron runs.

   The restore runs in validation mode: `$CFG->noemailever = true`, no backup cron, no DNS takeover, plain HTTP.
3. **Check in the browser** at `http://<instance public DNS>/` (type `http://`; Chrome tries HTTPS first and there is no certificate yet):
   - *Site administration > Notifications* — the expected Moodle release, no pending upgrade.
   - *Plugins > Plugins overview* — nothing "Missing from disk"; versions as intended.
   - *Server > Environment* — everything passes except HTTPS.
   - *Reports > Security checks* — no Critical or Warning items except the ones caused by plain HTTP. ("Publicly accessible paths" and "Writable config.php" must be OK; the image fixes both.)
   - *Server > Scheduled tasks* — recent run times after a few minutes.
   - The Basilica theme on the front page, login page and a course page; open a quiz; view a course certificate.
   - Whatever the change was about (the upgraded plugin's feature, the patched page, …).
4. **When the change touches backups, MariaDB or the restore script, also run the backup cycle** — a backup on this instance restored onto a second fresh instance:
   ```bash
   # on the validation instance
   P=$(/snap/bin/aws ssm get-parameter --region us-west-2 --with-decryption --name /moodle/backup-user-password --query Parameter.Value --output text)
   printf '[client]\nuser=BACKUP_USER\npassword=%s\n' "$P" | sudo tee /opt/backup/.my.cnf >/dev/null; unset P
   sudo chmod 600 /opt/backup/.my.cnf
   sudo env BACKUP_S3_DEST=s3://moodle-site-backup-792967988841-us-west-2-an/validation /opt/backup/backup_moodle.sh
   sudo tail -10 /opt/backup/site_backup.log     # (self-managed stack) … Backup complete

   # on a second fresh instance from the same image
   sudo moodle-restore.sh restore --backup-key validation/moodle-full-backup-<timestamp>.tar
   ```
   `BACKUP_S3_DEST` keeps the test backup out of the bucket root, so it can never become the "newest backup" that a later restore picks by default. Expect `Source database in dump: moodle`.
5. **Clean up:** terminate the validation instances (they hold production data and are public over HTTP) and run `aws s3 rm s3://moodle-site-backup-792967988841-us-west-2-an/validation/ --recursive`.

**Validation gotchas:**
- `moodle-restore.sh` refuses to restore over an existing site. Use a fresh instance for each restore.
- Validation instances have no Elastic IP. A stop/start gives a new public hostname while `config.php` keeps the old `wwwroot`, so Moodle redirects to the old name. Fix: `sudo sed -i "s#^\(\$CFG->wwwroot *= *'\)[^']*'#\1http://<new-hostname>'#" /var/www/moodle/config.php` then `sudo -u www-data php /var/www/moodle/admin/cli/purge_caches.php`.
- Restore without `--backup-key` picks the newest backup in the bucket root. Pass the key when you mean a specific backup.

### R3 — Deploy an image to production

A **blue/green** swap: the running instance ("blue") is never modified. A new instance ("green") is built from the new image, restored from a fresh backup, checked while no users can reach it, and only then given the DNS name. Blue stays intact as the rollback.

> **This runbook has not run end to end yet.** Its first use is the [Bitnami cutover](#part-2--cutover-from-bitnami-one-time-pending), which also gives `promote` its first run.

1. **Pick a low-traffic window** and tell users. Expect 30–60 minutes of maintenance mode; anything users submit after the final backup would be lost.
2. **On blue:** *Site administration > Server > Maintenance mode* → Enable. Admins can still log in, but the maintenance page has no login link: go to `/login/index.php` directly. (CLI maintenance, `maintenance.php --enable`, locks out admins too.) Then take the final backup:
   ```bash
   sudo /opt/backup/backup_moodle.sh; sudo tail -8 /opt/backup/site_backup.log
   ```
   Note the backup name from `Root bundle created: …`.
3. **Launch green** from the new image ([EC2 launch settings](#ec2-launch-settings), 30 GiB root volume) and restore that exact backup:
   ```bash
   sudo moodle-restore.sh restore --backup-key moodle-full-backup-<timestamp>.tar
   ```
   Run the browser checks from [R2 step 3](#r2--validate-an-image) at `http://<green public DNS>/`. Green shows the maintenance page to non-admins, because maintenance mode came with the backup. Log in at `http://<green public DNS>/login/index.php`.
4. **Stop blue** (*EC2 > Instance state > Stop*, not Terminate). Stopping it also stops its 02:00 backup, so it cannot upload a stale backup that a later restore would pick as the newest.
5. **Promote green:**
   ```bash
   sudo moodle-restore.sh promote
   ```
   It installs the backup credentials and the 02:00 backup cron, enables the DNS updater and waits until `learn.basilicabio.org` resolves to green (up to 5 minutes), requests the Let's Encrypt certificate, and rewrites `config.php` with `wwwroot = https://learn.basilicabio.org` and email on. If DNS has not propagated in time it stops with a message; re-run it.
6. **Open the site:**
   ```bash
   sudo -u www-data php /var/www/moodle/admin/cli/maintenance.php --disable
   ```
   Check `https://learn.basilicabio.org`: log in, open a course.
7. **Take a backup by hand** on green and check the log ends with `Backup complete`.
8. **Next morning,** check the 02:00 run: `sudo tail -8 /opt/backup/site_backup.log`.
9. **Keep blue stopped for at least a week** (two weeks for Bitnami), then terminate it.

#### Rolling back

Blue is still a complete production instance: R3 only put it in maintenance mode and stopped it. Its `config.php` (`wwwroot = https://learn.basilicabio.org`), certificate and backup cron are all intact. So rollback is just restarting it. **Do not run `moodle-restore.sh promote` on blue.** It isn't needed, the Bitnami instance doesn't have the script, and on a self-managed blue it would request a certificate blue already has.

1. **Stop green** (*EC2 > Instance state > Stop*). Keep it until you know why the rollback was needed.
2. **Start blue.** It gets a new public IP, since there is no Elastic IP.
3. **Point `learn.basilicabio.org` at blue:**
   - Self-managed blue: automatic. `update-dns` runs at boot; check with `journalctl -u update-dns -b`.
   - Bitnami blue: automatic only if its DNS updater is enabled (`systemctl is-enabled update-dns` on the Bitnami host; see [Part 2](#before-cutover)). Otherwise, in Route 53 set the A record in the `learn.basilicabio.org` zone to blue's new public IP.
4. **Turn off maintenance mode** on blue (step 2 of R3 turned it on):
   - Self-managed: `sudo -u www-data php /var/www/moodle/admin/cli/maintenance.php --disable`
   - Bitnami: `sudo -u daemon /opt/bitnami/php/bin/php /bitnami/moodle/admin/cli/maintenance.php --disable`
5. **Check** `https://learn.basilicabio.org` once `dig +short learn.basilicabio.org` returns blue's IP (TTL 60 s): log in, open a course.
6. **Next morning,** check blue's 02:00 backup ran (`sudo tail -8 /opt/backup/site_backup.log`).

Anything users did on green after the switch is lost; blue has the data from before the final backup. Green's backups in S3 are newer than blue's until blue's next nightly run, so pass `--backup-key` explicitly to any restore in the meantime.

**Let's Encrypt limit:** each deploy requests a new certificate for the same name, and Let's Encrypt allows 5 identical certificates per week. Several deploys or rollbacks in one week can hit that limit. Rollback to blue reuses blue's existing certificate.

### Scenario 1 — Upgrade Moodle

#### 1a. Point release (e.g. 5.1.10 → 5.1.11)

Moodle publishes point releases every two months (February, April, June, August, October, December). They carry the security fixes. Take every one.

1. Find the newest release of the branch at [download.moodle.org](https://download.moodle.org/releases/latest/) or [moodledev.io/general/releases](https://moodledev.io/general/releases).
2. Get its published checksum and confirm it against a download:
   ```bash
   V=5.1.11; B=stable501
   curl -fsSL https://download.moodle.org/download.php/direct/$B/moodle-$V.tgz.sha256
   curl -fsSL -o /tmp/moodle-$V.tgz https://download.moodle.org/download.php/direct/$B/moodle-$V.tgz && sha256sum /tmp/moodle-$V.tgz
   ```
   The two hashes must match.
3. In `moodle-provisioning/bake.sh`, set `MOODLE_VERSION` and `MOODLE_SHA256`, and update the comment above them (date checked, which version the restore upgrades from). Bump `VERSION`. Commit and push.
4. Plugins do not normally need changes for a point release. Check the [Update notifications](#how-you-find-out) for plugin releases while you are at it ([Scenario 2](#scenario-2--update-plugins)).
5. [R1](#r1--bake-an-image) → [R2](#r2--validate-an-image) (*Notifications* shows the new release) → [R3](#r3--deploy-an-image-to-production).

#### 1b. Major upgrade (e.g. 5.1 → 5.3 LTS)

A separate project, not a maintenance task. **Target LTS releases only** (5.3 LTS, supported to October 2029): every major requires reconciling the bespoke theme, and LTS-to-LTS does that every two to three years instead of every six months.

1. **Gate: every plugin.** For each of the nine in the [inventory](#customization-inventory), find a release that supports the target, by reading `$plugin->requires` and `$plugin->supported` in its `version.php` (the directory's labels have been wrong before). One unsupported plugin blocks the upgrade until it is updated, replaced or retired. Check `qformat_h5p` first: it has had no release since 2020.
2. **Gate: the stack.** Confirm the target's minimum PHP and MariaDB in its release notes and requirements page, and that upgrading directly from the current major is supported. Ubuntu 24.04's PHP 8.3 meets 5.1–5.3.
3. **Theme reconciliation** — the largest task. Merge the vendor Academi release for the target into `basilicabio-theme/`, using the vendor fork point (`695db7a`, vendor Academi v5.1) as the merge base. Then fix what the merge cannot show: see the [theme risk register](#theme-risk-register).
4. **Pins:** `MOODLE_BRANCH` (e.g. `stable503`), `MOODLE_VERSION`, `MOODLE_SHA256` (as in 1a); plugins as in [Scenario 2](#scenario-2--update-plugins); `THEME_REF` as in [Scenario 5](#scenario-5--change-the-theme). Update the CI matrix's `moodle-branch` (e.g. `MOODLE_503_STABLE`).
5. **Re-check what `bake.sh` assumes about the tarball:** the `public/` layout, CLI scripts at `admin/cli/`, and that `composer.lock` has no runtime packages. `bake.sh` stops if the first two change. If the third changes, `composer install` becomes required and needs network access to Packagist.
6. [R1](#r1--bake-an-image), then a full [R2](#r2--validate-an-image) including the backup cycle, plus a visual comparison against production of the front page, header, footer, course cards, drawers, login page and the user menu. Repeat R2 until clean.
7. [R3](#r3--deploy-an-image-to-production), with rollback planned. The data on green is upgraded and cannot go back to blue's version, so rollback means returning to blue's pre-upgrade data.

### Scenario 2 — Update plugins

**Where plugin versions are decided.** `moodle-provisioning/prod-plugins.txt` is the list of plugin versions the image installs, one `<component> <version> <release>` per line. You edit it by hand. `make-manifest.py` turns it into `files/plugins.manifest` (download URL and sha256 per plugin), which is what `bake.sh` reads. Never edit the manifest by hand.

**The Moodle admin page is only for finding updates.** *Site administration > Plugins > Plugins overview > Check for available updates* lists newer releases, and Moodle emails admins about them. Use it to decide what to update, then make the change in `prod-plugins.txt`.

You can't install or update plugins from the admin page on the new stack: the code tree is owned by root and read-only to Moodle, so Moodle's installer has nowhere to write. That is deliberate. A plugin updated from the admin page would exist only on that one instance, and the next image would silently go back to the old version.

> **Before cutover, the Bitnami site can still update plugins from its admin page. Don't.** If it happens anyway, the image's pinned version is now *older* than production's. Moodle refuses to downgrade a plugin, so the next restore stops at `upgrade.php` with a downgrade error, and the restore report flags the mismatch. Nothing reverts silently, but the image is unusable until `prod-plugins.txt` catches up. To catch up, copy production's actual list out of the latest backup, which always contains it:
> ```bash
> aws s3 cp s3://moodle-site-backup-792967988841-us-west-2-an/moodle-full-backup-<timestamp>.tar .
> tar -xOf moodle-full-backup-<timestamp>.tar ./plugins.txt | grep -v '^#' > prod-plugins.txt
> ```
> Then continue from step 3.

#### Steps

1. **Choose the version.** Find what's available (admin page, update email, or the plugin's page in the plugins directory). Before choosing, read `$plugin->requires` and `$plugin->supported` in the new version's `version.php` (they must cover our Moodle version) and its release notes. Two families move together:
   - `filter_embedquestion`, `tiny_embedquestion`, `report_embedquestion` and `quiz_answersheets` depend on each other; update them as a set.
   - `tool_certificate` contains the nine `certificateelement_*` subplugins. Change their lines to the same version as `tool_certificate`. `mod_coursecertificate` depends on `tool_certificate`.
2. **Edit `prod-plugins.txt`.** Change the version (and release) on each component's line. For example, updating the certificate suite from 5.0.8 to 5.0.9 changes `tool_certificate`, `mod_coursecertificate` and all nine `certificateelement_*` lines.
3. **Regenerate the manifest and check the diff:**
   ```bash
   cd moodle-provisioning
   python3 make-manifest.py prod-plugins.txt > files/plugins.manifest
   git diff prod-plugins.txt files/plugins.manifest
   ```
   The script downloads each plugin at exactly the listed version (never a newer one), checks it against the directory's published MD5, and writes the sha256. Expect "not found" messages for `certificateelement_*` (they ship inside `tool_certificate`) and `theme_academi` (it comes from our repository). The manifest diff should change only the plugins you meant to.
4. **Bump `VERSION`, commit, push.**
5. **[R1 — Bake](#r1--bake-an-image).** The bake log lists each plugin with its version; check the new ones.
6. **[R2 — Validate](#r2--validate-an-image).** `upgrade.php` upgrades the plugin's data. The restore report's plugin comparison lists the updated components as different from the backup, which is expected. Any *other* difference means `prod-plugins.txt` is out of date. Then test what the plugin does (for the certificate suite: issue and view a certificate).
7. **[R3 — Deploy](#r3--deploy-an-image-to-production).**

**Adding a plugin:** add its line to `prod-plugins.txt`, then steps 3–7. It must be in the plugins directory; anything else needs its own install step in `bake.sh`.

**Removing a plugin:** uninstall it on production first (*Plugins overview > Uninstall*, which also deletes its data), then remove its line, then steps 3–7. Doing it in the other order leaves production with data for a plugin the code no longer has ("Missing from disk").

### Scenario 3 — Update the OS

#### 3a. Routine security patches — automatic

`unattended-upgrades` installs Ubuntu security updates and MariaDB repo updates daily on every instance. Nothing to do.

- Check it is working: `sudo tail -20 /var/log/unattended-upgrades/unattended-upgrades.log`
- A MariaDB update restarts the database, which briefly interrupts the site.
- Apache keeps the old PHP loaded until it restarts. `needrestart` normally restarts it after a PHP update; confirm with `sudo needrestart -r l` after a PHP security update.

#### 3b. Reboots

Kernel, libc and similar updates only take effect after a reboot.

1. Monthly, check `cat /var/run/reboot-required 2>/dev/null` (and `/var/run/reboot-required.pkgs` for why).
2. Reboot in a low-traffic window: `sudo reboot`. It takes a few minutes.
3. Afterwards check the site, and `journalctl -u update-dns -b` (a reboot keeps the public IP, but the updater runs anyway).

#### 3c. Rebake to refresh the image

Running instances are patched by 3a, but the image is not: an instance launched from a six-month-old image starts six months out of date, and the image is the recovery path. Rebake quarterly, and after any important security fix.

1. No pin changes are needed; `bake.sh` installs the current packages. Bump `VERSION`, commit, push.
2. [R1](#r1--bake-an-image) → a short [R2](#r2--validate-an-image) (restore, browser checks).
3. [R3](#r3--deploy-an-image-to-production) is optional: production already has the patches from 3a. Deploying also resets the instance to a clean state.

#### 3d. New Ubuntu LTS (e.g. 24.04 → 26.04)

Not urgent: 24.04 standard support runs to April 2029. Treat it like a [major Moodle upgrade](#1b-major-upgrade-eg-51--53-lts):

- Confirm the new release's PHP version is supported by the Moodle version you run. 26.04 ships only PHP 8.5, which Moodle 5.1 does not support.
- `bake.sh` changes: the `PHP` variable and package names, the MariaDB repository for the new codename, the `unattended-upgrades` origin rule, and anything the bake log or seal flags.
- Full R2 including the backup cycle, then R3.

### Scenario 4 — Respond to a CVE

#### How you find out

| Layer | Source |
|---|---|
| Moodle core | [Moodle security announcements](https://security.moodle.org/) (subscribe a monitored mailbox). Advisories (`MSA-YY-NNNN`) come out with the point releases. Moodle does not discuss vulnerabilities before the fix ships |
| This site | *Site administration > Server > Update notifications*: Moodle emails admins about core and plugin updates. Make sure an admin account has a monitored email address |
| Plugins | The plugin's page in the plugins directory or its GitHub releases. Update notifications cover directory plugins |
| OS, PHP, Apache, OpenSSL | [Ubuntu Security Notices](https://ubuntu.com/security/notices). `unattended-upgrades` applies them; subscribe to know when a reboot or an image refresh is needed |
| MariaDB | MariaDB release notes and security page |

#### Triage

Exposure factors for this site:

- Public on ports 80/443, with no WAF or CloudFront in front.
- **Email self-registration (`auth_email`) is on**, so anyone can get an authenticated account. Treat "requires an authenticated user" as "exploitable by anyone".
- Application, database and web server share one host.

Rule: anything rated serious or higher, or exploitable by an authenticated user, is **urgent** — act the same day. Everything else goes into the next point-release window.

#### Steps

1. **Identify the layer and whether we are affected.** Check the installed version against the advisory's fixed version:
   - Moodle: *Site administration > Notifications*, or `grep '^\$release' /var/www/moodle/public/version.php`
   - A plugin: *Plugins > Plugins overview*
   - PHP: `dpkg -l 'php8.3*' | grep ^ii` and `apt changelog php8.3-common | head -20`. **Do not trust `php -v`.** Ubuntu backports fixes without changing the version number; PHP2SHELL was fixed in `8.3.6-0ubuntu0.24.04.13` while `php -v` still says 8.3.6.
   - Apache, OpenSSL, other packages: `dpkg -l <package>`, compared with the fixed version in the USN.
   - MariaDB: `mariadb --version`
2. **Fix it, by layer:**
   - **OS package (PHP, Apache, OpenSSL, MariaDB, …):** don't wait for the nightly run. On production:
     ```bash
     sudo apt update && sudo apt upgrade -y
     sudo systemctl restart apache2        # mod_php: Apache must reload PHP
     dpkg -l php8.3-common | grep ^ii       # confirm the fixed version
     ```
     Then rebake ([3c](#3c-rebake-to-refresh-the-image)) so new instances start patched.
   - **Moodle core:** [Scenario 1a](#1a-point-release-eg-5110--5111), the same day. If even that is too slow, turn on maintenance mode (`sudo -u www-data php /var/www/moodle/admin/cli/maintenance.php --enable`) until the new instance is deployed. There is no in-place Moodle upgrade procedure: the code tree is read-only to Moodle by design, and a hand-patched tree is undone by the next deploy.
   - **Plugin:** [Scenario 2](#scenario-2--update-plugins). If no fixed release exists yet, disable the plugin (*Plugins overview*) as a mitigation if the site can live without it.
   - **Our theme:** fix it in `basilicabio-theme/`, then [Scenario 5](#scenario-5--change-the-theme).
   - **A PHP library bundled with Moodle:** Moodle 5.1 bundles its libraries in core (`composer.lock` has no runtime packages), so the fix arrives as a Moodle point release.
3. **Verify:** *Reports > Security checks*, the version check from step 1, and the affected feature.
4. **Record it** in the commit message of the fix: the advisory ID, the date applied, and the image name. That makes "were we affected by MSA-26-xxxx, and when did we fix it?" answerable later.

### Scenario 5 — Change the theme

1. Make the change in `basilicabio-theme/` and commit it. Annotate edits with `Changes by @bb` as the existing ones are, and update `CHANGESBYBB.md`.
2. **If you changed JavaScript in `amd/src/`, rebuild `amd/build/`.** Moodle serves `amd/build/*.min.js`, not the source. Rebuild with Moodle's grunt (`npx grunt amd --root=public/theme/academi` in a Moodle checkout), and commit the result. See the [risk register](#theme-risk-register): the committed `theme.min.js` is currently older than `theme.js`.
3. Push. Check the CI run on GitHub.
4. Set `THEME_REF` in `bake.sh` to the **full** commit SHA (`git rev-parse <commit>`); the seal's "theme at pinned commit" check needs the full SHA. Bump `VERSION`, commit, push.
5. [R1](#r1--bake-an-image) → [R2](#r2--validate-an-image) with a careful visual check of what changed → [R3](#r3--deploy-an-image-to-production).

The theme's `version.php` only needs a bump if the change adds settings or needs an upgrade step. Moodle compiles the SCSS fresh on each new instance.

---

## Part 2 — Cutover from Bitnami (one-time, pending)

The first run of [R3](#r3--deploy-an-image-to-production), with the Bitnami instance as blue.

### Before cutover

- **Decide how to test `promote`.** It has never run, and it takes over `learn.basilicabio.org`. The practical choice is to treat its first run as the cutover, with Bitnami stopped but intact as the rollback.
- **Use the v18 image.** It is the only image left (v17 is deregistered). If R3's checks on v18 find a problem, there is no older image to fall back to: abort the cutover (blue is untouched until step 4), fix, and rebake. Rebaking takes about 30 minutes, since the image can always be rebuilt from git.
- **Check the Bitnami rollback path.** Rollback means starting the Bitnami instance again. Confirm whether its own DNS updater is enabled (`systemctl is-enabled update-dns` on the Bitnami host). If not, rollback also means setting the Route 53 A record to its IP by hand.

### Differences from R3 for this cutover

- Bitnami's backup script is the same dual-stack `backup_moodle.sh`, so step 2 is unchanged.
- The restore upgrades production's data from 5.1.3 to the image's release.
- Visible changes users will notice: nav and footer links now go to `https://basilicabio.org` (theme commit `4f637e7`), and the site is HTTPS-only with a canonical hostname.
- Keep the Bitnami instance **stopped for two weeks**, not one. It is the only copy of anything the migration missed.

### Before terminating the Bitnami instance

- **Full-tree diff** (open since Phase 0.2): compare `/bitnami/moodle/` against pristine Moodle **5.1.3** plus the pinned plugin releases, with `diff -rq --strip-trailing-cr` (the live tree has CRLF line endings), excluding `config.php`, `public/theme/academi/` and the plugin directories (diff those against their own releases). Also run `grep -r 'Changes by @bb' /bitnami/moodle`. Anything that differs is undocumented customization.
- **Snapshot its EBS volume** before terminating, and keep the snapshot until the next quarterly restore test passes.

### Open items that do not block cutover

- **Tags.** No tags exist yet. Create `vendor-v5.1` on `695db7a` (the fork point used for theme merges), and tag each provisioning commit that becomes an image (`v17` on `04a65f0`, `v18` on `8c877e1`).
- **Stale `theme.min.js`.** Decide whether to rebuild it ([risk register](#theme-risk-register)).
- **Public repository.** The repository is public and was scanned clean on 2026-10-02. If it becomes private, store a read-only GitHub deploy key in the SecureString `/moodle/theme-deploy-key` and change the clone command in [R1](#r1--bake-an-image).
- **Placeholder theme settings.** The theme settings still contain vendor placeholder data (fake address, `info@example.com`, lorem ipsum). Most is switched off, but `footerb1_status` and `footerb4_status` are on: confirm nothing leaks into the live footer.
- **Elastic IP.** Would remove the DNS updater and the propagation delay from every deploy. Free while attached.

---

## Part 3 — Routine Operations

### Maintenance calendar

| Frequency | Task | How |
|---|---|---|
| Every minute (automatic) | Moodle cron | `cron.php` as `www-data`. Fails silently: check *Scheduled tasks* monthly |
| Daily (automatic) | OS + MariaDB security patches | [3a](#3a-routine-security-patches--automatic) |
| Daily (automatic) | Backup to S3, 02:00 UTC (6 PM PST) | Check `/opt/backup/site_backup.log` **weekly** |
| Every 2 months | Moodle point release + plugin updates | [Scenario 1a](#1a-point-release-eg-5110--5111), [Scenario 2](#scenario-2--update-plugins) |
| Monthly | Reboot if required; disk check | [3b](#3b-reboots); `df -h`, above 80% see [Disk usage](#diagnosing-disk-usage) |
| Quarterly | Restore test | [R2](#r2--validate-an-image) with the latest backup. An untested backup is not a backup |
| Quarterly | Image refresh | [3c](#3c-rebake-to-refresh-the-image) |
| Quarterly | TLS renewal test | `sudo certbot renew --dry-run` |
| Annually | Cost review | S3 retention, instance size |
| Every 2–3 years | Moodle LTS upgrade | [Scenario 1b](#1b-major-upgrade-eg-51--53-lts) |

**Deadlines:**
- **As soon as practical:** cut over from Bitnami ([Part 2](#part-2--cutover-from-bitnami-one-time-pending)).
- **Early 2027:** Moodle 5.3 LTS, once the plugins support it.
- **19 April 2027:** Moodle 5.1 security support ends.

### Backups

`/opt/backup/backup_moodle.sh` runs at 02:00 UTC from root's crontab (installed by `promote`). It dumps all databases, archives moodledata (without `cache`, `localcache`, `sessions`, `temp`) and the Moodle code, records the plugin list, bundles everything into `moodle-full-backup-<timestamp>.tar`, and uploads it to `s3://moodle-site-backup-792967988841-us-west-2-an/`. The bucket expires objects after 60 days. The script's source is `moodle-provisioning/files/backup_moodle.sh`.

**Contents of a backup:**
- `database.tar.gz` — `mariadb-dump --all-databases --single-transaction`
- `moodledata.tar.gz` — uploaded files and other site data
- `moodle_source.tar.gz` — the code tree including `config.php`, from which the restore reads the table prefix. Otherwise a convenience copy; the real source is git
- `plugins.txt` — Moodle release and every non-core component with its version

**Checking it:** `sudo tail -8 /opt/backup/site_backup.log` should end with `Backup complete [<last night>]`. A failure leaves an `[error] …` line with the reason (the dump's own error message, a missing path, or a failed upload). The weekly check matters: from 2026-09-26 to 2026-10-05 every backup failed and nobody noticed for nine days.

**`BACKUP_USER`** is created by `moodle-restore.sh` with `SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON *.*`; `--all-databases` needs all five (`mysql.user` is a view). Its password is `/moodle/backup-user-password`; `promote` writes `/opt/backup/.my.cnf` (mode 600) from it.

**Restoring** is always `moodle-restore.sh restore` onto a fresh instance, as in [R2](#r2--validate-an-image) (validation copy) or [R3](#r3--deploy-an-image-to-production) (new production). There is no supported procedure for restoring over a running site.

**Running a backup by hand:** `sudo /opt/backup/backup_moodle.sh`. To keep a test backup out of the bucket root: `sudo env BACKUP_S3_DEST=s3://moodle-site-backup-792967988841-us-west-2-an/validation /opt/backup/backup_moodle.sh`.

### Diagnosing disk usage

Find what is using the space before growing the volume:

```bash
df -h /
sudo du -hx --max-depth=2 / | sort -rh | head -20
sudo du -hx --max-depth=1 /var/moodledata | sort -rh
```

| Location | Why it grows | Safe to delete? |
|---|---|---|
| `/opt/backup/backups/tmp_*` | Left by backup runs killed part-way (the current script cleans up after ordinary failures) | Yes |
| `/opt/backup/backups/*.tar` | A finished archive whose upload failed | Yes, once it is in S3 |
| `/var/moodledata/cache/`, `localcache/`, `sessions/`, `temp/` | Regenerable | Yes; purge caches afterwards |
| `/var/log/journal/` | Capped at 100M by the image | `sudo journalctl --vacuum-size=100M` |
| `/var/log/apache2/` | Logs | Check logrotate rather than deleting |
| `/var/moodledata/filedir/` | Real uploaded content | **No** — the legitimate reason to grow the volume |
| `/var/lib/mysql/` | The database | **No** |

**Watch for the failure loop:** a full disk breaks the backup while the site keeps serving, so the only symptom is a backup log full of errors. After freeing space, run a backup by hand and confirm it completes.

### Expanding the volume

Only after the check above shows real content growth. No downtime needed.

1. *EC2 > Instances* → the instance → *Storage* → the volume → *Actions > Modify volume*, increase the size, confirm. Continue once the volume is `optimizing`.
2. On the instance:
   ```bash
   lsblk                              # find the root disk, e.g. nvme0n1 with partition nvme0n1p1
   sudo growpart /dev/nvme0n1 1
   sudo resize2fs /dev/nvme0n1p1      # ext4
   df -h /
   ```

### Access

- **Shell:** *EC2 > Instances > Connect > Session Manager*. SSH is disabled. If the prompt is `sh`, type `bash`.
- **Database:** `sudo mariadb` (root over the local socket), `sudo mariadb moodle` for the Moodle database. Prefix `mdl_`.
- **Moodle CLI:** `sudo -u www-data php /var/www/moodle/admin/cli/<script>.php` — always as `www-data`, never as root.
- **Cron:** `sudo crontab -l` (root: the 02:00 backup), `sudo crontab -u www-data -l` (Moodle's cron, every minute).
- **AWS CLI on an instance:** `/snap/bin/aws` (installed by the bake). On a stock Ubuntu instance: `sudo snap install aws-cli --classic`.

### Key file locations

| Item | Path |
|---|---|
| Moodle code (root-owned, read-only to Moodle) | `/var/www/moodle/` |
| Web root | `/var/www/moodle/public/` |
| `config.php` (`root:www-data`, 640) | `/var/www/moodle/config.php` |
| CLI scripts | `/var/www/moodle/admin/cli/` |
| Theme | `/var/www/moodle/public/theme/academi/` |
| Moodledata (the only tree `www-data` can write) | `/var/moodledata/` |
| Apache vhost | `/etc/apache2/sites-available/moodle.conf` |
| PHP config | `/etc/php/8.3/apache2/php.ini`, `/etc/php/8.3/cli/php.ini` |
| MariaDB data | `/var/lib/mysql/` |
| TLS certificate | `/etc/letsencrypt/live/learn.basilicabio.org/` |
| Backup script, log, credentials | `/opt/backup/backup_moodle.sh`, `/opt/backup/site_backup.log`, `/opt/backup/.my.cnf` |
| Restore log | `/var/log/moodle-restore.log` (root-only: use `sudo`) |
| DNS updater | `/opt/dns/update-dns.sh`, `update-dns.service` |
| Image identity | `/etc/basilicabio-moodle-image`, `/opt/moodle-provisioning/` |

---

## Part 4 — AWS Infrastructure Reference

Set up once; listed here so it can be checked or rebuilt. Account `792967988841`, region `us-west-2`.

### EC2 launch settings

For every instance (bake, validation, production):

- **AMI:** stock Ubuntu Server 24.04 LTS for a bake; the newest `basilicabio-moodle-*` under *My AMIs* for everything else.
- **Instance type:** `t3.medium` (4 GB) minimum. Moodle barely runs in 2 GB.
- **Key pair:** proceed without one. There is no SSH.
- **Security group:** select existing **`AllowPublicAccess`** (HTTP 80 and HTTPS 443 from anywhere; no SSH rule). Do not let the wizard create one: its default opens SSH to the world.
- **Storage:** 30 GiB gp3 for validation and production (a restore needs the room); the default is fine for a bake.
- **IAM role:** after launch, *Actions > Security > Modify IAM role* → **`EC2_SSM`**. Session Manager, S3 and Parameter Store all depend on it. If Session Manager doesn't see the instance after ~5 minutes, reboot it.
- A freshly launched instance from our image serves nothing: Apache stays disabled until `moodle-restore.sh restore` has written `config.php`.

**Session Manager preferences** (*Systems Manager > Session Manager > Preferences*): shell profile `/bin/bash` then `cd /var/www/moodle`.

### Security group `AllowPublicAccess`

Inbound: HTTP 80 and HTTPS 443 from `0.0.0.0/0`. No port 22. Outbound: default (all), needed for SSM, S3, package updates and Let's Encrypt.

### S3 backup bucket

`moodle-site-backup-792967988841-us-west-2-an`. Lifecycle rule on all objects: expire current versions and delete noncurrent versions after 60 days (shorter retention is the main cost lever). The `provisioning/` prefix holds old release archives; `validation/` is for test backups and should normally be empty.

### IAM role `EC2_SSM`

| Policy | Purpose |
|---|---|
| `AmazonSSMManagedInstanceCore` (AWS managed) | Session Manager |
| `S3BackupAccess` (inline) | `s3:PutObject`, `GetObject`, `ListBucket`, `AbortMultipartUpload` on the backup bucket |
| `MoodleSecretsRead` (inline) | `ssm:GetParameter(s)` on `parameter/moodle/*`, and `kms:Decrypt` on the key used for the SecureStrings |
| `Route53DnsUpdate` (inline) | `route53:ChangeResourceRecordSets` on the `learn.basilicabio.org` hosted zone only |

The deployed `S3BackupAccess` was generated with the visual editor and is broader than the list above; replace it with the minimal version when convenient.

### Parameter Store (`/moodle/`)

| Name | Type | Used by |
|---|---|---|
| `/moodle/db-password` | SecureString | `restore` (Moodle's DB user) |
| `/moodle/backup-user-password` | SecureString | `restore` (creates `BACKUP_USER`), `promote` (`.my.cnf`) |
| `/moodle/route53-zone-id` | String | `promote`, `update-dns.sh` |
| `/moodle/ops-email` | String | `promote` (Let's Encrypt contact) |
| `/moodle/theme-deploy-key` | SecureString, optional | `bake.sh`, only if the repository becomes private |

### Route 53

- `basilicabio.org` (parent zone) delegates `learn.basilicabio.org` with an NS record to a separate child zone.
- The child zone holds one A record, TTL 60. The instance can only change that zone, which is why it is separate.
- No Elastic IP, so the public IP changes on stop/start. `update-dns.service` runs `/opt/dns/update-dns.sh` at boot and upserts the A record to the instance's current public IP, reading the zone ID from Parameter Store. Source: `moodle-provisioning/files/update-dns.sh`. The image ships it disabled; `promote` enables it. Check with `journalctl -u update-dns`.

### HTTPS

`promote` runs `certbot --apache -d learn.basilicabio.org --redirect` once the name resolves to the instance (HTTP-01 challenge on port 80). Renewal is automatic through `certbot.timer` (`systemctl list-timers certbot.timer`); test with `sudo certbot renew --dry-run`. Certificates do not move between instances; each new production instance requests its own (see the rate-limit note in [R3](#r3--deploy-an-image-to-production)).

---

## Part 5 — Reference

### Customization inventory

19 non-core components in 10 download units: 9 third-party, plus our theme.

| Family | Components | Version | Notes |
|---|---|---|---|
| Certificates | `tool_certificate`, `mod_coursecertificate`, 9 `certificateelement_*` | 5.0.8 (2026060900) | Elements ship inside `tool_certificate` |
| Embed questions | `filter_embedquestion` 2.6, `tiny_embedquestion` 1.3, `report_embedquestion` 2.0, `quiz_answersheets` v1.6 | 2025061000–2026061600 | Interdependent; update together |
| Custom pages | `local_page` v1.0.10 | 2026050809 | |
| Nav buttons | `block_navbuttons` 4.1.0.3 | 2026042400 | |
| H5P question import | `qformat_h5p` 1.0.8 | 2020071513 | **Watch item:** no release since 2020; likeliest to block a major upgrade. H5P itself is core and not at risk |
| **Theme** | **`theme_academi`** | v5.1 (2025121800) | **Ours:** vendor Academi v5.1 + Basilica changes, in `basilicabio-theme/` |

All plugins' `requires` are satisfied by Moodle 5.1. `requires` is only a minimum; it does not say a plugin works on a later major.

### Version & support timeline

- Image: Moodle **5.1.10** (released 2026-12-07). Production (Bitnami): 5.1.3.
- 5.1 general support ended 2026-10-05; **security support ends 2027-04-19**.
- **5.3 LTS** released 2026-10-05; supported to October 2029. The target for the next major.
- 5.2 security support ends October 2027; skipped.
- Expect third-party plugins to lag a new major by a couple of months (Academi's 5.1 release came about two months after 5.1).

To read the version on a site: `SELECT name, value FROM mdl_config WHERE name IN ('version','release','branch');`

### Theme notes

- **Fork point:** vendor Academi v5.1 (`2025121800`), github.com/lmsace/academi tag `v5.1`, stored in our repository as commit `695db7a`. The Basilica delta on top of it is commit `d0582b4` plus later theme commits: 16 files modified, 35 added (mostly fonts), none deleted.
- **Decision:** keep tracking upstream Academi; do not rename to a Basilica-owned theme. The upstream v5.1→v5.2 conflict surface was small (`classes/output/core/course_renderer.php`, `scss/standard.scss`, `scss/typography.scss`).
- **Settings live in the database, assets in moodledata.** There is no UI-entered SCSS (`customcss` and `presetfiles` empty). The logo, footer logo and favicon are an uploaded `BB-logo.png` stored in moodledata, so they travel with backups, not with the image. Copies are in `basilicabio-theme/db-assets/`, with the settings in `db-settings.sql` (neither is installed into the web root).
- **Host-relative font URLs** (`lib.php`, 2026-07-12): exists because the site used to answer on more than one hostname, and absolute font URLs then became cross-origin. After cutover the site has one canonical HTTPS name, so the patch is no longer needed, but it is harmless. Keep it unless an upstream merge makes it awkward, and do not remove it without knowing why it exists.

#### Theme risk register

Check these on every theme change and every Moodle major:

- **`amd/build/theme.min.js` is older than `amd/src/theme.js`** (found 2026-12-11). Moodle serves the build, so production runs older JavaScript than the source: the user menu's Messages item, its divider handling, and one selector differ. A rebuild changes behaviour, so rebuild only together with a check of the user menu (Messages and Notifications items) on a validation instance.
- `templates/core/user_menu.mustache` overrides a **core** template. When core changes its template, ours goes stale without any error.
- Basilica's SCSS targets markup in vendor templates it did not change (`.top-header-inner`, `.drawer-left`, `.que .formulation`, …). An upstream rename makes the styling silently stop applying, so a clean merge is not enough: compare the pages visually.

### CI

`.github/workflows/moodle-ci.yml` runs `moodle-plugin-ci` against the theme on Moodle 5.1 (`MOODLE_501_STABLE`, PHP 8.3, MariaDB 11) on every push. Blocking: PHP lint, copy/paste and mess detectors, PHPDoc, plugin validation, upgrade savepoints, Mustache lint, PHPUnit and Behat (the theme has no tests of its own). Report-only (`continue-on-error`): **Moodle Code Checker** and **Grunt**, because vendor Academi v5.1 itself fails both (354 code-style errors; 22 `!important` stylelint errors), and fixing that would mean reformatting upstream files and conflicting with every upstream merge. Don't add new findings to them.

Run it locally with [act](https://github.com/nektos/act) and the runner image in `.github/act/Dockerfile` (it adds what GitHub's runner has and act's image lacks):

```bash
docker build -t local/act-ubuntu:24.04-moodle .github/act
act push -W .github/workflows/moodle-ci.yml -P ubuntu-24.04=local/act-ubuntu:24.04-moodle --pull=false
```

### Useful links

- Moodle security announcements — https://security.moodle.org/
- Moodle releases and support windows — https://moodledev.io/general/releases
- Moodle upgrading — https://docs.moodle.org/501/en/Upgrading
- Moodle 5.1 requirements — https://moodledev.io/docs/5.1/gettingstarted/requirements
- Moodle 5.1 `public/` restructure — https://moodledev.io/general/projects/directoryrestructure
- Ubuntu Security Notices — https://ubuntu.com/security/notices
- MariaDB repository setup (script checksums) — https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/mariadb-package-repository-setup-and-usage
- AWS Session Manager — https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-getting-started.html
- AWS EBS — modify a volume — https://docs.aws.amazon.com/ebs/latest/userguide/ebs-modify-volume.html
- Academi theme - https://github.com/lmsace/academi/releases

---

## Appendix A — STALE: Bitnami Legacy Reference

> ⚠️ **STALE after cutover.** This applies only to the old Bitnami instance (`ip-172-31-54-96`), which stays in production until [Part 2](#part-2--cutover-from-bitnami-one-time-pending) is done and is then stopped and terminated. Never use it for new instances. Delete this appendix when the Bitnami instance is terminated.

### Paths and commands

| Item | Bitnami | Self-managed |
|---|---|---|
| Moodle code | `/bitnami/moodle/` (web root `public/`) | `/var/www/moodle/` |
| `config.php` | `/bitnami/moodle/config.php` | `/var/www/moodle/config.php` |
| Moodledata | `/bitnami/moodledata/` | `/var/moodledata/` |
| Theme | `/bitnami/moodle/public/theme/academi/` | `/var/www/moodle/public/theme/academi/` |
| File owner | `daemon:daemon` | `root:root` (code), `www-data` (moodledata) |
| PHP binary | `/opt/bitnami/php/bin/php` | `/usr/bin/php` |
| Database / client | `bitnami_moodle`, `/opt/bitnami/mariadb/bin/mariadb` | `moodle`, `/usr/bin/mariadb` |
| MariaDB version | 12.2.2 | 12.3 LTS |
| Apache config | `/opt/bitnami/apache/conf/` | `/etc/apache2/` |
| Certificates | `/opt/bitnami/apache/conf/bitnami/certs/` (`bncert-tool`) | `/etc/letsencrypt/` (certbot) |
| Service control | `sudo /opt/bitnami/ctlscript.sh status \| restart apache \| restart mariadb` | `sudo systemctl … apache2 / mariadb` |

- **Database shell:** `/opt/bitnami/mariadb/bin/mariadb -u root -p bitnami_moodle`. The root password is the Moodle admin password unless changed separately.
- **List the non-core plugins:**
  ```bash
  sudo -u daemon /opt/bitnami/php/bin/php -r '
  define("CLI_SCRIPT", true); require "/bitnami/moodle/config.php";
  foreach (core_plugin_manager::instance()->get_plugins() as $ps)
    foreach ($ps as $p) if (!$p->is_standard())
      echo $p->component, " ", $p->versiondisk, " ", $p->release, "\n";' | sort
  ```
  (Backups now include this list as `plugins.txt`.)
- **Backups** run from root's crontab at 02:00 with the same dual-stack `/opt/backup/backup_moodle.sh`, which detects Bitnami by `/bitnami/moodle` and needs `/opt/backup/.my.cnf`. The root filesystem is only 9.7 GB (`/` and `/bitnami` share it); keep an eye on it.
- **TLS:** `sudo /opt/bitnami/bncert-tool` (domain `learn.basilicabio.org`, no `www`, redirect on). Renewal is a cron job the tool created.
- **Debugging is on in production:** `config.php` sets `$CFG->debug = E_ALL` and `$CFG->debugdisplay = 1`, which shows stack traces to visitors. Not worth fixing before cutover; the new stack writes `config.php` with debugging off.
- Do not upgrade Moodle on this instance. Bitnami no longer maintains the image; the way off is the cutover.

---

## Appendix B — STALE: Migration History

> ⚠️ **STALE — history, not instructions.** Kept to explain why things are the way they are. The current procedures are in Parts 1–4.

### September–December 2026: building the self-managed stack

**Why:** Bitnami deprecated its Moodle AMIs, leaving production on an image nobody maintains. Decision: build our own image from scripts in git, so it can always be rebuilt.

**Phase 0 — inventory (Sept 2026).**
- *Theme extraction (2026-09-23).* The live theme matched vendor Academi v5.1 byte-for-byte in `version.php`. The live tree uses CRLF line endings and vendor uses LF; without `--strip-trailing-cr` every file seemed to differ, which invalidated a first comparison. The repository was built as: `.gitattributes` (normalise to LF) first, then pristine vendor v5.1 (`695db7a`), then the Basilica delta (`d0582b4`), then the database settings and assets (`b6cf2da`). `4f637e7` (2026-09-24) replaced hardcoded `beta.basilicabio.org` links with `https://basilicabio.org`. The theme moved to `basilicabio-theme/` and the provisioning scripts joined the repository on 2026-12-11 (`c33dc2d`, `04a65f0`).
- *`CHANGESBYBB.md` is incomplete:* it covers 2026-03-15 to 2026-04-14; the 2026-07-12 `lib.php` font fix has no entry. `grep -r 'Changes by @bb'` finds every annotated edit.
- *Plugin manifest (2026-09-25):* built with `make-manifest.py` from production's exact versions. The "for Moodle 5.2+" labels on two embed-question plugins were wrong; their code requires 5.1 and 4.4.
- *Restore path proven (2026-09-25)* with a stock 5.1.3 test image.

**Images.**
- v11, `basilicabio-moodle-5.1.7-20261002-v11`: first full image. Restore of the 2026-09-25 backup upgraded 5.1.3 → 5.1.7; browser checks passed on 2026-10-05.
- v14, `…-5.1.10-20261210-v14`: Moodle 5.1.10, new MariaDB repo-setup checksum. First restore that ran the `plugins.txt` comparison (19/19 matched).
- v15–v16: fixes from *Security checks* — Apache rules returning 404 for internal files (`tests/`, `environment.xml`, `db/*.xml`, readmes, upgrade notes, composer/phpunit files), and the code tree made root-owned (`public/config.php` had been writable by PHP). v16 passed with no manual fixes.
- v17, `basilicabio-moodle-5.1.10-20261211-v17`: `BACKUP_USER` grants fixed. Passed the backup cycle (backup `validation/moodle-full-backup-2026-12-11_20-23-08.tar` restored onto a fresh instance).
- v18, `basilicabio-moodle-5.1.10-20261211-v18` (baked 2026-12-11 from the release archive, commit `8c877e1`): `bake.sh` installs the theme from `basilicabio-theme/` and refuses to put provisioning files in the web root. Theme content identical to v17. Not validated separately; the cutover restore is its first restore. The v17 image has been deregistered.

**Incidents and lessons.**
- *Production backups failed 2026-09-26 → 2026-10-05.* The new-stack backup script, installed on the Bitnami host, called `/usr/bin/mariadb-dump`, which Bitnami doesn't have, and logged only "dump failed". Fixed by the dual-stack script, which logs the reason. Nine days of backups are missing. Lesson: check the backup log weekly.
- *Restore onto an 8 GB volume failed* with "table is full" (2026-12-10). Lesson: 30 GiB for restore instances.
- *`BACKUP_USER` with only `SELECT, LOCK TABLES` could not dump `mysql.user`* (a view) on MariaDB 12.3 (2026-12-11). Found only because the backup cycle was tested before cutover.
- *PHP2SHELL (2026-10-21):* fixed by Ubuntu's `8.3.6-0ubuntu0.24.04.13`; images from v14 on include it. Lesson: check package versions, not `php -v`.

**Approaches considered and dropped.**
- *Packer:* not needed; `bake.sh` on a stock instance plus *Create image* is enough at this scale.
- *In-place upgrades:* replaced by blue/green deploys of a new image. The old manual restore and in-place upgrade procedures (`chown -R www-data` on the code tree, copying the theme over by hand) contradict the root-owned code tree and were removed.
- *Manual setup of the backup user, backup script, cron and DNS updater:* now done by `bake.sh`, `moodle-restore.sh restore` and `promote`. The old manual `GRANT` was missing privileges.
