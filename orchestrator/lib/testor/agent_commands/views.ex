defmodule Testor.AgentCommands.Views do
  @moduledoc """
  The agents as the dashboard's Machines panel, the API (`/api/v1/agents/cleanup`,
  `/api/v1/agents/restart`) and the MCP tools (`list_agents`, `restart_agent`) show them: each
  agent's cleanup and restart (`Testor.AgentCommands`) and, for the agents waiting for work now,
  their machines (`Testor.Jobs.queue/0`).
  """
  alias Testor.{AgentCommands, Jobs}

  @doc """
  `%{name => %{"requestedAt", "takenAt", "result", "restart", "machines"}}`; a restart still
  asked says how many jobs the agent runs (`"running"`): it restarts once they end, taking no
  new one meanwhile (`Testor.AgentCommands.draining/0`).
  """
  def agents do
    state = AgentCommands.state()
    queue = Jobs.queue()
    waiting = Enum.group_by(queue["agents"], &user/1)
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

      {name, entry |> Map.put("machines", machines) |> running(name, queue["jobs"])}
    end)
  end

  defp running(%{"restart" => %{"state" => "asked"} = restart} = entry, name, jobs),
    do: %{entry | "restart" => Map.put(restart, "running", running_jobs(name, jobs))}

  defp running(entry, _name, _jobs), do: entry

  defp running_jobs(name, jobs), do: Enum.count(jobs, &(&1["agent"] == name and &1["status"] != "queued"))

  defp user(agent), do: agent["name"] |> String.split("/") |> hd()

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
    queue = Jobs.queue()

    %{
      "agents" => name,
      "update" => update,
      "waiting" => if(target == :all, do: nil, else: Enum.any?(queue["agents"], &(user(&1) == target))),
      "running" => if(target == :all, do: nil, else: running_jobs(target, queue["jobs"])),
      "note" =>
        "the agent takes no new job, lets the ones it runs end, then restarts (within about a " <>
          "minute once idle); it shows as back once it asks again from its new process"
    }
  end
end
