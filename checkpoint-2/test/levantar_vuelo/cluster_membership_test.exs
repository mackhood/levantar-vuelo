defmodule LevantarVuelo.ClusterMembershipTest do
  # La lógica de la membresía, sin cluster: qué se expulsa, cuándo, y quién
  # fija la lista. Los nodos se simulan mandando :nodeup / :nodedown a mano.
  # Lo que se verifica es siempre lo que HORDE tiene: es la lista que importa.
  use ExUnit.Case, async: false

  alias LevantarVuelo.ClusterMembership

  # Un Registry de Horde y una membresía aparte: los de la app los arranca la
  # Application y no los queremos pisar.
  @registry LevantarVuelo.TestRegistry
  @membership LevantarVuelo.TestMembership
  @otro :"otro@h"

  setup do
    start_supervised!({Horde.Registry, name: @registry, keys: :unique})
    :ok
  end

  defp start_membership(opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:clusters, [@registry])
      |> Keyword.put_new(:name, @membership)
      |> Keyword.put_new(:leave_grace_ms, 1_000)

    start_supervised!({ClusterMembership, opts})
    Process.sleep(30)
  end

  defp members, do: Horde.Cluster.members(@registry) |> Enum.map(&elem(&1, 1)) |> Enum.sort()

  # ---------------------------------------------------------------------------
  # La lista inicial
  # ---------------------------------------------------------------------------

  test "al arrancar, el único miembro es este nodo" do
    start_membership()
    assert members() == [node()]
  end

  test "un nodo que se conecta entra como miembro" do
    start_membership()
    send(@membership, {:nodeup, @otro, [node_type: :visible]})
    Process.sleep(30)
    assert @otro in members()
  end

  # ---------------------------------------------------------------------------
  # Quién fija la lista
  # ---------------------------------------------------------------------------

  test "leader/1 es el de menor phash2, y siempre el mismo para los mismos nodos" do
    nodes = [:"a@h", :"b@h", :"c@h", :"d@h"]
    assert ClusterMembership.leader(nodes) == ClusterMembership.leader(Enum.shuffle(nodes))
    assert ClusterMembership.leader(nodes) in nodes
  end

  test "leader/1 con un solo nodo no explota" do
    assert ClusterMembership.leader([:"solo@h"]) == :"solo@h"
  end

  # ---------------------------------------------------------------------------
  # El plazo: nadie se expulsa rápido
  # ---------------------------------------------------------------------------

  test "un nodo que se cayó hace menos del plazo sigue siendo miembro" do
    start_membership(leave_grace_ms: 1_000)
    send(@membership, {:nodeup, @otro, [node_type: :visible]})
    Process.sleep(30)
    assert @otro in members()

    send(@membership, {:nodedown, @otro, [node_type: :visible]})
    Process.sleep(30)

    # Sigue siendo miembro: no pasó el plazo
    assert @otro in members()
  end

  test "un nodo que se cayó hace más del plazo sale de la lista" do
    start_membership(leave_grace_ms: 60)
    send(@membership, {:nodeup, @otro, [node_type: :visible]})
    Process.sleep(30)
    assert @otro in members()

    send(@membership, {:nodedown, @otro, [node_type: :visible]})
    # Pasa el plazo (y de más: el timer lo saca solo)
    Process.sleep(250)

    refute @otro in members()
    assert members() == [node()]
  end

  test "si el nodo vuelve dentro del plazo, nunca salió de la lista" do
    # El caso del issue #9: un nodo se reinicia. nodedown y nodeup llegan
    # casi juntos. Nunca debe salir de la lista.
    start_membership(leave_grace_ms: 1_000)
    send(@membership, {:nodeup, @otro, [node_type: :visible]})
    Process.sleep(30)
    assert @otro in members()

    send(@membership, {:nodedown, @otro, [node_type: :visible]})
    Process.sleep(10)
    # Vuelve antes de que venza el plazo
    send(@membership, {:nodeup, @otro, [node_type: :visible]})
    Process.sleep(30)

    assert @otro in members()
    # Y aunque pase el plazo entero, sigue: el nodeup canceló la cuenta
    Process.sleep(1_100)
    assert @otro in members()
  end

  test "la carrera del :auto: un nodeup con vista incompleta no expulsa a nadie" do
    # Tres nodos. lv1 recibe el nodeup de lv3 pero todavía no ve a lv2.
    # Con :auto, lv1 armaba [lv1, lv3] y expulsaba a lv2. Acá lv2 está en
    # `miembros` (entró por su nodeup) y no hubo nodedown: sigue.
    lv2 = :"lv2@h"
    lv3 = :"lv3@h"
    start_membership(leave_grace_ms: 1_000)

    send(@membership, {:nodeup, lv2, [node_type: :visible]})
    send(@membership, {:nodeup, lv3, [node_type: :visible]})
    Process.sleep(30)
    assert Enum.sort(members()) == Enum.sort([node(), lv2, lv3])

    # Otro nodeup de lv3 (llega dos veces): no cambia nada, no expulsa a lv2
    send(@membership, {:nodeup, lv3, [node_type: :visible]})
    Process.sleep(30)

    assert Enum.sort(members()) == Enum.sort([node(), lv2, lv3])
  end
end
