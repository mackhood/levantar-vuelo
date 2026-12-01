defmodule LevantarVuelo.ClusterMembership do
  @moduledoc """
  Decide quiénes son los miembros del cluster de Horde y se lo dice al
  `Horde.Registry` y al `Horde.DynamicSupervisor`.

  Reemplaza a `members: :auto`. Con `:auto`, cada nodo tiene un
  `Horde.NodeListener` que, en cada `:nodeup` o `:nodedown`, arma la lista de
  miembros con lo que ve **en ese instante** y llama `Horde.Cluster.set_members/2`.
  Ese llamado expulsa a todo nodo que no esté en la lista, y expulsar a un
  miembro hace que el registro borre todas las claves que ese miembro registró.

  Cuando un nodo vuelve, los demás reciben su `:nodeup` en momentos distintos.
  El que arma la lista antes de ver a todos expulsa a un nodo **vivo**, y con él
  las claves de sus vuelos. El `FlightServer` sigue corriendo pero queda
  invisible en el registro (issue #9).

  La regla que lo evita: **ningún nodo vivo sale de la lista, salvo por un
  `:nodedown` que venció el plazo.** Se implementa con tres piezas:

    * **La lista es acumulativa.** Un nodo entra cuando se lo ve conectar
      (`:nodeup`) y recién sale cuando se confirmó caído: llegó su
      `:nodedown` y pasó `@leave_grace_ms` sin volver. Nunca se recalcula
      "desde lo que veo ahora": durante una reconexión esa vista está
      incompleta, y es justo lo que le pasaba a `:auto`.
    * **Al fijar, se aplica la unión** de esa lista con la que Horde ya
      tiene (menos los vencidos). Así, un nodo que Horde tiene y este nodo
      todavía no vio no se cae por culpa de este nodo. En el arranque cada
      nodo ve a los demás en distinto orden; sin la unión, el primero en
      fijar dejaría fuera a los que todavía no vio.
    * **Un solo nodo fija.** La membresía se propaga por CRDT, así que
      alcanza con que un nodo la fije: el de menor `phash2` entre los
      miembros. Se compara contra lo que Horde tiene ahora, no contra un
      recuerdo, porque la lista la puede haber fijado el líder anterior.

  El costo es que el failover de un nodo caído de verdad espera el plazo.
  Ese nodo queda como miembro esos segundos: es lo mismo que pasaba con
  `:auto` entre el `:nodedown` y el `set_members`, solo que acá la ventana es
  explícita y se puede configurar (`:membership_leave_grace_ms`).
  """
  use GenServer

  require Logger

  @default_clusters [LevantarVuelo.Registry, LevantarVuelo.DynamicSupervisor]
  @default_leave_grace_ms 3_000

  @doc """
  Arranca la membresía. `opts` puede traer `:name` (por defecto este módulo),
  `:leave_grace_ms` (los tests lo bajan para no esperar) y `:clusters` (los
  procesos de Horde a los que fijar miembros; por defecto el Registry y el
  DynamicSupervisor de la app).
  """
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Los nodos que este nodo considera miembros ahora mismo."
  def members(name \\ __MODULE__) do
    GenServer.call(name, :members)
  end

  @doc "El nodo que fija la lista, dado un conjunto de nodos. Es el de menor `phash2`."
  def leader(nodes) do
    # El nodo como segundo término de la tupla desempata: phash2 puede repetirse.
    nodes
    |> Enum.map(&{{:erlang.phash2({__MODULE__, &1}), &1}, &1})
    |> Enum.min()
    |> elem(1)
  end

  # ---------------------------------------------------------------------------
  # Callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    grace = Keyword.get(opts, :leave_grace_ms, leave_grace_ms())
    clusters = Keyword.get(opts, :clusters, @default_clusters)

    # Solo los nodos visibles: un nodo de diagnóstico conectado con `--hidden`
    # no es miembro (igual que con `members: :auto`).
    :net_kernel.monitor_nodes(true, node_type: :visible)

    # Si ya había nodos conectados al arrancar, son miembros de entrada.
    ya_conectados = Node.list(:visible) |> MapSet.new()

    state = %{
      grace: grace,
      clusters: clusters,
      # Miembros confirmados: entra con :nodeup, sale con :nodedown + plazo.
      miembros: MapSet.put(ya_conectados, node()),
      # cuándo se dejó de ver a cada nodo que era miembro
      caidos: %{},
      timer: nil
    }

    {:ok, state, {:continue, :reconcile}}
  end

  @impl true
  def handle_continue(:reconcile, state) do
    {:noreply, reconcile(state)}
  end

  @impl true
  def handle_call(:members, _from, state) do
    {:reply, MapSet.to_list(state.miembros) |> Enum.sort(), state}
  end

  # El tercer elemento es una keyword list: `[node_type: :visible]` (y no el
  # átomo `:visible`, que es lo que parece por la documentación).
  @impl true
  def handle_info({:nodeup, node, [node_type: :visible]}, state) do
    # Entra como miembro y, si estaba contando como caído, se corta la cuenta.
    miembros = MapSet.put(state.miembros, node)

    {:noreply,
     reconcile(%{state | miembros: miembros, caidos: Map.delete(state.caidos, node)})}
  end

  def handle_info({:nodedown, node, [node_type: :visible]}, state) do
    # No se saca acá: se anota cuándo se dejó de verlo y se decide con el plazo.
    {:noreply, reconcile(%{state | caidos: Map.put(state.caidos, node, now())})}
  end

  def handle_info({:nodeup, _node, _type}, state), do: {:noreply, state}

  def handle_info({:nodedown, _node, _type}, state), do: {:noreply, state}

  def handle_info(:expire, state) do
    {:noreply, reconcile(%{state | timer: nil})}
  end

  @impl true
  def terminate(_reason, state) do
    cancel(state)
    :ok
  end

  # ---------------------------------------------------------------------------
  # La decisión
  # ---------------------------------------------------------------------------

  # Devuelve {hay que fijarla?, nodos, caídos vigentes}.
  defp decide(state) do
    t = now()

    {vencidos, vigentes} =
      Enum.split_with(state.caidos, fn {_n, seen} -> t - seen >= state.grace end)

    vencidos = MapSet.new(vencidos, &elem(&1, 0))
    vigentes = Map.new(vigentes)

    # La lista que se aplica: la unión de `miembros` y de lo que Horde ya
    # tiene, menos los vencidos. Ver el moduledoc.
    nodes =
      MapSet.union(state.miembros, horde_nodes(state))
      |> MapSet.difference(vencidos)
      |> MapSet.to_list()
      |> Enum.sort()

    needs_apply =
      leader(nodes) == node() and
        not Enum.all?(state.clusters, fn c -> horde_tiene?(c, nodes) end)

    {needs_apply, nodes, vigentes, vencidos}
  end

  defp reconcile(state) do
    {needs_apply, nodes, vigentes, vencidos} = decide(state)

    # Los vencidos se olvidan: salen de `miembros`. Si vuelven, su :nodeup
    # los re-suma.
    miembros = MapSet.union(state.miembros, MapSet.new(nodes)) |> MapSet.difference(vencidos)

    state = %{state | caidos: vigentes, miembros: miembros}

    state =
      if needs_apply do
        apply_members(state, nodes)
        state
      else
        state
      end

    arm(state)
  end

  defp apply_members(state, nodes) do
    for cluster <- state.clusters do
      :ok = Horde.Cluster.set_members(cluster, Enum.map(nodes, &{cluster, &1}))
    end

    Logger.info(
      "ClusterMembership: miembros de Horde fijados: " <>
        Enum.join(Enum.map(nodes, &short/1), ", ")
    )
  end

  # Vuelve a mirar cuando venza el caído más próximo, para sacarlo a tiempo.
  defp arm(state) do
    cancel(state)

    timer =
      if state.caidos == %{} do
        nil
      else
        {_node, seen} = Enum.min_by(state.caidos, fn {_k, v} -> v end)
        wait = max(state.grace - (now() - seen), 0)
        Process.send_after(self(), :expire, wait)
      end

    %{state | timer: timer}
  end

  defp cancel(%{timer: t}) when is_reference(t), do: Process.cancel_timer(t)
  defp cancel(_state), do: :ok

  # Nodos que Horde tiene ahora (en cualquiera de los clusters).
  defp horde_nodes(state) do
    Enum.flat_map(state.clusters, fn c ->
      case Horde.Cluster.members(c) do
        list when is_list(list) -> Enum.map(list, &elem(&1, 1))
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  defp horde_tiene?(cluster, nodes) do
    case Horde.Cluster.members(cluster) do
      list when is_list(list) -> Enum.sort(Enum.map(list, &elem(&1, 1))) == nodes
      _ -> false
    end
  end

  defp short(node) do
    node |> Atom.to_string() |> String.split("@") |> hd()
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp leave_grace_ms do
    Application.get_env(:levantar_vuelo, :membership_leave_grace_ms, @default_leave_grace_ms)
  end
end
