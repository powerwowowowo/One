#!/system/bin/sh
# detect_manager.sh - 识别当前 root 管理器（给前端「关于」页显示）
#
# 输出一行，key=value 之间用 ";" 连接：
#   class = kernelsu | apatch | magisk | unknown
#   name  = kernelsu | kernelsu-next | sukisu | apatch | magisk | unknown
#   ver   = 版本号（拿不到就是空）
#   bin   = 管理器主程序路径（拿不到就是空）
#   pkg   = 管理器包名（拿不到就是空）
#
# 为什么要看包名：KernelSU / KernelSU Next / SukiSU Ultra 三个分支的 ksud
# 打印的都是 "ksud <版本号>"（实测 SukiSU Ultra 4.1.3 → "ksud 4.1.3"），
# 不带分支名，只看 --version 区分不出来，只能靠管理器包名或二进制字符串标记。
#
# 本脚本刻意不 source lib.sh：它是排障用的，模块其它文件坏掉时它仍要能跑。

CLASS=unknown
NAME=unknown
VER=
BIN=
PKG=

# ---------- 一、看目录/可执行文件，定大类 ----------
# 三个 KernelSU 系分支都装在 /data/adb/ksu，主程序是 /data/adb/ksud
if [ -x /data/adb/ksud ] || [ -x /data/adb/ksu/bin/ksud ]; then
    CLASS=kernelsu
    NAME=kernelsu
    if [ -x /data/adb/ksud ]; then BIN=/data/adb/ksud; else BIN=/data/adb/ksu/bin/ksud; fi
elif [ -x /data/adb/apd ] || [ -x /data/adb/ap/bin/apd ] || [ -d /data/adb/ap ]; then
    CLASS=apatch
    NAME=apatch
    if [ -x /data/adb/apd ]; then BIN=/data/adb/apd; else BIN=/data/adb/ap/bin/apd; fi
elif [ -d /data/adb/magisk ]; then
    CLASS=magisk
    NAME=magisk
    for _c in /data/adb/magisk/magisk64 /data/adb/magisk/magisk; do
        if [ -x "$_c" ]; then BIN=$_c; break; fi
    done
fi

# ---------- 二、版本号 ----------
if [ -n "$BIN" ]; then
    _raw=$("$BIN" --version 2>/dev/null | head -n 1 | tr -d '\r')
    # magisk 输出形如 "27.0:MAGISK (27000)"，冒号后面是发行版名，只留版本号
    case "$_raw" in *:*) _raw=${_raw%%:*} ;; esac
    # 各家前缀不统一（"ksud 4.1.3" / "27.0" / "apd version 0.11.2"），
    # 统一抠出第一个形如 x.y[.z] 的片段。抠不出来就留空 —— 宁可空着，
    # 也不把 "ksud" 这种垃圾当版本号显示出去。
    VER=$(printf '%s\n' "$_raw" | awk '{
        for (i = 1; i <= NF; i++) {
            v = $i; sub(/^v/, "", v)
            if (v ~ /^[0-9]+(\.[0-9]+)+/) { print v; exit }
        }
    }')
fi

# ---------- 三、看包名，区分 KernelSU 分支 ----------
# pm 实测约 70ms，可以接受。拿不到就退化成二进制字符串标记。
_pkgs=$(pm list packages 2>/dev/null | tr -d '\r')

if [ "$CLASS" = kernelsu ]; then
    # 顺序要紧：先匹配更具体的
    case "$_pkgs" in
        *package:com.sukisu.ultra*)   NAME=sukisu;        PKG=com.sukisu.ultra ;;
        *package:com.sukisu.ksu*)     NAME=sukisu;        PKG=com.sukisu.ksu ;;
        *package:com.rifsxd.ksunext*) NAME=kernelsu-next; PKG=com.rifsxd.ksunext ;;
        *package:com.rifsxd.kernelsu*) NAME=kernelsu-next; PKG=com.rifsxd.kernelsu ;;
        *package:me.weishu.kernelsu*) NAME=kernelsu;      PKG=me.weishu.kernelsu ;;
    esac
    # 包名一个都没匹配上（pm 不可用 / 管理器被隐藏），退化到二进制里的标记。
    # 实测 SukiSU Ultra 的 ksud 里有 "sukisu" 字符串，原版 KernelSU 没有。
    if [ "$NAME" = kernelsu ] && [ -z "$PKG" ] && [ -n "$BIN" ]; then
        if grep -a -q sukisu "$BIN" 2>/dev/null; then NAME=sukisu; fi
    fi
elif [ "$CLASS" = magisk ]; then
    case "$_pkgs" in
        *package:io.github.huskydg.magisk*) PKG=io.github.huskydg.magisk ;;
        *package:com.topjohnwu.magisk*)     PKG=com.topjohnwu.magisk ;;
    esac
elif [ "$CLASS" = apatch ]; then
    case "$_pkgs" in *package:me.bmax.apatch*) PKG=me.bmax.apatch ;; esac
fi

printf 'class=%s;name=%s;ver=%s;bin=%s;pkg=%s\n' \
    "$CLASS" "$NAME" "$VER" "$BIN" "$PKG"
exit 0
