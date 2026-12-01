defmodule LevantarVuelo.ReplicaStore do
  @moduledoc """
  Guarda copias de vuelos, de este nodo y de otros. Hay uno por nodo y es
  pasivo: solo guarda y devuelve. Lo usa el FlightServer para que el estado de
  un vuelo sobreviva a la caída de su nodo (ver docs/plan.md, sección 3).

  Cada copia lleva un sello `{época, versión}`. La época sube cada vez que un
  FlightServer nuevo toma el control del vuelo; la versión, en cada cambio.
  Los sellos se comparan como tuplas: primero la época y después la versión.

  Fencing: si llega una copia con una época MENOR a la que ya se tiene, se
  rechaza con `:stale_epoch`. Eso deja afuera a un primario viejo que todavía
  cree que manda.
  """
  use GenServer

  alias LevantarVuelo.{Metrics, Replicas}

  # ---------------------------------------------------------------------------
  # API pública — la llama el FlightServer, desde el nodo donde esté
  # ---------------------------------------------------------------------------

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc """
  Manda la copia al ReplicaStore de cada nodo y espera las respuestas.
  Devuelve `{:ok, nodos_que_la_guardaron}` si son al menos `write_quorum`,
  `{:error, :stale_epoch}` si alguno ya vio una época más nueva, o
  `{:error, :no_quorum}` si contestaron menos.
  """
  def replicate(nodes, flight_id, stamp, flight) do
    # multi_call manda el pedido a todos los nodos a la vez y espera hasta el
    # timeout. Los nodos caídos o sin ReplicaStore (todavía arrancando) no contestan.
    {replies, _sin_respuesta} =
      GenServer.multi_call(nodes, __MODULE__, {:put, flight_id, stamp, flight}, Replicas.timeout())

    cond do
      Enum.any?(replies, &match?({_node, {:error, :stale_epoch}}, &1)) ->
        Metrics.inc(:replication_writes, result: "stale_epoch")
        {:error, :stale_epoch}

      length(replies) >= Replicas.write_quorum() ->
        Metrics.inc(:replication_writes, result: "ok")
        {:ok, Enum.map(replies, &elem(&1, 0))}

      true ->
        Metrics.inc(:replication_writes, result: "no_quorum")
        {:error, :no_quorum}
    end
  end

  @doc """
  Pide la copia del vuelo a cada nodo. Si contestan al menos `read_quorum`,
  devuelve `{:ok, {sello, flight}}` con la más nueva, o `{:ok, nil}` si
  ninguno la tiene. Si contestan menos, `{:error, :no_quorum}`.
  """
  def fetch_latest(nodes, flight_id) do
    {replies, _sin_respuesta} =
      GenServer.multi_call(nodes, __MODULE__, {:get, flight_id}, Replicas.timeout())

    if length(replies) >= Replicas.read_quorum() do
      latest =
        for({_node, {:ok, copy}} <- replies, do: copy)
        |> Enum.max_by(fn {stamp, _flight} -> stamp end, &>=/2, fn -> nil end)

      {:ok, latest}
    else
      {:error, :no_quorum}
    end
  end

  @doc """
  Los sellos que tiene cada nodo para este vuelo, como `%{nodo => sello}`. Un
  nodo que no contestó, o que no tiene la copia, no aparece.

  Solo el sello: no copia el vuelo. La usa el `ReplicaKeeper` para saber a
  quién le falta antes de mandar nada.
  """
  def stamps(nodes, flight_id) do
    {replies, _sin_respuesta} =
      GenServer.multi_call(nodes, __MODULE__, {:stamp, flight_id}, Replicas.timeout())

    for {node, {:ok, stamp}} <- replies, into: %{}, do: {node, stamp}
  end

  @doc """
  Todas las copias que guarda este nodo, como `%{flight_id => {sello, flight}}`.
  Es una foto: la usa el `ReplicaKeeper`, que necesita los vuelos enteros para
  reenviarlos. Para preguntar por una sola clave están `has?/1` y `count/0`,
  que no copian nada.
  """
  def copies do
    GenServer.call(__MODULE__, :copies)
  end

  @doc """
  Si este nodo guarda una copia de este vuelo. Se resuelve adentro del
  GenServer: no copia el mapa (ver `copies/0`). Está en el camino de cada 404.

  Si el ReplicaStore no contesta devuelve `false`: no se puede afirmar que el
  vuelo exista, así que vale lo mismo que no tener la copia.
  """
  def has?(flight_id) do
    case LevantarVuelo.SafeCall.call(__MODULE__, {:has?, flight_id}) do
      {:error, _reason} -> false
      result -> result
    end
  end

  @doc "Cuántas copias guarda este nodo. No copia el mapa (ver `copies/0`)."
  def count do
    GenServer.call(__MODULE__, :count)
  end

  # ---------------------------------------------------------------------------
  # Vuelo sin proceso: el plazo del huérfano
  #
  # Un nodo puede tener la copia de un vuelo y ningún proceso que lo atienda.
  # Eso pasa dos veces en la vida de un vuelo: en el instante del failover
  # (Horde lo relanza en una fracción de segundo) y si es un huérfano (nadie
  # lo relanza nunca). El `FlightServer` avisa acá cada vez que un pedido no
  # encuentra proceso, y este store cuenta desde cuándo. Así se puede
  # responder 503 ("reintentá") mientras puede ser un failover, y 404 cuando
  # ya pasó el plazo y es un huérfano. Ver FlightServer.not_found_or_recovering/1.
  # ---------------------------------------------------------------------------

  @doc """
  Anota que un pedido a ese vuelo no encontró proceso. Arranca el plazo si es
  la primera vez; si ya corría, lo deja seguir (no lo reinicia: un cliente
  que insiste no puede mantener el 503 vivo para siempre).

  Devuelve `:within` si el plazo no venció, `:expired` si ya venció, o `:none`
  si este nodo ni siquiera tiene la copia (no hay plazo que correr: es un id
  inventado). `now_ms` es para las pruebas.
  """
  @spec note_unattended(term, non_neg_integer) :: :within | :expired | :none
  def note_unattended(flight_id, now_ms \\ System.monotonic_time(:millisecond)) do
    GenServer.call(__MODULE__, {:note_unattended, flight_id, now_ms})
  end

  @doc "`true` si el vuelo tiene copia local, no tiene proceso, y el plazo venció."
  @spec unattended?(term) :: boolean
  def unattended?(flight_id) do
    GenServer.call(__MODULE__, {:unattended, flight_id, System.monotonic_time(:millisecond)})
  end

  @doc """
  El vuelo volvió a tener proceso en este nodo: se borra el plazo. Lo llama el
  `FlightServer` al arrancar, para que un vuelo que se recuperó no quede con
  un 404 pegado.
  """
  @spec note_attended(term) :: :ok
  def note_attended(flight_id) do
    GenServer.call(__MODULE__, {:note_attended, flight_id})
  end

  @doc false
  # Solo para pruebas: mueve el instante inicial del plazo hacia atrás.
  def backdate_unattended(flight_id, ms) do
    GenServer.call(__MODULE__, {:backdate_unattended, flight_id, ms})
  end

  # ---------------------------------------------------------------------------
  # Callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(copies) do
    # El estado es un mapa: %{flight_id => {{época, versión}, %Flight{}}}
    # `unattended` lleva el instante (monotónico) en que cada vuelo quedó sin
    # proceso según este nodo. Solo tiene entradas para vuelos con copia local.
    {:ok, %{copies: copies, unattended: %{}}}
  end

  @impl true
  def handle_call({:put, flight_id, {epoch, _version} = stamp, flight}, _from, state) do
    copies = state.copies

    # Que llegue una copia de este vuelo es prueba de que alguien lo está
    # atendiendo: hay un primario vivo escribiendo. Borra el plazo del
    # huérfano, incluso si la copia no se aplica (repetida, o rechazada por
    # fencing: ahí el vuelo existe igual, con un primario más nuevo).
    #
    # Es la única prueba de vida que le llega a un nodo cuando el vuelo se
    # recupera en OTRO nodo: el `note_attended/1` del FlightServer es local.
    # Sin esto el plazo sigue corriendo acá para siempre y, pasado el plazo,
    # el próximo failover de ese vuelo se contesta 404 en vez de 503.
    state = forget_unattended(state, flight_id)

    case copies do
      # Ya vio un primario más nuevo para este vuelo: rechaza (fencing)
      %{^flight_id => {{seen_epoch, _}, _}} when epoch < seen_epoch ->
        {:reply, {:error, :stale_epoch}, state}

      # Ya tiene esta copia, o una más nueva del mismo primario: no cambia nada
      %{^flight_id => {seen_stamp, _}} when stamp <= seen_stamp ->
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, %{state | copies: Map.put(copies, flight_id, {stamp, flight})}}
    end
  end

  def handle_call({:get, flight_id}, _from, state) do
    {:reply, Map.fetch(state.copies, flight_id), state}
  end

  # Solo el sello, sin el vuelo: lo que necesita el ReplicaKeeper para comparar.
  def handle_call({:stamp, flight_id}, _from, state) do
    case state.copies do
      %{^flight_id => {stamp, _flight}} -> {:reply, {:ok, stamp}, state}
      _ -> {:reply, :error, state}
    end
  end

  def handle_call(:copies, _from, state) do
    {:reply, state.copies, state}
  end

  def handle_call({:has?, flight_id}, _from, state) do
    {:reply, Map.has_key?(state.copies, flight_id), state}
  end

  def handle_call(:count, _from, state) do
    {:reply, map_size(state.copies), state}
  end

  # Un pedido no encontró proceso para este vuelo. Si hay copia local, arranca
  # (o sigue) el plazo; si no, no hay nada que anotar.
  def handle_call({:note_unattended, flight_id, now}, _from, state) do
    if Map.has_key?(state.copies, flight_id) do
      {since, state} =
        case state.unattended do
          %{^flight_id => since} -> {since, state}
          _ -> {now, %{state | unattended: Map.put(state.unattended, flight_id, now)}}
        end

      {:reply, expired?(since, now), state}
    else
      {:reply, :none, state}
    end
  end

  # ¿Tiene copia, sigue sin proceso y el plazo ya venció?
  def handle_call({:unattended, flight_id, now}, _from, state) do
    reply =
      case state.unattended do
        %{^flight_id => since} -> expired?(since, now) == :expired
        _ -> false
      end

    {:reply, reply, state}
  end

  # El vuelo volvió a tener proceso: se borra el plazo.
  def handle_call({:note_attended, flight_id}, _from, state) do
    {:reply, :ok, forget_unattended(state, flight_id)}
  end

  def handle_call({:backdate_unattended, flight_id, ms}, _from, state) do
    case state.unattended do
      %{^flight_id => since} ->
        put = Map.put(state.unattended, flight_id, since - ms)
        {:reply, :ok, %{state | unattended: put}}

      _ ->
        {:reply, :ok, state}
    end
  end

  # Cuánto se responde 503 a un vuelo con copia pero sin proceso, antes de
  # pasar a 404. Un failover tarda una fracción de segundo; un huérfano nunca
  # termina. 10 s separa los dos casos con margen. Se puede cambiar por config
  # (`:orphan_grace_ms`), para acortarlo en los tests de cluster.
  @default_grace_ms 10_000

  defp expired?(since, now) do
    if now - since >= grace_ms(), do: :expired, else: :within
  end

  defp forget_unattended(state, flight_id) do
    %{state | unattended: Map.delete(state.unattended, flight_id)}
  end

  defp grace_ms do
    Application.get_env(:levantar_vuelo, :orphan_grace_ms, @default_grace_ms)
  end
end
