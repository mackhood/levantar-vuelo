defmodule LevantarVuelo.Site do
  @moduledoc """
  En qué sitio está cada nodo: la región principal o el sitio de contingencia.

  - **Principal:** los nodos que atienden el tráfico. Cada vuelo tiene ahí sus
    3 miembros que votan.
  - **Contingencia:** otro país. Recibe todos los cambios de cada vuelo como
    miembro que **no vota** (`non_voter` en `ra`): no cuenta para el quórum, así
    que no frena las ventas, y sirve para recuperarse si se pierde la región
    principal (ver `LevantarVuelo.Contingencia`).

  El sitio sale del nombre del nodo: los de contingencia se llaman
  `contingencia@<IP>` (lo arma docker/entrypoint.sh con `NODE_BASENAME`); el
  resto son de la región principal.
  """

  @dr_prefix "contingencia"

  @doc "El sitio de `node`: :principal o :contingencia."
  def of(node) do
    if node |> Atom.to_string() |> String.starts_with?(@dr_prefix),
      do: :contingencia,
      else: :principal
  end

  def local, do: of(node())

  @doc "Los nodos de la región principal entre `nodes` (por defecto, los conectados)."
  def main_nodes(nodes \\ all_nodes()), do: Enum.filter(nodes, &(of(&1) == :principal))

  @doc "Los nodos de contingencia entre `nodes` (por defecto, los conectados)."
  def dr_nodes(nodes \\ all_nodes()), do: Enum.filter(nodes, &(of(&1) == :contingencia))

  @doc """
  Los nodos de la región principal que el cluster **debería** tener, según el
  DNS que usa libcluster (el Service headless en Kubernetes, `app` en docker
  compose), y no los que este nodo ve. Devuelve `:unknown` si el DNS no
  contesta.

  Sirve para elegir dónde crear un vuelo (`Flights.create/1`). En una
  partición, cada lado ve solo sus nodos, pero el DNS les da a los dos la
  misma lista: así eligen los mismos 3 nodos y solo un lado puede juntar 2 de
  esos 3. Si cada lado eligiera entre los que ve, con 4 o más nodos los dos
  juntarían su mayoría y crearían dos grupos Raft del mismo vuelo
  (docs/tradeoffs.md, sección 22).

  Sin DNS configurado (tests, `mix run` local) son los nodos principales
  conectados, como antes. `lookup` es para los tests.
  """
  def expected_main_nodes(lookup \\ &dns_lookup/1) do
    case dns_config() do
      nil ->
        main_nodes()

      {query, basename} ->
        case lookup.(query) do
          [] -> :unknown
          ips -> ips |> Enum.map(&:"#{basename}@#{:inet.ntoa(&1)}") |> Enum.uniq() |> Enum.sort()
        end
    end
  end

  # La misma consulta que hace libcluster (Cluster.Strategy.DNSPoll)
  defp dns_lookup(query), do: :inet_res.lookup(String.to_charlist(query), :in, :a)

  defp dns_config do
    with [_ | _] = topologies <- Application.get_env(:levantar_vuelo, :cluster_topologies, []),
         config when is_list(config) <- get_in(topologies, [:dns, :config]),
         query when is_binary(query) <- config[:query] do
      {query, config[:node_basename] || "levantar"}
    else
      _ -> nil
    end
  end

  defp all_nodes, do: [node() | Node.list()]
end
