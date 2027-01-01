#!/system/bin/sh
# uninstall.sh - 卸载时撤掉重定向 + 还原墓碑配置
#
# 还原分两级，按「哪个更接近这台机器的原样」排：
#   1) custom/stock_sys_elsa_config_list.xml
#      安装时从本机抓下来的原机备份。这才是用户原来那个文件。
#   2) official_elsa_config_list.xml
#      包里自带的通用版本，只在没抓到原机备份时兜底
#      （安装时选了「不备份」，或者当时目标正被别的模块盖着）。
#
# 两个都没有就什么都不做 —— 说明这机器上本来就没这个文件，
# 或者用户装之前就是别的模块在管，不该由我们瞎写一份。

MODDIR=${0%/*}

# 先让内存引擎还原 VM/属性/软笼并清理配置
[ -f "$MODDIR/ballast/uninstall.sh" ] && sh "$MODDIR/ballast/uninstall.sh" >/dev/null 2>&1

TARGET=/data/oplus/os/bpm/sys_elsa_config_list.xml
OFFICIAL=$MODDIR/official_elsa_config_list.xml
STOCK=$MODDIR/custom/stock_sys_elsa_config_list.xml

# 装了 NoMount 的话，规则指向的是模块目录里的 runtime/merged.xml。模块目录
# 马上就要被删，规则留着就会让 BPM 打开配置时拿到 -ENOENT —— 必须先删规则。
# 这里不 source bin/lib.sh：卸载路径要能在模块文件半残的情况下跑完，
# 少一个依赖少一种失败方式，顺手内联。
for _nm in /data/adb/nomount/bin/nm /data/adb/ksu/bin/nm /data/adb/ap/bin/nm; do
    if [ -x "$_nm" ] && "$_nm" version >/dev/null 2>&1; then
        "$_nm" rule del "$TARGET" >/dev/null 2>&1
        break
    fi
done
unset _nm

# 顺序不能反：还挂着 / 还被重定向的时候写 TARGET，写进去的是 merged.xml。
umount "$TARGET" 2>/dev/null

put_back() {
    [ -f "$1" ] || return 1
    # 内容已经一致就不重复回写
    if ! cmp -s "$1" "$TARGET" 2>/dev/null; then
        cp -f "$1" "$TARGET" 2>/dev/null || return 1
    fi
    chmod 644 "$TARGET" 2>/dev/null
    chown root:root "$TARGET" 2>/dev/null
    chcon u:object_r:system_file:s0 "$TARGET" 2>/dev/null || restorecon "$TARGET" 2>/dev/null
    return 0
}

if put_back "$STOCK"; then
    :
elif put_back "$OFFICIAL"; then
    :
fi
