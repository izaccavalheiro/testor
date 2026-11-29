defmodule Testor.Nodes do
  @moduledoc """
  Device stats of the machines agents run on (`runner/device.ps1`, started by `agent.ps1`), in
  the shape `Testor.Device` keeps for testor's own machine: `static`, the latest `sample` and a
  history of points for the dashboard's sparklines. A node is named by its agent user.

  An agent sends `PUT /api/v1/agent/device` with `static` (at its start, then hourly, and when
  the answer has `"static": true`: testor has none, after a restart) and a `sample`; the
  answer says how to sample next: full every #{3} s while someone watches the
  dashboard, light every #{15} s otherwise, as `Testor.Device` does here. A sample's `jobs`
  map the jobs running there (by job id) to their process tree's CPU and memory.

  Kept in memory: after a restart a node shows again with its next report. A node that has not
  reported for #{120} s is `online: false`; one silent for a day is forgotten.

  Publishes `node_device` (`%{"node", "sample", "point"}`) and `node_static`
  (`%{"node", "static"}`) on "global".
  """
  use GenServer
  alias Testor.Events

  @history 360
  @watched_ms 3_000
  @idle_ms 15_000
  @online_s 120
  @forget_s 86_400

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Records what node `name` reports (`static`, `sample`, both optional) and answers how it
  should sample next: `%{"full" => bool, "intervalMs" => ms}`.
  """
  def report(name, params) when is_binary(name) and is_map(params),
    do: GenServer.call(__MODULE__, {:report, name, params})

  @doc "Every node: name, static, sample, when it was last seen and whether it is online."
  def list, do: GenServer.call(__MODULE__, :list)

  @doc "A node's `%{static, sample, history}` (oldest point first), or nil."
  def get(name), do: GenServer.call(__MODULE__, {:get, name})

  @doc "Every node's `%{static, sample, history, seenAt, online}`, by name: the dashboard's snapshot."
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)

  @doc false
  # Tests: forget every node, or make one's last report `seconds` older.
  def reset, do: GenServer.call(__MODULE__, :reset)
  def age(name, seconds), do: GenServer.call(__MODULE__, {:age, name, seconds})

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:report, name, params}, _from, nodes) do
    now = System.os_time(:second)
    node = Map.get(nodes, name, %{static: nil, sample: nil, history: [], seen: now})

    node =
      case params["static"] do
        %{} = static ->
          static = Map.put(static, "type", "static")
          Events.broadcast("global", "node_static", %{"node" => name, "static" => static})
          %{node | static: static}

        _ ->
          node
      end

    node =
      case params["sample"] do
        %{} = sample ->
          sample = sample |> Map.put("type", "sample") |> merge_light(node.sample)
          point = point(sample, node.static)
          Events.broadcast("global", "node_device", %{"node" => name, "sample" => sample, "point" => point})
          %{node | sample: sample, history: Enum.take([point | node.history], @history)}

        _ ->
          node
      end

    nodes = nodes |> Map.put(name, %{node | seen: now}) |> forget(now)
    watched = Events.subscribers("global") > 0
    answer = %{"full" => watched, "intervalMs" => if(watched, do: @watched_ms, else: @idle_ms)}
    # Without its static (testor restarted since the agent sent it), the next report brings it.
    answer = if node.static, do: answer, else: Map.put(answer, "static", true)
    {:reply, answer, nodes}
  end

  def handle_call(:reset, _from, _nodes), do: {:reply, :ok, %{}}

  def handle_call({:age, name, seconds}, _from, nodes),
    do: {:reply, :ok, Map.update!(nodes, name, &%{&1 | seen: &1.seen - seconds})}

  def handle_call(:list, _from, nodes) do
    now = System.os_time(:second)
    nodes = forget(nodes, now)

    list =
      for {name, node} <- Enum.sort_by(nodes, &elem(&1, 0)),
          do: Map.merge(%{"name" => name, "static" => node.static, "sample" => node.sample}, seen(node, now))

    {:reply, list, nodes}
  end

  def handle_call({:get, name}, _from, nodes) do
    reply =
      case nodes[name] do
        nil -> nil
        node -> view(node, System.os_time(:second))
      end

    {:reply, reply, nodes}
  end

  def handle_call(:snapshot, _from, nodes) do
    now = System.os_time(:second)
    nodes = forget(nodes, now)
    {:reply, Map.new(nodes, fn {name, node} -> {name, view(node, now)} end), nodes}
  end

  defp view(node, now) do
    Map.merge(
      %{"static" => node.static, "sample" => node.sample, "history" => Enum.reverse(node.history)},
      seen(node, now)
    )
  end

  defp seen(node, now) do
    %{
      "seenAt" => node.seen |> DateTime.from_unix!() |> DateTime.to_iso8601(),
      "online" => now - node.seen <= @online_s
    }
  end

  defp forget(nodes, now), do: Map.reject(nodes, fn {_, node} -> now - node.seen > @forget_s end)

  @doc """
  A light sample keeps the last full sample's GPU, volumes, battery, processes and runs, marked
  with when they were read (`fullAt`).
  """
  def merge_light(%{"full" => true} = sample, _prev), do: Map.put(sample, "fullAt", sample["at"])

  def merge_light(sample, %{} = prev),
    do: Map.merge(Map.take(prev, ~w(gpu volumes battery top runs jobs handles fullAt)), sample)

  def merge_light(sample, nil), do: sample

  @doc "A sample's point in the history: CPU, memory, GPU, disk and network."
  def point(sample, static) do
    total = dig(static, ["memory", "total"])
    available = dig(sample, ["memory", "available"])
    network = if is_list(sample["network"]), do: Enum.filter(sample["network"], &is_map/1), else: []

    %{
      "t" => sample["at"],
      "cpu" => if(is_number(sample["cpu"]), do: sample["cpu"]),
      "mem" =>
        if(is_number(total) and is_number(available) and total > 0,
          do: Float.round(100 * (1 - available / total), 1)
        ),
      "gpu" => if(sample["full"], do: dig(sample, ["gpu", "util"])),
      "diskRead" => dig(sample, ["disk", "read"]),
      "diskWrite" => dig(sample, ["disk", "write"]),
      "diskActive" => dig(sample, ["disk", "active"]),
      "netRx" => network |> Enum.map(&num(&1["rx"])) |> Enum.sum(),
      "netTx" => network |> Enum.map(&num(&1["tx"])) |> Enum.sum()
    }
  end

  # What an agent sends is checked as it is read: a value where a map should be is nil.
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_value, _keys), do: nil

  defp num(n) when is_number(n), do: n
  defp num(_), do: 0
end
