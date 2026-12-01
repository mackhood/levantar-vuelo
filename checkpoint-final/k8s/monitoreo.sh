#!/bin/sh
# Prometheus y Grafana en el cluster de kind. k8s/up.sh lo corre al final
# (salvo con MONITOREO=0); también se puede correr solo.
#
#   sh k8s/monitoreo.sh        aplica o actualiza (después de tocar monitoreo/)
#   sh k8s/monitoreo.sh off    los saca (libera ~300 MB)
#
# Grafana: http://localhost:3000   Prometheus: http://localhost:9090
#
# Esos puertos los publica kind (k8s/kind.yaml). Un cluster creado con una
# versión anterior de kind.yaml no los tiene: el script avisa y hay que usar
# kubectl port-forward (o recrear el cluster con down.sh y up.sh).
set -e

CONTEXT=kind-levantar-vuelo-raft
K="kubectl --context $CONTEXT"

paso() { printf '\n==> %s\n' "$1"; }

# Un ConfigMap a partir de archivos: create --dry-run arma el YAML y apply lo
# crea o lo actualiza. Así el tablero y la config viven en un solo lugar
# (monitoreo/), que comparten compose y Kubernetes.
configmap() {
  name=$1; shift
  $K create configmap "$name" "$@" --dry-run=client -o yaml | $K apply -f -
}

if [ "${1:-on}" = "off" ]; then
  $K delete -f k8s/monitoreo/ --ignore-not-found
  $K delete configmap prometheus-config grafana-datasources grafana-dashboards-provider grafana-dashboards --ignore-not-found
  exit 0
fi

paso "Monitoreo 1/3: configuración (ConfigMaps)"
configmap prometheus-config --from-file=prometheus.yml=monitoreo/prometheus-k8s.yml \
  --from-file=monitoreo/alertas.yml
configmap grafana-datasources --from-file=monitoreo/grafana/provisioning/datasources/prometheus.yml
configmap grafana-dashboards-provider --from-file=monitoreo/grafana/provisioning/dashboards/levantar-vuelo.yml
configmap grafana-dashboards --from-file=monitoreo/grafana/dashboards/levantar-vuelo.json

paso "Monitoreo 2/3: Prometheus y Grafana (kubectl apply)"
existia=$($K get deployment prometheus -o name 2>/dev/null || true)
$K apply -f k8s/monitoreo/
# Un ConfigMap nuevo no reinicia el pod: si ya estaban, se reinician para que
# lean la configuración actual
[ -n "$existia" ] && $K rollout restart deployment/prometheus deployment/grafana

paso "Monitoreo 3/3: esperar (la primera vez cada máquina baja las imágenes)"
$K rollout status deployment/prometheus --timeout=5m
$K rollout status deployment/grafana --timeout=5m

# Grafana no tiene sonda de listo: el rollout termina antes de que atienda.
# Se le da hasta 30 s antes de decidir si el puerto está publicado.
i=0
until curl -sf -o /dev/null localhost:3000/api/health || [ $i -ge 30 ]; do
  i=$((i + 1)); sleep 1
done

echo
if curl -sf -o /dev/null localhost:3000/api/health; then
  echo "Grafana:    http://localhost:3000  (tablero Levantar Vuelo)"
  echo "Prometheus: http://localhost:9090  (Status > Targets: un target por pod; Alerts: las reglas)"
else
  echo "Este cluster no publica los puertos 3000 y 9090 (se creó con un kind.yaml anterior)."
  echo "En otra terminal:"
  echo "  kubectl --context $CONTEXT port-forward svc/grafana 3000:3000"
  echo "  kubectl --context $CONTEXT port-forward svc/prometheus 9090:9090"
fi
