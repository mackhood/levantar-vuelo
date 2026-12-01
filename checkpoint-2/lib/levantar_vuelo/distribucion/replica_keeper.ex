defmodule LevantarVuelo.ReplicaKeeper do
  @moduledoc """
  Re-replicación (anti-entropía): completa las copias que faltan.

  Las copias de un vuelo solo se escriben cuando el vuelo cambia. Eso deja
  dos huecos:

    * Un nodo que vuelve de una caída (o uno nuevo) arranca con el
      `ReplicaStore` vacío. Recibe las copias recién con la próxima escritura
      de cada vuelo.
    * Un nodo que entra puede pasar a ser uno de los `factor` nodos de un
      vuelo (rendezvous hashing) sin tener su copia.

  Mientras tanto ese vuelo tiene una copia menos de la que debería. Si en ese
  lapso se cae otro nodo, una recuperación puede leer justo de nodos sin la
  última copia y perder lo último confirmado.

  Este proceso, uno por nodo, revisa cada `@interval` las copias que guarda
  **este** nodo y, para cada una, mira si a alguno de los nodos que deberían
  tenerla le falta. Si falta, le manda la copia con el mismo sello
  `{época, versión}`.

  Es seguro por construcción:

    * Solo reenvía copias que este nodo ya tiene, sin cambiar el sello. No es
      un cambio del vuelo: el `ReplicaStore` de destino la acepta porque no es
      más vieja que la que tiene (o no tiene ninguna).
    * No puede pisar nada: si el destino ya vio una época más nueva, rechaza
      con `:stale_epoch` y este proceso descarta esa copia (hay un primario
      más nuevo; el dato de este nodo quedó viejo).
    * Un vuelo cerrado también se re-replica: su copia final tiene que estar
      completa igual que la de uno abierto.

  No reemplaza al `FlightServer`: este proceso nunca escribe un estado nuevo,
  solo copia el que ya está confirmado.

  ## Vuelos huérfanos

  En el mismo paso revive los vuelos huérfanos: los que tienen copia acá y
  **ningún proceso en todo el cluster**. Un vuelo así tiene sus datos en las
  réplicas y nadie que los atienda, así que la API contesta 503 mientras corre
  el plazo del huérfano y 404 después.

  Pasa cuando un nodo se cae antes de que Horde alcance a anunciar el proceso,
  y también cuando se reinicia un nodo que solo tenía copias: en el reajuste
  de membresía `UniformQuorumDistribution` baja el proceso del vuelo sin
  volver a levantarlo en ningún lado (medido: ~1 de cada 2 reinicios de una
  réplica, en silencio).

  Revivir es seguro: arranca el `FlightServer` con los datos de la copia, y
  ese proceso recupera el estado real leyendo de quórum, igual que en un
  failover. Si otro nodo lo revivió primero, el registro de Horde devuelve
  `{:already_started, pid}` y acá no se hace nada. Y si el vuelo estaba vivo
  pero sin registrar por un instante, el que gana el nombre se queda y el otro
  se retira por fencing, que es el mecanismo de siempre.
  """
  use GenServer

  require Logger

  alias LevantarVuelo.{Flight, FlightServer, ReplicaStore, Replicas}

  @default_interval 5_000

  # El paso es configurable para los tests: ahí se dispara a mano con `check/0`,
  # y un paso automático en el medio de un test revive un vuelo que el test
  # necesita sin proceso (ver config/config.exs).
  defp interval, do: Application.get_env(:levantar_vuelo, :keeper_interval_ms, @default_interval)

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @doc """
  Revisa ahora. Devuelve `{copias_completadas, vuelos_revividos}`. Lo usan los
  tests y la consola.
  """
  def check, do: GenServer.call(__MODULE__, :check, :timer.seconds(30))

  @impl true
  def init(nil) do
    schedule(interval())
    {:ok, nil}
  end

  @impl true
  def handle_call(:check, _from, nil) do
    {:reply, do_check(), nil}
  end

  @impl true
  def handle_info(:tick, nil) do
    do_check()
    schedule(interval())
    {:noreply, nil}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp do_check do
    copies = ReplicaStore.copies()
    {complete_copies(copies), revive_orphans(copies)}
  end

  # ---------------------------------------------------------------------------
  # Vuelos huérfanos: copia sin proceso en ningún nodo (ver el moduledoc)
  # ---------------------------------------------------------------------------

  defp revive_orphans(copies) do
    copies
    |> Enum.filter(fn {flight_id, _copy} -> orphan?(flight_id) end)
    |> Enum.count(fn {flight_id, {_stamp, flight}} -> revive(flight_id, flight) end)
  end

  # El registro de Horde es distribuido: si no hay entrada, el vuelo no tiene
  # proceso en ningún nodo del cluster.
  defp orphan?(flight_id) do
    Horde.Registry.lookup(LevantarVuelo.Registry, flight_id) == []
  end

  # Una copia que no es un %Flight{} no se puede revivir (no pasa en
  # producción, sí en los tests del ReplicaStore, que guardan átomos). Se
  # saltea: una copia rara no puede dejar sin revivir a las demás.
  defp revive(_flight_id, flight) when not is_struct(flight, Flight), do: false

  defp revive(flight_id, flight) do
    case Horde.DynamicSupervisor.start_child(
           LevantarVuelo.DynamicSupervisor,
           {FlightServer, Flight.attrs(flight)}
         ) do
      {:ok, _pid} ->
        Logger.info("ReplicaKeeper: vuelo #{flight_id} revivido desde la copia")
        true

      # Otro nodo lo revivió primero, o el vuelo estaba vivo sin registrar
      {:error, {:already_started, _pid}} ->
        false

      {:error, reason} ->
        Logger.warning("ReplicaKeeper: no se pudo revivir #{flight_id}: #{inspect(reason)}")
        false
    end
  end

  # ---------------------------------------------------------------------------
  # Copias que faltan
  # ---------------------------------------------------------------------------

  defp complete_copies(copies) do
    nodes = [node() | Node.list()]

    # Con un solo nodo no hay nada que completar (y evita el log de cada tick)
    if nodes == [node()] do
      0
    else
      sent =
        copies
        |> Enum.map(fn {flight_id, {stamp, flight}} ->
          complete(flight_id, stamp, flight, nodes)
        end)
        |> Enum.sum()

      if sent > 0, do: Logger.info("ReplicaKeeper: #{sent} copias completadas")
      sent
    end
  end

  # Completa una copia. Primero pregunta los sellos (sin traer los vuelos) y
  # recién escribe si a alguien le falta: con todo completo no escribe nada,
  # ni infla `levantar_replication_writes_total`.
  #
  # Devuelve cuántas de las copias que faltaban quedaron guardadas.
  defp complete(flight_id, stamp, flight, nodes) do
    target = Replicas.nodes_for(flight_id, nodes)

    case missing(target, flight_id, stamp) do
      [] ->
        0

      missing ->
        # La escritura va a todos los destinos, no solo a los que les falta:
        # así sigue pasando por el fencing de cada uno (una época más nueva en
        # cualquiera rechaza con :stale_epoch y esta copia se descarta).
        # Sin quórum no se completa nada: se reintenta en el próximo tick.
        case ReplicaStore.replicate(target, flight_id, stamp, flight) do
          {:ok, saved} -> Enum.count(missing, &(&1 in saved))
          _error -> 0
        end
    end
  end

  # Los destinos que no tienen esta copia (o tienen una más vieja). Un nodo que
  # no contestó cuenta como que le falta: si sigue sin contestar, la escritura
  # tampoco va a traer su ACK y no se cuenta como completada.
  defp missing(target, flight_id, stamp) do
    stamps = ReplicaStore.stamps(target, flight_id)

    Enum.reject(target, fn node ->
      case Map.fetch(stamps, node) do
        {:ok, seen} -> seen >= stamp
        :error -> false
      end
    end)
  end
end
