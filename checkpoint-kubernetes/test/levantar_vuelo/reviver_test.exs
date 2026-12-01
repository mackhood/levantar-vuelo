defmodule LevantarVuelo.ReviverTest do
  # El Reviver en un solo nodo. Lo que necesita varios nodos (que el vuelo
  # revivido reclame a quórum) está cubierto por cluster_test.exs.
  use ExUnit.Case, async: false

  alias LevantarVuelo.{Flight, FlightServer, ReplicaStore, Reviver}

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

  # Los vuelos de este archivo se bajan al final de cada test. Hace falta
  # bajarlos todos y no solo el del test: la copia se queda en el ReplicaStore,
  # así que el `check` del test siguiente volvería a revivir los anteriores.
  setup do
    on_exit(fn -> bajar_vuelos_del_modulo() end)
  end

  @prefijo "fl_reviver"

  defp bajar_vuelos_del_modulo do
    LevantarVuelo.Registry
    |> Horde.Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {id, _pid} -> is_binary(id) and String.starts_with?(id, @prefijo) end)
    |> Enum.each(fn {_id, pid} ->
      Horde.DynamicSupervisor.terminate_child(LevantarVuelo.DynamicSupervisor, pid)
    end)
  end

  # Un vuelo huérfano tiene sus datos en las réplicas y ningún proceso que los
  # atienda, así que la API contesta 404 para siempre. Pasa cuando Horde no lo
  # reinicia en ningún nodo (ver el límite "Vuelo huérfano" en tradeoffs.md).
  test "revive un vuelo que tiene copia y ningún proceso" do
    id = "#{@prefijo}_huerfano_#{System.unique_integer([:positive])}"

    # La copia tiene una compra confirmada: lo que se revive no puede arrancar
    # de cero, tiene que ser el último estado confirmado.
    {:ok, "r1", con_reserva} = Flight.reserve(Flight.new(attrs(id)), "u1", "r1")
    {:ok, _} = ReplicaStore.create([node()], id, con_reserva)

    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == []
    assert FlightServer.get(id) == {:error, :not_found}

    # El contador es de todo el nodo (puede haber copias de otros tests): lo
    # que importa es que este vuelo quedó atendido.
    assert Reviver.check() >= 1

    assert {:ok, revivido} = FlightServer.get(id)
    assert revivido.id == id
    assert revivido.aircraft_type == "Boeing 737"
    # El estado salió de la copia, no de los attrs
    assert Map.has_key?(revivido.reservations, "r1")
  end

  test "no revive un vuelo que ya tiene proceso" do
    id = "#{@prefijo}_vivo_#{System.unique_integer([:positive])}"
    {:ok, _} = ReplicaStore.create([node()], id, Flight.new(attrs(id)))
    pid = start_supervised!({FlightServer, attrs(id)})

    Reviver.check()

    # Sigue siendo el mismo proceso: no se levantó otro al lado
    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == [{pid, nil}]
    assert Process.alive?(pid)
  end

  # Revivir es seguro justamente porque el nombre es único en el registro
  # distribuido: dos nodos que lo intenten a la vez no crean dos primarios.
  test "revivir dos veces no arranca un segundo proceso" do
    id = "#{@prefijo}_doble_#{System.unique_integer([:positive])}"
    {:ok, _} = ReplicaStore.create([node()], id, Flight.new(attrs(id)))

    Reviver.check()
    [{pid, _}] = Horde.Registry.lookup(LevantarVuelo.Registry, id)

    Reviver.check()
    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == [{pid, nil}]
  end

  # Una entrada que solo tiene la promesa de época (la copia la borró drop/3
  # porque el nodo dejó de ser réplica) no es un vuelo para revivir
  test "una entrada sin copia no se revive" do
    id = "#{@prefijo}_sin_copia_#{System.unique_integer([:positive])}"
    {:ok, _} = ReplicaStore.create([node()], id, Flight.new(attrs(id)))
    ReplicaStore.drop([node()], id, {0, :alta})

    refute Map.has_key?(ReplicaStore.copies(), id)
    Reviver.check()
    assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == []
  end
end
