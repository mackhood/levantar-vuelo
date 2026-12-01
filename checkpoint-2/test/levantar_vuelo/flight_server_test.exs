defmodule LevantarVuelo.FlightServerTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.{FlightServer, Notifier, ReplicaStore}

  # Atributos base para arrancar un FlightServer en los tests
  defp vuelo_attrs(id) do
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

  # setup corre antes de cada test. Usamos un ID único por test para que
  # los tests no choquen entre sí en el Registry (que ya arrancó la Application).
  setup context do
    id = "fl_#{context.test |> to_string() |> :erlang.phash2()}"
    start_supervised!({FlightServer, vuelo_attrs(id)})
    {:ok, flight_id: id}
  end

  test "get devuelve el estado del vuelo", %{flight_id: id} do
    {:ok, flight} = FlightServer.get(id)
    assert flight.id == id
    assert flight.status == :open
    assert flight.available == %{window: 1, aisle: 1, middle: 0}
  end

  # Antes GenServer.call hacía exit (:noproc) y tiraba abajo al que llamaba
  test "las operaciones sobre un vuelo que no existe devuelven :not_found" do
    assert {:error, :not_found} = FlightServer.get("no-existe")
    assert {:error, :not_found} = FlightServer.reserve("no-existe", "u1", "r1")
    assert {:error, :not_found} = FlightServer.assign_seats("no-existe", "r1", [:window])
  end

  test "reserve agrega una reserva pendiente", %{flight_id: id} do
    {:ok, "r1"} = FlightServer.reserve(id, "usuario_1", "r1")
    {:ok, flight} = FlightServer.get(id)
    assert flight.reservations["r1"].status == :pending
  end

  test "assign_seats confirma la reserva y descuenta stock", %{flight_id: id} do
    FlightServer.reserve(id, "u1", "r1")
    {:ok, assigned} = FlightServer.assign_seats(id, "r1", [:window])

    assert :window in assigned

    {:ok, flight} = FlightServer.get(id)
    assert flight.reservations["r1"].status == :confirmed
    assert flight.available.window == 0
  end

  test "assign_seats devuelve error si no hay disponibilidad", %{flight_id: id} do
    FlightServer.reserve(id, "u1", "r1")
    FlightServer.reserve(id, "u2", "r2")

    FlightServer.assign_seats(id, "r1", [:window])

    assert {:error, :unavailable, disponibilidad} =
             FlightServer.assign_seats(id, "r2", [:window])

    assert disponibilidad.window == 0
  end

  test "escenario A/B/C completo a través del proceso", %{flight_id: id} do
    Notifier.subscribe("A")
    FlightServer.reserve(id, "A", "rA")
    FlightServer.reserve(id, "B", "rB")

    {:ok, _} = FlightServer.assign_seats(id, "rB", [:window])

    FlightServer.reserve(id, "C", "rC")

    assert {:error, :unavailable, _} = FlightServer.assign_seats(id, "rA", [:window])

    {:ok, assigned} = FlightServer.assign_seats(id, "rC", [:any])
    assert :aisle in assigned

    {:ok, flight} = FlightServer.get(id)
    assert {:closed, :sold_out} = flight.status
    assert flight.reservations["rA"].status == :cancelled

    # A tenía una reserva: se entera de que el vuelo se agotó
    assert_receive {:notification, {:flight_closed, ^id, :sold_out}}
  end

  test "el vuelo se cierra cuando vence el tiempo de oferta" do
    Notifier.subscribe("u1")

    start_supervised!(
      {FlightServer,
       %{vuelo_attrs("fl_expira") | offer_ends_at: DateTime.add(DateTime.utc_now(), 50, :millisecond)}},
      id: :fl_expira
    )

    FlightServer.reserve("fl_expira", "u1", "r1")
    Process.sleep(150)

    {:ok, flight} = FlightServer.get("fl_expira")
    assert {:closed, :expired} = flight.status
    assert flight.reservations["r1"].status == :cancelled
    assert_receive {:notification, {:flight_closed, "fl_expira", :expired}}
  end

  describe "réplica" do
    test "si el proceso se cae, al reiniciarse recupera el estado y sube la época", %{flight_id: id} do
      {:ok, "r1"} = FlightServer.reserve(id, "u1", "r1")
      {:ok, _} = FlightServer.assign_seats(id, "r1", [:window])

      pid = whereis(id)
      assert :sys.get_state(pid).epoch == 1

      # El supervisor de ExUnit lo reinicia, igual que haría Horde
      Process.exit(pid, :kill)
      new_pid = wait_restart(id, pid)

      {:ok, flight} = FlightServer.get(id)
      assert flight.reservations["r1"].status == :confirmed
      assert flight.available.window == 0
      assert :sys.get_state(new_pid).epoch == 2
    end

    test "un primario viejo no confirma nada y se retira (fencing)" do
      id = "fl_fencing"
      start_supervised!({FlightServer, vuelo_attrs(id)}, id: :fl_fencing, restart: :transient)
      pid = whereis(id)
      ref = Process.monitor(pid)

      # El reclamo del vuelo corre en handle_continue, después de init. Un pedido
      # cualquiera espera a que termine.
      {:ok, _} = FlightServer.get(id)

      # Otro primario (época 2) reclama el vuelo, como pasaría después de una partición
      {:ok, {{1, version}, flight}} = ReplicaStore.fetch_latest([node()], id)
      {:ok, _} = ReplicaStore.replicate([node()], id, {2, version}, flight)

      assert FlightServer.reserve(id, "u1", "r1") == {:error, :stale_epoch}
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :stale_epoch}}

      {:ok, {{2, ^version}, flight}} = ReplicaStore.fetch_latest([node()], id)
      assert flight.reservations == %{}
    end
  end

  describe "métricas" do
    setup do
      LevantarVuelo.Metrics.reset()
      :ok
    end

    test "cada operación sobre el vuelo se cuenta por operación y resultado", %{flight_id: id} do
      m = LevantarVuelo.Metrics
      {:ok, _} = FlightServer.get(id)
      {:ok, _} = FlightServer.reserve(id, "u1", "r1")
      {:ok, _} = FlightServer.assign_seats(id, "r1", [:window])

      assert m.get(:flight_operations, flight_id: id, op: "get", result: "ok") == 1
      assert m.get(:flight_operations, flight_id: id, op: "reserve", result: "ok") == 1
      assert m.get(:flight_operations, flight_id: id, op: "assign_seats", result: "ok") == 1
    end

    test "un error de negocio se cuenta como error, no como ok", %{flight_id: id} do
      m = LevantarVuelo.Metrics
      # Una reserva que no existe es un error de negocio (422), no una falla
      assert {:error, :reservation_not_found} = FlightServer.assign_seats(id, "r_inex", [:window])

      assert m.get(:flight_operations, flight_id: id, op: "assign_seats", result: "error") == 1
      assert m.get(:flight_operations, flight_id: id, op: "assign_seats", result: "ok") == 0
    end

    test "un vuelo que se agota se cuenta como cerrado por sold_out", %{flight_id: id} do
      m = LevantarVuelo.Metrics
      # El vuelo tiene 1 window y 1 aisle: hay que ocupar los dos para agotarlo
      FlightServer.reserve(id, "u1", "r1")
      FlightServer.reserve(id, "u2", "r2")
      {:ok, _} = FlightServer.assign_seats(id, "r1", [:window])
      {:ok, _} = FlightServer.assign_seats(id, "r2", [:aisle])

      assert m.get(:flights_closed, reason: "sold_out") == 1
    end

    test "un vuelo que vence se cuenta como cerrado por expired" do
      start_supervised!(
        {FlightServer,
         %{vuelo_attrs("fl_metrica_expira") | offer_ends_at: DateTime.add(DateTime.utc_now(), 50, :millisecond)}},
        id: :fl_metrica_expira
      )

      Process.sleep(150)

      assert LevantarVuelo.Metrics.get(:flights_closed, reason: "expired") == 1
    end

    test "una escritura confirmada en réplicas se cuenta como ok", %{flight_id: id} do
      {:ok, _} = FlightServer.reserve(id, "u1", "r1")
      assert LevantarVuelo.Metrics.get(:replication_writes, result: "ok") >= 1
      assert LevantarVuelo.Metrics.get(:replication_writes, result: "no_quorum") == 0
    end

    # Sin esto, las series de cada vuelo quedan en ETS y en /metrics para
    # siempre: los contadores por vuelo no se reutilizan nunca.
    test "cuando el proceso del vuelo termina, sus series se borran" do
      m = LevantarVuelo.Metrics
      id = "fl_metrica_poda"
      {:ok, pid} = FlightServer.start_link(vuelo_attrs(id))

      {:ok, _} = FlightServer.get(id)
      assert m.get(:flight_operations, flight_id: id, op: "get", result: "ok") == 1

      # Una baja ordenada: es la que pasa cuando el vuelo se retira por fencing
      # porque otro nodo quedó primario (ahí cuenta el nodo nuevo, no este).
      :ok = GenServer.stop(pid)

      assert m.get(:flight_operations, flight_id: id, op: "get", result: "ok") == 0
    end
  end

  describe "límite de mailbox" do
    setup do
      previous = Application.get_env(:levantar_vuelo, :flight_max_mailbox)
      Application.put_env(:levantar_vuelo, :flight_max_mailbox, 5)
      on_exit(fn -> Application.put_env(:levantar_vuelo, :flight_max_mailbox, previous) end)
    end

    test "con el mailbox saturado contesta :overloaded enseguida", %{flight_id: id} do
      {:ok, _} = FlightServer.get(id)
      pid = whereis(id)

      # Lo frenamos para que los pedidos se acumulen en el mailbox
      :sys.suspend(pid)
      tasks = for _ <- 1..20, do: Task.async(fn -> FlightServer.get(id) end)
      wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 20} end)
      :sys.resume(pid)

      results = Task.await_many(tasks)
      # Los primeros encuentran la cola llena y se rechazan; los últimos se atienden
      assert Enum.count(results, &match?({:error, :overloaded}, &1)) > 0
      assert Enum.count(results, &match?({:ok, _}, &1)) > 0
    end
  end

  # ---------------------------------------------------------------------------
  # Vuelo huérfano: copia en las réplicas, pero ningún proceso que lo atienda.
  #
  # Puede pasar si el nodo se cae antes de que Horde le cuente a los demás que
  # arrancó ese vuelo: nadie lo reinicia. Antes respondía 503 ("reintentá")
  # para siempre en los nodos con copia, y el cliente reintentaba algo que no
  # iba a volver. Ahora hay un plazo: 503 mientras dure, 404 después.
  #
  # Un vuelo que se está recuperando de verdad (proceso vivo, sin quórum) no
  # pasa por acá: ese sigue respondiendo 503 sin límite, que es correcto.
  # ---------------------------------------------------------------------------
  describe "vuelo huérfano" do
    setup context do
      id = "fl_huerfano_#{context.test |> to_string() |> :erlang.phash2()}"
      on_exit(fn -> ReplicaStore.note_attended(id) end)
      {:ok, huerfano: id}
    end

    # La copia que deja un vuelo que existió: lo suficiente para que este nodo
    # sepa que el id no es inventado. Un átomo alcanza, salvo donde el
    # proceso nuevo tenga que adoptarla (ahí hace falta un Flight de verdad).
    defp con_copia(id, flight \\ :copia) do
      {:ok, _} = ReplicaStore.replicate([node()], id, {1, 0}, flight)
    end

    # Cada operación sobre un vuelo sin proceso tarda ~325 ms (call/3 reintenta
    # 3 veces cada 100 ms, por la propagación de Horde). Por eso cada test hace
    # la menor cantidad posible: las tres operaciones comparten el camino.
    test "sin copia local responde :not_found enseguida", %{huerfano: id} do
      assert {:error, :not_found} = FlightServer.get(id)
      # Y ese id no dejó plazo corriendo
      refute ReplicaStore.unattended?(id)
    end

    test "con copia local y dentro del plazo responde :no_quorum en las tres operaciones", %{
      huerfano: id
    } do
      con_copia(id)

      # Las tres pasan por el mismo camino (not_found_or_recovering/1)
      assert {:error, :no_quorum} = FlightServer.get(id)
      assert {:error, :no_quorum} = FlightServer.reserve(id, "u1", "r1")
      assert {:error, :no_quorum} = FlightServer.assign_seats(id, "r1", [:window])
    end

    test "un pedido repetido no reinicia el plazo", %{huerfano: id} do
      con_copia(id)
      assert {:error, :no_quorum} = FlightServer.get(id)
      ReplicaStore.backdate_unattended(id, 60_000)

      # El cliente insiste: sigue vencido, no arranca de nuevo. Dos pedidos
      # separados: el segundo tiene que encontrar el plazo ya vencido igual.
      assert {:error, :not_found} = FlightServer.get(id)
      assert ReplicaStore.note_unattended(id) == :expired
    end

    test "vencido el plazo responde :not_found", %{huerfano: id} do
      con_copia(id)
      assert {:error, :no_quorum} = FlightServer.get(id)
      ReplicaStore.backdate_unattended(id, 60_000)
      assert {:error, :not_found} = FlightServer.get(id)
      # Y una escritura igual: no solo las lecturas
      assert {:error, :not_found} = FlightServer.reserve(id, "u1", "r1")
    end

    # Si el vuelo vuelve (Alguien lo relanzó), el próximo pedido lo atiende y el
    # plazo se limpia: no queda un 404 pegado a un vuelo que ya vive.
    test "si el vuelo vuelve a tener proceso, vuelve a responder", %{huerfano: id} do
      # La copia tiene que ser un Flight de verdad: el proceso nuevo la adopta
      # al recuperarse (arranca con el estado de la réplica, no de cero).
      con_copia(id, LevantarVuelo.Flight.new(vuelo_attrs(id)))

      # Vencido el plazo: 404. Después arranca el proceso (como cuando Horde
      # lo relanza): tiene que atender normal, no seguir en 404.
      ReplicaStore.note_unattended(id)
      ReplicaStore.backdate_unattended(id, 60_000)
      assert {:error, :not_found} = FlightServer.get(id)

      start_supervised!({FlightServer, vuelo_attrs(id)}, id: :fl_huerfano_vuelve)
      assert {:ok, %LevantarVuelo.Flight{id: ^id}} = FlightServer.get(id)
      refute ReplicaStore.unattended?(id)
    end

    # El caso CP no se toca: un proceso vivo que no consiguió quórum sigue
    # respondiendo 503 por más que pase el plazo. Ese 503 sale de su propio
    # proceso (handle_request con flight: nil), no del camino del huérfano, así
    # que ni registra plazo ni lo consulta. Acá se prueba la parte que se puede
    # ver en un solo nodo: que un vuelo vivo nunca registra plazo. El 503
    # sostenido sin quórum lo cubre el test de cluster "con un solo nodo vivo
    # no se confirma nada (CP)".
    test "un vuelo vivo nunca registra plazo de huérfano", %{flight_id: vivo} do
      # El vuelo del setup está vivo y atiende normal, muchas veces
      for _ <- 1..5, do: assert({:ok, _} = FlightServer.get(vivo))
      assert ReplicaStore.unattended?(vivo) == false
      # Y no tiene plazo corriendo aunque pase el tiempo
      Process.sleep(50)
      assert ReplicaStore.unattended?(vivo) == false
    end
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries > 0 -> Process.sleep(10); wait_until(fun, tries - 1)
    end
  end

  defp whereis(id) do
    [{pid, _}] = Horde.Registry.lookup(LevantarVuelo.Registry, id)
    pid
  end

  # Espera a que el vuelo tenga un proceso distinto de old_pid
  defp wait_restart(id, old_pid, tries \\ 100) do
    case Horde.Registry.lookup(LevantarVuelo.Registry, id) do
      [{pid, _}] when pid != old_pid ->
        pid

      _ when tries > 0 ->
        Process.sleep(10)
        wait_restart(id, old_pid, tries - 1)
    end
  end
  # Issue #9: el Horde.Registry puede perder la entrada de un proceso vivo al
  # reconectarse un nodo. El ReplicaKeeper levanta un primario nuevo (que sí se
  # registra) y el viejo quedaba colgado para siempre: nadie puede alcanzarlo,
  # así que nunca intenta escribir y el fencing nunca lo retira.
  describe "el registro dejó de apuntarme" do
    test "si apunta a otro proceso vivo, me retiro" do
      id = "fl_reemplazado_#{System.unique_integer([:positive])}"
      {:ok, viejo} = GenServer.start(FlightServer, vuelo_attrs(id))
      otro = start_supervised!({FlightServer, vuelo_attrs(id)}, id: :otro_primario)

      assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == [{otro, nil}]
      assert Process.alive?(viejo)

      # Lo que hace su timer cada @name_check_ms
      send(viejo, :check_name)
      ref = Process.monitor(viejo)
      assert_receive {:DOWN, ^ref, :process, ^viejo, {:shutdown, :replaced}}, 2_000
    end

    test "si el registro contesta vacío NO me retiro: puedo ser el único vivo" do
      id = "fl_sin_registro_#{System.unique_integer([:positive])}"
      {:ok, solo} = GenServer.start(FlightServer, vuelo_attrs(id))

      assert Horde.Registry.lookup(LevantarVuelo.Registry, id) == []

      send(solo, :check_name)
      Process.sleep(200)
      assert Process.alive?(solo), "apagarlo dejaría el vuelo sin nadie (es el estado del #9)"

      GenServer.stop(solo)
    end
  end
end
