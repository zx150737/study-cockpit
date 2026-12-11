#!/usr/bin/env bash
# =============================================================================
# aliyun-ecs-readonly.sh — 阿里云 ECS (Alibaba Cloud Linux 3) + 宝塔 只读安全巡检
#
# 定位: 只读。不写文件、不改配置、不重启、不封禁、不清理。
# 输出: Markdown 到 stdout（可用 --out 落盘，落盘只写到指定路径）。
#
# 用法:
#   bash aliyun-ecs-readonly.sh                          # 输出到终端
#   bash aliyun-ecs-readonly.sh --out /root/audit.md     # 顺带落盘一份
#   bash aliyun-ecs-readonly.sh --site https://a.example/ --site http://ip:8080/
#
# 建议 root 执行（部分项需要读 /etc/shadow 元信息、journalctl、nginx 日志）。
# 非 root 也可跑，缺失项会标注 SKIP 而不是中断。
# =============================================================================
set -uo pipefail
export LC_ALL=C

OUT=""; SITES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)  OUT="${2:-}"; shift 2 ;;
    --site) SITES+=("${2:-}"); shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ -n "$OUT" ]]; then exec > >(tee "$OUT"); fi

HOST="$(hostname 2>/dev/null || echo unknown)"
TS="$(date '+%F %T %Z')"
FINDINGS=()   # LEVEL|ID|标题|证据

add() { FINDINGS+=("$1|$2|$3|$4"); }
h()   { printf '\n### %s\n\n' "$*"; }
h1()  { printf '\n## %s\n\n' "$*"; }
mask() {
  sed -E 's/eyJ[A-Za-z0-9_-]{12,}/[REDACTED_JWT]/g;
          s/sbp_[A-Za-z0-9]{8,}/[REDACTED_PUBKEY]/g;
          s/(AKID|LTAI)[A-Za-z0-9]{10,}/[REDACTED_AK]/g;
          s/(PRIVATE KEY-----)[A-Za-z0-9+\/=]*/\1[REDACTED]/g' 2>/dev/null
}
# run "<命令原文>" [最大行数]
run() {
  local cmd="$1" max="${2:-30}"
  printf '```text\n$ %s\n' "$cmd"
  bash -c "$cmd" 2>&1 | head -n "$max" | mask
  printf '```\n'
}
have() { command -v "$1" >/dev/null 2>&1; }

printf '<!-- 只读巡检 %s @ %s | 生成于 %s -->\n\n' "$HOST" "$TS" "$(date -Iseconds)"
printf '# 阿里云 ECS 安全巡检报告（只读）\n\n'
printf -- '- 主机名: `%s`\n- 巡检时间: `%s`\n- 执行身份: `%s` (uid=%s)\n- 脚本: `aliyun-ecs-readonly.sh`\n' \
  "$HOST" "$TS" "$(id -un 2>/dev/null || echo unknown)" "$(id -u 2>/dev/null || echo '?')"

# =============================================================================
h1 "0. 系统与环境基线"
# =============================================================================
run "cat /etc/os-release | head -n 8" 12
run "uname -r && uname -m" 4
run "uptime" 2
run "date; timedatectl 2>/dev/null | head -n 6" 8

h "资源与磁盘"
run "free -h" 6
run "df -hT | grep -Ev 'tmpfs|devtmpfs' | head -n 14" 16
run "df -i | grep -Ev 'tmpfs|devtmpfs' | head -n 10" 12

# Swap 判定
SWAP_TOTAL="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
MEM_AVAIL="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
if [[ "${SWAP_TOTAL:-0}" -eq 0 && "${MEM_AVAIL:-0}" -lt 204800 ]]; then
  add "中" "P1-SWAP" "无 Swap 且可用内存 <200MB（易 OOM）" "SwapTotal=${SWAP_TOTAL}kB MemAvailable=${MEM_AVAIL}kB"
fi
for mnt in /; do
  use="$(df -P "$mnt" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')"
  if [[ -n "${use:-}" && "$use" -ge 85 ]]; then
    add "中" "P1-DISK" "根分区使用率 ${use}%（宝塔日志易撑爆磁盘）" "df / => ${use}%"
  fi
done

# =============================================================================
h1 "1. 监听端口与暴露面（主机侧）"
# =============================================================================
run "ss -tulnp 2>/dev/null | head -n 40" 42
h "绑定 0.0.0.0 / :: 的端口"
run "ss -tulnp 2>/dev/null | awk 'NR>1 && (\$5 ~ /^0\.0\.0\.0:/ || \$5 ~ /^\[::\]:/)' | head -n 30" 32

for p in 3306 6379 9200 27017 5432 11211 8888; do
  if ss -tulnp 2>/dev/null | awk '{print $5}' | grep -qE "(\[::\]|0\.0\.0\.0):${p}\$"; then
    case "$p" in
      3306|6379|9200|27017|5432|11211)
        add "高" "P0-PORT-$p" "数据库/中间件端口 ${p} 对全网监听" "ss => 0.0.0.0:${p}" ;;
      8888)
        add "中" "P1-PORT-8888" "宝塔面板端口 8888 对全网监听，应仅放行管理 IP" "ss => 0.0.0.0:8888" ;;
    esac
  fi
done

h "防火墙状态（云安全组是实际第一道墙，此处仅看系统内）"
run "systemctl is-active firewalld 2>/dev/null; systemctl is-active iptables 2>/dev/null; iptables -S 2>/dev/null | head -n 15" 20

# =============================================================================
h1 "2. 账户与登录"
# =============================================================================
h "UID=0 账户"
run "awk -F: '\$3==0 {print \$1\" uid=0 shell=\"\$7}' /etc/passwd" 10
h "可登录 shell 的账户"
run "awk -F: '\$7 !~ /(nologin|false|sync|shutdown|halt)\$/ {print \$1\" uid=\"\$3\" \"\$7}' /etc/passwd | head -n 25" 27
h "账户文件修改时间（近期改动需关注）"
run "stat -c '%n  mtime=%y' /etc/passwd /etc/shadow /etc/group /etc/sudoers 2>/dev/null" 8
h "sudo 权限"
run "getent group wheel sudo 2>/dev/null; ls -l /etc/sudoers.d/ 2>/dev/null" 12
h "最近登录 / 当前会话"
run "last -n 20 2>/dev/null" 22
run "who 2>/dev/null" 8
run "lastb -n 10 2>/dev/null || echo '(无 btmp 记录)'" 12

ROOTLOGIN_LAST="$(last -n 5 root 2>/dev/null | grep -c 'pts/' || true)"
if [[ "${ROOTLOGIN_LAST:-0}" -gt 0 ]]; then
  add "低" "P2-ROOTLOGIN" "近期存在 root 通过 pts 登录记录，请核对来源 IP 与时段" "last root => ${ROOTLOGIN_LAST} 条 pts 记录"
fi

# =============================================================================
h1 "3. SSH 配置"
# =============================================================================
if [[ "${EUID:-1}" -eq 0 ]] && have sshd; then
  run "sshd -T 2>/dev/null | grep -Ei '^(port|permitrootlogin|passwordauthentication|pubkeyauthentication|permitemptypasswords|maxauthtries|x11forwarding|allowusers|listenaddress)'" 14
else
  echo '```text'
  echo '# 非 root 或无 sshd，回退读取配置文件'
  grep -Ei '^[[:space:]]*(Port|PermitRootLogin|PasswordAuthentication|PubkeyAuthentication|PermitEmptyPasswords|MaxAuthTries|AllowUsers)' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | head -n 15
  echo '```'
fi
RPL="$(grep -Eih '^[[:space:]]*PermitRootLogin' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}' | tail -n1)"
PWA="$(grep -Eih '^[[:space:]]*PasswordAuthentication' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}' | tail -n1)"
[[ "${RPL:-yes}" == "yes" ]] && add "中" "P1-SSH-ROOT" "PermitRootLogin=yes，root 可直接密码登录" "sshd_config PermitRootLogin=${RPL:-未显式配置(默认yes)}"
[[ "${PWA:-yes}" != "no" ]] && add "中" "P1-SSH-PWD" "PasswordAuthentication 未关闭，暴露在公网时会被持续爆破" "sshd_config PasswordAuthentication=${PWA:-未显式配置(默认yes)}"

# =============================================================================
h1 "4. 持久化与自启动（挖矿木马常驻手法）"
# =============================================================================
h "所有用户 crontab"
for u in $(cut -d: -f1 /etc/passwd); do
  c="$(crontab -l -u "$u" 2>/dev/null | grep -Ev '^\s*(#|$)' | head -n 10)"
  [[ -n "$c" ]] && printf '```text\n[%s]\n%s\n```\n' "$u" "$c"
done
echo
h "系统级定时目录"
run "ls -l /etc/cron.d/ /etc/cron.daily/ /etc/cron.hourly/ 2>/dev/null | head -n 20; cat /etc/crontab 2>/dev/null | grep -Ev '^\s*(#|$)' | head -n 10" 26
h "systemd timer / 已启用单元（可疑项）"
run "systemctl list-timers --all --no-pager 2>/dev/null | head -n 15" 17
run "systemctl list-unit-files --state=enabled --no-pager 2>/dev/null | grep -vEi '^(sshd|crond|network|firewalld|rsyslog|systemd-|dbus|chronyd|aliyun|bt\.service|nginx|php|mysqld|auditd|irqbalance|kdump|tuned|NetworkManager|polkit|getty|user@)' | head -n 20" 22
h "rc.local / ld.so.preload（rootkit 指示）"
run "cat /etc/rc.local 2>/dev/null | head -n 10; echo '---'; cat /etc/ld.so.preload 2>/dev/null || echo '(无 ld.so.preload)'" 16

if [[ -s /etc/ld.so.preload ]]; then
  add "高" "P0-LDPRELOAD" "/etc/ld.so.preload 非空，需立即核对是否为恶意预加载" "见上文 /etc/ld.so.preload 输出"
fi

# =============================================================================
h1 "5. 认证日志异常"
# =============================================================================
h "SSH 失败（近 24h，Top 源 IP）"
run "journalctl -u sshd --since '24 hours ago' --no-pager 2>/dev/null | grep -ci 'failed' || true" 4
run "journalctl -u sshd --since '24 hours ago' --no-pager 2>/dev/null | grep -oE 'from [0-9]{1,3}(\.[0-9]{1,3}){3}' | awk '{print \$2}' | sort | uniq -c | sort -rn | head -n 12" 14
h "SSH 成功登录（近 24h）"
run "journalctl -u sshd --since '24 hours ago' --no-pager 2>/dev/null | grep -i 'Accepted' | tail -n 12" 14
h "/var/log/secure 兜底（若 journal 无 rotation）"
run "ls -lh /var/log/secure* 2>/dev/null | head -n 5; grep -ci 'Failed password' /var/log/secure 2>/dev/null || true" 8

TOP_FAIL="$(journalctl -u sshd --since '24 hours ago' --no-pager 2>/dev/null | grep -oE 'from [0-9.]+' | awk '{print $2}' | sort | uniq -c | sort -rn | head -n1)"
FAIL_N="$(echo "${TOP_FAIL:-}" | awk '{print $1}')"
if [[ -n "${FAIL_N:-}" && "${FAIL_N}" -ge 10 ]]; then
  add "中" "P1-BRUTEFORCE" "单 IP SSH 失败 ${FAIL_N} 次/24h，正在被爆破" "${TOP_FAIL}"
fi

# =============================================================================
h1 "6. Web 访问日志异常（宝塔 /www/wwwlogs）"
# =============================================================================
LOGS="$(ls -1 /www/wwwlogs/*.log 2>/dev/null | grep -Ei '(access|nginx)' | head -n 6)"
run "ls -lh /www/wwwlogs/*.log 2>/dev/null | head -n 10" 12
if [[ -n "$LOGS" ]]; then
  for pat in '\.\./' 'union[[:space:]]+select' 'cmd=' '/\.env' '/\.git/config' 'phpmyadmin|wp-login|xmlrpc\.php' '/actuator'; do
    h "模式 \`${pat}\`（每类最多 5 条）"
    printf '```text\n'
    grep -hiE "$pat" $LOGS 2>/dev/null | tail -n 5 | cut -c1-240 | mask
    printf '```\n'
  done
  h "状态码分布（前 8）"
  run "awk '{print \$9}' $LOGS 2>/dev/null | sort | uniq -c | sort -rn | head -n 8" 10
else
  echo '_未发现 /www/wwwlogs 访问日志（站点可能未启用日志或路径不同）_'
fi

# =============================================================================
h1 "7. 进程与网络关联"
# =============================================================================
run "ps aux --sort=-%cpu | head -n 12" 14
run "ps aux --sort=-%mem | head -n 8" 10
h "对外 ESTABLISHED 连接"
run "ss -tnp state established 2>/dev/null | head -n 20" 22
h "已删除但仍运行的进程（常见于被替换的木马）"
run "ls -l /proc/*/exe 2>/dev/null | grep -i 'deleted' | head -n 10 || echo '(无)'" 12
h "挖矿/远控常见特征"
run "ps aux 2>/dev/null | grep -Ei 'xmrig|kdevtmpfsi|kinsing|minerd|masscan|zmap|tsm|ddgs|\.\/[a-z]{6,}\b' | grep -v grep | head -n 10 || echo '(无匹配)'" 12

# =============================================================================
h1 "8. 可疑文件"
# =============================================================================
h "临时目录近 7 天可执行文件"
run "find /tmp /dev/shm /var/tmp -maxdepth 2 -type f -perm -u+x -mtime -7 2>/dev/null | head -n 20 || echo '(无)'" 22
h "站点目录近 3 天被改动的脚本"
run "find /www/wwwroot -maxdepth 4 -type f \\( -name '*.php' -o -name '*.js' -o -name '*.html' \\) -mtime -3 2>/dev/null | head -n 15 || echo '(无 / 无权限)'" 17
h "站点目录隐藏文件（webshell 常藏匿）"
run "find /www/wwwroot -maxdepth 3 -name '.*' -type f 2>/dev/null | head -n 15 || echo '(无)'" 17
h "带 setuid 的非常规可执行文件"
run "find / -xdev -perm -4000 -type f 2>/dev/null | grep -vE '/(bin|sbin|usr/bin|usr/sbin|usr/lib|usr/libexec)/' | head -n 10 || echo '(无异常)'" 12

# =============================================================================
h1 "9. 宝塔专项（只读）"
# =============================================================================
if [[ -d /www/server/panel ]]; then
  run "systemctl is-active bt 2>/dev/null; cat /www/server/panel/data/port.pl 2>/dev/null | sed 's/^/面板端口: /'" 6
  echo
  printf '```text\n安全入口: %s\n```\n' "$(head -c 6 /www/server/panel/data/admin_path.pl 2>/dev/null)******（已脱敏，仅核对是否存在）"
  run "cat /www/server/panel/data/limitip.conf 2>/dev/null || echo '(未配置面板 IP 白名单 limitip.conf)'" 8
  run "ls -1 /www/server/panel/vhost/nginx/*.conf 2>/dev/null | head -n 20" 22
  h "站点 TLS 证书到期时间"
  printf '```text\n'
  for d in /www/server/panel/vhost/cert/*/; do
    [[ -f "${d}fullchain.pem" ]] || continue
    printf '%-40s %s\n' "$(basename "$d")" "$(openssl x509 -enddate -noout -in "${d}fullchain.pem" 2>/dev/null | cut -d= -f2)"
  done
  printf '```\n'
  h "nginx 版本隐藏 / 安全头"
  run "grep -RniE 'server_tokens|add_header' /www/server/nginx/conf/nginx.conf /www/server/panel/vhost/nginx/*.conf 2>/dev/null | head -n 15 || echo '(未配置 server_tokens/add_header)'" 17
else
  echo '_未检测到宝塔面板（/www/server/panel 不存在）_'
fi

# =============================================================================
h1 "10. 阿里云组件"
# =============================================================================
run "systemctl is-active aliyun-service 2>/dev/null; systemctl is-active AliYunDun 2>/dev/null; systemctl is-active AliYunDunUpdate 2>/dev/null" 6
run "ps aux 2>/dev/null | grep -E 'AliYunDun|aliyun-service|assist_daemon' | grep -v grep | awk '{print \$1, \$11, \$12}' | head -n 8 || echo '(未见安全中心/云助手进程)'" 10

# =============================================================================
h1 "11. 结论汇总"
# =============================================================================
printf '| 级别 | 编号 | 结论 | 证据 |\n|---|---|---|---|\n'
if [[ ${#FINDINGS[@]} -eq 0 ]]; then
  printf '| - | - | 未命中脚本内置的规则 | - |\n'
else
  for f in "${FINDINGS[@]}"; do
    IFS='|' read -r lv id title ev <<<"$f"
    printf '| %s | %s | %s | %s |\n' "$lv" "$id" "${title//|/ }" "${ev//|/ }"
  done
fi
printf '\n> 本脚本仅采集证据，不做任何变更。修复动作需逐条确认后单独执行。\n'
printf '> 分级口径：高=可直接导致入侵/数据外泄；中=显著放大攻击面或影响可用性；低=需结合上下文确认。\n'
