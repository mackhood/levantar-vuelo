defmodule LevantarVuelo.CreationTest do
  @moduledoc """
  Dónde se crea un vuelo nuevo (Flights.creation_nodes/3) y de dónde salen los
  nodos esperados (Site.expected_main_nodes/1). Es la protección contra crear
  el mismo vuelo a los dos lados de una partición con 4 o más nodos.
  """
  use ExUnit.Case, async: false

  alias LevantarVuelo.{Flights, Site}

  # La config real: 3 miembros que votan (los tests de un nodo usan 1)
  setup do
    previous = Application.get_env(:levantar_vuelo, :replication)
    Application.put_env(:levantar_vuelo, :replication, Keyword.put(previous, :factor, 3))
    on_exit(fn -> Application.put_env(:levantar_vuelo, :replication, previous) end)
  end

  defp nodes(n), do: for(i <- 1..n, do: :"levantar@10.0.0.#{i}")

  defp ids, do: for(i <- 1..2_000, do: "V#{i}")

  # Todas las formas de partir los nodos en dos lados no vacíos
  defp partitions(all) do
    for size <- 1..(length(all) - 1),
        side <- combinations(all, size),
        do: {side, all -- side}
  end

  defp combinations(_list, 0), do: [[]]
  defp combinations([], _k), do: []
  defp combinations([h | t], k), do: for(c <- combinations(t, k - 1), do: [h | c]) ++ combinations(t, k)

  test "sin partición, el vuelo se crea en los 3 nodos que elige el hash" do
    all = nodes(4)
    assert {:ok, [_, _, _]} = Flights.creation_nodes("AR1", all, all)
  end

  for n <- [3, 4, 5, 6] do
    test "con #{n} nodos, en ninguna partición crean los dos lados" do
      all = nodes(unquote(n))

      for {a, b} <- partitions(all), id <- ids() do
        ok_a = match?({:ok, _}, Flights.creation_nodes(id, all, a))
        ok_b = match?({:ok, _}, Flights.creation_nodes(id, all, b))
        refute ok_a and ok_b, "#{id} se crea de los dos lados con #{inspect(a)} | #{inspect(b)}"
      end
    end
  end

  test "con 4 nodos partidos 2 y 2, cada vuelo lo crea exactamente un lado" do
    all = nodes(4)
    {a, b} = Enum.split(all, 2)

    for id <- ids() do
      ok_a = match?({:ok, _}, Flights.creation_nodes(id, all, a))
      ok_b = match?({:ok, _}, Flights.creation_nodes(id, all, b))
      assert ok_a != ok_b
    end
  end

  test "lo que pasaba antes: eligiendo entre los nodos visibles, crean los dos lados" do
    all = nodes(4)
    {a, b} = Enum.split(all, 2)
    assert {:ok, _} = Flights.creation_nodes("AR1", a, a)
    assert {:ok, _} = Flights.creation_nodes("AR1", b, b)
  end

  test "si no se sabe qué nodos debería haber (sin DNS), no se crea" do
    assert {:error, :no_quorum} = Flights.creation_nodes("AR1", :unknown, nodes(3))
  end

  describe "expected_main_nodes/1" do
    setup do
      previous = Application.get_env(:levantar_vuelo, :cluster_topologies)
      on_exit(fn -> Application.put_env(:levantar_vuelo, :cluster_topologies, previous || []) end)
    end

    test "sin DNS configurado son los nodos principales conectados" do
      Application.put_env(:levantar_vuelo, :cluster_topologies, [])
      assert Site.expected_main_nodes() == [node()]
    end

    test "con DNS, arma los nombres de nodo con las IPs, como libcluster" do
      Application.put_env(:levantar_vuelo, :cluster_topologies,
        dns: [strategy: Cluster.Strategy.DNSPoll, config: [query: "app", node_basename: "levantar"]]
      )

      lookup = fn "app" -> [{10, 0, 0, 2}, {10, 0, 0, 1}, {10, 0, 0, 2}] end
      assert Site.expected_main_nodes(lookup) == [:"levantar@10.0.0.1", :"levantar@10.0.0.2"]
    end

    test "si el DNS no contesta, no se sabe" do
      Application.put_env(:levantar_vuelo, :cluster_topologies,
        dns: [strategy: Cluster.Strategy.DNSPoll, config: [query: "app", node_basename: "levantar"]]
      )

      assert Site.expected_main_nodes(fn _ -> [] end) == :unknown
    end
  end
end
