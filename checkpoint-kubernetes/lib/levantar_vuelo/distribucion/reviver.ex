defmodule LevantarVuelo.Reviver do
  @moduledoc """
  Revive los vuelos huérfanos: los que tienen copia en este nodo y **ningún
  proceso en todo el cluster**.

  Un vuelo así tiene sus datos en las réplicas y nadie que los atienda, así que
  la API contesta 404 para siempre (ver el límite "Vuelo huérfano" en
  docs/tradeoffs.md). Pasa cuando Horde no reinicia el vuelo en ningún nodo:
  el nodo del vuelo se cae menos de ~100 ms después de crearlo (Horde no llegó
  a anunciarlo), o se caen dos nodos casi juntos y uno era el del vuelo.

  Este proceso, uno por nodo, revisa cada `@interval` las copias que guarda
  **este** nodo y, para cada una que no tiene proceso en el registro, arranca
  su `FlightServer`. El proceso nuevo recupera el estado real reclamando a
  quórum, igual que en cualquier failover: acá no se escribe ningún estado
  nuevo, solo se vuelve a levantar lo que ya estaba confirmado.

  No se pisa con la re-replicación, que es cosa del `FlightServer` (escucha
  `:net_kernel.monitor_nodes` y completa las copias cuando cambia el cluster,
  ver docs/tradeoffs.md, sección 5): eso completa copias de vuelos que tienen
  proceso; esto levanta el proceso de las copias que no lo tienen.

  Es seguro por construcción:

    * El nombre del vuelo es único en el registro distribuido, así que dos
      nodos que lo intenten a la vez no crean dos primarios: el segundo recibe
      `:ignore` (o `{:already_started, pid}`) y no hace nada.
    * Si el vuelo estaba vivo pero sin registrar por un instante, el que gana
      el nombre se queda y el otro se retira por fencing al escribir, que es el
      mecanismo de siempre.
    * No revive un vuelo borrado: en este checkpoint los vuelos no se borran.
  """
  use GenServer

  require Logger

  alias LevantarVuelo.{Flight, FlightServer, ReplicaStore}

  @default_interval 5_000

  # El paso es configurable para los tests: ahí se dispara a mano con `check/0`
  # (ver config/config.exs).
  defp interval, do: Application.get_env(:levantar_vuelo, :reviver_interval_ms, @default_interval)

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @doc "Revisa ahora. Devuelve cuántos vuelos revivió. Lo usan los tests y la consola."
  def check, do: GenServer.call(__MODULE__, :check, :timer.seconds(30))

  @impl true
  def init(nil) do
    schedule(interval())
    {:ok, nil}
  end

  @impl true
  def handle_call(:check, _from, nil), do: {:reply, do_check(), nil}

  @impl true
  def handle_info(:tick, nil) do
    do_check()
    schedule(interval())
    {:noreply, nil}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp do_check do
    ReplicaStore.copies()
    |> Enum.filter(fn {flight_id, _flight} -> orphan?(flight_id) end)
    |> Enum.count(fn {flight_id, flight} -> revive(flight_id, flight) end)
  end

  # El registro de Horde es distribuido: si no hay entrada, el vuelo no tiene
  # proceso en ningún nodo del cluster.
  defp orphan?(flight_id) do
    Horde.Registry.lookup(LevantarVuelo.Registry, flight_id) == []
  end

  defp revive(flight_id, %Flight{} = flight) do
    # start_child y no FlightServer.create/1: la copia ya está, y create/1
    # escribiría la copia inicial con la época {0, :alta}, que el fencing
    # rechaza.
    case Horde.DynamicSupervisor.start_child(
           LevantarVuelo.DynamicSupervisor,
           {FlightServer, Flight.attrs(flight)}
         ) do
      {:ok, _pid} ->
        Logger.info("Reviver: vuelo #{flight_id} revivido desde la copia")
        true

      # Otro nodo lo revivió primero, o el vuelo estaba vivo sin registrar
      :ignore ->
        false

      {:error, {:already_started, _pid}} ->
        false

      {:error, reason} ->
        Logger.warning("Reviver: no se pudo revivir #{flight_id}: #{inspect(reason)}")
        false
    end
  end

  defp revive(_flight_id, _no_es_un_flight), do: false
end
