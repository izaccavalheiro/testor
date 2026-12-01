defmodule Testor.Load do
  @moduledoc """
  Whether an agent's machine is overloaded (has too little CPU free), so the queue hands its next
  job to another agent (`Testor.Jobs`): `execution.overload` in config.json, by default a CPU at
  65% (35% free); `null` turns it off.

      {"execution": {"overload": {"cpu": 65, "memory": 90, "seconds": 60}}}

  A machine is overloaded when, over the last `seconds` (60), its CPU averaged `cpu` percent or
  more, or its memory in use did `memory` percent or more (either may be left out). The points
  are the device history the dashboard draws: testor's own machine (`Testor.Device`) for an agent
  on it (the host it names as its `instance` is testor's), the node it reports (`Testor.Nodes`)
  for an agent elsewhere. An agent with no recent points is not overloaded.
  """
  alias Testor.{Config, Device, Nodes, Views}

  @doc "The overload settings in force, or nil when off."
  def settings do
    case Config.retention()["execution"]["overload"] do
      %{} = s -> if number(s["cpu"]) || number(s["memory"]), do: s
      _ -> nil
    end
  end

  @doc """
  `{true, load}` when `agent`'s machine is overloaded, `{false, load}` otherwise; `load` is
  `%{"cpu", "memory"}` (averages, nil without points), or nil when the check is off.
  """
  def check(agent, instance) do
    case settings() do
      nil ->
        {false, nil}

      s ->
        load = average(history(agent, instance), s["seconds"] || 60)
        over = above?(load["cpu"], s["cpu"]) or above?(load["memory"], s["memory"])
        {over, load}
    end
  end

  # A node's history when the agent reports one; testor's own when it runs on testor's machine.
  defp history(agent, instance) do
    case Nodes.get(agent) do
      %{"history" => history} ->
        history

      nil ->
        local = Views.host() |> String.downcase()

        # The lease names it <agent>/<host>: the host is what counts.
        host = if is_binary(instance), do: instance |> String.split("/") |> List.last() |> String.downcase()

        if host == local,
          do: Device.snapshot()["history"],
          else: []
    end
  end

  @doc false
  # The average CPU and memory of the points of the last `seconds`.
  def average(points, seconds) do
    since = DateTime.add(DateTime.utc_now(), -seconds, :second)

    recent =
      for %{"t" => t} = point <- points || [],
          {:ok, at, _} <- [DateTime.from_iso8601("#{t}")],
          DateTime.compare(at, since) != :lt,
          do: point

    %{"cpu" => mean(recent, "cpu"), "memory" => mean(recent, "mem")}
  end

  defp mean(points, key) do
    case for(p <- points, is_number(p[key]), do: p[key]) do
      [] -> nil
      values -> Float.round(Enum.sum(values) / length(values) * 1.0, 1)
    end
  end

  defp above?(value, limit), do: is_number(value) and is_number(limit) and value >= limit

  defp number(n), do: is_number(n) and n > 0
end
