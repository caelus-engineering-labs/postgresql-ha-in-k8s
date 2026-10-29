#!/usr/bin/env bash
# PostgreSQL high availability on Kubernetes, in one command.
#
#   ./demo.sh          install the operator, build a 3-instance cluster, write to
#                      it nonstop, kill the primary and watch the failover
#   ./demo.sh down     remove the cluster and the operator
#
# Needs kubectl and a running cluster with a default StorageClass: Docker
# Desktop with Kubernetes turned on, minikube, OrbStack, kind. On Windows, run
# it from Git Bash.
set -euo pipefail
cd "$(dirname "$0")"

# Git Bash would otherwise rewrite /tmp/stop into C:/Program Files/Git/tmp/stop
# before kubectl ever sees it.
export MSYS_NO_PATHCONV=1

ns=pg-ha
operator=https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.1/cnpg-1.30.1.yaml

say() { printf '\n== %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null || die "kubectl not found. Docker Desktop installs it; reopen Git Bash after installing."

# Use Docker Desktop's cluster whenever it exists, even if kubectl currently
# points elsewhere (an AKS cluster left over from another lab, say).
# KUBE_CONTEXT=<name> ./demo.sh picks another one.
context=${KUBE_CONTEXT:-}
if [[ -z $context ]] && kubectl config get-contexts docker-desktop >/dev/null 2>&1; then
  context=docker-desktop
fi
[[ -n $context ]] && kc="kubectl --context $context" || kc=kubectl
kubectl() { command kubectl ${context:+--context "$context"} "$@"; }

# Anything read back from kubectl goes through here: Windows tools may end
# lines with \r, which would quietly break every comparison below.
get() { kubectl -n "$ns" "$@" | tr -d '\r'; }
primary() { get get cluster pg -o jsonpath='{.status.currentPrimary}'; }
phase() { get get cluster pg -o jsonpath='{.status.phase}'; }
sql() { kubectl -n "$ns" exec -i "$1" -c postgres -- psql -d app -X "${@:2}"; }
pods() { kubectl -n "$ns" get pods -l cnpg.io/cluster=pg -L cnpg.io/instanceRole -o wide | cut -c1-120; }

kubectl get nodes --request-timeout=10s >/dev/null 2>&1 ||
  die "no Kubernetes cluster answers. In Docker Desktop: Settings > Kubernetes > Enable Kubernetes, wait for the green light, then try again."

case ${1:-up} in
  down)
    say "Removing the $ns namespace and the CloudNativePG operator"
    kubectl delete namespace "$ns" --ignore-not-found --wait=true
    kubectl delete -f "$operator" --ignore-not-found >/dev/null
    exit
    ;;
  up) ;;
  *) die "usage: $0 [up|down]" ;;
esac

say "Using cluster ${context:-$(kubectl config current-context)}"
if kubectl get namespace "$ns" >/dev/null 2>&1; then
  echo "Removing the previous run first, so this one starts clean"
  kubectl delete namespace "$ns" --wait=true
fi

say "1. Installing the CloudNativePG operator (official release manifest)"
kubectl apply --server-side --force-conflicts -f "$operator" >/dev/null
kubectl -n cnpg-system rollout status deployment/cnpg-controller-manager --timeout=300s

say "2. Asking for a 3-instance PostgreSQL cluster (cluster.yaml)"
# The operator's admission webhook needs a few seconds after the rollout
# before it accepts anything.
for try in $(seq 1 30); do
  kubectl apply -f cluster.yaml 2>/dev/null && break
  [[ $try == 30 ]] && die "the operator never accepted cluster.yaml: kubectl apply -f cluster.yaml"
  sleep 2
done
echo "Waiting for all three instances (the first run downloads the images; give it a few minutes)"
kubectl -n "$ns" wait cluster/pg --for=condition=Ready --timeout=600s >/dev/null ||
  die "the cluster did not come up. See what is stuck: $kc -n $ns get pods"
pods
echo
kubectl -n "$ns" get services
echo
echo "One primary, two replicas. Clients only ever use the pg-rw service; the operator points it at whoever is primary."

say "3. Starting a client that writes through pg-rw twice a second (writer.yaml)"
kubectl apply -f writer.yaml
kubectl -n "$ns" wait pod/writer --for=condition=Ready --timeout=180s >/dev/null
sleep 5
kubectl -n "$ns" logs writer | tail -n 5

say "4. Replication: every row the primary takes is streamed to both replicas"
old=$(primary)
sql "$old" -c "SELECT application_name AS replica, state, sync_state, replay_lag FROM pg_stat_replication"
for p in $(get get pods -l cnpg.io/cluster=pg -o jsonpath='{.items[*].metadata.name}'); do
  printf '  %-6s %s\n' "$p" "$(sql "$p" -Atc "SELECT CASE WHEN pg_is_in_recovery() THEN 'replica' ELSE 'primary' END || ', ' || count(*) || ' rows' FROM ticks" | tr -d '\r')"
done
replica=$(get get pods -l cnpg.io/cluster=pg,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
echo
echo "Replicas are read-only. Trying to write on $replica directly:"
sql "$replica" -c "INSERT INTO ticks DEFAULT VALUES" 2>&1 | sed 's/^/  /' || true

# Pod IPs, so the writer's log can say which pod answered. Collected now and
# again after the failover, because the killed pod comes back with a new IP.
ipmap=""
learn_ips() {
  local ip name
  while read -r ip name; do
    [[ -n $ip ]] && ipmap+="s/primary=$ip\$/primary=$name/;"
  done < <(get get pods -l cnpg.io/cluster=pg -o jsonpath='{range .items[*]}{.status.podIP}{" "}{.metadata.name}{"\n"}{end}')
}
learn_ips

say "5. Killing the primary, $old"
kubectl -n "$ns" delete pod "$old" --grace-period=1 --wait=false
start=$SECONDS
last=""
while :; do
  now="primary: $(primary)   status: $(phase)"
  if [[ $now != "$last" ]]; then
    printf '  +%3ss  %s\n' $((SECONDS - start)) "$now"
    last=$now
  fi
  [[ $(primary) != "$old" && $(phase) == "Cluster in healthy state" ]] && break
  (( SECONDS - start > 300 )) && die "no recovery after 5 minutes. Look at: $kc -n $ns get cluster pg"
  sleep 1
done
new=$(primary)
learn_ips
echo
pods
echo
echo "$new was promoted. $old came back on its own and now follows $new as a replica."

say "6. What the client saw (only ever connected to pg-rw)"
kubectl -n "$ns" exec writer -- touch /tmp/stop
kubectl -n "$ns" wait pod/writer --for=jsonpath='{.status.phase}'=Succeeded --timeout=30s >/dev/null
# Keep only the reason from psql's errors: the address is always pg-rw's.
log=$(get logs writer | sed -e "$ipmap" -e 's/psql: error: connection to server at .* failed: //')
# The outage, with a few lines of context either side. A long run of
# failures is cut to its first and last three.
echo "$log" | awk '
  { line[NR] = $0 }
  / FAIL / { if (!first) first = NR; last = NR }
  END {
    if (!first) { for (i = NR - 5; i <= NR; i++) if (i > 0) print "  " line[i]; exit }
    for (i = first - 3; i <= last + 3; i++) {
      if (i < 1 || i > NR) continue
      if (last - first > 6 && i == first + 3) {
        printf "  ... %d more failed attempts ...\n", last - first - 5
        i = last - 3
        continue
      }
      print "  " line[i]
    }
  }'
fails=$(echo "$log" | grep -c ' FAIL ' || true)
echo
echo "$fails write attempts failed while there was no primary; the client recovered without any change on its side."

say "7. Did the cluster keep every write it acknowledged?"
ids=$(echo "$log" | sed -n 's/.* OK   id=\([0-9]*\) .*/\1/p' | paste -sd, -)
acked=$(echo "$ids" | tr ',' '\n' | grep -c . || true)
found=$(echo "SELECT count(*) FROM ticks WHERE id IN ($ids)" | sql "$new" -At | tr -d '\r')
echo "  acknowledged by the old or new primary: $acked"
echo "  still in the table on $new:             $found"
if [[ $found == "$acked" ]]; then
  echo "  Nothing lost."
else
  echo "  $((acked - found)) lost: replication here is asynchronous, so a crash can drop the last few"
  echo "  commits before they reached a replica. See the README for synchronous replication."
fi

cat <<EOF

  Done. Everything is still running, so poke around:

    $kc -n $ns get pods -L cnpg.io/instanceRole
    $kc -n $ns exec -it $new -c postgres -- psql -d app
    $kc -n $ns delete pod $new          (kill the primary again)

  Run it all again:  ./demo.sh
  Remove it all:     ./demo.sh down
EOF
