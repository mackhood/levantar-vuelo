import Config

# Sin topologías no se forma ningún cluster (tests y `mix run` en local).
# En Docker las define config/runtime.exs a partir de CLUSTER_DNS_QUERY.
config :levantar_vuelo, :cluster_topologies, []

# Réplica de vuelos (ver LevantarVuelo.Replicas): cada vuelo se copia en `factor`
# nodos, un cambio se confirma cuando lo guardaron `write_quorum` y recuperar un
# vuelo necesita `read_quorum` respuestas. `timeout`: ms que se espera a las réplicas.
config :levantar_vuelo, :replication, factor: 3, write_quorum: 2, read_quorum: 2, timeout: 1_000

# Pedidos en cola a partir de los cuales un FlightServer contesta 503 enseguida
# en vez de atenderlos (load shedding, ver FlightServer.overloaded?/0).
config :levantar_vuelo, :flight_max_mailbox, 1_000

# Los tests corren en un solo nodo: con quórum 2 no se podría confirmar nada.
if config_env() == :test do
  # El ReplicaKeeper se dispara a mano en los tests (`check/0`): sin esto, su
  # paso automático revive, en el medio de un test, un vuelo que el test
  # necesita sin proceso.
  config :levantar_vuelo, :keeper_interval_ms, :timer.hours(1)

  config :levantar_vuelo, :replication, factor: 1, write_quorum: 1, read_quorum: 1, timeout: 1_000
end
