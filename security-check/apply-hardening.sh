#!/usr/bin/env bash
# =============================================================================
# apply-hardening.sh — 在 ECS 上按「逐条确认」执行加固（宝塔 + Alibaba Cloud Linux 3）
#
# 设计：默认 dry-run；只有显式加 --yes 才落地。每次落地都先备份、再 nginx -t，
#       t 失败自动回滚，成功则打印回滚命令。
#
# 用法：
#   bash apply-hardening.sh headers  --root /www/wwwroot/study --site 8.137.154.114 [--yes]
#   bash apply-hardening.sh sshd     [--yes]
#   bash apply-hardening.sh verify   --site 8.137.154.114
#   bash apply-hardening.sh rollback /www/backup/hardening-YYYYmmdd-HHMMSS
#
# 不做的事：不改安全组（需云控制台/CLI，见报告 C-1）、不动注释掉的 HSTS、
#          不重启 sshd 之外的任何服务、不封禁任何 IP。
# =============================================================================
set -euo pipefail
export LC_ALL=C

TS="$(date +%Y%m%d-%H%M%S)"
BK="/www/backup/hardening-$TS"
NGINX_BIN="/www/server/nginx/sbin/nginx"
CMD="${1:-}"; shift || true

ROOT=""; SITE=""; YES=0; TARGET=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root)   ROOT="${2:-}"; shift 2 ;;
    --site)   SITE="${2:-}"; shift 2 ;;
    --yes)    YES=1; shift ;;
    -*)       echo "未知参数: $1" >&2; exit 2 ;;
    *)        TARGET="$1"; shift ;;
  esac
done

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '   [OK] %s\n' "$*"; }
warn() { printf '   [!!] %s\n' "$*"; }
need_root() { [[ "${EUID:-1}" -eq 0 ]] || { echo "需要 root 执行" >&2; exit 1; }; }

# ---------------------------------------------------------------- headers ----
apply_headers() {
  [[ -n "$ROOT" && -n "$SITE" ]] || { echo "用法: headers --root /www/wwwroot/study --site 域名或IP [--yes]" >&2; exit 2; }
  local rewrite="/www/server/panel/vhost/rewrite/${SITE}.conf"
  local vhost="/www/server/panel/vhost/nginx/${SITE}.conf"
  local src="$ROOT/deploy/nginx/bt-rewrite-hardened.conf"

  [[ -f "$vhost" ]] || { echo "找不到站点配置: $vhost（先在宝塔里建站）" >&2; exit 1; }
  [[ -x "$NGINX_BIN" ]] || { echo "找不到宝塔 nginx: $NGINX_BIN" >&2; exit 1; }

  say "将要做的事"
  echo "   1) 备份 $rewrite  -> $BK/"
  echo "   2) 写入加固伪静态（7 个安全头 + 探测路径 404 + location 内不再用 add_header）"
  echo "   3) nginx -t；失败自动回滚"
  echo "   4) reload 并用 curl 验证响应头"

  if [[ -n "$src" && -f "$src" ]]; then
    say "伪静态来源: $src"
  else
    warn "包内未找到 deploy/nginx/bt-rewrite-hardened.conf，将使用脚本内置副本"
  fi

  if [[ "$YES" -ne 1 ]]; then
    say "DRY-RUN（未落地）。确认无误后重跑并加 --yes"
    return 0
  fi

  need_root

  mkdir -p "$BK"
  [[ -f "$rewrite" ]] && cp -a "$rewrite" "$BK/rewrite-${SITE}.conf" || true
  cp -a "$vhost" "$BK/vhost-${SITE}.conf"

  if [[ -f "$src" ]]; then
    cp -a "$src" "$rewrite"
  else
    cat > "$rewrite" <<'EOF'
add_header X-Content-Type-Options      "nosniff" always;
add_header X-Frame-Options             "DENY" always;
add_header Referrer-Policy             "no-referrer" always;
add_header Cross-Origin-Opener-Policy  "same-origin" always;
add_header Cross-Origin-Resource-Policy "same-origin" always;
add_header Permissions-Policy          "camera=(), microphone=(), geolocation=(), payment=(), usb=(), magnetometer=(), gyroscope=(), accelerometer=()" always;
add_header Content-Security-Policy     "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https://*.supabase.co; connect-src 'self' https://*.supabase.co wss://*.supabase.co; font-src 'self' data:; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'; worker-src 'none'" always;

location ^~ /.well-known/ { try_files $uri =404; }
location ~ /\.(?!well-known) { return 404; }
location ~* \.(map|sql|bak|old|swp|swo|log|ini|conf|env|yml|yaml)$ { return 404; }
location /assets/ { try_files $uri =404; expires 365d; access_log off; }
location = /index.html    { expires -1; }
location = /theme-init.js { expires -1; }
location / { try_files $uri $uri/ /index.html; }
EOF
  fi

  # 站点配置里必须 include 伪静态
  if ! grep -q "vhost/rewrite/${SITE}.conf" "$vhost"; then
    say "站点配置缺少 rewrite include，补一行"
    sed -i "0,/^}/s|^}|    include /www/server/panel/vhost/rewrite/${SITE}.conf;\n}|" "$vhost"
  fi

  say "nginx -t"
  if ! "$NGINX_BIN" -t; then
    warn "语法校验失败，正在回滚"
    [[ -f "$BK/rewrite-${SITE}.conf" ]] && cp -a "$BK/rewrite-${SITE}.conf" "$rewrite"
    cp -a "$BK/vhost-${SITE}.conf" "$vhost"
    "$NGINX_BIN" -t || true
    exit 1
  fi
  ok "语法通过"

  "$NGINX_BIN" -s reload && ok "已 reload"

  say "回滚命令（保存好）"
  echo "   bash $0 rollback $BK"
}

# ------------------------------------------------------------------ sshd ----
apply_sshd() {
  need_root
  local cfg=/etc/ssh/sshd_config
  say "SSH 加固预检"
  if [[ ! -s /root/.ssh/authorized_keys ]]; then
    warn "未发现 /root/.ssh/authorized_keys：此时关闭密码登录会立刻锁死自己，已中止"
    echo "   先配置密钥登录并验证成功，再重跑本条"
    exit 1
  fi
  echo "   现有 authorized_keys 行数: $(grep -c . /root/.ssh/authorized_keys)"
  echo "   现有配置: $(grep -Ei '^(PermitRootLogin|PasswordAuthentication)' "$cfg" | tr '\n' ' ')"

  if [[ "$YES" -ne 1 ]]; then
    say "DRY-RUN：将设置 PermitRootLogin prohibit-password、PasswordAuthentication no"
    echo "   先确认这个命令能免密登录成功，再重跑并加 --yes："
    echo "   ssh -o BatchMode=yes root@\$(hostname -I | awk '{print \$1}') 'echo KEY_LOGIN_OK'"
    return 0
  fi

  mkdir -p "$BK"; cp -a "$cfg" "$BK/"
  sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' "$cfg"
  sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/'  "$cfg"
  sshd -t || { warn "sshd -t 失败，回滚"; cp -a "$BK/sshd_config" "$cfg"; exit 1; }
  systemctl reload sshd && ok "已 reload sshd（当前会话不断开）"
  say "回滚命令"
  echo "   cp -a $BK/sshd_config /etc/ssh/sshd_config && systemctl reload sshd"
}

# ---------------------------------------------------------------- verify ----
verify() {
  [[ -n "$SITE" ]] || { echo "用法: verify --site 域名或IP" >&2; exit 2; }
  say "响应头验证 https://$SITE/"
  curl -sI -k --max-time 8 "https://$SITE/" | grep -Ei 'strict-transport|x-content-type|x-frame|referrer|cross-origin|permissions-policy|content-security' || warn "未看到安全头"
  say "探测路径应为 404"
  for p in /.env /.git/config /assets/not-exist.js; do
    printf '   %-22s %s\n' "$p" "$(curl -so /dev/null -k --max-time 8 -w '%{http_code}' "https://$SITE$p")"
  done
  say "8080（若仍开放）"
  curl -sI --max-time 8 "http://$SITE:8080/" | grep -Ei 'x-content-type|content-security' || warn "8080 无安全头 / 不可达"
}

# -------------------------------------------------------------- rollback ----
rollback() {
  need_root
  [[ -n "$TARGET" && -d "$TARGET" ]] || { echo "用法: rollback /www/backup/hardening-YYYYmmdd-HHMMSS" >&2; exit 2; }
  say "回滚目录: $TARGET"
  for f in "$TARGET"/*; do
    [[ -f "$f" ]] || continue
    local base; base="$(basename "$f")"
    case "$base" in
      sshd_config)            cp -a "$f" /etc/ssh/sshd_config && systemctl reload sshd && ok "sshd_config 已恢复" ;;
      vhost-*.conf)           cp -a "$f" "/www/server/panel/vhost/nginx/${base#vhost-}" && ok "站点配置已恢复: ${base#vhost-}" ;;
      rewrite-*.conf)         cp -a "$f" "/www/server/panel/vhost/rewrite/${base#rewrite-}" && ok "伪静态已恢复: ${base#rewrite-}" ;;
      *)                      warn "跳过未知备份: $base" ;;
    esac
  done
  "$NGINX_BIN" -t && "$NGINX_BIN" -s reload && ok "nginx 已 reload"
}

case "$CMD" in
  headers)  apply_headers ;;
  sshd)     apply_sshd ;;
  verify)   verify ;;
  rollback) rollback ;;
  *) sed -n '2,16p' "$0"; exit 0 ;;
esac
