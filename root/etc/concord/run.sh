#!/bin/sh
. /etc/concord/core.sh

log="$RUN/core.log"
(prepare && : >> "$log") || exit 1

# Keep the same inode open across rotations so procd can track Concord directly.
pid=$$
(
	umask 077
	while sleep 5 && kill -0 "$pid" 2>/dev/null; do
		size=$(wc -c < "$log") || continue
		[ "$size" -ge 262144 ] || continue
		tail -c 32768 "$log" > "$log.tmp" && mv -f "$log.tmp" "$log.1"
		: > "$log"
	done
) </dev/null >/dev/null 2>&1 &
exec "$@" >> "$log" 2>&1
