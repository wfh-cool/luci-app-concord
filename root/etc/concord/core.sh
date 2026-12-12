#!/bin/sh
# shellcheck shell=busybox
# Shared by the rpcd plugin and detached worker. No client-controlled paths/commands.
RUN=/tmp/concord-panel
INIT=/etc/init.d/concord
BIN=/usr/bin/concord
MAX_SIZE=131072

prepare() {
	umask 077
	[ "$(id -u)" = 0 ] || { DETAILS='面板后端必须以 root 身份运行'; return 1; }
	[ ! -L "$RUN" ] || { DETAILS="$RUN 是符号链接"; return 1; }
	mkdir -p "$RUN" || { DETAILS="无法创建 $RUN"; return 1; }
	[ -d "$RUN" ] && [ -O "$RUN" ] || {
		DETAILS="$RUN 必须是 root 所有的目录"; return 1;
	}
	chmod 700 "$RUN" || { DETAILS="无法设置 $RUN 的权限"; return 1; }
}

# Create the UCI section on demand so a fresh install works without shipping
# a config that would clobber user settings on upgrade.
ensure_uci() {
	uci -q get concord.main >/dev/null 2>&1 && return 0
	# uci set 需要 /etc/config/concord 已存在，否则会因文件缺失而失败。
	[ -f /etc/config/concord ] || : > /etc/config/concord 2>/dev/null || return 1
	uci set concord.main=concord && uci commit concord
}

load_settings() {
	CONFIG=$(uci -q get concord.main.conffile)
	WORKDIR=$(uci -q get concord.main.workdir)
	SERVICE_USER=$(uci -q get concord.main.user)
	[ -n "$CONFIG" ] || CONFIG=/etc/concord/config.yaml
	[ -n "$WORKDIR" ] || WORKDIR=/etc/concord
	[ -n "$SERVICE_USER" ] || SERVICE_USER=root
}


settings() {
	load_settings
	case "$CONFIG" in /*) ;; *) ERROR='config_path_invalid'; return 1;; esac
	case "$WORKDIR" in /*) ;; *) ERROR='workdir_invalid'; return 1;; esac
	[ ! -L "$CONFIG" ] || { ERROR='config_symlink'; return 1; }
	[ ! -e "$CONFIG" ] || [ -f "$CONFIG" ] || { ERROR=config_not_regular; return 1; }
	[ -x "$BIN" ] && [ -x "$INIT" ] || { ERROR='service_missing'; return 1; }
}

action_settings() {
	# Stopping a running service must work even if its configuration is broken.
	if [ "$1" = stop ]; then
		[ -x "$INIT" ] || { ERROR=service_missing; return 1; }
	else
		settings
	fi
}

lock() {
	if mkdir "$RUN/lock" 2>/dev/null; then
		printf '%s' "$$" > "$RUN/lock/pid"
		date +%s > "$RUN/lock/start"
		return 0
	fi
	# 锁已存在：若持有者已消失（进程被杀/超时中断）则清理后重试一次
	lock_busy && return 1
	mkdir "$RUN/lock" 2>/dev/null || return 1
	printf '%s' "$$" > "$RUN/lock/pid"
	date +%s > "$RUN/lock/start"
}

# 返回 0 表示确有存活的持有者（真正忙）；否则清理陈旧锁并返回 1。
# 兼顾 mkdir 与写入 pid 之间的短暂窗口，避免误清理刚建立的锁。
lock_busy() {
	[ -d "$RUN/lock" ] || return 1
	local pid start now
	pid=$(cat "$RUN/lock/pid" 2>/dev/null)
	if [ -n "$pid" ]; then
		kill -0 "$pid" 2>/dev/null && return 0
	else
		start=$(cat "$RUN/lock/start" 2>/dev/null)
		now=$(date +%s)
		[ -n "$start" ] && [ "$((now - start))" -lt 20 ] && return 0
	fi
	unlock
	return 1
}

unlock() {
	rm -f "$RUN/lock/pid" "$RUN/lock/start"
	rmdir "$RUN/lock" 2>/dev/null
}

job() {
	json_init
	json_add_string state "$1"
	json_add_string code "$2"
	json_add_string argument "${4:-${ERROR_ARG:-}}"
	json_add_string details "${3:-}"
	json_add_int updated "$(date +%s)"
	json_dump > "$RUN/job.new" && mv -f "$RUN/job.new" "$RUN/job.json"
}

running_pid() {
	ubus call service list '{"name":"concord"}' 2>/dev/null |
		jsonfilter -e '@["concord"].instances.*.pid' 2>/dev/null | head -n 1
}

# 进程已运行秒数：系统运行时间减去进程启动时的 jiffies（/proc/<pid>/stat 第 22 字段）。
process_uptime() {
	local pid="$1" up stat rest start hz
	[ -n "$pid" ] && [ -r "/proc/$pid/stat" ] || return 1
	read -r up _ < /proc/uptime 2>/dev/null || return 1
	up=${up%.*}
	case "$up" in '' | *[!0-9]*) return 1 ;; esac
	stat=$(cat "/proc/$pid/stat" 2>/dev/null) || return 1
	# comm 字段（第 2 字段）用 () 包裹且可能含空格，去掉它之后 state 成为第 1 个位置参数，
	# starttime（第 22 字段）即第 20 个位置参数。
	rest=${stat##*') '}
	# shellcheck disable=SC2086
	set -- $rest
	start=${20}
	case "$start" in '' | *[!0-9]*) return 1 ;; esac
	hz=$(getconf CLK_TCK 2>/dev/null)
	case "$hz" in '' | *[!0-9]*) hz=100 ;; esac
	start=$((start / hz))
	[ "$up" -ge "$start" ] || return 1
	echo $((up - start))
}

healthy() {
	# Require a stable live PID across three observations; a respawn is a failure.
	local first current _attempt
	sleep 1
	first=$(running_pid)
	[ -n "$first" ] && kill -0 "$first" 2>/dev/null || return 1
	for _attempt in 1 2; do
		sleep 1
		current=$(running_pid)
		[ "$current" = "$first" ] && kill -0 "$current" 2>/dev/null || return 1
	done
}

# Run a command with a bounded lifetime without requiring coreutils-timeout.
run_timeout() (
	trap - EXIT HUP INT TERM
	limit="$1"
	shift
	command_pid=''
	watchdog_pid=''
	# Called by the EXIT trap below, including timeout and signal exits.
	# shellcheck disable=SC2329
	cleanup_timeout() {
		[ -z "$watchdog_pid" ] || kill "$watchdog_pid" 2>/dev/null
		[ -z "$command_pid" ] || kill -KILL "$command_pid" 2>/dev/null
		[ -z "$watchdog_pid" ] || wait "$watchdog_pid" 2>/dev/null
	}
	trap cleanup_timeout EXIT
	trap 'exit 143' HUP INT TERM
	"$@" &
	command_pid=$!
	(
		trap - EXIT HUP INT TERM
		elapsed=0
		while kill -0 "$command_pid" 2>/dev/null; do
			sleep 1
			elapsed=$((elapsed + 1))
			if [ "$elapsed" -eq "$limit" ]; then
				kill -TERM "$command_pid" 2>/dev/null || exit 0
			elif [ "$elapsed" -ge "$((limit + 2))" ]; then
				kill -KILL "$command_pid" 2>/dev/null
				exit 0
			fi
		done
	) &
	watchdog_pid=$!
	wait "$command_pid"
	result=$?
	command_pid=''
	exit "$result"
)

service_do() {
	run_timeout 12 "$INIT" "$1" > "$RUN/service.log" 2>&1
}

stop_service() {
	local state pids pid attempt alive running
	service_do stop || { ERROR=stop_failed; DETAILS=$(head -c 8192 "$RUN/service.log"); return 1; }
	for attempt in 0 1 2 3 4 5 6 7 8 9 10; do
		# Fail closed if procd cannot confirm the state; check every instance.
		state=$(ubus call service list '{"name":"concord"}') || { ERROR=service_status_failed; return 1; }
		json_load "$state" || { ERROR=service_status_failed; return 1; }
		command -v jsonfilter >/dev/null || { ERROR=service_status_failed; return 1; }
		pids=$(jsonfilter -s "$state" -e '@["concord"].instances.*.pid')
		running=$(jsonfilter -s "$state" -e '@["concord"].instances.*.running')
		case "$pids:$running" in :*true*) ERROR=service_status_failed; return 1;; esac
		alive=0
		for pid in $pids; do
			case "$pid" in ''|*[!0-9]*) ERROR=service_status_failed; return 1;; esac
			if kill -0 "$pid" 2>/dev/null; then alive=1; fi
		done
		[ "$alive" = 0 ] && return 0
		[ "$attempt" -lt 10 ] || { ERROR=stop_failed; DETAILS='等待服务进程退出超时'; return 1; }
		sleep 1
	done
}

# Read Linux mount identity from stdin, retaining the containing filesystem.
cache_mount_identity() {
	awk -v path="$CACHE" -v root="$WORKDIR" '
		$5 == path || $5 == root || (index($5, root "/") == 1 && index(path, $5 "/") == 1) { unsafe=1 }
		($5 == "/" || index(path, $5 "/") == 1) && length($5) > longest {
			longest=length($5); identity=$1 ":" $3 ":" $4 ":" $5
		}
		END {
			if (unsafe) exit 1
			if (!longest) exit 2
			print identity
		}'
}

# BusyBox ls is available even on firmware built without the stat applet.
cache_file_identity() {
	local metadata links result
	metadata=$(LC_ALL=C ls -ldni "$CACHE") || { ERROR=cache_inspect_failed; return 1; }
	metadata=$(printf '%s\n' "$metadata" | awk '
		NR == 1 && $1 ~ /^[0-9]+$/ && $2 ~ /^-/ && $3 ~ /^[0-9]+$/ { value=$1 ":" $3 }
		END { if (NR != 1 || value == "") exit 1; print value }
	') || { ERROR=cache_inspect_failed; return 1; }
	links=${metadata##*:}
	[ "$links" = 1 ] || { ERROR=cache_path_unsafe; return 1; }
	cache_mount_identity < /proc/self/mountinfo >/dev/null
	result=$?
	case "$result" in
		0) ;;
		1) ERROR=cache_path_unsafe; return 1;;
		*) ERROR=cache_inspect_failed; return 1;;
	esac
	return 0
}

cache_settings() {
	local file files=""
	settings || return 1
	case "$WORKDIR" in
		/etc/concord|/usr/share/concord|/var/lib/concord|/tmp/concord) ;;
		*) ERROR=cache_workdir_unsafe; return 1;;
	esac
	[ -d "$WORKDIR" ] && [ "$(readlink -f "$WORKDIR")" = "$WORKDIR" ] || {
		ERROR=cache_workdir_unsafe; return 1;
	}
	# Concord can replace both files on shutdown. Revalidate the two fixed paths after stopping.
	CACHE=''
	for file in "$WORKDIR/fake-ip.cache" "$WORKDIR/fake-ip6.cache"; do
		[ ! -L "$file" ] || { ERROR=cache_path_unsafe; return 1; }
		[ -e "$file" ] || continue
		[ -f "$file" ] && [ "$(readlink -f "$file")" = "$file" ] &&
			[ "$file" != "$(readlink -f "$CONFIG")" ] || { ERROR=cache_path_unsafe; return 1; }
		CACHE="$file"
		cache_file_identity || return 1
		files="${files:+$files }$file"
	done
	CACHE="$files"
	CACHE_TOKEN=$(printf '%s\n' "$WORKDIR" "$SERVICE_USER" "$(config_revision)" | sha256sum | cut -d ' ' -f 1)
}

reset_cache() {
	local expected="$1" start="$2" failure file
	DETAILS=''
	cache_settings || return 1
	[ "$expected" = "$CACHE_TOKEN" ] || { ERROR=cache_changed; return 1; }
	stop_service || return 1
	# Re-read configuration and revalidate paths after waiting for the service.
	cache_settings || return 1
	[ "$expected" = "$CACHE_TOKEN" ] || { ERROR=cache_changed; return 1; }
	for file in $CACHE; do
		rm -f "$file" || { ERROR=cache_remove_failed; return 1; }
	done
	if [ "$start" = 1 ]; then
		if ! start_service start cache_start_failed; then
			failure="$DETAILS"
			if ! stop_service; then failure="$failure；停止服务失败，请检查运行状态"; fi
			ERROR=cache_start_failed
			DETAILS="$failure"
			return 1
		fi
	fi
	DETAILS="缓存文件：${CACHE:-无}"
}

check_config() {
	ERROR_ARG=''
	[ -f "$1" ] || { ERROR='config_missing'; return 1; }
	[ "$(wc -c < "$1")" -le "$MAX_SIZE" ] || { ERROR='config_too_large'; return 1; }
	run_timeout 15 "$BIN" -t -c "$1" > "$RUN/check.log" 2>&1
	local result=$?
	DETAILS=$(head -c 8192 "$RUN/check.log")
	[ "$result" -eq 0 ] || { ERROR=check_failed; ERROR_ARG="$result"; return 1; }
}

config_revision() {
	# Include the path so a UCI path change invalidates an open editor too.
	{ printf '%s\n' "$CONFIG"; if [ -f "$CONFIG" ]; then sha256sum "$CONFIG"; else printf 'missing\n'; fi; } |
		sha256sum | cut -d ' ' -f 1
}

stage_config() {
	local tmp
	[ ! -L "$CONFIG" ] && { [ ! -e "$CONFIG" ] || [ -f "$CONFIG" ]; } || return 1
	mkdir -p "$(dirname "$CONFIG")" || return 1
	tmp=$(mktemp "${CONFIG}.panel.XXXXXX") || return 1
	if [ -f "$CONFIG" ]; then
		cp -p "$CONFIG" "$tmp" || { rm -f "$tmp"; return 1; }
	else
		if ! chown "$SERVICE_USER" "$tmp" || ! chmod 600 "$tmp"; then
			rm -f "$tmp"
			return 1
		fi
	fi
	printf '%s' "$1" > "$tmp" || { rm -f "$tmp"; return 1; }
	printf '%s' "$tmp"
}

save_config() {
	local content="$1" expected="$2" tmp
	# An empty revision means an unconditional overwrite (upload/download);
	# a non-empty revision must still match the file on disk.
	if [ -n "$expected" ] && [ "$expected" != "$(config_revision)" ]; then
		ERROR=config_changed; return 1
	fi
	tmp=$(stage_config "$content") || { ERROR=config_save_failed; return 1; }
	if [ -f "$CONFIG" ] && cmp -s "$tmp" "$CONFIG"; then
		rm -f "$tmp"
		return 0
	fi
	mv -f "$tmp" "$CONFIG" || { rm -f "$tmp"; ERROR=config_save_failed; return 1; }
}

start_service() {
	check_config "$CONFIG" || return 1
	ensure_uci || { DETAILS='无法写入 UCI 配置'; ERROR="$2"; return 1; }
	if uci set concord.main.enabled=1 && uci commit concord && service_do "$1" && healthy; then
		return 0
	fi
	DETAILS=$(head -c 8192 "$RUN/service.log" 2>/dev/null)
	ERROR="$2"
	return 1
}

# 下载并替换 concord 核心。运行在后台 worker 中，不受 XHR/ubus 超时限制。
update_core() {
	local url="$1" archive="$RUN/download" tmp was_running=0
	case "$url" in https://*) ;; *) ERROR=url_invalid; DETAILS='请填写可信的 HTTPS 内核直链'; return 1;; esac
	ERROR=download_failed
	DETAILS='下载失败，请检查地址和证书'
	curl -fsSL --proto '=https' --max-time 300 -o "$archive" -- "$url" || return 1
	tmp=$(mktemp "$BIN.new.XXXXXX") || { DETAILS='无法在 /usr/bin 创建临时文件'; return 1; }
	DETAILS='需要 Concord 可执行文件或包含 concord 的 tar.gz 文件'
	if gzip -t "$archive" 2>/dev/null; then
		tar -xzOf "$archive" concord > "$tmp" 2>/dev/null ||
			gzip -dc "$archive" > "$tmp" || { rm -f "$tmp"; return 1; }
	else
		cp "$archive" "$tmp" || { rm -f "$tmp"; return 1; }
	fi
	chmod 755 "$tmp" && run_timeout 5 "$tmp" run --help </dev/null > "$RUN/help" 2>&1 &&
		grep -q '^Usage: concord run ' "$RUN/help" || { rm -f "$tmp"; return 1; }
	[ -z "$(running_pid)" ] || was_running=1
	mv -f "$tmp" "$BIN" || { rm -f "$tmp"; DETAILS='无法安装 /usr/bin/concord'; return 1; }
	DETAILS='已安装 /usr/bin/concord'
	if [ "$was_running" = 1 ]; then
		service_do restart && healthy || { ERROR=start_failed; DETAILS='核心已更新，重启失败，请检查日志'; return 1; }
	fi
	return 0
}

worker() {
	local action="$1" expected="${2:-}"
	printf '%s' "$$" > "$RUN/lock/pid"
	trap 'worker_exit' EXIT
	trap 'job error operation_interrupted; exit 1' HUP INT TERM
	job running operation_running '' "$action"
	# 核心下载须在核心/配置尚未就绪时也能运行，绕过 action_settings。
	if [ "$action" = update_core ]; then
		update_core "$expected" || { job error "$ERROR" "$DETAILS"; return 1; }
		job success core_updated "$DETAILS"
		return 0
	fi
	action_settings "$action" || { job error "$ERROR"; return 1; }
	case "$action" in apply)
		[ "$expected" = "$(config_revision)" ] || { job error config_changed; return 1; };;
	esac
	case "$action" in
		validate)
			check_config "$RUN/validation.yaml" || { job error "$ERROR" "$DETAILS"; return 1; }
			job success check_passed "$DETAILS";;
		apply)
			start_service restart apply_failed || { job error "$ERROR" "$DETAILS"; return 1; }
			job success 'config_applied';;
		start|restart)
			start_service "$action" start_failed || { job error "$ERROR" "$DETAILS"; return 1; }
			job success 'service_running';;
		stop)
			stop_service || { job error "$ERROR" "$DETAILS"; return 1; }
			job success 'service_stopped';;
		cache_reset|cache_reset_start)
			reset_cache "$expected" "$([ "$action" = cache_reset_start ] && echo 1 || echo 0)" || {
				job error "$ERROR" "$DETAILS"; return 1;
			}
			job success "$action" "$DETAILS";;
		*) job error 'action_unknown'; return 1;;
	esac
}

worker_exit() {
	rm -f "$RUN/download" "$RUN/help" "$RUN/check.log" "$RUN/service.log" "$RUN/validation.yaml"
	unlock
}
