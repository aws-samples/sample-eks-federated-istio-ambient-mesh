# Day-2: status, failover drill, probe.
# shellcheck shell=bash disable=SC2034,SC2153

KC_TIMEOUT="--request-timeout=10s"

# JSON status of one side. Every field degrades to null/0 instead of failing,
# so `status` also works on a half-built lab.
status_one() {
  side_vars "$1"
  local nodes ready ep istiod remote ew catalog host code ms rotated work gwapi
  nodes=$(kubectl --context "$CTX" $KC_TIMEOUT get nodes -o json 2>/dev/null || echo '{"items":[]}')
  ready=$(jq '[.items[] | select(any(.status.conditions[]; .type=="Ready" and .status=="True"))] | length' <<<"$nodes")
  ep=$(aws eks describe-cluster --name "$NAME" --region "$REGION" \
        --query 'cluster.{status:status,version:version,public:resourcesVpcConfig.endpointPublicAccess,private:resourcesVpcConfig.endpointPrivateAccess,cidrs:resourcesVpcConfig.publicAccessCidrs,logs:logging.clusterLogging[?enabled].types|[]}' \
        --output json 2>/dev/null || echo null)
  istiod=$(kubectl --context "$CTX" $KC_TIMEOUT -n istio-system get deploy istiod \
        -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || true)
  remote=$( { [[ -x "$ISTIOCTL" ]] && "$ISTIOCTL" --context "$CTX" remote-clusters 2>/dev/null; } |
        awk -v self="$NAME" 'NR>1 && $1!=self {print $1" "$(NF-2)}' | head -1 || true)
  ew=$(kubectl --context "$CTX" $KC_TIMEOUT -n istio-system get gateway istio-eastwestgateway \
        -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || true)
  catalog=$(kubectl --context "$CTX" $KC_TIMEOUT -n demo get deploy catalog \
        -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || true)
  rotated=$(kubectl --context "$CTX" $KC_TIMEOUT -n istio-system get secret "istio-remote-secret-$PEER_NAME" \
        -o jsonpath='{.metadata.annotations.fedmesh/rotated-at}' 2>/dev/null || true)
  # Every workload of the stack in one call: name -> {ready, desired, image}.
  work=$(kubectl --context "$CTX" $KC_TIMEOUT get deploy,daemonset,statefulset -n istio-system -o json 2>/dev/null |
    jq -c '[.items[] | {key:.metadata.name, value:{ready:(.status.readyReplicas // .status.numberReady // 0),
            desired:(.spec.replicas // .status.desiredNumberScheduled // 0), images:[.spec.template.spec.containers[].image]}}]
           | from_entries' 2>/dev/null || echo '{}')
  local demo; demo=$(kubectl --context "$CTX" $KC_TIMEOUT get deploy,statefulset -n demo -o json 2>/dev/null |
    jq -c '[.items[] | {name:.metadata.name, ready:(.status.readyReplicas // 0), desired:(.spec.replicas // 0)}]' 2>/dev/null || echo '[]')
  gwapi=$(kubectl --context "$CTX" $KC_TIMEOUT get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version} {.metadata.annotations.gateway\.networking\.k8s\.io/channel}' 2>/dev/null || true)
  host=$(ingress_host "$CTX" || true)
  code="" ms=""
  if [[ -n "$host" ]]; then
    read -r code ms < <(curl -s -o /dev/null -m 8 -w '%{http_code} %{time_total}\n' "http://$host/" || echo "000 0")
    ms=$(awk -v t="$ms" 'BEGIN{printf "%d", t*1000}')
  fi
  jq -n --arg side "$1" --arg name "$NAME" --arg region "$REGION" --arg ctx "$CTX" \
    --argjson nodes_ready "${ready:-0}" --argjson nodes_total "$(jq '.items|length' <<<"$nodes")" \
    --argjson eks "$ep" --arg istiod "$istiod" --arg remote "$remote" --arg ew "$ew" \
    --arg catalog "$catalog" --arg rotated "$rotated" --arg host "$host" --arg code "$code" --arg ms "$ms" \
    --argjson work "$work" --argjson demo "$demo" --arg gwapi "$gwapi" \
    '{side:$side, name:$name, region:$region, context:$ctx,
      nodes:{ready:$nodes_ready, total:$nodes_total}, eks:$eks,
      istiod:($istiod|select(.!="") // null),
      peer:(if $remote=="" then null else {name:($remote|split(" ")[0]), status:($remote|split(" ")[1])} end),
      eastwest_programmed:($ew=="True"),
      catalog:($catalog|select(.!="") // null),
      rotated_at:($rotated|select(.!="") // null),
      ingress:(if $host=="" then null else {url:("http://"+$host), http:($code|tonumber? // 0), ms:($ms|tonumber? // null)} end),
      stack:{
        istio_version:(($work.istiod.images[0] // "") | split(":") | .[1] // "" | sub("-distroless$"; "") | select(.!="") // null),
        istiod:$work.istiod, ztunnel:$work.ztunnel, eastwest:$work["istio-eastwestgateway"],
        kiali:$work.kiali, prometheus:$work.prometheus,
        waypoint:([$demo[] | select(.name=="demo-waypoint")][0] // null),
        app:{ready:([$demo[] | select(.name!="demo-waypoint") | select(.ready>=.desired and .desired>0)] | length),
             total:([$demo[] | select(.name!="demo-waypoint")] | length)},
        gateway_api:(if $gwapi=="" or $gwapi==" " then null else {version:($gwapi|split(" ")[0]), channel:($gwapi|split(" ")[1])} end)}}'
}

cmd_status() {
  local json=0
  [[ "${1:-}" == "--json" ]] && json=1
  require_tools aws kubectl jq curl
  local a b ta tb pa pb
  ensure_istio >/dev/null 2>&1 || true
  # Both sides in parallel, through temp files.
  ta=$(mktemp); tb=$(mktemp)
  status_one A >"$ta" & pa=$!
  status_one B >"$tb" & pb=$!
  wait "$pa"; wait "$pb"
  a=$(cat "$ta"); b=$(cat "$tb"); rm -f "$ta" "$tb"
  if ((json)); then
    jq -n --argjson a "$a" --argjson b "$b" '{generated_at:(now|todate), clusters:[$a,$b]}'
    return
  fi
  local s
  for s in "$a" "$b"; do
    jq -r --arg g "$C_OK" --arg r "$C_ERR" --arg o "$C_OFF" '
      def mark(c): if c then "\($g)●\($o)" else "\($r)●\($o)" end;
      "\n\(.name)  (\(.region), context \(.context))",
      "  \(mark(.eks.status=="ACTIVE")) EKS        \(.eks.status // "absent") \(.eks.version // "")",
      "  \(mark(.nodes.total>0 and .nodes.ready==.nodes.total)) nodes      \(.nodes.ready)/\(.nodes.total) Ready",
      "  \(mark(.eks.private==true and (.eks.cidrs|index("0.0.0.0/0")|not))) API        private=\(.eks.private) public=\((.eks.cidrs // [])|join(","))",
      "  \(mark(.istiod!=null and (.istiod|split("/")|.[0]==.[1]))) istiod     \(.istiod // "absent")",
      "  \(mark(.peer.status=="synced")) peer       \(.peer.name // "-") \(.peer.status // "not federated")",
      "  \(mark(.eastwest_programmed)) east-west  \(if .eastwest_programmed then "programmed" else "absent" end)",
      "  \(mark(.rotated_at!=null)) rotation   \(.rotated_at // "never")",
      "  \(mark(.catalog!=null and (.catalog|split("/")|.[0]==.[1]) and .catalog!="0/0" )) catalog    \(.catalog // "absent")",
      "  \(mark(.ingress.http==200)) storefront \(.ingress.url // "pending") \(if .ingress then "HTTP \(.ingress.http) \(.ingress.ms) ms" else "" end)"
    ' <<<"$s"
  done
}

# In-cluster probe: the `ui` pod calls the global `catalog` Service, which is
# exactly the hop that fails over. One machine-readable line per request:
#   FM probe t=<epoch_ms> phase=<phase> code=<http> ms=<ms>
# The current phase is read from a file so one exec session spans the drill.
PROBE_PHASE_FILE="$LOG_DIR/.probe-phase"
probe_start() {
  echo "${1:-steady}" >"$PROBE_PHASE_FILE"
  kubectl --context "$CL_A_CTX" -n demo exec deploy/ui -c ui -- sh -c \
    'while :; do curl -s -o /dev/null -m 3 -w "%{http_code} %{time_total}\n" http://'"$GLOBAL_SVC"'/health; sleep 0.5; done' 2>/dev/null |
  while read -r code t; do
    printf 'FM probe t=%s phase=%s code=%s ms=%s\n' "$(($(date +%s) * 1000))" "$(cat "$PROBE_PHASE_FILE")" "$code" \
      "$(awk -v t="$t" 'BEGIN{printf "%d", t*1000}')"
  done &
  PROBE_PID=$!
}
probe_phase() { echo "$1" >"$PROBE_PHASE_FILE"; echo "FM event phase=$1"; }
probe_stop() {
  [[ -n "${PROBE_PID:-}" ]] || return 0
  pkill -P "$PROBE_PID" 2>/dev/null || true
  kill "$PROBE_PID" 2>/dev/null || true
  wait "$PROBE_PID" 2>/dev/null || true
  PROBE_PID=""
}

restore_catalog() {
  kubectl --context "$CL_A_CTX" -n demo scale deploy/catalog --replicas=1 >/dev/null 2>&1 || true
}

# Drain the primary Region's catalog while probing it from `ui`, then restore.
cmd_failover() {
  local secs=60 log_file
  [[ "${1:-}" == "--seconds" ]] && secs="${2:?--seconds needs a value}"
  require_contexts
  log_file="$LOG_DIR/failover-$(date -u +%Y%m%dT%H%M%SZ).log"
  log "failover drill on $CL_A_NAME: ui -> $GLOBAL_SVC, drain ${secs}s (log: ${log_file#"$HERE"/})"
  trap 'probe_stop; restore_catalog; trap - INT TERM; exit 130' INT TERM
  {
    probe_start baseline; echo "FM event phase=baseline"
    sleep 15
    probe_phase drain
    log "scale $GLOBAL_SVC to 0 in $CL_A_CTX: calls must cross to $CL_B_REGION" >&2
    kubectl --context "$CL_A_CTX" -n demo scale "deploy/$GLOBAL_SVC" --replicas=0 >&2
    sleep "$secs"
    probe_phase restore
    log "scale $GLOBAL_SVC back to 1 in $CL_A_CTX" >&2
    restore_catalog
    kubectl --context "$CL_A_CTX" -n demo rollout status "deploy/$GLOBAL_SVC" --timeout=180s >&2 ||
      warn "$GLOBAL_SVC rollout in $CL_A_CTX did not finish in time"
    sleep 15
    probe_stop
    echo "FM event phase=done"
  } | tee "$log_file"
  trap - INT TERM
  # A response under LOCAL_MS came from the local Region (cross-Region RTT is ~120 ms).
  awk -v lm="${LOCAL_MS:-40}" '/^FM probe/{split($4,p,"=");split($5,c,"=");split($6,m,"=");k=p[2];n[k]++;s[k]+=m[2]
         if(c[2]!="200")f[k]++; else if(m[2]+0<lm)l[k]++}
       END{for(k in n) printf "FM summary phase=%s requests=%d failed=%d local_pct=%d avg_ms=%d\n",k,n[k],f[k]+0,100*(l[k]+0)/n[k],s[k]/n[k]}' "$log_file" |
    sort | tee -a "$log_file"
  ok "failover drill finished; local $GLOBAL_SVC restored"
}

cmd_probe() {
  local secs="${1:-30}"
  require_contexts
  probe_start steady
  sleep "$secs"
  probe_stop
}
