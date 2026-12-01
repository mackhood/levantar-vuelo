#!/bin/sh
# Parte la región principal en dos mitades que no se ven entre sí, para ver
# que un vuelo nuevo no se puede crear de los dos lados (docs/tradeoffs.md,
# sección 22). Hace falta un número par de pods: escalar antes a 4.
#
#   kubectl scale deployment/levantar-vuelo --replicas=4
#   sh k8s/particion.sh partir     corta: mitad A contra mitad B (los pods, por nombre)
#   sh k8s/particion.sh estado     qué pods quedaron de cada lado
#   sh k8s/particion.sh curar      saca el corte
#
# Corta con iptables en cada máquina de kind, solo el tráfico entre pods de
# lados distintos: el DNS, Prometheus y kubectl port-forward siguen andando.
# Para pedirle algo a un lado: kubectl port-forward pod/<pod> 4991:4000
set -e

CONTEXT=kind-levantar-vuelo-raft
TAG=levantar-vuelo-particion
K="kubectl --context $CONTEXT"

maquinas() { $K get nodes -o jsonpath='{range .items[?(@.metadata.labels.sitio)]}{.metadata.name}{"\n"}{end}'; }
pods() { $K get pods -l app=levantar-vuelo --field-selector=status.phase=Running \
  -o jsonpath='{range .items[*]}{.metadata.name} {.status.podIP}{"\n"}{end}' | sort; }

case "${1:-estado}" in
partir)
  n=$(pods | wc -l)
  [ $((n % 2)) -eq 0 ] && [ "$n" -ge 4 ] || { echo "Hacen falta 4 o más pods (hay $n): kubectl scale deployment/levantar-vuelo --replicas=4"; exit 1; }
  a=$(pods | head -n $((n / 2)) | cut -d' ' -f2)
  b=$(pods | tail -n $((n / 2)) | cut -d' ' -f2)
  for m in $(maquinas); do
    for x in $a; do for y in $b; do
      docker exec "$m" iptables -I FORWARD -s "$x" -d "$y" -j DROP -m comment --comment $TAG
      docker exec "$m" iptables -I FORWARD -s "$y" -d "$x" -j DROP -m comment --comment $TAG
    done; done
  done
  echo "Lado A:"; pods | head -n $((n / 2)) | sed 's/^/  /'
  echo "Lado B:"; pods | tail -n $((n / 2)) | sed 's/^/  /'
  echo "Erlang tarda hasta un minuto en dar por caídos a los del otro lado." ;;
estado)
  for m in $(maquinas); do
    c=$(docker exec "$m" iptables -S FORWARD | grep -c $TAG || true)
    echo "$m: $c reglas de partición"
  done
  pods ;;
curar)
  for m in $(maquinas); do
    docker exec "$m" sh -c "iptables -S FORWARD | grep $TAG | sed 's/^-A/-D/' | while read r; do eval iptables \$r; done"
  done
  echo "Curado." ;;
*)
  echo "Uso: sh k8s/particion.sh partir|estado|curar"; exit 1 ;;
esac
