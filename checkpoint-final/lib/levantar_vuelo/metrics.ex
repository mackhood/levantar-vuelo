defmodule LevantarVuelo.Metrics do
  @moduledoc """
  Métricas del nodo para Prometheus (`GET /metrics`, texto de exposición 0.0.4).

  Es la misma idea que en checkpoint-2, sin dependencias de métricas, adaptada
  a Raft. Hay dos clases de números:

    * **Lo que se cuenta al pasar:** pedidos HTTP (con su latencia en un
      histograma) y operaciones sobre vuelos. Viven en tablas ETS públicas y
      cada proceso suma con `:ets.update_counter`, sin pasar por este
      GenServer: el router y `Flights` no hacen cola en un solo proceso.
    * **Lo que se mira al leer:** los grupos Raft de este nodo, las ventas de
      los vuelos que lidera, la capacidad simulada, la VM. Se calculan en cada
      scrape, con lecturas locales y baratas (como `Lab.Snapshot`).

  Todo es por nodo: el total del cluster sale en PromQL con `sum(...)`.

  ## Cada vuelo lo cuenta su líder

  Un vuelo tiene un miembro en 3 nodos (y uno más en contingencia). Si cada
  miembro exportara los asientos vendidos, `sum` los contaría tres veces. Por
  eso las métricas de un vuelo (`levantar_flight_*`) las exporta solo el nodo
  donde está su líder, que además tiene la máquina de estados al día con lo
  confirmado. En una partición puede haber dos nodos que se creen líderes del
  mismo vuelo (el viejo todavía no se enteró): por unos segundos, ese vuelo
  aparece dos veces. Es lo mismo que muestra el laboratorio.

  ## Nunca voltea al que cuenta

  Entre que este proceso muere y el supervisor lo reinicia, las tablas no
  existen y `:ets` levanta `ArgumentError`. Las funciones de este módulo lo
  atrapan: un contador perdido no puede voltear un pedido que ya se aplicó en
  Raft.
  """
  use GenServer

  alias LevantarVuelo.{AlertIndex, Capacidad, FlightMachine, Flights, Site}

  @counters :metrics_counters
  @histograms :metrics_histograms

  # Límites de los baldes del histograma de latencia, en segundos. Un pedido
  # que confirma en Raft tarda unos ms; uno sin quórum, hasta el timeout (5 s).
  @buckets [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10]

  # La suma de latencias se guarda en microsegundos enteros
  # (`:ets.update_counter` solo suma enteros) y se expone en segundos.
  @sum_unit 1_000_000

  # Para no demorar el scrape: lo que se le pregunta a cada líder (asientos y
  # atraso de las copias) comparte este presupuesto. Pasado, los vuelos que
  # faltan salen sin esas métricas en esta lectura.
  @leader_budget_ms 500
  @leader_call_ms 100

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    for table <- [@counters, @histograms] do
      :ets.new(table, [:set, :public, :named_table, write_concurrency: true])
    end

    {:ok, nil}
  end

  # ---------------------------------------------------------------------------
  # Contar
  # ---------------------------------------------------------------------------

  @doc "Suma `n` (por defecto 1) al contador `name` para esa serie de labels."
  def inc(name, labels \\ [], n \\ 1) when is_integer(n) and n >= 0 do
    k = key(name, labels)
    :ets.update_counter(@counters, k, {2, n}, {k, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Valor actual de un contador (0 si nunca se contó)."
  def get(name, labels \\ []) do
    case :ets.lookup(@counters, key(name, labels)) do
      [{_, value}] -> value
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  Anota una observación de `seconds` en el histograma `name`. Cada balde cuenta
  las observaciones menores o iguales a su límite (acumulado, como lo pide
  Prometheus), así que una observación suma 1 en todos los baldes desde el suyo.
  """
  def observe(name, seconds, labels \\ []) when is_number(seconds) do
    k = key(name, labels)
    n = length(@buckets)

    bucket_ops =
      for {le, i} <- Enum.with_index(@buckets), seconds <= le, do: {i + 2, 1}

    # Fila: {clave, balde_1, ..., balde_n, cantidad, suma}
    ops = bucket_ops ++ [{n + 2, 1}, {n + 3, round(seconds * @sum_unit)}]
    :ets.update_counter(@histograms, k, ops, List.to_tuple([k | List.duplicate(0, n + 2)]))
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Vuelve a 0 todo lo contado. Para tests."
  def reset do
    Enum.each([@counters, @histograms], &:ets.delete_all_objects/1)
  rescue
    ArgumentError -> :ok
  end

  # ---------------------------------------------------------------------------
  # Exponer
  # ---------------------------------------------------------------------------

  @doc "El texto de exposición de Prometheus con las métricas de este nodo."
  def render do
    [
      render_counters(),
      render_histograms(),
      render_node(),
      render_raft()
    ]
    |> List.flatten()
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  @counter_spec [
    http_requests:
      {"levantar_http_requests_total", "Pedidos HTTP que entraron por este nodo, por metodo, ruta y codigo"},
    flight_operations:
      {"levantar_flight_operations_total",
       "Operaciones sobre vuelos atendidas por el miembro de este nodo, por operacion y resultado"}
  ]

  @histogram_spec [
    http_request_duration:
      {"levantar_http_request_duration_seconds", "Latencia de los pedidos HTTP, por ruta"}
  ]

  defp render_counters do
    for {name, {prom, help}} <- @counter_spec,
        samples = for(labels <- series(@counters, name), do: sample(prom, labels, get(name, labels))),
        samples != [] do
      [header(prom, help, "counter") | samples]
    end
  end

  defp render_histograms do
    for {name, {prom, help}} <- @histogram_spec,
        rows = histogram_rows(name),
        rows != [] do
      [header(prom, help, "histogram") | Enum.flat_map(rows, &histogram_samples(prom, &1))]
    end
  end

  defp histogram_rows(name) do
    :ets.tab2list(@histograms)
    |> Enum.filter(fn row -> elem(elem(row, 0), 0) == name end)
    |> Enum.sort()
  rescue
    ArgumentError -> []
  end

  defp histogram_samples(prom, row) do
    [{_name, labels} | values] = Tuple.to_list(row)
    {bucket_counts, [count, sum]} = Enum.split(values, length(@buckets))

    buckets =
      for {le, c} <- Enum.zip(@buckets, bucket_counts),
          do: sample("#{prom}_bucket", labels ++ [le: le], c)

    buckets ++
      [
        sample("#{prom}_bucket", labels ++ [le: "+Inf"], count),
        sample("#{prom}_sum", labels, format(sum / @sum_unit)),
        sample("#{prom}_count", labels, count)
      ]
  end

  # El nodo: dónde está, a quién ve, la VM y la capacidad simulada
  defp render_node do
    {memory, processes, run_queue} =
      {:erlang.memory(:total), :erlang.system_info(:process_count), :erlang.statistics(:total_run_queue_lengths)}

    capacity = capacity()

    [
      gauge("levantar_node_info", "Siempre 1; el label site dice si el nodo es de la region principal o de contingencia",
        [sample("levantar_node_info", [site: Site.local()], 1)]),
      gauge("levantar_nodes_connected", "Otros nodos del cluster visibles desde este",
        [sample("levantar_nodes_connected", [], length(Node.list()))]),
      gauge("levantar_alerts", "Alertas en la copia del CRDT de este nodo",
        alerts_samples()),
      gauge("levantar_beam_memory_bytes", "Memoria de la VM de Erlang",
        [sample("levantar_beam_memory_bytes", [], memory)]),
      gauge("levantar_beam_processes", "Procesos vivos en la VM",
        [sample("levantar_beam_processes", [], processes)]),
      gauge("levantar_beam_run_queue", "Procesos esperando un scheduler",
        [sample("levantar_beam_run_queue", [], run_queue)]),
      gauge("levantar_capacity_per_s", "Capacidad simulada de este nodo en pedidos/s (0: sin limite)",
        [sample("levantar_capacity_per_s", [], (capacity && capacity.per_s) || 0)]),
      gauge("levantar_capacity_utilization", "Utilizacion de la capacidad simulada, de 0 a 1 (la CPU que mira el autoescalador del lab)",
        utilization_samples(capacity))
    ]
  end

  # Los grupos Raft de este nodo. `ra` lleva contadores por miembro (seshat) y
  # una tabla de estados: se leen sin llamar a los procesos de los grupos.
  defp render_raft do
    members =
      for {name, _uid} <- Flights.local_servers() do
        server = {name, node()}
        metrics = :ra.key_metrics(server)

        %{
          name: name,
          id: Flights.flight_id(name),
          state: metrics[:state],
          membership: metrics[:membership],
          term: metrics[:term],
          commit_latency: metrics[:commit_latency],
          elections: elections(server)
        }
      end

    leaders = Enum.filter(members, &(&1.state == :leader))
    extras = leader_extras(leaders)

    by_state =
      members
      |> Enum.frequencies_by(&{&1.state, &1.membership})
      |> Enum.sort()
      |> Enum.map(fn {{state, membership}, n} ->
        sample("levantar_raft_members", [state: state, membership: membership], n)
      end)

    [
      gauge("levantar_raft_members", "Miembros de grupos Raft (uno por vuelo) en este nodo, por estado y tipo",
        by_state),
      header("levantar_raft_elections_total",
        "Elecciones que empezaron los miembros de este nodo (baja si se borra un vuelo)", "counter"),
      sample("levantar_raft_elections_total", [], members |> Enum.map(& &1.elections) |> Enum.sum()),
      gauge("levantar_raft_term", "Termino de Raft de cada vuelo que lidera este nodo",
        for(l <- leaders, l.term, do: sample("levantar_raft_term", [flight_id: l.id], l.term))),
      gauge("levantar_raft_commit_latency_ms", "Cuanto tarda una entrada en confirmarse, en los vuelos que lidera este nodo",
        for(l <- leaders, l.commit_latency, do: sample("levantar_raft_commit_latency_ms", [flight_id: l.id], l.commit_latency))),
      gauge("levantar_flight_queue", "Pedidos esperando en la cola (mailbox) del lider de cada vuelo que lidera este nodo",
        for(l <- leaders, n = queue_len(l.name), do: sample("levantar_flight_queue", [flight_id: l.id], n))),
      gauge("levantar_raft_lag_entries", "Entradas del log que le faltan a la copia mas atrasada de cada sitio, en los vuelos que lidera este nodo",
        for({id, %{lag: lag}} <- extras, {site, n} <- lag, do: sample("levantar_raft_lag_entries", [flight_id: id, site: site], n))),
      gauge("levantar_flight_seats_sold", "Asientos vendidos de cada vuelo que lidera este nodo",
        for({id, %{sales: s}} <- extras, do: sample("levantar_flight_seats_sold", [flight_id: id], s.sold))),
      gauge("levantar_flight_seats_capacity", "Asientos totales de cada vuelo que lidera este nodo",
        for({id, %{sales: s}} <- extras, do: sample("levantar_flight_seats_capacity", [flight_id: id], s.capacity))),
      gauge("levantar_flights", "Vuelos que lidera este nodo, por estado de venta",
        extras
        |> Enum.flat_map(fn {_id, e} -> if e[:sales], do: [e.sales.status], else: [] end)
        |> Enum.frequencies()
        |> Enum.sort()
        |> Enum.map(fn {status, n} -> sample("levantar_flights", [status: status], n) end))
    ]
  end

  # Ventas y atraso de las copias: dos llamadas al proceso del líder, que está
  # en este nodo. Comparten un presupuesto (ver @leader_budget_ms).
  defp leader_extras(leaders) do
    deadline = System.monotonic_time(:millisecond) + @leader_budget_ms

    for l <- leaders, System.monotonic_time(:millisecond) < deadline do
      server = {l.name, node()}
      {l.id, Map.merge(sales(server), lag(server))}
    end
  end

  defp sales(server) do
    case :ra.local_query(server, {FlightMachine, :query_sales, []}, @leader_call_ms) do
      {:ok, {_index_term, %{} = sales}, _leader} -> %{sales: sales}
      _ -> %{}
    end
  catch
    _kind, _reason -> %{}
  end

  # Solo el líder sabe hasta dónde tiene cada copia (match_index). El atraso de
  # contingencia es lo que se perdería si hubiera que declarar el desastre.
  defp lag(server) do
    case :ra.members_info(server, @leader_call_ms) do
      {:ok, info, _leader} ->
        # Lo mismo que Flights.location/1: el match_index del líder es su commit
        commit = get_in(info, [server, :match_index]) || 0

        lag =
          for {{_name, n} = id, peer} <- info, id != server, is_integer(peer[:match_index]),
              reduce: %{} do
            acc -> Map.update(acc, Site.of(n), commit - peer.match_index, &max(&1, commit - peer.match_index))
          end

        %{lag: Enum.map(lag, fn {site, n} -> {site, max(n, 0)} end)}

      _ ->
        %{}
    end
  catch
    _kind, _reason -> %{}
  end

  # Todos los pedidos de un vuelo pasan por su líder, un solo proceso: si llegan
  # más rápido de lo que confirma la mayoría, se encolan en su mailbox. Es el
  # límite de un vuelo muy pedido, visto antes de que empiecen los timeouts.
  # Leer el largo de la cola no le manda nada al proceso. nil si ya no está.
  defp queue_len(name) do
    with pid when is_pid(pid) <- Process.whereis(name),
         {:message_queue_len, n} <- Process.info(pid, :message_queue_len) do
      n
    else
      _ -> nil
    end
  end

  defp elections(server) do
    case :ra_counters.counters(server, [:elections]) do
      %{elections: n} -> n
      _ -> 0
    end
  catch
    _kind, _reason -> 0
  end

  defp capacity do
    Capacidad.status()
  catch
    :exit, _ -> nil
  end

  defp utilization_samples(%{utilization: u}) when is_number(u),
    do: [sample("levantar_capacity_utilization", [], format(u / 1))]

  defp utilization_samples(_), do: []

  defp alerts_samples do
    case AlertIndex.count() do
      {:ok, n} -> [sample("levantar_alerts", [], n)]
      _ -> []
    end
  catch
    :exit, _ -> []
  end

  # ---------------------------------------------------------------------------

  defp gauge(_prom, _help, []), do: []
  defp gauge(prom, help, samples), do: [header(prom, help, "gauge") | samples]

  defp header(prom, help, type), do: ["# HELP #{prom} #{help}", "# TYPE #{prom} #{type}"]

  defp series(table, name) do
    :ets.tab2list(table)
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(fn {n, _labels} -> n == name end)
    |> Enum.map(fn {_n, labels} -> labels end)
    |> Enum.sort()
  rescue
    ArgumentError -> []
  end

  defp sample(prom, [], value), do: "#{prom} #{value}"

  defp sample(prom, labels, value) do
    inside = Enum.map_join(labels, ",", fn {k, v} -> ~s(#{k}="#{escape(to_string(v))}") end)
    "#{prom}{#{inside}} #{value}"
  end

  # Prometheus: escapar \, " y el salto de línea en los valores de los labels
  defp escape(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace("\n", "\\n")
  end

  defp format(value) when is_float(value), do: :erlang.float_to_binary(value, [:compact, decimals: 6])

  defp key(name, labels), do: {name, Enum.sort(labels)}
end
