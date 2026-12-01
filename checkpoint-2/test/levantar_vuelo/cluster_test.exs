defmodule LevantarVuelo.ClusterTest do
  # Tests multi-nodo: cada test levanta su propio cluster de 3 VMs con
  # TestCluster. Son más lentos que el resto (unos segundos cada uno).
  use ExUnit.Case, async: false

  alias LevantarVuelo.{
    Alert,
    AlertIndex,
    Flight,
    FlightServer,
    Metrics,
    ReplicaKeeper,
    ReplicaStore,
    TestCluster
  }

  alias LevantarVuelo.TestCluster.Listener

  @moduletag :cluster
  @moduletag timeout: 120_000

  setup do
    peers = TestCluster.start(3)
    on_exit(fn -> Enum.each(peers, fn {peer, _} -> TestCluster.stop(peer) end) end)
    {:ok, peers: peers}
  end

  test "el vuelo sobrevive a la caída de su nodo con todas las compras", %{peers: peers} do
    [{p1, _} | _] = peers
    id = create_flight(p1, %{window: 2, aisle: 2, middle: 2})

    {:ok, "r1"} = TestCluster.call(p1, FlightServer, :reserve, [id, "u1", "r1"])

    {:ok, asientos} =
      TestCluster.call(p1, FlightServer, :assign_seats, [id, "r1", [:window, :aisle]])

    # Se cae el nodo donde vive el vuelo
    {:ok, %{node: primary, epoch: 1}} = TestCluster.call(p1, FlightServer, :location, [id])
    {dead, _} = List.keyfind(peers, primary, 1)
    TestCluster.stop(dead)

    # Otro nodo lo levanta desde las réplicas: misma compra y época nueva
    {survivor, _} = Enum.find(peers, fn {_, node} -> node != primary end)

    flight =
      eventually(fn ->
        case TestCluster.call(survivor, FlightServer, :get, [id]) do
          {:ok, flight} -> flight
          _ -> nil
        end
      end)

    assert flight.reservations["r1"].status == :confirmed
    assert flight.reservations["r1"].seats == asientos
    assert flight.available == %{window: 1, aisle: 1, middle: 2}

    assert {:ok, %{epoch: 2, node: new_primary}} =
             TestCluster.call(survivor, FlightServer, :location, [id])

    assert new_primary != primary
  end

  test "con un solo nodo vivo no se confirma nada (CP)", %{peers: peers} do
    [{p1, _}, {p2, _}, {p3, _}] = peers
    id = create_flight(p1, %{window: 2, aisle: 2, middle: 2})
    {:ok, "r1"} = TestCluster.call(p1, FlightServer, :reserve, [id, "u1", "r1"])

    TestCluster.stop(p2)
    TestCluster.stop(p3)

    # Esté donde esté el vuelo, una escritura con un solo nodo no llega a quórum
    eventually(fn ->
      TestCluster.call(p1, FlightServer, :reserve, [id, "u2", "r2"]) == {:error, :no_quorum}
    end)
  end

  test "una alerta creada en un nodo se ve desde los otros", %{peers: peers} do
    [{p1, _}, _, {p3, _}] = peers

    alert =
      Alert.new(%{
        id: "a1",
        user_id: "u1",
        origin: "EZE",
        destination: "MAD",
        date: nil,
        month: nil
      })

    {:ok, _} = TestCluster.call(p1, AlertIndex, :add, [alert])

    vuelo = %{origin: "EZE", destination: "MAD", departs_at: ~U[2026-12-20 22:00:00Z]}

    eventually(fn ->
      TestCluster.call(p3, AlertIndex, :matching_users, [vuelo]) == {:ok, ["u1"]}
    end)
  end

  test "el aviso llega al usuario conectado a otro nodo que el del vuelo", %{peers: peers} do
    [{p1, _} | _] = peers
    id = create_flight(p1, %{window: 1, aisle: 0, middle: 0})
    {:ok, %{node: primary}} = TestCluster.call(p1, FlightServer, :location, [id])

    # El usuario escucha desde un nodo distinto al del vuelo
    {listener, _} = Enum.find(peers, fn {_, node} -> node != primary end)
    :ok = TestCluster.call(listener, Listener, :start, ["u1"])

    # Compra el único asiento: el vuelo se agota y avisa desde su nodo
    {:ok, "r1"} = TestCluster.call(p1, FlightServer, :reserve, [id, "u1", "r1"])
    {:ok, _} = TestCluster.call(p1, FlightServer, :assign_seats, [id, "r1", [:window]])

    eventually(fn ->
      {:flight_closed, id, :sold_out} in TestCluster.call(listener, Listener, :received, ["u1"])
    end)
  end

  # Re-replicación (ReplicaKeeper). Antes, un nodo que volvía de una caída
  # quedaba sin copias hasta la próxima escritura de cada vuelo; si en ese
  # lapso se caía otro nodo, se podía perder lo último confirmado.
  test "un nodo que vuelve recibe las copias sin que el vuelo cambie", %{peers: peers} do
    [{p1, _}, _, _] = peers
    id = create_flight(p1, %{window: 2, aisle: 2, middle: 2})

    {:ok, "r1"} = TestCluster.call(p1, FlightServer, :reserve, [id, "u1", "r1"])
    {:ok, _} = TestCluster.call(p1, FlightServer, :assign_seats, [id, "r1", [:window]])

    {:ok, %{node: primary, replicas: replicas, version: 2}} =
      TestCluster.call(p1, FlightServer, :location, [id])

    assert length(replicas) == 3

    # Se cae un nodo que tiene copia, que no sea el primario (para que el vuelo no migre)
    [replica_node | _] = replicas -- [primary]
    TestCluster.stop(List.keyfind(peers, replica_node, 1) |> elem(0))
    survivor = List.keyfind(peers, primary, 1) |> elem(0)

    # El primario sigue ahí (no migró) y sigue confirmando escrituras con 2 nodos
    assert {:ok, "r2"} = TestCluster.call(survivor, FlightServer, :reserve, [id, "u2", "r2"])
    assert {:ok, _} = TestCluster.call(survivor, FlightServer, :location, [id])

    # Vuelve con su mismo nombre, y con el ReplicaStore vacío (nada en memoria
    # sobrevive a la caída). El keeper de alguno de los otros le manda la copia.
    {revived, _} = TestCluster.restart(replica_node, peers)

    # El keeper corre cada 5 s. Para no esperar, se lo dispara a mano en los
    # nodos vivos que tienen la copia (en producción lo hace su timer).
    alive_peers = Enum.reject(peers, fn {_peer, n} -> n == replica_node end)

    eventually(fn ->
      for {peer, _} <- alive_peers, do: TestCluster.call(peer, ReplicaKeeper, :check, [])
      has_copy?(revived, id)
    end)

    # Lo que recibió es lo último confirmado: las dos compras están (la segunda
    # se hizo con 2 nodos, después de la caída), con la versión 3.
    #
    # La época no se fija: el reinicio del nodo cambia la membresía de Horde y
    # eso puede bajar el proceso del vuelo, que el keeper revive (y revivir
    # sube la época, como cualquier failover). Lo que importa es que no se
    # perdió nada: misma versión y las dos compras.
    {{_epoch, version}, copy} =
      TestCluster.call(revived, LevantarVuelo.ReplicaStore, :copies, []) |> Map.fetch!(id)

    assert version == 3
    assert copy.reservations["r1"].status == :confirmed
    assert copy.reservations["r2"].status == :pending

    # Y el vuelo sigue atendido. Si Horde lo bajó en el reajuste, el keeper lo
    # revive desde la copia; sin eso el vuelo quedaba huérfano (503 y después
    # 404 para siempre) en ~1 de cada 2 reinicios.
    #
    # Se le dispara el paso a mano, como arriba: en los tests el timer del
    # keeper está apagado (ver config/config.exs), porque un paso automático en
    # el medio de otro test revive vuelos que ese test necesita sin proceso.
    eventually(fn ->
      for {peer, _} <- alive_peers, do: TestCluster.call(peer, ReplicaKeeper, :check, [])
      match?({:ok, %{version: 3}}, TestCluster.call(survivor, FlightServer, :location, [id]))
    end)
  end

  # El otro caso del plan: entra un nodo nuevo (escalar de 3 a 4) y pasa a ser
  # uno de los 3 destinos de algunos vuelos, sin tener sus copias.
  test "un nodo nuevo recibe las copias de los vuelos de los que pasa a ser réplica", %{
    peers: peers
  } do
    [{p1, _} | _] = peers
    # Varios vuelos: con rendezvous hashing, el nodo nuevo pasa a ser uno de los
    # 3 destinos de una parte de ellos (con 4 nodos y factor 3, tres cuartos)
    ids = for _ <- 1..20, do: create_flight(p1, %{window: 2, aisle: 2, middle: 2}, wait?: false)
    Process.sleep(1_000)

    Enum.each(
      ids,
      &({:ok, "r1"} = TestCluster.call(p1, FlightServer, :reserve, [&1, "u1", "r1"]))
    )

    {extra, extra_node} = TestCluster.add(peers)
    on_exit(fn -> TestCluster.stop(extra) end)

    nodes = [extra_node | Enum.map(peers, &elem(&1, 1))]
    expected = Enum.filter(ids, &(extra_node in LevantarVuelo.Replicas.nodes_for(&1, nodes)))

    # Si fuera 0 el test no probaría nada: con 20 vuelos es prácticamente imposible
    assert length(expected) >= 3

    eventually(fn ->
      for {peer, _} <- peers, do: TestCluster.call(peer, ReplicaKeeper, :check, [])
      copies = TestCluster.call(extra, LevantarVuelo.ReplicaStore, :copies, [])
      Enum.all?(expected, &Map.has_key?(copies, &1))
    end)
  end

  # El otro lado del keeper: cuando no falta nada, no tiene que hacer nada.
  # Antes reenviaba todas las copias en cada paso sin mirar qué tenía cada
  # destino: loggeaba "copias completadas" cada 5 s en un cluster sano, movía
  # el Flight entero por la red y contaba esas escrituras en
  # levantar_replication_writes_total.
  test "con las copias completas el keeper no escribe nada", %{peers: peers} do
    [{p1, _} | _] = peers
    id = create_flight(p1, %{window: 2, aisle: 2, middle: 2})
    {:ok, "r1"} = TestCluster.call(p1, FlightServer, :reserve, [id, "u1", "r1"])

    # Una primera pasada completa lo que pudiera faltar
    eventually(fn ->
      Enum.all?(peers, fn {peer, _} ->
        TestCluster.call(peer, ReplicaKeeper, :check, []) == {0, 0}
      end)
    end)

    escrituras = fn ->
      for {peer, _} <- peers,
          do: TestCluster.call(peer, Metrics, :get, [:replication_writes, [result: "ok"]])
    end

    antes = escrituras.()

    # Nada cambió desde la pasada anterior: no hay nada que completar
    for {peer, _} <- peers do
      assert TestCluster.call(peer, ReplicaKeeper, :check, []) == {0, 0}
    end

    assert escrituras.() == antes
  end

  # El límite que documenta tradeoffs.md, ahora acotado: un vuelo tiene su copia
  # en las réplicas pero ningún proceso lo atiende (huérfano). Antes los nodos
  # con copia respondían 503 para siempre y el cliente reintentaba algo que no
  # volvía; ahora 503 durante el plazo y después 404.
  #
  # El huérfano se fabrica de forma determinista: se escribe la copia en los
  # ReplicaStore de los supervivientes y nunca se arranca un proceso. Es el
  # mismo estado final que deja la caída real (el nodo se cae antes de que
  # Horde la anuncie), sin depender de ganarle esa carrera al sync_interval.
  #
  # El plazo es por nodo: cada nodo cuenta desde su primer pedido que no
  # encuentra proceso. Por eso el test fija un solo superviviente.
  test "un vuelo huérfano pasa de 503 a 404 al vencer el plazo", %{peers: peers} do
    [{p1, _} | _] = peers
    id = "fl_huerfano_#{System.unique_integer([:positive])}"

    # Copia en todos los nodos, como la deja una escritura confirmada...
    attrs = flight_attrs(id)

    {:ok, _} =
      TestCluster.call(p1, ReplicaStore, :replicate, [nodes(peers), id, {1, 0}, Flight.new(attrs)])

    # ...pero ningún proceso para ese vuelo, en ningún nodo
    for {peer, _} <- peers do
      assert TestCluster.call(peer, Horde.Registry, :lookup, [LevantarVuelo.Registry, id]) == []
    end

    # No es un id inventado: la copia existe. Mientras está dentro del plazo, 503.
    assert {:error, :no_quorum} = TestCluster.call(p1, FlightServer, :get, [id])

    # Al vencer el plazo (2 s en los peers de test), 404: reintentar no sirve
    Process.sleep(2_500)
    assert {:error, :not_found} = TestCluster.call(p1, FlightServer, :get, [id])

    assert {:error, :not_found} =
             TestCluster.call(p1, FlightServer, :reserve, [id, "u1", "r1"])
  end

  # ---------------------------------------------------------------------------
  # Membresía de Horde (ClusterMembership)
  #
  # Reemplaza a `members: :auto`, que tenía una carrera: al reconectar un nodo,
  # un NodeListener armaba la lista de miembros antes de ver a todos y expulsaba
  # a un nodo vivo, y con él las claves de sus vuelos (issue #9).
  # ---------------------------------------------------------------------------

  defp horde_members(peer) do
    TestCluster.call(peer, Horde.Cluster, :members, [LevantarVuelo.Registry])
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort()
  end

  test "al formar el cluster, todos los nodos ven a todos como miembros de Horde", %{peers: peers} do
    expected = nodes(peers) |> Enum.sort()

    eventually(fn ->
      Enum.all?(peers, fn {peer, _} -> horde_members(peer) == expected end)
    end)
  end

  test "un nodo que se cae sigue siendo miembro durante el plazo y después sale", %{peers: peers} do
    [{p1, _}, {p2, _}, {p3, dead}] = peers
    expected = nodes(peers) |> Enum.sort()
    eventually(fn -> horde_members(p1) == expected end)

    TestCluster.stop(p3)

    # El :nodedown les llega a los otros cuando el kernel lo detecta (puede
    # tardar más que el plazo). Esperamos a que el nodo ya no esté conectado
    # y recién ahí miramos la lista: tiene que seguir estando, dentro del plazo.
    eventually(fn -> dead not in TestCluster.call(p1, Node, :list, [[]]) end)
    assert dead in horde_members(p1), "lo expulsó antes de que venza el plazo"
    assert dead in horde_members(p2)

    # Y de verdad sale cuando vence
    eventually(fn -> dead not in horde_members(p1) and dead not in horde_members(p2) end)
  end

  test "al volver un nodo, ningún nodo lo expulsa de la lista", %{peers: peers} do
    [{p1, _}, {p2, _}, {p3, dead}] = peers
    expected = nodes(peers) |> Enum.sort()
    eventually(fn -> horde_members(p1) == expected end)

    # Se cae y vuelve antes de que venza el plazo (como un reinicio de réplica)
    TestCluster.stop(p3)
    Process.sleep(100)
    {revived, _} = TestCluster.restart(dead, peers)

    # En ningún momento dejó de estar: ni en los que quedaron, ni en el que volvió
    for {peer, _} <- [{p1, nil}, {p2, nil}, {revived, nil}] do
      assert dead in horde_members(peer), "expulsado en #{inspect(peer)}"
    end

    eventually(fn ->
      Enum.all?([{p1, nil}, {p2, nil}, {revived, nil}], fn {peer, _} -> horde_members(peer) == expected end)
    end)
  end

  defp nodes(peers), do: Enum.map(peers, &elem(&1, 1))

  defp flight_attrs(id) do
    %{
      id: id,
      airline: "AR",
      aircraft_type: "Boeing 737",
      origin: "EZE",
      destination: "MAD",
      departs_at: ~U[2026-12-20 22:00:00Z],
      offer_ends_at: ~U[2099-01-01 00:00:00Z],
      capacity: %{window: 2, aisle: 2, middle: 2}
    }
  end

  defp has_copy?(peer, id) do
    TestCluster.call(peer, LevantarVuelo.ReplicaStore, :copies, []) |> Map.has_key?(id)
  end

  # Crea el vuelo desde el peer dado. Horde elige en qué nodo vive.
  #
  # Espera un segundo antes de devolver: Horde le cuenta a los otros nodos qué
  # procesos tiene cada 100 ms, y si el nodo del vuelo se cae antes, los demás
  # no saben que existía y nadie lo reinicia (límite aceptado, ver
  # docs/tradeoffs.md). Sin la espera, los tests que matan nodos fallan seguido.
  defp create_flight(peer, capacity, opts \\ []) do
    id = "fl_cluster_#{System.unique_integer([:positive])}"
    attrs = %{flight_attrs(id) | capacity: capacity}

    {:ok, _} =
      TestCluster.call(peer, Horde.DynamicSupervisor, :start_child, [
        LevantarVuelo.DynamicSupervisor,
        {FlightServer, attrs}
      ])

    # Varios vuelos seguidos esperan una sola vez al final (opts wait?: false)
    if Keyword.get(opts, :wait?, true), do: Process.sleep(1_000)
    id
  end

  # Reintenta `fun` cada 100 ms hasta que devuelva algo truthy (o 20 s).
  #
  # 20 s y no 10: estos tests levantan VMs de verdad, y en la suite completa
  # las del test anterior todavía se están apagando mientras arrancan las de
  # este, compitiendo por CPU. Con 10 s el test de CP fallaba 1 de cada 3
  # corridas por tiempo, no por una falla del sistema (verificado: aislado,
  # el mismo escenario da :no_quorum sostenido desde el primer segundo).
  defp eventually(fun, tries \\ 200) do
    case fun.() do
      result when result not in [nil, false] ->
        result

      _ when tries > 0 ->
        Process.sleep(100)
        eventually(fun, tries - 1)

      other ->
        flunk("no se cumplió a tiempo, último resultado: #{inspect(other)}")
    end
  end
end
