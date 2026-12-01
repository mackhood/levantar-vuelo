defmodule LevantarVuelo.ReplicaStoreTest do
  use ExUnit.Case, async: true

  alias LevantarVuelo.ReplicaStore

  # El ReplicaStore ya está corriendo (lo levantó la Application). En los tests
  # hay un solo nodo, con factor y quórums de 1 (config/config.exs). El
  # contenido de la copia no le importa al ReplicaStore: usamos átomos.
  setup context do
    {:ok, id: "rs_#{:erlang.phash2(context.test)}", nodes: [node()]}
  end

  test "un vuelo que nadie tiene se lee como nil", %{id: id, nodes: nodes} do
    assert ReplicaStore.fetch_latest(nodes, id) == {:ok, nil}
  end

  test "guarda la copia y devuelve la más nueva", %{id: id, nodes: nodes} do
    assert {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 1}, :v1)
    assert {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 2}, :v2)
    assert ReplicaStore.fetch_latest(nodes, id) == {:ok, {{1, 2}, :v2}}
  end

  test "una época nueva gana aunque tenga una versión menor", %{id: id, nodes: nodes} do
    {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 5}, :viejo)
    assert {:ok, _} = ReplicaStore.replicate(nodes, id, {2, 3}, :nuevo)
    assert ReplicaStore.fetch_latest(nodes, id) == {:ok, {{2, 3}, :nuevo}}
  end

  test "rechaza escrituras de una época vieja (fencing)", %{id: id, nodes: nodes} do
    {:ok, _} = ReplicaStore.replicate(nodes, id, {2, 0}, :primario_nuevo)
    assert {:error, :stale_epoch} = ReplicaStore.replicate(nodes, id, {1, 9}, :primario_viejo)
    assert ReplicaStore.fetch_latest(nodes, id) == {:ok, {{2, 0}, :primario_nuevo}}
  end

  test "una copia repetida o más vieja de la misma época no pisa la que hay", %{id: id, nodes: nodes} do
    {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 3}, :v3)
    assert {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 3}, :v3)
    assert {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 2}, :v2)
    assert ReplicaStore.fetch_latest(nodes, id) == {:ok, {{1, 3}, :v3}}
  end

  # Es lo que muestra GET /flights/:id/location como réplicas
  test "devuelve qué nodos guardaron la copia", %{id: id} do
    assert ReplicaStore.replicate([node(), :"nadie@ningun-lado"], id, {1, 1}, :v1) == {:ok, [node()]}
  end

  test "si no contestan suficientes nodos no confirma ni lee", %{id: id} do
    nadie = [:"nadie@ningun-lado"]
    assert ReplicaStore.replicate(nadie, id, {1, 1}, :v1) == {:error, :no_quorum}
    assert ReplicaStore.fetch_latest(nadie, id) == {:error, :no_quorum}
  end

  # Preguntas de una sola clave. Existen para no traer el mapa entero (que trae
  # cada vuelo con sus reservas) a quien solo necesita un dato: has?/1 está en
  # el camino de cada 404 y count/0 en cada scrape de /metrics.
  describe "consultas que no copian el mapa" do
    test "has? dice si este nodo guarda la copia", %{id: id, nodes: nodes} do
      refute ReplicaStore.has?(id)
      {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 1}, :v1)
      assert ReplicaStore.has?(id)
    end

    test "count cuenta las copias de este nodo", %{id: id, nodes: nodes} do
      antes = ReplicaStore.count()
      {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 1}, :v1)
      assert ReplicaStore.count() == antes + 1
    end

    test "stamps devuelve el sello de cada nodo que la tiene", %{id: id, nodes: nodes} do
      assert ReplicaStore.stamps(nodes, id) == %{}

      {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 7}, :v7)
      assert ReplicaStore.stamps(nodes, id) == %{node() => {1, 7}}

      # Un nodo que no contesta no aparece: para el keeper es "le falta"
      assert ReplicaStore.stamps([:"nadie@ningun-lado"], id) == %{}
    end
  end

  # ---------------------------------------------------------------------------
  # Vuelo sin proceso: el plazo del huérfano
  #
  # Un nodo que tiene la copia de un vuelo pero ningún proceso que lo atienda
  # responde 503 ("reintentá") durante un plazo, y después 404. Es lo que
  # distingue un vuelo que se está recuperando (vuelve en una fracción de
  # segundo) de un huérfano (nadie lo va a relanzar nunca).
  # ---------------------------------------------------------------------------

  # Mientras no se le avisa que el vuelo no tiene proceso, no hay plazo corriendo
  test "sin proceso registrado, unattended?/1 no está vencido", %{id: id} do
    refute ReplicaStore.unattended?(id)
  end

  # La primera vez que se avisa arranca el plazo; no está vencido de entrada
  test "el plazo arranca en el primer aviso y no vence de entrada", %{id: id} do
    {:ok, _} = ReplicaStore.replicate([node()], id, {1, 1}, :v1)
    assert ReplicaStore.note_unattended(id) == :within
    assert ReplicaStore.unattended?(id) == false
  end

  # Un aviso repetido no reinicia el plazo: si no, un cliente que insiste
  # mantendría el 503 vivo para siempre, que es justo lo que se quiere evitar
  test "un aviso repetido no reinicia el plazo", %{id: id} do
    {:ok, _} = ReplicaStore.replicate([node()], id, {1, 1}, :v1)
    assert ReplicaStore.note_unattended(id) == :within
    assert ReplicaStore.note_unattended(id) == :within
    # Forzamos el vencimiento retrotrayendo el instante inicial
    ReplicaStore.backdate_unattended(id, 60_000)
    assert ReplicaStore.note_unattended(id) == :expired
    assert ReplicaStore.unattended?(id) == true
  end

  # El plazo vence: el siguiente pedido ya puede responder 404
  test "vencido el plazo, unattended?/1 es true", %{id: id} do
    {:ok, _} = ReplicaStore.replicate([node()], id, {1, 1}, :v1)
    ReplicaStore.note_unattended(id)
    ReplicaStore.backdate_unattended(id, 60_000)
    assert ReplicaStore.unattended?(id) == true
  end

  # Si el vuelo vuelve a tener proceso (failover, o Horde lo relanzó), el
  # plazo se borra: la próxima vez que quede sin proceso arranca de cero
  test "cuando el vuelo vuelve, el plazo se borra", %{id: id} do
    {:ok, _} = ReplicaStore.replicate([node()], id, {1, 1}, :v1)
    ReplicaStore.note_unattended(id)
    ReplicaStore.backdate_unattended(id, 60_000)
    assert ReplicaStore.unattended?(id) == true

    assert ReplicaStore.note_attended(id) == :ok
    assert ReplicaStore.unattended?(id) == false
    assert ReplicaStore.note_unattended(id) == :within
  end

  # Sin copia local no hay plazo que corra: eso es un 404 directo
  test "sin copia local no hay plazo", %{id: id} do
    assert ReplicaStore.note_unattended(id) == :none
    assert ReplicaStore.unattended?(id) == false
  end

  # El caso de verdad es multi-nodo: el vuelo se recupera en OTRO nodo, así que
  # a este nodo no le llega ningún note_attended/1 (esa llamada es local, la
  # hace el FlightServer en el nodo donde arranca). Lo único que le llega es la
  # copia del primario nuevo, y esa escritura es prueba de que el vuelo está
  # atendido: tiene que borrar el plazo.
  #
  # Sin esto el plazo queda corriendo para siempre en este nodo y, pasado el
  # plazo, el próximo failover de ese vuelo se contesta 404 ("no existe") en
  # lugar de 503, por un vuelo que existe y está volviendo.
  test "la copia de un primario nuevo borra el plazo", %{id: id, nodes: nodes} do
    {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 1}, :v1)
    ReplicaStore.note_unattended(id)
    ReplicaStore.backdate_unattended(id, 60_000)
    assert ReplicaStore.unattended?(id) == true

    # Lo que hace recover/1 del primario nuevo: reclama el vuelo con época + 1
    {:ok, _} = ReplicaStore.replicate(nodes, id, {2, 1}, :v1)

    assert ReplicaStore.unattended?(id) == false
    assert ReplicaStore.note_unattended(id) == :within
  end

  # Una escritura común del primario (una reserva) también es prueba de vida
  test "una escritura del primario borra el plazo", %{id: id, nodes: nodes} do
    {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 1}, :v1)
    ReplicaStore.note_unattended(id)
    ReplicaStore.backdate_unattended(id, 60_000)

    {:ok, _} = ReplicaStore.replicate(nodes, id, {1, 2}, :v2)

    assert ReplicaStore.unattended?(id) == false
  end
end
