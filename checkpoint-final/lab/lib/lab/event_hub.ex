defmodule Lab.EventHub do
  @moduledoc """
  Reparte eventos a los dashboards conectados (`GET /api/events`). Hay dos
  orígenes:

    * `source: "cluster"`: lo que pasa adentro del sistema, leído del stream
      `/debug/events` de la app (ver `Lab.Upstream`).
    * `source: "lab"`: lo que hace el laboratorio: fallas inyectadas, sus
      resultados, estadísticas de carga, conexión con el cluster.

  Guarda los últimos `@recent` eventos: un dashboard que se conecta (o que
  recarga la página) los recibe primero, así no arranca en blanco.

  Además, cada segundo `Lab.Cluster` le pasa el estado completo, que se manda
  como evento `state` pero no se guarda (es grande y siempre hay uno más nuevo).

  A todo lo que reparte (eventos y estados) le agrega dos campos:

    * `lab_at`: la hora **del lab** al recibirlo. Es el reloj con el que el
      dashboard ordena su grabación: la hora de cada nodo (`at`) puede estar
      desfasada a propósito.
    * `lab_seq`: un contador que solo crece. Ordena dos cosas con el mismo
      `lab_at`, y le permite al dashboard descartar lo repetido al reconectarse
      (los eventos recientes se reenvían).
  """
  use GenServer

  @recent 300

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Anota al proceso que llama. Devuelve los eventos recientes."
  def subscribe, do: GenServer.call(__MODULE__, {:subscribe, self()})

  @doc "Publica un evento ya armado (del cluster)."
  def publish(event), do: GenServer.cast(__MODULE__, {:publish, event})

  @doc "Publica un evento del laboratorio."
  def emit(type, data \\ %{}) do
    publish(%{source: "lab", type: type, at: System.os_time(:millisecond), data: data})
  end

  @doc "Manda el estado completo a los dashboards, sin guardarlo."
  def broadcast_state(state), do: GenServer.cast(__MODULE__, {:state, state})

  @impl true
  def init(nil), do: {:ok, %{subs: %{}, recent: :queue.new(), count: 0}}

  @impl true
  def handle_call({:subscribe, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :queue.to_list(state.recent), %{state | subs: Map.put(state.subs, pid, ref)}}
  end

  @impl true
  def handle_cast({:publish, event}, state) do
    if repetido?(state, event) do
      {:noreply, state}
    else
      event = stamp(event)
      Enum.each(Map.keys(state.subs), &send(&1, {:hub_event, event}))
      {:noreply, remember(state, event)}
    end
  end

  def handle_cast({:state, snapshot}, state) do
    snapshot = stamp(snapshot)
    Enum.each(Map.keys(state.subs), &send(&1, {:hub_state, snapshot}))
    {:noreply, state}
  end

  # Hechos que pueden contarse dos veces: el lab los emite porque sabe que
  # pasaron (no quiere depender del stream, que justo en el desastre se está
  # reconectando) y la app los emite también por su lado. Si llegan los dos,
  # el dashboard mostraría el mismo hecho repetido, y una medida que los
  # cuente contaría de más.
  #
  # Se comparan por tipo y no por contenido, porque el del cluster llega con
  # las claves en texto (viene de JSON) y el del lab con átomos. Para
  # `promote` alcanza: dos promociones en la misma ventana son la misma.
  @repetibles ["promote", :promote]
  @ventana_repetido_ms 15_000

  defp repetido?(state, event) do
    if tipo(event) in @repetibles do
      desde = System.os_time(:millisecond) - @ventana_repetido_ms

      state.recent
      |> :queue.to_list()
      |> Enum.any?(&(tipo(&1) in @repetibles and Map.get(&1, :lab_at, 0) >= desde))
    else
      false
    end
  end

  # El evento del lab tiene las claves en átomos; el del cluster, en texto
  # (viene de JSON). Ver `Lab.Upstream.to_event/1`.
  defp tipo(event), do: Map.get(event, :type) || Map.get(event, "type")

  # Se pone acá, en el único proceso que reparte: el orden de lab_seq es el
  # orden en que les llega a los dashboards
  defp stamp(map),
    do: Map.merge(map, %{lab_at: System.os_time(:millisecond), lab_seq: System.unique_integer([:monotonic, :positive])})

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    {:noreply, %{state | subs: Map.delete(state.subs, pid)}}
  end

  defp remember(%{recent: q, count: n} = state, event) when n >= @recent do
    {_, q} = :queue.out(q)
    %{state | recent: :queue.in(event, q)}
  end

  defp remember(%{recent: q, count: n} = state, event),
    do: %{state | recent: :queue.in(event, q), count: n + 1}
end
