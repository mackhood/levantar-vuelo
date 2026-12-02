#!/bin/sh
# Cortes de red entre los pods de la app, sin el laboratorio. Dos fallas:
#
#   sh k8s/particion.sh aislar <pod o vuelo>
#       Deja un pod sin red con los demás pods de la app (también contingencia).
#       Con el id de un vuelo (por ejemplo AR1), aísla al pod de su líder.
#       Los otros eligen otro líder; el aislado no confirma nada (503).
#
#   sh k8s/particion.sh partir
#       Parte la región principal en dos mitades que no se ven entre sí, para
#       ver que un vuelo nuevo no se puede crear de los dos lados
#       (docs/tradeoffs.md, sección 22). Hace falta un número par de pods:
#       escalar antes a 4 (kubectl scale deployment/levantar-vuelo --replicas=4).
#
#   sh k8s/particion.sh estado     las reglas puestas y los pods
#   sh k8s/particion.sh curar      saca todos los cortes (los dos tipos)
#
# Corta con iptables en cada máquina de kind, solo el tráfico entre pods de la
# app: el DNS, Prometheus y kubectl port-forward siguen andando. Cada falla
# imprime los port-forward para pedirle cosas a cada lado (desde Postman, con
# las variables de la carpeta "Netsplit" de docs/postman).
set -e

CONTEXT=kind-levantar-vuelo-raft
TAG=levantar-vuelo-particion
K="kubectl --context $CONTEXT"
HTTP=${HTTP:-localhost:4180}

maquinas() { $K get nodes -o jsonpath='{range .items[?(@.metadata.labels.sitio)]}{.metadata.name}{"\n"}{end}'; }
# "nombre ip" de los pods corriendo con ese selector, ordenados por nombre
pods_de() { $K get pods -l "$1" --field-selector=status.phase=Running \
  -o jsonpath='{range .items[*]}{.metadata.name} {.status.podIP}{"\n"}{end}' | sort; }
pods() { pods_de app=levantar-vuelo; }
todos() { pods_de 'app in (levantar-vuelo,levantar-vuelo-contingencia)'; }

# Descarta todo lo que va y viene entre las IPs $1 y $2, en cada máquina
cortar() {
  for m in $(maquinas); do
    docker exec "$m" iptables -I FORWARD -s "$1" -d "$2" -j DROP -m comment --comment $TAG
    docker exec "$m" iptables -I FORWARD -s "$2" -d "$1" -j DROP -m comment --comment $TAG
  done
}

case "${1:-estado}" in
aislar)
  [ -n "$2" ] || { echo "Uso: sh k8s/particion.sh aislar <pod o vuelo>"; exit 1; }
  ip=$(pods | awk -v p="$2" '$1 == p {print $2}')
  if [ -z "$ip" ]; then
    # No es un pod: es un vuelo. Su líder sale de /flights/<id>/location
    lider=$(curl -s "$HTTP/flights/$2/location" | sed -n 's/.*"leader":"[^"@]*@\([0-9.]*\)".*/\1/p')
    [ -n "$lider" ] || { echo "No hay un pod \"$2\" ni un vuelo con líder con ese id"; exit 1; }
    ip=$lider
  fi
  pod=$(pods | awk -v ip="$ip" '$2 == ip {print $1}')
  [ -n "$pod" ] || { echo "El líder ($ip) no es un pod de la región principal"; exit 1; }
  otro=$(pods | awk -v p="$pod" '$1 != p {print $1; exit}')
  for y in $(todos | awk -v p="$pod" '$1 != p {print $2}'); do cortar "$ip" "$y"; done
  echo "Aislado: $pod ($ip)"
  echo "Erlang tarda unos segundos en darlo por caído. Para pedirle cosas a cada lado:"
  echo "  kubectl port-forward pod/$pod 4991:4000     # aislado_url"
  echo "  kubectl port-forward pod/$otro 4992:4000     # mayoria_url" ;;
partir)
  n=$(pods | wc -l)
  [ $((n % 2)) -eq 0 ] && [ "$n" -ge 4 ] || { echo "Hacen falta 4 o más pods (hay $n): kubectl scale deployment/levantar-vuelo --replicas=4"; exit 1; }
  a=$(pods | head -n $((n / 2)) | cut -d' ' -f2)
  b=$(pods | tail -n $((n / 2)) | cut -d' ' -f2)
  for x in $a; do for y in $b; do cortar "$x" "$y"; done; done
  echo "Lado A:"; pods | head -n $((n / 2)) | sed 's/^/  /'
  echo "Lado B:"; pods | tail -n $((n / 2)) | sed 's/^/  /'
  echo "Erlang tarda hasta un minuto en dar por caídos a los del otro lado. Para pedirle cosas a cada lado:"
  echo "  kubectl port-forward pod/$(pods | head -n 1 | cut -d' ' -f1) 4991:4000     # lado_a_url"
  echo "  kubectl port-forward pod/$(pods | tail -n 1 | cut -d' ' -f1) 4992:4000     # lado_b_url" ;;
estado)
  for m in $(maquinas); do
    c=$(docker exec "$m" iptables -S FORWARD | grep -c $TAG || true)
    echo "$m: $c reglas de partición"
  done
  todos ;;
curar)
  for m in $(maquinas); do
    docker exec "$m" sh -c "iptables -S FORWARD | grep $TAG | sed 's/^-A/-D/' | while read r; do eval iptables \$r; done"
  done
  echo "Curado." ;;
*)
  echo "Uso: sh k8s/particion.sh aislar <pod o vuelo>|partir|estado|curar"; exit 1 ;;
esac
