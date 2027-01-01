#!/system/bin/sh
# post-fs-data.sh - 开机最早阶段
#
# 只做委托：真正的「生成 runtime + 确保挂载」逻辑都在 bin/apply.sh，
# 让开机路径和 WebUI 手动操作走同一套代码。

d=${0%/*}; [ "$d" = "$0" ] && d=.          # $0 无路径分隔符时 ${0%/*} 会原样返回 $0
d=$(cd "$d" 2>/dev/null && pwd) || d=${0%/*}

[ -f "$d/bin/apply.sh" ] || exit 0

sh "$d/bin/apply.sh" >> "$d/tombstone_optimizer.log" 2>&1

# 内存引擎早期参数（LMKD PSI / ART dexopt / 堆回收）
[ -f "$d/ballast/post-fs-data.sh" ] && sh "$d/ballast/post-fs-data.sh" >> "$d/tombstone_optimizer.log" 2>&1
