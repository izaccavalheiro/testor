defmodule Testor.AgentCommands.Views do
  @moduledoc """
  The agents as the dashboard's Machines panel, the API (`/api/v1/agents/cleanup`,
  `/api/v1/agents/restart`) and the MCP tools (`list_agents`, `restart_agent`) show them: each
  agent's cleanup and restart (`Testor.AgentCommands`) and, for the agents waiting for work now,
  their machines (`Testor.Jobs.queue/0`).
  """
  alias Testor.{AgentCommands, Jobs}

  @doc ~S(`%{name => %{"requestedAt", "takenAt", "result", "restart", "machines"}}`.)
  def agents do
    state = AgentCommands.state()
    waiting = Enum.group_by(Jobs.queue()["agents"], &(&1["name"] |> String.split("/") |> hd()))
    blank = %{"requestedAt" => state["all"], "takenAt" => nil, "result" => nil, "restart" => nil}

    restart_all =
      state["restartAll"] && Map.merge(state["restartAll"], %{"takenAt" => nil, "state" => "asked"})

    known = Map.new(waiting, fn {name, _} -> {name, %{blank | "restart" => restart_all}} end)

    known
    |> Map.merge(state["agents"])
    |> Map.new(fn {name, entry} ->
      machines =
        for m <- Map.get(waiting, name, []),
            do: Map.take(m, ["name", "labels", "seenAt", "busy", "slots", "overloaded"])

      {name, Map.put(entry, "machines", machines)}
    end)
  end

  @doc """
  Asks for a restart from request `params` (`"agent"` or `"all": true`, `"update"`) on behalf of
  `by`: `{:ok, answer}` or `{:error, message}`.
  """
  def restart(params, by) do
    all = params["all"] == true
    agent = params["agent"]
    update = params["update"] == true

    cond do
      not all and not is_binary(agent) -> {:error, "name an agent or \"all\": true"}
      is_binary(agent) and not Testor.Auth.valid_name?(agent) -> {:error, "bad agent name"}
      not is_nil(params["update"]) and not is_boolean(params["update"]) -> {:error, "update is true or false"}
      true -> {:ok, ask(if(all, do: :all, else: agent), update, by)}
    end
  end

  defp ask(target, update, by) do
    AgentCommands.request_restart(target, update)

    Testor.Audit.record("restart_requested", %{
      "by" => by,
      "agent" => if(target == :all, do: nil, else: target),
      "all" => target == :all,
      "update" => update
    })

    name = if target == :all, do: "all", else: target

    %{
      "agents" => name,
      "update" => update,
      "waiting" => if(target == :all, do: nil, else: waiting?(target)),
      "note" =>
        "the agent restarts the next time it asks for work with no job running (within about a " <>
          "minute when idle); it shows as back once it asks again from its new process"
    }
  end

  defp waiting?(name),
    do: Enum.any?(Jobs.queue()["agents"], &(&1["name"] |> String.split("/") |> hd() == name))
end
