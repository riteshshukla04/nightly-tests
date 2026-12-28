#!/usr/bin/env bash
# Reproduction harness for the intermittent iOS failure in Nitro-based libraries:
#
#   error: Conformance of 'NS…' to 'NSCopying' not found in referenced module 'Foundation'
#
# It is reported while the NitroModules pod's Swift sources are compiled.
#
# Phase A: full clean builds with the same xcodebuild command as test-library-on-nightly.
# Phase B: replays only NitroModules' Swift frontend jobs, with the implicit Clang module
#          cache and the index store controlled separately, to see what the failure needs.
#
# Every result is one row in $OUT_DIR/results.tsv. The script measures; it only exits
# non-zero when it could not measure anything.
set -uo pipefail

APP_DIR=${APP_DIR:-/tmp/RNApp}
OUT_DIR=${OUT_DIR:-$PWD/repro-results}
LABEL=${LABEL:-unnamed}
FULL_BUILDS=${FULL_BUILDS:-8}
FULL_BUILD_BUDGET_MIN=${FULL_BUILD_BUDGET_MIN:-40}
TOTAL_BUDGET_MIN=${TOTAL_BUDGET_MIN:-110}
SCHEME=${SCHEME:-RNApp}                # NitroModules = build only that pod and what it needs
# mode:module-cache:index-store:iterations[:jobs[:flavor]]
#   mode          all  = every frontend job of both architectures at once (like a build)
#                 each = one compile job at a time, state prepared before each job
#                 seeded = one compile job at a time, each starting from the index store
#                        that a seed job has just filled alone. The seed compiles only the
#                        first file (AnyMap.swift, no Foundation import): it indexes the
#                        Swift standard library and writes the symbolic interfaces, but
#                        leaves Foundation unindexed. The index field then says what to
#                        take away again:
#                          nosymif = the symbolic interfaces (the job must write them
#                                    itself, without indexing the standard library first)
#                          nounits = units and records, keeping the symbolic interfaces
#                          keep    = nothing
#                 seededfull = same, but the seed is the first compile job as built
#                        (three files, imports Foundation, so Foundation is indexed too)
#   module cache  cold = wiped first, warm = left as the previous step left it
#   index store   fresh          = wiped first
#                 fresh-noclang  = wiped first, plus -index-ignore-clang-modules
#                                  (no index data and no symbolic interfaces for Clang modules)
#                 fresh-nosystem = wiped first, minus -index-system-modules
#                                  (system Swift modules such as Foundation are not indexed)
#                 warm           = left alone
#                 off            = index flags removed
#   jobs          the driver's -jN, which decides how the files are grouped into compile
#                 jobs (1 = one job for all files, 16 = one file per job); default: as built
#   flavor        inc = keep -incremental and parseable output, so every compile job gets
#                 the same command line as under xcodebuild (it also writes .swiftdeps)
# ROUNDS=none skips the replays.
ROUNDS=${ROUNDS:-"each:warm:fresh:3 each:warm:fresh-noclang:2 each:warm:fresh-nosystem:2 each:warm:fresh:2:16 each:warm:fresh:2:1 all:warm:fresh:8 all:cold:fresh:6 all:cold:off:4 each:cold:fresh:1"}
JOBS_OVERRIDE=${JOBS_OVERRIDE:-}       # default -jN for rounds that do not name one
XCODEBUILD_EXTRA=${XCODEBUILD_EXTRA:-} # extra build settings, e.g. COMPILER_INDEX_STORE_ENABLE=NO
XCODE_SDK=${XCODE_SDK:-iphonesimulator} # SDK name, or the full path of an SDK (e.g. another Xcode's)
DERIVED_DATA=${DERIVED_DATA:-}         # empty on CI: Xcode's default location, as in the nightly job
SIG="not found in referenced module 'Foundation'"
[ "$ROUNDS" = none ] && ROUNDS=""

START=$(date +%s)
mkdir -p "$OUT_DIR/logs" "$OUT_DIR/maps"
RESULTS=$OUT_DIR/results.tsv
printf 'phase\tround\titer\tjobno\tarch\tjob\trc\tconformance_errors\tstart_ms\tend_ms\tnote\n' > "$RESULTS"

now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time() * 1000'; }
over_budget() { [ "$(date +%s)" -ge $(( START + $1 * 60 )) ]; }

{
  echo "label: $LABEL"
  echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "host: $(uname -m), $(sysctl -n hw.ncpu) cpus, $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
  echo "os: $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  echo "image: ${ImageOS:-?} ${ImageVersion:-?}"
  echo "xcode: $(xcodebuild -version | tr '\n' ' ')"
  echo "swift: $(xcrun swift-frontend -version 2>&1 | head -1)"
  echo "nitro: $(node -p "require('$APP_DIR/node_modules/react-native-nitro-modules/package.json').version" 2>/dev/null)"
  echo "react-native: $(node -p "require('$APP_DIR/node_modules/react-native/package.json').version" 2>/dev/null)"
  echo "scheme: $SCHEME"
  echo "xcodebuild extra: ${XCODEBUILD_EXTRA:-none}"
  echo "sdk: $XCODE_SDK"
  echo "extra swift flags on NitroModules: $(grep -m1 -o -E 'OTHER_SWIFT_FLAGS"\] = .*' "$APP_DIR/node_modules/react-native-nitro-modules/NitroModules.podspec" 2>/dev/null | cut -d= -f2- || true)"
  echo "rounds: $ROUNDS"
} | tee "$OUT_DIR/environment.txt"

# ---------------------------------------------------------------- phase A

wipe_derived_data() {
  if [ -n "$DERIVED_DATA" ]; then
    if [ -d "$DERIVED_DATA" ] && [ ! -f "$DERIVED_DATA/.repro-harness" ]; then
      echo "refusing to wipe $DERIVED_DATA: not created by this script" >&2
      exit 2
    fi
    rm -rf "$DERIVED_DATA"
    mkdir -p "$DERIVED_DATA"
    touch "$DERIVED_DATA/.repro-harness"
  elif [ "${GITHUB_ACTIONS:-}" = true ]; then
    # Same cleanup as the nightly job's retry.
    rm -rf "$HOME/Library/Developer/Xcode/DerivedData"/* || true
  else
    echo "refusing to wipe the default DerivedData outside CI; set DERIVED_DATA" >&2
    exit 2
  fi
}

full_build() { # $1 = log file
  local args=(build -workspace RNApp.xcworkspace -scheme "$SCHEME" -sdk "$XCODE_SDK")
  [ -n "$DERIVED_DATA" ] && args+=(-derivedDataPath "$DERIVED_DATA")
  # shellcheck disable=SC2086
  (cd "$APP_DIR/ios" && xcodebuild "${args[@]}" $XCODEBUILD_EXTRA) > "$1" 2>&1
}

# While a build runs, once a second: which of NitroModules' Swift frontend processes are
# alive (pid, parent, elapsed, target, kind, primary files) and which symbolic interfaces
# the index store holds. Runs until killed.
sampler() { # $1 = output file
  local root=${DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData}
  while :; do
    printf '== %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.1f", time()')"
    ps -axww -o pid=,ppid=,etime=,command= | awk '
      /swift-frontend/ && /-module-name NitroModules/ {
        prim = ""; tgt = "?"
        for (i = 1; i <= NF; i++) {
          if ($i == "-primary-file") { n = split($(i + 1), a, "/"); prim = prim a[n] "," }
          if ($i == "-target") tgt = $(i + 1)
        }
        print "P", $1, $2, $3, tgt, (($0 ~ / -emit-module /) ? "emit-module" : "compile"), prim
      }'
    find "$root" -path '*/Index.noindex/DataStore/interfaces/*' -type f \
      -exec stat -f 'I %Sm %z %N' -t '%H:%M:%S' {} + 2>/dev/null | sed -E 's#/.*/##'
    sleep 1
  done > "$1" 2>/dev/null
}

# Which compile groups printed the error in an xcodebuild log.
failing_groups() {
  awk -v sig="$SIG" '
    /^SwiftCompile normal [A-Za-z0-9_]+ Compiling/ {
      s = $0
      sub(/^SwiftCompile normal [A-Za-z0-9_]+ Compiling\\ /, "", s)
      sub(/ \/.*$/, "", s)
      gsub(/\\/, "", s)
      gsub(/, /, ",", s)
      t = $0
      sub(/^.*\(in target \047/, "", t)
      sub(/\047.*$/, "", t)
      blk = $3 ":" (t == "NitroModules" ? "" : t ":") s
    }
    index($0, sig) { seen[blk] = 1 }
    END { for (b in seen) print b }
  ' "$1" | sort | paste -sd';' -
}

DRIVER_SOURCE=$OUT_DIR/driver-source.log
phase_a() {
  local i log s rc secs n groups note store crashes spid
  for i in $(seq 1 "$FULL_BUILDS"); do
    if [ "$i" -gt 1 ] && over_budget "$FULL_BUILD_BUDGET_MIN"; then
      echo "full builds: time budget used after $((i - 1)) builds"
      break
    fi
    wipe_derived_data
    log=$OUT_DIR/logs/full-build-$i.log
    sampler "$OUT_DIR/logs/full-build-$i-timeline.txt" &
    spid=$!
    s=$(now_ms)
    full_build "$log"
    rc=$?
    kill "$spid" 2>/dev/null
    wait "$spid" 2>/dev/null
    gzip -f "$OUT_DIR/logs/full-build-$i-timeline.txt"
    secs=$(( ($(now_ms) - s) / 1000 ))
    n=$(grep -c -F "$SIG" "$log")
    groups=$(failing_groups "$log")
    note=$groups
    if [ "$rc" -ne 0 ] && [ "$n" -eq 0 ]; then
      note="other: $(grep -m1 -E 'error: |error:|\*\* BUILD FAILED' "$log" | cut -c1-200 | tr '\t' ' ')"
    fi
    crashes=$(grep -c -E '^Stack dump:|We emitted an error' "$log")
    if [ "$crashes" -gt 0 ]; then note="$note crashes=$crashes"; fi
    store=$(grep -m1 -o -E -- ' -index-store-path [^ ]+' "$log" | awk '{print $2}')
    if [ -n "$store" ]; then
      note="$note symif=$(find "$store/interfaces" -type f 2>/dev/null | wc -l | tr -d ' ')"
      # Symbolic interfaces and module units (name, size, modification time).
      {
        find "$store/interfaces" -type f -exec stat -f '%Sm %z %N' -t '%H:%M:%S' {} + 2>/dev/null
        find "$store" -path '*/units/*' -type f \( -name '*.swiftinterface-*' -o -name '*.pcm-*' -o -name '*.swiftmodule-*' \) \
          -exec stat -f '%Sm %z %N' -t '%H:%M:%S' {} + 2>/dev/null
      } | sed "s#$store/##" | sort | gzip > "$OUT_DIR/logs/full-build-$i-indexstore.txt.gz"
    fi
    printf 'A\tfull-build\t%s\t0\tall\txcodebuild\t%s\t%s\t%s\t%s\t%s\n' \
      "$i" "$rc" "$n" "$s" "$(( s + secs * 1000 ))" "$note" >> "$RESULTS"
    echo "full build #$i: rc=$rc ${secs}s conformance_errors=$n ${note}"
    if grep -q -E 'builtin-SwiftDriver -- .* -module-name NitroModules ' "$log"; then
      cp "$log" "$DRIVER_SOURCE"
    fi
    gzip -f "$log"
  done
}

# ---------------------------------------------------------------- phase B

DRV=$OUT_DIR/driver-commands.txt
JOBS=""
MODCACHE=""; INDEXSTORE=""; SESSION=""; WORKDIR=""
SNAP=${TMPDIR:-/tmp}/repro-index-snapshot.$$   # copy of a seeded index store

driver_arg() { grep -o -E -- " $1 [^ ]+" "$DRV" | awk '{print $2}'; }

prepare_replay() {
  if [ ! -f "$DRIVER_SOURCE" ]; then
    echo "replay: no build got as far as NitroModules' Swift driver; nothing to replay"
    return 1
  fi
  grep -E 'builtin-SwiftDriver -- .* -module-name NitroModules ' "$DRIVER_SOURCE" \
    | sed -E 's/^ *builtin-SwiftDriver -- //' | sort -u > "$DRV"
  MODCACHE=$(driver_arg -module-cache-path | grep 'ModuleCache.noindex$' | head -1)
  INDEXSTORE=$(driver_arg -index-store-path | head -1)
  SESSION=$(driver_arg -clang-build-session-file | head -1)
  WORKDIR=$(driver_arg -working-directory | head -1)
  [ -n "$WORKDIR" ] || WORKDIR=$APP_DIR/ios/Pods
  echo "replay: $(wc -l < "$DRV" | tr -d ' ') driver commands"
  echo "replay: module cache $MODCACHE"
  echo "replay: index store  ${INDEXSTORE:-none}"
  echo "replay: flags $(grep -o -E -- ' -j[0-9]+| -explicit-module-build| -cxx-interoperability-mode[^ ]*| -swift-version [0-9]+' "$DRV" | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
  case "$MODCACHE" in
    */ModuleCache.noindex) ;;
    *) echo "replay: unexpected module cache path, skipping"; return 1 ;;
  esac
  case "$INDEXSTORE" in
    */Index.noindex/DataStore | "") ;;
    *) echo "replay: unexpected index store path, skipping"; return 1 ;;
  esac

  [ -s "$DRV" ]
}

# Sets JOBS to the list of frontend jobs the driver plans for -j$1 (empty = as built).
# $2 = inc keeps the build's -incremental and parseable-output flags.
select_jobs() {
  local j=${1:-$JOBS_OVERRIDE} flavor=${2:-} tag cmd k=0 ofm
  tag=${j:-default}
  [ "$flavor" = inc ] && tag="$tag-inc"
  JOBS=$OUT_DIR/frontend-jobs-j$tag.txt
  [ -f "$JOBS" ] && return 0
  : > "$JOBS"
  while IFS= read -r cmd; do
    k=$((k + 1))
    if [ "$flavor" = inc ]; then
      # Drop the driver's record of the last build, so that it plans every job again.
      ofm=$(printf '%s' "$cmd" | grep -o -E -- ' -output-file-map [^ ]+' | head -1 | awk '{print $2}')
      case "$ofm" in
        */NitroModules.build/Objects-normal/*)
          find "$(dirname "$ofm")" -maxdepth 1 \( -name '*.priors' -o -name '*.swiftdeps' \) -delete ;;
      esac
    else
      cmd=$(printf '%s' "$cmd" | sed -E 's/ -incremental / /; s/ -use-frontend-parseable-output / /')
    fi
    if [ -n "$j" ]; then
      cmd=$(printf '%s' "$cmd" | sed -E "s/ -j[0-9]+ / -j$j /")
    fi
    (cd "$WORKDIR" && sh -c "$cmd -driver-print-jobs") 2> "$OUT_DIR/print-jobs-j$tag-$k.err" \
      | grep -E 'swift-frontend.* -frontend ' >> "$JOBS"
  done < "$DRV"

  # The driver leaves its output maps in a temporary directory; keep our own copies.
  local map copy n=0
  for map in $(grep -o -E -- '-supplementary-output-file-map [^ ]+' "$JOBS" | awk '{print $2}' | sort -u); do
    n=$((n + 1))
    copy=$OUT_DIR/maps/supplementary-j$tag-$n
    if cp "$map" "$copy" 2>/dev/null; then
      sed -i '' "s#$map#$copy#g" "$JOBS"
    else
      echo "replay: output map $map is gone; that job may fail for an unrelated reason"
    fi
  done

  local total ln
  total=$(wc -l < "$JOBS" | tr -d ' ')
  echo "replay: -j$tag gives $total frontend jobs"
  for ln in $(seq 1 "$total"); do
    echo "  job $ln: $(job_arch "$ln") $(job_label "$ln")"
  done
}

job_cmd() { sed -n "${1}p" "$JOBS"; }
job_arch() { job_cmd "$1" | grep -o -E -- ' -target [A-Za-z0-9_]+' | head -1 | awk '{print $2}'; }
job_label() {
  local p
  p=$(job_cmd "$1" | grep -o -E -- ' -primary-file [^ ]+' | sed -E 's#.*/##' | paste -sd, -)
  if [ -n "$p" ]; then echo "$p"; else echo emit-module; fi
}

prepare_state() { # $1 = cold|warm, $2 = index mode
  if [ "$1" = cold ]; then rm -rf "$MODCACHE"; fi
  mkdir -p "$MODCACHE"
  if [ -n "$SESSION" ]; then
    mkdir -p "$(dirname "$SESSION")"
    touch "$SESSION"
  fi
  case "$2" in
    fresh*) if [ -n "$INDEXSTORE" ]; then rm -rf "$INDEXSTORE"; fi ;;
  esac
}

run_job() { # round iter jobno index-mode
  local round=$1 iter=$2 ln=$3 idx=$4 cmd log s e rc n note=""
  cmd=$(job_cmd "$ln")
  case "$idx" in
    off)
      cmd=$(printf '%s' "$cmd" | sed -E 's/ -index-store-path [^ ]+//g; s/ -index-unit-output-path [^ ]+//g; s/ -index-system-modules//g; s/ -index-ignore-[a-z-]+//g') ;;
    *-noclang)
      cmd="$cmd -index-ignore-clang-modules" ;;
    *-nosystem)
      cmd=$(printf '%s' "$cmd" | sed -E 's/ -index-system-modules//g') ;;
  esac
  log=$OUT_DIR/logs/$round-$iter-job$ln.log
  s=$(now_ms)
  (cd "$WORKDIR" && sh -c "$cmd") > "$log" 2>&1
  rc=$?
  e=$(now_ms)
  n=$(grep -c -F "$SIG" "$log")
  if [ "$rc" -ne 0 ] && [ "$n" -eq 0 ]; then
    note="other: $(grep -m1 -E 'error' "$log" | cut -c1-200 | tr '\t' ' ') "
  fi
  if [ -n "$INDEXSTORE" ]; then
    # What the index store holds when this job ends: symbolic interfaces of Clang modules
    # and units (one per indexed file or module).
    note="${note}symif=$(find "$INDEXSTORE/interfaces" -type f 2>/dev/null | wc -l | tr -d ' ') units=$(find "$INDEXSTORE" -path '*/units/*' -type f 2>/dev/null | wc -l | tr -d ' ')"
  fi
  printf 'B\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$round" "$iter" "$ln" "$(job_arch "$ln")" "$(job_label "$ln")" "$rc" "$n" "$s" "$e" "$note" >> "$RESULTS"
  if [ "$rc" -eq 0 ]; then
    # Of a passing job keep only the compiler's remarks, in order (what it indexed and
    # which symbolic interfaces it wrote), if it was asked for any.
    grep -E 'remark: ' "$log" | sed -E 's#^.*remark: ##' | uniq > "$log.remarks"
    if [ -s "$log.remarks" ]; then gzip -f "$log.remarks"; else rm -f "$log.remarks"; fi
    rm -f "$log"
  else
    gzip -f "$log"
  fi
}

run_round() { # mode module-cache index iterations [jobs [flavor]]
  local mode=$1 mc=$2 idx=$3 iters=$4 j=${5:-} flavor=${6:-} round="$1-$2-$3" i ln total failed arch seed
  local seedjobs roundjobs
  [ -n "$j" ] && round="$round-j$j"
  [ -n "$flavor" ] && round="$round-$flavor"
  seedjobs=""
  if [ "$mode" = seeded ]; then
    select_jobs 16 "$flavor"   # one file per compile job
    seedjobs=$JOBS
  fi
  select_jobs "$j" "$flavor"
  roundjobs=$JOBS
  [ -n "$seedjobs" ] || seedjobs=$roundjobs
  total=$(wc -l < "$JOBS" | tr -d ' ')
  if [ "$total" -eq 0 ]; then
    echo "round $round: the driver printed no jobs, skipping"
    return
  fi
  if [ "$idx" != off ] && [ -z "$INDEXSTORE" ]; then
    echo "round $round: the build has no index store, skipping"
    return
  fi
  echo "round $round: $iters iterations"
  for i in $(seq 1 "$iters"); do
    if over_budget "$TOTAL_BUDGET_MIN"; then
      echo "round $round: time budget used after $((i - 1)) iterations"
      return
    fi
    if [ "$mode" = all ]; then
      prepare_state "$mc" "$idx"
      for ln in $(seq 1 "$total"); do
        run_job "$round" "$i" "$ln" "$idx" &
      done
      wait
      if [ "$mc" = cold ]; then
        (cd "$MODCACHE" && find . -type f -exec stat -f '%z %N' {} + | sort -k2) \
          | gzip > "$OUT_DIR/logs/$round-$i-modcache.txt.gz"
      fi
      # Is a failure tied to the state it left on disk? Run each failed job again, alone,
      # without touching the module cache or the index store.
      failed=$(awk -F'\t' -v r="$round" -v i="$i" '$2 == r && $3 == i && $8 > 0 { print $4 }' "$RESULTS")
      for ln in $failed; do
        run_job "$round+rerun" "$i" "$ln" "$idx"
      done
    elif [ "$mode" = seeded ] || [ "$mode" = seededfull ]; then
      for arch in $(for ln in $(seq 1 "$total"); do job_arch "$ln"; done | sort -u); do
        # The seed: first compile job of this architecture in the seed list.
        JOBS=$seedjobs
        seed=""
        for ln in $(seq 1 "$(wc -l < "$JOBS" | tr -d ' ')"); do
          [ "$(job_label "$ln")" = emit-module ] && continue
          [ "$(job_arch "$ln")" = "$arch" ] || continue
          seed=$ln
          break
        done
        if [ -z "$seed" ]; then JOBS=$roundjobs; continue; fi
        prepare_state "$mc" fresh
        run_job "$round+seed" "$i" "$seed" fresh
        rm -rf "$SNAP"
        cp -Rp "$INDEXSTORE" "$SNAP"
        JOBS=$roundjobs
        for ln in $(seq 1 "$total"); do
          [ "$(job_label "$ln")" = emit-module ] && continue
          [ "$(job_arch "$ln")" = "$arch" ] || continue
          over_budget "$TOTAL_BUDGET_MIN" && return
          rm -rf "$INDEXSTORE"
          cp -Rp "$SNAP" "$INDEXSTORE"
          case "$idx" in
            nosymif) rm -rf "$INDEXSTORE/interfaces" ;;
            nounits) find "$INDEXSTORE" -mindepth 1 -maxdepth 1 ! -name interfaces -exec rm -rf {} + ;;
          esac
          if [ -n "$SESSION" ]; then touch "$SESSION"; fi
          run_job "$round" "$i" "$ln" "$idx"
        done
      done
      rm -rf "$SNAP"
    else
      for ln in $(seq 1 "$total"); do
        [ "$(job_label "$ln")" = emit-module ] && continue
        over_budget "$TOTAL_BUDGET_MIN" && return
        prepare_state "$mc" "$idx"
        run_job "$round" "$i" "$ln" "$idx"
      done
    fi
    echo "  $round #$i: $(awk -F'\t' -v r="$round" -v i="$i" '$2 == r && $3 == i { t++; if ($8 > 0) { f++; names = names " [" $5 ":" $6 "]" } else if ($7 != 0) o++ } END { printf "%d jobs, %d with the error, %d other failures%s", t, f, o, names }' "$RESULTS")"
  done
}

# ---------------------------------------------------------------- summary

summary() {
  echo "## $LABEL"
  echo
  echo '```'
  cat "$OUT_DIR/environment.txt"
  echo '```'
  echo
  echo "### Full clean builds (same command as the nightly job)"
  echo
  awk -F'\t' '
    $1 == "A" { k = $11; sub(/ ?symif=.*/, "", k); n++; if ($7 != 0) bad++; if ($8 > 0) { f++; g[k]++ } else if ($7 != 0) o[k]++ }
    END {
      printf "| builds | failed | failed with the Foundation conformance error |\n|---|---|---|\n| %d | %d | %d |\n\n", n, bad, f
      for (k in g) printf "- %d× error in `%s`\n", g[k], k
      for (k in o) printf "- %d× %s\n", o[k], k
    }' "$RESULTS"
  echo
  echo "### Replays of NitroModules' Swift frontend jobs"
  echo
  echo "| round | iterations | iterations with the error | jobs run | jobs with the error | other failures |"
  echo "|---|---|---|---|---|---|"
  awk -F'\t' '
    $1 == "B" {
      if (!($2 in seen)) { seen[$2] = 1; order[++k] = $2 }
      jobs[$2]++
      if (!(($2, $3) in it)) { it[$2, $3] = 1; iters[$2]++ }
      if ($8 > 0) { bad[$2]++; if (!(($2, $3) in fi)) { fi[$2, $3] = 1; baditers[$2]++ } }
      else if ($7 != 0) other[$2]++
    }
    END { for (i = 1; i <= k; i++) { r = order[i]; printf "| %s | %d | %d | %d | %d | %d |\n", r, iters[r], baditers[r], jobs[r], bad[r], other[r] } }' "$RESULTS"
  echo
  echo "Jobs that reported the error, per round:"
  echo
  awk -F'\t' '$1 == "B" && $8 > 0 { c[$2 "  " $5 ":" $6]++ } END { for (k in c) printf "- %d× %s\n", c[k], k }' "$RESULTS" | sort -k3
  echo
  echo "Other replay failures:"
  echo
  awk -F'\t' '$1 == "B" && $8 == 0 && $7 != 0 { n = $11; sub(/ ?symif=.*/, "", n); c[$2 "  " $5 ":" $6 "  " n]++ } END { for (k in c) printf "- %d× %s\n", c[k], k }' "$RESULTS" | sort -k3 | head -20
}

phase_a
if prepare_replay; then
  for spec in $ROUNDS; do
    IFS=: read -r mode mc idx iters j flavor <<< "$spec"
    run_round "$mode" "$mc" "$idx" "$iters" "$j" "$flavor"
  done
fi

summary > "$OUT_DIR/summary.md"
cat "$OUT_DIR/summary.md"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$OUT_DIR/summary.md" >> "$GITHUB_STEP_SUMMARY"; fi
rm -f "$DRIVER_SOURCE"
echo "finished in $(( ($(date +%s) - START) / 60 )) min"
[ "$(wc -l < "$RESULTS")" -gt 1 ]
