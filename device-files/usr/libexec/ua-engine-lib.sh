#!/bin/sh
# =====================================================================
#  ua-engine-lib.sh —— 防检测引擎互斥的公共实现
#  被 /usr/sbin/ua-engine、/usr/libexec/ua-engine-web 和
#  /etc/init.d/{ua3f,ua2f,UAmask} 引用。
#
#  只有一个真相：/etc/ua-engine.active 里写着当前激活的引擎
#  （ua3f / ua2f / uamask / off）。三个 init 脚本启动前都要过 ua_guard，
#  不是自己就拒绝启动——这样不管开机顺序怎么排、谁先谁后，都不会双开。
#
#  by au VX：aauuo0
# =====================================================================

UA_STATE=/etc/ua-engine.active
UA_LOCK=/tmp/ua-engine.lock
UA_ENGINES="ua3f ua2f UAmask"

# 取锁：mkdir 是原子的。只清理「持有者进程已经不存在」的锁；
# 等不到就放弃，绝不因为等太久就把别人的锁删掉。
# （旧版 12×0.35s 后 rmdir 抢锁，而一次切换要 5~6 秒，等于没有互斥。）
take_lock() {
	_i=0
	while ! mkdir "$UA_LOCK" 2>/dev/null; do
		_h="$(cat "$UA_LOCK/pid" 2>/dev/null)"
		if [ -n "$_h" ] && ! kill -0 "$_h" 2>/dev/null; then
			rm -rf "$UA_LOCK"
			continue
		fi
		_i=$((_i + 1))
		if [ "$_i" -ge 40 ]; then
			echo "另一个引擎切换正在进行，本次放弃（锁：$UA_LOCK）" >&2
			return 1
		fi
		sleep 0.5 2>/dev/null || sleep 1
	done
	echo $$ > "$UA_LOCK/pid"
	trap 'rm -rf "$UA_LOCK" 2>/dev/null' EXIT
	return 0
}

ua_state() { cat "$UA_STATE" 2>/dev/null; }

ua_set_state() {
	echo "$1" > "$UA_STATE" 2>/dev/null
	sync 2>/dev/null
}

# 状态文件缺失时的兜底推断（老版本升级上来、第一次开机）
ua_detect() {
	if [ "$(uci -q get ua3f.enabled.enabled)" = "1" ]; then
		echo ua3f
	elif [ "$(uci -q get ua2f.enabled.enabled)" = "1" ]; then
		echo ua2f
	elif [ "$(uci -q get UAmask.enabled.enabled)" = "1" ]; then
		echo uamask
	else
		echo off
	fi
}

# 当前应当运行的引擎（状态文件优先，缺失时推断）
ua_active() {
	_a="$(ua_state)"
	[ -n "$_a" ] || _a="$(ua_detect)"
	echo "$_a"
}

# init 脚本的启动闸门：不是当前激活项就拒绝
# 统一大小写：UA-Mask 的可执行文件叫 UAmask，但状态文件里写的是 uamask
ua_lc() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

ua_guard() {
	_me="$(ua_lc "$1")"
	_act="$(ua_lc "$(ua_active)")"
	if [ "$_act" = "$_me" ]; then
		return 0
	fi
	for _p in $UA_ENGINES; do
		[ "$(ua_lc "$_p")" = "$_me" ] && continue
		if pgrep -f "/usr/bin/$_p" >/dev/null 2>&1; then
			logger -t "$_me" "互斥：$_p 正在运行，拒绝启动（改用 ua-engine 切换）"
			echo "ua-engine: $_p 正在运行，$_me 拒绝启动；请用 ua-engine 切换引擎" >&2
			return 1
		fi
	done
	# 状态是 off 且别的引擎都没跑：允许手工 /etc/init.d/xxx start（状态不写，保持 off）
	[ "$_act" = "off" ] && return 0
	logger -t "$_me" "互斥：当前激活引擎是 $_act，拒绝启动（改用 ua-engine 切换）"
	echo "ua-engine: 当前激活引擎是 $_act，$_me 拒绝启动；请用 ua-engine 切换引擎" >&2
	return 1
}

# 停掉除 $1 以外的所有引擎进程（切换时的兜底，不碰规则）
ua_kill_others() {
	_keep="$(ua_lc "$1")"
	for _p in $UA_ENGINES; do
		[ "$(ua_lc "$_p")" = "$_keep" ] && continue
		pgrep -f "/usr/bin/$_p" >/dev/null 2>&1 || continue
		pkill -f "/usr/bin/$_p" >/dev/null 2>&1
		sleep 1
		pgrep -f "/usr/bin/$_p" >/dev/null 2>&1 && pkill -9 -f "/usr/bin/$_p" >/dev/null 2>&1
	done
	return 0
}