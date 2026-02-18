#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  pbs_node_status.sh [--online|--offline] [--summary] [--by class|queue|pbsqueue|type] [node ...]

Description:
  Summarise PBS node status and resources from `pbsnodes -v` / `pbsnodes -av`.

  Modes:
    (default) Per-node listing
    --summary  Aggregate counts of ONLINE/OFFLINE and INUSE/IDLE nodes by a grouping key

Options:
  --online     Show only nodes considered ONLINE
  --offline    Show only nodes considered OFFLINE
  --summary    Print counts instead of per-node rows
  --by         Grouping key for --summary (default: class)
               class   = SUBMIT queue(s) (from TYPE mapping) if known, else TYPE
               queue   = SUBMIT queue(s) inferred from TYPE using the mapping below
               pbsqueue= PBS node attribute "queue" (rarely present on this system)
               type    = derived from node name (e.g. cpu-clx, gpu-v100, gpu-h200)
  -h, --help   Show this help

Notes:
  - STATUS is derived from PBS state. If state contains offline/down/unknown, STATUS=OFFLINE.
  - TYPE is derived from the node name (fallback to topology if needed).
  - INUSE/IDLE are computed from assigned resources:
      INUSE = resources_assigned.ncpus > 0 OR resources_assigned.ngpus > 0 (ONLINE nodes only)
      IDLE  = neither (ONLINE nodes only)
USAGE
}

filter="all"       # all|online|offline
mode="list"        # list|summary
group_by="class"   # class|queue|pbsqueue|type

while [[ $# -gt 0 ]]; do
  case "$1" in
    --online)  filter="online"; shift ;;
    --offline) filter="offline"; shift ;;
    --summary) mode="summary"; shift ;;
    --by)
      [[ $# -ge 2 ]] || { echo "--by requires an argument" >&2; exit 2; }
      group_by="$2"; shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

case "$group_by" in
  class|queue|pbsqueue|type) ;;
  *)
    echo "Invalid --by value: $group_by (expected class|queue|pbsqueue|type)" >&2
    exit 2
    ;;
esac

if ! command -v pbsnodes >/dev/null 2>&1; then
  echo "pbsnodes not found in PATH" >&2
  exit 127
fi

# Build the pbsnodes command.
# - With args: query only those nodes.
# - Without args: query all nodes.
if [[ $# -gt 0 ]]; then
  pbs_cmd=(pbsnodes -v "$@")
else
  pbs_cmd=(pbsnodes -av)
fi

if [[ "$mode" == "summary" ]]; then
  case "$group_by" in
    class)    group_label="QUEUE_TYPE" ;;
    queue)    group_label="SUBMIT_QUEUE" ;;
    pbsqueue) group_label="PBS_QUEUE" ;;
    type)     group_label="TYPE" ;;
  esac
fi

run_awk() {
  # Always emit TSV; formatting/sorting handled outside.
  awk -v filter="$filter" -v mode="$mode" -v group_by="$group_by" -v group_label="${group_label:-}" '
    # TYPE -> SUBMIT QUEUE(S) mapping
    # (queue names are what you submit to; a value like normal/express means the same nodes support both)
    function init_submitq() {
      submitq["cpu-clx"]     = "normal/express"
      submitq["hmem-clx"]    = "hugemem"
      submitq["mmem-clx"]    = "megamem"
      submitq["dm"]          = "copyq"
      submitq["copyq"]       = "copyq"
      submitq["gpu-v100"]    = "gpuvolta"

      submitq["cpu-bdw"]     = "normalbw/expressbw"
      submitq["hmem-bdw"]    = "hugemembw"
      submitq["mmem-bdw"]    = "megamembw"

      submitq["cpu-skl"]     = "normalsl"
      submitq["cpu-spr"]     = "normalsr/expresssr"

      submitq["dgx-a100"]    = "dgxa100"
      submitq["dgxa100"]     = "dgxa100"

      submitq["gpu-h200"]    = "gpuhopper"

      submitq["biodev-skl"]  = "biodev"
      submitq["gpu-rsaa"]    = "gpursaa"
      submitq["analysis"]    = "analysis"

      # Leave unknown/special types unmapped; they will fall back to TYPE.
    }

    function submitq_for_type(t) {
      return (t in submitq ? submitq[t] : "")
    }

    function derive_type(n,   a, c) {
      c = split(n, a, "-")
      if (c >= 4) return a[2] "-" a[3]
      if (c == 3) {
        if (a[3] ~ /^[0-9]+$/) return a[2]
        return a[2] "-" a[3]
      }
      if (c == 2) return a[2]
      return "NA"
    }

    function status_from_state(st) {
      return (st ~ /(offline|down|unknown)/ ? "OFFLINE" : "ONLINE")
    }

    function want_status(status) {
      if (filter == "online"  && status != "ONLINE")  return 0
      if (filter == "offline" && status != "OFFLINE") return 0
      return 1
    }

    function group_key(   sq) {
      if (group_by == "type") return (type != "" ? type : "NA")

      if (group_by == "pbsqueue") return (queue != "" ? queue : "NA")

      sq = submitq_for_type(type)
      if (group_by == "queue") return (sq != "" ? sq : "NA")

      # class
      if (sq != "") return sq
      if (type != "") return type
      return "NA"
    }

    function flush(   st, status, k, ncpu_t, ncpu_u, ncpu_f, ngpu_t, ngpu_u, ngpu_f, q, ty, m, jf) {
      if (node == "") return

      st = (state != "" ? state : "NA")
      status = status_from_state(st)
      if (!want_status(status)) return

      if (mode == "summary") {
        k = group_key()
        total[k]++
        if (status == "ONLINE") {
          online[k]++
          ncpu_u = (ncpus_used != "" ? ncpus_used : 0) + 0
          ngpu_u = (ngpus_used != "" ? ngpus_used : 0) + 0
          if (ncpu_u > 0 || ngpu_u > 0) inuse[k]++
          else idle[k]++
        } else {
          offline[k]++
        }
        return
      }

      # mode == list
      ncpu_t = (ncpus_total != "" ? ncpus_total : "NA")
      ncpu_u = (ncpus_used  != "" ? ncpus_used  : 0)
      ncpu_f = (ncpu_t == "NA" ? "NA" : (ncpu_t - ncpu_u))

      ngpu_t = (ngpus_total != "" ? ngpus_total : 0)
      ngpu_u = (ngpus_used  != "" ? ngpus_used  : 0)
      ngpu_f = (ngpu_t - ngpu_u)

      q  = (queue != "" ? queue : "NA")
      ty = (type  != "" ? type  : "NA")
      m  = (mem   != "" ? mem   : "NA")
      jf = (jobfs != "" ? jobfs : "NA")

      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", node, status, st, ty, ncpu_t, ncpu_u, ncpu_f, ngpu_t, ngpu_u, ngpu_f, m, jf, q
    }

    BEGIN {
      init_submitq()
      if (mode == "summary") {
        print group_label "\tONLINE\tOFFLINE\tINUSE\tIDLE\tTOTAL"
      } else {
        print "NODE\tSTATUS\tSTATE\tTYPE\tNCPUS_TOT\tNCPUS_USED\tNCPUS_FREE\tNGPUS_TOT\tNGPUS_USED\tNGPUS_FREE\tMEM\tJOBFS\tQUEUE"
      }
    }

    /^[^ \t]/ {
      flush()
      node = $1
      state = ""; queue = "";
      # TYPE: derive from node name first; topology is only a fallback.
      type = derive_type(node)
      topo_tail = ""

      ncpus_total = ""; ncpus_used = "";
      ngpus_total = ""; ngpus_used = "";
      mem = ""; jobfs = "";
      next
    }

    $1 == "state" && $2 == "=" { state = $3; next }
    $1 == "queue" && $2 == "=" { queue = $3; next }

    $1 == "resources_available.ncpus" && $2 == "=" { ncpus_total = $3; next }
    $1 == "resources_assigned.ncpus"  && $2 == "=" { ncpus_used  = $3; next }

    $1 == "resources_available.ngpus" && $2 == "=" { ngpus_total = $3; next }
    $1 == "resources_assigned.ngpus"  && $2 == "=" { ngpus_used  = $3; next }

    # Fallbacks for sites that expose accelerators under naccelerators instead of ngpus.
    $1 == "resources_available.naccelerators" && $2 == "=" && ngpus_total == "" { ngpus_total = $3; next }
    $1 == "resources_assigned.naccelerators"  && $2 == "=" && ngpus_used  == "" { ngpus_used  = $3; next }

    $1 == "resources_available.mem"   && $2 == "=" { mem   = $3; next }
    $1 == "resources_available.jobfs" && $2 == "=" { jobfs = $3; next }

    $1 == "resources_available.topology" && $2 == "=" {
      topo = $3
      n = split(topo, a, ",")
      topo_tail = a[n]
      # Only use topology tail if node-derived type was NA/empty.
      if (type == "" || type == "NA") type = topo_tail
      next
    }

    END {
      flush()
      if (mode == "summary") {
        for (k in total) {
          printf "%s\t%d\t%d\t%d\t%d\t%d\n", k, online[k] + 0, offline[k] + 0, inuse[k] + 0, idle[k] + 0, total[k] + 0
        }
      }
    }
  '
}

if command -v column >/dev/null 2>&1; then
  if [[ "$mode" == "summary" ]]; then
    "${pbs_cmd[@]}" | run_awk | {
      IFS= read -r header || exit 0
      printf "%s\n" "$header"
      LC_ALL=C sort -t $'\t' -k6,6nr -k1,1
    } | column -t -s $'\t'
  else
    "${pbs_cmd[@]}" | run_awk | column -t -s $'\t'
  fi
else
  if [[ "$mode" == "summary" ]]; then
    "${pbs_cmd[@]}" | run_awk | {
      IFS= read -r header || exit 0
      printf "%s\n" "$header"
      LC_ALL=C sort -t $'\t' -k6,6nr -k1,1
    }
  else
    "${pbs_cmd[@]}" | run_awk
  fi
fi
