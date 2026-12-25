#!/bin/bash
# Memory check of the radar service under a container limit, against invented weather sources (no real data, no server).
# Usage: tools/memory-check/run.sh <radar-image> <name> <minutes> <layers> <out-dir>
# Needs Docker, the image memcheck-py (numpy, h5py, netCDF4) and the volume memcheck-data with the generated files (see
# .github/workflows/memory-check.yml).
# MEMORY_LIMIT (default 768m, the live limit) and CACHE_MAX_MB (default 512, the live value) can be overridden.
set -euo pipefail
image=$1 name=$2 minutes=$3 layers=$4 out=$5
here=$(cd "$(dirname "$0")" && pwd)
limit=${MEMORY_LIMIT:-768m}
net=$name-net
mkdir -p "$out"

cleanup() { docker rm -fv "$name" "$name-db" "$name-fake" >/dev/null 2>&1 || true; docker network rm "$net" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

docker network create "$net" >/dev/null
docker run -d --name "$name-db" --network "$net" --network-alias db --tmpfs /var/lib/mysql \
  -e MARIADB_ROOT_PASSWORD=throwaway -e MARIADB_DATABASE=showernow -e MARIADB_USER=showernow -e MARIADB_PASSWORD=throwaway \
  mariadb:12.3 --max-allowed-packet=64M >/dev/null
docker create --name "$name-fake" --network "$net" --network-alias fake -v "${DATA_VOLUME:-memcheck-data}:/data:ro" \
  memcheck-py python /fake_sources.py serve /data >/dev/null
docker cp "$here/fake_sources.py" "$name-fake:/fake_sources.py"
docker start "$name-fake" >/dev/null

env=(-e DB_HOST=db -e DB_NAME=showernow -e DB_USER=showernow -e DB_PASSWORD=throwaway
     -e WMS_URL=http://fake:8000/ows -e EUMETSAT_WMS_URL=http://fake:8000/geoserver/wms
     -e OPERA_URL=http://fake:8000/opera -e OPERA_BACKUP_URL= -e NOAA_RAIN_URL=http://fake:8000/noaa
     -e "LAYERS=$layers" -e TEMP_SOURCE=wms -e "CACHE_MAX_MB=${CACHE_MAX_MB:-512}")
for _ in $(seq 60); do
  docker exec "$name-db" healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 && break
  sleep 2
done
docker run --rm --network "$net" "${env[@]}" "$image" migrate --yes >"$out/migrate.log" 2>&1

docker run -d --name "$name" --network "$net" --memory "$limit" --memory-swap "$limit" --cpus 2 "${env[@]}" "$image" serve >/dev/null
docker cp "$here/load.py" "$name-fake:/load.py"

echo "seconds,current_mb,anon_mb,peak_mb,slots_served,served_mb" >"$out/memory.csv"
start=$(date +%s)
served=0 megabytes=0
while :; do
  now=$(($(date +%s) - start))
  [ "$now" -ge $((minutes * 60)) ] && break
  [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || break
  # one pass of client traffic (fills the slot cache like real clients), then one memory sample
  read -r served megabytes < <(docker exec "$name-fake" python /load.py "http://$name:8080" "$layers" 2>>"$out/load.log" || echo "$served 0")
  sample=$(docker exec "$name" sh -c 'c=/sys/fs/cgroup; echo $(cat $c/memory.current) $(awk "/^anon /{print \$2}" $c/memory.stat) $(cat $c/memory.peak)' 2>/dev/null) || break
  echo "$sample" | awk -v t="$now" -v s="$served" -v m="$megabytes" '{printf "%d,%.0f,%.0f,%.0f,%d,%.0f\n", t, $1/1048576, $2/1048576, $3/1048576, s, m}' >>"$out/memory.csv"
  sleep 5
done

docker inspect -f 'running={{.State.Running}} oomkilled={{.State.OOMKilled}} exit={{.State.ExitCode}}' "$name" | tee "$out/state.txt"
docker logs "$name" >"$out/radar.log" 2>&1 || true
# proof that the radar picture is still served: the newest stored radar slot
docker exec "$name-fake" python /load.py "http://$name:8080" "$layers" /tmp/radar.webp >>"$out/load.log" 2>&1 && docker cp "$name-fake:/tmp/radar.webp" "$out/radar.webp" || echo "no radar picture" | tee -a "$out/state.txt"
tail -1 "$out/memory.csv"
