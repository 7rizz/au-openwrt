#!/bin/sh
# 诊断用：每分钟记一行运行时状态，内核出问题（panic/OOM/lockup/看门狗）时把
# 那一行原样存到 flash，方便事后复盘。
#
# 输出：/root/crash.log
#   ===== boot 2026-12-07 18:03:22 uptime=35s =====
#   12-07 18:05 avail=23MB ua3f=0MB ct=179 arp=11 lease=9 wan=up up=180s
#   12-07 18:07 [    0.000000] ...                        <- 命中的内核行
#
# 采样规则：每 60 秒看一次，状态有变化才写；没变化也至少 5 分钟写一行兜底。
# 体积控制：/root/crash.log 超过 128KB 时只留最后 64KB，不会把 overlay 写满。
# 退出处理：procd 只杀主进程，所以收到 TERM 时要把采样循环和 logread 都收掉，
#           否则 stop/restart 一次就会漏一组进程（旧版本就是这样累积的）。
#
# 注意：这里刻意不带任何“重置/重启”逻辑，它只负责记录，不负责救火。

LOG=/root/crash.log

echo "===== boot $(date '+%Y-%m-%d %H:%M:%S') uptime=$(cut -d. -f1 /proc/uptime)s =====" >>"$LOG"
sync

rotate() {
	[ -f "$LOG" ] || return 0
	[ "$(wc -c <"$LOG" 2>/dev/null || echo 0)" -gt 131072 ] || return 0
	tail -c 65536 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
}

# 每分钟采一行，状态没变就不写
sampler() {
	last=""
	beat=0
	n=0
	while :; do
		avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
		p=$(pgrep -f /usr/bin/ua3f 2>/dev/null | head -n1)
		rss=""
		[ -n "$p" ] && rss=$(awk '/VmRSS/{printf "%d", $2/1024}' "/proc/$p/status" 2>/dev/null)
		ct=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
		arp=$(awk 'NR>1' /proc/net/arp 2>/dev/null | grep -c .)
		lease=$(wc -l < /tmp/dhcp.leases 2>/dev/null)
		wan=$(ping -c1 -W1 223.5.5.5 >/dev/null 2>&1 && echo up || echo down)
		up=$(cut -d. -f1 /proc/uptime)
		cur="avail=${avail:-?}MB ua3f=${rss:-0}MB ct=${ct:-?} arp=${arp:-0} lease=${lease:-0} wan=$wan up=${up}s"

		beat=$((beat + 1))
		n=$((n + 1))
		if [ "$cur" != "$last" ] || [ "$beat" -ge 5 ]; then
			echo "$(date '+%m-%d %H:%M') $cur" >>"$LOG"
			sync
			last="$cur"
			beat=0
		fi

		# 长时间运行也要轮转，不能只在开机时截断
		if [ $((n % 30)) -eq 0 ]; then
			rotate
		fi
		sleep 60
	done
}

# 内核日志：命中关键字的行原样落盘
logger_loop() {
	logread -f 2>/dev/null | while IFS= read -r l; do
		case "$l" in
		*panic*|*Panic*|*oom-kill*|*"Out of memory"*|*lockup*|*Lockup*)
			echo "$l" >>"$LOG"
			sync
			;;
		*watchdog*|*Watchdog*)
			echo "$l" >>"$LOG"
			sync
			;;
		*mt76*fail*|*mt76*err*|*mt76*timeout*|*mt76*reset*|*mt76*stuck*)
			echo "$l" >>"$LOG"
			sync
			;;
		*ieee80211*err*|*ieee80211*fail*|*mac80211*err*|*firmware*crash*|*FW*assert*)
			echo "$l" >>"$LOG"
			sync
			;;
		*BUG:*|*"Call Trace"*|*"Unable to handle"*|*"soft lockup"*|*"hard LOCKUP"*)
			echo "$l" >>"$LOG"
			sync
			;;
		*nf_conntrack*|*conntrack*)
			echo "$l" >>"$LOG"
			sync
			;;
		*segfault*|*procd*exit*|*ua3f*level=fatal*|*ua3f*level=error*)
			echo "$l" >>"$LOG"
			sync
			;;
		esac
	done
}

# 递归收掉一棵子进程树（procd 只杀主进程）
kill_tree() {
	for c in $(pgrep -P "$1" 2>/dev/null); do
		kill_tree "$c"
	done
	kill -9 "$1" 2>/dev/null
}

SAMP=""
LOGF=""
trap 'kill_tree "$LOGF"; kill -9 "$SAMP" 2>/dev/null; pkill -f "logread -f" 2>/dev/null; exit 0' TERM INT

rotate
sampler & SAMP=$!
logger_loop & LOGF=$!
wait "$SAMP"
kill_tree "$LOGF"
exit 1