#!/bin/sh
# What cron does on a Barman host: `barman cron` (streaming, WAL processing, local
# retention) every 30 s, a backup daily at 03:00 UTC, the first as soon as Barman
# can take one, and the same retention in Garage. Upload to Garage is the hooks'
# job (barman.conf).
set -u
server=${BARMAN_SERVER:?}
: "${STREAMING_CONNINFO:?}"
cloud="--endpoint-url $GARAGE_URL --addressing-style path"
streaming=/var/lib/barman/$server/streaming

# A restore that replays all of Barman's newest, finished segment promotes a new
# timeline exactly where it ends (k8s.sh copies that segment to Garage, OT-014
# 6.1). Asked to start there on the old timeline, Postgres answers "timeline
# over" without streaming, which pg_receivewal takes as an error, so Barman
# retries for ever. When the newest file is such a segment, start the next
# timeline at that point instead: what `barman receive-wal --reset` does (an
# empty .partial names the position), but at the fork rather than the server's
# current position, so no WAL is skipped.
follow_timeline_switch() {
  newest=
  # Names sort by timeline, then position; a glob expands sorted.
  for f in "$streaming"/????????????????????????*; do
    # No match leaves the pattern itself (a new volume has no directory yet).
    [ -e "$f" ] || continue
    case ${f##*/} in *.tmp) ;; *) newest=${f##*/} ;; esac
  done
  case $newest in '' | *.partial) return 0 ;; esac
  tli=$((0x$(echo "$newest" | cut -c1-8)))
  segno=$((0x$(echo "$newest" | cut -c9-16) * 256 + 0x$(echo "$newest" | cut -c17-24) + 1))
  end=$(printf '%X/%X' $((segno / 256)) $((segno % 256 * 0x1000000)))
  current=$(psql "$STREAMING_CONNINFO replication=true" -XAtc IDENTIFY_SYSTEM 2>/dev/null | cut -d'|' -f2) || return 0
  [ -n "$current" ] && [ "$current" -gt "$tli" ] || return 0
  # The current timeline's history: one "parent<TAB>switchpoint<TAB>reason" line
  # per ancestor, oldest first; the child of each is the next line's (or current).
  next=$(psql "$STREAMING_CONNINFO replication=true" -XAtc "TIMELINE_HISTORY $current" 2>/dev/null |
    awk -F'\t' -v tli="$tli" -v end="$end" -v cur="$current" '
      { sub(/^[0-9A-F]+\.history\|/, "") } # the first row starts with the file name
      /^[0-9]+\t/ { if (found) { print $1; exit } if ($1 == tli && toupper($2) == end) found = 1 }
      END { if (found) print cur }' | head -n 1) # exit runs END too: the first line wins
  [ -n "$next" ] || return 0
  partial=$(printf '%08X%08X%08X.partial' "$next" $((segno / 256)) $((segno % 256)))
  echo "barman-run: $newest ends timeline $tli at $end; streaming resumes on timeline $next ($partial)"
  : >"$streaming/$partial"
}

done_day=
while true; do
  follow_timeline_switch
  barman -q cron
  if [ -z "$(barman list-backups --minimal "$server")" ]; then
    if barman check "$server" 2>/dev/null | grep -q 'receive-wal running: OK'; then
      barman backup --wait "$server" && done_day=$(date -u +%F)
    fi
  elif [ "$(date -u +%H)" = 03 ] && [ "$done_day" != "$(date -u +%F)" ]; then
    # shellcheck disable=SC2086
    barman backup --wait "$server" &&
      barman-cloud-backup-delete $cloud --retention-policy "$RETENTION" "$GARAGE_DEST" "$server" &&
      done_day=$(date -u +%F)
  fi
  sleep 30
done
