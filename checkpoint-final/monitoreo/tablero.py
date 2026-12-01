"""Genera el tablero de Grafana (grafana/dashboards/levantar-vuelo.json).

El JSON de un tablero es largo y repetitivo; acá cada panel es una línea con
su consulta PromQL. Después de cambiar algo:

    python3 monitoreo/tablero.py

Grafana relee la carpeta sola (o reiniciá el contenedor).
"""
import json
from pathlib import Path

DS = {"type": "prometheus", "uid": "prometheus"}
_next_id = iter(range(1, 1000))


def target(expr, legend="", instant=False):
    t = {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": "ABCDEFGH"[0]}
    if instant:
        t["instant"] = True
        t["range"] = False
    return t


def panel(kind, title, desc, x, y, w, h, targets, unit=None, extra=None):
    for i, t in enumerate(targets):
        t["refId"] = "ABCDEFGH"[i]
    p = {
        "id": next(_next_id),
        "type": kind,
        "title": title,
        "description": desc,
        "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": targets,
        "fieldConfig": {"defaults": {}, "overrides": []},
        "options": {},
    }
    if unit:
        p["fieldConfig"]["defaults"]["unit"] = unit
    if kind == "timeseries":
        p["fieldConfig"]["defaults"]["custom"] = {"lineWidth": 2, "fillOpacity": 10, "showPoints": "never"}
        p["options"] = {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}}
    if extra:
        for k, v in extra.items():
            p.setdefault(k, {}).update(v) if isinstance(v, dict) else p.__setitem__(k, v)
    return p


def stat(title, desc, x, expr, unit=None, thresholds=None):
    extra = {"options": {"reduceOptions": {"calcs": ["lastNotNull"]}, "colorMode": "value", "graphMode": "area"}}
    p = panel("stat", title, desc, x, 0, 4, 4, [target(expr)], unit, extra)
    if thresholds:
        p["fieldConfig"]["defaults"]["thresholds"] = {
            "mode": "absolute",
            "steps": [{"color": c, "value": v} for v, c in thresholds],
        }
    return p


ROJO_SI_CERO = [(None, "red"), (1, "green")]

panels = [
    # Fila 1: el estado de un vistazo
    stat("Nodos principales", "Nodos de la región principal que Prometheus alcanza (up)", 0,
         'sum(up{job="principal"})', thresholds=[(None, "red"), (2, "orange"), (3, "green")]),
    stat("Contingencia", "1 si Prometheus alcanza al sitio de contingencia. Con el enlace cortado, 0", 4,
         'sum(up{job="contingencia"})', thresholds=ROJO_SI_CERO),
    stat("Pedidos/s", "Pedidos a la API por segundo, sumando todos los nodos", 8,
         "sum(rate(levantar_http_requests_total[30s]))", "reqps"),
    stat("Errores 5xx/s", "503: sin quórum, nodo caído o saturado. El cliente puede reintentar", 12,
         'sum(rate(levantar_http_requests_total{status=~"5.."}[30s])) or vector(0)', "reqps",
         thresholds=[(None, "green"), (0.1, "red")]),
    stat("Asientos vendidos", "Suma de los vuelos; cada vuelo lo cuenta solo su líder", 16,
         "sum(levantar_flight_seats_sold)"),
    stat("Elecciones (5 min)", "Elecciones de Raft en los últimos 5 minutos: cada caída de un líder dispara una", 20,
         "round(sum(increase(levantar_raft_elections_total[5m])))",
         thresholds=[(None, "green"), (1, "orange")]),

    # Fila 2: las alertas de monitoreo/alertas.yml (Prometheus publica la serie ALERTS)
    panel("state-timeline", "Alertas",
          "Cuándo estuvo disparada cada regla de monitoreo/alertas.yml. Amarillo: pendiente (todavía no cumplió su 'for'). Rojo: disparada",
          0, 4, 24, 6,
          [target('max by (alertname) (ALERTS{alertstate="firing"} * 2) or max by (alertname) (ALERTS{alertstate="pending"})',
                  "{{alertname}}")],
          extra={"options": {"showValue": "never", "mergeValues": True, "rowHeight": 0.8,
                             "legend": {"showLegend": False}},
                 "fieldConfig": {"defaults": {"color": {"mode": "thresholds"},
                                              "thresholds": {"mode": "absolute", "steps": [
                                                  {"color": "transparent", "value": None},
                                                  {"color": "yellow", "value": 1},
                                                  {"color": "red", "value": 2}]},
                                              "mappings": [{"type": "value", "options": {
                                                  "1": {"text": "pendiente"}, "2": {"text": "disparada"}}}]},
                                 "overrides": []}}),

    # Fila 3: tráfico
    panel("timeseries", "Pedidos por segundo, por código",
          "201/200: bien. 409: sin lugar o duplicado. 503: sin quórum o saturado", 0, 10, 12, 8,
          [target("sum by (status) (rate(levantar_http_requests_total[30s]))", "{{status}}")], "reqps"),
    panel("timeseries", "Latencia p95 por ruta",
          "Percentil 95 del histograma. Una escritura espera la confirmación de la mayoría", 12, 10, 12, 8,
          [target("histogram_quantile(0.95, sum by (le, route) (rate(levantar_http_request_duration_seconds_bucket[1m])))",
                  "{{route}}")], "s"),

    # Fila 4: Raft
    panel("timeseries", "Líderes por nodo",
          "Cuántos vuelos lidera cada nodo. Cuando se cae uno, sus vuelos eligen otro líder y la curva se reparte",
          0, 18, 8, 8,
          [target('sum by (instance) (levantar_raft_members{state="leader"})', "{{instance}}")]),
    panel("timeseries", "Atraso de las copias (entradas del log)",
          "La copia más atrasada de cada sitio, en el peor vuelo. Contingencia no vota: su atraso es lo que se perdería al declarar el desastre (RPO)",
          8, 18, 8, 8,
          [target("max by (site) (levantar_raft_lag_entries)", "{{site}}")]),
    panel("timeseries", "Cola del líder (peor vuelo)",
          "Pedidos esperando en el mailbox del líder del vuelo más cargado. Un vuelo tiene un solo líder: si no da abasto, se encolan y después vencen",
          16, 18, 8, 8,
          [target("max(levantar_flight_queue)", "cola")]),

    # Fila 5: el negocio y las operaciones
    panel("timeseries", "Operaciones sobre vuelos, por resultado",
          "Lo que atendió el miembro de cada vuelo: ok, unavailable (sin lugar), timeout (sin quórum), saturated",
          0, 26, 12, 8,
          [target("sum by (op, result) (rate(levantar_flight_operations_total[30s]))", "{{op}} {{result}}")], "ops"),
    panel("bargauge", "Ocupación por vuelo", "Asientos vendidos sobre el total de cada vuelo", 12, 26, 12, 8,
          [target("sum by (flight_id) (levantar_flight_seats_sold) / sum by (flight_id) (levantar_flight_seats_capacity)",
                  "{{flight_id}}", instant=True)], "percentunit",
          {"options": {"orientation": "horizontal", "displayMode": "gradient",
                       "reduceOptions": {"calcs": ["lastNotNull"]}},
           "fieldConfig": {"defaults": {"unit": "percentunit", "min": 0, "max": 1}, "overrides": []}}),

    # Fila 6: los nodos
    panel("timeseries", "Capacidad simulada usada",
          "La 'CPU' que mira el autoescalador del lab (0 a 1). Vacío si la capacidad está apagada", 0, 34, 8, 8,
          [target("levantar_capacity_utilization", "{{instance}}")], "percentunit"),
    panel("timeseries", "Memoria de la VM", "Memoria de cada nodo de Erlang", 8, 34, 8, 8,
          [target("levantar_beam_memory_bytes", "{{instance}}")], "bytes"),
    panel("timeseries", "Vuelos por estado", "Vuelos abiertos, agotados y vencidos (cada uno contado por su líder)",
          16, 34, 8, 8,
          [target("sum by (status) (levantar_flights)", "{{status}}")]),
]

dashboard = {
    "uid": "levantar-vuelo",
    "title": "Levantar Vuelo",
    "description": "Cluster Raft de levantar-vuelo: tráfico, líderes, copias y ventas",
    "tags": ["levantar-vuelo"],
    "timezone": "browser",
    "refresh": "5s",
    "time": {"from": "now-15m", "to": "now"},
    "schemaVersion": 39,
    "editable": True,
    "panels": panels,
}

out = Path(__file__).parent / "grafana" / "dashboards" / "levantar-vuelo.json"
out.write_text(json.dumps(dashboard, indent=2, ensure_ascii=False) + "\n")
print(f"escrito {out}")
