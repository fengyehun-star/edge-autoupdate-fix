#!/bin/bash
#
# fix-edge-autoupdate.sh
# ---------------------------------------------------------------------------
# 目标：在 macOS 12 上关闭 Microsoft Edge 的自动更新，
#       同时【保持】收藏同步与扩展功能正常。
#
# ─────────────────────────────────────────────────────────────────────────
# 重要结论（已由实测证据推翻早期方案，务必先读）：
#
#   ✗ 用「托管偏好策略 / 配置描述文件」禁止自动更新 —— 在本机【不可能生效】。
#     原因：EdgeUpdater 的 ManagedPreferencePolicyManager 有一道闸门
#           HasActiveDevicePolicies()，其取值来自
#           base::IsManagedOrEnterpriseDevice() = IsManagedDevice() || IsEnterpriseDevice()
#           · IsManagedDevice()   需要 MDM 注册（profiles status -type enrollment）
#           · IsEnterpriseDevice() 需要 AD/LDAP 域加入（OpenDirectory）
#           独立 Mac 两者都不满足 → 闸门恒为 false → 策略被丢弃。
#     实证：updater_history.jsonl 中
#           "Update": { "prevailingSource": "Default",
#                       "valuesBySource": { "Default": 1, "Managed Preferences": 0 } }
#           即策略被正确读入（0 = 禁用更新），但 prevailingSource 仍是 Default，
#           没赢过默认值 → 更新照常发生。
#
#   ✓ 真正有效的机制是下面三层（本脚本就是来装这三层的）：
#       L1  /etc/hosts 只屏蔽【下载 CDN】，并放行 edge.microsoft.com
#           → 更新器即使查到新版本也下不到安装包；同步/扩展不受影响。
#       L2  把 /Applications/Microsoft Edge.app 归属改为 root:wheel 且 go-w
#           → 用户态 EdgeUpdater 无法把新版本写进 .app（实测 EACCES）。
#           注意：这一步必须做。之前 app 是 maples:admin（用户可写），
#           所以更新器能直接原地替换 —— 这正是 Edge 一度被升到 154 的路径。
#       L3  卸载并持久禁用 com.microsoft.EdgeUpdater.wake（每 3600 秒触发
#           `EdgeUpdater --wake-all` 的 LaunchAgent），并 uchg 锁定其 plist
#           → 从源头掐掉定时更新检查。这是最干净的一层。
#
#   ✗ 不要给 Edge / EdgeUpdater 打二进制补丁。
#       · app 带 hardened runtime（codesign flags=0x12a00 ...runtime），
#         改一个字节签名即失效，应用直接无法启动（AMFI 拒绝加载）。
#       · 用户态的 EdgeUpdater 副本会在 `--install` 时被重新解压覆盖，
#         补丁活不过一次运行。
# ---------------------------------------------------------------------------
#
# 用法：
#   sudo bash fix-edge-autoupdate.sh --dry-run   # 只打印将执行的动作
#   sudo bash fix-edge-autoupdate.sh             # 实际执行
#
# 回滚：sudo bash rollback-edge-autoupdate.sh
# ---------------------------------------------------------------------------

set -u

HOSTS_FILE="/etc/hosts"
BLOCKED_HOST="edge.microsoft.com"      # 必须放行：它同时承载 sync / 扩展下载
EDGE_APP="/Applications/Microsoft Edge.app"

# 只拦「下载安装包」用的 CDN。这些域名不承载 sync、不承载扩展商店。
CDN_HOSTS=(
  "msedge.sb.tlu.dl.delivery.mp.microsoft.com"
  "msedge.sf.tlu.dl.delivery.mp.microsoft.com"
  "dl.delivery.mp.microsoft.com"
)

MARK_BEGIN="# >>> edge-autoupdate-fix >>>"
MARK_END="# <<< edge-autoupdate-fix <<<"

WAKE_LABEL="com.microsoft.EdgeUpdater.wake"

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/Users/Shared/edge-fix-backup-${TS}"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

if [ -t 1 ]; then
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLD=$'\033[1m'; RST=$'\033[0m'
else
  RED=''; GRN=''; YEL=''; BLD=''; RST=''
fi
ok()   { printf '%s  [OK]%s %s\n' "$GRN" "$RST" "$1"; }
warn() { printf '%s  [!!]%s %s\n' "$YEL" "$RST" "$1"; }
err()  { printf '%s  [XX]%s %s\n' "$RED" "$RST" "$1"; }
hdr()  { printf '\n%s=== %s ===%s\n' "$BLD" "$1" "$RST"; }
info() { printf '      %s\n' "$1"; }
dry()  { printf '      [dry-run] %s\n' "$1"; }
die()  { err "$1"; exit 1; }

# ---------------------------------------------------------------------------
# 0. 前置检查
# ---------------------------------------------------------------------------
hdr "0. 前置检查"

if [ "$DRY_RUN" = 0 ] && [ "$(id -u)" -ne 0 ]; then
  die "需要 root 权限。请用：sudo bash $0"
fi

CONSOLE_USER="$(stat -f %Su /dev/console)"
[ -z "$CONSOLE_USER" ] && CONSOLE_USER="$(logname 2>/dev/null || echo "${SUDO_USER:-}")"
[ -z "$CONSOLE_USER" ] && die "无法确定控制台用户"
if [ "$CONSOLE_USER" = "root" ]; then
  CONSOLE_USER="${SUDO_USER:-}"
  [ -z "$CONSOLE_USER" ] && die "无法确定控制台用户（当前登录控制台的是 root）"
fi

CONSOLE_HOME="$(dscl . -read "/Users/${CONSOLE_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -z "$CONSOLE_HOME" ] && CONSOLE_HOME="/Users/${CONSOLE_USER}"
CONSOLE_UID="$(id -u "$CONSOLE_USER")"

info "控制台用户 : ${CONSOLE_USER} (uid=${CONSOLE_UID})"
info "用户主目录 : ${CONSOLE_HOME}"
info "备份目录   : ${BACKUP_DIR}"

[ -d "$EDGE_APP" ] || die "未找到 ${EDGE_APP}"

APP_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${EDGE_APP}/Contents/Info.plist" 2>/dev/null || echo '?')"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${EDGE_APP}/Contents/Info.plist" 2>/dev/null || echo '?')"
SYS_VER="$(sw_vers -productVersion)"
info "Edge 版本  : ${APP_VER}  (要求最低系统 ${MIN_OS}，本机 ${SYS_VER})"

# 前置提醒：如果当前 Edge 要求的系统高于本机，它根本启动不了，先还原再谈别的
if [ "$MIN_OS" != "?" ]; then
  HIGHER="$(printf '%s\n%s\n' "$MIN_OS" "$SYS_VER" | sort -V | tail -1)"
  if [ "$HIGHER" = "$SYS_VER" ]; then
    ok "系统版本检查：Edge 要求 >= ${MIN_OS}，本机 ${SYS_VER} —— 兼容"
  else
    err "系统版本检查：Edge 要求 >= ${MIN_OS}，本机只有 ${SYS_VER} —— 这个 Edge 启动不了！"
    err "请先用兼容版本的 DMG（如 150.x）还原，再重新运行本脚本。"
  fi
fi

if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$BACKUP_DIR" || die "无法创建备份目录 ${BACKUP_DIR}"
  ok "备份目录已建立"
fi

# ---------------------------------------------------------------------------
# 1. 备份
# ---------------------------------------------------------------------------
hdr "1. 备份现有配置"

backup_file() {
  local src="$1" name="$2"
  if [ -e "$src" ]; then
    if [ "$DRY_RUN" = 1 ]; then
      dry "备份 ${src}"
    else
      cp -p "$src" "${BACKUP_DIR}/${name}" 2>/dev/null \
        && ok "已备份 ${src}" || warn "备份失败（可忽略）：${src}"
    fi
  else
    info "不存在，跳过：${src}"
  fi
}

backup_file "$HOSTS_FILE" "hosts"
backup_file "${CONSOLE_HOME}/Library/LaunchAgents/${WAKE_LABEL}.plist" "wake-agent.plist"

if [ "$DRY_RUN" = 0 ]; then
  {
    echo "# 修复前状态快照  (${TS})"
    echo "# 控制台用户: ${CONSOLE_USER}"
    echo "--- Edge app 归属 ---"
    ls -ld "$EDGE_APP" 2>/dev/null
    echo "--- hosts 中与 edge 有关的行 ---"
    grep -n -i "edge" "$HOSTS_FILE" 2>/dev/null || echo "(无)"
    echo "--- wake agent 是否被加载 ---"
    launchctl list 2>/dev/null | grep -i "EdgeUpdater" || echo "(未加载)"
  } > "${BACKUP_DIR}/STATE-BEFORE.txt"
  ok "状态快照已写入 ${BACKUP_DIR}/STATE-BEFORE.txt"
fi

# ---------------------------------------------------------------------------
# 2. L1 —— /etc/hosts：放行 edge.microsoft.com，只拦下载 CDN
# ---------------------------------------------------------------------------
hdr "2. L1 修正 /etc/hosts"

# 一次 awk 单遍完成三件事（幂等，可反复执行）：
#   a) 删掉对 edge.microsoft.com 的屏蔽  —— 它同时承载 sync 与扩展下载，
#      屏蔽它 = 收藏同步失败 + 扩展装不上，这正是本脚本要修的核心问题
#   b) 删掉本脚本旧的标记块
#   c) 删掉早期手工写下的「裸」CDN 屏蔽行，避免与标记块重复
# 然后追加一个受控的标记块，只屏蔽三个下载 CDN。
#
# 注意：这里刻意不使用 `sed -i ''`。BSD sed 的 -i 需要一个后缀参数，
#      而空参数在部分 shell 下会被吞掉，导致正则被当成文件名而静默失败。
#      awk + 临时文件回写没有这个隐患。
if [ "$DRY_RUN" = 1 ]; then
  dry "重写 ${HOSTS_FILE}："
  dry "  · 移除对 ${BLOCKED_HOST} 的屏蔽（恢复收藏同步与扩展）"
  dry "  · 移除旧标记块与「裸」CDN 行"
  dry "  · 追加受控标记块："
  for h in "${CDN_HOSTS[@]}"; do dry "      0.0.0.0 ${h}"; done
else
  [ -w "$HOSTS_FILE" ] || die "${HOSTS_FILE} 不可写（可能被 chflags 锁住）"
  cp -p "$HOSTS_FILE" "${BACKUP_DIR}/hosts.before" 2>/dev/null

  HOSTS_TMP="$(mktemp /tmp/edge-hosts.XXXXXX)" || die "无法创建临时文件"
  awk -v mb="$MARK_BEGIN" -v me="$MARK_END" \
      -v cdn="${CDN_HOSTS[*]}" -v blk="$BLOCKED_HOST" '
    BEGIN { n = split(cdn, C, " "); skip = 0; blanks = 0 }
    $0 == mb { skip = 1; next }
    $0 == me { skip = 0; next }
    skip == 1 { next }
    {
      t = $0
      gsub(/^[ \t]+/, "", t); gsub(/[ \t]+$/, "", t); gsub(/[ \t]+/, " ", t)

      # 空行先计数不输出：这样重复执行不会在标记块前累积空行
      if (t == "") { blanks++; next }

      m = split(t, A, " ")
      if (m >= 2 && (A[1] == "0.0.0.0" || A[1] == "127.0.0.1")) {
        if (A[2] == blk) next
        for (i = 1; i <= n; i++) { if (A[2] == C[i]) next }
      }

      while (blanks > 0) { print ""; blanks-- }
      print
    }
  ' "$HOSTS_FILE" > "$HOSTS_TMP" || { rm -f "$HOSTS_TMP"; die "awk 处理 hosts 失败"; }

  cat "$HOSTS_TMP" > "$HOSTS_FILE" || { rm -f "$HOSTS_TMP"; die "回写 hosts 失败"; }
  rm -f "$HOSTS_TMP"

  {
    printf '\n%s\n' "$MARK_BEGIN"
    for h in "${CDN_HOSTS[@]}"; do printf '0.0.0.0 %s\n' "$h"; done
    printf '%s\n' "$MARK_END"
  } >> "$HOSTS_FILE" || die "追加 CDN 屏蔽块失败"

  ok "已放行 ${BLOCKED_HOST}（收藏同步 / 扩展下载恢复）"
  ok "已写入 Edge 下载 CDN 屏蔽块（${#CDN_HOSTS[@]} 条）"

  dscacheutil -flushcache 2>/dev/null
  killall -HUP mDNSResponder 2>/dev/null
  ok "已刷新 DNS 缓存"
fi

# ---------------------------------------------------------------------------
# 3. L2 —— 应用归属锁定（阻止用户态更新器原地替换）
# ---------------------------------------------------------------------------
hdr "3. L2 锁定 Edge.app 归属（关键）"

CUR_OWNER="$(stat -f '%Su:%Sg' "$EDGE_APP" 2>/dev/null)"
info "当前归属 : ${CUR_OWNER}"

if [ "$CUR_OWNER" = "root:wheel" ] \
   && [ -z "$(find "$EDGE_APP" -perm -0020 -print -quit 2>/dev/null)" ]; then
  ok "已是 root:wheel 且无组写权限，无需修改"
else
  if [ "$DRY_RUN" = 1 ]; then
    dry "chown -R root:wheel \"${EDGE_APP}\""
    dry "chmod -R go-w   \"${EDGE_APP}\""
  else
    # 这一步不触碰任何文件内容，因此不影响代码签名与 hardened runtime
    chown -R root:wheel "$EDGE_APP" || die "chown 失败"
    chmod -R go-w "$EDGE_APP" || die "chmod 失败"
    ok "已设为 root:wheel 并去除组/其他写权限"
  fi
fi

# ---------------------------------------------------------------------------
# 4. 顺带体检：清掉会让 hardened runtime 校验失败的「脏」扩展属性
# ---------------------------------------------------------------------------
hdr "4. 签名体检（防止 DMG 还原后无法启动）"

if [ "$DRY_RUN" = 1 ]; then
  dry "codesign --verify --deep --strict，必要时 xattr -cr 清理"
else
  if codesign --verify --deep --strict "$EDGE_APP" >/dev/null 2>&1; then
    ok "签名深度校验通过"
  else
    warn "签名深度校验失败，多半是 FinderInfo 之类的 detritus，尝试清理"
    xattr -cr "$EDGE_APP"
    if codesign --verify --deep --strict "$EDGE_APP" >/dev/null 2>&1; then
      ok "清理后校验通过（清除了 $(xattr -lr "$EDGE_APP" 2>/dev/null | grep -c ':' || echo 0) 条残留）"
    else
      err "仍校验失败，请运行 repair-edge-install.sh 做完整修复"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 5. L3 —— 掐掉定时更新触发器
# ---------------------------------------------------------------------------
hdr "5. L3 禁用 EdgeUpdater 定时唤醒代理"

WAKE_PLIST="${CONSOLE_HOME}/Library/LaunchAgents/${WAKE_LABEL}.plist"

if [ -f "$WAKE_PLIST" ]; then
  info "唤醒代理 : ${WAKE_PLIST}"
  info "触发周期 : $(/usr/libexec/PlistBuddy -c 'Print :StartInterval' "$WAKE_PLIST" 2>/dev/null || echo '?') 秒"
else
  info "唤醒代理 plist 不存在 —— 说明从源头就没有定时触发，是好事"
fi

if [ "$DRY_RUN" = 1 ]; then
  dry "launchctl bootout  gui/${CONSOLE_UID}/${WAKE_LABEL}"
  dry "launchctl disable gui/${CONSOLE_UID}/${WAKE_LABEL}"
  [ -f "$WAKE_PLIST" ] && dry "chflags uchg \"${WAKE_PLIST}\""
else
  # 先清 uchg，否则 launchctl/chflags 会互相打架
  [ -f "$WAKE_PLIST" ] && chflags nouchg "$WAKE_PLIST" 2>/dev/null

  if launchctl bootout "gui/${CONSOLE_UID}/${WAKE_LABEL}" 2>/dev/null; then
    ok "已卸载唤醒代理"
  else
    info "唤醒代理当前未加载（正常）"
  fi

  if launchctl disable "gui/${CONSOLE_UID}/${WAKE_LABEL}" 2>/dev/null; then
    ok "已持久禁用唤醒代理"
  else
    warn "禁用唤醒代理失败（可忽略，还有 L1/L2 兜底）"
  fi

  if [ -f "$WAKE_PLIST" ]; then
    chflags uchg "$WAKE_PLIST" 2>/dev/null \
      && ok "已 uchg 锁定 plist（防止被更新器重写）" \
      || warn "uchg 锁定失败（可忽略）"
  fi
fi

# ---------------------------------------------------------------------------
# 6. 复核：三层是否都真的到位（只读，不触发任何更新器动作）
# ---------------------------------------------------------------------------
hdr "6. 复核（只读）"

FAIL=0

# L1-a：edge.microsoft.com 必须放行
if grep -qiE "^[[:space:]]*(0\.0\.0\.0|127\.0\.0\.1)[[:space:]]+${BLOCKED_HOST}[[:space:]]*$" "$HOSTS_FILE"; then
  err "L1 失败：${BLOCKED_HOST} 仍被屏蔽 → 同步/扩展会异常"
  FAIL=1
else
  ok "L1-a ${BLOCKED_HOST} 已放行（同步/扩展可用）"
fi

# L1-b：三个 CDN 必须被屏蔽
if [ "$DRY_RUN" = 0 ]; then
  for h in "${CDN_HOSTS[@]}"; do
    if grep -qiE "^[[:space:]]*0\.0\.0\.0[[:space:]]+${h}[[:space:]]*$" "$HOSTS_FILE"; then
      ok "L1-b 已屏蔽 ${h}"
    else
      err "L1-b 未屏蔽 ${h}"
      FAIL=1
    fi
  done
fi

# L2：归属必须是 root:wheel 且用户不可写
if [ "$DRY_RUN" = 0 ]; then
  O="$(stat -f '%Su:%Sg' "$EDGE_APP")"
  if [ "$O" = "root:wheel" ]; then
    ok "L2 归属为 root:wheel"
  else
    err "L2 归属异常：${O}"
    FAIL=1
  fi
  if [ "$(id -u "$CONSOLE_USER")" != "0" ] \
     && sudo -u "$CONSOLE_USER" test -w "$EDGE_APP/Contents/MacOS" 2>/dev/null; then
    err "L2 用户 ${CONSOLE_USER} 仍可写 app → 更新器能替换它！"
    FAIL=1
  else
    ok "L2 用户 ${CONSOLE_USER} 不可写 app（更新器无法替换）"
  fi
fi

# L3：唤醒代理必须处于禁用状态
if [ "$DRY_RUN" = 0 ]; then
  if launchctl print-disabled "gui/${CONSOLE_UID}" 2>/dev/null | grep -q "\"${WAKE_LABEL}\" => true"; then
    ok "L3 唤醒代理已持久禁用"
  elif [ ! -f "$WAKE_PLIST" ]; then
    ok "L3 唤醒代理 plist 不存在（无定时触发）"
  else
    warn "L3 未能确认唤醒代理被禁用（有 L1/L2 兜底）"
  fi
fi

# ---------------------------------------------------------------------------
# 7. 完成
# ---------------------------------------------------------------------------
hdr "完成"

if [ "$DRY_RUN" = 1 ]; then
  info "以上为 dry-run，未做任何修改。去掉 --dry-run 实际执行。"
else
  info "备份目录：${BACKUP_DIR}"
  info "回滚命令：sudo bash rollback-edge-autoupdate.sh"
fi

echo
if [ "$FAIL" = 1 ]; then
  err "有检查项未通过，请把上面的输出反馈给我。"
else
  ok "三层防护均已到位。"
fi
echo
info "请手工确认（这是唯一能验证同步真的恢复的方式）："
info "  1) 打开 Edge → 设置 → 个人资料 → 同步，收藏/密码应能正常同步"
info "  2) 打开 edge://extensions，确认扩展列表正常、可从商店安装"
info "  3) 关于 Microsoft Edge 页面会提示更新检查失败 —— 这是预期行为"
echo
