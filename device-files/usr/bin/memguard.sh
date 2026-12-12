#!/bin/sh
# =====================================================================
#  memguard.sh —— UA3F 内存守卫（红米 AC2100，128MB）
#
#  背景：UA3F 用 splice 转发，每条 443 连接都占内核管道/套接字页。
#  一台电脑批量开连接时（实测 900~3000 条），内核内存会在 1 分钟内
#  被吃掉 20MB 左右，MemAvailable 从 25MB 掉到 3MB，随后整机被看门狗复位。
#  slab 和 ua3f 的 Go 堆都不涨，涨的是内核页——所以杀进程/重启 UA3F 能立刻释放。
#
#  每 15 秒看一次 MemAvailable（只读 /proc，不常驻内存）：
#    < 8MB 第一次      ：丢 page cache，记一笔
#    < 8MB 连续两次    ：重启 UA3F（断开全部连接，释放内核页）
#    < 4MB 一次        ：直接重启
#    重启后仍 < 6MB    ：FALLBACK=1 时降级到 UA2F（默认关，需要时再开）
#  每次动作后有 5 分钟冷却，避免变成重启循环。
#
#  日志：/root/memguard.log，同时写 syslog（logger -t memguard）
# =====================================================================

TH_LOW=8192      # 8MB
TH_PANIC=4096    # 4MB
TH_AFTER=6144    # 6MB
FALLBACK=${FALLBACK:-0}
INTERVAL=15
COOLDOWN=20      # 20 × 15s = 5 分钟
STATE=/etc/ua-engine.active
LOG=/root/memguard.log

avail()  { awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null; }
tcp_kb() { awk '/^TCP:/{for(i=1;i<=NF;i++) if($i=="mem") print $(i+1) * 4}' /proc/net/sockstat 2>/dev/null; }
ufd()    { _p="$(pgrep -f /usr/bin/ua3f 2>/dev/null | head -n1)"; [ -n "$_p" ] && ls "/proc/$_p/fd" 2>/dev/null | wc -l; }

log() {
	_line="$(date '+%m-%d %H:%M:%S') $*"
	echo "$_line" >> "$LOG"
	logger -t memguard "$*"
	if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null)" -gt 131072 ]; then
		tail -c 65536 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
	fi
}

low=0
cool=0
while :; do
	sleep "$INTERVAL"

	# 开机 90 秒内不动手：那时的连接风暴是开机自带的
	_up="$(awk '{print int($1)}' /proc/uptime 2>/dev/null)"
	[ "${_up:-0}" -ge 90 ] || continue

	# 只管 UA3F 模式；用户切走或 UA3F 没跑就不插手
	[ "$(cat "$STATE" 2>/dev/null)" = "ua3f" ] || { low=0; continue; }
	pgrep -f /usr/bin/ua3f >/dev/null 2>&1 || { low=0; continue; }

	if [ "$cool" -gt 0 ]; then
		cool=$((cool - 1))
		continue
	fi

	_a="$(avail)"
	[ -n "$_a" ] || continue

	if [ "$_a" -lt "$TH_PANIC" ]; then
		low=2
	elif [ "$_a" -lt "$TH_LOW" ]; then
		low=$((low + 1))
	else
		low=0
		continue
	fi

	if [ "$low" -eq 1 ]; then
		log "MemAvailable ${_a}kB 偏低，先丢 page cache（tcp_mem=$(tcp_kb)kB fd=$(ufd)）"
		echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
		continue
	fi

	log "MemAvailable ${_a}kB 见底，重启 UA3F（tcp_mem=$(tcp_kb)kB fd=$(ufd)）"
	/etc/init.d/ua3f restart >/dev/null 2>&1
	sleep 45
	_a2="$(avail)"
	_pid="$(pgrep -f /usr/bin/ua3f 2>/dev/null | head -n1)"
	log "重启后 MemAvailable ${_a2}kB ua3f=${_pid:-none}"
	if [ -z "$_pid" ]; then
		log "UA3F 没有起来，检查 /etc/init.d/ua3f 的输出"
	fi
	if [ "$_a2" -lt "$TH_AFTER" ] && [ "$FALLBACK" = "1" ]; then
		log "重启后仍然偏低，降级到 UA2F"
		/usr/sbin/ua-engine ua2f >/dev/null 2>&1 || log "降级失败（可能正在切换）"
	fi
	low=0
	cool=$COOLDOWN
done