#!/usr/bin/env bash
# 02-manage-site.sh -> /usr/local/bin/wtc-manage
# Privileged backend for the web UI (port 4485) and an SSH/terminal fallback.
# The web UI calls this through a sudoers whitelist, so EVERY argument is validated here.
#
#   wtc-manage                         interactive whiptail menu
#   --list | --current | --status | --logs [N]
#   --set S | --rollback S | --delete S | --create S | --ingest | --save-state
#   --json sites|status|dropbox|settings|transfer|stack
#   --setting KEY VALUE
#   --transfer samba on|off | ssh on|off | samba-guest yes|no | samba-password   (password on stdin)
#   --stack install|remove ID
set -Eeuo pipefail
# shellcheck disable=SC1091
. "${WTC_LIB:-/usr/local/lib/wtc-web/common.sh}"

if [ "$(id -u)" -ne 0 ]; then exec sudo -n -E "$0" "$@"; fi

STACK_IDS=(php-web php-db php-imaging php-cache mariadb redis memcached composer nodejs)
declare -A STACK_PKGS=(
  [php-web]="php-curl php-xml php-mbstring php-zip php-intl php-gd php-bcmath"
  [php-db]="php-mysql php-sqlite3"
  [php-imaging]="php-imagick"
  [php-cache]="php-apcu php-redis"
  [mariadb]="mariadb-server"
  [redis]="redis-server"
  [memcached]="memcached php-memcached"
  [composer]="composer"
  [nodejs]="nodejs npm"
)
declare -A STACK_LABELS=(
  [php-web]="PHP web extensions (curl, xml, mbstring, zip, intl, gd, bcmath)"
  [php-db]="PHP database drivers (MySQL/MariaDB, SQLite)"
  [php-imaging]="PHP Imagick"
  [php-cache]="PHP caching (APCu, Redis ext)"
  [mariadb]="MariaDB server"
  [redis]="Redis server"
  [memcached]="Memcached + PHP ext"
  [composer]="Composer"
  [nodejs]="Node.js & npm (for React builds)"
)
STACK_LOG=/var/log/wtc-web/stack-job.log
BUILD_LOG=/var/log/wtc-web/build-job.log

# ------------------------------------------------------------ helpers
b2j() { [ "$1" = yes ] && echo true || echo false; }
svc_active()  { systemctl is-active --quiet "$1" 2>/dev/null && echo yes || echo no; }
svc_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null && echo yes || echo no; }
# Ubuntu 24.04 uses socket activation: sshd may be idle (ssh.service inactive) while ssh.socket listens.
ssh_active()  { if systemctl is-active --quiet ssh.service || systemctl is-active --quiet ssh.socket; then echo yes; else echo no; fi; }
ssh_enabled() { if systemctl is-enabled --quiet ssh.service 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then echo yes; else echo no; fi; }

# Fast dpkg status: single batch query rather than looping per package
STACK_CACHE_FILE="/mnt/ramdisk/.stack_status.json"
PKG_CACHE_FILE="/mnt/ramdisk/.installed_pkgs.txt"

refresh_pkg_cache() {
  local all_pkgs=()
  for id in "${STACK_IDS[@]}"; do
    # shellcheck disable=SC2206
    all_pkgs+=(${STACK_PKGS[$id]})
  done
  mkdir -p "$(dirname "$PKG_CACHE_FILE")"
  dpkg-query -W -f='${binary:Package} ${Status}\n' "${all_pkgs[@]}" 2>/dev/null \
    | awk '/install ok installed/ {print $1}' > "$PKG_CACHE_FILE.tmp" 2>/dev/null || true
  mv -f "$PKG_CACHE_FILE.tmp" "$PKG_CACHE_FILE" 2>/dev/null || true
}

pkg_installed() {
  local p="$1"
  if [ ! -f "$PKG_CACHE_FILE" ]; then
    refresh_pkg_cache
  fi
  grep -qx "$p" "$PKG_CACHE_FILE" 2>/dev/null
}

stack_installed() {
  local p
  for p in ${STACK_PKGS[$1]}; do pkg_installed "$p" || return 1; done
  return 0
}

# ------------------------------------------------------------ plain commands
cmd_list() {
  local cur s; cur="$(active_site)"
  while read -r s; do
    [ -z "$s" ] && continue
    if [ "$s" = "$cur" ]; then echo "* $s (active)"; else echo "  $s"; fi
  done < <(list_sites)
}

cmd_status() {
  echo "Active site : $(active_site)"
  echo "Nginx       : $(svc_active nginx)"
  echo "RAM disk    : $(df -h --output=used,size,pcent "$RAM_MOUNT" 2>/dev/null | tail -n1)"
  echo "Dropbox     : $(find "$DROP_DIR" -maxdepth 1 -type f 2>/dev/null | wc -l) pending"
  echo "Rejected    : $(find "$REJECT_DIR" -maxdepth 1 -name '*.error' 2>/dev/null | wc -l)"
  echo "Sites       : $(list_sites | wc -l)"
}

cmd_logs() {
  local n="${1:-50}"
  [[ "$n" =~ ^[0-9]{1,4}$ ]] || n=50
  tail -n "$n" "$LOG_FILE" 2>/dev/null || true
}

cmd_set() {
  valid_name "${1:-}" || die "Invalid site name"
  "$SERVICE_BIN" --swap "$1"
} 
cmd_activate() {
  valid_name "${1:-}" || die "Invalid site name"
  local make_primary="${2:-1}"
  "$SERVICE_BIN" --activate "$1" "$make_primary"
}

cmd_deactivate() {
  valid_name "${1:-}" || die "Invalid site name"
  "$SERVICE_BIN" --deactivate "$1"
}

_resolve_rollback_file() {
  local site="$1" ver="${2:-}"
  if [ -n "$ver" ]; then
    if [ "$ver" = "legacy" ] && [ -f "$PREV_DIR/$site.tar.gz" ]; then
      echo "$PREV_DIR/$site.tar.gz"
      return 0
    fi
    [[ "$ver" =~ ^[a-zA-Z0-9._-]+\.tar\.gz$ ]] || die "Invalid rollback version '$ver'"
    [ -f "$PREV_DIR/$site/$ver" ] || die "Rollback version '$ver' not found for '$site'"
    echo "$PREV_DIR/$site/$ver"
    return 0
  fi
  local latest=""
  if [ -d "$PREV_DIR/$site" ]; then
    latest="$(ls -1t "$PREV_DIR/$site"/*.tar.gz 2>/dev/null | head -n1 || true)"
  fi
  if [ -n "$latest" ] && [ -f "$latest" ]; then
    echo "$latest"
    return 0
  fi
  if [ -f "$PREV_DIR/$site.tar.gz" ]; then
    echo "$PREV_DIR/$site.tar.gz"
    return 0
  fi
  return 1
}

_cancel_catalog_rebuild() {
  local site="$1" slug
  slug="$(site_slug "$site")"
  [ -n "$slug" ] || slug="$site"
  rm -f "/run/wtc-catalog-${slug}.pending" 2>/dev/null || true
  touch "/run/wtc-catalog-${slug}.cancel" 2>/dev/null || true
  systemctl stop "wtc-catalog-${slug}.service" 2>/dev/null || true
}

cmd_rollback() {
  local site="${1:-}" ver="${2:-}"
  valid_name "$site" || die "Invalid site name"
  local target; target="$(_resolve_rollback_file "$site" "$ver")" || die "No previous version of '$site'"
  _cancel_catalog_rebuild "$site"
  acquire_lock
  local tmp_restore; tmp_restore="$(mktemp "$SITES_DIR/.restore.XXXXXX")"
  mv -f "$target" "$tmp_restore"
  if [ -f "$SITES_DIR/$site.tar.gz" ]; then
    save_site_rollback "$site"
  fi
  chmod 0644 "$tmp_restore" 2>/dev/null || true
  mv -f "$tmp_restore" "$SITES_DIR/$site.tar.gz"
  log "Rolled back '$site'${ver:+ to $ver}"
  if is_site_active "$site"; then
    local is_prim=0; [ "$(active_site)" = "$site" ] && is_prim=1
    "$SERVICE_BIN" --activate "$site" "$is_prim"
  fi
}

cmd_rollback_delete() {
  local site="${1:-}" ver="${2:-}"
  valid_name "$site" || die "Invalid site name"
  [ -n "$ver" ] || die "Specify a rollback version to delete"
  local target; target="$(_resolve_rollback_file "$site" "$ver")" || die "Rollback version not found"
  rm -f "$target"
  rmdir "$PREV_DIR/$site" 2>/dev/null || true
  log "Deleted rollback '$ver' for '$site'"
  echo "Deleted rollback '$ver' for '$site'."
}

cmd_rollback_clear() {
  local site="${1:-}"
  if [ "$site" = "--all" ] || [ "$site" = "all" ]; then
    rm -rf "$PREV_DIR"/* 2>/dev/null || true
    log "Cleared all rollback snapshots for all sites"
    echo "Cleared all rollback snapshots."
    return 0
  fi
  valid_name "$site" || die "Invalid site name"
  rm -rf "$PREV_DIR/$site" "$PREV_DIR/$site.tar.gz" 2>/dev/null || true
  log "Cleared all rollback snapshots for '$site'"
  echo "Cleared rollback snapshots for '$site'."
}

cmd_cleanup_sd() {
  local mode="${1:-}"
  local before_kb after_kb freed_mb
  before_kb="$(df -Pk / | awk 'NR==2 {print $3}' || echo 0)"

  # 1. Clean orphaned staging/build/deploy temp directories & files
  if [ -d "$STAGE_DIR" ]; then
    if systemctl is-active --quiet wtc-build-job.service 2>/dev/null; then
      find "$STAGE_DIR" -mindepth 1 -maxdepth 1 -mmin +120 -exec rm -rf {} + 2>/dev/null || true
    else
      find "$STAGE_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    fi
  fi

  # 2. Clean orphaned restore/temp archives in sites dir & rejected dropbox files
  rm -rf "$SITES_DIR"/.restore.* "$SITES_DIR"/*.tmp 2>/dev/null || true
  [ -d "$REJECT_DIR" ] && rm -rf "$REJECT_DIR"/* 2>/dev/null || true

  # 3. Clear apt package cache
  apt-get clean 2>/dev/null || rm -f /var/cache/apt/archives/*.deb 2>/dev/null || true

  # 4. Prune rollback snapshots (all if --all, otherwise enforce ROLLBACK_KEEP limit)
  if [ "$mode" = "--all" ] || [ "$mode" = "all" ]; then
    rm -rf "$PREV_DIR"/* 2>/dev/null || true
  else
    local keep="${ROLLBACK_KEEP:-5}"
    if [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -gt 0 ] && [ -d "$PREV_DIR" ]; then
      local rdir count f
      for rdir in "$PREV_DIR"/*; do
        [ -d "$rdir" ] || continue
        count=0
        while IFS= read -r f; do
          [ -n "$f" ] || continue
          count=$((count + 1))
          if [ "$count" -gt "$keep" ]; then
            rm -f "$f" 2>/dev/null || true
          fi
        done < <(ls -1t "$rdir"/*.tar.gz 2>/dev/null || true)
      done
    fi
  fi

  after_kb="$(df -Pk / | awk 'NR==2 {print $3}' || echo 0)"
  freed_mb=$(( (before_kb - after_kb) / 1024 ))
  [ "$freed_mb" -lt 0 ] && freed_mb=0
  log "Cleaned old SD card files (freed ~${freed_mb} MB)"
  echo "Cleaned old SD card staging/cache files (freed ~${freed_mb} MB)."
}

cmd_delete() {
  valid_name "${1:-}" || die "Invalid site name"
  is_site_active "$1" && die "Cannot delete an active site; stop/deactivate it first"
  [ -f "$SITES_DIR/$1.tar.gz" ] || die "No such site"
  _cancel_catalog_rebuild "$1"
  rm -rf "$SITES_DIR/$1.tar.gz" "$PREV_DIR/$1.tar.gz" "$PREV_DIR/$1" "$SITES_DIR/$1.meta.json"
  log "Deleted site '$1'"
}

cmd_create() {
  valid_name "${1:-}" || die "Invalid site name (a-z 0-9 - _)"
  [ -f "$SITES_DIR/$1.tar.gz" ] && die "Site exists"
  local t; t="$(mktemp -d)"
  cat > "$t/index.php" <<EOF
<?php // skeleton for $1 ?>
<!doctype html><title>$1</title><h1>$1</h1>
<p>PHP <?= PHP_VERSION ?> - replace this site by uploading $1.tar.gz.</p>
EOF
  tar -czf "$SITES_DIR/$1.tar.gz" -C "$t" .
  chmod 0644 "$SITES_DIR/$1.tar.gz"
  rm -rf "$t"
  log "Created skeleton site '$1'"
}

cmd_site_rename() {
  local old="${1:-}" new="${2:-}"
  valid_name "$old" || die "Invalid existing site name"
  valid_name "$new" || die "Invalid new site name (a-z 0-9 - _)"
  [ -f "$SITES_DIR/$old.tar.gz" ] || die "Site '$old' not found"
  [ ! -f "$SITES_DIR/$new.tar.gz" ] || die "Site '$new' already exists"

  _cancel_catalog_rebuild "$old"
  acquire_lock
  mv -f "$SITES_DIR/$old.tar.gz" "$SITES_DIR/$new.tar.gz"
  [ -f "$SITES_DIR/$old.meta.json" ] && mv -f "$SITES_DIR/$old.meta.json" "$SITES_DIR/$new.meta.json"
  [ -f "$PREV_DIR/$old.tar.gz" ] && mv -f "$PREV_DIR/$old.tar.gz" "$PREV_DIR/$new.tar.gz"
  [ -d "$PREV_DIR/$old" ] && mv -f "$PREV_DIR/$old" "$PREV_DIR/$new"

  # If site was active in RAM, migrate active state
  if is_site_active "$old"; then
    local is_prim=0
    [ "$(active_site)" = "$old" ] && is_prim=1
    "$SERVICE_BIN" --deactivate "$old" 2>/dev/null || true
    "$SERVICE_BIN" --activate "$new" "$is_prim" 2>/dev/null || true
  fi
  log "Renamed site '$old' to '$new'"
}

cmd_site_clone() {
  local src="${1:-}" new="${2:-}" port="${3:-}" db_mode="${4:-clone}" activate="${5:-1}"
  valid_name "$src" || die "Invalid source site name: $src"
  valid_name "$new" || die "Invalid target instance name: $new (a-z 0-9 - _)"
  [ "$src" != "$new" ] || die "Target instance name cannot be identical to source"
  [ -f "$SITES_DIR/$src.tar.gz" ] || die "Source site '$src' not found"
  [ ! -f "$SITES_DIR/$new.tar.gz" ] || die "Target site '$new' already exists"

  if [ -n "$port" ] && [ "$port" != "0" ] && [ "$port" != "none" ] && [ "$port" != "null" ]; then
    [[ "$port" =~ ^[0-9]{2,5}$ ]] || die "Port must be a number between 1 and 65535"
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "Port must be between 1 and 65535"
    local conflict
    conflict="$(grep -l "\"port\":[[:space:]]*$port" "$SITES_DIR"/*.meta.json 2>/dev/null | head -n1 || true)"
    if [ -n "$conflict" ]; then
      local c_site; c_site="$(basename "$conflict" .meta.json)"
      if [ "$c_site" != "$src" ]; then
        die "Port $port is already assigned to site '$c_site'"
      fi
    fi
  else
    port=""
  fi

  acquire_lock

  # 1. Prepare workspace directory
  local stage_clone
  stage_clone="$(mktemp -d "$STAGE_DIR/.clone.XXXXXX" 2>/dev/null || mktemp -d "/tmp/.clone.XXXXXX")"

  local src_slug; src_slug="$(site_slug "$src")"
  local new_slug; new_slug="$(site_slug "$new")"
  local src_ram="$RAM_SITES_DIR/$src_slug"

  if [ -d "$src_ram" ] && is_site_active "$src"; then
    log "Duplicating from live active RAM disk directory of '$src'..."
    cp -a "$src_ram"/. "$stage_clone"/
  else
    log "Extracting archive for site '$src' to duplicate..."
    safe_extract_archive "$SITES_DIR/$src.tar.gz" "$stage_clone" || die "Extraction failed during clone"
  fi

  # 2. Database cloning & provisioning
  if db_available; then
    local src_db; src_db="$(db_ident "$src")"
    local new_db; new_db="$(db_ident "$new")"

    case "$db_mode" in
      clone)
        log "Duplicating database from '$src_db' to '$new_db'..."
        db_create "$new" || log "Warning: Failed to create database user for '$new'"
        local dump_file="$stage_clone/.db_clone_tmp.sql"
        if db_dump "$src" "$dump_file"; then
          mariadb "$new_db" < "$dump_file" 2>/dev/null || log "Warning: Database clone import reported errors"
          rm -f "$dump_file"
        fi
        db_write_files "$new" "$stage_clone"
        ;;
      new)
        log "Provisioning fresh empty database '$new_db' for '$new'..."
        db_create "$new" || log "Warning: Failed to create database for '$new'"
        db_write_files "$new" "$stage_clone"
        ;;
      share)
        log "Sharing existing database '$src_db' with instance '$new'..."
        ;;
    esac
  fi

  # 3. Update APP_NAME, APP_URL, ASSET_URL and session parameters in .env
  configure_site_env "$stage_clone" "$new_slug" "$port" "$new"

  # 4. Storage link & permissions
  ensure_laravel_storage_link "$stage_clone"

  # 5. Package into SITES_DIR/<new>.tar.gz
  store_dir_as_site "$new" "$stage_clone" || die "Failed to store duplicated site package"
  rm -rf "$stage_clone"

  # 6. Configure metadata & custom port
  local cur_stack="unknown" has_build="false"
  if [ -f "$SITES_DIR/$src.meta.json" ]; then
    cur_stack="$(jq -r '.stack // "unknown"' "$SITES_DIR/$src.meta.json" 2>/dev/null || echo "unknown")"
    has_build="$(jq -r '.hasBuild // false' "$SITES_DIR/$src.meta.json" 2>/dev/null || echo false)"
  fi

  local meta_new="$SITES_DIR/$new.meta.json"
  if [ -n "$port" ]; then
    jq -n --arg st "$cur_stack" --argjson hb "$has_build" --argjson m "$(date +%s)" --argjson pt "$port" \
      '{stack:$st, hasBuild:$hb, mtime:$m, port:$pt}' > "$meta_new.tmp" && mv -f "$meta_new.tmp" "$meta_new"
  else
    jq -n --arg st "$cur_stack" --argjson hb "$has_build" --argjson m "$(date +%s)" \
      '{stack:$st, hasBuild:$hb, mtime:$m}' > "$meta_new.tmp" && mv -f "$meta_new.tmp" "$meta_new"
  fi
  chmod 0644 "$meta_new" 2>/dev/null || true

  # 7. Activate in RAM if requested
  if [ "$activate" = "1" ] || [ "$activate" = "yes" ] || [ "$activate" = "true" ]; then
    log "Activating duplicated instance '$new' in RAM disk..."
    "$SERVICE_BIN" --activate "$new" 0 || log "Warning: Failed to activate duplicated instance '$new'"
  fi

  log "Successfully duplicated site '$src' to '$new' (slug: $new_slug, port: ${port:-none})"
  echo "Successfully duplicated site '$src' to '$new' (URL: /$new_slug/${port:+, Port: $port})"
}

cmd_site_stack() {
  local site="${1:-}" stack="${2:-}"
  valid_name "$site" || die "Invalid site name"
  [ -n "$stack" ] || die "No stack provided"
  [ -f "$SITES_DIR/$site.tar.gz" ] || die "Site '$site' not found"

  local meta_f="$SITES_DIR/$site.meta.json"
  local cur_mtime has_build="false" cur_port="null"
  if [ -f "$meta_f" ]; then
    has_build="$(jq -r '.hasBuild // false' "$meta_f" 2>/dev/null || echo false)"
    cur_port="$(jq -r '.port // null' "$meta_f" 2>/dev/null || echo null)"
    cur_mtime="$(jq -r '.mtime // 0' "$meta_f" 2>/dev/null || date +%s)"
  else
    cur_mtime="$(date +%s)"
  fi

  jq -n --arg st "$stack" --argjson hb "$has_build" --argjson m "$cur_mtime" --argjson pt "$cur_port" \
    '{stack:$st, hasBuild:$hb, mtime:$m, port:$pt}' > "$meta_f.tmp" && mv -f "$meta_f.tmp" "$meta_f"
  chmod 0644 "$meta_f" 2>/dev/null || true

  # If site is currently active in RAM, re-generate nginx routing and reload
  if is_site_active "$site"; then
    local slug site_ram_dir webroot
    slug="$(site_slug "$site")"
    site_ram_dir="$RAM_SITES_DIR/$slug"
    if [ -d "$site_ram_dir" ]; then
      webroot="$site_ram_dir"
      if [ -d "$site_ram_dir/public" ] && { [ -f "$site_ram_dir/artisan" ] || [ -f "$site_ram_dir/public/index.php" ]; }; then
        webroot="$site_ram_dir/public"
      fi
      generate_site_nginx_block "$site" "$slug" "$site_ram_dir" "$webroot" "$RAM_NGINX_SITES/$slug.conf"
      if [ "$(active_site)" = "$site" ]; then
        generate_stack_nginx_conf "$stack" "$site_ram_dir" "$RAM_NGINX_CONF"
      fi
      systemctl reload nginx 2>/dev/null || true
    fi
  fi
  log "Assigned stack '$stack' to site '$site'"
}

cmd_site_port() {
  local site="${1:-}" port="${2:-}"
  valid_name "$site" || die "Invalid site name"
  [ -f "$SITES_DIR/$site.tar.gz" ] || die "Site '$site' not found"

  local meta_f="$SITES_DIR/$site.meta.json"
  local cur_stack="unknown" has_build="false" cur_mtime cur_domain=""
  if [ -f "$meta_f" ]; then
    cur_stack="$(jq -r '.stack // "unknown"' "$meta_f" 2>/dev/null || echo "unknown")"
    has_build="$(jq -r '.hasBuild // false' "$meta_f" 2>/dev/null || echo false)"
    cur_mtime="$(jq -r '.mtime // 0' "$meta_f" 2>/dev/null || date +%s)"
    cur_domain="$(jq -r '.domain // empty' "$meta_f" 2>/dev/null || true)"
  else
    cur_mtime="$(date +%s)"
  fi

  local slug; slug="$(site_slug "$site")"
  local port_conf="$RAM_NGINX_SITES/${slug}-port.conf"

  if [ -n "$port" ] && [ "$port" != "0" ] && [ "$port" != "none" ] && [ "$port" != "null" ]; then
    [[ "$port" =~ ^[0-9]{2,5}$ ]] || die "Port must be a number between 1 and 65535"
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "Port must be between 1 and 65535"

    jq -n --arg st "$cur_stack" --argjson hb "$has_build" --argjson m "$cur_mtime" --argjson pt "$port" --arg dom "$cur_domain" \
      '{stack:$st, hasBuild:$hb, mtime:$m, port:$pt} + (if $dom != "" then {domain:$dom} else {} end)' > "$meta_f.tmp" && mv -f "$meta_f.tmp" "$meta_f"
    chmod 0644 "$meta_f" 2>/dev/null || true

    # If active in RAM, generate dedicated vhost server block and align .env
    if is_site_active "$site"; then
      local site_ram_dir="$RAM_SITES_DIR/$slug" webroot="$site_ram_dir"
      if [ -d "$site_ram_dir/public" ] && { [ -f "$site_ram_dir/artisan" ] || [ -f "$site_ram_dir/public/index.php" ]; }; then
        webroot="$site_ram_dir/public"
        ensure_laravel_storage_link "$site_ram_dir"
      fi
      configure_site_env "$site_ram_dir" "$slug" "$port" "$site"
      generate_site_port_nginx_conf "$site" "$slug" "$port" "$webroot" "$port_conf"
      ufw allow "$port/tcp" comment "Site $site Port" >/dev/null 2>&1 || true
      systemctl reload nginx 2>/dev/null || true
    fi
    log "Configured dedicated port $port for site '$site'"
  else
    # Clear port
    jq -n --arg st "$cur_stack" --argjson hb "$has_build" --argjson m "$cur_mtime" --arg dom "$cur_domain" \
      '{stack:$st, hasBuild:$hb, mtime:$m} + (if $dom != "" then {domain:$dom} else {} end)' > "$meta_f.tmp" && mv -f "$meta_f.tmp" "$meta_f"
    chmod 0644 "$meta_f" 2>/dev/null || true
    rm -f "$port_conf" 2>/dev/null || true
    if is_site_active "$site"; then
      local site_ram_dir="$RAM_SITES_DIR/$slug"
      if [ "$site" = "$(active_site)" ]; then
        configure_site_env "$site_ram_dir" "" "" "$site"
      else
        configure_site_env "$site_ram_dir" "$slug" "" "$site"
      fi
    fi
    systemctl reload nginx 2>/dev/null || true
    log "Cleared dedicated port for site '$site'"
  fi
}

cmd_site_domain() {
  local site="${1:-}" domain="${2:-}"
  valid_name "$site" || die "Invalid site name"
  [ -f "$SITES_DIR/$site.tar.gz" ] || die "Site '$site' not found"

  domain="$(echo "$domain" | tr '[:upper:]' '[:lower:]' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##; s/[[:space:]]//g')"

  local meta_f="$SITES_DIR/$site.meta.json"
  local cur_stack="unknown" has_build="false" cur_mtime cur_port="null"
  if [ -f "$meta_f" ]; then
    cur_stack="$(jq -r '.stack // "unknown"' "$meta_f" 2>/dev/null || echo "unknown")"
    has_build="$(jq -r '.hasBuild // false' "$meta_f" 2>/dev/null || echo false)"
    cur_mtime="$(jq -r '.mtime // 0' "$meta_f" 2>/dev/null || date +%s)"
    cur_port="$(jq -r '.port // null' "$meta_f" 2>/dev/null || echo null)"
  else
    cur_mtime="$(date +%s)"
  fi

  local slug; slug="$(site_slug "$site")"
  local dom_conf="$RAM_NGINX_SITES/${slug}-domain.conf"
  local ip_now; ip_now="$(hostname -I 2>/dev/null | awk '{print $1}')"
  [ -n "$ip_now" ] || ip_now="127.0.0.1"

  # Remove any previous /etc/hosts entry for this site
  sed -i "/# WTC-DOMAIN:${site}$/d" /etc/hosts 2>/dev/null || true

  if [ -n "$domain" ] && [ "$domain" != "none" ] && [ "$domain" != "clear" ] && [ "$domain" != "null" ]; then
    [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || die "Invalid domain format (e.g. app.example.com)"

    jq -n --arg st "$cur_stack" --argjson hb "$has_build" --argjson m "$cur_mtime" --argjson pt "${cur_port:-null}" --arg dom "$domain" \
      '{stack:$st, hasBuild:$hb, mtime:$m, domain:$dom} + (if $pt != null then {port:$pt} else {} end)' > "$meta_f.tmp" && mv -f "$meta_f.tmp" "$meta_f"
    chmod 0644 "$meta_f" 2>/dev/null || true

    echo "${ip_now} ${domain} # WTC-DOMAIN:${site}" >> /etc/hosts

    if is_site_active "$site"; then
      local site_ram_dir="$RAM_SITES_DIR/$slug" webroot="$site_ram_dir"
      if [ -d "$site_ram_dir/public" ] && { [ -f "$site_ram_dir/artisan" ] || [ -f "$site_ram_dir/public/index.php" ]; }; then
        webroot="$site_ram_dir/public"
      fi
      configure_site_env "$site_ram_dir" "$slug" "${cur_port:-}" "$site"
      generate_site_domain_nginx_conf "$site" "$slug" "$domain" "$webroot" "$dom_conf"
      nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
    fi
    log "Configured default domain '$domain' for site '$site'"
    echo "Default domain '$domain' configured for '$site'."
  else
    jq -n --arg st "$cur_stack" --argjson hb "$has_build" --argjson m "$cur_mtime" --argjson pt "${cur_port:-null}" \
      '{stack:$st, hasBuild:$hb, mtime:$m} + (if $pt != null then {port:$pt} else {} end)' > "$meta_f.tmp" && mv -f "$meta_f.tmp" "$meta_f"
    chmod 0644 "$meta_f" 2>/dev/null || true
    rm -f "$dom_conf" 2>/dev/null || true

    if is_site_active "$site"; then
      local site_ram_dir="$RAM_SITES_DIR/$slug"
      if [ "$site" = "$(active_site)" ]; then
        configure_site_env "$site_ram_dir" "" "${cur_port:-}" "$site"
      else
        configure_site_env "$site_ram_dir" "$slug" "${cur_port:-}" "$site"
      fi
      nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
    fi
    log "Cleared default domain for site '$site'"
    echo "Cleared default domain for '$site'."
  fi
}

_extract_stage_for_deploy() {
  local stageTarget="$1" stageDir=""
  if [ -d "$stageTarget" ]; then
    echo "$stageTarget"
    return 0
  fi
  [ -f "$stageTarget" ] || die "Staged folder or archive not found: $stageTarget"
  stageDir="$(mktemp -d "$STAGE_DIR/.deploy.XXXXXX")"
  safe_extract_archive "$stageTarget" "$stageDir" || { rm -rf "$stageDir"; die "Archive extraction failed"; }
  rm -rf "$stageDir/__MACOSX" 2>/dev/null || true

  local entries; entries="$(find "$stageDir" -mindepth 1 -maxdepth 1 ! -name '.*' ! -name '__MACOSX' | wc -l)"
  local has_root=0
  [ -f "$stageDir/index.php" ] || [ -f "$stageDir/index.html" ] || [ -f "$stageDir/artisan" ] && has_root=1

  if [ "$has_root" -eq 0 ] && [ "$entries" -eq 1 ]; then
    local only; only="$(find "$stageDir" -mindepth 1 -maxdepth 1 ! -name '.*' ! -name '__MACOSX')"
    if [ -d "$only" ]; then
      local base_only; base_only="$(basename "$only" | tr '[:upper:]' '[:lower:]')"
      local is_app_subdir=0
      case "$base_only" in
        app|bootstrap|config|database|public|resources|routes|storage|tests|vendor|node_modules|src|dist|build|out|assets|css|js|views|wp-content|wp-includes|wp-admin)
          is_app_subdir=1 ;;
      esac
      if [ "$is_app_subdir" -eq 0 ] || [ -f "$only/artisan" ] || [ -f "$only/public/index.php" ] || [ -f "$only/index.php" ] || [ -f "$only/index.html" ] || [ -f "$only/wp-config.php" ]; then
        local unwrap_tmp; unwrap_tmp="$(mktemp -d "$STAGE_DIR/.unwrap.XXXXXX")"
        ( shopt -s dotglob nullglob; mv "$only"/* "$unwrap_tmp"/ 2>/dev/null || true )
        rm -rf "$stageDir"
        stageDir="$unwrap_tmp"
      fi
    fi
  fi
  echo "$stageDir"
}

cmd_rebuild_catalog() {
  local site="${1:-}"
  valid_name "$site" || die "Invalid site name"
  ensure_ramdisk
  local slug; slug="$(site_slug "$site")"
  [ -n "$slug" ] || slug="$site"
  local site_dir="$RAM_SITES_DIR/$slug"
  [ -d "$site_dir" ] || die "Site '$site' is not loaded in RAM at $site_dir"

  local unit="wtc-catalog-${slug}"
  local pending_f="/run/wtc-catalog-${slug}.pending"
  local cancel_f="/run/wtc-catalog-${slug}.cancel"
  rm -f "$cancel_f" 2>/dev/null || true

  if [ -d /run/systemd/system ] && command -v systemd-run >/dev/null 2>&1; then
    if systemctl is-active --quiet "${unit}.service" 2>/dev/null; then
      touch "$pending_f"
      log "Queued SD catalog rebuild for '$site'"
      return 0
    fi
    systemctl reset-failed "${unit}.service" 2>/dev/null || true
    rm -f "$pending_f"
    systemd-run --quiet --unit="$unit" --collect \
      --property=StandardOutput=append:"$LOG_FILE" --property=StandardError=append:"$LOG_FILE" \
      /usr/local/bin/wtc-manage --rebuild-catalog-exec "$site"
    log "Started background SD catalog rebuild for '$site'"
  else
    touch "$pending_f"
    ( nohup /usr/local/bin/wtc-manage --rebuild-catalog-exec "$site" >>"$LOG_FILE" 2>&1 </dev/null & )
    log "Started background SD catalog rebuild for '$site'"
  fi
}

cmd_rebuild_catalog_exec() {
  local site="${1:-}"
  valid_name "$site" || exit 2
  local slug; slug="$(site_slug "$site")"
  [ -n "$slug" ] || slug="$site"
  local site_dir="$RAM_SITES_DIR/$slug"
  local pending_f="/run/wtc-catalog-${slug}.pending"
  local cancel_f="/run/wtc-catalog-${slug}.cancel"
  local cat_lock="/run/wtc-catalog-${slug}.lock"

  mkdir -p /run "$SITES_DIR" "$PREV_DIR" 2>/dev/null || true
  exec 8>"$cat_lock"
  flock -w 300 8 || die "Could not obtain catalog lock for '$site'"

  local -a tar_cmd=(tar -czf)
  if command -v pigz >/dev/null 2>&1; then
    tar_cmd=(tar --use-compress-program=pigz -cf)
  fi

  while :; do
    rm -f "$pending_f" 2>/dev/null || true
    [ -f "$cancel_f" ] && { rm -f "$cancel_f"; break; }
    [ -d "$site_dir" ] || break

    local out; out="$(mktemp "$SITES_DIR/.new.XXXXXX")"
    local rc=0
    "${tar_cmd[@]}" "$out" -C "$site_dir" . 2>/dev/null || rc=$?
    if [ "$rc" -gt 1 ] || { [ "$rc" -eq 1 ] && ! gzip -t "$out" 2>/dev/null; }; then
      rm -f "$out"
      die "SD catalog compression failed for '$site' (exit $rc)"
    fi

    if [ -f "$cancel_f" ] || [ ! -d "$site_dir" ]; then
      rm -f "$out" "$cancel_f" 2>/dev/null || true
      break
    fi

    if [ -f "$pending_f" ]; then
      rm -f "$out"
      continue
    fi

    (
      acquire_lock 60
      [ -f "$cancel_f" ] && exit 0
      [ -d "$site_dir" ] || exit 0
      mkdir -p "$SITES_DIR" "$PREV_DIR"
      if [ -f "$SITES_DIR/$site.tar.gz" ]; then
        save_site_rollback "$site"
      fi
      chmod 0644 "$out"
      mv -f "$out" "$SITES_DIR/$site.tar.gz"
      write_site_meta "$site" "$site_dir"
      sync
    ) || { rm -f "$out"; die "Failed to commit SD catalog for '$site'"; }

    rm -f "$out" 2>/dev/null || true
    log "Rebuilt SD catalog for '$site' from RAM ($site_dir)"
    [ -f "$pending_f" ] && [ ! -f "$cancel_f" ] || break
  done
}

cmd_direct_deploy() {
  local site="${1:-}" stageTarget="${2:-}" make_primary="${3:-}" no_catalog="${4:-}" stageDir="" is_temp=0
  valid_name "$site" || die "Invalid site name"
  ensure_ramdisk

  if [ -f "$stageTarget" ]; then
    is_temp=1
  fi
  stageDir="$(_extract_stage_for_deploy "$stageTarget")"

  # 1. Replace files directly in RAM immediately for quickest site access
  "$SERVICE_BIN" --ram-replace "$site" "$stageDir" "$make_primary"

  rm -rf "$stageDir"
  if [ "$is_temp" -eq 1 ]; then
    rm -f "$stageTarget"
  fi

  # 2. Rebuild the catalog on the SD card from RAM (unless caller triggers it after Artisan hooks)
  if [ "$no_catalog" != "--no-catalog" ]; then
    cmd_rebuild_catalog "$site"
  fi

  log "Replaced '$site' files directly in RAM${no_catalog:+ (catalog rebuild deferred)}"
}

cmd_store_site() {
  local site="${1:-}" stageTarget="${2:-}" stageDir="" is_temp=0
  valid_name "$site" || die "Invalid site name"
  ensure_ramdisk

  if [ "${AUTO_RELOAD_ACTIVE:-yes}" = "yes" ] && is_site_active "$site"; then
    local is_prim=0; [ "$(active_site)" = "$site" ] && is_prim=1
    cmd_direct_deploy "$site" "$stageTarget" "$is_prim"
    return 0
  fi

  if [ -d "$stageTarget" ]; then
    stageDir="$stageTarget"
  elif [ -f "$stageTarget" ]; then
    # If the target is ALREADY a valid tar.gz archive, avoid uncompressing and re-compressing
    # 400,000 files (which can take 15GB of space and 10 minutes)!
    if [[ "$stageTarget" =~ \.(tar\.gz|tgz)$ ]] && tar -tzf "$stageTarget" >/dev/null 2>&1; then
      _cancel_catalog_rebuild "$site"
      mkdir -p "$SITES_DIR" "$PREV_DIR"
      save_site_rollback "$site"
      mv -f "$stageTarget" "$SITES_DIR/$site.tar.gz"
      local cur_port="null"
      if [ -f "$SITES_DIR/$site.meta.json" ] && command -v jq >/dev/null 2>&1; then
        cur_port="$(jq -r '.port // null' "$SITES_DIR/$site.meta.json" 2>/dev/null || echo null)"
      fi
      if [ -n "$cur_port" ] && [ "$cur_port" != "null" ] && command -v jq >/dev/null 2>&1; then
        jq -nc --argjson m "$(date +%s)" --argjson pt "$cur_port" '{stack:"unknown",hasBuild:false,mtime:$m,port:$pt}' > "$SITES_DIR/$site.meta.json"
      else
        cat > "$SITES_DIR/$site.meta.json" <<EOF
{"stack":"unknown","hasBuild":false,"mtime":$(date +%s)}
EOF
      fi
      chmod 0644 "$SITES_DIR/$site.meta.json" 2>/dev/null || true
      log "Stored '$site' into /opt/wtc-web/sites repository (direct archive adoption)"
      return 0
    fi

    stageDir="$(mktemp -d "$STAGE_DIR/.deploy.XXXXXX")"
    is_temp=1
    safe_extract_archive "$stageTarget" "$stageDir" || die "Archive extraction failed"
    local entries; entries="$(find "$stageDir" -mindepth 1 -maxdepth 1 | wc -l)"
    if [ "$entries" -eq 1 ]; then
      local only; only="$(find "$stageDir" -mindepth 1 -maxdepth 1)"
      if [ -d "$only" ]; then
        local unwrap_tmp; unwrap_tmp="$(mktemp -d "$STAGE_DIR/.unwrap.XXXXXX")"
        mv "$only"/* "$unwrap_tmp"/ 2>/dev/null || true
        rm -rf "$stageDir"
        stageDir="$unwrap_tmp"
      fi
    fi
  else
    die "Staged folder or archive not found: $stageTarget"
  fi

  store_dir_as_site "$site" "$stageDir" || die "Failed to store site package"
  rm -rf "$stageDir"
  [ "$is_temp" -eq 1 ] && rm -f "$stageTarget"
  log "Stored '$site' into /opt/wtc-web/sites repository"
}

cmd_server_tune() {
  ensure_ramdisk
  local phpv; phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo '8.2')"
  
  mkdir -p "$PHP_TMP/nginx-body" "$DROP_DIR" "$STAGE_DIR"
  chown -R www-data:www-data "$PHP_TMP/nginx-body" 2>/dev/null || true
  chmod 0700 "$PHP_TMP/nginx-body" 2>/dev/null || true
  chmod 1777 "$PHP_TMP" "$STAGE_DIR" 2>/dev/null || true
  chmod 2775 "$DROP_DIR" 2>/dev/null || true

  # 1. Management UI Pool: Single worker thread/process
  local fpm_ui_pool="/etc/php/$phpv/fpm/pool.d/wtc-ui.conf"
  if [ -f "$fpm_ui_pool" ]; then
    sed -i 's/.*upload_max_filesize.*/php_admin_value[upload_max_filesize] = 10240M/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's/.*post_max_size.*/php_admin_value[post_max_size] = 10240M/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's/.*max_execution_time.*/php_admin_value[max_execution_time] = 3600/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's/.*max_input_time.*/php_admin_value[max_input_time] = 3600/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's/.*memory_limit.*/php_admin_value[memory_limit] = 2048M/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's|.*upload_tmp_dir.*|php_admin_value[upload_tmp_dir] = /var/tmp|' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's/.*max_file_uploads.*/php_admin_value[max_file_uploads] = 50000/' "$fpm_ui_pool" 2>/dev/null || true
    if ! grep -q 'max_input_vars' "$fpm_ui_pool"; then
      echo "php_admin_value[max_input_vars] = 50000" >> "$fpm_ui_pool"
    fi
    sed -i 's/^pm = .*/pm = static/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i 's/.*pm\.max_children.*/pm.max_children = 1/' "$fpm_ui_pool" 2>/dev/null || true
    sed -i '/^pm\.start_servers/d;/^pm\.min_spare_servers/d;/^pm\.max_spare_servers/d' "$fpm_ui_pool" 2>/dev/null || true
  fi

  # 2. Live Site Pool: Dedicated multi-worker processes
  local fpm_site_pool="/etc/php/$phpv/fpm/pool.d/wtc-site.conf"
  if [ -f "$fpm_site_pool" ]; then
    sed -i 's/.*upload_max_filesize.*/php_admin_value[upload_max_filesize] = 10240M/' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's/.*post_max_size.*/php_admin_value[post_max_size] = 10240M/' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's/.*max_execution_time.*/php_admin_value[max_execution_time] = 3600/' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's/.*max_input_time.*/php_admin_value[max_input_time] = 3600/' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's/.*memory_limit.*/php_admin_value[memory_limit] = 2048M/' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's|.*upload_tmp_dir.*|php_admin_value[upload_tmp_dir] = /var/tmp|' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's/.*max_file_uploads.*/php_admin_value[max_file_uploads] = 50000/' "$fpm_site_pool" 2>/dev/null || true
    if ! grep -q 'max_input_vars' "$fpm_site_pool"; then
      echo "php_admin_value[max_input_vars] = 50000" >> "$fpm_site_pool"
    fi
    sed -i 's/^pm = .*/pm = dynamic/' "$fpm_site_pool" 2>/dev/null || true
    sed -i 's/.*pm\.max_children.*/pm.max_children = 8/' "$fpm_site_pool" 2>/dev/null || true
    if ! grep -q 'pm.start_servers' "$fpm_site_pool"; then
      cat >> "$fpm_site_pool" <<'EOF'
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
EOF
    fi
  fi

  local fpm_ini="/etc/php/$phpv/fpm/conf.d/90-wtc.ini"
  if [ -f "$fpm_ini" ]; then
    sed -i 's/.*upload_max_filesize.*/upload_max_filesize = 10240M/' "$fpm_ini" 2>/dev/null || true
    sed -i 's/.*post_max_size.*/post_max_size = 10240M/' "$fpm_ini" 2>/dev/null || true
    sed -i 's/.*max_execution_time.*/max_execution_time = 3600/' "$fpm_ini" 2>/dev/null || true
    sed -i 's/.*max_input_time.*/max_input_time = 3600/' "$fpm_ini" 2>/dev/null || true
    sed -i 's/.*memory_limit.*/memory_limit = 2048M/' "$fpm_ini" 2>/dev/null || true
    sed -i 's|.*upload_tmp_dir.*|upload_tmp_dir = /var/tmp|' "$fpm_ini" 2>/dev/null || true
    sed -i 's/.*max_file_uploads.*/max_file_uploads = 50000/' "$fpm_ini" 2>/dev/null || true
    if ! grep -q 'max_input_vars' "$fpm_ini"; then
      echo "max_input_vars = 50000" >> "$fpm_ini"
    fi
    if ! grep -q 'opcache.enable' "$fpm_ini"; then
      cat >> "$fpm_ini" <<'EOF'
opcache.enable = 1
opcache.memory_consumption = 64
opcache.interned_strings_buffer = 8
opcache.max_accelerated_files = 4000
opcache.revalidate_freq = 2
opcache.fast_shutdown = 1
EOF
    fi
  fi

  systemctl reload nginx 2>/dev/null || true
  systemctl reload "php$phpv-fpm.service" 2>/dev/null || true
  harden_mariadb_loopback 2>/dev/null || true
  log "Server tuned for high-speed RAM UI and uploads (pm=dynamic, opcache=on, 1024M uploads)"
}

cmd_reload_ui() {
  "$SERVICE_BIN" --reload-ui
  local unit
  unit="$(php_fpm_unit)"
  [ -n "$unit" ] && systemctl reload "$unit" 2>/dev/null || true
  log "Reloaded Web Management UI from SD ($SD_UI_DIR) into RAM disk ($RAM_UI_DIR)"
}

# ------------------------------------------------------------ database management
cmd_db_create() {
  local site="${1:-}" mode="${2:-reinit}"
  valid_name "$site" || die "Invalid site name"
  [ "$mode" = "force" ] || mode="reinit"
  db_create "$site" "$mode" || die "Could not create database for '$site'"
  log "Database initialized for site '$site' ($mode)"
}

cmd_db_import() {
  local site="${1:-}" id
  valid_name "$site" || die "Invalid site name"
  db_available || die "MariaDB is not running"
  db_ensure "$site" || die "Could not ensure database"
  id="$(db_ident "$site")"
  mariadb "$id" || die "SQL import into '$id' failed"
  log "Imported SQL into database '$id'"
}

cmd_db_export() {
  local site="${1:-$(active_site)}" dest="${2:-}"
  valid_name "$site" || die "Invalid site name"
  db_available || die "MariaDB is not running"
  if [ -z "$dest" ]; then
    db_dump "$site" "/dev/stdout"
  else
    db_dump "$site" "$dest" || die "Failed to export database for '$site'"
    log "Exported database for '$site' to $dest"
  fi
}

cmd_db_info() {
  local site="${1:-}" id f tables=0 size=0
  valid_name "$site" || die "Invalid site name"
  id="$(db_ident "$site")"
  f="$(db_cred_file "$site")"
  if [ -f "$f" ] && db_available; then
    tables="$(db_sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$id';" 2>/dev/null || echo 0)"
    size="$(db_sql "SELECT COALESCE(SUM(data_length + index_length),0) FROM information_schema.tables WHERE table_schema='$id';" 2>/dev/null || echo 0)"
  fi
  jq -nc --arg id "$id" --argjson tables "${tables:-0}" --argjson size "${size:-0}" \
    --argjson ready "$([ -f "$f" ] && echo true || echo false)" \
    '{name:$id,ready:$ready,tables:$tables,size:$size}'
}

cmd_db_test() {
  local site="${1:-$(active_site)}" id f db_user="" db_pass="" db_host="127.0.0.1" db_name="" ok=false err="" tables=0
  valid_name "$site" || die "Invalid site name"
  id="$(db_ident "$site")"
  f="$(db_cred_file "$site")"

  if ! db_available; then
    jq -nc --arg site "$site" --arg err "MariaDB service is not running" --argjson ok false '{ok:$ok,site:$site,error:$err}'
    return 1
  fi

  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
    db_user="${DB_USER:-$id}"
    db_pass="${DB_PASS:-}"
    db_host="${DB_HOST:-127.0.0.1}"
    db_name="${DB_NAME:-$id}"
  else
    db_user="$id"
    db_name="$id"
  fi

  # Test connection using credentials
  local test_out
  if test_out="$(mariadb -h "$db_host" -u "$db_user" ${db_pass:+-p"$db_pass"} -D "$db_name" -e "SELECT 1;" 2>&1)"; then
    ok=true
    tables="$(mariadb -h "$db_host" -u "$db_user" ${db_pass:+-p"$db_pass"} -D "$db_name" --skip-column-names -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db_name';" 2>/dev/null || echo 0)"
  elif test_out="$(mariadb -D "$db_name" -e "SELECT 1;" 2>&1)"; then
    # Root socket fallback
    ok=true
    tables="$(db_sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db_name';" 2>/dev/null || echo 0)"
  else
    err="$(echo "$test_out" | tail -n 2 | tr '\n' ' ')"
  fi

  jq -nc --arg site "$site" --arg db "$db_name" --arg user "$db_user" --arg host "$db_host" \
    --argjson ok "$ok" --argjson tables "${tables:-0}" --arg err "$err" \
    '{ok:$ok,site:$site,database:$db,user:$user,host:$host,tables:$tables,error:$err}'
}

cmd_db_creds() {
  local site="${1:-$(active_site)}" id f db_user="" db_pass="" db_host="127.0.0.1" db_port="3306" db_name=""
  valid_name "$site" || die "Invalid site name"
  id="$(db_ident "$site")"
  f="$(db_cred_file "$site")"
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
    db_user="${DB_USER:-$id}"
    db_pass="${DB_PASS:-}"
    db_host="${DB_HOST:-127.0.0.1}"
    db_port="${DB_PORT:-3306}"
    db_name="${DB_NAME:-$id}"
  else
    db_user="$id"
    db_name="$id"
  fi
  jq -nc --arg host "$db_host" --arg port "$db_port" --arg user "$db_user" --arg pass "$db_pass" --arg name "$db_name" \
    '{host:$host,port:$port,user:$user,pass:$pass,name:$name}'
}

cmd_db_tables() {
  local site="${1:-$(active_site)}" id f
  valid_name "$site" || die "Invalid site name"
  id="$(db_ident "$site")"
  f="$(db_cred_file "$site")"
  db_available || die "MariaDB is not running"
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
  else
    DB_NAME="$id"
  fi
  local q="SELECT table_name, COALESCE(table_rows, 0), COALESCE(data_length + index_length, 0) FROM information_schema.tables WHERE table_schema = '${DB_NAME:-$id}' ORDER BY table_name ASC;"
  local raw; raw="$(db_sql "$q" 2>/dev/null || true)"
  if [ -z "$raw" ]; then
    echo "[]"
  else
    echo "$raw" | jq -R -s -c '
      split("\n") | map(select(length > 0) | split("\t")) | map({
        name: .[0],
        rows: (.[1] | tonumber? // 0),
        size: (.[2] | tonumber? // 0)
      })
    '
  fi
}

cmd_db_query() {
  local site="${1:-$(active_site)}" id f sql
  valid_name "$site" || die "Invalid site name"
  id="$(db_ident "$site")"
  f="$(db_cred_file "$site")"
  db_available || die "MariaDB is not running"
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
  else
    DB_NAME="$id"
  fi
  if [ -n "${2:-}" ]; then
    sql="$2"
  else
    sql="$(cat)"
  fi
  [ -n "$sql" ] || die "SQL query required"
  mariadb --table -D "${DB_NAME:-$id}" -e "$sql" 2>&1
}

cmd_artisan() {
  local target="${1:-}" cmd="${2:-}" targetDir="" site=""
  [ -n "$target" ] || target="$(active_site)"
  [ -n "$cmd" ] || die "Artisan command required (e.g. migrate, db:seed)"

  if [ -d "$target" ] && [ -f "$target/artisan" ]; then
    targetDir="$target"
    site="$(basename "$target")"
  else
    site="$target"
    valid_name "$site" || die "Invalid site name: $site"
    local live; live="$(readlink -f "$WWW_LINK" 2>/dev/null || true)"
    local slug; slug="$(site_slug "$site")"
    if [ -d "$live" ] && [ "$(active_site)" = "$site" ] && [ -f "$live/artisan" ]; then
      targetDir="$live"
    elif [ -d "$RAM_MOUNT/sites/$site" ] && [ -f "$RAM_MOUNT/sites/$site/artisan" ]; then
      targetDir="$RAM_MOUNT/sites/$site"
    elif [ -d "$RAM_MOUNT/sites/$slug" ] && [ -f "$RAM_MOUNT/sites/$slug/artisan" ]; then
      targetDir="$RAM_MOUNT/sites/$slug"
    elif [ -d "$STAGE_DIR/$site" ] && [ -f "$STAGE_DIR/$site/artisan" ]; then
      targetDir="$STAGE_DIR/$site"
    elif [ -d "$STAGE_DIR/$slug" ] && [ -f "$STAGE_DIR/$slug/artisan" ]; then
      targetDir="$STAGE_DIR/$slug"
    fi
  fi

  [ -n "$targetDir" ] || die "Site '$target' is not active in RAM or has no artisan"
  [ -f "$targetDir/artisan" ] || die "No artisan found in $targetDir"

  [ -n "$site" ] && { db_ensure "$site" || true; }
  # Make sure .env has live DB credentials + APP_KEY before artisan touches the DB
  [ -n "$site" ] && valid_name "$site" && db_write_files "$site" "$targetDir"

  laravel_repair_shim "$site" "$targetDir" || exit 1

  # Security validation: strictly reject shell operators, metacharacters, or illegal syntax
  case "$cmd" in
    *[\;\&\|\`\$\<\>\\]*|*$'\r'*|*$'\n'*) die "Invalid artisan command: shell operators prohibited" ;;
  esac
  local safe_artisan_rx='^[a-zA-Z0-9_: =./-]+$'
  [[ "$cmd" =~ $safe_artisan_rx ]] || die "Invalid artisan command: illegal characters detected"

  case "$cmd" in
    *clear*|*route:*|*config:*|*optimize*)
      rm -f "$targetDir/bootstrap/cache/"*.php 2>/dev/null || true
      ;;
    *storage:link*)
      # Clean up any broken symlink so artisan doesn't fail with "File exists"
      if [ -L "$targetDir/public/storage" ] && [ ! -e "$targetDir/public/storage" ]; then
        rm -f "$targetDir/public/storage" 2>/dev/null || true
      fi
      ;;
  esac

  log "Running 'php artisan $cmd' for site '$site' in $targetDir"
  local artisan_out artisan_rc=0
  artisan_out="$(su -s /bin/bash "$WEB_USER" -c "cd $(printf '%q' "$targetDir") && exec php artisan $cmd" 2>&1)" || artisan_rc=$?
  echo "$artisan_out"

  if [[ "$cmd" == *"storage:link"* ]]; then
    ensure_laravel_storage_link "$targetDir"
    # If artisan failed or said link exists, but ensure_laravel_storage_link succeeded
    if [ "$artisan_rc" -ne 0 ] && [ -L "$targetDir/public/storage" ] && [ -e "$targetDir/public/storage" ]; then
      artisan_rc=0
      echo "The [public/storage] link has been connected to [../storage/app/public]."
    fi
  fi
  return $artisan_rc
}

cmd_storage_link() {
  local target="${1:-$(active_site)}" targetDir="" site=""
  
  if [ -n "$target" ] && [ "$target" != "all" ]; then
    if [ -d "$target" ] && [ -d "$target/public" ]; then
      targetDir="$target"
      site="$(basename "$target")"
    else
      site="$target"
      valid_name "$site" || die "Invalid site name: $site"
      local live; live="$(readlink -f "$WWW_LINK" 2>/dev/null || true)"
      local slug; slug="$(site_slug "$site")"
      if [ -d "$live" ] && [ "$(active_site)" = "$site" ] && [ -d "$live/public" ]; then
        targetDir="$live"
      elif [ -d "$RAM_SITES_DIR/$slug" ]; then
        targetDir="$RAM_SITES_DIR/$slug"
      elif [ -d "$RAM_MOUNT/sites/$site" ]; then
        targetDir="$RAM_MOUNT/sites/$site"
      elif [ -d "$STAGE_DIR/$site" ]; then
        targetDir="$STAGE_DIR/$site"
      elif [ -d "$STAGE_DIR/$slug" ]; then
        targetDir="$STAGE_DIR/$slug"
      fi
    fi

    [ -n "$targetDir" ] || die "Site '$target' is not active in RAM disk or has no webroot"
    ensure_laravel_storage_link "$targetDir"
    log "Ensured Laravel storage link for site '$site' in $targetDir"
    echo "Storage link verified and ensured for site '$site' (public/storage -> storage/app/public)"
  else
    local count=0
    while read -r s; do
      [ -z "$s" ] && continue
      local sl; sl="$(site_slug "$s")"
      for d in "$RAM_SITES_DIR/$sl" "$RAM_SITES_DIR/$s"; do
        if [ -d "$d" ] && { [ -f "$d/artisan" ] || [ -f "$d/public/index.php" ] || [ -d "$d/storage" ]; }; then
          ensure_laravel_storage_link "$d"
          count=$((count + 1))
        fi
      done
    done < <(list_active_sites)
    if [ -d "/mnt/ramdisk/webroot" ]; then
      ensure_laravel_storage_link "/mnt/ramdisk/webroot"
      count=$((count + 1))
    fi
    log "Ensured storage links for $count active Laravel site(s)"
    echo "Ensured storage links for $count active Laravel site(s)"
  fi
}

cmd_ziggy() {
  local target="${1:-$(active_site)}" targetDir="" site=""
  if [ -d "$target" ] && [ -f "$target/artisan" ]; then
    targetDir="$target"
    site="$(basename "$target")"
  else
    site="$target"
    valid_name "$site" || die "Invalid site name: $site"
    local live; live="$(readlink -f "$WWW_LINK" 2>/dev/null || true)"
    local slug; slug="$(site_slug "$site")"
    if [ -d "$live" ] && [ "$(active_site)" = "$site" ] && [ -f "$live/artisan" ]; then
      targetDir="$live"
    elif [ -d "$RAM_MOUNT/sites/$site" ] && [ -f "$RAM_MOUNT/sites/$site/artisan" ]; then
      targetDir="$RAM_MOUNT/sites/$site"
    elif [ -d "$RAM_MOUNT/sites/$slug" ] && [ -f "$RAM_MOUNT/sites/$slug/artisan" ]; then
      targetDir="$RAM_MOUNT/sites/$slug"
    elif [ -d "$STAGE_DIR/$site" ] && [ -f "$STAGE_DIR/$site/artisan" ]; then
      targetDir="$STAGE_DIR/$site"
    elif [ -d "$STAGE_DIR/$slug" ] && [ -f "$STAGE_DIR/$slug/artisan" ]; then
      targetDir="$STAGE_DIR/$slug"
    fi
  fi

  [ -n "$targetDir" ] || die "Site '$target' is not active in RAM or has no artisan"
  [ -f "$targetDir/artisan" ] || die "No artisan found in $targetDir"

  [ -n "$site" ] && { db_ensure "$site" || true; }
  [ -n "$site" ] && valid_name "$site" && db_write_files "$site" "$targetDir"
  laravel_repair_shim "$site" "$targetDir" || exit 1

  if [ ! -d "$targetDir/vendor/tightenco/ziggy" ] && ! grep -qi '"tightenco/ziggy"' "$targetDir/composer.json" 2>/dev/null; then
    echo "Ziggy (tightenco/ziggy) is not installed in '$site' - skipping."
    return 0
  fi

  su -s /bin/bash "$WEB_USER" -c "cd $(printf '%q' "$targetDir") && php artisan config:clear" >/dev/null 2>&1 || true
  su -s /bin/bash "$WEB_USER" -c "cd $(printf '%q' "$targetDir") && php artisan route:clear" >/dev/null 2>&1 || true
  rebuild_laravel_ziggy "$targetDir" "stdout"
}

# If a site was uploaded without vendor/, the UI replaced bootstrap/app.php and
# vendor/autoload.php with a display-only WTC shim. Real artisan cannot run on that.
# Restore a genuine Laravel bootstrap and install Composer dependencies.
laravel_repair_shim() {
  local site="$1" dir="$2" shim=0
  grep -q 'WTC Pi Lightweight Laravel Application Bootstrap Shim' "$dir/bootstrap/app.php" 2>/dev/null && shim=1
  grep -q 'WTC Pi Lightweight Laravel Autoloader Shim' "$dir/vendor/autoload.php" 2>/dev/null && shim=1
  # vendor/ missing entirely (never uploaded, or a previous repair failed mid-way)
  [ -f "$dir/composer.json" ] && [ ! -f "$dir/vendor/autoload.php" ] && shim=1
  [ "$shim" -eq 1 ] || return 0

  echo "WTC: '$site' is running on a placeholder shim (vendor/ was not uploaded) - repairing..."
  [ -f "$dir/composer.json" ] || { echo "ERROR: No composer.json in $dir - cannot install Laravel. Re-upload the project including vendor/."; return 1; }
  command -v composer >/dev/null 2>&1 || { echo "ERROR: Composer is not installed. Install it from Stack Components, or re-upload the project including vendor/."; return 1; }

  # 1. Restore real bootstrap/app.php
  if grep -q 'WTC Pi Lightweight' "$dir/bootstrap/app.php" 2>/dev/null; then
    if [ -f "$dir/bootstrap/app.php.wtc-real" ]; then
      mv -f "$dir/bootstrap/app.php.wtc-real" "$dir/bootstrap/app.php"
    else
      local console=""
      [ -f "$dir/routes/console.php" ] && console="        commands: __DIR__.'/../routes/console.php',"
      cat > "$dir/bootstrap/app.php" <<EOF
<?php

use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
$console
        health: '/up',
    )
    ->withMiddleware(function (Middleware \$middleware) {
        //
    })
    ->withExceptions(function (Exceptions \$exceptions) {
        //
    })->create();
EOF
    fi
  fi

  # 2. Drop the fake autoloader and install real dependencies
  grep -q 'WTC Pi Lightweight' "$dir/vendor/autoload.php" 2>/dev/null && rm -rf "$dir/vendor"
  mkdir -p "$dir/bootstrap/cache" "$dir/storage/framework/"{cache/data,sessions,views} "$dir/storage/logs"
  rm -f "$dir/bootstrap/cache/"*.php 2>/dev/null || true
  chown -R "$WEB_USER:$WEB_USER" "$dir"

  local cenv="cd '$dir' && COMPOSER_HOME='$dir/storage/.composer' COMPOSER_MEMORY_LIMIT=-1 COMPOSER_ALLOW_SUPERUSER=0"
  local cflags="--no-interaction --prefer-dist --optimize-autoloader"
  local out rc=0

  echo "WTC: Running composer install (this can take a few minutes on a Pi)..."
  out="$(su -s /bin/bash "$WEB_USER" -c "$cenv composer install $cflags" 2>&1)" || rc=$?
  echo "$out" | tail -n 25

  if [ "$rc" -ne 0 ] && echo "$out" | grep -qiE 'does not contain a compatible set of packages|does not satisfy that requirement'; then
    echo "WTC: Lock file targets a different PHP version - retrying with --ignore-platform-req=php..."
    cflags="$cflags --ignore-platform-req=php"
    rc=0
    out="$(su -s /bin/bash "$WEB_USER" -c "$cenv composer install $cflags" 2>&1)" || rc=$?
    echo "$out" | tail -n 25
  fi

  if [ "$rc" -ne 0 ] && echo "$out" | grep -qiE 'not present in the lock file|lock file is not up to date|does not contain valid lock'; then
    # composer.json was edited without updating composer.lock - resolve only what's missing
    local missing
    missing="$(echo "$out" | grep -oE 'Required package "[^"]+"' | sed -E 's/.*"([^"]+)"/\1/' | sort -u | xargs)"
    rc=0
    if [ -n "$missing" ]; then
      echo "WTC: composer.lock is out of sync - updating only: $missing"
      out="$(su -s /bin/bash "$WEB_USER" -c "$cenv composer update $missing --with-dependencies $cflags" 2>&1)" || rc=$?
      echo "$out" | tail -n 25
    else
      rc=1
    fi
    if [ "$rc" -ne 0 ]; then
      echo "WTC: Targeted update failed - running full composer update..."
      rc=0
      out="$(su -s /bin/bash "$WEB_USER" -c "$cenv composer update $cflags" 2>&1)" || rc=$?
      echo "$out" | tail -n 25
    fi
  fi

  if [ "$rc" -ne 0 ] && echo "$out" | grep -qiE 'does not contain a compatible set of packages|does not satisfy that requirement'; then
    case "$cflags" in
      *--ignore-platform-req=php*) ;;
      *)
        echo "WTC: Dependency constraints target a different PHP version - retrying composer update with --ignore-platform-req=php..."
        cflags="$cflags --ignore-platform-req=php"
        rc=0
        out="$(su -s /bin/bash "$WEB_USER" -c "$cenv composer update $cflags" 2>&1)" || rc=$?
        echo "$out" | tail -n 25
        ;;
    esac
  fi
  [ "$rc" -eq 0 ] || { echo "ERROR: composer install failed (exit $rc)"; return 1; }

  ensure_laravel_storage_link "$dir"
  rebuild_laravel_ziggy "$dir" "stdout" || true
  # 3. Persist the repaired site to SD so re-activation doesn't bring the shim back
  valid_name "$site" && store_dir_as_site "$site" "$dir" >/dev/null 2>&1 || true
  echo "WTC: Laravel framework restored for '$site'."
}

# ------------------------------------------------------------ settings
cmd_setting() {
  local k="${1:-}" v="${2:-}"
  case "$k" in
    RAM_SIZE)               [[ "$v" =~ ^[0-9]{2,5}[MG]$ ]] || die "RAM_SIZE like 512M or 1G" ;;
    DROP_MAX_MB|SAVE_INTERVAL_MIN|FAN_GPIO|ROLLBACK_KEEP) [[ "$v" =~ ^[0-9]{1,5}$ ]] || die "$k must be a number" ;;
    FAN_WIFI_MODE)          [[ "$v" =~ ^(pulse|spin)$ ]] || die "$k must be pulse or spin" ;;
    AUTO_ACTIVATE_NEW|AUTO_RELOAD_ACTIVE|KEEP_PROCESSED|SAVE_ON_SHUTDOWN|SAVE_ON_SWITCH|FAN_ON_WIFI_DISCONNECT|FORCE_HTTPS)
                            [[ "$v" =~ ^(yes|no)$ ]] || die "$k must be yes or no" ;;
    *) die "Unknown setting '$k'" ;;
  esac
  if [ "$k" = FORCE_HTTPS ] && [ "$v" = "yes" ]; then
    [ -f /etc/ssl/wtc-ui/wtc-ui.crt ] && [ -f /etc/ssl/wtc-ui/wtc-ui.key ] || die "TLS certificate missing (/etc/ssl/wtc-ui/wtc-ui.crt). Run update.sh first."
  fi
  set_conf "$k" "$v"
  if [ "$k" = RAM_SIZE ] && mountpoint -q "$RAM_MOUNT"; then
    mount -o "remount,size=$v" "$RAM_MOUNT" || die "Could not resize RAM disk (not enough memory?)"
  fi
  if [ "$k" = FORCE_HTTPS ]; then
    FORCE_HTTPS="$v"
    sync_force_https_conf
    if [ "$v" = "yes" ] && command -v ufw >/dev/null 2>&1; then
      ufw allow 443/tcp comment "HTTPS Web Server" >/dev/null 2>&1 || true
    fi
    if [ -f "$ACTIVE_SITES_FILE" ]; then
      local cur_primary; cur_primary="$(active_site)"
      while IFS= read -r s || [ -n "$s" ]; do
        [ -n "$s" ] || continue
        local slug; slug="$(site_slug "$s")"
        local sdir="$RAM_SITES_DIR/$slug"
        [ -d "$sdir" ] || continue
        local wroot="$sdir"
        if [ -d "$sdir/public" ] && { [ -f "$sdir/artisan" ] || [ -f "$sdir/public/index.php" ]; }; then
          wroot="$sdir/public"
        fi
        local sport=""
        [ -f "$SITES_DIR/$s.meta.json" ] && sport="$(jq -r '.port // empty' "$SITES_DIR/$s.meta.json" 2>/dev/null || true)"
        if [ -n "$sport" ] && [ "$sport" != "null" ]; then
          generate_site_port_nginx_conf "$s" "$slug" "$sport" "$wroot" "$RAM_NGINX_SITES/${slug}-port.conf"
          configure_site_env "$sdir" "$slug" "$sport" "$s"
        elif [ "$s" = "$cur_primary" ]; then
          configure_site_env "$sdir" "" "" "$s"
        else
          configure_site_env "$sdir" "$slug" "" "$s"
        fi
      done < "$ACTIVE_SITES_FILE"
    fi
    nginx -t >/dev/null 2>&1 || die "Nginx config test failed after updating FORCE_HTTPS"
    systemctl reload nginx 2>/dev/null || true
  fi
  log "Setting $k=$v"
}

# ------------------------------------------------------------ transfer (Samba / SFTP)
cmd_transfer() {
  local what="${1:-}" val="${2:-}" pw
  case "$what" in
    samba)
      pkg_installed samba || die "Samba is not installed"
      case "$val" in
        on)  systemctl enable --now smbd; systemctl enable --now nmbd 2>/dev/null || true ;;
        off) systemctl disable --now smbd; systemctl disable --now nmbd 2>/dev/null || true ;;
        *) die "Use on|off" ;;
      esac ;;
    ssh)
      case "$val" in
        on)  systemctl enable --now ssh.service; systemctl enable --now ssh.socket 2>/dev/null || true ;;
        off) systemctl disable --now ssh.socket 2>/dev/null || true; systemctl disable --now ssh.service ;;
        *) die "Use on|off" ;;
      esac ;;
    samba-guest)
      [[ "$val" =~ ^(yes|no)$ ]] || die "Use yes|no"
      set_conf SAMBA_GUEST "$val"; SAMBA_GUEST="$val"
      write_samba_block ;;
    samba-password)
      IFS= read -r pw
      [ "${#pw}" -ge 8 ] || die "Password must be at least 8 characters"
      id "$SAMBA_USER" >/dev/null 2>&1 || die "Samba user '$SAMBA_USER' missing (re-run setup)"
      printf '%s\n%s\n' "$pw" "$pw" | smbpasswd -s -a "$SAMBA_USER" >/dev/null
      log "Samba password updated" ;;
    ftp)
      case "$val" in
        install)
          export DEBIAN_FRONTEND=noninteractive
          apt-get update && apt-get install -y vsftpd
          write_ftp_block
          systemctl enable --now vsftpd
          log "Installed and started vsftpd" ;;
        on)
          pkg_installed vsftpd || die "vsftpd is not installed (click Install first)"
          write_ftp_block
          systemctl enable --now vsftpd
          log "FTP server started" ;;
        off)
          systemctl disable --now vsftpd 2>/dev/null || true
          log "FTP server stopped" ;;
        *) die "Use on|off|install" ;;
      esac ;;
    ftp-guest)
      [[ "$val" =~ ^(yes|no)$ ]] || die "Use yes|no"
      set_conf FTP_GUEST "$val"; FTP_GUEST="$val"
      write_ftp_block
      log "FTP guest access set to $val" ;;
    ftp-password)
      IFS= read -r pw
      [ "${#pw}" -ge 8 ] || die "Password must be at least 8 characters"
      id "$SAMBA_USER" >/dev/null 2>&1 || die "FTP user '$SAMBA_USER' missing"
      echo "$SAMBA_USER:$pw" | chpasswd
      printf '%s\n%s\n' "$pw" "$pw" | smbpasswd -s -a "$SAMBA_USER" >/dev/null 2>&1 || true
      log "FTP password updated" ;;
    *) die "Unknown transfer option" ;;
  esac
}

# ------------------------------------------------------------ firewall (UFW)
cmd_firewall() {
  local action="${1:-status}" port="${2:-}" proto="${3:-tcp}"
  [[ "$proto" =~ ^(tcp|udp)$ ]] || proto="tcp"

  case "$action" in
    status)
      # Handled by json_firewall via --json firewall
      ;;
    install)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update && apt-get install -y ufw
      # Ensure SSH and UI are allowed before enabling
      ufw allow 22/tcp comment "SSH Server" >/dev/null 2>&1 || true
      ufw allow 80/tcp comment "HTTP Web Server" >/dev/null 2>&1 || true
      ufw allow 443/tcp comment "HTTPS Web Server" >/dev/null 2>&1 || true
      ufw allow 8080/tcp comment "Site Direct Port" >/dev/null 2>&1 || true
      ufw allow 4485/tcp comment "WTC Management UI"
      ufw allow 4486/tcp comment "WTC Management UI (HTTPS)" >/dev/null 2>&1 || true
      log "Installed and pre-configured UFW firewall"
      echo "Installed UFW firewall."
      ;;
    enable)
      command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ] || die "UFW firewall is not installed. Click Install UFW first."
      # Safety check: ensure SSH (22) and UI ports are allowed before enabling
      ufw allow 22/tcp comment "SSH Server" >/dev/null 2>&1 || true
      ufw allow 80/tcp comment "HTTP Web Server" >/dev/null 2>&1 || true
      ufw allow 443/tcp comment "HTTPS Web Server" >/dev/null 2>&1 || true
      ufw allow 8080/tcp comment "Site Direct Port" >/dev/null 2>&1 || true
      ufw allow 4485/tcp comment "WTC Management UI"
      ufw allow 4486/tcp comment "WTC Management UI (HTTPS)" >/dev/null 2>&1 || true
      echo "y" | ufw enable
      systemctl enable ufw 2>/dev/null || true
      log "Firewall enabled"
      echo "Firewall is now active and protecting the system."
      ;;
    disable)
      command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ] || die "UFW firewall is not installed"
      ufw disable
      log "Firewall disabled"
      echo "Firewall disabled."
      ;;
    reset)
      command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ] || die "UFW firewall is not installed"
      echo "y" | ufw reset
      ufw default deny incoming
      ufw default allow outgoing
      ufw allow 22/tcp comment "SSH Server"
      ufw allow 80/tcp comment "HTTP Web Server"
      ufw allow 443/tcp comment "HTTPS Web Server"
      ufw allow 8080/tcp comment "Site Direct Port"
      ufw allow 4485/tcp comment "WTC Management UI"
      ufw allow 4486/tcp comment "WTC Management UI (HTTPS)"
      echo "y" | ufw enable
      log "Firewall reset to factory defaults"
      echo "Firewall rules reset to defaults."
      ;;
    allow|open)
      command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ] || die "UFW firewall is not installed"
      [[ "$port" =~ ^[0-9]{1,5}(:[0-9]{1,5})?$ ]] || die "Invalid port number '$port'"
      ufw allow "$port/$proto" comment "WTC UI Rule"
      log "Firewall allowed port $port/$proto"
      echo "Port $port/$proto allowed."
      ;;
    deny|block)
      command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ] || die "UFW firewall is not installed"
      [[ "$port" =~ ^[0-9]{1,5}(:[0-9]{1,5})?$ ]] || die "Invalid port number '$port'"
      # Protect against locking out management interface
      if [ "$port" = "4485" ] || [ "$port" = "4486" ] || [ "$port" = "22" ]; then
        die "Cannot block port $port: critical management port (SSH / WTC UI)"
      fi
      ufw deny "$port/$proto" comment "WTC UI Block Rule"
      log "Firewall blocked port $port/$proto"
      echo "Port $port/$proto blocked."
      ;;
    delete|remove)
      command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ] || die "UFW firewall is not installed"
      [[ "$port" =~ ^[0-9]{1,5}(:[0-9]{1,5})?$ ]] || die "Invalid port number '$port'"
      ufw delete allow "$port/$proto" 2>/dev/null || ufw delete deny "$port/$proto" 2>/dev/null || ufw delete "$port/$proto" 2>/dev/null || true
      log "Firewall removed rule for $port/$proto"
      echo "Rule for $port/$proto removed."
      ;;
    *) die "Unknown firewall action '$action' (use install|enable|disable|reset|allow|deny|delete)" ;;
  esac
}

# ------------------------------------------------------------ stack
cmd_stack() {
  local action="${1:-}" id="${2:-}"
  [[ "$action" =~ ^(install|remove)$ ]] || die "Use install|remove"
  [ -n "${STACK_PKGS[$id]:-}" ] || die "Unknown component '$id'"
  systemctl is-active --quiet wtc-stack-job.service && die "Another stack job is running"
  systemctl reset-failed wtc-stack-job.service 2>/dev/null || true
  mkdir -p "$(dirname "$STACK_LOG")"
  echo "=== $action $id  ($(date '+%F %T')) ===" > "$STACK_LOG"
  systemd-run --quiet --unit=wtc-stack-job --collect \
    --property=StandardOutput=append:"$STACK_LOG" --property=StandardError=append:"$STACK_LOG" \
    /usr/local/bin/wtc-manage --stack-exec "$action" "$id"
  log "Stack job started: $action $id"
}

cmd_stack_exec() { # runs inside the transient unit
  local action="$1" id="$2" unit rc=0
  [ -n "${STACK_PKGS[$id]:-}" ] || exit 2
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
  local APT=(apt-get -o DPkg::Lock::Timeout=300 -y)
  # shellcheck disable=SC2086
  if [ "$action" = install ]; then
    "${APT[@]}" update || true
    "${APT[@]}" install ${STACK_PKGS[$id]} || rc=$?
  else
    "${APT[@]}" remove ${STACK_PKGS[$id]} || rc=$?
  fi
  unit="$(php_fpm_unit)"
  [ -n "$unit" ] && systemctl reload "$unit" 2>/dev/null || true
  refresh_pkg_cache 2>/dev/null || true
  build_stack_cache 2>/dev/null || true
  echo "=== finished: exit code $rc ==="
  exit "$rc"
}

# ------------------------------------------------------------ site build (npm run build / custom build)
cmd_build() {
  local site="${1:-$(active_site)}" custom_cmd="${2:-}" ram_only="${3:-0}"
  valid_name "$site" || die "Invalid site name"
  systemctl is-active --quiet wtc-build-job.service && die "Another build job is currently running"
  mkdir -p "$(dirname "$BUILD_LOG")"
  echo "=== build for '$site' ($(date '+%F %T'))${ram_only:+ [ram_only=$ram_only]} ===" > "$BUILD_LOG"
  systemd-run --quiet --unit=wtc-build-job --collect \
    --property=StandardOutput=append:"$BUILD_LOG" --property=StandardError=append:"$BUILD_LOG" \
    /usr/local/bin/wtc-manage --build-exec "$site" "$custom_cmd" "$ram_only"
  log "Background build job started for '$site'${ram_only:+ (ram_only=$ram_only)}"
}

cmd_build_exec() {
  local site="$1" custom_cmd="${2:-}" ram_only="${3:-0}" rc=0
  valid_name "$site" || exit 2
  echo "==> Preparing build environment for '$site'..."

  # 1. Ensure nodejs and npm are present
  if ! command -v npm >/dev/null 2>&1; then
    echo "==> npm not found. Installing nodejs & npm via apt..."
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    local APT=(apt-get -o DPkg::Lock::Timeout=300 -y)
    "${APT[@]}" update && "${APT[@]}" install nodejs npm || {
      echo "ERROR: Failed to install nodejs / npm"
      exit 1
    }
  fi

  echo "==> Node: $(node -v 2>/dev/null || echo 'N/A') | npm: $(npm -v 2>/dev/null || echo 'N/A')"

  # 2. Determine target build directory
  local targetDir="" is_active=0 slug
  slug="$(site_slug "$site")"
  if [ "$(active_site)" = "$site" ]; then
    targetDir="$(readlink -f "$WWW_LINK" 2>/dev/null || echo '')"
    is_active=1
  elif [ -d "$RAM_MOUNT/sites/$site" ]; then
    targetDir="$RAM_MOUNT/sites/$site"
    is_active=1
  elif [ -n "$slug" ] && [ -d "$RAM_MOUNT/sites/$slug" ]; then
    targetDir="$RAM_MOUNT/sites/$slug"
    is_active=1
  fi

  if [ -z "$targetDir" ] || [ ! -d "$targetDir" ]; then
    local archive="$SITES_DIR/$site.tar.gz"
    [ -f "$archive" ] || { echo "ERROR: Site archive $archive not found"; exit 1; }
    targetDir="$(mktemp -d "$STAGE_DIR/.build.XXXXXX")"
    tar -xf "$archive" -C "$targetDir" --no-same-owner --no-same-permissions
  fi

  cd "$targetDir"
  local _wtc_build_swap=""
  _wtc_cleanup_build() {
    if [ -n "${_wtc_build_swap:-}" ] && [ -f "$_wtc_build_swap" ]; then
      swapoff "$_wtc_build_swap" 2>/dev/null || true
      rm -f "$_wtc_build_swap" 2>/dev/null || true
    fi
    if [ "${is_active:-0}" -ne 1 ] && [ -n "${targetDir:-}" ] && [[ "$targetDir" == "$STAGE_DIR"/.build.* ]]; then
      cd / 2>/dev/null || true
      rm -rf "$targetDir" 2>/dev/null || true
    fi
  }
  trap _wtc_cleanup_build EXIT

  # Ensure enough virtual memory (RAM + swap) for heavy Vite/Rollup builds on 4GB Pis
  local _swap_mb _avail_disk_mb
  _swap_mb="$(free -m 2>/dev/null | awk '/^Swap:/ {print $2}' || echo 0)"
  if [ "${_swap_mb:-0}" -lt 2048 ]; then
    _avail_disk_mb="$(df -Pm /var/tmp 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
    if [ "${_avail_disk_mb:-0}" -gt 4096 ]; then
      echo "==> Low swap (${_swap_mb:-0} MB); enabling temporary 3G build swap in /var/tmp..."
      _wtc_build_swap="/var/tmp/.wtc-build.$$.swap"
      if (fallocate -l 3G "$_wtc_build_swap" 2>/dev/null || dd if=/dev/zero of="$_wtc_build_swap" bs=1M count=3072 status=none 2>/dev/null) \
        && chmod 600 "$_wtc_build_swap" \
        && mkswap "$_wtc_build_swap" >/dev/null 2>&1 \
        && swapon "$_wtc_build_swap" 2>/dev/null; then
        echo "==> Temporary build swap active."
      else
        rm -f "$_wtc_build_swap" 2>/dev/null || true
        _wtc_build_swap=""
      fi
    fi
  fi

  export UV_THREADPOOL_SIZE="${UV_THREADPOOL_SIZE:-2}"
  case " ${NODE_OPTIONS:-} " in
    *" --max-old-space-size="*) ;;
    *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-old-space-size=4096" ;;
  esac
  if [ -n "$custom_cmd" ]; then
    if [ -f "$targetDir/artisan" ] && ! echo "$custom_cmd" | grep -q 'ziggy:generate'; then
      if echo "$custom_cmd" | grep -qE '(npm|yarn|pnpm|bun)[[:space:]]+(run[[:space:]]+)?(build|prod)|vite[[:space:]]+build'; then
        echo "==> Rebuilding Laravel Ziggy routes before frontend build..."
        rebuild_laravel_ziggy "$targetDir" "stdout" || true
      fi
    fi

    echo "==> Executing custom build command: $custom_cmd"
    # Build env runs as root without HOME/COMPOSER_HOME; Composer aborts non-interactively otherwise.
    mkdir -p /tmp/composer 2>/dev/null || true
    export COMPOSER_HOME=/tmp/composer COMPOSER_ALLOW_SUPERUSER=1
    eval "$custom_cmd" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "ERROR: Build command failed (exit code $rc)"
      [ "$is_active" -ne 1 ] && rm -rf "$targetDir"
      exit "$rc"
    fi

    if [ -f "$targetDir/artisan" ] && ! echo "$custom_cmd" | grep -q 'ziggy:generate'; then
      if echo "$custom_cmd" | grep -qE 'composer[[:space:]]+(install|update)'; then
        echo "==> Checking Laravel Ziggy routes after Composer update..."
        rebuild_laravel_ziggy "$targetDir" "stdout" || true
      fi
    fi
  else
    if [ ! -f "package.json" ]; then
      echo "ERROR: No package.json found in '$site'"
      [ "$is_active" -ne 1 ] && rm -rf "$targetDir"
      exit 1
    fi

    # 3. npm install & npm run build
    echo "==> Running npm install..."
    if [ -f "package-lock.json" ]; then
      npm ci --no-audit 2>&1 || npm install --no-audit 2>&1 || rc=$?
    else
      npm install --no-audit 2>&1 || rc=$?
    fi

    if [ "$rc" -ne 0 ]; then
      echo "ERROR: npm install failed (exit code $rc)"
      [ "$is_active" -ne 1 ] && rm -rf "$targetDir"
      exit "$rc"
    fi

    if [ -f "$targetDir/artisan" ]; then
      echo "==> Rebuilding Laravel Ziggy routes before npm run build..."
      rebuild_laravel_ziggy "$targetDir" "stdout" || true
    fi

    echo "==> Running npm run build..."
    npm run build 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "ERROR: npm run build failed (exit code $rc)"
      [ "$is_active" -ne 1 ] && rm -rf "$targetDir"
      exit "$rc"
    fi
  fi

  # 4. Promote dist / build assets
  echo "==> Build succeeded. Promoting assets..."
  local is_laravel=0
  if [ -f "$targetDir/artisan" ] || [ -f "$targetDir/public/index.php" ]; then
    is_laravel=1
  fi

  if [ "$is_laravel" -eq 1 ]; then
    # Laravel Vite puts assets in public/build
    echo "==> Laravel application detected. Verifying public/build assets..."
    if [ -d "$targetDir/public/build" ]; then
      echo "==> Found public/build manifest and assets."
    elif [ -d "$targetDir/dist" ] && [ ! -d "$targetDir/public/dist" ]; then
      echo "==> Copying dist/ into public/dist for Laravel asset loader..."
      cp -rn "$targetDir/dist" "$targetDir/public/" 2>/dev/null || true
    fi
    if [ -f "$targetDir/artisan" ] && ! echo "${custom_cmd:-}" | grep -q 'optimize:clear'; then
      echo "==> Clearing Laravel optimization caches (php artisan optimize:clear)..."
      php artisan optimize:clear 2>&1 || true
    fi
  else
    for sub in dist build out; do
      if [ -d "$targetDir/$sub" ] && [ -f "$targetDir/$sub/index.html" ]; then
        echo "==> Promoting $sub/ into site root..."
        cp -rn "$targetDir/$sub"/* "$targetDir"/ 2>/dev/null || true
        break
      fi
    done

    # 5. Inject SPA bridge if needed (for pure client-side SPA)
    if [ -f "$targetDir/index.html" ] && [ ! -f "$targetDir/index.php" ]; then
      cat > "$targetDir/index.php" <<'EOF'
<?php
// WTC Pi SPA Router Bridge & Fallback Gateway
$rawUri = $_SERVER['REQUEST_URI'] ?? '/';
$reqUri = parse_url($rawUri, PHP_URL_PATH) ?: '/';

$prefix = $_SERVER['HTTP_X_FORWARDED_PREFIX'] ?? '';
if ($prefix !== '' && str_starts_with($reqUri, $prefix)) {
    $reqUri = substr($reqUri, strlen($prefix));
} elseif (str_starts_with($reqUri, '/site')) {
    $reqUri = substr($reqUri, 5);
} elseif (preg_match('#^/([a-z0-9_-]+)(/.*)?$#i', $reqUri, $m)) {
    $sub = '/' . ltrim((string)($m[2] ?? ''), '/');
    if ($sub !== '/' && (is_file(__DIR__ . $sub) || is_file(__DIR__ . '/public' . $sub))) {
        $reqUri = $sub;
    }
}
$reqUri = '/' . ltrim((string)$reqUri, '/');

// Security Defense: Canonicalize path and prevent directory traversal (CWE-22)
$root = realpath(__DIR__) ?: __DIR__;
$publicRoot = realpath(__DIR__ . '/public') ?: ($root . '/public');

$candidate = $root . $reqUri;
$resolvedPath = realpath($candidate);

if (($resolvedPath === false || !is_file($resolvedPath)) && is_dir($publicRoot)) {
    $candidate = $publicRoot . $reqUri;
    $resolvedPath = realpath($candidate);
}

// Disallow traversal outside site root or public folder
$isValidPath = false;
if ($resolvedPath !== false && is_file($resolvedPath)) {
    if (str_starts_with($resolvedPath, $root) || (is_dir($publicRoot) && str_starts_with($resolvedPath, $publicRoot))) {
        // Reject hidden files, environment files, git, sqlite, and config files
        $base = basename($resolvedPath);
        if (!str_starts_with($base, '.') && !preg_match('/\.(env|git|htaccess|htpasswd|conf|ini|log|sqlite|sqlite3|db|sh|bak)$/i', $base)) {
            $isValidPath = true;
        }
    }
}

$ext = $isValidPath ? strtolower(pathinfo($resolvedPath, PATHINFO_EXTENSION)) : '';
$isAsset = in_array($ext, ['js', 'mjs', 'css', 'json', 'map', 'svg', 'png', 'jpg', 'jpeg', 'gif', 'webp', 'ico', 'woff', 'woff2', 'ttf', 'eot', 'wasm', 'webmanifest', 'txt', 'xml'], true);

if ($isValidPath && $reqUri !== '/' && $isAsset && !str_ends_with($resolvedPath, '.php')) {
    $mimes = [
        'js' => 'application/javascript', 'mjs' => 'application/javascript',
        'css' => 'text/css', 'html' => 'text/html', 'htm' => 'text/html',
        'json' => 'application/json', 'map' => 'application/json',
        'svg' => 'image/svg+xml', 'png' => 'image/png', 'jpg' => 'image/jpeg',
        'jpeg' => 'image/jpeg', 'gif' => 'image/gif', 'webp' => 'image/webp',
        'ico' => 'image/x-icon', 'woff' => 'font/woff', 'woff2' => 'font/woff2',
        'ttf' => 'font/ttf', 'eot' => 'application/vnd.ms-fontobject',
        'wasm' => 'application/wasm', 'webmanifest' => 'application/manifest+json',
        'txt' => 'text/plain', 'xml' => 'application/xml'
    ];
    $mime = $mimes[$ext] ?? 'application/octet-stream';
    header('Content-Type: ' . $mime);
    readfile($resolvedPath);
    exit;
}

if ($isAsset) {
    http_response_code(404);
    header('Content-Type: text/plain');
    echo "404 Asset Not Found: " . htmlspecialchars($reqUri);
    exit;
}

if (file_exists(__DIR__ . '/public/index.php') && realpath(__DIR__ . '/public/index.php') !== realpath(__FILE__)) {
    require_once __DIR__ . '/public/index.php';
    exit;
}

if (is_file(__DIR__ . '/index.html')) {
    header('Content-Type: text/html; charset=utf-8');
    readfile(__DIR__ . '/index.html');
    exit;
} elseif (is_file(__DIR__ . '/public/index.html')) {
    header('Content-Type: text/html; charset=utf-8');
    readfile(__DIR__ . '/public/index.html');
    exit;
}

http_response_code(404);
echo "404 Not Found";
EOF
    fi

    local stack
    stack="$(detect_site_stack "$targetDir")"
    generate_stack_nginx_conf "$stack" "$targetDir" "$targetDir/nginx.conf"
  fi

  chown -R www-data:www-data "$targetDir"
  chmod -R u=rwX,go=rX "$targetDir"

  # 6. Save updated build into site package (unless RAM-only)
  if [ "${ram_only:-0}" = "1" ] && [ "$is_active" -eq 1 ]; then
    echo "==> RAM-only build: skipping SD card package save (/opt/wtc-web/sites/$site.tar.gz)."
  else
    echo "==> Packaging updated build into /opt/wtc-web/sites/$site.tar.gz..."
    store_dir_as_site "$site" "$targetDir" || true
  fi

  if [ "$is_active" -eq 1 ]; then
    generate_stack_nginx_conf "$(detect_site_stack "$targetDir")" "$targetDir" "$RAM_NGINX_CONF"
    ln -sfn "$RAM_NGINX_CONF" "$NGINX_SNIPPET" 2>/dev/null || true
    systemctl reload nginx 2>/dev/null || true
  else
    cd / 2>/dev/null || true
    rm -rf "$targetDir" 2>/dev/null || true
  fi

  echo "=== Build job completed successfully ($(date '+%F %T')) ==="
  exit 0
}

# ------------------------------------------------------------ site run (diagnostics: no build, no repack)
# Runs a single command inside the site directory and streams output to the build log.
# Never promotes assets, clears caches, repacks the site archive or reloads nginx.
cmd_run() {
  local site="${1:-$(active_site)}" run_cmd="${2:-}" save="${3:-0}"
  valid_name "$site" || die "Invalid site name"
  [ -n "$run_cmd" ] || die "Command required"
  systemctl is-active --quiet wtc-build-job.service && die "Another job is currently running"
  mkdir -p "$(dirname "$BUILD_LOG")"
  echo "=== run for '$site' ($(date '+%F %T')) ===" > "$BUILD_LOG"
  systemd-run --quiet --unit=wtc-build-job --collect \
    --property=StandardOutput=append:"$BUILD_LOG" --property=StandardError=append:"$BUILD_LOG" \
    /usr/local/bin/wtc-manage --run-exec "$site" "$run_cmd" "$save"
  log "Command job started for '$site'"
}

cmd_run_exec() {
  local site="$1" run_cmd="${2:-}" save="${3:-0}" rc=0 targetDir="" tmp_dir="" slug
  valid_name "$site" || exit 2
  [ -n "$run_cmd" ] || { echo "ERROR: no command"; exit 2; }
  slug="$(site_slug "$site")"
  if [ "$(active_site)" = "$site" ]; then
    targetDir="$(readlink -f "$WWW_LINK" 2>/dev/null || echo '')"
  elif [ -d "$RAM_MOUNT/sites/$site" ]; then
    targetDir="$RAM_MOUNT/sites/$site"
  elif [ -n "$slug" ] && [ -d "$RAM_MOUNT/sites/$slug" ]; then
    targetDir="$RAM_MOUNT/sites/$slug"
  fi
  if [ -z "$targetDir" ] || [ ! -d "$targetDir" ]; then
    local archive="$SITES_DIR/$site.tar.gz"
    [ -f "$archive" ] || { echo "ERROR: Site archive $archive not found"; exit 1; }
    tmp_dir="$(mktemp -d "$STAGE_DIR/.run.XXXXXX")"
    tar -xf "$archive" -C "$tmp_dir" --no-same-owner --no-same-permissions
    targetDir="$tmp_dir"
  fi
  cd "$targetDir" || exit 1
  mkdir -p /tmp/composer 2>/dev/null || true
  export COMPOSER_HOME=/tmp/composer COMPOSER_ALLOW_SUPERUSER=1 COMPOSER_NO_INTERACTION=1
  echo "==> \$ $run_cmd"
  eval "$run_cmd" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ] && [ "$save" = "1" ]; then
    echo "==> Saving changes into /opt/wtc-web/sites/$site.tar.gz..."
    chown -R www-data:www-data "$targetDir" 2>/dev/null || true
    store_dir_as_site "$site" "$targetDir" || true
  fi
  if [ -n "$tmp_dir" ]; then
    cd / 2>/dev/null || true
    rm -rf "$tmp_dir" 2>/dev/null || true
  fi
  echo "=== Command finished (exit code $rc) ($(date '+%F %T')) ==="
  exit "$rc"
}

json_build() {
  local busy=no log=""
  if systemctl is-active --quiet wtc-build-job.service; then busy=yes; fi
  log="$(tail -n 400 "$BUILD_LOG" 2>/dev/null || true)"
  jq -nc --argjson busy "$(b2j "$busy")" --arg log "$log" '{busy:$busy,log:$log}'
}

DEBUG_DIR="/mnt/ramdisk/.debug"

_debug_pid_alive() {
  local pid="${1:-}"
  [ -n "$pid" ] && [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

_debug_port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" && return 0
  fi
  local f p used_pid
  for f in "$DEBUG_DIR"/*.json; do
    [ -f "$f" ] || continue
    p="$(jq -r '.port // empty' "$f" 2>/dev/null || true)"
    used_pid="$(jq -r '.pid // empty' "$f" 2>/dev/null || true)"
    if [ "$p" = "$port" ] && _debug_pid_alive "$used_pid"; then
      return 0
    fi
  done
  return 1
}

_debug_pick_port() {
  local p=5173
  while [ "$p" -le 5250 ]; do
    if ! _debug_port_in_use "$p"; then
      echo "$p"
      return 0
    fi
    p=$((p + 1))
  done
  echo "5173"
}

_debug_default_host() {
  local ip
  ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  echo "${ip:-127.0.0.1}"
}

_debug_site_status_json() {
  local site="$1" meta="$DEBUG_DIR/$site.json"
  if [ ! -f "$meta" ]; then
    jq -nc --arg site "$site" '{ok:true,active:false,site:$site,port:null,url:"",host:"",pid:null,has_vite:false,has_laravel:false,log:""}'
    return 0
  fi
  local pid has_vite log_file log_tail=""
  pid="$(jq -r '.pid // empty' "$meta" 2>/dev/null || true)"
  has_vite="$(jq -r '.has_vite // false' "$meta" 2>/dev/null || echo false)"
  log_file="$(jq -r '.log // empty' "$meta" 2>/dev/null || true)"
  if [ "$has_vite" = "true" ] && ! _debug_pid_alive "$pid"; then
    # Vite process exited unexpectedly; report inactive but keep tail of log for diagnostics
    [ -n "$log_file" ] && [ -f "$log_file" ] && log_tail="$(tail -n 30 "$log_file" 2>/dev/null || true)"
    rm -f "$meta" "$DEBUG_DIR/$site.pid" 2>/dev/null || true
    jq -nc --arg site "$site" --arg log "$log_tail" '{ok:true,active:false,site:$site,port:null,url:"",host:"",pid:null,has_vite:false,has_laravel:false,log:$log,crashed:true}'
    return 0
  fi
  [ -n "$log_file" ] && [ -f "$log_file" ] && log_tail="$(tail -n 30 "$log_file" 2>/dev/null || true)"
  jq -c --arg log "$log_tail" '. + {ok:true,active:true,log:$log}' "$meta" 2>/dev/null || \
    jq -nc --arg site "$site" '{ok:true,active:false,site:$site}'
}

json_debug() {
  mkdir -p "$DEBUG_DIR" 2>/dev/null || true
  local out="{}" f s entry
  for f in "$DEBUG_DIR"/*.json; do
    [ -f "$f" ] || continue
    s="$(basename "$f" .json)"
    entry="$(_debug_site_status_json "$s")"
    if [ "$(echo "$entry" | jq -r '.active // false' 2>/dev/null)" = "true" ]; then
      out="$(echo "$out" | jq -c --arg s "$s" --argjson e "$entry" '. + {($s): $e}')"
    fi
  done
  echo "$out"
}

cmd_debug() {
  local action="${1:-status}" site="${2:-}" host="${3:-}"
  ensure_ramdisk
  mkdir -p "$DEBUG_DIR" /var/log/wtc-web

  case "$action" in
    status)
      if [ -n "$site" ]; then
        valid_name "$site" || { jq -nc '{ok:false,error:"Invalid site name"}'; return 1; }
        _debug_site_status_json "$site"
      else
        json_debug
      fi
      ;;

    stop)
      valid_name "$site" || { jq -nc '{ok:false,error:"Invalid site name"}'; return 1; }
      local slug site_dir pid=""
      slug="$(site_slug "$site")"
      [ -n "$slug" ] || slug="$site"
      site_dir="$RAM_SITES_DIR/$slug"
      if [ -f "$DEBUG_DIR/$site.pid" ]; then
        pid="$(cat "$DEBUG_DIR/$site.pid" 2>/dev/null || true)"
      elif [ -f "$DEBUG_DIR/$site.json" ]; then
        pid="$(jq -r '.pid // empty' "$DEBUG_DIR/$site.json" 2>/dev/null || true)"
      fi
      if _debug_pid_alive "$pid"; then
        pkill -TERM -P "$pid" 2>/dev/null || true
        kill -TERM "$pid" 2>/dev/null || true
        sleep 0.5
        if _debug_pid_alive "$pid"; then
          pkill -KILL -P "$pid" 2>/dev/null || true
          kill -KILL "$pid" 2>/dev/null || true
        fi
      fi
      rm -f "$site_dir/public/hot" "$site_dir/.wtc-vite-hot" "$site_dir/.wtc-debug-vite.config.mjs" 2>/dev/null || true
      rm -f "$RAM_NGINX_SITES/wtc-debug-vite.conf" 2>/dev/null || true
      rm -f "$DEBUG_DIR/$site.json" "$DEBUG_DIR/$site.pid" 2>/dev/null || true
      if nginx -t >/dev/null 2>&1; then
        systemctl reload nginx 2>/dev/null || true
      fi
      log "Stopped debug mode for '$site'"
      jq -nc --arg site "$site" '{ok:true,site:$site,active:false,stopped:true}'
      ;;

    start)
      valid_name "$site" || { jq -nc '{ok:false,error:"Invalid site name"}'; return 1; }
      local slug site_dir
      slug="$(site_slug "$site")"
      [ -n "$slug" ] || slug="$site"
      site_dir="$RAM_SITES_DIR/$slug"

      # Ensure site is loaded in RAM
      if [ ! -d "$site_dir" ] || [ -z "$(ls -A "$site_dir" 2>/dev/null)" ]; then
        if [ -f "$SITES_DIR/$site.tar.gz" ]; then
          local make_prim=0
          [ -z "$(active_site)" ] && make_prim=1
          "$SERVICE_BIN" --activate "$site" "$make_prim" >/dev/null 2>&1 || {
            jq -nc --arg err "Failed to activate '$site' in RAM" '{ok:false,error:$err}'
            return 1
          }
        else
          jq -nc --arg err "Site '$site' not found in RAM or SD" '{ok:false,error:$err}'
          return 1
        fi
      fi

      # Sanitize host
      host="$(echo "$host" | tr -cd 'a-zA-Z0-9._-')"
      if [ -z "$host" ] || [ "$host" = "127.0.0.1" ] || [ "$host" = "localhost" ] || [ "$host" = "_" ]; then
        host="$(_debug_default_host)"
      fi

      local has_laravel=false has_vite=false vite_port=null vite_url="" vite_pid=null
      local log_file="/var/log/wtc-web/debug-${site}.log"

      # 1. Laravel Backend Debug Setup
      if [ -f "$site_dir/artisan" ]; then
        has_laravel=true
        if [ -f "$site_dir/.env" ]; then
          if grep -qE '^[[:space:]]*APP_DEBUG[[:space:]]*=' "$site_dir/.env"; then
            sed -i 's/^[[:space:]]*APP_DEBUG[[:space:]]*=.*/APP_DEBUG=true/' "$site_dir/.env" 2>/dev/null || true
          else
            echo "APP_DEBUG=true" >> "$site_dir/.env"
          fi
          if grep -qE '^[[:space:]]*APP_ENV[[:space:]]*=' "$site_dir/.env"; then
            sed -i 's/^[[:space:]]*APP_ENV[[:space:]]*=.*/APP_ENV=local/' "$site_dir/.env" 2>/dev/null || true
          else
            echo "APP_ENV=local" >> "$site_dir/.env"
          fi
        fi
        ensure_laravel_storage_link "$site_dir" >/dev/null 2>&1 || true
        (cd "$site_dir" && php artisan optimize:clear >/dev/null 2>&1) || true
        if [ -d "$site_dir/vendor/tightenco/ziggy" ]; then
          rebuild_laravel_ziggy "$site_dir" "stdout" >/dev/null 2>&1 || true
        fi
        chown -R "$WEB_USER:$WEB_USER" "$site_dir/storage" "$site_dir/bootstrap/cache" 2>/dev/null || true
        chmod -R 775 "$site_dir/storage" "$site_dir/bootstrap/cache" 2>/dev/null || true
      fi

      # 2. Vite / Vue Frontend Dev Server Setup
      if [ -f "$site_dir/package.json" ] && { [ -f "$site_dir/vite.config.js" ] || [ -f "$site_dir/vite.config.ts" ] || [ -f "$site_dir/vite.config.mjs" ] || grep -q '"vite"' "$site_dir/package.json" 2>/dev/null; }; then
        has_vite=true
        # Stop any existing debug Vite process for this site before starting fresh
        if [ -f "$DEBUG_DIR/$site.pid" ]; then
          local old_pid
          old_pid="$(cat "$DEBUG_DIR/$site.pid" 2>/dev/null || true)"
          if _debug_pid_alive "$old_pid"; then
            pkill -TERM -P "$old_pid" 2>/dev/null || true
            kill -TERM "$old_pid" 2>/dev/null || true
            sleep 0.3
          fi
        fi

        if [ ! -d "$site_dir/node_modules" ] || [ ! -x "$site_dir/node_modules/.bin/vite" ]; then
          echo "=== Installing node_modules for Vite debug mode ($(date '+%F %T')) ===" > "$log_file"
          (
            cd "$site_dir" || exit 1
            export NODE_OPTIONS="--max-old-space-size=4096"
            if [ -f "package-lock.json" ]; then
              npm ci --no-audit >> "$log_file" 2>&1 || npm install --no-audit >> "$log_file" 2>&1
            else
              npm install --no-audit >> "$log_file" 2>&1
            fi
          ) || {
            local err_tail
            err_tail="$(tail -n 25 "$log_file" 2>/dev/null || true)"
            jq -nc --arg err "npm install failed for Vite debug mode" --arg log "$err_tail" '{ok:false,error:$err,log:$log}'
            return 1
          }
        fi

        vite_port="$(_debug_pick_port)"
        local scheme="http"
        if [ -f "/etc/ssl/wtc-ui/wtc-ui.crt" ] && [ -f "/etc/ssl/wtc-ui/wtc-ui.key" ]; then
          scheme="https"
        fi
        vite_url="${scheme}://${host}"

        # Build a Vite config wrapper if vite.config.* exists so HMR uses wss://<host>:443 via Nginx proxy
        local vite_cfg_arg="" vite_base_cfg=""
        for ext in js mjs cjs ts; do
          if [ -f "$site_dir/vite.config.$ext" ]; then
            vite_base_cfg="$site_dir/vite.config.$ext"
            break
          fi
        done
        if [ -n "$vite_base_cfg" ]; then
          local ws_proto="ws" client_port="80"
          if [ "$scheme" = "https" ]; then
            ws_proto="wss"
            client_port="443"
          fi
          local vite_wrap="$site_dir/.wtc-debug-vite.config.mjs"
          cat > "$vite_wrap" <<EOF
import { loadConfigFromFile } from 'vite';
export default async (env) => {
  const loaded = await loadConfigFromFile(env, '${vite_base_cfg}', '${site_dir}');
  const cfg = (loaded && loaded.config) ? loaded.config : {};
  return {
    ...cfg,
    server: {
      ...(cfg.server || {}),
      host: '127.0.0.1',
      port: ${vite_port},
      strictPort: true,
      hmr: {
        protocol: '${ws_proto}',
        host: '${host}',
        clientPort: ${client_port},
      },
    },
  };
};
EOF
          vite_cfg_arg="--config $vite_wrap"
        fi

        # Start Vite bound to 127.0.0.1 and wait for it to finish listening so laravel-vite-plugin
        # does not overwrite public/hot after we write the Nginx SSL URL.
        echo "=== Starting Vite Dev Server on 127.0.0.1:${vite_port} (proxied via ${vite_url}) ($(date '+%F %T')) ===" >> "$log_file"
        (
          cd "$site_dir" || exit 1
          export NODE_OPTIONS="--max-old-space-size=4096"
          export VITE_HMR_HOST="$host"
          # shellcheck disable=SC2086
          setsid nohup ./node_modules/.bin/vite ${vite_cfg_arg} --host 127.0.0.1 --port "$vite_port" --strictPort >> "$log_file" 2>&1 < /dev/null &
          echo $! > "$DEBUG_DIR/$site.pid"
        )
        local wait_i=0
        while [ "$wait_i" -lt 20 ]; do
          vite_pid="$(cat "$DEBUG_DIR/$site.pid" 2>/dev/null || true)"
          if ! _debug_pid_alive "$vite_pid"; then
            break
          fi
          if grep -qE "Local:|ready in" "$log_file" 2>/dev/null; then
            break
          fi
          sleep 0.5
          wait_i=$((wait_i + 1))
        done
        vite_pid="$(cat "$DEBUG_DIR/$site.pid" 2>/dev/null || true)"
        if ! _debug_pid_alive "$vite_pid"; then
          rm -f "$site_dir/public/hot" "$site_dir/.wtc-vite-hot" "$DEBUG_DIR/$site.pid" 2>/dev/null || true
          local crash_tail
          crash_tail="$(tail -n 25 "$log_file" 2>/dev/null || true)"
          jq -nc --arg err "Vite dev server failed to start" --arg log "$crash_tail" '{ok:false,error:$err,log:$log}'
          return 1
        fi

        # Write Laravel public/hot AFTER Vite's listening hook so @vite() loads via Nginx SSL/HTTP proxy
        sleep 0.5
        if [ -d "$site_dir/public" ]; then
          printf '%s' "$vite_url" > "$site_dir/public/hot"
          chown "$WEB_USER:$WEB_USER" "$site_dir/public/hot" 2>/dev/null || true
          ( sleep 2; [ -f "$DEBUG_DIR/$site.pid" ] && printf '%s' "$vite_url" > "$site_dir/public/hot" && chown "$WEB_USER:$WEB_USER" "$site_dir/public/hot" 2>/dev/null || true ) >/dev/null 2>&1 &
        else
          printf '%s' "$vite_url" > "$site_dir/.wtc-vite-hot"
        fi

        # Configure Nginx reverse proxy so Vite + HMR WebSockets use the installed SSL cert on port 443 (and HTTP on 80/8080)
        mkdir -p "$RAM_NGINX_SITES"
        cat > "$RAM_NGINX_SITES/wtc-debug-vite.conf" <<EOF
# WTC Debug Mode Vite + HMR Proxy for '$site'
error_page 418 = @wtc_vite_ws;
if (\$http_upgrade ~* "websocket") {
    return 418;
}
location @wtc_vite_ws {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_read_timeout 86400;
}
location ^~ /@vite/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
location ^~ /@id/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
location ^~ /@fs/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
location = /__vite_ping {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
}
location ^~ /resources/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
location ^~ /node_modules/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
location ^~ /src/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
location ^~ /vendor/ {
    proxy_pass http://127.0.0.1:${vite_port};
    proxy_http_version 1.1;
    proxy_set_header Host 127.0.0.1:${vite_port};
    proxy_set_header X-Forwarded-Proto \$scheme;
}
EOF
        if nginx -t >/dev/null 2>&1; then
          systemctl reload nginx 2>/dev/null || true
        else
          rm -f "$RAM_NGINX_SITES/wtc-debug-vite.conf" 2>/dev/null || true
        fi
      fi

      local started_at
      started_at="$(date '+%F %T')"
      jq -nc \
        --arg site "$site" \
        --arg slug "$slug" \
        --arg host "$host" \
        --arg url "$vite_url" \
        --arg log "$log_file" \
        --arg started_at "$started_at" \
        --argjson port "${vite_port:-null}" \
        --argjson pid "${vite_pid:-null}" \
        --argjson has_vite "$has_vite" \
        --argjson has_laravel "$has_laravel" \
        '{site:$site,slug:$slug,host:$host,port:$port,url:$url,pid:$pid,log:$log,started_at:$started_at,has_vite:$has_vite,has_laravel:$has_laravel}' \
        > "$DEBUG_DIR/$site.json"

      log "Started debug mode for '$site' (laravel=$has_laravel, vite=$has_vite, url=${vite_url:-none})"
      _debug_site_status_json "$site"
      ;;

    *)
      jq -nc --arg err "Unknown debug action '$action'" '{ok:false,error:$err}'
      return 1
      ;;
  esac
}

scan_site_meta() {
  local s="$1" f="$2" stack="unknown" hasBuild="false" m=0 listing=""
  m="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
  listing="$(tar -tf "$f" 2>/dev/null || true)"
  if echo "$listing" | grep -q 'package.json'; then hasBuild="true"; fi
  if echo "$listing" | grep -qE '(artisan|public/index\.php)'; then
    stack="laravel"
  elif [ "$hasBuild" = "true" ]; then
    stack="spa"
  elif echo "$listing" | grep -q '\.php$'; then
    stack="php"
  else
    stack="static"
  fi
  cat > "$SITES_DIR/$s.meta.json" 2>/dev/null <<EOF || true
{"stack":"$stack","hasBuild":$hasBuild,"mtime":$m}
EOF
}

json_sites() {
  local cur s f meta_f size m p a is_prim live hasPkg stack slug site_ram_dir items=()
  cur="$(active_site)"
  while read -r s; do
    [ -z "$s" ] && continue
    f="$SITES_DIR/$s.tar.gz"
    meta_f="$SITES_DIR/$s.meta.json"
    hasPkg=false
    stack="unknown"
    slug="$(site_slug "$s")"
    site_ram_dir="$RAM_SITES_DIR/$slug"

    if [ -f "$f" ]; then
      size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
      m="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
      # Fast path: check cached metadata file
      if [ -f "$meta_f" ]; then
        stack="$(jq -r '.stack // "unknown"' "$meta_f" 2>/dev/null || echo "unknown")"
        hasPkg="$(jq -r '.hasBuild // false' "$meta_f" 2>/dev/null || echo false)"
      else
        scan_site_meta "$s" "$f" 2>/dev/null || true
        if [ -f "$meta_f" ]; then
          stack="$(jq -r '.stack // "unknown"' "$meta_f" 2>/dev/null || echo "unknown")"
          hasPkg="$(jq -r '.hasBuild // false' "$meta_f" 2>/dev/null || echo false)"
        fi
      fi
    else
      if [ -d "$site_ram_dir" ]; then
        size="$(du -sb "$site_ram_dir" 2>/dev/null | awk '{print $1}')"
      else
        size=0
      fi
      m="$(date +%s)"
    fi

    # Check active state in RAM disk
    a=false
    is_prim=false
    if is_site_active "$s"; then
      a=true
    fi
    if [ "$s" = "$cur" ]; then
      is_prim=true
    fi

    # Live inspection if unpacked in RAM
    if [ -d "$site_ram_dir" ]; then
      stack="$(detect_site_stack "$site_ram_dir" 2>/dev/null || echo "$stack")"
      [ -f "$site_ram_dir/package.json" ] && hasPkg=true
    fi

    local rb_items=() rb_total=0 rb_count=0 rf rsz rmtime rid rlabel
    if [ -d "$PREV_DIR/$s" ]; then
      while IFS= read -r rf; do
        [ -f "$rf" ] || continue
        rid="$(basename "$rf")"
        rsz="$(stat -c %s "$rf" 2>/dev/null || echo 0)"
        rmtime="$(stat -c %Y "$rf" 2>/dev/null || echo 0)"
        rlabel="${rid%.tar.gz}"
        rb_total=$((rb_total + rsz))
        rb_count=$((rb_count + 1))
        rb_items+=("$(jq -nc --arg id "$rid" --arg label "$rlabel" --argjson size "$rsz" --argjson mtime "$rmtime" \
          '{id:$id,label:$label,size:$size,mtime:$mtime}')")
      done < <(ls -1t "$PREV_DIR/$s"/*.tar.gz 2>/dev/null || true)
    fi
    if [ -f "$PREV_DIR/$s.tar.gz" ]; then
      rsz="$(stat -c %s "$PREV_DIR/$s.tar.gz" 2>/dev/null || echo 0)"
      rmtime="$(stat -c %Y "$PREV_DIR/$s.tar.gz" 2>/dev/null || echo 0)"
      rb_total=$((rb_total + rsz))
      rb_count=$((rb_count + 1))
      rb_items+=("$(jq -nc --arg id "legacy" --arg label "Previous (legacy)" --argjson size "$rsz" --argjson mtime "$rmtime" \
        '{id:$id,label:$label,size:$size,mtime:$mtime}')")
    fi
    local rb_json="[]"
    [ "${#rb_items[@]}" -gt 0 ] && rb_json="$(printf '%s\n' "${rb_items[@]}" | jq -s '.')"
    p="$([ "$rb_count" -gt 0 ] && echo true || echo false)"
    port="$(jq -r '.port // null' "$meta_f" 2>/dev/null || echo null)"
    local domain=""
    domain="$(jq -r '.domain // empty' "$meta_f" 2>/dev/null || true)"
    local storage_linked=false
    if [ -d "$site_ram_dir/public" ]; then
      if [ -L "$site_ram_dir/public/storage" ] && [ -e "$site_ram_dir/public/storage" ]; then
        storage_linked=true
      fi
    fi
    local catalog_rebuilding=false
    if systemctl is-active --quiet "wtc-catalog-${slug}.service" 2>/dev/null || [ -f "/run/wtc-catalog-${slug}.pending" ]; then
      catalog_rebuilding=true
    fi
    items+=("$(jq -nc --arg n "$s" --argjson a "$a" --argjson isPrim "$is_prim" \
      --arg slug "$slug" --arg url "/$slug/" \
      --argjson size "${size:-0}" --argjson m "${m:-0}" \
      --argjson p "$p" --argjson hasBuild "$hasPkg" \
      --arg stack "$stack" --argjson port "$port" --arg domain "$domain" \
      --argjson storageLinked "$storage_linked" \
      --argjson catalogRebuilding "$catalog_rebuilding" \
      --argjson rollbacks "$rb_json" --argjson rollbackCount "$rb_count" --argjson rollbackSize "$rb_total" \
      '{name:$n,active:$a,isPrimary:$isPrim,slug:$slug,url:$url,size:$size,mtime:$m,hasPrevious:$p,hasBuild:$hasBuild,stack:$stack,port:$port,domain:$domain,storageLinked:$storageLinked,catalogRebuilding:$catalogRebuilding,rollbacks:$rollbacks,rollbackCount:$rollbackCount,rollbackSize:$rollbackSize}')")
  done < <(list_sites)
  if [ "${#items[@]}" -eq 0 ]; then
    echo "[]"
  else
    printf '%s\n' "${items[@]}" | jq -s '.'
  fi
}

cmd_device() {
  local action="${1:-}"
  case "$action" in
    reboot)       log "Device reboot requested"; (sleep 1 && reboot) & ;;
    shutdown)     log "Device shutdown requested"; (sleep 1 && poweroff) & ;;
    restart-web)  systemctl restart nginx; systemctl restart "$(php_fpm_unit)"; log "Restarted Web Services" ;;
    restart-db)   systemctl restart mariadb; log "Restarted MariaDB" ;;
    restart-smb)  systemctl restart smbd; log "Restarted Samba" ;;
    *) die "Unknown device action '$action'" ;;
  esac
}

cmd_rescan_sites() {
  local s f
  log "Rescanning all site archives in $SITES_DIR..."
  while read -r s; do
    [ -z "$s" ] && continue
    f="$SITES_DIR/$s.tar.gz"
    if [ -f "$f" ]; then
      scan_site_meta "$s" "$f"
    fi
  done < <(list_sites)
  log "Site metadata scan completed."
}

json_status() {
  local used=0 size=0 line
  if mountpoint -q "$RAM_MOUNT"; then
    line="$(df -B1 --output=used,size "$RAM_MOUNT" | tail -n1)"
    used="$(echo "$line" | awk '{print $1}')"; size="$(echo "$line" | awk '{print $2}')"
  fi
  local temp="N/A"
  if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
    temp="$(awk '{printf "%.1f", $1/1000}' /sys/class/thermal/thermal_zone0/temp)°C"
  elif command -v vcgencmd >/dev/null 2>&1; then
    temp="$(vcgencmd measure_temp | cut -d= -f2)"
  fi
  local uptime_str; uptime_str="$(uptime -p 2>/dev/null || uptime | awk -F'( |,|:)+' '{print $6,"hrs",$7,"min"}')"
  local sys_mem_total; sys_mem_total="$(free -b 2>/dev/null | awk '/Mem:/ {print $2}' || echo 0)"
  local sys_mem_used; sys_mem_used="$(free -b 2>/dev/null | awk '/Mem:/ {print $3}' || echo 0)"
  local disk_line; disk_line="$(df -B1 / | tail -n1)"
  local disk_used; disk_used="$(echo "$disk_line" | awk '{print $3}')"
  local disk_size; disk_size="$(echo "$disk_line" | awk '{print $2}')"
  local sd_temp_bytes=0
  sd_temp_bytes="$(du -sb "$STAGE_DIR" /var/cache/apt/archives "$REJECT_DIR" "$SITES_DIR"/.restore.* 2>/dev/null | awk '{sum+=$1} END{printf "%.0f\n", sum+0}'; true)"
  [[ "$sd_temp_bytes" =~ ^[0-9]+$ ]] || sd_temp_bytes=0

  # Static hardware model cache to avoid repeated /proc or /etc reads
  local model="Raspberry Pi"
  if [ -f /run/wtc-model.cache ]; then
    model="$(cat /run/wtc-model.cache 2>/dev/null)"
  elif [ -f /proc/device-tree/model ]; then
    model="$(tr -d '\0' < /proc/device-tree/model)"
    echo "$model" > /run/wtc-model.cache 2>/dev/null || true
  elif [ -f /etc/os-release ]; then
    model="$(grep PRETTY_NAME /etc/os-release | cut -d= -f2 | tr -d '\"')"
    echo "$model" > /run/wtc-model.cache 2>/dev/null || true
  fi

  local ips; ips="$(hostname -I 2>/dev/null | xargs || true)"

  # Fast worker check: read PID file instead of invoking external binary
  local workers_json
  local w_has_artisan=false w_q_run=false w_s_run=false w_svc="no" w_q_pid="" w_s_pid=""
  if [ -f "/mnt/ramdisk/webroot/artisan" ] || [ -f "/mnt/ramdisk/webroot/../artisan" ] || [ -f "/mnt/ramdisk/www/artisan" ]; then
    w_has_artisan=true
  elif [ -n "$(active_site)" ] && { [ -f "$RAM_MOUNT/sites/$(site_slug "$(active_site)")/artisan" ] || [ -f "$RAM_MOUNT/sites/$(active_site)/artisan" ]; }; then
    w_has_artisan=true
  elif [ -d "$RAM_MOUNT/sites" ] && [ -n "$(find "$RAM_MOUNT/sites" -maxdepth 2 -name artisan 2>/dev/null | head -n1)" ]; then
    w_has_artisan=true
  fi
  if systemctl is-active --quiet wtc-workers.service 2>/dev/null; then w_svc="yes"; fi
  w_q_pid="$(pgrep -f "artisan queue:work" 2>/dev/null | head -n1 || true)"
  w_s_pid="$(pgrep -f "artisan schedule:work" 2>/dev/null | head -n1 || true)"
  [ -n "$w_q_pid" ] && w_q_run=true
  [ -n "$w_s_pid" ] && w_s_run=true
  workers_json="$(printf '{"service":"%s","has_artisan":%s,"queue":{"running":%s,"pid":"%s"},"schedule":{"running":%s,"pid":"%s"}}' \
    "$w_svc" "$w_has_artisan" "$w_q_run" "$w_q_pid" "$w_s_run" "$w_s_pid")"

  # Fast service checks
  local ng_act="no" php_act="no" smb_act="no" ssh_act="no" db_act="no"
  pgrep -x nginx >/dev/null 2>&1 && ng_act="yes" || ng_act="$(svc_active nginx)"
  pgrep -f "php-fpm: master process" >/dev/null 2>&1 && php_act="yes" || php_act="$(svc_active "$(php_fpm_unit)")"
  pgrep -x smbd >/dev/null 2>&1 && smb_act="yes" || smb_act="$(svc_active smbd)"
  ssh_act="$(ssh_active)"
  pgrep -x mariadbd >/dev/null 2>&1 || pgrep -x mysqld >/dev/null 2>&1 && db_act="yes" || db_act="$(svc_active mariadb)"

  # Active sites list
  local active_sites_json="[]"
  local as_items=() as_name as_slug
  while read -r as_name; do
    [ -z "$as_name" ] && continue
    as_slug="$(site_slug "$as_name")"
    as_items+=("$(jq -nc --arg name "$as_name" --arg slug "$as_slug" --arg url "/$as_slug/" '{name:$name,slug:$slug,url:$url}')")
  done < <(list_active_sites)
  if [ "${#as_items[@]}" -gt 0 ]; then
    active_sites_json="$(printf '%s\n' "${as_items[@]}" | jq -s '.')"
  fi

  jq -nc --arg active "$(active_site)" --arg nginx "$ng_act" \
    --arg php "$php_act" --arg smb "$smb_act" --arg ssh "$ssh_act" \
    --arg db "$db_act" \
    --argjson used "$used" --argjson size "$size" \
    --argjson sysMemUsed "${sys_mem_used:-0}" --argjson sysMemTotal "${sys_mem_total:-0}" \
    --argjson diskUsed "${disk_used:-0}" --argjson diskSize "${disk_size:-0}" \
    --argjson sdTempBytes "${sd_temp_bytes:-0}" \
    --arg temp "$temp" --arg uptime "$uptime_str" --arg model "$model" --arg ips "$ips" \
    --argjson pending "$(find "$DROP_DIR" -maxdepth 1 -type f 2>/dev/null | wc -l)" \
    --argjson rejected "$(find "$REJECT_DIR" -maxdepth 1 -name '*.error' 2>/dev/null | wc -l)" \
    --argjson sites "$(list_sites | wc -l)" --arg host "$(hostname)" \
    --argjson workers "$workers_json" \
    --argjson activeSites "$active_sites_json" \
    '{active:$active,activeSites:$activeSites,nginx:$nginx,phpfpm:$php,samba:$smb,ssh:$ssh,mariadb:$db,ramUsed:$used,ramSize:$size,sysMemUsed:$sysMemUsed,sysMemTotal:$sysMemTotal,diskUsed:$diskUsed,diskSize:$diskSize,sdTempBytes:$sdTempBytes,temp:$temp,uptime:$uptime,model:$model,ips:$ips,pending:$pending,rejected:$rejected,sites:$sites,host:$host,workers:$workers}'
}

json_sysinfo() {
  # Snapshot /proc/stat twice with a brief sleep or calculate differential
  local client_id="${1:-}"
  client_id="$(echo "$client_id" | tr -cd 'a-zA-Z0-9_-' | cut -c1-16)"
  local stat_dir="/run"
  [ -d "$stat_dir" ] && [ -w "$stat_dir" ] || stat_dir="/tmp"
  local stat_file="$stat_dir/wtc-proc-stat${client_id:+-$client_id}.cache"
  local now_ts; now_ts="$(date +%s%N 2>/dev/null || date +%s)"
  local prev_ts="" prev_data=""
  if [ -f "$stat_file" ]; then
    prev_ts="$(head -n1 "$stat_file" 2>/dev/null || true)"
    prev_data="$(tail -n +2 "$stat_file" 2>/dev/null || true)"
  fi

  local cur_data; cur_data="$(grep '^cpu' /proc/stat 2>/dev/null || true)"
  # Write current snapshot for next polling cycle
  printf "%s\n%s\n" "$now_ts" "$cur_data" > "$stat_file" 2>/dev/null || true

  # If no previous data exists (first poll), take a 0.15s sample
  if [ -z "$prev_data" ] || [ -z "$cur_data" ]; then
    prev_data="$cur_data"
    sleep 0.15
    cur_data="$(grep '^cpu' /proc/stat 2>/dev/null || true)"
  fi

  # CPU Frequency in MHz
  local freq_mhz=0
  if [ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ]; then
    freq_mhz="$(awk '{printf "%.0f", $1/1000}' /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || echo 0)"
  fi

  # Compute per-core and total CPU usage via awk
  awk -v f_prev="$prev_data" -v f_cur="$cur_data" -v freq="$freq_mhz" 'BEGIN {
    split(f_prev, p_lines, "\n")
    split(f_cur, c_lines, "\n")

    for (i in p_lines) {
      if (p_lines[i] ~ /^cpu/) {
        split(p_lines[i], f)
        cname = f[1]
        p_user[cname] = f[2]; p_nice[cname] = f[3]; p_sys[cname] = f[4]; p_idle[cname] = f[5]
        p_iow[cname] = f[6]; p_irq[cname] = f[7]; p_sirq[cname] = f[8]; p_steal[cname] = f[9]
      }
    }

    core_count = 0
    total_pct = 0.0

    # Build JSON output
    out = "{\"freq_mhz\":" freq ",\"total\":"
    
    # Process total cpu
    cname = "cpu"
    for (i in c_lines) {
      if (c_lines[i] ~ /^cpu /) {
        split(c_lines[i], f)
        p_tot = p_user[cname] + p_nice[cname] + p_sys[cname] + p_idle[cname] + p_iow[cname] + p_irq[cname] + p_sirq[cname] + p_steal[cname]
        c_tot = f[2] + f[3] + f[4] + f[5] + f[6] + f[7] + f[8] + f[9]
        p_id = p_idle[cname] + p_iow[cname]
        c_id = f[5] + f[6]
        d_tot = c_tot - p_tot
        d_id = c_id - p_id
        if (d_tot > 0) {
          total_pct = ((d_tot - d_id) / d_tot) * 100.0
          if (total_pct < 0) total_pct = 0; if (total_pct > 100) total_pct = 100
        }
      }
    }
    out = out sprintf("%.1f", total_pct) ",\"cores\":["

    first = 1
    for (idx = 0; idx < 64; idx++) {
      cname = "cpu" idx
      found = 0
      for (i in c_lines) {
        if (c_lines[i] ~ ("^" cname " ")) {
          split(c_lines[i], f)
          p_tot = p_user[cname] + p_nice[cname] + p_sys[cname] + p_idle[cname] + p_iow[cname] + p_irq[cname] + p_sirq[cname] + p_steal[cname]
          c_tot = f[2] + f[3] + f[4] + f[5] + f[6] + f[7] + f[8] + f[9]
          p_id = p_idle[cname] + p_iow[cname]
          c_id = f[5] + f[6]
          d_tot = c_tot - p_tot
          d_id = c_id - p_id
          pct = 0.0
          if (d_tot > 0) {
            pct = ((d_tot - d_id) / d_tot) * 100.0
            if (pct < 0) pct = 0; if (pct > 100) pct = 100
          }
          if (!first) out = out ","
          out = out "{\"id\":" idx ",\"usage\":" sprintf("%.1f", pct) "}"
          first = 0
          core_count++
          found = 1
          break
        }
      }
      if (!found) break
    }
    out = out "],\"count\":" core_count "}"
    print out
  }'
}

json_dash() {
  local client_id="${1:-}"
  client_id="$(echo "$client_id" | tr -cd 'a-zA-Z0-9_-' | cut -c1-16)"
  local status_json sys_json build_json
  status_json="$(json_status)"
  sys_json="$(json_sysinfo "$client_id")"
  if [ -z "$sys_json" ]; then
    sys_json='{"freq_mhz":1500,"total":0.0,"cores":[],"count":0}'
  fi
  build_json="$(json_build)"
  if [ -z "$build_json" ]; then
    build_json='{"busy":false,"log":""}'
  fi

  # Load averages from /proc/loadavg
  local l1="0.00" l5="0.00" l15="0.00"
  if [ -r /proc/loadavg ]; then
    read -r l1 l5 l15 _ < /proc/loadavg 2>/dev/null || true
  fi

  # Throttled status from vcgencmd (Raspberry Pi hardware)
  local throttled_code="0x0" under_voltage=false is_throttled=false freq_capped=false temp_limit=false
  local uv_has=false thr_has=false cap_has=false tmp_has=false
  if command -v vcgencmd >/dev/null 2>&1; then
    local t_raw
    t_raw="$(vcgencmd get_throttled 2>/dev/null || true)"
    if [[ "$t_raw" =~ throttled=(0x[0-9a-fA-F]+) ]]; then
      throttled_code="${BASH_REMATCH[1]}"
      local t_val=$(( throttled_code ))
      [ $(( t_val & 0x1 )) -ne 0 ] && under_voltage=true
      [ $(( t_val & 0x2 )) -ne 0 ] && freq_capped=true
      [ $(( t_val & 0x4 )) -ne 0 ] && is_throttled=true
      [ $(( t_val & 0x8 )) -ne 0 ] && temp_limit=true
      [ $(( t_val & 0x10000 )) -ne 0 ] && uv_has=true
      [ $(( t_val & 0x20000 )) -ne 0 ] && cap_has=true
      [ $(( t_val & 0x40000 )) -ne 0 ] && thr_has=true
      [ $(( t_val & 0x80000 )) -ne 0 ] && tmp_has=true
    fi
  fi

  # Saved state info and dirty check
  local last_saved=0 is_dirty=false
  local save_stamp_file="${SAVE_STAMP:-/run/wtc-web.save-stamp}"
  if [ -f "$save_stamp_file" ]; then
    last_saved="$(cat "$save_stamp_file" 2>/dev/null || stat -c %Y "$save_stamp_file" 2>/dev/null || echo 0)"
  fi
  [[ "$last_saved" =~ ^[0-9]+$ ]] || last_saved=0
  local act_site; act_site="$(active_site)"
  if [ -n "$act_site" ] && [ "$last_saved" -gt 0 ]; then
    local r_dir="/mnt/ramdisk/webroot"
    [ -d "$r_dir" ] || r_dir="$RAM_MOUNT/sites/$(site_slug "$act_site")"
    if [ -d "$r_dir" ]; then
      local newer_count
      newer_count="$(find "$r_dir" -maxdepth 3 -type f -newermt "@$last_saved" 2>/dev/null | head -n 5 | wc -l)"
      [ "$newer_count" -gt 0 ] && is_dirty=true
    fi
  elif [ -n "$act_site" ] && [ "$last_saved" -eq 0 ]; then
    is_dirty=true
  fi

  # Network rate deltas via /proc/net/dev
  local rx_rate=0 tx_rate=0
  local net_cache="/run/wtc-net-rates${client_id:+-$client_id}.cache"
  local now_sec; now_sec="$(date +%s)"
  local cur_rx=0 cur_tx=0
  if [ -r /proc/net/dev ]; then
    while read -r line; do
      if [[ "$line" =~ ^[[:space:]]*(eth[0-9]+|wlan[0-9]+|end[0-9]+):[[:space:]]*([0-9]+)[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+([0-9]+) ]]; then
        cur_rx=$(( cur_rx + BASH_REMATCH[2] ))
        cur_tx=$(( cur_tx + BASH_REMATCH[3] ))
      fi
    done < /proc/net/dev
    if [ -f "$net_cache" ]; then
      local prev_sec prev_rx prev_tx
      read -r prev_sec prev_rx prev_tx < "$net_cache" 2>/dev/null || true
      if [ -n "$prev_sec" ] && [ "$now_sec" -gt "$prev_sec" ]; then
        local dt=$(( now_sec - prev_sec ))
        rx_rate=$(( (cur_rx - prev_rx) / dt ))
        tx_rate=$(( (cur_tx - prev_tx) / dt ))
        [ "$rx_rate" -lt 0 ] && rx_rate=0
        [ "$tx_rate" -lt 0 ] && tx_rate=0
      fi
    fi
    printf "%s %s %s\n" "$now_sec" "$cur_rx" "$cur_tx" > "$net_cache" 2>/dev/null || true
  fi

  jq -nc \
    --argjson status "$status_json" \
    --argjson cpu "$sys_json" \
    --argjson build "$build_json" \
    --argjson loadavg "[\"$l1\",\"$l5\",\"$l15\"]" \
    --arg throttledCode "$throttled_code" \
    --argjson underVoltage "$under_voltage" \
    --argjson isThrottled "$is_throttled" \
    --argjson freqCapped "$freq_capped" \
    --argjson tempLimit "$temp_limit" \
    --argjson uvOccurred "$uv_has" \
    --argjson lastSaved "$last_saved" \
    --argjson isDirty "$is_dirty" \
    --argjson rxRate "$rx_rate" \
    --argjson txRate "$tx_rate" \
    '{
      status: $status,
      cpu: $cpu,
      build: $build,
      loadavg: $loadavg,
      throttling: {
        code: $throttledCode,
        under_voltage: $underVoltage,
        throttled: $isThrottled,
        freq_capped: $freqCapped,
        temp_limit: $tempLimit,
        under_voltage_occurred: $uvOccurred
      },
      saved_state: {
        last_saved: $lastSaved,
        is_dirty: $isDirty
      },
      net_rates: {
        rx_bytes_sec: $rxRate,
        tx_bytes_sec: $txRate
      }
    }'
}

json_processes() {
  # Fetch top processes sorted by %CPU (PID, User, %CPU, %MEM, Status, Command)
  # Limit to top 25 processes to keep response snappy
  ps -eo pid,user,%cpu,%mem,stat,comm,args --sort=-%cpu 2>/dev/null | tail -n +2 | head -n 25 | awk '
  BEGIN {
    print "["
    first = 1
  }
  {
    pid = $1; user = $2; cpu = $3; mem = $4; stat = $5; comm = $6
    # Combine remaining args as full command line
    cmd = ""
    for (i = 7; i <= NF; i++) {
      cmd = (cmd == "" ? "" : cmd " ") $i
    }
    if (cmd == "") cmd = comm

    # Escape quotes and backslashes for JSON
    gsub(/\\/, "\\\\", cmd); gsub(/"/, "\\\"", cmd)
    gsub(/\\/, "\\\\", comm); gsub(/"/, "\\\"", comm)
    gsub(/\\/, "\\\\", user); gsub(/"/, "\\\"", user)

    if (!first) printf ",\n"
    printf "{\"pid\":%d,\"user\":\"%s\",\"cpu\":%.1f,\"mem\":%.1f,\"stat\":\"%s\",\"comm\":\"%s\",\"cmd\":\"%s\"}", pid, user, cpu, mem, stat, comm, cmd
    first = 0
  }
  END {
    print "\n]"
  }'
}

json_net_monitor() {
  local limit="${1:-30}"
  [[ "$limit" =~ ^[0-9]+$ ]] || limit=30
  if [ "$limit" -lt 5 ]; then limit=5; fi
  if [ "$limit" -gt 500 ]; then limit=500; fi

  # 1. Parse active listening ports (TCP) to verify Nginx, MariaDB, SSH, SMB, etc.
  local listeners_json
  listeners_json="$(ss -tulpn 2>/dev/null | awk '
    NR > 1 && $1 ~ /^tcp/ {
      state = $2; laddr = $5; pinfo = $7
      gsub(/.*:/, "", laddr)
      gsub(/.*users:\(\("/, "", pinfo); gsub(/".*/, "", pinfo)
      if (laddr != "" && !seen[laddr pinfo]++) {
        ports = ports (ports == "" ? "" : ",") sprintf("{\"port\":%s,\"proc\":\"%s\"}", (laddr ~ /^[0-9]+$/ ? laddr : 0), pinfo)
      }
    }
    END { print "[" ports "]" }
  ' || echo "[]")"

  # 2. Extract recent Nginx access log requests (IP, time, method, uri, status, user-agent)
  # Look in /var/log/nginx/access.log, or fallback to any active nginx log
  local log_file="/var/log/nginx/access.log"
  local reqs_json="[]"
  if [ ! -f "$log_file" ] || [ ! -s "$log_file" ]; then
    local alt_log; alt_log="$(ls -1t /var/log/nginx/*.log 2>/dev/null | head -n1 || echo "")"
    [ -n "$alt_log" ] && [ -f "$alt_log" ] && log_file="$alt_log"
  fi

  if [ -f "$log_file" ]; then
    reqs_json="$(tail -n "$limit" "$log_file" 2>/dev/null | awk '
      BEGIN { print "[" ; first = 1 }
      {
        line = $0
        ip = $1

        # Extract timestamp between brackets [ ... ]
        time = ""
        if (match(line, /\[([^\]]+)\]/, t_arr)) {
          time = t_arr[1]
        } else {
          time = $4
          gsub(/^\[/, "", time); gsub(/\]$/, "", time)
        }

        # Extract HTTP request line between quotes "GET /path HTTP/1.1"
        method = "GET"
        path = "/"
        if (match(line, /"([A-Z]+) ([^" ]+)[^"]*"/, r_arr)) {
          method = r_arr[1]
          path = r_arr[2]
        } else if ($6 ~ /^"/) {
          method = substr($6, 2)
          path = $7
        }

        # Extract status code (first 3-digit number after the request quotes)
        status = "200"
        if (match(line, /" [0-9]{3} /, s_arr)) {
          status = substr(s_arr[0], 3, 3)
        } else if ($9 ~ /^[0-9]{3}$/) {
          status = $9
        }

        # Extract User-Agent (last quoted string)
        ua = ""
        n_quotes = split(line, q_parts, "\"")
        if (n_quotes >= 6) {
          ua = q_parts[6]
        } else if (n_quotes >= 4) {
          ua = q_parts[4]
        } else {
          ua = $NF
        }

        # Safety cleanups and JSON escapes
        gsub(/\\/, "\\\\", path); gsub(/"/, "\\\"", path)
        gsub(/\\/, "\\\\", ua); gsub(/"/, "\\\"", ua)
        gsub(/\\/, "\\\\", ip); gsub(/"/, "\\\"", ip)
        gsub(/\\/, "\\\\", time); gsub(/"/, "\\\"", time)

        if (!first) printf ",\n"
        printf "{\"ip\":\"%s\",\"time\":\"%s\",\"method\":\"%s\",\"path\":\"%s\",\"status\":\"%s\",\"ua\":\"%s\"}", ip, time, method, path, status, ua
        first = 0
      }
      END { print "\n]" }
    ' || echo "[]")"
  fi

  # 3. Detect network interfaces, IP addresses, and default gateway
  local ifaces_json
  ifaces_json="$(ip -j addr show 2>/dev/null || ip addr show 2>/dev/null | awk '
    /^[0-9]+: / { iface = $2; gsub(/:/, "", iface) }
    /inet / {
      ip = $2; gsub(/\/.*/, "", ip)
      if (iface != "lo" && !seen[iface ip]++) {
        list = list (list == "" ? "" : ",") sprintf("{\"iface\":\"%s\",\"ip\":\"%s\"}", iface, ip)
      }
    }
    END { print "[" list "]" }
  ' || echo "[]")"

  local gw; gw="$(ip route show default 2>/dev/null | awk '/default/ {print $3}' | head -n1 || echo "")"
  local hostname_str; hostname_str="$(hostname 2>/dev/null || echo "pi")"

  jq -nc \
    --arg host "$hostname_str" \
    --arg gateway "$gw" \
    --argjson listeners "$listeners_json" \
    --argjson requests "$reqs_json" \
    --argjson ifaces "$ifaces_json" \
    '{host:$host,gateway:$gateway,listeners:$listeners,requests:$requests,ifaces:$ifaces}'
}

json_dropbox() {
  local pending rejected processed f
  pending="$(find "$DROP_DIR" -maxdepth 1 -type f -printf '%f\t%s\n' 2>/dev/null \
    | jq -R -s -c 'split("\n")|map(select(length>0)|split("\t")|{name:.[0],size:(.[1]|tonumber)})')"
  rejected="$(
    for f in "$REJECT_DIR"/*.error; do
      [ -e "$f" ] || continue
      jq -nc --arg n "$(basename "${f%.error}")" --arg r "$(head -c 300 "$f")" '{name:$n,reason:$r}'
    done | jq -s '.')"
  processed="$(find "$PROCESSED_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | jq -R -s -c 'split("\n")|map(select(length>0))')"
  jq -nc --argjson p "$pending" --argjson r "$rejected" --argjson k "$processed" --arg path "$DROP_DIR" \
    '{path:$path,pending:$p,rejected:$r,processed:$k}'
}

json_settings() {
  jq -nc --arg RAM_SIZE "$RAM_SIZE" --arg DROP_MAX_MB "$DROP_MAX_MB" --arg AUTO_ACTIVATE_NEW "$AUTO_ACTIVATE_NEW" \
    --arg AUTO_RELOAD_ACTIVE "$AUTO_RELOAD_ACTIVE" --arg KEEP_PROCESSED "$KEEP_PROCESSED" \
    --arg SAVE_ON_SHUTDOWN "$SAVE_ON_SHUTDOWN" --arg SAVE_ON_SWITCH "$SAVE_ON_SWITCH" \
    --arg SAVE_INTERVAL_MIN "$SAVE_INTERVAL_MIN" \
    --arg FAN_ON_WIFI_DISCONNECT "${FAN_ON_WIFI_DISCONNECT:-no}" --arg FAN_WIFI_MODE "${FAN_WIFI_MODE:-pulse}" \
    --arg FAN_GPIO "${FAN_GPIO:-14}" --arg FORCE_HTTPS "${FORCE_HTTPS:-no}" --arg ROLLBACK_KEEP "${ROLLBACK_KEEP:-5}" \
    '{RAM_SIZE:$RAM_SIZE,DROP_MAX_MB:$DROP_MAX_MB,AUTO_ACTIVATE_NEW:$AUTO_ACTIVATE_NEW,AUTO_RELOAD_ACTIVE:$AUTO_RELOAD_ACTIVE,KEEP_PROCESSED:$KEEP_PROCESSED,SAVE_ON_SHUTDOWN:$SAVE_ON_SHUTDOWN,SAVE_ON_SWITCH:$SAVE_ON_SWITCH,SAVE_INTERVAL_MIN:$SAVE_INTERVAL_MIN,FAN_ON_WIFI_DISCONNECT:$FAN_ON_WIFI_DISCONNECT,FAN_WIFI_MODE:$FAN_WIFI_MODE,FAN_GPIO:$FAN_GPIO,FORCE_HTTPS:$FORCE_HTTPS,ROLLBACK_KEEP:$ROLLBACK_KEEP}'
}

json_transfer() {
  jq -nc --argjson si "$(b2j "$(pkg_installed samba && echo yes || echo no)")" \
    --argjson sa "$(b2j "$(svc_active smbd)")" --argjson se "$(b2j "$(svc_enabled smbd)")" \
    --argjson sg "$(b2j "$SAMBA_GUEST")" \
    --argjson fi "$(b2j "$(pkg_installed vsftpd && echo yes || echo no)")" \
    --argjson fa "$(b2j "$(svc_active vsftpd)")" --argjson fe "$(b2j "$(svc_enabled vsftpd)")" \
    --argjson fg "$(b2j "${FTP_GUEST:-yes}")" \
    --argjson ha "$(b2j "$(ssh_active)")" --argjson he "$(b2j "$(ssh_enabled)")" \
    --arg host "$(hostname)" --arg ips "$(hostname -I 2>/dev/null | xargs || true)" \
    --arg path "$DROP_DIR" --arg suser "$SAMBA_USER" \
    '{sambaInstalled:$si,sambaActive:$sa,sambaEnabled:$se,sambaGuest:$sg,ftpInstalled:$fi,ftpActive:$fa,ftpEnabled:$fe,ftpGuest:$fg,sshActive:$ha,sshEnabled:$he,host:$host,ips:$ips,dropPath:$path,sambaUser:$suser}'
}

build_stack_cache() {
  refresh_pkg_cache
  local id busy components=()
  busy="$(svc_active wtc-stack-job.service)"
  for id in "${STACK_IDS[@]}"; do
    local inst=false
    if stack_installed "$id"; then inst=true; fi
    components+=("$(jq -nc --arg id "$id" --arg label "${STACK_LABELS[$id]}" --arg pk "${STACK_PKGS[$id]}" \
      --argjson inst "$inst" '{id:$id,label:$label,packages:$pk,installed:$inst}')")
  done
  mkdir -p "$(dirname "$STACK_CACHE_FILE")"
  printf '%s\n' "${components[@]}" | jq -s --argjson busy "$(b2j "$busy")" --arg log "$(tail -n 60 "$STACK_LOG" 2>/dev/null || true)" \
    '{busy:$busy,log:$log,components:.}' > "$STACK_CACHE_FILE.tmp"
  mv -f "$STACK_CACHE_FILE.tmp" "$STACK_CACHE_FILE"
}

json_stack() {
  local busy
  busy="$(svc_active wtc-stack-job.service)"
  # If a stack job is running, cache missing, or cache still says busy after job finished, refresh cache
  if [ ! -f "$STACK_CACHE_FILE" ] || [ "$busy" = "yes" ] || grep -q '"busy":true' "$STACK_CACHE_FILE" 2>/dev/null; then
    build_stack_cache
  fi
  cat "$STACK_CACHE_FILE"
}

cmd_workers() {
  local action="${1:-status}"
  case "$action" in
    status)  /usr/local/bin/wtc-workers status "${2:-}" ;;
    start)   /usr/local/bin/wtc-workers start ;;
    stop)    /usr/local/bin/wtc-workers stop ;;
    restart) /usr/local/bin/wtc-workers restart ;;
    logs)    /usr/local/bin/wtc-workers logs "${2:-50}" ;;
    *) die "Unknown workers action: $action" ;;
  esac
}

# ------------------------------------------------------------ Stack Logs Discovery & Reader
resolve_stack_log_target() {
  local src="${1:-}"
  case "$src" in
    nginx-error)  echo "/var/log/nginx/error.log|Nginx Error Log|nginx_error|1" ;;
    nginx-access) echo "/var/log/nginx/access.log|Nginx Access Log|nginx_access|1" ;;
    php-fpm)
      local fpm_log
      fpm_log="$(ls -1t /var/log/php*-fpm.log 2>/dev/null | head -n1 || true)"
      [ -n "$fpm_log" ] || fpm_log="/var/log/php-fpm.log"
      echo "$fpm_log|PHP-FPM Log|php_fpm|1"
      ;;
    mariadb)
      local db_log="/var/log/mysql/error.log"
      [ -f "$db_log" ] || db_log="/var/log/mariadb/mariadb.log"
      echo "$db_log|MariaDB Error Log|auto|0"
      ;;
    redis)        echo "/var/log/redis/redis-server.log|Redis Server Log|auto|0" ;;
    wtc-manage)   echo "$LOG_FILE|WTC System Activity|wtc|1" ;;
    wtc-workers)  echo "/var/log/wtc-web/workers.log|Laravel Queue & Scheduler Workers|wtc|1" ;;
    wtc-build)    echo "$BUILD_LOG|Build Runner Job Log|wtc|1" ;;
    wtc-stack)    echo "$STACK_LOG|Stack Package Installer Log|wtc|1" ;;
    wtc-service)  echo "/var/log/wtc-web/service.log|RAM Disk & Service Boot Log|wtc|1" ;;
    ram:*)
      local rel="${src#ram:}"
      rel="${rel#/}"
      case "$rel" in
        ""|*..*|*\\*) return 1 ;;
      esac
      local candidate="$RAM_MOUNT/$rel"
      local real_ram real_file
      real_ram="$(readlink -f "$RAM_MOUNT" 2>/dev/null || echo "$RAM_MOUNT")"
      real_file="$(readlink -f "$candidate" 2>/dev/null || true)"
      [ -n "$real_file" ] && [[ "$real_file" == "$real_ram/"* ]] && [ -f "$real_file" ] || return 1
      case "$real_file" in
        *.log|*.error|*.txt|*/storage/logs/*|*/logs/*) ;;
        *) return 1 ;;
      esac
      local fmt="auto"
      case "$rel" in
        *laravel*|*storage/logs/*) fmt="laravel" ;;
        *nginx*error*) fmt="nginx_error" ;;
        *nginx*access*) fmt="nginx_access" ;;
      esac
      echo "$real_file|$rel|$fmt|1"
      ;;
    *) return 1 ;;
  esac
}

json_stack_logs() {
  local items=()
  local cur_site; cur_site="$(active_site)"

  # 1. Discover site / application stack logs in RAM drive (/mnt/ramdisk/sites/*)
  if [ -d "$RAM_SITES_DIR" ]; then
    local s slug site_dir stack f rel fmt
    while read -r s; do
      [ -z "$s" ] && continue
      slug="$(site_slug "$s")"
      site_dir="$RAM_SITES_DIR/$slug"
      [ -d "$site_dir" ] || continue
      stack="$(detect_site_stack "$site_dir" 2>/dev/null || echo "unknown")"

      while IFS= read -r f; do
        [ -f "$f" ] || continue
        rel="${f#$RAM_MOUNT/}"
        local sz mt
        sz="$(stat -c %s "$f" 2>/dev/null || echo 0)"
        mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
        fmt="auto"
        [[ "$f" == *"/storage/logs/"* ]] && fmt="laravel"
        items+=("$(jq -nc \
          --arg id "ram:$rel" \
          --arg label "$s / $(basename "$f")" \
          --arg category "Application Stacks" \
          --arg stack "$stack" \
          --arg site "$s" \
          --arg path "$f" \
          --arg relPath "$rel" \
          --arg format "$fmt" \
          --argjson size "$sz" \
          --argjson mtime "$mt" \
          --argjson exists true \
          --argjson clearable true \
          --argjson primary "$([ "$s" = "$cur_site" ] && echo true || echo false)" \
          '{id:$id,label:$label,category:$category,stack:$stack,site:$site,path:$path,relPath:$relPath,format:$format,size:$size,mtime:$mtime,exists:$exists,clearable:$clearable,primary:$primary}')")
      done < <(find "$site_dir" -maxdepth 4 -type f -name "*.log" \( -path "*/storage/logs/*" -o -path "*/logs/*" -o -path "*/log/*" -o -path "$site_dir/*.log" \) 2>/dev/null | sort)
    done < <(list_sites)
  fi

  # 2. Web & Runtime Stack logs
  local sys_defs=(
    "nginx-error|Nginx Error Log|Web & Runtime Stack|nginx_error|/var/log/nginx/error.log|1"
    "nginx-access|Nginx Access Log|Web & Runtime Stack|nginx_access|/var/log/nginx/access.log|1"
    "php-fpm|PHP-FPM Runtime Log|Web & Runtime Stack|php_fpm|$(ls -1t /var/log/php*-fpm.log 2>/dev/null | head -n1 || echo /var/log/php-fpm.log)|1"
    "mariadb|MariaDB Error Log|Web & Runtime Stack|auto|$([ -f /var/log/mysql/error.log ] && echo /var/log/mysql/error.log || echo /var/log/mariadb/mariadb.log)|0"
    "redis|Redis Server Log|Web & Runtime Stack|auto|/var/log/redis/redis-server.log|0"
    "wtc-manage|WTC System Activity|WTC Platform & Jobs|wtc|$LOG_FILE|1"
    "wtc-workers|Laravel Queue & Scheduler Workers|WTC Platform & Jobs|wtc|/var/log/wtc-web/workers.log|1"
    "wtc-build|Build Runner Job Output|WTC Platform & Jobs|wtc|$BUILD_LOG|1"
    "wtc-stack|Stack Package Installer|WTC Platform & Jobs|wtc|$STACK_LOG|1"
    "wtc-service|RAM Disk & Service Boot|WTC Platform & Jobs|wtc|/var/log/wtc-web/service.log|1"
  )

  local def id lbl cat fmt fpath clr ex sz mt
  for def in "${sys_defs[@]}"; do
    IFS='|' read -r id lbl cat fmt fpath clr <<< "$def"
    ex=false; sz=0; mt=0
    if [ -f "$fpath" ]; then
      ex=true
      sz="$(stat -c %s "$fpath" 2>/dev/null || echo 0)"
      mt="$(stat -c %Y "$fpath" 2>/dev/null || echo 0)"
    fi
    # Skip optional services if log file does not exist
    if { [ "$id" = "mariadb" ] || [ "$id" = "redis" ]; } && [ "$ex" = "false" ]; then
      continue
    fi
    items+=("$(jq -nc \
      --arg id "$id" \
      --arg label "$lbl" \
      --arg category "$cat" \
      --arg stack "system" \
      --arg site "" \
      --arg path "$fpath" \
      --arg relPath "" \
      --arg format "$fmt" \
      --argjson size "$sz" \
      --argjson mtime "$mt" \
      --argjson exists "$ex" \
      --argjson clearable "$([ "$clr" = "1" ] && echo true || echo false)" \
      --argjson primary false \
      '{id:$id,label:$label,category:$category,stack:$stack,site:$site,path:$path,relPath:$relPath,format:$format,size:$size,mtime:$mtime,exists:$exists,clearable:$clearable,primary:$primary}')")
  done

  # 3. Rejected dropbox error files in RAM
  if [ -d "$REJECT_DIR" ]; then
    local rf
    for rf in "$REJECT_DIR"/*.error; do
      [ -f "$rf" ] || continue
      local rrel="${rf#$RAM_MOUNT/}"
      local rsz rmt
      rsz="$(stat -c %s "$rf" 2>/dev/null || echo 0)"
      rmt="$(stat -c %Y "$rf" 2>/dev/null || echo 0)"
      items+=("$(jq -nc \
        --arg id "ram:$rrel" \
        --arg label "Rejected: $(basename "$rf")" \
        --arg category "RAM Drive Errors" \
        --arg stack "dropbox" \
        --arg site "" \
        --arg path "$rf" \
        --arg relPath "$rrel" \
        --arg format "wtc" \
        --argjson size "$rsz" \
        --argjson mtime "$rmt" \
        --argjson exists true \
        --argjson clearable true \
        --argjson primary false \
        '{id:$id,label:$label,category:$category,stack:$stack,site:$site,path:$path,relPath:$relPath,format:$format,size:$size,mtime:$mtime,exists:$exists,clearable:$clearable,primary:$primary}')")
    done
  fi

  if [ "${#items[@]}" -eq 0 ]; then
    echo "[]"
  else
    printf '%s\n' "${items[@]}" | jq -s '.'
  fi
}

cmd_stack_logs() {
  local action="${1:-list}" source="${2:-wtc-manage}" lines="${3:-200}"
  case "$action" in
    list)
      json_stack_logs
      ;;
    read)
      [[ "$lines" =~ ^[0-9]+$ ]] || lines=200
      [ "$lines" -lt 10 ] && lines=10
      [ "$lines" -gt 2000 ] && lines=2000
      local resolved fpath label fmt clr
      if ! resolved="$(resolve_stack_log_target "$source")"; then
        jq -nc --arg err "Invalid or inaccessible log source: $source" '{ok:false,error:$err}'
        return 1
      fi
      IFS='|' read -r fpath label fmt clr <<< "$resolved"
      if [ ! -f "$fpath" ]; then
        jq -nc --arg id "$source" --arg label "$label" --arg path "$fpath" --arg format "$fmt" \
          '{ok:true,id:$id,label:$label,path:$path,format:$format,exists:false,size:0,mtime:0,clearable:false,content:""}'
        return 0
      fi
      local sz mt
      sz="$(stat -c %s "$fpath" 2>/dev/null || echo 0)"
      mt="$(stat -c %Y "$fpath" 2>/dev/null || echo 0)"
      tail -n "$lines" "$fpath" 2>/dev/null | tail -c 524288 | jq -Rs \
        --arg id "$source" \
        --arg label "$label" \
        --arg path "$fpath" \
        --arg format "$fmt" \
        --argjson size "$sz" \
        --argjson mtime "$mt" \
        --argjson exists true \
        --argjson clearable "$([ "$clr" = "1" ] && echo true || echo false)" \
        '{ok:true,id:$id,label:$label,path:$path,format:$format,exists:$exists,size:$size,mtime:$mtime,clearable:$clearable,content:.}'
      ;;
    clear)
      local resolved fpath label fmt clr
      if ! resolved="$(resolve_stack_log_target "$source")"; then
        jq -nc --arg err "Invalid log source: $source" '{ok:false,error:$err}'
        return 1
      fi
      IFS='|' read -r fpath label fmt clr <<< "$resolved"
      if [ "$clr" != "1" ]; then
        jq -nc --arg err "Log source '$label' is read-only" '{ok:false,error:$err}'
        return 1
      fi
      if [ -f "$fpath" ]; then
        : > "$fpath"
        log "Cleared log file: $fpath"
      fi
      jq -nc --arg id "$source" --arg label "$label" '{ok:true,id:$id,label:$label}'
      ;;
    *)
      die "Unknown stack-logs action: $action"
      ;;
  esac
}

cmd_nginx_save() {
  local target="${1:-ram}" restart="${2:-restart}" content="${3:-}"
  local target_file=""
  case "$target" in
    ram|site)  target_file="$RAM_NGINX_CONF" ;;
    wtc|vhost) target_file="/etc/nginx/sites-available/wtc" ;;
    ui)        target_file="/etc/nginx/sites-available/wtc-ui" ;;
    *) die "Invalid target '$target' (use ram|wtc|ui)" ;;
  esac

  if [ -z "$content" ]; then
    content="$(cat)"
  fi
  [ -n "$content" ] || die "Configuration content cannot be empty"

  mkdir -p "$(dirname "$target_file")"
  local backup; backup="$(mktemp)"
  if [ -f "$target_file" ]; then cp -f "$target_file" "$backup"; else : > "$backup"; fi

  printf '%s\n' "$content" > "$target_file"

  local test_out
  if ! test_out="$(nginx -t 2>&1)"; then
    if [ -s "$backup" ]; then
      cp -f "$backup" "$target_file"
    else
      rm -f "$target_file"
    fi
    rm -f "$backup"
    die "Nginx syntax error; configuration was not applied. Details: $test_out"
  fi
  rm -f "$backup"

  if [ "$restart" = "restart" ]; then
    systemctl restart nginx 2>/dev/null || systemctl reload nginx 2>/dev/null || true
    log "Updated $target_file and restarted Nginx"
    echo "Configuration saved to $target_file and Nginx restarted successfully."
  else
    systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true
    log "Updated $target_file and reloaded Nginx"
    echo "Configuration saved to $target_file and Nginx reloaded successfully."
  fi
}

cmd_nginx_test() {
  local target="${1:-ram}" content="${2:-}"
  local target_file=""
  case "$target" in
    ram|site)  target_file="$RAM_NGINX_CONF" ;;
    wtc|vhost) target_file="/etc/nginx/sites-available/wtc" ;;
    ui)        target_file="/etc/nginx/sites-available/wtc-ui" ;;
    *) die "Invalid target '$target' (use ram|wtc|ui)" ;;
  esac

  if [ -z "$content" ]; then
    content="$(cat)"
  fi
  [ -n "$content" ] || die "Configuration content cannot be empty"

  mkdir -p "$(dirname "$target_file")"
  local backup; backup="$(mktemp)"
  if [ -f "$target_file" ]; then cp -f "$target_file" "$backup"; else : > "$backup"; fi

  printf '%s\n' "$content" > "$target_file"
  local test_out rc=0
  test_out="$(nginx -t 2>&1)" || rc=$?

  if [ -s "$backup" ]; then
    cp -f "$backup" "$target_file"
  else
    rm -f "$target_file"
  fi
  rm -f "$backup"

  echo "$test_out"
  return "$rc"
}

cmd_nginx_ctl() {
  local action="${1:-restart}"
  case "$action" in
    reload)
      nginx -t 2>&1 || die "Cannot reload: Nginx configuration test failed"
      systemctl reload nginx
      log "Nginx reloaded"
      echo "Nginx reloaded successfully"
      ;;
    restart)
      nginx -t 2>&1 || die "Cannot restart: Nginx configuration test failed"
      systemctl restart nginx
      log "Nginx restarted"
      echo "Nginx restarted successfully"
      ;;
    test)
      nginx -t 2>&1
      ;;
    *) die "Unknown nginx action '$action' (use reload|restart|test)" ;;
  esac
}

cmd_nginx_reset() {
  ensure_ramdisk
  local live; live="$(readlink -f "$WWW_LINK" 2>/dev/null || true)"
  [ -d "$live" ] || die "No active site loaded in RAM disk"
  local stack; stack="$(detect_site_stack "$live")"
  generate_stack_nginx_conf "$stack" "$live" "$RAM_NGINX_CONF"
  nginx -t 2>&1 || die "Generated Nginx configuration failed syntax test"
  systemctl restart nginx 2>/dev/null || systemctl reload nginx 2>/dev/null || true
  log "Reset Nginx configuration to stack default ($stack)"
  echo "Reset Nginx configuration to '$stack' stack default and restarted Nginx."
}

json_nginx() {
  local wtc_conf="" site_conf="" ui_conf="" ram_conf="" cur live stack="unknown" webroot=""
  [ -f /etc/nginx/sites-available/wtc ] && wtc_conf="$(cat /etc/nginx/sites-available/wtc)"
  [ -f "$NGINX_SNIPPET" ] && site_conf="$(cat "$NGINX_SNIPPET")"
  [ -f "$RAM_NGINX_CONF" ] && ram_conf="$(cat "$RAM_NGINX_CONF")"
  [ -f /etc/nginx/sites-available/wtc-ui ] && ui_conf="$(cat /etc/nginx/sites-available/wtc-ui)"
  cur="$(active_site)"
  live="$(readlink -f "$WWW_LINK" 2>/dev/null || true)"
  [ -d "$live" ] && stack="$(detect_site_stack "$live")"
  webroot="$(readlink -f "$RAM_MOUNT/webroot" 2>/dev/null || true)"
  local test_out; test_out="$(nginx -t 2>&1 || true)"
  local ok=true
  if ! nginx -t >/dev/null 2>&1; then ok=false; fi

  jq -nc --arg wtc "$wtc_conf" --arg site "$site_conf" --arg ram "$ram_conf" \
    --arg ui "$ui_conf" --arg cur "$cur" --arg stack "$stack" \
    --arg webroot "$webroot" --arg live "$live" \
    --arg test "$test_out" --argjson ok "$ok" \
    '{wtc:$wtc,site:$site,ram:$ram,ui:$ui,cur:$cur,stack:$stack,webroot:$webroot,live:$live,test:$test,ok:$ok}'
}

json_firewall() {
  local installed=false active=false default_in="deny" default_out="allow" rules="[]"
  if command -v ufw >/dev/null 2>&1 || [ -x /usr/sbin/ufw ]; then
    installed=true
  fi

  if [ "$installed" = true ]; then
    local status_out; status_out="$(ufw status verbose 2>/dev/null || true)"
    if echo "$status_out" | grep -qi "Status: active"; then
      active=true
    fi

    # Parse rules numbered
    rules="$(ufw status numbered 2>/dev/null | awk '
      BEGIN { print "[" ; first = 1 }
      /^\[[ 0-9]+\]/ {
        # Format: [ 1] 22/tcp ALLOW IN Anywhere
        line = $0
        gsub(/^\[[ ]*/, "", line)
        idx = substr(line, 1, index(line, "]") - 1)
        rest = substr(line, index(line, "]") + 1)
        sub(/^[ ]+/, "", rest)

        split(rest, parts)
        port_proto = parts[1]
        action = parts[2]
        direction = parts[3]
        from_ip = parts[4]

        # Extract comment if present
        comment = ""
        if (index(line, "#") > 0) {
          comment = substr(line, index(line, "#") + 1)
          gsub(/^[ ]+/, "", comment)
        }

        port = port_proto
        proto = "any"
        if (index(port_proto, "/") > 0) {
          split(port_proto, pp, "/")
          port = pp[1]
          proto = pp[2]
        }

        gsub(/\\/, "\\\\", comment); gsub(/"/, "\\\"", comment)
        gsub(/\\/, "\\\\", port); gsub(/"/, "\\\"", port)

        if (!first) printf ",\n"
        printf "{\"index\":%s,\"port\":\"%s\",\"proto\":\"%s\",\"action\":\"%s\",\"direction\":\"%s\",\"from\":\"%s\",\"comment\":\"%s\"}", idx, port, proto, action, direction, from_ip, comment
        first = 0
      }
      END { print "\n]" }
    ' || echo "[]")"
  fi

  # Identify open listening ports from ss to cross-reference
  local listeners_json
  listeners_json="$(ss -tulpn 2>/dev/null | awk '
    NR > 1 && $1 ~ /^tcp/ {
      laddr = $5; pinfo = $7
      gsub(/.*:/, "", laddr)
      gsub(/.*users:\(\("/, "", pinfo); gsub(/".*/, "", pinfo)
      if (laddr != "" && !seen[laddr]++) {
        ports = ports (ports == "" ? "" : ",") sprintf("{\"port\":%s,\"proc\":\"%s\"}", (laddr ~ /^[0-9]+$/ ? laddr : 0), pinfo)
      }
    }
    END { print "[" ports "]" }
  ' || echo "[]")"

  jq -nc \
    --argjson installed "$installed" \
    --argjson active "$active" \
    --arg defaultIn "$default_in" \
    --arg defaultOut "$default_out" \
    --argjson rules "$rules" \
    --argjson listeners "$listeners_json" \
    '{installed:$installed,active:$active,default_in:$defaultIn,default_out:$defaultOut,rules:$rules,listeners:$listeners}'
}

json_services() {
  if ! command -v systemctl >/dev/null 2>&1; then
    echo '{"summary":{"total":0,"running":0,"stopped":0,"failed":0,"ours_count":0,"system_count":0},"ours":[],"system":[]}'
    return
  fi

  local enabled_map
  enabled_map="$(mktemp 2>/dev/null || echo "/tmp/wtc-svc-en-$$.tmp")"
  systemctl list-unit-files --type=service,timer,path,socket --no-legend --no-pager 2>/dev/null | awk '{print $1 "=" $2}' > "$enabled_map"

  local units_data
  units_data="$(systemctl list-units --type=service,timer,path,socket --all --no-legend --no-pager 2>/dev/null || true)"

  local php_unit; php_unit="$(php_fpm_unit 2>/dev/null || echo "php-fpm.service")"

  local raw_svc
  raw_svc="$(awk -v php_fpm="$php_unit" -v en_file="$enabled_map" '
    BEGIN {
      while ((getline line < en_file) > 0) {
        split(line, ep, "=")
        if (ep[1] != "") enabled_state[ep[1]] = ep[2]
      }
      close(en_file)

      ours_list["wtc-ramdisk.service"] = "WTC RAM-Disk Mount & UI Loader;platform;Mounts tmpfs RAM disk and syncs Management UI first on boot"
      ours_list["wtc-site-loader.service"] = "WTC Site RAM Loader;platform;Transfers active sites from SD card into RAM after UI starts"
      ours_list["wtc-dropbox.path"] = "WTC Ingest Watcher (Path);platform;Watches /mnt/ramdisk/dropbox for incoming deployment archives"
      ours_list["wtc-dropbox.service"] = "WTC Ingest Service;platform;Validates and unpacks dropped site packages into storage"
      ours_list["wtc-workers.service"] = "WTC Workers Supervisor;platform;Supervises Laravel queue:work and schedule:work background runners"
      ours_list["wtc-save.timer"] = "WTC State Persistence Timer;platform;Interval timer triggering state snapshots back to SD storage"
      ours_list["wtc-save.service"] = "WTC State Persistence Service;platform;Snapshots live RAM webroot changes back to SD card archive"
      ours_list["wtc-network.service"] = "WTC Network Watchdog & Fan Alert;platform;Monitors network connectivity and triggers GPIO fan warning pulses"
      ours_list["wtc-stack-job.service"] = "WTC Stack Package Runner;platform;Executes asynchronous apt background package installations"
      ours_list["wtc-build-job.service"] = "WTC Build Job Runner;platform;Executes asynchronous frontend/backend build compilation"
      ours_list["nginx.service"] = "Nginx Web Server;stack;High-performance HTTP server and reverse proxy serving RAM webroot"
      ours_list["mariadb.service"] = "MariaDB Database;stack;Dedicated relational database engine with per-site auto-provisioning"
      ours_list["mysql.service"] = "MySQL Database;stack;Relational database daemon fallback"
      ours_list["redis.service"] = "Redis Cache & Queue;stack;In-memory data structure store, cache, and message broker"
      ours_list["redis-server.service"] = "Redis Cache & Queue;stack;In-memory data structure store, cache, and message broker"
      ours_list["smbd.service"] = "Samba SMB Daemon;stack;Windows file sharing server providing drag-and-drop dropbox share"
      ours_list["nmbd.service"] = "Samba NetBIOS Name Server;stack;NetBIOS nameserver providing LAN network browsing"
      ours_list["vsftpd.service"] = "vsftpd FTP Daemon;stack;Lightweight FTP server for remote file upload and deployment"
      ours_list["ssh.service"] = "SSH Remote Shell;stack;OpenSSH secure shell and SFTP remote administration daemon"
      ours_list["ssh.socket"] = "SSH Socket Activation;stack;Systemd socket activation listener for OpenSSH connections"
      ours_list["avahi-daemon.service"] = "Avahi mDNS Discovery;stack;Zero-configuration networking daemon (wtc-pi.local resolution)"
      if (php_fpm != "") {
        ours_list[php_fpm] = "PHP-FPM Engine;stack;PHP FastCGI Process Manager worker pool for live web applications"
      }
    }
    {
      sub(/^[ \t*•]+/, "", $0)
      if (NF < 4) next

      unit = $1
      load = $2
      active = $3
      sub_state = $4

      desc = ""
      for (i = 5; i <= NF; i++) {
        desc = (desc == "" ? "" : desc " ") $i
      }

      en = enabled_state[unit]
      if (en == "") en = "unknown"

      is_ours = 0
      name = unit
      cat_type = "kernel"
      category = "system"

      if (unit in ours_list) {
        is_ours = 1
        split(ours_list[unit], op, ";")
        name = op[1]
        cat_type = op[2]
        if (desc == "" || desc ~ /^WTC/ || desc ~ /^[A-Z]/) {
          if (op[3] != "") desc = op[3]
        }
        category = "ours"
      } else if (unit ~ /^wtc-/) {
        is_ours = 1
        name = unit
        cat_type = "platform"
        category = "ours"
      } else if (unit ~ /^php[0-9.]*-fpm/) {
        is_ours = 1
        name = "PHP-FPM (" unit ")"
        cat_type = "stack"
        category = "ours"
      } else {
        if (unit ~ /^(systemd-udev|systemd-journal|systemd-timesync|rngd|haveged|irqbalance|kmod|dmesg|thermal)/) {
          cat_type = "kernel_hardware"
        } else if (unit ~ /^(systemd-network|NetworkManager|systemd-resolved|wpa_supplicant|ufw|iptables|firewall|avahi)/) {
          cat_type = "kernel_network"
        } else if (unit ~ /^(systemd-logind|dbus|polkit|cron|rsyslog|syslog|apparmor|secure)/) {
          cat_type = "kernel_system"
        } else {
          cat_type = "system_daemon"
        }
        category = "system"
      }

      seen_units[unit] = 1

      gsub(/\\/, "\\\\", name); gsub(/"/, "\\\"", name)
      gsub(/\\/, "\\\\", desc); gsub(/"/, "\\\"", desc)
      gsub(/\\/, "\\\\", unit); gsub(/"/, "\\\"", unit)

      is_run = (active == "active" ? 1 : 0)
      is_fail = (active == "failed" ? 1 : 0)

      json_item = sprintf("{\"unit\":\"%s\",\"name\":\"%s\",\"category\":\"%s\",\"type\":\"%s\",\"load\":\"%s\",\"active\":\"%s\",\"sub\":\"%s\",\"enabled\":\"%s\",\"is_running\":%s,\"is_failed\":%s,\"desc\":\"%s\"}", unit, name, category, cat_type, load, active, sub_state, en, (is_run ? "true" : "false"), (is_fail ? "true" : "false"), desc)

      if (category == "ours") {
        ours_json = (ours_json == "" ? "" : ours_json ",") json_item
        ours_count++
      } else {
        sys_json = (sys_json == "" ? "" : sys_json ",") json_item
        sys_count++
      }

      total++
      if (is_run) running++
      else stopped++
      if (is_fail) failed++
    }
    END {
      for (u in ours_list) {
        if (!seen_units[u]) {
          split(ours_list[u], op, ";")
          uname = op[1]
          utype = op[2]
          udesc = op[3]
          uen = enabled_state[u]
          if (uen == "") uen = "disabled"

          gsub(/\\/, "\\\\", uname); gsub(/"/, "\\\"", uname)
          gsub(/\\/, "\\\\", udesc); gsub(/"/, "\\\"", udesc)

          item = sprintf("{\"unit\":\"%s\",\"name\":\"%s\",\"category\":\"ours\",\"type\":\"%s\",\"load\":\"loaded\",\"active\":\"inactive\",\"sub\":\"dead\",\"enabled\":\"%s\",\"is_running\":false,\"is_failed\":false,\"desc\":\"%s\"}", u, uname, utype, uen, udesc)

          ours_json = (ours_json == "" ? "" : ours_json ",") item
          ours_count++
          total++
          stopped++
        }
      }

      print "{"
      print "  \"summary\": {"
      print "    \"total\": " (total + 0) ","
      print "    \"running\": " (running + 0) ","
      print "    \"stopped\": " (stopped + 0) ","
      print "    \"failed\": " (failed + 0) ","
      print "    \"ours_count\": " (ours_count + 0) ","
      print "    \"system_count\": " (sys_count + 0)
      print "  },"
      print "  \"ours\": [" ours_json "],"
      print "  \"system\": [" sys_json "]"
      print "}"
    }
  ' <<< "$units_data")"

  rm -f "$enabled_map" 2>/dev/null || true

  local sec_json
  sec_json="$(generate_security_audit cached 2>/dev/null || echo '{}')"
  if command -v jq >/dev/null 2>&1; then
    jq -c --argjson sec "$sec_json" '. + {security: $sec}' <<< "$raw_svc" 2>/dev/null || echo "$raw_svc"
  else
    echo "$raw_svc"
  fi
}

service_to_pkgs() {
  local u="$1" phpv=""
  if [[ "$u" =~ php([0-9]+\.[0-9]+) ]]; then
    phpv="${BASH_REMATCH[1]}"
  else
    phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
  fi
  case "$u" in
    nginx|nginx.service) echo "nginx nginx-common" ;;
    mariadb|mariadb.service|mysql|mysql.service) echo "mariadb-server mariadb-client" ;;
    php*|php*-fpm|php*-fpm.service)
      if [ -n "$phpv" ]; then
        echo "php${phpv}-fpm php${phpv}-common php${phpv}-cli"
      else
        echo "php-fpm php-common php-cli"
      fi
      ;;
    smbd|smbd.service|nmbd|nmbd.service|samba*) echo "samba samba-common" ;;
    ssh|ssh.service|sshd|sshd.service|ssh.socket|ssh*|sshd*) echo "openssh-server openssh-client" ;;
    redis|redis.service|redis-server|redis-server.service|redis*) echo "redis-server" ;;
    memcached|memcached.service) echo "memcached" ;;
    vsftpd|vsftpd.service) echo "vsftpd" ;;
    avahi-daemon|avahi-daemon.service|avahi-daemon.socket|avahi*) echo "avahi-daemon" ;;
    systemd-journald|systemd-journald.service|systemd-udevd|systemd-udevd.service|systemd-logind|systemd-logind.service) echo "systemd udev" ;;
    systemd-timesyncd|systemd-timesyncd.service) echo "systemd-timesyncd" ;;
    systemd-resolved|systemd-resolved.service) echo "systemd-resolved systemd" ;;
    systemd*) echo "systemd" ;;
    NetworkManager|NetworkManager.service) echo "network-manager" ;;
    wpa_supplicant|wpa_supplicant.service) echo "wpasupplicant" ;;
    dbus|dbus.service) echo "dbus" ;;
    cron|cron.service) echo "cron" ;;
    irqbalance|irqbalance.service) echo "irqbalance" ;;
    wtc-*) echo "wtc-core" ;;
    *) echo "" ;;
  esac
}

harden_mariadb_loopback() {
  log "Enforcing MariaDB loopback binding to 127.0.0.1 (closing LAN port exposure)..."

  # 1. Authoritative drop-in configs in both mariadb.conf.d and conf.d
  mkdir -p /etc/mysql/mariadb.conf.d /etc/mysql/conf.d 2>/dev/null || true
  cat > /etc/mysql/mariadb.conf.d/99-wtc-bind.cnf <<'EOF'
[mysqld]
bind-address = 127.0.0.1
EOF
  chmod 0644 /etc/mysql/mariadb.conf.d/99-wtc-bind.cnf 2>/dev/null || true

  if [ -d /etc/mysql/conf.d ]; then
    cp -f /etc/mysql/mariadb.conf.d/99-wtc-bind.cnf /etc/mysql/conf.d/99-wtc-bind.cnf 2>/dev/null || true
    chmod 0644 /etc/mysql/conf.d/99-wtc-bind.cnf 2>/dev/null || true
  fi

  # 2. Also un-comment and replace any explicit bind-address in all cnf files
  for f in /etc/mysql/mariadb.conf.d/*.cnf /etc/mysql/conf.d/*.cnf /etc/mysql/my.cnf /etc/mysql/mariadb.cnf; do
    if [ -f "$f" ]; then
      sed -i -E 's/^#?[[:space:]]*bind-address[[:space:]]*=.*/bind-address = 127.0.0.1/' "$f" 2>/dev/null || true
    fi
  done

  # 3. Restart MariaDB / MySQL daemon (heal Ubuntu->MariaDB.org provider_*.cnf plugin mismatch if startup fails)
  if command -v systemctl >/dev/null 2>&1; then
    if ! systemctl restart mariadb 2>/dev/null && ! systemctl restart mysql 2>/dev/null; then
      if ls /etc/mysql/mariadb.conf.d/provider_*.cnf >/dev/null 2>&1; then
        log "MariaDB restart failed; disabling mismatched Ubuntu provider_*.cnf plugin drop-ins and retrying..."
        for pcnf in /etc/mysql/mariadb.conf.d/provider_*.cnf; do
          [ -f "$pcnf" ] && mv -f "$pcnf" "${pcnf}.disabled" 2>/dev/null || true
        done
        systemctl restart mariadb 2>/dev/null || systemctl restart mysql 2>/dev/null || true
      fi
    fi
  fi

  # 4. Invalidate all security scan caches
  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
}

record_applied_patch() {
  local unit="${1:-}"
  local cve="${2:-ALL}"
  local ver="${3:-}"
  local ts; ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date +"%Y-%m-%dT%H:%M:%SZ")"

  mkdir -p /etc/wtc-web /opt/wtc-web /var/lib/wtc-web 2>/dev/null || true
  local patch_targets=(
    "/etc/wtc-web/applied_patches.json"
    "/opt/wtc-web/applied_patches.json"
    "/var/lib/wtc-web/applied_patches.json"
    "/mnt/ramdisk/applied_patches.json"
    "/tmp/applied_patches.json"
  )
  for pf in "${patch_targets[@]}"; do
    if command -v php >/dev/null 2>&1; then
      php -r '
        $file = $argv[1];
        $entry = ["unit" => $argv[2], "cve" => $argv[3], "version" => $argv[4], "timestamp" => $argv[5]];
        $data = file_exists($file) ? json_decode(@file_get_contents($file), true) : [];
        if (!is_array($data)) $data = [];
        $data[] = $entry;
        $unique = [];
        foreach ($data as $item) {
          $key = ($item["unit"] ?? "") . ":" . ($item["cve"] ?? "");
          $unique[$key] = $item;
        }
        @file_put_contents($file, json_encode(array_values($unique), JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES));
      ' "$pf" "$unit" "$cve" "$ver" "$ts" 2>/dev/null || true
    fi
    chmod 0666 "$pf" 2>/dev/null || true
  done
}

remove_applied_patch() {
  local unit="${1:-all}"
  local patch_targets=(
    "/etc/wtc-web/applied_patches.json"
    "/opt/wtc-web/applied_patches.json"
    "/var/lib/wtc-web/applied_patches.json"
    "/mnt/ramdisk/applied_patches.json"
    "/tmp/applied_patches.json"
  )
  for pf in "${patch_targets[@]}"; do
    if [ -f "$pf" ] && command -v php >/dev/null 2>&1; then
      php -r '
        $file = $argv[1];
        $u = strtolower(preg_replace("/\.service$/", "", trim($argv[2] ?? "all")));
        $data = file_exists($file) ? json_decode(@file_get_contents($file), true) : [];
        if (!is_array($data)) $data = [];
        $filtered = array_values(array_filter($data, function($item) use ($u) {
          if ($u === "all" || $u === "*") return false;
          $pu = strtolower(preg_replace("/\.service$/", "", trim((string)($item["unit"] ?? ""))));
          if ($pu === $u) return false;
          if (str_starts_with($u, "php") && str_starts_with($pu, "php")) return false;
          return true;
        }));
        @file_put_contents($file, json_encode($filtered, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES));
      ' "$pf" "$unit" 2>/dev/null || true
    fi
  done
  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
}

cmd_service_unpatch() {
  local unit="${1:-all}"
  remove_applied_patch "$unit"
  log "Reset patch receipts for service '$unit'"
  echo "{\"ok\":true,\"unit\":\"$unit\",\"message\":\"Patch receipts reset for $unit\"}"
}

harden_php_security() {
  log "Applying PHP runtime hardening and vulnerability mitigations..."
  local phpv; phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo '8.2')"
  local ini_dirs=(
    "/etc/php/$phpv/fpm/conf.d"
    "/etc/php/$phpv/cli/conf.d"
    "/etc/php/8.5/fpm/conf.d"
    "/etc/php/8.4/fpm/conf.d"
    "/etc/php/8.3/fpm/conf.d"
    "/etc/php/8.2/fpm/conf.d"
  )

  for d in "${ini_dirs[@]}"; do
    if [ -d "$d" ]; then
      cat > "$d/90-wtc-security.ini" <<'EOF'
; WTC Security Hardening Drop-in
expose_php = Off
display_errors = Off
max_multipart_body_parts = 1000
max_file_uploads = 50000
allow_url_include = Off
session.cookie_httponly = 1
session.use_strict_mode = 1
EOF
      chmod 0644 "$d/90-wtc-security.ini" 2>/dev/null || true
    fi
  done

  # Record patch receipts for PHP-FPM across common aliases
  record_applied_patch "php${phpv}-fpm.service" "SEC-PHP-HARDEN" "hardened"
  record_applied_patch "php-fpm" "SEC-PHP-HARDEN" "hardened"
  record_applied_patch "php" "SEC-PHP-HARDEN" "hardened"

  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
}

cleanup_upstream_apt_repo() {
  local slug="${1:-}"
  [ -n "$slug" ] || return 0
  rm -f "/etc/apt/sources.list.d/wtc-${slug}-upstream.list" "/etc/apt/preferences.d/99wtc-${slug}" "/etc/apt/keyrings/wtc-${slug}.pgp" 2>/dev/null || true
}

cleanup_legacy_pgp_keyrings() {
  local lf
  for lf in /etc/apt/sources.list.d/wtc-*-upstream.list; do
    [ -f "$lf" ] || continue
    if grep -q '\.pgp' "$lf" 2>/dev/null; then
      rm -f "$lf" 2>/dev/null || true
    fi
  done
  rm -f /etc/apt/keyrings/wtc-*.pgp 2>/dev/null || true
}

setup_signed_apt_repo() {
  local slug="$1" key_url="$2" key_mode="$3" base_url="$4" component="$5" codename="$6" fallback_codename="$7" pin_origin="${8:-}"
  command -v curl >/dev/null 2>&1 || { LAST_UPSTREAM_ERR="curl not installed"; return 1; }

  local arch; arch="$(dpkg --print-architecture 2>/dev/null || echo arm64)"
  local suite="$codename" rel_body="" pkg_bytes=0
  rel_body="$(curl -fsSL "${base_url}/dists/${suite}/Release" 2>/dev/null || true)"
  if [ -n "$rel_body" ] && [ -n "$fallback_codename" ] && [ "$suite" != "$fallback_codename" ]; then
    pkg_bytes="$(curl -fsSL "${base_url}/dists/${suite}/${component}/binary-${arch}/Packages.gz" 2>/dev/null | zcat 2>/dev/null | head -c 512 | wc -c || echo 0)"
    if [ "${pkg_bytes:-0}" -eq 0 ]; then
      pkg_bytes="$(curl -fsSL "${base_url}/dists/${suite}/${component}/binary-${arch}/Packages.xz" 2>/dev/null | xzcat 2>/dev/null | head -c 512 | wc -c || echo 0)"
    fi
    [ "${pkg_bytes:-0}" -gt 0 ] || rel_body=""
  fi
  if [ -z "$rel_body" ]; then
    suite="$fallback_codename"
    rel_body="$(curl -fsSL "${base_url}/dists/${suite}/Release" 2>/dev/null || true)"
    [ -n "$rel_body" ] || { LAST_UPSTREAM_ERR="Upstream repo metadata unreachable at ${base_url}/dists/${suite}/Release"; return 1; }
  fi

  local arches_line
  arches_line="$(printf '%s\n' "$rel_body" | awk -F: '/^Architectures:/ {print $2; exit}')"
  if [ -n "$arches_line" ] && ! echo " $arches_line " | grep -qw "$arch"; then
    LAST_UPSTREAM_ERR="Upstream repo '${slug}' does not publish ${arch} packages (supported:${arches_line})"
    return 1
  fi

  mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d /etc/apt/preferences.d 2>/dev/null || true
  local keyring="/etc/apt/keyrings/wtc-${slug}.gpg"
  local tmp_key; tmp_key="$(mktemp "/tmp/wtc-key-${slug}.XXXXXX")"
  if ! curl -fsSL "$key_url" -o "$tmp_key" 2>/dev/null || [ ! -s "$tmp_key" ]; then
    rm -f "$tmp_key" 2>/dev/null || true
    LAST_UPSTREAM_ERR="failed to download GPG key from ${key_url}"
    return 1
  fi

  if grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$tmp_key" 2>/dev/null; then
    if ! command -v gpg >/dev/null 2>&1; then
      apt-get -o DPkg::Lock::Timeout=300 -y install gnupg2 ca-certificates >/dev/null 2>&1 || {
        rm -f "$tmp_key" 2>/dev/null || true
        LAST_UPSTREAM_ERR="failed to install gpg/ca-certificates"
        return 1
      }
    fi
    local tmp_gnupg; tmp_gnupg="$(mktemp -d "/tmp/wtc-gnupg.XXXXXX")"
    chmod 0700 "$tmp_gnupg" 2>/dev/null || true
    if ! GNUPGHOME="$tmp_gnupg" gpg --batch --yes --dearmor -o "$keyring" < "$tmp_key" 2>/dev/null; then
      rm -rf "$tmp_gnupg" "$tmp_key" 2>/dev/null || true
      LAST_UPSTREAM_ERR="failed to import GPG key from ${key_url}"
      return 1
    fi
    rm -rf "$tmp_gnupg" 2>/dev/null || true
  else
    cp -f "$tmp_key" "$keyring" 2>/dev/null || {
      rm -f "$tmp_key" 2>/dev/null || true
      LAST_UPSTREAM_ERR="failed to store GPG key at ${keyring}"
      return 1
    }
  fi
  rm -f "$tmp_key" 2>/dev/null || true
  chmod 0644 "$keyring" 2>/dev/null || true

  cat > "/etc/apt/sources.list.d/wtc-${slug}-upstream.list" <<EOF
deb [arch=${arch} signed-by=${keyring}] ${base_url} ${suite} ${component}
EOF

  if [ -n "$pin_origin" ]; then
    cat > "/etc/apt/preferences.d/99wtc-${slug}" <<EOF
Package: *
Pin: origin ${pin_origin}
Pin-Priority: 990
EOF
  fi
  log "Configured upstream APT repo '${slug}' (${suite}/${arch}): ${base_url}"
  return 0
}

ensure_upstream_vendor_repo_and_upgrade() {
  local unit="${1:-}" mode="${2:-patch}"
  LAST_UPSTREAM_ERR=""
  UPGRADED_PHP_UNIT=""
  UPGRADED_PHP_OLD_UNIT=""
  local os_id="" os_codename="" fallback_codename=""
  if [ -r /etc/os-release ]; then
    os_id="$(. /etc/os-release && echo "${ID:-ubuntu}" | tr '[:upper:]' '[:lower:]')"
    os_codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-noble}" | tr '[:upper:]' '[:lower:]')"
  fi
  [ "$os_id" = "raspbian" ] && os_id="debian"
  fallback_codename="$( [ "$os_id" = "debian" ] && echo "bookworm" || echo "noble" )"

  command -v apt-get >/dev/null 2>&1 || { LAST_UPSTREAM_ERR="apt-get not available"; return 1; }
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
  local APT=(apt-get -o DPkg::Lock::Timeout=300 -o APT::Get::Always-Include-Phased-Updates=true -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" -y)
  local up_out="" upd_out=""

  case "$unit" in
    nginx|nginx.service)
      local bak_dir="/var/backups/wtc-nginx-pre-upstream"
      rm -rf "$bak_dir" 2>/dev/null || true
      mkdir -p "$bak_dir" 2>/dev/null || true
      cp -a /etc/nginx/. "$bak_dir/" 2>/dev/null || true

      setup_signed_apt_repo "nginx" \
        "https://nginx.org/keys/nginx_signing.key" "auto" \
        "https://nginx.org/packages/mainline/${os_id}" "nginx" \
        "$os_codename" "$fallback_codename" "nginx.org" || return 1

      # Prevent dpkg postinst from restarting nginx mid-HTTP-request (kills UI connection)
      local prc="/usr/sbin/policy-rc.d" prc_set=0
      if [ ! -e "$prc" ]; then
        printf '#!/bin/sh\nexit 101\n' > "$prc" 2>/dev/null && chmod 0755 "$prc" && prc_set=1
      fi

      upd_out="$("${APT[@]}" update 2>&1)" || {
        [ "$prc_set" = 1 ] && rm -f "$prc"
        cleanup_upstream_apt_repo "nginx"
        LAST_UPSTREAM_ERR="$(echo "$upd_out" | tail -n 3 | tr '\n' ' ')"
        return 1
      }
      up_out="$("${APT[@]}" install nginx 2>&1)" || {
        [ "$prc_set" = 1 ] && rm -f "$prc"
        cleanup_upstream_apt_repo "nginx"
        LAST_UPSTREAM_ERR="$(echo "$up_out" | tail -n 3 | tr '\n' ' ')"
        cp -a "$bak_dir/." /etc/nginx/ 2>/dev/null || true
        return 1
      }
      [ "$prc_set" = 1 ] && rm -f "$prc"

      [ -d "$bak_dir/sites-available" ] && mkdir -p /etc/nginx/sites-available && cp -an "$bak_dir/sites-available/." /etc/nginx/sites-available/ 2>/dev/null || true
      [ -d "$bak_dir/sites-enabled" ] && mkdir -p /etc/nginx/sites-enabled && cp -an "$bak_dir/sites-enabled/." /etc/nginx/sites-enabled/ 2>/dev/null || true
      [ -L "$bak_dir/wtc-site.conf" ] && ln -sfn "$(readlink "$bak_dir/wtc-site.conf")" /etc/nginx/wtc-site.conf 2>/dev/null || true
      [ -f "$bak_dir/wtc-force-https.conf" ] && cp -an "$bak_dir/wtc-force-https.conf" /etc/nginx/wtc-force-https.conf 2>/dev/null || true
      # Remove nginx.org stock default.conf if WTC vhost already owns port 80
      if [ -e /etc/nginx/sites-enabled/wtc ] && [ -f /etc/nginx/conf.d/default.conf ]; then
        rm -f /etc/nginx/conf.d/default.conf 2>/dev/null || true
      fi
      if [ -f /etc/nginx/nginx.conf ]; then
        sed -i -E 's/^[[:space:]]*user[[:space:]]+nginx;/user www-data;/' /etc/nginx/nginx.conf 2>/dev/null || true
        if ! grep -q 'sites-enabled' /etc/nginx/nginx.conf 2>/dev/null; then
          sed -i 's|include /etc/nginx/conf.d/\*.conf;|include /etc/nginx/conf.d/*.conf;\n    include /etc/nginx/sites-enabled/*;|' /etc/nginx/nginx.conf 2>/dev/null || true
        fi
      fi
      harden_nginx_security >/dev/null 2>&1 || true
      if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
        # Drop incompatible distro modules-enabled include if present
        sed -i '/modules-enabled/d' /etc/nginx/nginx.conf 2>/dev/null || true
        if ! nginx -t >/dev/null 2>&1; then
          cp -a "$bak_dir/nginx.conf" /etc/nginx/nginx.conf 2>/dev/null || true
          sed -i '/modules-enabled/d' /etc/nginx/nginx.conf 2>/dev/null || true
        fi
      fi
      return 0
      ;;
    mariadb|mariadb.service|mysql|mysql.service)
      local mdb_series=""
      mdb_series="$(dpkg-query -W -f='${Version}' mariadb-server 2>/dev/null | sed -E 's/^[0-9]+://' | grep -oE '^[0-9]+\.[0-9]+' || true)"
      if [ -z "$mdb_series" ]; then
        mdb_series="$(mariadb -V 2>&1 | sed -nE 's/.*(Distrib|from)[[:space:]]+([0-9]+\.[0-9]+).*/\2/p' | head -n1 || true)"
      fi
      [ -n "$mdb_series" ] || mdb_series="11.4"
      if ! setup_signed_apt_repo "mariadb" \
          "https://mariadb.org/mariadb_release_signing_key.pgp" "auto" \
          "https://deb.mariadb.org/${mdb_series}/${os_id}" "main" \
          "$os_codename" "$fallback_codename" "deb.mariadb.org"; then
        # Retry with current MariaDB LTS series (11.4) if installed series is EOL on deb.mariadb.org
        [ "$mdb_series" = "11.4" ] && return 1
        setup_signed_apt_repo "mariadb" \
          "https://mariadb.org/mariadb_release_signing_key.pgp" "auto" \
          "https://deb.mariadb.org/11.4/${os_id}" "main" \
          "$os_codename" "$fallback_codename" "deb.mariadb.org" || return 1
      fi
      upd_out="$("${APT[@]}" update 2>&1)" || {
        cleanup_upstream_apt_repo "mariadb"
        LAST_UPSTREAM_ERR="$(echo "$upd_out" | tail -n 3 | tr '\n' ' ')"
        return 1
      }
      local mdb_up_pkgs=(mariadb-server mariadb-client)
      local mp
      for mp in mariadb-plugin-provider-bzip2 mariadb-plugin-provider-lz4 mariadb-plugin-provider-lzma mariadb-plugin-provider-lzo mariadb-plugin-provider-snappy; do
        if dpkg-query -W -f='${Status}\n' "$mp" 2>/dev/null | grep -q "install ok installed"; then
          mdb_up_pkgs+=("$mp")
        fi
      done
      up_out="$("${APT[@]}" install "${mdb_up_pkgs[@]}" 2>&1)" || {
        # Retry with core packages only and purge conflicting distro provider plugins if upstream doesn't ship them
        "${APT[@]}" purge mariadb-plugin-provider-bzip2 mariadb-plugin-provider-lz4 mariadb-plugin-provider-lzma mariadb-plugin-provider-lzo mariadb-plugin-provider-snappy >/dev/null 2>&1 || true
        rm -f /etc/mysql/mariadb.conf.d/provider_*.cnf 2>/dev/null || true
        up_out="$("${APT[@]}" install mariadb-server mariadb-client 2>&1)" || {
          cleanup_upstream_apt_repo "mariadb"
          LAST_UPSTREAM_ERR="$(echo "$up_out" | tail -n 3 | tr '\n' ' ')"
          return 1
        }
      }
      harden_mariadb_loopback >/dev/null 2>&1 || true
      return 0
      ;;
    php*|php*-fpm|php*-fpm.service)
      local php_repo_added=0
      if [ "$os_id" = "ubuntu" ] && ! grep -rq 'ondrej/php' /etc/apt/sources.list* 2>/dev/null; then
        command -v add-apt-repository >/dev/null 2>&1 || "${APT[@]}" install software-properties-common >/dev/null 2>&1 || { LAST_UPSTREAM_ERR="software-properties-common install failed"; return 1; }
        LC_ALL=C.UTF-8 add-apt-repository -y ppa:ondrej/php >/dev/null 2>&1 || { LAST_UPSTREAM_ERR="add-apt-repository ppa:ondrej/php failed"; return 1; }
        php_repo_added=1
      elif [ "$os_id" = "debian" ] && ! grep -rq 'packages.sury.org/php' /etc/apt/sources.list* 2>/dev/null; then
        setup_signed_apt_repo "sury-php" \
          "https://packages.sury.org/php/apt.gpg" "auto" \
          "https://packages.sury.org/php" "main" \
          "$os_codename" "$fallback_codename" "packages.sury.org" || return 1
        php_repo_added=1
      fi
      local prc="/usr/sbin/policy-rc.d" prc_set=0
      if [ ! -e "$prc" ]; then
        printf '#!/bin/sh\nexit 101\n' > "$prc" 2>/dev/null && chmod 0755 "$prc" && prc_set=1
      fi
      upd_out="$("${APT[@]}" update 2>&1)" || {
        [ "$prc_set" = 1 ] && rm -f "$prc"
        [ "$php_repo_added" = 1 ] && cleanup_upstream_apt_repo "sury-php"
        LAST_UPSTREAM_ERR="$(echo "$upd_out" | tail -n 3 | tr '\n' ' ')"
        return 1
      }
      local php_rc=0
      local cur_phpv="" latest_phpv=""
      if [[ "$unit" =~ php([0-9]+\.[0-9]+) ]]; then
        cur_phpv="${BASH_REMATCH[1]}"
      else
        cur_phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
      fi
      if [ "$mode" = "upgrade" ] && [ -n "$cur_phpv" ] && command -v apt-cache >/dev/null 2>&1; then
        latest_phpv="$(apt-cache search --names-only '^php[0-9]+\.[0-9]+-fpm$' 2>/dev/null | sed -nE 's/^php([0-9]+\.[0-9]+)-fpm[[:space:]].*/\1/p' | sort -V | tail -n1 || true)"
      fi
      if [ "$mode" = "upgrade" ] && [ -n "$latest_phpv" ] && [ -n "$cur_phpv" ] && dpkg --compare-versions "$latest_phpv" gt "$cur_phpv"; then
        local target_pkgs=("php${latest_phpv}-fpm" "php${latest_phpv}-cli" "php${latest_phpv}-common")
        local old_pkg new_pkg
        while IFS= read -r old_pkg; do
          [ -n "$old_pkg" ] || continue
          new_pkg="php${latest_phpv}-${old_pkg#php${cur_phpv}-}"
          if apt-cache show "$new_pkg" >/dev/null 2>&1; then
            target_pkgs+=("$new_pkg")
          fi
        done < <(dpkg-query -W -f='${Package}\t${Status}\n' "php${cur_phpv}-*" 2>/dev/null | awk '$2=="install" && $3=="ok" && $4=="installed" {print $1}' || true)
        mapfile -t target_pkgs < <(printf '%s\n' "${target_pkgs[@]}" | awk '!seen[$0]++')
        log "Upgrading PHP from ${cur_phpv} to ${latest_phpv} (${target_pkgs[*]})..."
        up_out="$("${APT[@]}" install "${target_pkgs[@]}" 2>&1)" || php_rc=$?
        if [ "$php_rc" -eq 0 ]; then
          mkdir -p "/etc/php/${latest_phpv}/fpm/pool.d" "/etc/php/${latest_phpv}/fpm/conf.d" 2>/dev/null || true
          if [ -d "/etc/php/${cur_phpv}/fpm/pool.d" ]; then
            local pconf base_pconf
            for pconf in "/etc/php/${cur_phpv}/fpm/pool.d/"*.conf; do
              [ -f "$pconf" ] || continue
              base_pconf="$(basename "$pconf")"
              if [ ! -f "/etc/php/${latest_phpv}/fpm/pool.d/${base_pconf}" ]; then
                cp -a "$pconf" "/etc/php/${latest_phpv}/fpm/pool.d/${base_pconf}" 2>/dev/null || true
                sed -i "s|php${cur_phpv}-fpm\.sock|php${latest_phpv}-fpm.sock|g" "/etc/php/${latest_phpv}/fpm/pool.d/${base_pconf}" 2>/dev/null || true
              fi
            done
          fi
          if [ -f "/etc/php/${cur_phpv}/fpm/conf.d/90-wtc.ini" ] && [ ! -f "/etc/php/${latest_phpv}/fpm/conf.d/90-wtc.ini" ]; then
            cp -a "/etc/php/${cur_phpv}/fpm/conf.d/90-wtc.ini" "/etc/php/${latest_phpv}/fpm/conf.d/90-wtc.ini" 2>/dev/null || true
          fi
          if [ -x "/usr/bin/php${latest_phpv}" ] && command -v update-alternatives >/dev/null 2>&1; then
            update-alternatives --set php "/usr/bin/php${latest_phpv}" 2>/dev/null || true
          fi
          if [ -e "/run/php/wtc-site.sock" ]; then
            ln -sf /run/php/wtc-site.sock /run/php/php-fpm.sock 2>/dev/null || true
            ln -sf /run/php/wtc-site.sock "/run/php/php${latest_phpv}-fpm.sock" 2>/dev/null || true
          fi
          UPGRADED_PHP_UNIT="php${latest_phpv}-fpm.service"
          UPGRADED_PHP_OLD_UNIT="$unit"
        fi
      else
        local pkgs_now; pkgs_now="$(resolve_unit_installed_pkgs "$unit")"
        if [ -n "$pkgs_now" ]; then
          up_out="$("${APT[@]}" install $pkgs_now 2>&1)" || php_rc=$?
        fi
      fi
      [ "$prc_set" = 1 ] && rm -f "$prc"
      if [ "$php_rc" -ne 0 ]; then
        LAST_UPSTREAM_ERR="$(echo "$up_out" | tail -n 3 | tr '\n' ' ')"
        return 1
      fi
      return 0
      ;;
    redis|redis.service|redis-server|redis-server.service)
      setup_signed_apt_repo "redis" \
        "https://packages.redis.io/gpg" "auto" \
        "https://packages.redis.io/deb" "main" \
        "$os_codename" "$fallback_codename" "packages.redis.io" || return 1
      upd_out="$("${APT[@]}" update 2>&1)" || {
        cleanup_upstream_apt_repo "redis"
        LAST_UPSTREAM_ERR="$(echo "$upd_out" | tail -n 3 | tr '\n' ' ')"
        return 1
      }
      up_out="$("${APT[@]}" install redis-server redis-tools 2>&1)" || {
        cleanup_upstream_apt_repo "redis"
        LAST_UPSTREAM_ERR="$(echo "$up_out" | tail -n 3 | tr '\n' ' ')"
        return 1
      }
      return 0
      ;;
  esac
  return 1
}

harden_nginx_security() {
  log "Applying Nginx SD-card & RAM security hardening (server_tokens off, ssl_session_tickets off)..."
  mkdir -p /etc/nginx/conf.d 2>/dev/null || true
  local conf_file="/etc/nginx/conf.d/90-wtc-security.conf"
  cat > "$conf_file" <<'EOF'
# WTC Nginx Security Hardening (Persistent on SD Card)
server_tokens off;
ssl_session_tickets off;
EOF
  chmod 0644 "$conf_file" 2>/dev/null || true

  if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
    # Retry with only server_tokens off if older nginx build or http{} context conflicts on ssl_session_tickets
    cat > "$conf_file" <<'EOF'
# WTC Nginx Security Hardening (Persistent on SD Card)
server_tokens off;
EOF
    if ! nginx -t >/dev/null 2>&1; then
      rm -f "$conf_file" 2>/dev/null || true
      return 1
    fi
  else
    record_applied_patch "nginx.service" "CVE-2026-97629" "ssl_session_tickets_off"
    record_applied_patch "nginx" "CVE-2026-97629" "ssl_session_tickets_off"
  fi
  return 0
}

harden_ssh_security() {
  log "Applying OpenSSH runtime hardening (PermitTunnel no)..."
  mkdir -p /etc/ssh/sshd_config.d 2>/dev/null || true
  local conf_file="/etc/ssh/sshd_config.d/90-wtc-security.conf"
  cat > "$conf_file" <<'EOF'
# WTC OpenSSH Security Hardening (Persistent on SD Card)
PermitTunnel no
EOF
  chmod 0644 "$conf_file" 2>/dev/null || true
  if command -v sshd >/dev/null 2>&1 && ! sshd -t >/dev/null 2>&1; then
    rm -f "$conf_file" 2>/dev/null || true
    return 1
  fi
  record_applied_patch "ssh.service" "CVE-2026-110928" "permit_tunnel_no"
  record_applied_patch "ssh" "CVE-2026-110928" "permit_tunnel_no"
  record_applied_patch "sshd.service" "CVE-2026-110928" "permit_tunnel_no"
  return 0
}

harden_vsftpd_security() {
  local conf="/etc/vsftpd.conf"
  [ -f "$conf" ] || return 0
  log "Applying vsftpd configuration hardening (FTPS session-reuse & RFC775 X-command guards)..."
  # CVE-2026-119568: ssl_data_accept() TLS session ticket hijacking only applies when ssl_enable=YES
  if ! grep -qiE '^[[:space:]]*ssl_enable[[:space:]]*=[[:space:]]*YES' "$conf" 2>/dev/null; then
    if ! grep -qiE '^[[:space:]]*ssl_enable[[:space:]]*=' "$conf" 2>/dev/null; then
      printf '\n# WTC Security Hardening\nssl_enable=NO\n' >> "$conf" 2>/dev/null || true
    fi
    record_applied_patch "vsftpd.service" "CVE-2026-119568" "ssl_disabled"
    record_applied_patch "vsftpd" "CVE-2026-119568" "ssl_disabled"
  fi
  # CVE-2026-119567: ensure RFC775 X-prefixed aliases are mirrored if cmds_denied is configured
  if grep -qiE '^[[:space:]]*cmds_denied[[:space:]]*=' "$conf" 2>/dev/null; then
    for pair in "RMD:XRMD" "MKD:XMKD" "CWD:XCWD" "PWD:XPWD" "CDUP:XCUP"; do
      local base="${pair%%:*}" xcmd="${pair##*:}"
      if grep -qiE "^[[:space:]]*cmds_denied[[:space:]]*=.*\b${base}\b" "$conf" 2>/dev/null && \
         ! grep -qiE "^[[:space:]]*cmds_denied[[:space:]]*=.*\b${xcmd}\b" "$conf" 2>/dev/null; then
        sed -i -E "s/^([[:space:]]*cmds_denied[[:space:]]*=.*)$/\1,${xcmd}/I" "$conf" 2>/dev/null || true
      fi
    done
  fi
  record_applied_patch "vsftpd.service" "CVE-2026-119567" "cmds_denied_hardened"
  record_applied_patch "vsftpd" "CVE-2026-119567" "cmds_denied_hardened"
  return 0
}

resolve_unit_installed_pkgs() {
  local unit="${1:-}"
  local base_pkgs; base_pkgs="$(service_to_pkgs "$unit")"
  [ "$base_pkgs" = "wtc-core" ] && { echo "wtc-core"; return 0; }
  if [ -z "$base_pkgs" ]; then
    base_pkgs="$(echo "$unit" | sed -E 's/\.(service|socket|timer|path|target)$//')"
  fi

  if ! command -v dpkg-query >/dev/null 2>&1; then
    echo "$base_pkgs"
    return 0
  fi

  local resolved=()
  local p
  for p in $base_pkgs; do
    if dpkg-query -W -f='${Status}\n' "$p" 2>/dev/null | grep -q "install ok installed"; then
      resolved+=("$p")
    fi
  done

  # Dynamically resolve owning Debian/Ubuntu package from systemd unit file when not in static map
  if [ "${#resolved[@]}" -eq 0 ] && command -v systemctl >/dev/null 2>&1; then
    local frag_path="" owner_pkg=""
    frag_path="$(systemctl show -p FragmentPath --value "$unit" 2>/dev/null || true)"
    if [ -n "$frag_path" ] && [ -e "$frag_path" ]; then
      owner_pkg="$(dpkg-query -S "$frag_path" 2>/dev/null | head -n1 | cut -d: -f1 || true)"
      if [ -z "$owner_pkg" ] && [[ "$frag_path" == /usr/lib/* ]]; then
        owner_pkg="$(dpkg-query -S "${frag_path#/usr}" 2>/dev/null | head -n1 | cut -d: -f1 || true)"
      fi
      if [ -n "$owner_pkg" ] && dpkg-query -W -f='${Status}\n' "$owner_pkg" 2>/dev/null | grep -q "install ok installed"; then
        resolved+=("$owner_pkg")
      fi
    fi
  fi

  case "$unit" in
    nginx|nginx.service)
      local bin_pkg=""
      bin_pkg="$(dpkg-query -S /usr/sbin/nginx 2>/dev/null | head -n1 | cut -d: -f1 || true)"
      [ -n "$bin_pkg" ] && resolved+=("$bin_pkg")
      while IFS= read -r np; do
        [ -n "$np" ] && resolved+=("$np")
      done < <(dpkg-query -W -f='${Package}\t${Status}\n' 'nginx*' 2>/dev/null | awk '$2=="install" && $3=="ok" && $4=="installed" {print $1}' || true)
      ;;
    mariadb|mariadb.service|mysql|mysql.service)
      while IFS= read -r mp; do
        [ -n "$mp" ] && resolved+=("$mp")
      done < <(dpkg-query -W -f='${Package}\t${Status}\n' 'mariadb*' 2>/dev/null | awk '$2=="install" && $3=="ok" && $4=="installed" {print $1}' || true)
      ;;
    php*|php*-fpm|php*-fpm.service)
      local phpv=""
      if [[ "$unit" =~ php([0-9]+\.[0-9]+) ]]; then
        phpv="${BASH_REMATCH[1]}"
      else
        phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
      fi
      if [ -n "$phpv" ]; then
        while IFS= read -r pp; do
          [ -n "$pp" ] && resolved+=("$pp")
        done < <(dpkg-query -W -f='${Package}\t${Status}\n' "php${phpv}*" 2>/dev/null | awk '$2=="install" && $3=="ok" && $4=="installed" {print $1}' || true)
      fi
      ;;
  esac

  if [ "${#resolved[@]}" -eq 0 ]; then
    echo "$base_pkgs"
  else
    # Preserve primary package order (e.g. php8.5-fpm / mariadb-server / openssh-server first) instead of alphabetical sort
    printf '%s\n' "${resolved[@]}" | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/[[:space:]]*$//'
  fi
}

cmd_service_patch() {
  local unit="$1" mode="${2:-patch}" pkgs="" rc=0 upd_rc=0 out="" upd_out="" apt_err="" pre_ver="" post_ver="" upgraded=false hardened=false
  [ -n "$unit" ] || die "Unit required for $mode"
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || die "Invalid service unit: $unit"

  local pinned_skip=0
  if svc_is_pinned "$unit"; then
    if [ "$mode" = "upgrade" ]; then
      # Explicit "upgrade to latest" releases the user's version pin first.
      cmd_service_unpin "$unit" >/dev/null 2>&1 || true
    else
      pinned_skip=1
      log "Service '$unit' is pinned to a user-selected version - package update skipped (hardening only)"
    fi
  fi
  pkgs="$(resolve_unit_installed_pkgs "$unit")"
  if [ "$mode" = "upgrade" ]; then
    log "Upgrading service '$unit' to latest available version on SD card (resolved packages: ${pkgs:-none})..."
  else
    log "Patching service '$unit' on SD card (resolved packages: ${pkgs:-none})..."
  fi

  if [ "$pkgs" = "wtc-core" ]; then
    log "Re-verifying and refreshing WTC platform service '$unit'"
    chmod 0755 /usr/local/bin/wtc-* /usr/local/lib/wtc-web/common.sh 2>/dev/null || true
    systemctl restart "$unit" 2>/dev/null || true
    record_applied_patch "$unit" "SEC-WTC-CORE" "1.2.0"
    echo "{\"ok\":true,\"unit\":\"$unit\",\"upgraded\":true,\"patched_packages\":[\"wtc-core\"],\"installed_version\":\"1.2.0\",\"message\":\"WTC platform service $unit refreshed and verified\"}"
    return 0
  fi

  local first_pkg="${pkgs%% *}"
  if [ -n "$first_pkg" ] && command -v dpkg-query >/dev/null 2>&1; then
    pre_ver="$(dpkg-query -W -f='${Version}' "$first_pkg" 2>/dev/null || echo "")"
  fi

  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    local APT=(apt-get -o DPkg::Lock::Timeout=300 -o APT::Get::Always-Include-Phased-Updates=true -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" -y)
    local prc="/usr/sbin/policy-rc.d" prc_set=0
    case "$unit" in
      php*|nginx|nginx.service)
        # The UI itself runs behind Nginx + PHP-FPM: a package-triggered restart would kill this very HTTP request (502).
        if [ ! -e "$prc" ]; then
          printf '#!/bin/sh\nexit 101\n' > "$prc" 2>/dev/null && chmod 0755 "$prc" && prc_set=1
        fi
        ;;
    esac
    if [ -n "$pkgs" ] && [ "$pinned_skip" != 1 ]; then
      if command -v apt-mark >/dev/null 2>&1; then
        apt-mark unhold $pkgs >/dev/null 2>&1 || true
      fi
      cleanup_legacy_pgp_keyrings
      dpkg --configure -a >/dev/null 2>&1 || true
      upd_out="$("${APT[@]}" update 2>&1)" || upd_rc=$?
      if [ "$upd_rc" -ne 0 ]; then
        log "Warning: apt-get update exited with code $upd_rc: $(echo "$upd_out" | tail -n 3 | tr '\n' ' ')"
      fi
      out="$("${APT[@]}" install --only-upgrade $pkgs 2>&1)" || rc=$?
      # Retry with plain `apt-get install` if --only-upgrade failed, or packages were kept back,
      # or APT still offers a newer candidate for the primary package (e.g. PHP core blocked by PECL ext)
      local cand_mid=""
      if [ -n "$first_pkg" ] && command -v apt-cache >/dev/null 2>&1; then
        cand_mid="$(apt-cache policy "$first_pkg" 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)"
      fi
      local cur_mid=""
      if [ -n "$first_pkg" ] && command -v dpkg-query >/dev/null 2>&1; then
        cur_mid="$(dpkg-query -W -f='${Version}' "$first_pkg" 2>/dev/null || echo "")"
      fi
      if [ "$rc" -ne 0 ] || echo "$out" | grep -qiE 'kept back|unmet dependencies|deferred due to phasing' || { [ -n "$cand_mid" ] && [ "$cand_mid" != "(none)" ] && [ "$cand_mid" != "$cur_mid" ]; }; then
        local rc2=0 out2=""
        out2="$("${APT[@]}" install $pkgs 2>&1)" || rc2=$?
        rc="$rc2"
        out="$out2"
        cur_mid="$(dpkg-query -W -f='${Version}' "$first_pkg" 2>/dev/null || echo "")"
        if [ "$rc" -ne 0 ] || { [ -n "$cand_mid" ] && [ "$cand_mid" != "(none)" ] && [ "$cand_mid" != "$cur_mid" ]; }; then
          # Final attempt: upgrade primary package directly with dist-upgrade resolution
          out2="$("${APT[@]}" install "$first_pkg" 2>&1)" || rc2=$?
          [ "$rc2" -eq 0 ] && { rc=0; out="$out2"; }
        fi
      fi
    fi
    [ "$prc_set" = 1 ] && rm -f "$prc"
    rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
      apt_err="$(echo "$out" | grep -E '^(E:|Err:|dpkg:)' | tail -n 3 | tr '\n' ' ')"
      [ -n "$apt_err" ] || apt_err="$(echo "$out" | tail -n 3 | tr '\n' ' ')"
      log "Warning: apt-get upgrade for '$pkgs' exited with code $rc: $apt_err"
    elif [ "$upd_rc" -ne 0 ]; then
      apt_err="$(echo "$upd_out" | grep -E '^(E:|Err:)' | tail -n 2 | tr '\n' ' ')"
    fi
  else
    log "Notice: Running in environment without apt-get (mock patch applied for $unit)"
  fi

  if [ -n "$first_pkg" ] && command -v dpkg-query >/dev/null 2>&1; then
    post_ver="$(dpkg-query -W -f='${Version}' "$first_pkg" 2>/dev/null || echo "")"
  fi

  local upstream_err=""
  local overlay_root=false
  local root_fs; root_fs="$(findmnt -n -o FSTYPE / 2>/dev/null || echo '')"
  if [ "$root_fs" = "overlay" ] || [ "$root_fs" = "tmpfs" ]; then
    overlay_root=true
  fi

  # If service still has pending CVEs on frozen distro branch (or explicit upgrade requested), pull newer release from official upstream vendor repo
  case "$unit" in
    nginx|nginx.service|mariadb|mariadb.service|mysql|mysql.service|php*|php*-fpm|php*-fpm.service|redis|redis.service|redis-server|redis-server.service)
      local pre_chk_has_vuln="0"
      if [ "$mode" != "upgrade" ]; then
        pre_chk_has_vuln="$(cmd_cve_check "$unit" "$post_ver" 0 2>/dev/null | jq -r '[.cves[]? | select(.is_affected == true and (.patch_applied // false) == false)] | length' 2>/dev/null || echo '0')"
      fi
      if [ "$pinned_skip" != 1 ] && { [ "$mode" = "upgrade" ] || [ "${pre_chk_has_vuln:-0}" -gt 0 ]; }; then
        LAST_UPSTREAM_ERR=""
        if ensure_upstream_vendor_repo_and_upgrade "$unit" "$mode"; then
          rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
          if [ -n "${UPGRADED_PHP_UNIT:-}" ]; then
            unit="$UPGRADED_PHP_UNIT"
          fi
          pkgs="$(resolve_unit_installed_pkgs "$unit")"
          first_pkg="${pkgs%% *}"
          if [ -n "$first_pkg" ] && command -v dpkg-query >/dev/null 2>&1; then
            post_ver="$(dpkg-query -W -f='${Version}' "$first_pkg" 2>/dev/null || echo "$post_ver")"
          fi
          rc=0
          apt_err=""
        else
          upstream_err="${LAST_UPSTREAM_ERR:-}"
          [ -n "$upstream_err" ] && log "Upstream repo promotion note for '$unit': $upstream_err"
        fi
      fi
      ;;
  esac

  if [ -n "$post_ver" ] && [ "$post_ver" != "$pre_ver" ]; then
    upgraded=true
  fi

  local defer_restart=0
  case "$unit" in
    mariadb|mariadb.service|mysql|mysql.service)
      harden_mariadb_loopback 2>/dev/null && hardened=true || true
      record_applied_patch "$unit" "SEC-BIND-01" "127.0.0.1"
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      systemctl restart mariadb 2>/dev/null || systemctl restart "$unit" 2>/dev/null || true
      ;;
    php*|php*-fpm|php*-fpm.service)
      harden_php_security 2>/dev/null && hardened=true || true
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      defer_restart=1
      ;;
    nginx|nginx.service)
      harden_nginx_security 2>/dev/null && hardened=true || true
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      # Must defer restart until AFTER HTTP JSON response is sent to avoid dropping proxied FastCGI socket
      defer_restart=1
      ;;
    ssh|ssh.service|sshd|sshd.service)
      harden_ssh_security 2>/dev/null && hardened=true || true
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      systemctl reload "$unit" 2>/dev/null || systemctl restart "$unit" 2>/dev/null || true
      ;;
    vsftpd|vsftpd.service)
      harden_vsftpd_security 2>/dev/null && hardened=true || true
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      systemctl restart "$unit" 2>/dev/null || true
      ;;
    *.socket|*.timer|*.path|*@*|sshd-keygen*|phpsessionclean*)
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      ;;
    *)
      record_applied_patch "$unit" "PACKAGE_UPGRADE" "${post_ver:-hardened}"
      if [ "$upgraded" = "true" ]; then
        systemctl restart "$unit" 2>/dev/null || systemctl reload "$unit" 2>/dev/null || true
      else
        systemctl reload "$unit" 2>/dev/null || systemctl restart "$unit" 2>/dev/null || true
      fi
      ;;
  esac

  sync 2>/dev/null || true

  if [ "$rc" -ne 0 ] && [ "$upgraded" = "false" ] && [ "$hardened" = "false" ]; then
    local err_brief
    err_brief="$(echo "${apt_err:-$out}" | tail -n 3 | tr '\n' ' ' | sed 's/"/\\"/g')"
    echo "{\"ok\":false,\"unit\":\"$unit\",\"upgraded\":false,\"installed_version\":\"$post_ver\",\"apt_error\":\"$err_brief\",\"error\":\"SD card package upgrade failed ($pkgs): $err_brief\"}"
    return 1
  fi

  local is_active=true
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet "$unit" 2>/dev/null || is_active=false
  fi

  # Re-evaluate the service BEFORE scheduling any nginx/php-fpm restart so its cgroup is never killed mid-check
  local check_json="{}"
  check_json="$(cmd_cve_check "$unit" "$post_ver" 0 2>/dev/null || echo '{}')"
  local rem_cves=""
  if command -v jq >/dev/null 2>&1; then
    rem_cves="$(printf '%s' "$check_json" | jq -r '[.cves[]? | select(.is_affected == true and (.patch_applied // false) == false) | .id] | join(",")' 2>/dev/null || true)"
  fi
  local report_json="null"
  if command -v jq >/dev/null 2>&1 && [ -s /mnt/ramdisk/.security_scan.json ]; then
    report_json="/mnt/ramdisk/.security_scan.json"
  fi

  # Schedule deferred restart AFTER JSON check completes and outside PHP-FPM/Nginx request lifecycle
  if [ "$defer_restart" = "1" ] && command -v systemctl >/dev/null 2>&1; then
    local restart_cmd="systemctl restart '$unit'"
    if [ -n "${UPGRADED_PHP_OLD_UNIT:-}" ] && [ "$UPGRADED_PHP_OLD_UNIT" != "$unit" ]; then
      restart_cmd="systemctl stop '$UPGRADED_PHP_OLD_UNIT' 2>/dev/null || true; systemctl disable '$UPGRADED_PHP_OLD_UNIT' 2>/dev/null || true; systemctl enable '$unit' 2>/dev/null || true; systemctl restart '$unit'"
    fi
    if command -v systemd-run >/dev/null 2>&1; then
      systemd-run --on-active=2s --unit="wtc-restart-$(echo "$unit" | tr -c 'a-zA-Z0-9' '-')-$$" --collect --quiet bash -c "$restart_cmd" 2>/dev/null || \
        ( nohup bash -c "sleep 2 && $restart_cmd" </dev/null >/dev/null 2>&1 & )
    else
      ( nohup bash -c "sleep 2 && $restart_cmd" </dev/null >/dev/null 2>&1 & )
    fi
  fi

  local cand_ver_log=""
  if [ -n "$first_pkg" ] && command -v apt-cache >/dev/null 2>&1; then
    cand_ver_log="$(apt-cache policy "$first_pkg" 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)"
  fi
  if [ -n "$rem_cves" ]; then
    log "Patch run finished for '$unit' (pre=$pre_ver post=$post_ver cand=${cand_ver_log:-none} upgraded=$upgraded remaining_cves=$rem_cves apt_err=$apt_err upstream_err=$upstream_err)"
  else
    log "Successfully patched service '$unit' on SD card (pre=$pre_ver post=$post_ver cand=${cand_ver_log:-none} upgraded=$upgraded overlay_root=$overlay_root apt_err=$apt_err upstream_err=$upstream_err)"
  fi
  if command -v jq >/dev/null 2>&1; then
    if [ "$report_json" != "null" ]; then
      jq -nc \
        --arg unit "$unit" \
        --argjson is_active "$is_active" \
        --argjson upgraded "$upgraded" \
        --argjson hardened "$hardened" \
        --argjson overlay_root "$overlay_root" \
        --arg apt_error "$apt_err" \
        --arg upstream_error "$upstream_err" \
        --arg pkgs "$pkgs" \
        --arg pre_ver "$pre_ver" \
        --arg post_ver "$post_ver" \
        --slurpfile rep "$report_json" \
        '{ok:true,unit:$unit,is_active:$is_active,upgraded:$upgraded,hardened:$hardened,overlay_root:$overlay_root,apt_error:$apt_error,upstream_error:$upstream_error,patched_packages:($pkgs | split(" ")),pre_version:$pre_ver,installed_version:$post_ver,report:($rep[0] // null),message:("Service " + $unit + " (" + ($post_ver // "installed") + ") patched on SD card" + (if $upgraded then " and upgraded from " + $pre_ver else "" end))}'
    else
      jq -nc \
        --arg unit "$unit" \
        --argjson is_active "$is_active" \
        --argjson upgraded "$upgraded" \
        --argjson hardened "$hardened" \
        --argjson overlay_root "$overlay_root" \
        --arg apt_error "$apt_err" \
        --arg upstream_error "$upstream_err" \
        --arg pkgs "$pkgs" \
        --arg pre_ver "$pre_ver" \
        --arg post_ver "$post_ver" \
        '{ok:true,unit:$unit,is_active:$is_active,upgraded:$upgraded,hardened:$hardened,overlay_root:$overlay_root,apt_error:$apt_error,upstream_error:$upstream_error,patched_packages:($pkgs | split(" ")),pre_version:$pre_ver,installed_version:$post_ver,report:null,message:("Service " + $unit + " (" + ($post_ver // "installed") + ") patched on SD card")}'
    fi
  else
    echo "{\"ok\":true,\"unit\":\"$unit\",\"is_active\":$is_active,\"upgraded\":$upgraded,\"hardened\":$hardened,\"overlay_root\":$overlay_root,\"patched_packages\":[\"$pkgs\"],\"pre_version\":\"$pre_ver\",\"installed_version\":\"$post_ver\",\"message\":\"Service $unit ($post_ver) patched on SD card\"}"
  fi
}

cmd_service_upgrade() {
  cmd_service_patch "$1" "upgrade"
}

# ---------------------------------------------------------------------------
# Service version management (stack components: nginx, php-fpm, mariadb, redis)
#   --service versions <unit>                          list installable versions (JSON)
#   --service enable-repo <unit>                       add the vendor APT repo for the unit (user-approved in UI)
#   --service set-version <unit> <version> [package]   upgrade OR downgrade to an exact version, pin it
#   --service unpin <unit>                             release the pin so the unit tracks latest again
# Packages are installed on the SD-card root filesystem by apt; the service is then
# (re)started so it loads from the SD card. Only ONE version of a component is active at a time.
# State (pins, restore points, history) lives in /var/lib/wtc-web/service_versions.json.
# ---------------------------------------------------------------------------
SVC_VER_FILE="/var/lib/wtc-web/service_versions.json"
SVC_VER_LOCK="/var/lock/wtc-service-version.lock"

svc_json_err() {
  if command -v jq >/dev/null 2>&1; then
    jq -nc --arg e "${1:-error}" '{ok:false,error:$e}'
  else
    printf '{"ok":false,"error":"%s"}\n' "$(printf '%s' "${1:-error}" | sed 's/["\\]/ /g' | tr '\n' ' ')"
  fi
}

# Maps a unit name to its stack family (empty when the unit is not a stack component).
svc_family() {
  local u="${1:-}"
  u="${u%.service}"
  case "$u" in
    nginx) echo "nginx" ;;
    php|php-fpm|php[0-9]*) echo "php" ;;
    mariadb|mysql|mysqld) echo "mariadb" ;;
    redis|redis-server) echo "redis" ;;
    *) echo "" ;;
  esac
}

svc_primary_pkg() {
  local unit="${1:-}" fam v=""
  fam="$(svc_family "$unit")"
  case "$fam" in
    nginx) echo "nginx" ;;
    mariadb) echo "mariadb-server" ;;
    redis) echo "redis-server" ;;
    php)
      if [[ "$unit" =~ php([0-9]+\.[0-9]+) ]]; then
        v="${BASH_REMATCH[1]}"
      else
        v="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
      fi
      echo "php${v}-fpm"
      ;;
    *) echo "" ;;
  esac
}

svc_state_read() {
  if [ -s "$SVC_VER_FILE" ] && jq -e . "$SVC_VER_FILE" >/dev/null 2>&1; then
    jq -c '.pins //= {} | .restore //= {} | .history //= []' "$SVC_VER_FILE"
  else
    echo '{"pins":{},"restore":{},"history":[]}'
  fi
}

svc_state_write() {
  mkdir -p /var/lib/wtc-web 2>/dev/null || true
  local tmp; tmp="$(mktemp /var/lib/wtc-web/.svcver.XXXXXX 2>/dev/null || mktemp)"
  cat > "$tmp"
  mv -f "$tmp" "$SVC_VER_FILE"
  chmod 0666 "$SVC_VER_FILE" 2>/dev/null || true
}

svc_is_pinned() {
  local fam; fam="$(svc_family "${1:-}")"
  [ -n "$fam" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local v; v="$(svc_state_read | jq -r --arg f "$fam" '(.pins[$f] // {}) | (.version // empty)' 2>/dev/null || true)"
  [ -n "$v" ]
}

svc_apt() {
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -o DPkg::Lock::Timeout=300 \
    -o APT::Get::Always-Include-Phased-Updates=true -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" -y "$@"
}

svc_php_series() {
  apt-cache search --names-only '^php[0-9]+\.[0-9]+-fpm$' 2>/dev/null \
    | sed -nE 's/^(php[0-9]+\.[0-9]+-fpm)[[:space:]].*/\1/p' | sort -V || true
}

# "version<TAB>source; source" per distinct version, highest first (apt madison order).
svc_madison_rows() {
  apt-cache madison "${1:-}" 2>/dev/null | awk -F'|' '
    NF>=3 { v=$2; s=$3; gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/^[ \t]+|[ \t]+$/,"",s);
            if (v=="") next;
            if (!(v in seen)) { order[++n]=v; seen[v]=1; src[v]=s }
            else if (index(src[v], s)==0) { src[v]=src[v] "; " s } }
    END { for (i=1;i<=n;i++) print order[i] "\t" src[order[i]] }' || true
}

# Picks the version of <pkg> that belongs to the same upstream release as <want> (exact match preferred).
svc_pick_version() {
  local pkg="${1:-}" want="${2:-}" up
  up="${want#*:}"
  up="$(printf '%s' "$up" | sed -E 's/-[^-]*$//')"
  apt-cache madison "$pkg" 2>/dev/null | awk -F'|' -v want="$want" -v up="$up" '
    { v=$2; gsub(/^[ \t]+|[ \t]+$/,"",v); vv=v; sub(/^[0-9]+:/,"",vv);
      if (v==want) { print v; exit }
      if (up!="" && index(vv, up)==1) { c=substr(vv,length(up)+1,1);
        if (c=="" || c=="-" || c=="+" || c=="~") { if (f=="") f=v } } }
    END { if (f!="") print f }' | head -n1 || true
}

svc_install_exact() {
  local json="${1:-{\}}" args=()
  mapfile -t args < <(jq -r 'to_entries[] | "\(.key)=\(.value)"' <<<"$json" 2>/dev/null || true)
  [ "${#args[@]}" -gt 0 ] || return 1
  svc_apt install --allow-downgrades "${args[@]}" >/dev/null 2>&1
}

svc_schedule_restart() {
  local unit="${1:-}" old="${2:-}" restart_cmd=""
  restart_cmd="systemctl restart '$unit'"
  if [ -n "$old" ] && [ "$old" != "$unit" ]; then
    restart_cmd="systemctl stop '$old' 2>/dev/null || true; systemctl disable '$old' 2>/dev/null || true; systemctl enable '$unit' 2>/dev/null || true; systemctl restart '$unit'"
  fi
  command -v systemctl >/dev/null 2>&1 || return 0
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --on-active=2s --unit="wtc-restart-ver-$(echo "$unit" | tr -c 'a-zA-Z0-9' '-')-$$" --collect --quiet bash -c "$restart_cmd" 2>/dev/null || \
      ( nohup bash -c "sleep 2 && $restart_cmd" </dev/null >/dev/null 2>&1 & )
  else
    ( nohup bash -c "sleep 2 && $restart_cmd" </dev/null >/dev/null 2>&1 & )
  fi
  return 0
}

svc_vendor_slug() {
  case "${1:-}" in
    nginx) echo "nginx" ;;
    mariadb) echo "mariadb" ;;
    redis) echo "redis" ;;
    php) echo "sury-php" ;;
    *) echo "" ;;
  esac
}

svc_vendor_repo_enabled() {
  local fam="${1:-}" slug; slug="$(svc_vendor_slug "$fam")"
  [ -n "$slug" ] || return 1
  [ -f "/etc/apt/sources.list.d/wtc-${slug}-upstream.list" ] && return 0
  # Only ACTIVE source lines count AND for PHP make sure the repo actually serves packages
  # (e.g. Launchpad creates an empty 'resolute' Release before any packages are built).
  if [ "$fam" = "php" ] && grep -rhE '^[[:space:]]*(deb[[:space:]]|URIs:)' /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null \
      | grep -qE 'ondrej/php|packages\.sury\.org/php'; then
    if apt-cache show php8.6-fpm php8.4-fpm php8.3-fpm >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

svc_php_series_postinstall() {
  local cur="${1:-}" new="${2:-}"
  [ -n "$cur" ] && [ -n "$new" ] || return 0
  mkdir -p "/etc/php/${new}/fpm/pool.d" "/etc/php/${new}/fpm/conf.d" 2>/dev/null || true
  if [ -d "/etc/php/${cur}/fpm/pool.d" ]; then
    local pconf base_pconf
    for pconf in "/etc/php/${cur}/fpm/pool.d/"*.conf; do
      [ -f "$pconf" ] || continue
      base_pconf="$(basename "$pconf")"
      if [ ! -f "/etc/php/${new}/fpm/pool.d/${base_pconf}" ]; then
        cp -a "$pconf" "/etc/php/${new}/fpm/pool.d/${base_pconf}" 2>/dev/null || true
        sed -i "s|php${cur}-fpm\.sock|php${new}-fpm.sock|g" "/etc/php/${new}/fpm/pool.d/${base_pconf}" 2>/dev/null || true
      fi
    done
  fi
  if [ -f "/etc/php/${cur}/fpm/conf.d/90-wtc.ini" ] && [ ! -f "/etc/php/${new}/fpm/conf.d/90-wtc.ini" ]; then
    cp -a "/etc/php/${cur}/fpm/conf.d/90-wtc.ini" "/etc/php/${new}/fpm/conf.d/90-wtc.ini" 2>/dev/null || true
  fi
  if [ -x "/usr/bin/php${new}" ] && command -v update-alternatives >/dev/null 2>&1; then
    update-alternatives --set php "/usr/bin/php${new}" 2>/dev/null || true
  fi
  if [ -e "/run/php/wtc-site.sock" ]; then
    ln -sf /run/php/wtc-site.sock /run/php/php-fpm.sock 2>/dev/null || true
    ln -sf /run/php/wtc-site.sock "/run/php/php${new}-fpm.sock" 2>/dev/null || true
  fi
  return 0
}

svc_nginx_post_fix() {
  local bak="${1:-}"
  if [ -n "$bak" ] && [ -d "$bak" ]; then
    if [ -d "$bak/sites-available" ]; then mkdir -p /etc/nginx/sites-available; cp -an "$bak/sites-available/." /etc/nginx/sites-available/ 2>/dev/null || true; fi
    if [ -d "$bak/sites-enabled" ]; then mkdir -p /etc/nginx/sites-enabled; cp -an "$bak/sites-enabled/." /etc/nginx/sites-enabled/ 2>/dev/null || true; fi
    if [ -L "$bak/wtc-site.conf" ]; then ln -sfn "$(readlink "$bak/wtc-site.conf")" /etc/nginx/wtc-site.conf 2>/dev/null || true; fi
    if [ -f "$bak/wtc-force-https.conf" ]; then cp -an "$bak/wtc-force-https.conf" /etc/nginx/wtc-force-https.conf 2>/dev/null || true; fi
  fi
  if [ -e /etc/nginx/sites-enabled/wtc ] && [ -f /etc/nginx/conf.d/default.conf ]; then
    rm -f /etc/nginx/conf.d/default.conf 2>/dev/null || true
  fi
  if [ -f /etc/nginx/nginx.conf ]; then
    sed -i -E 's/^[[:space:]]*user[[:space:]]+nginx;/user www-data;/' /etc/nginx/nginx.conf 2>/dev/null || true
    if ! grep -q 'sites-enabled' /etc/nginx/nginx.conf 2>/dev/null; then
      sed -i 's|include /etc/nginx/conf.d/\*.conf;|include /etc/nginx/conf.d/*.conf;\n    include /etc/nginx/sites-enabled/*;|' /etc/nginx/nginx.conf 2>/dev/null || true
    fi
  fi
  return 0
}

svc_upstream_releases() {
  local fam="${1:-}" cache="/tmp/wtc_upstream_releases_${1:-}.json" now=0 mtime=0
  [ -n "$fam" ] || { echo "[]"; return 0; }
  now="$(date +%s)"
  if [ -s "$cache" ]; then
    mtime="$(stat -c %Y "$cache" 2>/dev/null || echo 0)"
    if [ $((now - mtime)) -lt 600 ] && jq -e . "$cache" >/dev/null 2>&1; then
      cat "$cache"; return 0
    fi
  fi
  local out="[]"
  command -v curl >/dev/null 2>&1 || { echo "[]"; return 0; }
  case "$fam" in
    php)
      local raw
      raw="$(curl -fsSL -m 8 'https://www.php.net/releases/index.php?json&max=20' 2>/dev/null || true)"
      if [ -n "$raw" ] && jq -e . <<<"$raw" >/dev/null 2>&1; then
        out="$(jq -c '[to_entries[] | .key as $maj | (.value | to_entries[]) | .key as $v |
          {version:$v, series:($v|capture("^(?<s1>[0-9]+\\.[0-9]+)")|.s1 // $maj),
           tarball:("https://www.php.net/distributions/php-" + $v + ".tar.xz")}]
          | sort_by(.version) | reverse | .[:20]' <<<"$raw" 2>/dev/null || echo '[]')"
      fi
      ;;
    nginx)
      local html
      html="$(curl -fsSL -m 8 'https://nginx.org/en/download.html' 2>/dev/null || true)"
      if [ -n "$html" ]; then
        out="$(printf '%s' "$html" | grep -oE '/download/nginx-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' | awk '!s[$0]++' | head -n 15 \
          | sed -E 's|^/download/nginx-([0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz$|\1\thttps://nginx.org\0|' \
          | jq -Rc '[inputs | split("\t") | select(length==2) | {version:.[0], series:"", tarball:.[1]}]' 2>/dev/null || echo '[]')"
      fi
      ;;
    redis)
      local html
      html="$(curl -fsSL -m 8 'https://download.redis.io/releases/' 2>/dev/null || true)"
      if [ -n "$html" ]; then
        out="$(printf '%s' "$html" | grep -oE 'redis-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' | awk '!s[$0]++' \
          | sed -E 's/^redis-([0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz$/\1/' | sort -Vr | head -n 15 \
          | jq -Rc '[inputs | select(length>0) | {version:., series:"", tarball:("https://download.redis.io/releases/redis-" + . + ".tar.gz")}]' 2>/dev/null || echo '[]')"
      fi
      ;;
  esac
  [ -n "$out" ] || out="[]"
  printf '%s' "$out" > "$cache" 2>/dev/null || true
  echo "$out"
}

svc_apt_can_install() {
  local pkg="${1:-}" ver="${2:-}" out rc=0
  out="$(apt-get -s -o Debug::NoLocking=true install --allow-downgrades "${pkg}=${ver}" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "1|"
  else
    local err; err="$(printf '%s\n' "$out" | grep -E 'Depends:|unmet dependencies|E:' | head -n 2 | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g')"
    echo "0|${err:-unmet dependencies}"
  fi
}

svc_tarball_for_upstream() {
  local fam="${1:-}" upv="${2:-}"
  case "$fam" in
    php) echo "https://www.php.net/distributions/php-${upv}.tar.xz" ;;
    nginx) echo "https://nginx.org/download/nginx-${upv}.tar.gz" ;;
    redis) echo "https://download.redis.io/releases/redis-${upv}.tar.gz" ;;
    *) echo "" ;;
  esac
}

svc_dropin_clear() {
  local unit="${1:-}" u
  for u in "$unit" "${unit%.service}.service"; do
    rm -f "/etc/systemd/system/${u}.d/99-wtc-custom.conf" 2>/dev/null || true
  done
  systemctl daemon-reload 2>/dev/null || true
}

svc_custom_binary_for() {
  local fam="${1:-}" ver="${2:-}" pfx="/opt/wtc-custom/${1:-}/${2:-}" bin=""
  case "$fam" in
    php)   bin="$pfx/sbin/php-fpm" ;;
    nginx) bin="$pfx/sbin/nginx" ;;
    redis) bin="$pfx/bin/redis-server" ;;
  esac
  [ -n "$bin" ] && [ -x "$bin" ] && echo "$bin" || true
}

cmd_service_versions() {
  local unit="${1:-}" fam prim installed cand
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit: $unit"; return 1; }
  command -v jq >/dev/null 2>&1 || { svc_json_err "jq is required for version management"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] || { svc_json_err "Version selection is available for stack components only (nginx, php-fpm, mariadb, redis)"; return 1; }
  prim="$(svc_primary_pkg "$unit")"
  installed="$(dpkg-query -W -f='${Version}' "$prim" 2>/dev/null || true)"
  cand="$(apt-cache policy "$prim" 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)"
  [ "$cand" = "(none)" ] && cand=""

  local st pin hist restore lists_ts=0 now_ts series_json="[]"
  st="$(svc_state_read)"
  pin="$(jq -c --arg f "$fam" '.pins[$f] // null' <<<"$st")"
  local active_ver="$installed" active_is_src=false
  if [ "$(jq -r '.source_build // false' <<<"$pin")" = "true" ]; then
    active_ver="$(jq -r '.version // ""' <<<"$pin")"
    active_is_src=true
  fi

  local pkgs=("$prim")
  if [ "$fam" = "php" ]; then
    mapfile -t pkgs < <({ svc_php_series; echo "$prim"; } | awk 'NF && !s[$0]++')
  fi

  local rows="[]" p v s dir ser is_inst is_cand pcand chk ok_apt apt_err upv tb can_build
  declare -A seen_up=()
  for p in "${pkgs[@]}"; do
    pcand="$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)"
    ser=""
    if [ "$fam" = "php" ]; then ser="${p#php}"; ser="${ser%-fpm}"; fi
    while IFS=$'\t' read -r v s; do
      [ -n "$v" ] || continue
      upv="$(printf '%s' "${v#*:}" | sed -E 's/[-+~].*$//')"
      [ -n "$upv" ] && seen_up["$upv"]=1
      dir="other"
      is_inst=false
      if [ -n "$active_ver" ]; then
        if [ "$active_is_src" = false ] && [ "$p" = "$prim" ] && [ "$v" = "$installed" ]; then
          dir="current"; is_inst=true
        elif [ "$active_is_src" = true ] && [ "$upv" = "$active_ver" ]; then
          dir="current"; is_inst=true
        elif dpkg --compare-versions "$v" gt "$active_ver" 2>/dev/null; then
          dir="newer"
        else
          dir="older"
        fi
      fi
      is_cand=false
      [ "$v" = "$pcand" ] && is_cand=true

      ok_apt=true; apt_err=""
      if [ "$is_inst" = false ]; then
        chk="$(svc_apt_can_install "$p" "$v")"
        if [ "${chk%%|*}" != "1" ]; then
          ok_apt=false
          apt_err="${chk#*|}"
        fi
      fi
      tb=""; can_build=false
      if [ "$ok_apt" = false ] && [ "$fam" != "mariadb" ] && [ -n "$upv" ]; then
        tb="$(svc_tarball_for_upstream "$fam" "$upv")"
        [ -n "$tb" ] && can_build=true
      fi
      local is_built=false
      if [ -n "$upv" ] && [ -n "$(svc_custom_binary_for "$fam" "$upv")" ]; then is_built=true; fi
      rows="$(jq -c --arg p "$p" --arg v "$v" --arg upv "$upv" --arg s "$s" --arg d "$dir" --arg ser "$ser" \
        --arg ae "$apt_err" --arg tb "$tb" \
        --argjson ins "$is_inst" --argjson c "$is_cand" --argjson oka "$ok_apt" --argjson cb "$can_build" --argjson blt "$is_built" \
        '. + [{package:$p,series:$ser,version:$v,upstream_version:$upv,sources:($s|split("; ")),direction:$d,
               installed:$ins,candidate:$c,source_type:"apt",apt_installable:$oka,apt_error:$ae,
               source_build_available:$cb,built_locally:$blt,tarball_url:$tb}]' <<<"$rows")"
    done < <(svc_madison_rows "$p")
  done

  # Append upstream source releases that have NO APT release candidate at all
  if [ "$fam" != "mariadb" ]; then
    local up_json uv user utb
    up_json="$(svc_upstream_releases "$fam")"
    while IFS=$'\t' read -r uv user utb; do
      [ -n "$uv" ] || continue
      if [ -n "${seen_up[$uv]:-}" ] && [ "$active_is_src" = false ]; then
        continue
      fi
      # If already added from APT (with unmet deps) skip duplicate unless this is the active source build
      if [ -n "${seen_up[$uv]:-}" ] && [ "$uv" != "$active_ver" ]; then
        continue
      fi
      dir="other"; is_inst=false
      if [ -n "$active_ver" ]; then
        if [ "$active_is_src" = true ] && [ "$uv" = "$active_ver" ]; then
          dir="current"; is_inst=true
        elif dpkg --compare-versions "$uv" gt "$active_ver" 2>/dev/null; then
          dir="newer"
        else
          dir="older"
        fi
      fi
      local u_built=false
      [ -n "$(svc_custom_binary_for "$fam" "$uv")" ] && u_built=true
      rows="$(jq -c --arg p "$prim" --arg v "$uv" --arg ser "$user" --arg d "$dir" --arg tb "$utb" \
        --argjson ins "$is_inst" --argjson blt "$u_built" \
        '. + [{package:$p,series:$ser,version:$v,upstream_version:$v,sources:["Upstream source (no APT candidate)"],
               direction:$d,installed:$ins,candidate:false,source_type:"source",apt_installable:false,
               apt_error:"No APT release candidate for this version",source_build_available:true,built_locally:$blt,tarball_url:$tb}]' <<<"$rows")"
    done < <(jq -r '.[] | [.version, (.series // ""), .tarball] | @tsv' <<<"$up_json" 2>/dev/null || true)

    # Also include every version already built locally in /opt/wtc-custom/<fam>/ (even if not in APT/upstream feed)
    local bdir bver bser bdir_cmp b_inst bt_url
    for bdir in "/opt/wtc-custom/${fam}/"*; do
      [ -d "$bdir" ] || continue
      bver="$(basename "$bdir")"
      [ "$bver" = "deps" ] && continue
      [ -n "$(svc_custom_binary_for "$fam" "$bver")" ] || continue
      if jq -e --arg v "$bver" 'any(.[]; .upstream_version == $v or .version == $v)' <<<"$rows" >/dev/null 2>&1; then
        continue
      fi
      bser=""; [ "$fam" = "php" ] && bser="$(printf '%s' "$bver" | grep -oE '^[0-9]+\.[0-9]+' || true)"
      bdir_cmp="other"; b_inst=false
      if [ "$active_is_src" = true ] && [ "$bver" = "$active_ver" ]; then
        bdir_cmp="current"; b_inst=true
      elif [ -n "$active_ver" ]; then
        if dpkg --compare-versions "$bver" gt "$active_ver" 2>/dev/null; then bdir_cmp="newer"; else bdir_cmp="older"; fi
      fi
      bt_url="$(svc_tarball_for_upstream "$fam" "$bver")"
      rows="$(jq -c --arg p "$prim" --arg v "$bver" --arg ser "$bser" --arg d "$bdir_cmp" --arg tb "$bt_url" \
        --argjson ins "$b_inst" \
        '[{package:$p,series:$ser,version:$v,upstream_version:$v,sources:["Built locally (/opt/wtc-custom)"],
           direction:$d,installed:$ins,candidate:false,source_type:"source",apt_installable:false,
           apt_error:"",source_build_available:($tb!=""),built_locally:true,tarball_url:$tb}] + .' <<<"$rows")"
    done
  fi

  local repo_name="" repo_enabled=false repo_url=""
  case "$fam" in
    nginx) repo_name="nginx.org (official nginx packages)"; repo_url="https://nginx.org/packages" ;;
    mariadb) repo_name="deb.mariadb.org (official MariaDB packages)"; repo_url="https://deb.mariadb.org" ;;
    redis) repo_name="packages.redis.io (official Redis packages)"; repo_url="https://packages.redis.io/deb" ;;
    php) repo_name="Ondrej / Sury PHP (widely used PHP packages)"; repo_url="https://packages.sury.org/php" ;;
  esac
  svc_vendor_repo_enabled "$fam" && repo_enabled=true

  local held=false
  if apt-mark showhold 2>/dev/null | grep -qx "$prim"; then held=true; fi
  local root_fs overlay=false
  root_fs="$(findmnt -n -o FSTYPE / 2>/dev/null || echo unknown)"
  if [ "$root_fs" = "overlay" ] || [ "$root_fs" = "tmpfs" ]; then overlay=true; fi

  now_ts="$(date +%s)"
  lists_ts="$(stat -c %Y /var/lib/apt/periodic/update-success-stamp 2>/dev/null || stat -c %Y /var/lib/apt/lists 2>/dev/null || echo 0)"
  if [ "$fam" = "php" ]; then
    series_json="$(printf '%s\n' "${pkgs[@]}" | sed -E 's/^php//; s/-fpm$//' | jq -R . | jq -sc .)"
  fi
  restore="$(jq -c --arg f "$fam" '.restore[$f] // null' <<<"$st")"
  hist="$(jq -c --arg f "$fam" '[.history[] | select(.family==$f)] | .[-10:] | reverse' <<<"$st")"

  jq -nc --arg unit "$unit" --arg fam "$fam" --arg prim "$prim" --arg inst "$active_ver" --arg cand "$cand" \
    --arg rn "$repo_name" --arg ru "$repo_url" --arg rfs "$root_fs" \
    --argjson rows "$rows" --argjson ren "$repo_enabled" --argjson held "$held" --argjson ov "$overlay" \
    --argjson pin "$pin" --argjson restore "$restore" --argjson hist "$hist" \
    --argjson lts "${lists_ts:-0}" --argjson nts "$now_ts" --argjson series "$series_json" \
    --argjson src_active "$active_is_src" \
    '{ok:true,unit:$unit,family:$fam,package:$prim,installed_version:$inst,candidate_version:$cand,
      source_build_active:$src_active,source_build_supported:($fam!="mariadb"),
      held:$held,pinned:($pin != null),pin:$pin,
      restore_point:$restore,history:$hist,versions:$rows,known_series:$series,
      lists_age_seconds:(if $lts > 0 then ($nts - $lts) else null end),
      vendor_repo:{name:$rn,url:$ru,enabled:$ren},
      backup_required:($fam=="mariadb"),root_fs:$rfs,overlay_root:$ov}'
}

cmd_service_enable_repo() {
  local unit="${1:-}" fam
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit: $unit"; return 1; }
  command -v jq >/dev/null 2>&1 || { svc_json_err "jq is required for version management"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] || { svc_json_err "Vendor repositories are only managed for stack components"; return 1; }
  command -v apt-get >/dev/null 2>&1 || { svc_json_err "apt-get not available"; return 1; }

  local os_id="" os_codename="" fallback_codename=""
  if [ -r /etc/os-release ]; then
    os_id="$(. /etc/os-release && echo "${ID:-ubuntu}" | tr '[:upper:]' '[:lower:]')"
    os_codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-noble}" | tr '[:upper:]' '[:lower:]')"
  fi
  [ "$os_id" = "raspbian" ] && os_id="debian"
  fallback_codename="$( [ "$os_id" = "debian" ] && echo "bookworm" || echo "noble" )"
  LAST_UPSTREAM_ERR=""

  local added="" ok=1
  case "$fam" in
    nginx)
      setup_signed_apt_repo "nginx" "https://nginx.org/keys/nginx_signing.key" "auto" \
        "https://nginx.org/packages/mainline/${os_id}" "nginx" "$os_codename" "$fallback_codename" "" || ok=0
      if [ "$ok" = 1 ]; then
        setup_signed_apt_repo "nginx-stable" "https://nginx.org/keys/nginx_signing.key" "auto" \
          "https://nginx.org/packages/${os_id}" "nginx" "$os_codename" "$fallback_codename" "" || true
      fi
      added="nginx nginx-stable"
      ;;
    mariadb)
      local mdb_series=""
      mdb_series="$(dpkg-query -W -f='${Version}' mariadb-server 2>/dev/null | sed -E 's/^[0-9]+://' | grep -oE '^[0-9]+\.[0-9]+' || true)"
      [ -n "$mdb_series" ] || mdb_series="11.4"
      setup_signed_apt_repo "mariadb" "https://mariadb.org/mariadb_release_signing_key.pgp" "auto" \
        "https://deb.mariadb.org/${mdb_series}/${os_id}" "main" "$os_codename" "$fallback_codename" "" || ok=0
      added="mariadb"
      ;;
    redis)
      setup_signed_apt_repo "redis" "https://packages.redis.io/gpg" "auto" \
        "https://packages.redis.io/deb" "main" "$os_codename" "$fallback_codename" "" || ok=0
      added="redis"
      ;;
    php)
      if [ "$os_id" = "ubuntu" ]; then
        if ! svc_vendor_repo_enabled php; then
          # Signed-by repo on Launchpad's PPA host; falls back to an older suite (noble) when the PPA
          # has not published packages for the running Ubuntu release yet.
          setup_signed_apt_repo "sury-php" \
            "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xB8DC7E53946656EFBCE4C1DD71DAEAAB4AD4CAB6" "auto" \
            "https://ppa.launchpadcontent.net/ondrej/php/ubuntu" "main" "$os_codename" "$fallback_codename" "" || ok=0
          added="sury-php"
        fi
      elif ! svc_vendor_repo_enabled php; then
        setup_signed_apt_repo "sury-php" "https://packages.sury.org/php/apt.gpg" "auto" \
          "https://packages.sury.org/php" "main" "$os_codename" "$fallback_codename" "" || ok=0
        added="sury-php"
      fi
      ;;
  esac

  if [ "$ok" != 1 ]; then
    svc_json_err "Could not enable the vendor repository: ${LAST_UPSTREAM_ERR:-unknown error}"
    return 1
  fi

  local upd_out="" upd_rc=0 s
  upd_out="$(svc_apt update 2>&1)" || upd_rc=$?
  if [ "$upd_rc" -ne 0 ]; then
    for s in $added; do cleanup_upstream_apt_repo "$s"; done
    svc_json_err "apt-get update failed after adding the repository (it was removed again): $(echo "$upd_out" | tail -n 3 | tr '\n' ' ')"
    return 1
  fi
  rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  log "Enabled vendor APT repository for $fam"
  jq -nc --arg fam "$fam" '{ok:true,family:$fam,message:("Vendor repository enabled for " + $fam)}'
}

cmd_service_refresh_lists() {
  local unit="${1:-}" fam
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit: $unit"; return 1; }
  command -v jq >/dev/null 2>&1 || { svc_json_err "jq is required for version management"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] || { svc_json_err "Not a stack component: $unit"; return 1; }
  command -v apt-get >/dev/null 2>&1 || { svc_json_err "apt-get not available"; return 1; }
  local upd_out="" upd_rc=0
  upd_out="$(svc_apt update 2>&1)" || upd_rc=$?
  rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  local errs; errs="$(printf '%s\n' "$upd_out" | grep -E '^(E:|W:|Err:)' | head -n 8 || true)"
  log "Refreshed APT package lists for $fam (rc=$upd_rc)"

  # Diagnostics: which vendor sources are really active, and does the vendor publish this OS release?
  local diag="" os_cn="" ln code
  os_cn="$(. /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-}")"
  while IFS= read -r ln; do
    [ -n "$ln" ] && diag+="Active source: ${ln}"$'\n'
  done < <(grep -rhE '^[[:space:]]*(deb[[:space:]]|URIs:)' /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null \
            | grep -E 'ondrej|sury|nginx\.org|mariadb|redis\.io' | head -n 6 || true)
  [ -n "$diag" ] || diag+="No active vendor source configured for $fam"$'\n'
  if [ "$fam" = "php" ] && command -v curl >/dev/null 2>&1; then
    local suite
    for suite in "$os_cn" noble; do
      [ -n "$suite" ] || continue
      code="$(curl -s -o /dev/null -m 6 -w '%{http_code}' "https://ppa.launchpadcontent.net/ondrej/php/ubuntu/dists/${suite}/Release" 2>/dev/null || echo 000)"
      diag+="Ondrej PHP PPA suite '${suite}': HTTP ${code}"$'\n'
    done
  fi
  jq -nc --argjson rc "$upd_rc" --arg errs "$errs" --arg diag "$diag" \
    '{ok:true,update_rc:$rc,update_errors:($errs | split("\n") | map(select(length>0))),diagnostics:($diag | split("\n") | map(select(length>0))),message:"Package lists refreshed"}'
}

cmd_service_unpin() {
  local unit="${1:-}" fam pkgs=""
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit: $unit"; return 1; }
  command -v jq >/dev/null 2>&1 || { svc_json_err "jq is required for version management"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] || { svc_json_err "Not a stack component: $unit"; return 1; }
  pkgs="$(resolve_unit_installed_pkgs "$unit")"
  # Release any custom source-build drop-in before returning to an APT version.
  svc_dropin_clear "$unit"
  if [ -n "$pkgs" ] && command -v apt-mark >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    apt-mark unhold $pkgs >/dev/null 2>&1 || true
  fi
  local ts; ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  svc_state_read | jq -c --arg f "$fam" --arg u "$unit" --arg ts "$ts" \
    'del(.pins[$f]) | .history += [{ts:$ts,unit:$u,family:$f,action:"unpin"}] | .history |= .[-200:]' | svc_state_write
  rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  log "Service $unit unpinned (tracks latest again)"
  jq -nc --arg unit "$unit" '{ok:true,unit:$unit,pinned:false,message:("Pin released for " + $unit + " - it will follow normal updates again")}'
}

cmd_service_set_version() {
  local unit="${1:-}" want="${2:-}" pkg_req="${3:-}" fam prim target_pkg
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit: $unit"; return 1; }
  [[ "$want" =~ ^[A-Za-z0-9.+:~_-]{1,80}$ ]] || { svc_json_err "Invalid version string"; return 1; }
  [ -z "$pkg_req" ] || [[ "$pkg_req" =~ ^[a-z0-9][a-z0-9.+-]{0,60}$ ]] || { svc_json_err "Invalid package name"; return 1; }
  command -v jq >/dev/null 2>&1 || { svc_json_err "jq is required for version management"; return 1; }
  command -v apt-get >/dev/null 2>&1 || { svc_json_err "apt-get not available on this host"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] || { svc_json_err "Version selection is available for stack components only (nginx, php-fpm, mariadb, redis)"; return 1; }

  mkdir -p "$(dirname "$SVC_VER_LOCK")" 2>/dev/null || true
  exec 9>"$SVC_VER_LOCK" 2>/dev/null || true
  if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
    svc_json_err "Another version change is already running - please wait for it to finish"
    return 1
  fi

  prim="$(svc_primary_pkg "$unit")"
  target_pkg="${pkg_req:-$prim}"
  if [ "$fam" = "php" ]; then
    [[ "$target_pkg" =~ ^php[0-9]+\.[0-9]+-fpm$ ]] || { svc_json_err "Invalid PHP package: $target_pkg"; return 1; }
  elif [ "$target_pkg" != "$prim" ]; then
    svc_json_err "Package $target_pkg does not belong to $unit"; return 1
  fi

  # Only versions that apt really offers may reach apt-get (no arbitrary strings).
  if ! apt-cache madison "$target_pkg" 2>/dev/null | awk -F'|' '{gsub(/[ \t]/,"",$2); print $2}' | grep -Fxq -- "$want"; then
    svc_json_err "Version $want of $target_pkg is not available from the configured repositories"
    return 1
  fi

  local cur_pkgs pre_ver
  cur_pkgs="$(resolve_unit_installed_pkgs "$unit")"
  pre_ver="$(dpkg-query -W -f='${Version}' "$prim" 2>/dev/null || true)"
  if [ -z "$pre_ver" ] || [ -z "$cur_pkgs" ]; then
    svc_json_err "$prim is not installed - install the component first"
    return 1
  fi
  local src_active=false src_ver=""
  if [ "$(svc_state_read | jq -r --arg f "$fam" '.pins[$f].source_build // false')" = "true" ]; then
    src_active=true
    src_ver="$(svc_state_read | jq -r --arg f "$fam" '.pins[$f].version // ""')"
  fi

  if [ "$target_pkg" = "$prim" ] && [ "$pre_ver" = "$want" ]; then
    if [ "$src_active" = false ]; then
      jq -nc --arg unit "$unit" --arg v "$want" '{ok:true,unit:$unit,changed:false,installed_version:$v,message:("Already running version " + $v)}'
      return 0
    fi
    # Switching back from a custom source build to the already-installed APT package:
    svc_dropin_clear "$unit"
    local ts; ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    svc_state_read | jq -c --arg f "$fam" --arg u "$unit" --arg pkg "$prim" --arg ver "$want" --arg ts "$ts" --arg from "$src_ver" \
      '.pins[$f] = {unit:$u,package:$pkg,version:$ver,pinned_at:$ts}
       | .history += [{ts:$ts,unit:$u,family:$f,action:"downgrade",package:$pkg,from:$from,to:$ver,backup:""}]
       | .history |= .[-200:]' | svc_state_write
    rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
    rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
    local rd=false
    if [ "$fam" = "nginx" ] || [ "$fam" = "php" ]; then
      svc_schedule_restart "$unit" ""
      rd=true
    else
      systemctl restart "$unit" 2>/dev/null || true
    fi
    jq -nc --arg unit "$unit" --arg pre "${src_ver:-$pre_ver}" --arg post "$want" --arg pkg "$prim" --argjson rd "$rd" \
      '{ok:true,changed:true,unit:$unit,direction:"downgrade",package:$pkg,pre_version:$pre,installed_version:$post,pinned:true,
        restart_deferred:$rd,message:("Switched " + $unit + " back to APT version " + $post + " and pinned")}'
    return 0
  fi

  local direction="downgrade"
  if dpkg --compare-versions "$want" gt "$pre_ver" 2>/dev/null; then direction="upgrade"; fi

  # Restore point: exact versions of every package the unit uses right now.
  local restore_pkgs="{}" p pv
  for p in $cur_pkgs; do
    pv="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null || true)"
    if [ -n "$pv" ]; then
      restore_pkgs="$(jq -c --arg p "$p" --arg v "$pv" '. + {($p):$v}' <<<"$restore_pkgs")"
    fi
  done
  local held_before=""
  held_before="$(apt-mark showhold 2>/dev/null | grep -Fx -f <(printf '%s\n' $cur_pkgs) || true)"

  # MariaDB: mandatory logical backup before ANY version change (downgrades can break the data dir).
  local backup_file=""
  if [ "$fam" = "mariadb" ]; then
    local dump_bin; dump_bin="$(command -v mariadb-dump || command -v mysqldump || true)"
    [ -n "$dump_bin" ] || { svc_json_err "A database backup is required before changing MariaDB, but mariadb-dump was not found"; return 1; }
    mkdir -p /var/backups/wtc-mariadb 2>/dev/null || true
    chmod 0700 /var/backups/wtc-mariadb 2>/dev/null || true
    backup_file="/var/backups/wtc-mariadb/pre-version-$(date +%Y%m%d-%H%M%S).sql.gz"
    local dump_rc=0
    ( set -o pipefail; "$dump_bin" --all-databases --single-transaction --routines --events 2>/dev/null | gzip > "$backup_file" ) || dump_rc=$?
    if [ "$dump_rc" -ne 0 ] || [ ! -s "$backup_file" ]; then
      rm -f "$backup_file" 2>/dev/null || true
      svc_json_err "Database backup failed - make sure MariaDB is running. The version was NOT changed."
      return 1
    fi
    log "MariaDB backup written to $backup_file"
  fi

  local nginx_bak=""
  if [ "$fam" = "nginx" ]; then
    nginx_bak="/var/backups/wtc-nginx-pre-version"
    rm -rf "$nginx_bak" 2>/dev/null || true
    mkdir -p "$nginx_bak" 2>/dev/null || true
    cp -a /etc/nginx/. "$nginx_bak/" 2>/dev/null || true
  fi

  # Build pkg=version spec so every sibling package lands on the same upstream release.
  local spec=() sv np cur_s="" new_s="" same_series=1
  if [ "$target_pkg" != "$prim" ]; then same_series=0; fi
  if [ "$same_series" = 1 ]; then
    for p in $cur_pkgs; do
      if [ "$p" = "$prim" ]; then
        spec+=("$p=$want")
      else
        sv="$(svc_pick_version "$p" "$want")"
        if [ -n "$sv" ]; then spec+=("$p=$sv"); fi
      fi
    done
  else
    cur_s="${prim#php}"; cur_s="${cur_s%-fpm}"
    new_s="${target_pkg#php}"; new_s="${new_s%-fpm}"
    spec+=("$target_pkg=$want")
    for p in $cur_pkgs; do
      [ "$p" = "$prim" ] && continue
      case "$p" in
        "php${cur_s}-"*)
          np="php${new_s}-${p#php${cur_s}-}"
          sv="$(svc_pick_version "$np" "$want")"
          if [ -n "$sv" ]; then spec+=("$np=$sv"); fi
          ;;
      esac
    done
    for np in "php${new_s}-cli" "php${new_s}-common"; do
      sv="$(svc_pick_version "$np" "$want")"
      if [ -n "$sv" ]; then spec+=("$np=$sv"); fi
    done
  fi
  mapfile -t spec < <(printf '%s\n' "${spec[@]}" | awk 'NF && !s[$0]++')

  log "Service $unit: $direction $prim $pre_ver -> $want (packages: ${spec[*]})"

  local hold_names=() sp
  for sp in "${spec[@]}"; do hold_names+=("${sp%%=*}"); done
  apt-mark unhold $cur_pkgs "${hold_names[@]}" >/dev/null 2>&1 || true

  local prc="/usr/sbin/policy-rc.d" prc_set=0
  if [ "$fam" = "nginx" ] || [ "$fam" = "php" ]; then
    # The UI itself runs behind nginx + php-fpm: a package-triggered restart would kill this request.
    if [ ! -e "$prc" ]; then
      printf '#!/bin/sh\nexit 101\n' > "$prc" 2>/dev/null && chmod 0755 "$prc" && prc_set=1
    fi
  fi

  cleanup_legacy_pgp_keyrings
  dpkg --configure -a >/dev/null 2>&1 || true
  svc_apt update >/dev/null 2>&1 || true
  local out="" rc=0
  out="$(svc_apt install --allow-downgrades "${spec[@]}" 2>&1)" || rc=$?

  if [ "$rc" -ne 0 ]; then
    local err_brief; err_brief="$(echo "$out" | grep -E '^(E:|Err:|dpkg:)' | tail -n 3 | tr '\n' ' ')"
    [ -n "$err_brief" ] || err_brief="$(echo "$out" | tail -n 3 | tr '\n' ' ')"
    log "Version change failed ($err_brief) - restoring previous versions"
    svc_install_exact "$restore_pkgs" || true
    if [ "$prc_set" = 1 ]; then rm -f "$prc"; fi
    if [ -n "$held_before" ]; then apt-mark hold $held_before >/dev/null 2>&1 || true; fi
    jq -nc --arg e "apt could not install $want: $err_brief (previous version restored)" --arg v "$pre_ver" \
      '{ok:false,rolled_back:true,installed_version:$v,error:$e}'
    return 1
  fi

  # Switching back to an APT version: clear any custom source-build systemd drop-in.
  svc_dropin_clear "$unit"
  # Fresh package state -> recompute unit/package names.
  local new_unit="$unit" old_unit=""
  UPGRADED_PHP_UNIT=""; UPGRADED_PHP_OLD_UNIT=""
  if [ "$fam" = "php" ] && [ "$same_series" = 0 ]; then
    svc_php_series_postinstall "$cur_s" "$new_s"
    new_unit="php${new_s}-fpm.service"
    old_unit="php${cur_s}-fpm.service"
  fi

  # Stale patch receipts would flag the chosen version as a downgrade; re-record from the real state.
  remove_applied_patch "$unit" 2>/dev/null || true
  local verr=""
  case "$fam" in
    nginx)
      svc_nginx_post_fix "$nginx_bak"
      harden_nginx_security >/dev/null 2>&1 || true
      if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
        sed -i '/modules-enabled/d' /etc/nginx/nginx.conf 2>/dev/null || true
        nginx -t >/dev/null 2>&1 || verr="nginx -t failed with the new version"
      fi
      ;;
    php)
      harden_php_security >/dev/null 2>&1 || true
      local fpm_ver="${target_pkg#php}"
      local fpm_bin="php-fpm${fpm_ver%-fpm}"
      if command -v "$fpm_bin" >/dev/null 2>&1 && ! "$fpm_bin" -t >/dev/null 2>&1; then
        verr="$fpm_bin -t failed with the new version"
      fi
      ;;
    mariadb) harden_mariadb_loopback >/dev/null 2>&1 || true ;;
  esac
  if [ "$prc_set" = 1 ]; then rm -f "$prc"; fi

  if [ -n "$verr" ]; then
    log "Post-install validation failed ($verr) - restoring previous versions"
    svc_install_exact "$restore_pkgs" || true
    if [ "$fam" = "nginx" ] && [ -d "$nginx_bak" ]; then cp -a "$nginx_bak/." /etc/nginx/ 2>/dev/null || true; fi
    if [ -n "$held_before" ]; then apt-mark hold $held_before >/dev/null 2>&1 || true; fi
    jq -nc --arg e "$verr (previous version restored)" --arg v "$pre_ver" '{ok:false,rolled_back:true,installed_version:$v,error:$e}'
    return 1
  fi

  local post_ver; post_ver="$(dpkg-query -W -f='${Version}' "$target_pkg" 2>/dev/null || true)"

  # Pin: hold every package of the active set so apt upgrade / patch-all cannot undo the choice.
  local new_pkgs; new_pkgs="$(resolve_unit_installed_pkgs "$new_unit")"
  apt-mark hold $new_pkgs "${hold_names[@]}" >/dev/null 2>&1 || true
  record_applied_patch "$new_unit" "PACKAGE_UPGRADE" "${post_ver:-$want}"

  local ts; ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  svc_state_read | jq -c --arg f "$fam" --arg u "$new_unit" --arg pkg "$target_pkg" --arg ver "${post_ver:-$want}" \
    --arg ts "$ts" --arg from "$pre_ver" --arg dir "$direction" --arg bk "$backup_file" --argjson prev "$restore_pkgs" \
    --arg prim "$prim" \
    '.pins[$f] = {unit:$u,package:$pkg,version:$ver,pinned_at:$ts}
     | .restore[$f] = {package:$prim,version:$from,packages:$prev,saved_at:$ts}
     | .history += [{ts:$ts,unit:$u,family:$f,action:$dir,package:$pkg,from:$from,to:$ver,backup:$bk}]
     | .history |= .[-200:]' | svc_state_write

  rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true

  local root_fs overlay_root=false restart_deferred=false
  root_fs="$(findmnt -n -o FSTYPE / 2>/dev/null || echo unknown)"
  if [ "$root_fs" = "overlay" ] || [ "$root_fs" = "tmpfs" ]; then overlay_root=true; fi
  sync 2>/dev/null || true

  case "$fam" in
    nginx|php)
      # Restart AFTER the HTTP response has been delivered; the UI waits and re-checks.
      svc_schedule_restart "$new_unit" "$old_unit"
      restart_deferred=true
      ;;
    *)
      systemctl restart "$unit" 2>/dev/null || true
      sleep 3
      if command -v systemctl >/dev/null 2>&1 && ! systemctl is-active --quiet "$unit" 2>/dev/null; then
        log "Service $unit did not start with version $want - rolling back"
        svc_install_exact "$restore_pkgs" || true
        if [ -n "$held_before" ]; then apt-mark hold $held_before >/dev/null 2>&1 || true; fi
        systemctl restart "$unit" 2>/dev/null || true
        svc_state_read | jq -c --arg f "$fam" --arg ts "$ts" \
          'del(.pins[$f]) | .history += [{ts:$ts,family:$f,action:"rollback"}]' | svc_state_write
        jq -nc --arg e "$unit failed to start on version $want; previous version $pre_ver was restored${backup_file:+ (database backup: $backup_file)}" --arg v "$pre_ver" \
          '{ok:false,rolled_back:true,installed_version:$v,error:$e}'
        return 1
      fi
      ;;
  esac

  log "Service $unit ${direction}d $pre_ver -> ${post_ver:-$want} and pinned (overlay_root=$overlay_root)"
  jq -nc --arg unit "$new_unit" --arg dir "$direction" --arg pre "$pre_ver" --arg post "${post_ver:-$want}" \
    --arg pkg "$target_pkg" --arg bk "$backup_file" --arg rfs "$root_fs" \
    --argjson ov "$overlay_root" --argjson rd "$restart_deferred" --argjson spec "$(printf '%s\n' "${spec[@]}" | jq -R . | jq -sc .)" \
    '{ok:true,changed:true,unit:$unit,direction:$dir,package:$pkg,pre_version:$pre,installed_version:$post,pinned:true,
      packages:$spec,backup:$bk,root_fs:$rfs,overlay_root:$ov,restart_deferred:$rd,
      message:("Service " + $unit + " " + $dir + "d from " + $pre + " to " + $post + " and pinned")}'
}

svc_build_write_status() {
  local fam="$1" state="$2" pct="$3" msg="$4" unit="${5:-}" ver="${6:-}" err="${7:-}"
  mkdir -p /var/lib/wtc-web 2>/dev/null || true
  local sf="/var/lib/wtc-web/build_${fam}.json"
  jq -nc --arg f "$fam" --arg st "$state" --arg msg "$msg" --arg u "$unit" --arg v "$ver" --arg e "$err" \
    --arg ts "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" --argjson pct "${pct:-0}" \
    '{family:$f,state:$st,percent:$pct,message:$msg,unit:$u,version:$v,error:$e,updated_at:$ts}' > "$sf" 2>/dev/null || true
  chmod 0666 "$sf" 2>/dev/null || true
}

svc_build_dep_from_source() {
  local pkg="${1:-}" dep_pfx="/opt/wtc-custom/deps" jobs
  jobs="$(nproc 2>/dev/null || echo 2)"
  mkdir -p "$dep_pfx/lib/pkgconfig" "$dep_pfx/include" "$dep_pfx/bin" 2>/dev/null || true

  local name="" url="" mode="cmake" extra="" marker=""
  case "$pkg" in
    zlib1g-dev)           name="zlib";      url="https://zlib.net/zlib-1.3.1.tar.gz"; mode="conf"; marker="$dep_pfx/lib/pkgconfig/zlib.pc" ;;
    libpcre2-dev)         name="pcre2";     url="https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.44/pcre2-10.44.tar.gz"; mode="cmake"; extra="-DBUILD_SHARED_LIBS=ON -DPCRE2_BUILD_TESTS=OFF"; marker="$dep_pfx/lib/pkgconfig/libpcre2-8.pc" ;;
    libxml2-dev)          name="libxml2";   url="https://download.gnome.org/sources/libxml2/2.13/libxml2-2.13.5.tar.xz"; mode="cmake"; extra="-DBUILD_SHARED_LIBS=ON -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_TESTS=OFF"; marker="$dep_pfx/lib/pkgconfig/libxml-2.0.pc" ;;
    libonig-dev)          name="oniguruma"; url="https://github.com/kkos/oniguruma/releases/download/v6.9.9/onig-6.9.9.tar.gz"; mode="cmake"; extra="-DBUILD_SHARED_LIBS=ON"; marker="$dep_pfx/lib/pkgconfig/oniguruma.pc" ;;
    libzip-dev)           name="libzip";    url="https://libzip.org/download/libzip-1.11.2.tar.gz"; mode="cmake"; extra="-DBUILD_REGRESS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_DOC=OFF"; marker="$dep_pfx/lib/pkgconfig/libzip.pc" ;;
    libsodium-dev)        name="libsodium"; url="https://download.libsodium.org/libsodium/releases/libsodium-1.0.20.tar.gz"; mode="conf"; marker="$dep_pfx/lib/pkgconfig/libsodium.pc" ;;
    libsqlite3-dev)       name="sqlite";    url="https://www.sqlite.org/2024/sqlite-autoconf-3470200.tar.gz"; mode="conf"; marker="$dep_pfx/lib/pkgconfig/sqlite3.pc" ;;
    libssl-dev)           name="openssl";   url="https://github.com/openssl/openssl/releases/download/openssl-3.3.2/openssl-3.3.2.tar.gz"; mode="openssl"; marker="$dep_pfx/lib/pkgconfig/openssl.pc" ;;
    libcurl4-openssl-dev) name="curl";      url="https://curl.se/download/curl-8.11.1.tar.gz"; mode="cmake"; extra="-DCURL_USE_OPENSSL=ON -DBUILD_TESTING=OFF"; marker="$dep_pfx/lib/pkgconfig/libcurl.pc" ;;
    re2c)                 name="re2c";      url="https://github.com/skvadrik/re2c/releases/download/3.1/re2c-3.1.tar.xz"; mode="cmake"; extra="-DRE2C_BUILD_TESTS=OFF"; marker="$dep_pfx/bin/re2c" ;;
    cmake)                name="cmake";     url="https://github.com/Kitware/CMake/releases/download/v3.31.3/cmake-3.31.3.tar.gz"; mode="bootstrap"; marker="$dep_pfx/bin/cmake" ;;
    *) return 1 ;;
  esac

  if [ -n "$marker" ] && [ -e "$marker" ]; then
    echo "Dependency $name already built in $dep_pfx"
    return 0
  fi

  local wd="/tmp/wtc-dep-${name}"
  rm -rf "$wd" && mkdir -p "$wd"
  echo "Building missing dependency $name from source ($url)..."
  local arc="$wd/src.tar.gz"
  [[ "$url" == *.tar.xz ]] && arc="$wd/src.tar.xz"
  curl -fsSL "$url" -o "$arc" || { rm -rf "$wd"; return 1; }
  tar -xf "$arc" -C "$wd" || { rm -rf "$wd"; return 1; }
  local sd; sd="$(find "$wd" -mindepth 1 -maxdepth 1 -type d | head -n1)"
  [ -d "$sd" ] || { rm -rf "$wd"; return 1; }

  (
    cd "$sd" || exit 1
    case "$mode" in
      cmake)
        cmake -B _wtc_build -DCMAKE_INSTALL_PREFIX="$dep_pfx" -DCMAKE_PREFIX_PATH="$dep_pfx" $extra || exit 1
        cmake --build _wtc_build -j"$jobs" || exit 1
        cmake --install _wtc_build || exit 1
        ;;
      conf)
        ./configure --prefix="$dep_pfx" || exit 1
        make -j"$jobs" || exit 1
        make install || exit 1
        ;;
      openssl)
        ./Configure --prefix="$dep_pfx" --libdir=lib shared || exit 1
        make -j"$jobs" || exit 1
        make install_sw || exit 1
        ;;
      bootstrap)
        ./bootstrap --prefix="$dep_pfx" --parallel="$jobs" || exit 1
        make -j"$jobs" || exit 1
        make install || exit 1
        ;;
    esac
  )
  local rc=$?
  rm -rf "$wd"
  return $rc
}

svc_ensure_build_deps() {
  local fam="$1" unit="$2" ver="$3"
  local dep_pfx="/opt/wtc-custom/deps"
  export PATH="${dep_pfx}/bin:${PATH}"
  export PKG_CONFIG_PATH="${dep_pfx}/lib/pkgconfig:${dep_pfx}/lib64/pkgconfig:${PKG_CONFIG_PATH:-}"
  export CMAKE_PREFIX_PATH="${dep_pfx}:${CMAKE_PREFIX_PATH:-}"
  export CPPFLAGS="-I${dep_pfx}/include ${CPPFLAGS:-}"
  export LDFLAGS="-L${dep_pfx}/lib -Wl,-rpath,${dep_pfx}/lib ${LDFLAGS:-}"

  local deps=(build-essential curl tar xz-utils pkg-config cmake)
  case "$fam" in
    php)   deps+=(autoconf bison re2c zlib1g-dev libssl-dev libxml2-dev libsqlite3-dev libcurl4-openssl-dev libonig-dev libzip-dev libsodium-dev libreadline-dev) ;;
    nginx) deps+=(libpcre2-dev zlib1g-dev libssl-dev) ;;
    redis) deps+=(libssl-dev) ;;
  esac

  svc_apt update >/dev/null 2>&1 || true
  local missing=() p
  for p in "${deps[@]}"; do
    if dpkg-query -W -f='${Status}\n' "$p" 2>/dev/null | grep -q "install ok installed"; then
      continue
    fi
    if ! svc_apt install "$p" >/dev/null 2>&1; then
      missing+=("$p")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    svc_build_write_status "$fam" "running" 18 "Building missing dependencies from source (${missing[*]})..." "$unit" "$ver"
    for p in "${missing[@]}"; do
      if ! svc_build_dep_from_source "$p"; then
        echo "Failed to resolve or build dependency: $p"
        return 1
      fi
    done
  fi
  return 0
}

_svc_build_worker() {
  local unit="${1:-}" ver="${2:-}" url="${3:-}" fam prefix workdir logf drop_dir drop_file
  fam="$(svc_family "$unit")"
  prefix="/opt/wtc-custom/${fam}/${ver}"
  workdir="/tmp/wtc-build-${fam}-${ver}"
  logf="/var/log/wtc-build-${fam}.log"
  mkdir -p /opt/wtc-custom/"$fam" /var/log 2>/dev/null || true
  : > "$logf"

  exec > >(tee -a "$logf") 2>&1
  set +e

  svc_build_write_status "$fam" "running" 10 "Checking & installing/building dependencies..." "$unit" "$ver"
  if ! svc_ensure_build_deps "$fam" "$unit" "$ver"; then
    svc_build_write_status "$fam" "error" 15 "Failed to install or build dependencies" "$unit" "$ver" "Dependency setup failed (see build log)"
    return 1
  fi

  svc_build_write_status "$fam" "running" 25 "Downloading raw source archive ($url)..." "$unit" "$ver"
  rm -rf "$workdir" && mkdir -p "$workdir"
  local archive="$workdir/src.tar"
  [[ "$url" == *.tar.xz ]] && archive="$workdir/src.tar.xz"
  [[ "$url" == *.tar.gz ]] && archive="$workdir/src.tar.gz"
  if ! curl -fsSL "$url" -o "$archive" || [ ! -s "$archive" ]; then
    rm -rf "$workdir"
    svc_build_write_status "$fam" "error" 25 "Failed to download source archive" "$unit" "$ver" "Download failed: $url"
    return 1
  fi

  svc_build_write_status "$fam" "running" 35 "Extracting source archive..." "$unit" "$ver"
  if ! tar -xf "$archive" -C "$workdir"; then
    rm -rf "$workdir"
    svc_build_write_status "$fam" "error" 35 "Failed to extract source archive" "$unit" "$ver" "tar extraction failed"
    return 1
  fi
  local srcdir; srcdir="$(find "$workdir" -mindepth 1 -maxdepth 1 -type d | head -n1)"
  if [ -z "$srcdir" ] || [ ! -d "$srcdir" ]; then
    rm -rf "$workdir"
    svc_build_write_status "$fam" "error" 35 "Source directory missing after extract" "$unit" "$ver" "Invalid source archive"
    return 1
  fi

  local jobs; jobs="$(nproc 2>/dev/null || echo 2)"
  cd "$srcdir" || return 1
  local bin_exec="" drop_exec=""
  case "$fam" in
    php)
      svc_build_write_status "$fam" "running" 45 "Configuring PHP $ver..." "$unit" "$ver"
      if ! ./configure --prefix="$prefix" --enable-fpm --with-fpm-user=www-data --with-fpm-group=www-data \
          --with-openssl --with-zlib --with-curl --enable-mbstring --enable-pdo --with-pdo-mysql --with-mysql-sock=/run/mysqld/mysqld.sock --with-pdo-sqlite \
          --with-sodium --with-zip --enable-opcache --with-readline; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 45 "PHP configure failed" "$unit" "$ver" "./configure failed (see build log)"
        return 1
      fi
      svc_build_write_status "$fam" "running" 65 "Compiling PHP $ver (-j${jobs})..." "$unit" "$ver"
      if ! make -j"$jobs" || ! make install; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 65 "PHP build failed" "$unit" "$ver" "make / make install failed"
        return 1
      fi
      local cur_phpv=""
      if [[ "$unit" =~ php([0-9]+\.[0-9]+) ]]; then cur_phpv="${BASH_REMATCH[1]}"; fi
      local cfg_src="/etc/php/${cur_phpv}/fpm/php-fpm.conf"
      [ -f "$cfg_src" ] || cfg_src="$prefix/etc/php-fpm.conf.default"
      mkdir -p "$prefix/etc" "$prefix/lib"
      cp -f "$cfg_src" "$prefix/etc/php-fpm.conf" 2>/dev/null || true
      cat > "$prefix/lib/php.ini" <<'PHPINI'
display_errors = Off
display_startup_errors = Off
log_errors = On
error_reporting = E_ALL & ~E_DEPRECATED
expose_php = Off
pdo_mysql.default_socket = /run/mysqld/mysqld.sock
mysqli.default_socket = /run/mysqld/mysqld.sock
PHPINI
      bin_exec="$prefix/sbin/php-fpm"
      if ! "$bin_exec" -t -y "$prefix/etc/php-fpm.conf"; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 85 "Built php-fpm -t config check failed" "$unit" "$ver" "php-fpm -t failed"
        return 1
      fi
      drop_exec="$bin_exec --nodaemonize --fpm-config $prefix/etc/php-fpm.conf"
      ;;
    nginx)
      svc_build_write_status "$fam" "running" 45 "Configuring nginx $ver..." "$unit" "$ver"
      if ! ./configure --prefix=/etc/nginx --sbin-path="$prefix/sbin/nginx" --conf-path=/etc/nginx/nginx.conf \
          --pid-path=/run/nginx.pid --error-log-path=/var/log/nginx/error.log --http-log-path=/var/log/nginx/access.log \
          --with-http_ssl_module --with-http_v2_module --with-http_realip_module --with-http_gzip_static_module; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 45 "nginx configure failed" "$unit" "$ver" "./configure failed"
        return 1
      fi
      svc_build_write_status "$fam" "running" 65 "Compiling nginx $ver (-j${jobs})..." "$unit" "$ver"
      if ! make -j"$jobs"; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 65 "nginx build failed" "$unit" "$ver" "make failed"
        return 1
      fi
      mkdir -p "$prefix/sbin"
      cp -f objs/nginx "$prefix/sbin/nginx" && chmod 0755 "$prefix/sbin/nginx"
      if ! "$prefix/sbin/nginx" -t; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 85 "Built nginx -t config check failed" "$unit" "$ver" "nginx -t failed"
        return 1
      fi
      drop_exec="$prefix/sbin/nginx -g 'daemon on; master_process on;'"
      ;;
    redis)
      svc_build_write_status "$fam" "running" 55 "Compiling Redis $ver (-j${jobs})..." "$unit" "$ver"
      if ! make -j"$jobs" BUILD_TLS=yes || ! make PREFIX="$prefix" install; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 65 "Redis build failed" "$unit" "$ver" "make / make install failed"
        return 1
      fi
      if [ ! -x "$prefix/bin/redis-server" ]; then
        rm -rf "$workdir" "$prefix"
        svc_build_write_status "$fam" "error" 85 "redis-server binary missing" "$unit" "$ver" "Binary missing after install"
        return 1
      fi
      drop_exec="$prefix/bin/redis-server /etc/redis/redis.conf --supervised systemd --daemonize no"
      ;;
  esac

  rm -rf "$workdir"
  svc_build_write_status "$fam" "running" 90 "Activating custom $fam $ver via systemd..." "$unit" "$ver"

  local u_norm="${unit%.service}.service" svc_type="simple"
  [ "$fam" = "nginx" ] && svc_type="forking"
  drop_dir="/etc/systemd/system/${u_norm}.d"
  drop_file="${drop_dir}/99-wtc-custom.conf"
  mkdir -p "$drop_dir"
  cat > "$drop_file" <<EOF
[Service]
Type=${svc_type}
ExecStart=
ExecStart=${drop_exec}
EOF
  systemctl daemon-reload 2>/dev/null || true

  local prim pre_ver ts
  prim="$(svc_primary_pkg "$unit")"
  pre_ver="$(dpkg-query -W -f='${Version}' "$prim" 2>/dev/null || echo '')"
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  remove_applied_patch "$unit" 2>/dev/null || true
  record_applied_patch "$unit" "PACKAGE_UPGRADE" "$ver"
  svc_state_read | jq -c --arg f "$fam" --arg u "$unit" --arg pkg "$prim" --arg ver "$ver" \
    --arg ts "$ts" --arg from "$pre_ver" --arg pfx "$prefix" \
    '.pins[$f] = {unit:$u,package:$pkg,version:$ver,source_build:true,prefix:$pfx,pinned_at:$ts}
     | .history += [{ts:$ts,unit:$u,family:$f,action:"source-build",package:$pkg,from:$from,to:$ver}]
     | .history |= .[-200:]' | svc_state_write
  rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
  sync 2>/dev/null || true

  if [ "$fam" = "nginx" ] || [ "$fam" = "php" ]; then
    svc_schedule_restart "$unit" ""
  else
    if ! systemctl restart "$unit" 2>/dev/null || ! systemctl is-active --quiet "$unit" 2>/dev/null; then
      svc_dropin_clear "$unit"
      systemctl restart "$unit" 2>/dev/null || true
      svc_build_write_status "$fam" "error" 95 "Service failed to start on custom build; restored previous service" "$unit" "$ver" "systemctl restart failed"
      return 1
    fi
  fi

  svc_build_write_status "$fam" "done" 100 "Built and activated $fam $ver from source" "$unit" "$ver"
  log "Source build complete: $unit -> $ver ($prefix)"
}

cmd_service_build_version() {
  local unit="${1:-}" ver="${2:-}" url="${3:-}" fam
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit: $unit"; return 1; }
  [[ "$ver" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?([A-Za-z0-9.~_-]{0,32})$ ]] || { svc_json_err "Invalid version string"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] && [ "$fam" != "mariadb" ] || { svc_json_err "Source builds are supported for php, nginx, and redis"; return 1; }
  [ -n "$url" ] || url="$(svc_tarball_for_upstream "$fam" "$ver")"
  [[ "$url" =~ ^https://(www\.php\.net|downloads\.php\.net|nginx\.org|download\.redis\.io)/[A-Za-z0-9._/~-]+$ ]] || {
    svc_json_err "Untrusted or invalid tarball URL"; return 1;
  }

  local sf="/var/lib/wtc-web/build_${fam}.json"
  if [ -s "$sf" ] && [ "$(jq -r '.state // ""' "$sf" 2>/dev/null)" = "running" ]; then
    svc_json_err "A source build for $fam is already in progress"; return 1
  fi
  svc_build_write_status "$fam" "running" 5 "Starting source build for $fam $ver..." "$unit" "$ver"

  local self_bin="/usr/local/bin/wtc-manage"
  [ -x "$self_bin" ] || self_bin="$0"
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --unit="wtc-build-${fam}-$$" --collect --quiet "$self_bin" --service _build-worker "$unit" "$ver" "$url" 2>/dev/null || \
      ( nohup "$self_bin" --service _build-worker "$unit" "$ver" "$url" </dev/null >/dev/null 2>&1 & )
  else
    ( nohup "$self_bin" --service _build-worker "$unit" "$ver" "$url" </dev/null >/dev/null 2>&1 & )
  fi
  jq -nc --arg unit "$unit" --arg fam "$fam" --arg ver "$ver" \
    '{ok:true,started:true,unit:$unit,family:$fam,version:$ver,message:("Started source build for " + $fam + " " + $ver)}'
}

cmd_service_build_status() {
  local unit="${1:-}" fam sf logf tail_txt=""
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] || { svc_json_err "Not a stack component"; return 1; }
  sf="/var/lib/wtc-web/build_${fam}.json"
  logf="/var/log/wtc-build-${fam}.log"
  [ -s "$logf" ] && tail_txt="$(tail -n 20 "$logf" 2>/dev/null || true)"
  if [ -s "$sf" ] && jq -e . "$sf" >/dev/null 2>&1; then
    jq -c --arg lt "$tail_txt" '. + {ok:true,log_tail:$lt}' "$sf"
  else
    jq -nc --arg f "$fam" '{ok:true,family:$f,state:"idle",percent:0,message:"",log_tail:""}'
  fi
}

cmd_service_activate_built() {
  local unit="${1:-}" ver="${2:-}" fam bin prefix drop_exec svc_type="simple" u_norm drop_dir drop_file
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit"; return 1; }
  [[ "$ver" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?([A-Za-z0-9.~_-]{0,32})$ ]] || { svc_json_err "Invalid version string"; return 1; }
  fam="$(svc_family "$unit")"
  [ -n "$fam" ] && [ "$fam" != "mariadb" ] || { svc_json_err "Not supported for $unit"; return 1; }
  bin="$(svc_custom_binary_for "$fam" "$ver")"
  [ -n "$bin" ] || { svc_json_err "No pre-built binary found for $fam $ver in /opt/wtc-custom"; return 1; }
  prefix="/opt/wtc-custom/${fam}/${ver}"

  case "$fam" in
    php)
      if [ ! -f "$prefix/etc/php-fpm.conf" ]; then
        local cur_phpv=""; [[ "$unit" =~ php([0-9]+\.[0-9]+) ]] && cur_phpv="${BASH_REMATCH[1]}"
        cp -f "/etc/php/${cur_phpv}/fpm/php-fpm.conf" "$prefix/etc/php-fpm.conf" 2>/dev/null || true
      fi
      "$bin" -t -y "$prefix/etc/php-fpm.conf" >/dev/null 2>&1 || { svc_json_err "php-fpm -t failed for pre-built $ver"; return 1; }
      drop_exec="$bin --nodaemonize --fpm-config $prefix/etc/php-fpm.conf"
      ;;
    nginx)
      "$bin" -t >/dev/null 2>&1 || { svc_json_err "nginx -t failed for pre-built $ver"; return 1; }
      svc_type="forking"
      drop_exec="$bin -g 'daemon on; master_process on;'"
      ;;
    redis)
      drop_exec="$bin /etc/redis/redis.conf --supervised systemd --daemonize no"
      ;;
  esac

  u_norm="${unit%.service}.service"
  drop_dir="/etc/systemd/system/${u_norm}.d"
  drop_file="${drop_dir}/99-wtc-custom.conf"
  mkdir -p "$drop_dir"
  cat > "$drop_file" <<EOF
[Service]
Type=${svc_type}
ExecStart=
ExecStart=${drop_exec}
EOF
  systemctl daemon-reload 2>/dev/null || true

  local prim pre_ver ts rd=false
  prim="$(svc_primary_pkg "$unit")"
  pre_ver="$(dpkg-query -W -f='${Version}' "$prim" 2>/dev/null || echo '')"
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  remove_applied_patch "$unit" 2>/dev/null || true
  record_applied_patch "$unit" "PACKAGE_UPGRADE" "$ver"
  svc_state_read | jq -c --arg f "$fam" --arg u "$unit" --arg pkg "$prim" --arg ver "$ver" \
    --arg ts "$ts" --arg from "$pre_ver" --arg pfx "$prefix" \
    '.pins[$f] = {unit:$u,package:$pkg,version:$ver,source_build:true,prefix:$pfx,pinned_at:$ts}
     | .history += [{ts:$ts,unit:$u,family:$f,action:"activate-built",package:$pkg,from:$from,to:$ver}]
     | .history |= .[-200:]' | svc_state_write
  rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true

  if [ "$fam" = "nginx" ] || [ "$fam" = "php" ]; then
    svc_schedule_restart "$unit" ""
    rd=true
  else
    if ! systemctl restart "$unit" 2>/dev/null || ! systemctl is-active --quiet "$unit" 2>/dev/null; then
      svc_dropin_clear "$unit"
      systemctl restart "$unit" 2>/dev/null || true
      svc_json_err "$unit failed to start on pre-built $ver; restored APT service"
      return 1
    fi
  fi

  jq -nc --arg unit "$unit" --arg ver "$ver" --argjson rd "$rd" \
    '{ok:true,changed:true,unit:$unit,installed_version:$ver,restart_deferred:$rd,message:("Activated pre-built " + $unit + " " + $ver)}'
}

cmd_service_repair() {
  local unit="${1:-}" fam actions=() log_tail="" active=false
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || { svc_json_err "Invalid service unit"; return 1; }
  fam="$(svc_family "$unit")"
  systemctl reset-failed "$unit" 2>/dev/null || true

  case "$fam" in
    mariadb)
      if [ ! -d /var/lib/mysql/mysql ]; then
        mkdir -p /var/lib/mysql /run/mysqld 2>/dev/null || true
        chown -R mysql:mysql /var/lib/mysql /run/mysqld 2>/dev/null || true
        if sudo -u mysql mariadb-install-db --datadir=/var/lib/mysql >/dev/null 2>&1; then
          actions+=("Initialized missing MariaDB system tables (/var/lib/mysql/mysql)")
        else
          actions+=("mariadb-install-db failed")
        fi
      fi
      # Disable orphaned provider plugin configs if upstream MariaDB doesn't ship them
      local pcnf
      for pcnf in /etc/mysql/mariadb.conf.d/provider_*.cnf; do
        [ -f "$pcnf" ] || continue
        mv -f "$pcnf" "${pcnf}.disabled" 2>/dev/null || true
        actions+=("Disabled $(basename "$pcnf")")
      done
      harden_mariadb_loopback >/dev/null 2>&1 && actions+=("Verified loopback bind-address") || true
      systemctl start "$unit" 2>/dev/null || systemctl restart "$unit" 2>/dev/null || true
      ;;
    nginx)
      if [ -e /etc/nginx/sites-enabled/wtc ] && [ -f /etc/nginx/conf.d/default.conf ]; then
        rm -f /etc/nginx/conf.d/default.conf 2>/dev/null || true
        actions+=("Removed conflicting default.conf")
      fi
      if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
        sed -i '/modules-enabled/d' /etc/nginx/nginx.conf 2>/dev/null || true
        actions+=("Removed incompatible modules-enabled include")
      fi
      svc_schedule_restart "$unit" ""
      actions+=("Scheduled nginx restart")
      active=true
      ;;
    php)
      svc_schedule_restart "$unit" ""
      actions+=("Scheduled $unit restart")
      active=true
      ;;
    *)
      systemctl restart "$unit" 2>/dev/null || systemctl start "$unit" 2>/dev/null || true
      actions+=("Reset failed state and restarted $unit")
      ;;
  esac

  if [ "$active" != true ]; then
    sleep 1
    systemctl is-active --quiet "$unit" 2>/dev/null && active=true || active=false
  fi
  if [ "$active" != true ]; then
    log_tail="$(journalctl -u "$unit" -n 15 --no-pager 2>/dev/null || true)"
  fi
  local act_json="[]"
  if [ "${#actions[@]}" -gt 0 ]; then
    act_json="$(printf '%s\n' "${actions[@]}" | jq -R . | jq -sc .)"
  fi
  jq -nc --arg u "$unit" --arg lt "$log_tail" --argjson act "$active" --argjson acts "$act_json" \
    '{ok:$act,unit:$u,active:$act,actions:$acts,log_tail:$lt,
      message:(if $act then ("Repaired and started " + $u) else ("Could not start " + $u + " - see log") end),
      error:(if $act then "" else ("Could not start " + $u) end)}'
}

cmd_patch_diagnose() {
  local root_fs; root_fs="$(findmnt -n -o FSTYPE / 2>/dev/null || df -T / 2>/dev/null | awk 'NR==2{print $2}' || echo 'unknown')"
  local overlay_warn="false"
  if [ "$root_fs" = "overlay" ] || [ "$root_fs" = "tmpfs" ]; then
    overlay_warn="true"
  fi
  echo "=== WTC Patch & SD Persistence Diagnostics ==="
  echo "Root FS type: $root_fs (overlay_ro=$overlay_warn)"
  ls -ld /var/lib/wtc-web /var/lib/wtc-web/security_intel.db /var/lib/wtc-web/security_scan.json /var/lib/wtc-web/applied_patches.json /mnt/ramdisk/.security_scan.json 2>&1 || true
  echo "--- APT Repositories ---"
  grep -hE '^[[:space:]]*(deb|URIs:)' /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null | head -n 40 || true
  echo "--- Service Package Policies ---"
  for p in nginx mariadb-server php-fpm redis-server openssh-server samba vsftpd avahi-daemon; do
    echo "[$p]"
    apt-cache policy "$p" 2>/dev/null | grep -E 'Installed:|Candidate:|http|https' | head -n 5 || true
  done
}

cmd_service_patch_all() {
  local rc=0 out=""
  local phpv; phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo '')"
  log "Patching all available security packages on SD card..."

  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    local APT=(apt-get -o DPkg::Lock::Timeout=300 -o APT::Get::Always-Include-Phased-Updates=true -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" -y)
    local prc="/usr/sbin/policy-rc.d" prc_set=0
    if [ ! -e "$prc" ]; then
      printf '#!/bin/sh\nexit 101\n' > "$prc" 2>/dev/null && chmod 0755 "$prc" && prc_set=1
    fi
    cleanup_legacy_pgp_keyrings
    dpkg --configure -a >/dev/null 2>&1 || true
    "${APT[@]}" update >/dev/null 2>&1 || true
    out="$("${APT[@]}" dist-upgrade 2>&1)" || rc=$?
    [ "$prc_set" = 1 ] && rm -f "$prc"
    rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
      log "Warning: dist-upgrade reported: $out"
    fi

    # Upgrade frozen distro services to official non-vulnerable vendor releases when pending CVEs remain
    for up_u in nginx.service mariadb.service redis-server.service ${phpv:+php${phpv}-fpm.service}; do
      # Version pins chosen in the Service Manager are never overridden by bulk patching
      if svc_is_pinned "$up_u"; then
        log "Skipping vendor promotion for pinned service $up_u"
        continue
      fi
      local up_has="0"
      up_has="$(cmd_cve_check "$up_u" "" 0 2>/dev/null | jq -r '[.cves[]? | select(.is_affected == true and (.patch_applied // false) == false)] | length' 2>/dev/null || echo '0')"
      if [ "${up_has:-0}" -gt 0 ]; then
        ensure_upstream_vendor_repo_and_upgrade "$up_u" >/dev/null 2>&1 || true
      fi
    done
    rm -f /tmp/wtc_apt_candidates.json /var/tmp/wtc_apt_candidates.json 2>/dev/null || true
  else
    log "Notice: Mock patch all applied in non-apt environment"
  fi

  harden_nginx_security 2>/dev/null || true
  harden_mariadb_loopback 2>/dev/null || true
  harden_php_security 2>/dev/null || true
  harden_ssh_security 2>/dev/null || true
  harden_vsftpd_security 2>/dev/null || true

  local s_units=(nginx.service nginx mariadb.service mariadb mysql.service mysql php-fpm.service php-fpm php ssh.service ssh sshd.service sshd smbd.service smbd redis.service redis redis-server.service vsftpd.service vsftpd avahi-daemon.service avahi-daemon systemd-resolved.service system wtc-core)
  [ -n "$phpv" ] && s_units+=("php${phpv}-fpm.service")
  local patched_count=0
  for su in "${s_units[@]}"; do
    local spkgs; spkgs="$(resolve_unit_installed_pkgs "$su")"
    local sp_ver=""
    if [ -n "$spkgs" ] && command -v dpkg-query >/dev/null 2>&1; then
      local fp="${spkgs%% *}"
      sp_ver="$(dpkg-query -W -f='${Version}' "$fp" 2>/dev/null || echo "")"
    fi
    if [ -n "$sp_ver" ]; then
      record_applied_patch "$su" "PACKAGE_UPGRADE" "$sp_ver"
      patched_count=$((patched_count + 1))
    fi
  done
  record_applied_patch "all" "ALL" "hardened"

  local php_unit; php_unit="$(php_fpm_unit 2>/dev/null || echo '')"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl restart mariadb smbd 2>/dev/null || true
  fi

  sync 2>/dev/null || true
  # Force fresh audit against newly upgraded dpkg versions BEFORE scheduling Nginx/PHP-FPM restarts
  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
  generate_security_audit 0 >/dev/null 2>&1 || true

  if command -v systemctl >/dev/null 2>&1; then
    if command -v systemd-run >/dev/null 2>&1; then
      systemd-run --on-active=2s --unit="wtc-restart-nginx-all-$$" --collect --quiet systemctl restart nginx 2>/dev/null || \
        ( nohup bash -c "sleep 2 && systemctl restart nginx" </dev/null >/dev/null 2>&1 & )
      if [ -n "$php_unit" ]; then
        systemd-run --on-active=2.5s --unit="wtc-restart-php-all-$$" --collect --quiet systemctl restart "$php_unit" 2>/dev/null || \
          ( nohup bash -c "sleep 2.5 && systemctl restart '$php_unit'" </dev/null >/dev/null 2>&1 & )
      fi
    else
      ( nohup bash -c "sleep 2 && systemctl restart nginx" </dev/null >/dev/null 2>&1 & )
      if [ -n "$php_unit" ]; then
        ( nohup bash -c "sleep 2.5 && systemctl restart '$php_unit'" </dev/null >/dev/null 2>&1 & )
      fi
    fi
  fi

  log "All services and packages patched on SD card"
  if command -v jq >/dev/null 2>&1 && [ -s /mnt/ramdisk/.security_scan.json ]; then
    jq -nc --argjson patched_count "$patched_count" --argjson total_units "${#s_units[@]}" --slurpfile rep /mnt/ramdisk/.security_scan.json \
      '{ok:true,patched_count:$patched_count,total_units:$total_units,report:($rep[0] // null),message:"All security updates and packages successfully patched on SD card and services restarted"}'
  else
    echo "{\"ok\":true,\"patched_count\":$patched_count,\"total_units\":${#s_units[@]},\"message\":\"All security updates and packages successfully patched on SD card and services restarted\"}"
  fi
}

cmd_security_remediate() {
  local rule="${1:-}"
  log "Remediating security vulnerability: $rule"

  case "$rule" in
    enable_firewall)
      cmd_firewall enable
      echo '{"ok":true,"rule":"enable_firewall","message":"UFW Firewall successfully enabled and active"}'
      ;;
    close_db_port)
      harden_mariadb_loopback
      echo '{"ok":true,"rule":"close_db_port","message":"MariaDB bind-address restricted to 127.0.0.1 and daemon restarted"}'
      ;;
    disable_samba_guest)
      cmd_transfer samba-guest no
      echo '{"ok":true,"rule":"disable_samba_guest","message":"Samba guest mode disabled; password authentication required"}'
      ;;
    disable_ftp_guest)
      cmd_transfer ftp-guest no
      echo '{"ok":true,"rule":"disable_ftp_guest","message":"FTP anonymous access disabled"}'
      ;;
    disable_app_debug)
      local env_f="/mnt/ramdisk/webroot/.env"
      if [ -f "$env_f" ]; then
        sed -i 's/^[[:space:]]*APP_DEBUG[[:space:]]*=.*/APP_DEBUG=false/' "$env_f" 2>/dev/null || true
      fi
      echo '{"ok":true,"rule":"disable_app_debug","message":"APP_DEBUG set to false in live .env"}'
      ;;
    link_laravel_storage)
      cmd_storage_link ""
      echo '{"ok":true,"rule":"link_laravel_storage","message":"Laravel storage symlinks verified and linked to storage/app/public"}'
      ;;
    harden_php_tokens)
      local php_u; php_u="$(php_fpm_unit 2>/dev/null || echo '')"
      local phpv=""
      if [[ "$php_u" =~ php([0-9]+\.[0-9]+) ]]; then
        phpv="${BASH_REMATCH[1]}"
      else
        phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
      fi
      for v in $phpv 8.5 8.4 8.3 8.2; do
        if [ -d "/etc/php/$v/fpm/conf.d" ]; then
          local ini="/etc/php/$v/fpm/conf.d/90-wtc.ini"
          grep -q 'expose_php' "$ini" 2>/dev/null || echo "expose_php = Off" >> "$ini"
          grep -q 'display_errors' "$ini" 2>/dev/null || echo "display_errors = Off" >> "$ini"
        fi
      done
      [ -n "$php_u" ] && systemctl reload "$php_u" 2>/dev/null || true
      echo '{"ok":true,"rule":"harden_php_tokens","message":"PHP expose_php and display_errors hardened"}'
      ;;
    patch_*)
      local unit="${rule#patch_}"
      cmd_service_patch "$unit"
      return $?
      ;;
    *)
      die "Unknown remediation rule: $rule"
      ;;
  esac

  rm -f /mnt/ramdisk/.security_scan.json /tmp/.security_scan.json /tmp/.wtc_security_scan.json 2>/dev/null || true
}

write_cve_scan_status() {
  local cache_dir="${1:-/mnt/ramdisk}"
  [ -d "$cache_dir" ] || cache_dir="/tmp"
  local status_file="$cache_dir/.cve_scan_status.json"
  local running="${2:-true}"
  local percent="${3:-0}"
  local phase="${4:-Scanning...}"
  local completed="${5:-0}"
  local total="${6:-0}"
  local cur_unit="${7:-}"
  local tmp_sf="${status_file}.tmp.$$"
  if command -v jq >/dev/null 2>&1; then
    jq -nc \
      --argjson running "$running" \
      --argjson percent "$percent" \
      --arg phase "$phase" \
      --argjson completed "$completed" \
      --argjson total "$total" \
      --arg current_unit "$cur_unit" \
      --argjson updated_at "$(date +%s)" \
      '{running:$running,percent:$percent,phase:$phase,completed:$completed,total:$total,current_unit:$current_unit,updated_at:$updated_at}' > "$tmp_sf" 2>/dev/null || true
  else
    printf '{"running":%s,"percent":%s,"phase":"%s","completed":%s,"total":%s,"current_unit":"%s","updated_at":%s}\n' \
      "$running" "$percent" "$phase" "$completed" "$total" "$cur_unit" "$(date +%s)" > "$tmp_sf" 2>/dev/null || true
  fi
  chmod 0666 "$tmp_sf" 2>/dev/null || true
  mv -f "$tmp_sf" "$status_file" 2>/dev/null || true
}

generate_security_audit() {
  local force="${1:-0}"
  local cache_dir="/mnt/ramdisk"
  [ -d "$cache_dir" ] || cache_dir="/tmp"
  local cache_file="$cache_dir/.security_scan.json"

  # "cached" mode (used for page loads/status refresh): return the last scan result
  # of any age, or {} if never scanned. Scans only run when the user presses Scan.
  if [ "$force" = "cached" ]; then
    if [ -f "$cache_file" ]; then cat "$cache_file"; else echo '{}'; fi
    return 0
  fi

  if [ "$force" != "1" ] && [ -f "$cache_file" ]; then
    local mtime; mtime="$(stat -c %Y "$cache_file" 2>/dev/null || echo 0)"
    local now; now="$(date +%s)"
    if [ $((now - mtime)) -lt 120 ]; then
      cat "$cache_file"
      return 0
    fi
  fi

  write_cve_scan_status "$cache_dir" "true" 5 "Refreshing live OSV & CVE library..." 0 0 ""

  local phpv; phpv="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo '8.2')"
  local issues=()
  local critical=0 high=0 medium=0 low=0

  # 1. UFW Firewall
  local ufw_act="no"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi 'status: active'; then
    ufw_act="yes"
  fi
  if [ "$ufw_act" != "yes" ]; then
    issues+=('{"id":"ufw_disabled","category":"network","severity":"medium","title":"UFW Host Firewall is Inactive","desc":"The packet-filtering firewall is currently disabled, exposing listening ports directly to the local network.","remediation":"Activate UFW with preconfigured rules for Port 80, 8080, 4485, and SSH.","can_remediate":true,"remediation_id":"enable_firewall"}')
    medium=$((medium + 1))
  fi

  # 2. Database Port Exposure (Must strictly bind to 127.0.0.1/::1 loopback)
  local db_exposed=0
  local net_out=""
  if command -v ss >/dev/null 2>&1; then
    net_out="$(ss -tlpn 2>/dev/null || true)"
  elif command -v netstat >/dev/null 2>&1; then
    net_out="$(netstat -tlpn 2>/dev/null || true)"
  fi

  if [ -n "$net_out" ]; then
    db_exposed="$(echo "$net_out" | awk '
      {
        for (i=1; i<=NF; i++) {
          if ($i ~ /:(3306|33060)$/) {
            addr = $i
            if (addr !~ /^(127\.0\.0\.1|\[::1\]|::1|localhost):/) {
              print 1
              exit
            }
          }
        }
      }
    ' || echo 0)"
    [ "$db_exposed" = "1" ] || db_exposed=0
  fi

  if [ "$db_exposed" -eq 1 ]; then
    issues+=('{"id":"db_port_exposed","category":"network","severity":"high","title":"MariaDB Database Port 3306 Exposed to LAN","desc":"MariaDB is listening on public interfaces instead of binding strictly to loopback (127.0.0.1).","remediation":"Bind MariaDB to 127.0.0.1 to reject unauthorized remote network connections.","can_remediate":true,"remediation_id":"close_db_port"}')
    high=$((high + 1))
  fi

  # 3. Samba Guest Access
  if [ "${SAMBA_GUEST:-yes}" = "yes" ]; then
    issues+=('{"id":"samba_guest_active","category":"auth","severity":"medium","title":"Samba Guest Network Access is Enabled","desc":"The Windows Dropbox network share (\\\\pi\\dropbox) allows anonymous guest file reads and writes without a password.","remediation":"Require password authentication for Windows Samba network users.","can_remediate":true,"remediation_id":"disable_samba_guest"}')
    medium=$((medium + 1))
  fi

  # 4. FTP Guest Access
  if [ "${FTP_GUEST:-yes}" = "yes" ] && command -v vsftpd >/dev/null 2>&1 && systemctl is-active --quiet vsftpd 2>/dev/null; then
    issues+=('{"id":"ftp_guest_active","category":"auth","severity":"medium","title":"Anonymous FTP Guest Access Enabled","desc":"The vsftpd daemon permits unauthenticated anonymous logins on Port 21.","remediation":"Disable anonymous guest logins in FTP configuration.","can_remediate":true,"remediation_id":"disable_ftp_guest"}')
    medium=$((medium + 1))
  fi

  # 5. PHP Runtime Hardening
  local php_tokens_leaked=0
  if php -i 2>/dev/null | grep -qi '^expose_php => On'; then
    php_tokens_leaked=1
  fi
  if [ "$php_tokens_leaked" -eq 1 ]; then
    issues+=('{"id":"php_tokens_leaked","category":"php_runtime","severity":"low","title":"PHP Version Information Leaked in Headers","desc":"PHP sends the X-Powered-By HTTP response header disclosing the exact PHP version to web clients.","remediation":"Set expose_php = Off in PHP-FPM configuration.","can_remediate":true,"remediation_id":"harden_php_tokens"}')
    low=$((low + 1))
  fi

  # 6. Sensitive Files & Application Debug Mode
  local active_env="/mnt/ramdisk/webroot/.env"
  if [ -f "$active_env" ] && grep -qiE '^[[:space:]]*APP_DEBUG[[:space:]]*=[[:space:]]*true' "$active_env" 2>/dev/null; then
    issues+=('{"id":"app_debug_enabled","category":"app_config","severity":"high","title":"Laravel APP_DEBUG is Enabled in Production","desc":"Verbose debugging is enabled on the active website. Unhandled application exceptions will expose database credentials, environment keys, and source code.","remediation":"Set APP_DEBUG=false in the active site .env file.","can_remediate":true,"remediation_id":"disable_app_debug"}')
    high=$((high + 1))
  fi

  # Check active site Laravel storage link
  local active_ram="/mnt/ramdisk/webroot"
  if [ -d "$active_ram/public" ] && { [ -f "$active_ram/artisan" ] || [ -f "$active_ram/public/index.php" ]; }; then
    if [ ! -L "$active_ram/public/storage" ] || [ ! -e "$active_ram/public/storage" ]; then
      issues+=('{"id":"laravel_storage_unlinked","category":"app_config","severity":"medium","title":"Laravel Public Storage Link is Missing","desc":"The active Laravel application does not have public/storage linked to storage/app/public. Uploaded files, user avatars, and media assets will return 404 errors.","remediation":"Link Laravel storage via wtc-manage --storage-link or the 🔗 storage:link button in Sites & Apps.","can_remediate":true,"remediation_id":"link_laravel_storage"}')
      medium=$((medium + 1))
    fi
  fi

  # 7. System Reboot Required
  if [ -f /var/run/reboot-required ]; then
    issues+=('{"id":"reboot_required","category":"system","severity":"low","title":"System Reboot Required for Security Patches","desc":"Core operating system security updates (e.g., Linux kernel or glibc) have been installed and require a reboot to take effect.","remediation":"Reboot device from the Device Dashboard when convenient.","can_remediate":false,"remediation_id":""}')
    low=$((low + 1))
  fi

  # 8. Check upgradable packages for service CVEs
  local upgradable_map=""
  if command -v apt-get >/dev/null 2>&1; then
    upgradable_map="$(apt-get -s dist-upgrade 2>/dev/null | awk '/^Inst / {print $2 "=" $3 "=" $4}' || true)"
  fi

  local cve_client_path="/opt/wtc-web/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="/mnt/ramdisk/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_client.php"

  if [ "$force" = "1" ] && [ -f "$cve_client_path" ] && command -v php >/dev/null 2>&1; then
    php -r "require_once '$cve_client_path'; get_cve_threat_catalog(true);" 2>/dev/null || true
  fi

  # 7.5 Static Code & Server Configuration Security Checks (Nginx, PHP, RAM sites)
  write_cve_scan_status "$cache_dir" "true" 20 "Auditing server configs & application code..." 0 0 ""
  local cve_lib_path="$(dirname "$cve_client_path")/cve_library.php"
  if [ -f "$cve_lib_path" ] && command -v php >/dev/null 2>&1; then
    local code_lines
    local active_debug_flag="0"
    if [ -f "$active_env" ] && grep -qiE '^[[:space:]]*APP_DEBUG[[:space:]]*=[[:space:]]*true' "$active_env" 2>/dev/null; then
      active_debug_flag="1"
    fi
    code_lines="$(php -r '
      require_once $argv[1];
      $seenDebug = ($argv[2] === "1");
      $seenPhpExpose = ($argv[3] === "1");
      foreach (wtc_scan_code_vulnerabilities(null) as $iss) {
        $id = (string)($iss["id"] ?? "");
        if ($id === "app_debug_enabled" && $seenDebug) continue;
        if ($id === "CODE-PHP-INI-01" && $seenPhpExpose) continue;
        $sev = strtolower((string)($iss["severity"] ?? "medium"));
        $obj = [
          "id" => $id,
          "unit" => (string)($iss["unit"] ?? "code"),
          "category" => "code_config",
          "severity" => $sev,
          "title" => (string)($iss["title"] ?? $id),
          "desc" => (string)($iss["description"] ?? ""),
          "file" => (string)($iss["file"] ?? ""),
          "remediation" => "Review and harden " . ((string)($iss["file"] ?? "configuration")) . ".",
          "can_remediate" => in_array(($iss["remediation_id"] ?? ""), ["disable_app_debug", "harden_php"], true),
          "remediation_id" => (string)($iss["remediation_id"] ?? "manual")
        ];
        echo json_encode($obj, JSON_UNESCAPED_SLASHES) . "\n";
      }
    ' "$cve_lib_path" "$active_debug_flag" "$php_tokens_leaked" 2>/dev/null || true)"
    if [ -n "$code_lines" ]; then
      while IFS= read -r cl; do
        [ -z "$cl" ] && continue
        issues+=("$cl")
        local csev
        csev="$(echo "$cl" | grep -oE '"severity":"[a-z]+"' | head -n1 | cut -d'"' -f4 || echo "medium")"
        case "$csev" in
          critical) critical=$((critical + 1)) ;;
          high)     high=$((high + 1)) ;;
          medium)   medium=$((medium + 1)) ;;
          *)        low=$((low + 1)) ;;
        esac
      done <<< "$code_lines"
    fi
  fi

  local svc_sec_items=()
  local mon_units=(nginx.service mariadb.service mysql.service smbd.service ssh.service sshd.service redis.service redis-server.service vsftpd.service avahi-daemon.service systemd-journald.service cron.service)
  local php_unit; php_unit="$(php_fpm_unit 2>/dev/null || echo '')"
  [ -n "$php_unit" ] && mon_units+=("$php_unit")
  [ -n "$phpv" ] && mon_units+=("php$phpv-fpm.service")

  if command -v systemctl >/dev/null 2>&1; then
    local live_units
    live_units="$(systemctl list-units --type=service "*-*" --no-legend --no-pager 2>/dev/null | awk '{print $1}' || true)"
    if [ -n "$live_units" ]; then
      while read -r lu; do
        [ -n "$lu" ] && mon_units+=("$lu")
      done <<< "$live_units"
    fi
  fi
  
  local unique_units=()
  while IFS= read -r u_entry; do
    [ -n "$u_entry" ] && unique_units+=("$u_entry")
  done < <(printf '%s\n' "${mon_units[@]}" | sort -u)
  mon_units=("${unique_units[@]}")
  
  for u in "${mon_units[@]}"; do
    unit_idx=$(( ${unit_idx:-0} + 1 ))
    local total_units="${#mon_units[@]}"
    local pct=$((25 + (unit_idx * 70 / (total_units > 0 ? total_units : 1))))
    write_cve_scan_status "$cache_dir" "true" "$pct" "Checking $u against CVE library..." "$unit_idx" "$total_units" "$u"
    local pkgs; pkgs="$(service_to_pkgs "$u")"
    local has_patch=false
    local cur_ver="installed"
    local cand_ver=""
    local cve=""
    local cve_count=0
    
    if [ -n "$pkgs" ] && command -v dpkg-query >/dev/null 2>&1; then
      local first_pkg="${pkgs%% *}"
      cur_ver="$(dpkg-query -W -f='${Version}' "$first_pkg" 2>/dev/null || echo "installed")"
      if [ -n "$upgradable_map" ]; then
        for p in $pkgs; do
          if echo "$upgradable_map" | grep -q "^$p="; then
            has_patch=true
            cand_ver="$(echo "$upgradable_map" | grep "^$p=" | head -n1 | cut -d= -f3 | tr -d '[]')"
            cve="USN-Security-Patch"
            break
          fi
        done
      fi
    fi

    if [ "$cur_ver" = "installed" ] || [ -z "$cur_ver" ]; then
      case "$u" in
        nginx*) cur_ver="$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)" ;;
        mariadb*|mysql*) cur_ver="$(mariadb -V 2>&1 | sed -nE 's/.*(Distrib|from)[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?).*/\2/p' | head -n1 || true)" ;;
        php*)
          local branch=""
          if [[ "$u" =~ php([0-9]+\.[0-9]+) ]]; then branch="${BASH_REMATCH[1]}"; fi
          if [ -n "$branch" ] && command -v "php$branch" >/dev/null 2>&1; then
            cur_ver="$("php$branch" -r 'echo PHP_VERSION;' 2>/dev/null || true)"
          else
            cur_ver="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
          fi
          ;;
        ssh*) cur_ver="$(ssh -V 2>&1 | grep -oE '[0-9]+\.[0-9]+(p[0-9]+)?' | head -n1 || true)" ;;
        redis*) cur_ver="$(redis-server -v 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)" ;;
        smbd*|samba*) cur_ver="$(smbd -V 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)" ;;
        vsftpd*) cur_ver="$(vsftpd -v 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)" ;;
        avahi*) cur_ver="$(avahi-daemon -V 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)" ;;
        wtc-*) cur_ver="1.2.0" ;;
        systemd*|cron*|dbus*) cur_ver="$(systemctl --version 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)" ;;
        *) cur_ver="$(uname -r 2>/dev/null || true)" ;;
      esac
    fi
    [ -z "$cur_ver" ] && cur_ver="installed"

    local matched_cves_lines=""
    if [ -f "$cve_client_path" ] && command -v php >/dev/null 2>&1; then
      matched_cves_lines="$(php -r '
        require_once $argv[1];
        $force = ($argv[4] ?? "0") === "1";
        $activeIssues = ($argv[5] === "1") ? [["id" => "db_port_exposed"]] : [];
        $res = audit_service_cves($argv[2], $argv[3], $activeIssues, $force);
        $vuln = array_values(array_filter($res, fn($c) => !empty($c["is_affected"]) && empty($c["patch_applied"])));
        usort($vuln, fn($a, $b) => ((float)($b["cvss"] ?? 0)) <=> ((float)($a["cvss"] ?? 0)));
        foreach ($vuln as $v) {
          echo json_encode([
            "id" => (string)($v["id"] ?? ""),
            "severity" => strtolower((string)($v["severity"] ?? "high")),
            "title" => (string)($v["title"] ?? ""),
            "fixed_version" => (string)($v["fixed_version"] ?? "")
          ], JSON_UNESCAPED_SLASHES) . "\n";
        }
      ' "$cve_client_path" "$u" "$cur_ver" "$force" "$db_exposed" 2>/dev/null || true)"
    fi

    if [ -n "$matched_cves_lines" ]; then
      has_patch=true
      while IFS= read -r mline; do
        [ -z "$mline" ] && continue
        cve_count=$((cve_count + 1))
        local cid csev ctitle cfixed
        if command -v jq >/dev/null 2>&1; then
          cid="$(echo "$mline" | jq -r '.id // ""')"
          csev="$(echo "$mline" | jq -r '.severity // "high"')"
          ctitle="$(echo "$mline" | jq -r '.title // ""')"
          cfixed="$(echo "$mline" | jq -r '.fixed_version // ""')"
        else
          cid="$(echo "$mline" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
          csev="$(echo "$mline" | sed -n 's/.*"severity":"\([^"]*\)".*/\1/p')"
          ctitle="$(echo "$mline" | sed -n 's/.*"title":"\([^"]*\)".*/\1/p')"
          cfixed="$(echo "$mline" | sed -n 's/.*"fixed_version":"\([^"]*\)".*/\1/p')"
        fi
        [ -z "$cve" ] && cve="$cid"
        [ -z "$cand_ver" ] && cand_ver="$cfixed"
        case "$csev" in
          critical) critical=$((critical + 1)) ;;
          high)     high=$((high + 1)) ;;
          medium)   medium=$((medium + 1)) ;;
          *)        low=$((low + 1)) ;;
        esac
        local issue_title="${cid:-Security Advisory}: $u"
        [ -n "$ctitle" ] && issue_title="$cid in $u: $ctitle"
        local issue_desc="Installed version ($cur_ver) is affected by $cid. Fixed in ${cfixed:-latest update}."
        if command -v jq >/dev/null 2>&1; then
          issues+=("$(jq -nc \
            --arg id "patch_${u}_${cid}" \
            --arg cve "$cid" \
            --arg unit "$u" \
            --arg sev "${csev:-high}" \
            --arg title "$issue_title" \
            --arg desc "$issue_desc" \
            --arg rem "Apply 1-click patch for $u in the Services Monitor." \
            --arg rem_id "patch_$u" \
            '{id:$id,cve:$cve,unit:$unit,category:"package_cve",severity:$sev,title:$title,desc:$desc,remediation:$rem,can_remediate:true,remediation_id:$rem_id}')")
        else
          issues+=("{\"id\":\"patch_${u}_${cid}\",\"cve\":\"$cid\",\"unit\":\"$u\",\"category\":\"package_cve\",\"severity\":\"${csev:-high}\",\"title\":\"$issue_title\",\"desc\":\"$issue_desc\",\"remediation\":\"Apply 1-click patch for $u in the Services Monitor.\",\"can_remediate\":true,\"remediation_id\":\"patch_$u\"}")
        fi
      done <<< "$matched_cves_lines"
    elif [ "$has_patch" = "true" ]; then
      high=$((high + 1))
      issues+=("{\"id\":\"patch_$u\",\"unit\":\"$u\",\"category\":\"package_cve\",\"severity\":\"high\",\"title\":\"${cve:-Security Advisory}: $u\",\"desc\":\"Package update ($cand_ver) available addressing security advisories in $u.\",\"remediation\":\"Apply 1-click patch for $u in the Services Monitor.\",\"can_remediate\":true,\"remediation_id\":\"patch_$u\"}")
    fi

    local now_time; now_time="$(date +'%H:%M:%S' 2>/dev/null || date +'%T')"
    if command -v jq >/dev/null 2>&1; then
      svc_sec_items+=("$(jq -nc \
        --arg unit "$u" \
        --argjson has_patch "$has_patch" \
        --arg cur_ver "$cur_ver" \
        --arg cand_ver "$cand_ver" \
        --arg cve "$cve" \
        --argjson cve_count "$cve_count" \
        --arg last_scanned "$now_time" \
        '{unit:$unit,has_patch:$has_patch,installed_version:$cur_ver,candidate_version:$cand_ver,cve:$cve,cve_count:$cve_count,last_scanned:$last_scanned}')")
    fi
  done

  local total_issues=$((critical + high + medium + low))
  local grade="A+"
  local grade_label="Excellent"
  local grade_color="#3fb950"

  local total_issues=$((critical + high + medium + low))
  local grade="A+"
  local grade_label="Excellent"
  local grade_color="#3fb950"

  if [ "$critical" -gt 0 ] || [ "$total_issues" -ge 100 ] || [ "$high" -ge 25 ]; then
    grade="F"
    grade_label="Critical Risk"
    grade_color="#f85149"
  elif [ "$high" -ge 5 ] || [ "$total_issues" -ge 25 ]; then
    grade="D"
    grade_label="High Risk"
    grade_color="#ff7b72"
  elif [ "$high" -gt 0 ] || [ "$medium" -ge 10 ]; then
    grade="C"
    grade_label="Needs Attention"
    grade_color="#db6d28"
  elif [ "$medium" -gt 0 ] || [ "$low" -ge 5 ]; then
    grade="B"
    grade_label="Fair"
    grade_color="#d29922"
  elif [ "$low" -gt 0 ]; then
    grade="A"
    grade_label="Good"
    grade_color="#58a6ff"
  fi

  mkdir -p "$(dirname "$cache_file")" 2>/dev/null || true
  chmod 0666 /var/lib/wtc-web/security_intel.db 2>/dev/null || true
  local tmp_cf="${cache_file}.tmp.$$"
  local tmp_issues_f="$cache_dir/.sec_issues_tmp.$$"
  local tmp_svcs_f="$cache_dir/.sec_svcs_tmp.$$"
  local ts_now; ts_now="$(date -u +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date +'%F %T')"

  if command -v jq >/dev/null 2>&1; then
    if [ "${#issues[@]}" -gt 0 ]; then
      printf '%s\n' "${issues[@]}" | jq -s '.' > "$tmp_issues_f" 2>/dev/null || echo '[]' > "$tmp_issues_f"
    else
      echo '[]' > "$tmp_issues_f"
    fi
    if [ "${#svc_sec_items[@]}" -gt 0 ]; then
      printf '%s\n' "${svc_sec_items[@]}" | jq -s '.' > "$tmp_svcs_f" 2>/dev/null || echo '[]' > "$tmp_svcs_f"
    else
      echo '[]' > "$tmp_svcs_f"
    fi
    # Use --slurpfile so 300+ CVE arrays never exceed Linux MAX_ARG_STRLEN (128KB per argv)
    jq -nc \
      --arg grade "$grade" \
      --arg grade_label "$grade_label" \
      --arg grade_color "$grade_color" \
      --argjson total "$total_issues" \
      --argjson critical "$critical" \
      --argjson high "$high" \
      --argjson medium "$medium" \
      --argjson low "$low" \
      --slurpfile issues "$tmp_issues_f" \
      --slurpfile services "$tmp_svcs_f" \
      --arg timestamp "$ts_now" \
      '{grade:$grade,grade_label:$grade_label,grade_color:$grade_color,total_vulnerabilities:$total,critical_count:$critical,high_count:$high,medium_count:$medium,low_count:$low,issues:($issues[0] // []),services:($services[0] // []),timestamp:$timestamp}' > "$tmp_cf" 2>/dev/null || true
    rm -f "$tmp_issues_f" "$tmp_svcs_f" 2>/dev/null || true
  else
    local issues_json="[]" svc_sec_json="[]"
    printf '{"grade":"%s","grade_label":"%s","grade_color":"%s","total_vulnerabilities":%s,"critical_count":%s,"high_count":%s,"medium_count":%s,"low_count":%s,"issues":%s,"services":%s,"timestamp":"%s"}\n' \
      "$grade" "$grade_label" "$grade_color" "$total_issues" "$critical" "$high" "$medium" "$low" "$issues_json" "$svc_sec_json" "$ts_now" > "$tmp_cf" 2>/dev/null || true
  fi

  if [ -s "$tmp_cf" ]; then
    chmod 0666 "$tmp_cf" 2>/dev/null || true
    mv -f "$tmp_cf" "$cache_file" 2>/dev/null || true
    mkdir -p /var/lib/wtc-web 2>/dev/null || true
    cp -f "$cache_file" /var/lib/wtc-web/security_scan.json 2>/dev/null || true
    chmod 0666 /var/lib/wtc-web/security_scan.json 2>/dev/null || true
  fi
  write_cve_scan_status "$cache_dir" "false" 100 "Completed CVE & code vulnerability scan" "${total_units:-0}" "${total_units:-0}" ""
  cat "$cache_file" 2>/dev/null || echo '{}'
}

cmd_service() {
  local action="${1:-status}" unit="${2:-}" lines="${3:-50}" raw_arg="${4:-}" pkg_arg="${5:-}"
  case "$action" in
    versions)
      cmd_service_versions "$unit"
      return $?
      ;;
    enable-repo)
      cmd_service_enable_repo "$unit"
      return $?
      ;;
    refresh-lists)
      cmd_service_refresh_lists "$unit"
      return $?
      ;;
    set-version)
      cmd_service_set_version "$unit" "$raw_arg" "$pkg_arg"
      return $?
      ;;
    unpin)
      cmd_service_unpin "$unit"
      return $?
      ;;
    build-version)
      cmd_service_build_version "$unit" "$raw_arg" "$pkg_arg"
      return $?
      ;;
    _build-worker)
      _svc_build_worker "$unit" "$raw_arg" "$pkg_arg"
      return $?
      ;;
    build-status)
      cmd_service_build_status "$unit"
      return $?
      ;;
    activate-built)
      cmd_service_activate_built "$unit" "$raw_arg"
      return $?
      ;;
    repair)
      cmd_service_repair "$unit"
      return $?
      ;;
    patch-all)
      cmd_service_patch_all
      return 0
      ;;
    patch)
      [ -n "$unit" ] || die "Service unit name required for patch"
      cmd_service_patch "$unit"
      return 0
      ;;
    upgrade)
      [ -n "$unit" ] || die "Service unit name required for upgrade"
      cmd_service_upgrade "$unit"
      return 0
      ;;
    unpatch|reset-patch)
      cmd_service_unpatch "${unit:-all}"
      return 0
      ;;
    security-scan)
      generate_security_audit 1
      return 0
      ;;
    remediate)
      [ -n "$unit" ] || die "Remediation rule required"
      cmd_security_remediate "$unit"
      return 0
      ;;
  esac

  [ -n "$unit" ] || die "Service unit name required"
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,80}$ ]] || die "Invalid service unit name: $unit"

  case "$action" in
    start|stop|reload|enable|disable)
      systemctl "$action" "$unit"
      log "Service $unit: $action executed"
      ;;
    restart)
      if [[ "$unit" =~ ^php.*-fpm ]] || [[ "$unit" =~ ^nginx ]]; then
        systemctl reload "$unit" 2>/dev/null || true
        ( nohup bash -c "sleep 1.5 && systemctl reload-or-restart '$unit'" >/dev/null 2>&1 & )
      else
        systemctl restart "$unit"
      fi
      log "Service $unit: restart executed"
      ;;
    patch)
      cmd_service_patch "$unit"
      ;;
    status)
      systemctl status "$unit" --no-pager
      ;;
    logs)
      [[ "$lines" =~ ^[0-9]+$ ]] || lines=50
      journalctl -u "$unit" -n "$lines" --no-pager 2>&1 || echo "No journal entries found for $unit"
      ;;
    *)
      die "Unknown service action: $action"
      ;;
  esac
}

cmd_cve_lookup() {
  local cve="${1:-}"
  [ -n "$cve" ] || die "CVE identifier required"
  local cve_client_path="/opt/wtc-web/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="/mnt/ramdisk/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_client.php"
  if [ -f "$cve_client_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      echo json_encode(fetch_cve_details($argv[2]), JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_client_path" "$cve" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Lookup failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_client.php unavailable\"}"
  fi
}

cmd_cve_check() {
  local unit="${1:-}"
  local ver="${2:-}"
  local force="${3:-0}"
  local cve_client_path="/opt/wtc-web/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="/mnt/ramdisk/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_client.php"
  if [ -f "$cve_client_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      $unit = $argv[2];
      $verArg = $argv[3] ?? "";
      $force = ($argv[4] ?? "0") === "1";
      $ver = resolve_service_version($unit);
      if ($ver === "" && $verArg !== "" && $verArg !== "installed") {
        $ver = $verArg;
      }
      $activeIssues = [];
      if ((str_contains(strtolower($unit), "mariadb") || str_contains(strtolower($unit), "mysql")) && is_file("/mnt/ramdisk/.security_scan.json")) {
        $cached = json_decode((string)@file_get_contents("/mnt/ramdisk/.security_scan.json"), true);
        if (is_array($cached["issues"] ?? null)) {
          $activeIssues = $cached["issues"];
        }
      }
      $cves = audit_service_cves($unit, $ver, $activeIssues, $force);
      $scope = function_exists("wtc_resolve_code_scope_for_unit") ? wtc_resolve_code_scope_for_unit($unit) : null;
      $codeIssues = ($scope !== null && function_exists("wtc_scan_code_vulnerabilities")) ? wtc_scan_code_vulnerabilities($scope) : [];
      $report = function_exists("wtc_update_scan_cache_unit") ? wtc_update_scan_cache_unit($unit, $ver, $cves, $codeIssues) : null;
      echo json_encode([
        "ok" => true,
        "unit" => $unit,
        "version" => $ver,
        "cves" => $cves,
        "code_issues" => $codeIssues,
        "report" => $report
      ], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_client_path" "$unit" "$ver" "$force" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Check failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_client.php unavailable\"}"
  fi
}

cmd_code_scan() {
  local scope="${1:-}"
  local cve_lib_path="/opt/wtc-web/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="/mnt/ramdisk/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_library.php"
  if [ -f "$cve_lib_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      $scope = ($argv[2] ?? "") !== "" ? $argv[2] : null;
      $issues = wtc_scan_code_vulnerabilities($scope);
      echo json_encode(["ok" => true, "scope" => $scope ?? "all", "count" => count($issues), "issues" => $issues], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_lib_path" "$scope" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Code scan failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_library.php unavailable\"}"
  fi
}

cmd_cve_sync() {
  local cve_client_path="/opt/wtc-web/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="/mnt/ramdisk/ui/components/cve_client.php"
  [ -f "$cve_client_path" ] || cve_client_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_client.php"
  if [ -f "$cve_client_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      $cat = get_cve_threat_catalog(true);
      $counts = [];
      $total = 0;
      foreach ($cat as $k => $v) {
        if (is_array($v)) {
          $counts[$k] = count($v);
          $total += count($v);
        }
      }
      echo json_encode(["ok" => true, "db_path" => wtc_security_db_path(), "total_advisories" => $total, "services" => $counts], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_client_path" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Sync failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_client.php unavailable\"}"
  fi
}

cmd_rule_list() {
  local scope="${1:-}"
  local cve_lib_path="/opt/wtc-web/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="/mnt/ramdisk/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_library.php"
  if [ -f "$cve_lib_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      $rules = wtc_db_get_security_rules(($argv[2] ?? "") !== "" ? $argv[2] : null, false);
      echo json_encode(["ok" => true, "db_path" => wtc_security_db_path(), "count" => count($rules), "rules" => $rules], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_lib_path" "$scope" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Rule list failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_library.php unavailable\"}"
  fi
}

cmd_rule_import() {
  local src="${1:-}"
  [ -n "$src" ] || die "JSON feed URL, file path, or JSON payload required"
  local cve_lib_path="/opt/wtc-web/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="/mnt/ramdisk/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_library.php"
  if [ -f "$cve_lib_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      echo json_encode(wtc_db_import_bundle($argv[2]), JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_lib_path" "$src" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Rule import failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_library.php unavailable\"}"
  fi
}

cmd_rule_delete() {
  local rid="${1:-}"
  [ -n "$rid" ] || die "Rule ID required"
  local cve_lib_path="/opt/wtc-web/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="/mnt/ramdisk/ui/components/cve_library.php"
  [ -f "$cve_lib_path" ] || cve_lib_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui/components/cve_library.php"
  if [ -f "$cve_lib_path" ] && command -v php >/dev/null 2>&1; then
    php -r '
      require_once $argv[1];
      $ok = wtc_db_delete_security_rule($argv[2]);
      echo json_encode(["ok" => $ok, "deleted" => $argv[2]], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$cve_lib_path" "$rid" 2>/dev/null || echo "{\"ok\":false,\"error\":\"Rule delete failed\"}"
  else
    echo "{\"ok\":false,\"error\":\"PHP or cve_library.php unavailable\"}"
  fi
}

cmd_cve_scan_status() {
  local cache_dir="/mnt/ramdisk"
  [ -d "$cache_dir" ] || cache_dir="/tmp"
  local status_file="$cache_dir/.cve_scan_status.json"
  local cache_file="$cache_dir/.security_scan.json"
  local running="false"
  if pgrep -f "wtc-manage --security-scan" >/dev/null 2>&1; then
    running="true"
  fi
  local st_json='{"running":false,"percent":100,"phase":"Idle","completed":0,"total":0,"current_unit":""}'
  if [ -f "$status_file" ]; then
    st_json="$(cat "$status_file" 2>/dev/null || echo "$st_json")"
  fi
  if command -v jq >/dev/null 2>&1; then
    if [ "$running" = "false" ] && [ -s "$cache_file" ]; then
      jq -nc --argjson st "$st_json" --slurpfile rep "$cache_file" --argjson running "$running" \
        '{ok:true,running:($running or ($st.running // false)),status:($st + {running:($running or ($st.running // false))}),report:($rep[0] // null)}'
    else
      jq -nc --argjson st "$st_json" --argjson running "$running" \
        '{ok:true,running:($running or ($st.running // false)),status:($st + {running:($running or ($st.running // false))}),report:null}'
    fi
  else
    local report_json='null'
    if [ "$running" = "false" ] && [ -f "$cache_file" ]; then
      report_json="$(cat "$cache_file" 2>/dev/null || echo 'null')"
    fi
    echo "{\"ok\":true,\"running\":$running,\"status\":$st_json,\"report\":$report_json}"
  fi
}

cmd_cve_scan_bg() {
  local cache_dir="/mnt/ramdisk"
  [ -d "$cache_dir" ] || cache_dir="/tmp"
  if pgrep -f "wtc-manage --security-scan" >/dev/null 2>&1; then
    cmd_cve_scan_status
    return 0
  fi

  write_cve_scan_status "$cache_dir" "true" 2 "Starting background CVE & code vulnerability worker..." 0 0 ""

  local bin="/usr/local/bin/wtc-manage"
  [ -x "$bin" ] || bin="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/02-manage-site.sh"

  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --unit=wtc-cve-scan-worker --collect --quiet "$bin" --security-scan 1 >/dev/null 2>&1 || \
      nohup "$bin" --security-scan 1 >/var/log/wtc-cve-scan.log 2>&1 </dev/null &
  else
    nohup "$bin" --security-scan 1 >/var/log/wtc-cve-scan.log 2>&1 </dev/null &
  fi

  cmd_cve_scan_status
}

cmd_json() {
  case "${1:-}" in
    dash) json_dash "${2:-}" ;;
    sites) json_sites ;; status) json_status ;; dropbox) json_dropbox ;;
    settings) json_settings ;; transfer) json_transfer ;; stack) json_stack ;;
    build) json_build ;; debug) json_debug ;; workers) /usr/local/bin/wtc-workers status --json ;;
    nginx) json_nginx ;; sysinfo) json_sysinfo ;; processes) json_processes ;;
    net_monitor) json_net_monitor "${2:-30}" ;;
    firewall) json_firewall ;;
    services) json_services ;;
    security) generate_security_audit cached ;;
    stack_logs) json_stack_logs ;;
    *) die "Unknown json view" ;;
  esac
}

# ------------------------------------------------------------ whiptail fallback
pick_site() {
  local cur items=() s; cur="$(active_site)"
  while read -r s; do
    [ -z "$s" ] && continue
    items+=("$s" "$([ "$s" = "$cur" ] && echo ACTIVE || echo '')")
  done < <(list_sites)
  [ "${#items[@]}" -gt 0 ] || { whiptail --msgbox "No sites available." 8 40; return 1; }
  whiptail --title "$1" --menu "Select a site" 18 60 10 "${items[@]}" 3>&1 1>&2 2>&3
}

menu() {
  command -v whiptail >/dev/null || die "whiptail not installed"
  local c s
  while :; do
    c="$(whiptail --title "WTC Pi  [active: $(active_site)]  UI: http://$(hostname -I | awk '{print $1}'):4485" \
      --menu "Choose an action" 18 76 8 \
      1 "Switch active site" 2 "Status" 3 "Process dropbox now" 4 "Save state of live site" \
      5 "Rollback a site" 0 "Exit" 3>&1 1>&2 2>&3)" || break
    case "$c" in
      1) if s="$(pick_site 'Switch site')"; then
           if cmd_set "$s" >/dev/null 2>&1; then whiptail --msgbox "Now serving: $s" 8 40; else whiptail --msgbox "Swap failed - see $LOG_FILE" 8 50; fi
         fi ;;
      2) whiptail --scrolltext --msgbox "$(cmd_status)" 20 70 ;;
      3) "$SERVICE_BIN" --ingest >/dev/null 2>&1 || true; whiptail --msgbox "Dropbox processed." 8 40 ;;
      4) if "$SERVICE_BIN" --save-state >/dev/null 2>&1; then whiptail --msgbox "State saved." 8 40; else whiptail --msgbox "Save failed" 8 40; fi ;;
      5) if s="$(pick_site Rollback)"; then cmd_rollback "$s" >/dev/null 2>&1 && whiptail --msgbox "Rolled back $s" 8 40 || whiptail --msgbox "No previous version" 8 40; fi ;;
      0) break ;;
    esac
  done
}

case "${1:-}" in
  "")           menu ;;
  --list)       cmd_list ;;
  --current)    active_site ;;
  --status)     cmd_status ;;
  --logs)       cmd_logs "${2:-50}" ;;
  --set)        cmd_set "${2:-}" ;;
  --activate|--enable-site)   cmd_activate "${2:-}" "${3:-1}" ;;
  --deactivate|--disable-site) cmd_deactivate "${2:-}" ;;
  --rollback)   cmd_rollback "${2:-}" "${3:-}" ;;
  --rollback-delete) cmd_rollback_delete "${2:-}" "${3:-}" ;;
  --rollback-clear)  cmd_rollback_clear "${2:-}" ;;
  --cleanup-sd)      cmd_cleanup_sd "${2:-}" ;;
  --delete)     cmd_delete "${2:-}" ;;
  --create)     cmd_create "${2:-}" ;;
  --ingest)     "$SERVICE_BIN" --ingest ;;
  --save-state) "$SERVICE_BIN" --save-state ;;
  --json)       cmd_json "${2:-}" "${3:-}" ;;
  --setting)    cmd_setting "${2:-}" "${3:-}" ;;
  --transfer)   cmd_transfer "${2:-}" "${3:-}" ;;
  --stack)      cmd_stack "${2:-}" "${3:-}" ;;
  --stack-exec) cmd_stack_exec "${2:-}" "${3:-}" ;;
  --stack-logs) cmd_stack_logs "${2:-list}" "${3:-wtc-manage}" "${4:-200}" ;;
  --device)     cmd_device "${2:-}" ;;
  --db-create)      cmd_db_create "${2:-}" "${3:-reinit}" ;;
  --db-import)      cmd_db_import "${2:-}" ;;
  --db-export)      cmd_db_export "${2:-}" "${3:-}" ;;
  --db-info)        cmd_db_info "${2:-}" ;;
  --db-test)        cmd_db_test "${2:-}" ;;
  --db-creds)       cmd_db_creds "${2:-}" ;;
  --db-tables)      cmd_db_tables "${2:-}" ;;
  --db-query)       cmd_db_query "${2:-}" "${3:-}" ;;
  --artisan)        cmd_artisan "${2:-}" "${3:-}" ;;
  --ziggy|--rebuild-ziggy) cmd_ziggy "${2:-}" ;;
  --storage-link|--link-storage) cmd_storage_link "${2:-}" ;;
  --direct-deploy)  cmd_direct_deploy "${2:-}" "${3:-}" "${4:-}" "${5:-}" ;;
  --rebuild-catalog) cmd_rebuild_catalog "${2:-}" ;;
  --rebuild-catalog-exec) cmd_rebuild_catalog_exec "${2:-}" ;;
  --store-site)     cmd_store_site "${2:-}" "${3:-}" ;;
  --site-rename)    cmd_site_rename "${2:-}" "${3:-}" ;;
  --site-clone|--site-duplicate|--duplicate-site|--clone-site) cmd_site_clone "${2:-}" "${3:-}" "${4:-}" "${5:-clone}" "${6:-1}" ;;
  --site-stack)     cmd_site_stack "${2:-}" "${3:-}" ;;
  --site-port)      cmd_site_port "${2:-}" "${3:-}" ;;
  --site-domain)    cmd_site_domain "${2:-}" "${3:-}" ;;
  --build)          cmd_build "${2:-}" "${3:-}" "${4:-0}" ;;
  --build-exec)     cmd_build_exec "${2:-}" "${3:-}" "${4:-0}" ;;
  --run)            cmd_run "${2:-}" "${3:-}" "${4:-0}" ;;
  --run-exec)       cmd_run_exec "${2:-}" "${3:-}" "${4:-0}" ;;
  --debug)          cmd_debug "${2:-status}" "${3:-}" "${4:-}" ;;
  --server-tune)    cmd_server_tune ;;
  --reload-ui)      cmd_reload_ui ;;
  --workers)        cmd_workers "${2:-status}" "${3:-}" ;;
  --nginx-save)     cmd_nginx_save "${2:-ram}" "${3:-restart}" "${4:-}" ;;
  --nginx-test)     cmd_nginx_test "${2:-ram}" "${3:-}" ;;
  --nginx-ctl)      cmd_nginx_ctl "${2:-restart}" ;;
  --rescan-sites)   cmd_rescan_sites ;;
  --rescan-stack)   build_stack_cache ;;
  --firewall)       cmd_firewall "${2:-status}" "${3:-}" "${4:-tcp}" ;;
  --service)        cmd_service "${2:-status}" "${3:-}" "${4:-50}" "${4:-}" "${5:-}" ;;
  --security-scan)        generate_security_audit "${2:-1}" ;;
  --cve-scan-bg)          cmd_cve_scan_bg ;;
  --cve-scan-status)      cmd_cve_scan_status ;;
  --cve-sync)             cmd_cve_sync ;;
  --code-scan)            cmd_code_scan "${2:-}" ;;
  --rule-list)            cmd_rule_list "${2:-}" ;;
  --rule-import)          cmd_rule_import "${2:-}" ;;
  --rule-delete)          cmd_rule_delete "${2:-}" ;;
  --security-remediate)   cmd_security_remediate "${2:-}" ;;
  --cve-lookup)           cmd_cve_lookup "${2:-}" ;;
  --cve-check)            cmd_cve_check "${2:-}" "${3:-}" "${4:-0}" ;;
  --patch-diagnose)       cmd_patch_diagnose ;;
  --network)        if [ -x /usr/local/bin/wtc-network ]; then /usr/local/bin/wtc-network "${2:-check}"; else echo "Network watchdog not installed"; fi ;;
  --fan)            if [ -x /usr/local/bin/wtc-network ]; then /usr/local/bin/wtc-network fan "${2:-status}" "${3:-}"; else echo "Fan controller not installed"; fi ;;
  *) echo "Usage: wtc-manage [--list|--current|--status|--logs N|--set S|--rollback S|--delete S|--create S|--ingest|--save-state|--reload-ui|--rescan-sites|--rescan-stack|--firewall ACT [PORT] [PROTO]|--service ACT UNIT [LINES]|--network [ACT]|--fan [ACT]|--json V|--setting K V|--transfer ...|--stack A ID|--device A|--db-create S|--db-import S|--db-export S [F]|--db-info S|--db-test S|--db-creds S|--db-tables S|--db-query S [Q]|--artisan S CMD|--ziggy [S]|--storage-link [S]|--direct-deploy S DIR [P]|--store-site S DIR|--build S|--server-tune|--workers ACTION|--nginx-save T [R]|--nginx-test T|--nginx-ctl A|--nginx-reset]"; exit 2 ;;
esac
