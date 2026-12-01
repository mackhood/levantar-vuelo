defmodule LevantarVuelo.ReplicaKeeperTest do
  # El keeper en un solo nodo: revivir huérfanos. Lo que necesita varios nodos
  # (completar copias que faltan) está en cluster_test.exs.
  use ExUnit.Case, async: false

  alias LevantarVuelo.{Flight, FlightServer, ReplicaKeeper, ReplicaStore}

  defp attrs(id) do
    %{
      id: id,
      airline: "Aerolineas Test",
      aircraft_type: "Boeing 737",
      origin: "EZE",
      destination: "MAD",
      departs_at: ~U[2026-12-20 22:00:00Z],
      offer_ends_at: ~U[2099-01-01 00:00:00Z],
      capacity: %{window: 1, aisle: 1, middle: 0}
    }
  end

  # Los vuelos de este archivo se apagan al final de cada test. Hace falta
  # apagarlos todos y no solo el del test: la copia se queda en el
  # ReplicaStore (un vuelo no se borra), así que el `check` del test siguiente
  # vuelve a revivir los de los anteriores. Si quedaran vivos, desajustan el
  # `levantar_flights_active` que mira metrics_test.
  setup do
    on_exit(fn -> apagar_vuelos_del_modulo() end)
  end

  @prefijos ["fl_huerfano", "fl_vivo_"]

  defp apagar_vuelos_del_modulo do
    LevantarVuelo.Registry
    |> Horde.Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {id, _pid} -> is_binary(id) and String.starts_with?(id, @prefijos) end)
    |> Enum.each(fn {_id, pid} ->
      Horde.DynamicSupervisor.terminate_child(LevantarVuelo.DynamicSupervisor, pid)
    end)
  end

  # Un vuelo huérfano tiene sus datos en las réplicas y ningún proceso que los
  # atienda, así que la API contesta 404 para siempre. Pasa cuando el nodo del
  # vuelo se cae antes de que Horde alcance a anunciar el proceso, y también
  # cuando se reinicia un nodo que solo tenía copias: en el reajuste de
  # membresía Horde puede bajar el proceso y no volver a levantarlo.
  test "revive un vuelo que tiene copia y ningún proceso" do
    id = "fl_huerfano_#{System.unique_integer([:positive])}"

    # La copia tiene una compra confirmada: lo que se revive no puede arrancar
    # de cero, tiene que ser el último estado confirmado.
    {:ok, "r1", con_reserva} = Flight.reserve(Flight.new(attrs(id)), "u1", "r1")
    {:ok, _} = ReplicaStore.replicate([node()], id, {1, 2}, con_reserva)

    # Sin proceso: mientras corre el plazo del huérfano es 503, después 404
    assert FlightServer.get(id) == {:error, :no_quorum}
    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == []

    # El contador es de todo el nodo (puede haber copias de otros tests): lo
    # que importa es que este vuelo quedó atendido.
    {_completadas, revividos} = ReplicaKeeper.check()
    assert revividos >= 1

    assert {:ok, revivido} = FlightServer.get(id)
    assert revivido.id == id
    assert revivido.aircraft_type == "Boeing 737"
    # El estado salió de la copia, no de los attrs
    assert Map.has_key?(revivido.reservations, "r1")
  end

  test "no revive un vuelo que ya tiene proceso" do
    id = "fl_vivo_#{System.unique_integer([:positive])}"
    {:ok, pid} = FlightServer.start_link(attrs(id))

    ReplicaKeeper.check()

    # Sigue siendo el mismo proceso: no se levantó otro al lado
    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == [{pid, nil}]
    assert Process.alive?(pid)
  end

  # Revivir es seguro justamente porque el nombre es único en el registro
  # distribuido: dos nodos que lo intenten a la vez no crean dos primarios.
  test "revivir dos veces no arranca un segundo proceso" do
    id = "fl_huerfano_doble_#{System.unique_integer([:positive])}"

    {:ok, _} = ReplicaStore.replicate([node()], id, {1, 1}, Flight.new(attrs(id)))

    ReplicaKeeper.check()
    [{pid, _}] = Horde.Registry.lookup(LevantarVuelo.Registry, id)

    ReplicaKeeper.check()
    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == [{pid, nil}]
  end
end
