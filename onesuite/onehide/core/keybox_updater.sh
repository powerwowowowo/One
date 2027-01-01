#!/system/bin/sh
# OneHide · keybox 自动更新（v5.4：只接受到期更晚的证书、零无意义重启 keymint、严格短超时）
# 用法: sh keybox_updater.sh [update|check|status]
CFG=/data/adb/onehide
CONF=$CFG/keybox.conf
BK=$CFG/keybox_backup
TMP=$CFG/tmp
LOG=$CFG/keybox.log
EXPF=$CFG/keybox.exp
IDX_URL=https://evoker.qzz.io/keys.json
BASE_URL=https://evoker.qzz.io/
OMK=/data/misc/keystore/omk
SELF_DIR=${0%/*}
[ "$SELF_DIR" = "$0" ] && SELF_DIR=.
MODDIR=$SELF_DIR/..
mkdir -p "$CFG" "$BK" "$TMP" 2>/dev/null

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
conf_init() { [ -f "$CONF" ] || printf 'auto=1\nkeep_backup=8\n' > "$CONF"; }
conf_get() { conf_init; grep -E "^$1=" "$CONF" 2>/dev/null | head -1 | cut -d= -f2-; }
sha256_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

valid_keybox() {
  f="$1"
  [ -s "$f" ] || return 1
  head -c 200 "$f" | grep -q AndroidAttestation || return 1
  grep -q NumberOfKeyboxes "$f" || return 1
  n=$(grep -c 'BEGIN CERTIFICATE' "$f" 2>/dev/null)
  [ "${n:-0}" -ge 3 ] || return 1
  grep -q 'BEGIN.*PRIVATE KEY' "$f" || return 1
  return 0
}

# 索引解析（toybox sed 兼容：不用 GNU 的 \| 交替语法）
idx_rows() {
  f="$1"
  tr -d '\r\n' < "$f" \
    | sed 's/{[[:space:]]*"sha256_xml"/\n{"sha256_xml"/g' \
    | while IFS= read -r obj; do
        case "$obj" in *'"sha256_xml"'*) ;; *) continue ;; esac
        g=$(printf '%s' "$obj" | sed -n 's/.*"green"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p')
        r=$(printf '%s' "$obj" | sed -n 's/.*"red"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p')
        co=$(printf '%s' "$obj" | sed -n 's/.*"chain_ok"[[:space:]]*:[[:space:]]*\([a-z]*\).*/\1/p')
        km=$(printf '%s' "$obj" | sed -n 's/.*"key_match"[[:space:]]*:[[:space:]]*\([a-z]*\).*/\1/p')
        rv=$(printf '%s' "$obj" | sed -n 's/.*"crl_revoked"[[:space:]]*:[[:space:]]*\([a-z]*\).*/\1/p')
        st=$(printf '%s' "$obj" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        sha=$(printf '%s' "$obj" | sed -n 's/.*"sha256_xml"[[:space:]]*:[[:space:]]*"\([a-f0-9]*\)".*/\1/p')
        file=$(printf '%s' "$obj" | sed -n 's/.*"file"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        fname=$(printf '%s' "$obj" | sed -n 's/.*"filename"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        exp=$(printf '%s' "$obj" | sed -n 's/.*"expires_at"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        [ -n "$sha" ] || continue
        echo "$sha|$file|$fname|$exp|${g:-0}|${r:-0}|$co|$km|$rv|$st"
      done
}

cmd_status() {
  echo "=== 当前 keybox ==="
  if [ -f "$OMK/keybox.xml" ]; then
    grep -o 'DeviceID="[^"]*"' "$OMK/keybox.xml" | head -1
    echo "证书数: $(grep -c 'BEGIN CERTIFICATE' "$OMK/keybox.xml")"
    echo "SHA256: $(sha256_of "$OMK/keybox.xml" | cut -c1-16)..."
    echo "大小: $(wc -c < "$OMK/keybox.xml") 字节"
  else
    echo "未安装 keybox"
  fi
  echo "到期日: $(cat "$EXPF" 2>/dev/null | tr -d ' \r\n')"
  echo "自动更新: $(conf_get auto)  备份保留: $(conf_get keep_backup)"
  echo "=== 最近日志 ==="
  tail -5 "$LOG" 2>/dev/null
}

# 检查当前 keybox 是否快到期；只有缺失/无到期记录/3 天内到期才联网更新
cmd_check() {
  cur_exp=$(cat "$EXPF" 2>/dev/null | tr -d ' \r\n')
  if [ ! -s "$OMK/keybox.xml" ] || [ -z "$cur_exp" ]; then
    cmd_update
    return $?
  fi
  cur_ep=$(date -u -d "$cur_exp" +%s 2>/dev/null)
  case "$cur_ep" in ''|*[!0-9]*) cmd_update; return $? ;; esac
  now=$(date +%s)
  if [ $((cur_ep - now)) -gt 432000 ]; then
    return 0   # 还有 5 天以上，静默跳过（不联网；v5.3 提前窗口 3->5 天，给网络失败留更多重试余量）
  fi
  cmd_update
}

cmd_update() {
  log "[update] 开始"
  # 1) 下载索引
  rm -f "$TMP/keys.json" 2>/dev/null
  curl -sL --connect-timeout 6 --max-time 15 --retry 0 "$IDX_URL" -o "$TMP/keys.json" 2>/dev/null
  if [ ! -s "$TMP/keys.json" ]; then
    log "[update] 索引下载失败"
    echo "索引下载失败（网络不可达）"
    return 1
  fi
  # 2) 合格条目按到期日从晚到早排序（三绿 + 链完整 + 密钥配对 + 未吊销 + 未过期），逐个尝试
  today=$(date -u +%Y-%m-%d)
  candf="$TMP/cands.txt"
  idx_rows "$TMP/keys.json" | awk -F'|' -v today="$today" '
    $5==3 && $6==0 && $7=="true" && $8=="true" && $9=="false" && $10!="revoked" && substr($4,1,10) > today {
      print substr($4,1,10) "|" $0
    }' | sort -r | head -8 > "$candf" 2>/dev/null
  if [ ! -s "$candf" ]; then
    log "[update] 索引中没有合格条目"
    echo "索引中没有合格条目（可能全部过期/被吊销）"
    return 1
  fi
  cur=$(sha256_of "$OMK/keybox.xml")
  cur_exp=$(cat "$EXPF" 2>/dev/null | tr -d ' \r\n')
  # [v5.4] 若当前证书文件存在且已过期/快过期但无 exp 记录，放宽基线到今天，保证能换新
  today_s=$(date -u +%Y-%m-%d)
  if [ -z "$cur_exp" ] || [ "$cur_exp" \< "$today_s" ]; then
    cur_exp="$today_s"
  fi
  tried=0
  for line in $(cat "$candf" 2>/dev/null); do
    [ $tried -ge 3 ] && break
    expday=$(echo "$line" | cut -d'|' -f1)
    # [v5.4] 只考虑比当前到期日更晚的候选，绝不更换同到期日证书去白重启 keymint
    [ "$expday" \> "$cur_exp" ] || continue
    tried=$((tried+1))
    # 从 line 解析原始字段（第2段起为 sha|file|fname|...）
    pick=$(echo "$line" | cut -d'|' -f2-)
    sha=$(echo "$pick" | cut -d'|' -f1)
    file=$(echo "$pick" | cut -d'|' -f2)
    fname=$(echo "$pick" | cut -d'|' -f3)
    exp=$(echo "$pick" | cut -d'|' -f4)
    if [ "$sha" = "$cur" ]; then
      printf '%s\n' "$expday" > "$EXPF" 2>/dev/null
      log "[update] 已是最新 $fname (到期 $expday)"
      echo "已是最新: $fname (到期 $expday)"
      return 0
    fi
    # 3) 下载 + 校验（失败则试下一个候选，严格单候选总超时 20s）
    rm -f "$TMP/new.xml" 2>/dev/null
    curl -sL --connect-timeout 6 --max-time 20 --retry 0 "$BASE_URL$file" -o "$TMP/new.xml" 2>/dev/null
    got=$(sha256_of "$TMP/new.xml")
    if [ "$got" != "$sha" ]; then
      log "[update] $fname 下载/SHA256 校验失败 got=$got want=$sha，试下一个候选"
      continue
    fi
    if ! valid_keybox "$TMP/new.xml"; then
      log "[update] $fname 结构校验失败，试下一个候选"
      continue
    fi
    # 4) 备份旧证书
    if [ -f "$OMK/keybox.xml" ]; then
      cp -f "$OMK/keybox.xml" "$BK/keybox-$(date +%Y%m%d-%H%M%S)-$(sha256_of "$OMK/keybox.xml" | cut -c1-8).xml" 2>/dev/null
    fi
    # 5) 写入 OMK（TEE + StrongBox 共用同一身份的证书）
    cp -f "$TMP/new.xml" "$OMK/keybox.xml"
    cp -f "$TMP/new.xml" "$OMK/keybox_strongbox.xml"
    chown 1017:1017 "$OMK/keybox.xml" "$OMK/keybox_strongbox.xml" 2>/dev/null
    chmod 0600 "$OMK/keybox.xml" "$OMK/keybox_strongbox.xml" 2>/dev/null
    # 模块自带的兜底 keybox 也同步成最新，避免首次安装/清数据后回退到过期证书
    [ -f "$MODDIR/module.prop" ] && cp -f "$TMP/new.xml" "$MODDIR/keybox.xml" 2>/dev/null
    printf '%s\n' "$expday" > "$EXPF" 2>/dev/null
    # 6) 备份轮转
    keep=$(conf_get keep_backup); case "$keep" in ''|*[!0-9]*) keep=8 ;; esac
    ls -1t "$BK"/keybox-*.xml 2>/dev/null | tail -n +$((keep + 1)) | while read -r f; do rm -f "$f"; done
    # 7) 重启 keymint 使新证书生效
    touch /data/adb/omk/restart.keymint 2>/dev/null
    log "[update] 成功 $fname 到期 $expday"
    echo "已更新: $fname (到期 $expday)"
    return 0
  done < "$candf"
  log "[update] 无更优到期候选或下载/校验失败 (当前到期 $cur_exp)"
  echo "当前证书到期 $cur_exp；暂无更晚到期的可下载证书（保留现有证书，不重启 keymint）"
  return 1
}

case "$1" in
  update) cmd_update ;;
  check) cmd_check ;;
  status) cmd_status ;;
  *) cmd_status ;;
esac
