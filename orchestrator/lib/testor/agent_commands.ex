defmodule Testor.AgentCommands do
  @moduledoc """
  Requests the dashboard (or the API, or an MCP client) sends agents, and what they answered:

    * `cleanup`: an agent deletes the workspaces of `<home>/workspaces` no job is using
      (`agent.ps1`, `Clear-Workspaces`) and answers with `POST /api/v1/agent/cleanup` (what it
      removed, the bytes freed), published as `agent_cleanup` on "global".
    * `restart`: an agent stops and starts again (`agent.ps1`, `Restart-Agent`); with `update`,
      it first replaces its scripts with testor's (checked against `Testor.Scripts.manifest/0`).
      It answers with `POST /api/v1/agent/restart` (the scripts it updated) just before it goes;
      it is back when it asks for commands again from a new process (its `boot` id changed).
      Each step is published as `agent_restart` on "global".

  While a restart waits for an agent, the agent drains: testor leases it no new job
  (`draining/0`), so it is idle, and restarts, once the jobs it runs end. Only agents that can
  restart drain: those that sent a `boot` id when they asked for commands.

  Either goes to one agent (a user name) or to all of them. An agent asks
  `GET /api/v1/agent/commands` while it waits for work (never during a job) and gets the requests
  made after the ones it last took. Kept in memory: a request no agent took before testor
  restarts is dropped.
  """
  use GenServer
  alias Testor.Events

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Asks `agent` (a user name), or every agent with `:all`, to clean up."
  def request_cleanup(agent), do: GenServer.call(__MODULE__, {:request, agent})

  @doc "Asks `agent`, or every agent with `:all`, to restart; `update` replaces its scripts first."
  def request_restart(agent, update),
    do: GenServer.call(__MODULE__, {:restart, agent, update == true})

  @doc """
  What `agent` should do now: `%{"cleanup" => true}`, `%{"restart" => %{"update" => bool}}`,
  both, or `%{}`. Taking a request marks it taken. `boot` identifies the agent's process (nil
  from agents older than restarts): the first new one after a restart marks the agent back.
  """
  def take(agent, boot \\ nil), do: GenServer.call(__MODULE__, {:take, agent, boot})

  @doc """
  The agents asked to restart that have not taken the request yet, among those that can restart
  (they sent a `boot` id): testor leases them no new job meanwhile.
  """
  def draining, do: GenServer.call(__MODULE__, :draining)

  @doc "Whether `agent` waits to restart (`draining/0`)."
  def draining?(agent), do: agent in draining()

  @doc "Records `agent`'s answer to a cleanup."
  def done(agent, result), do: GenServer.call(__MODULE__, {:done, agent, result})

  @doc "Records what `agent` said just before restarting (the scripts it updated, errors)."
  def restarting(agent, result), do: GenServer.call(__MODULE__, {:restarting, agent, result})

  @doc """
  Every agent's last requests and answers: `%{"all", "agents" => %{name => %{"requestedAt",
  "takenAt", "result", "restart"}}}`, `"restart"` being `%{"requestedAt", "update", "takenAt",
  "result", "backAt", "state"}` (state: `asked`, `restarting`, `back`) or nil.
  """
  def state, do: GenServer.call(__MODULE__, :state)

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(nil), do: {:ok, empty()}

  defp empty, do: %{all: nil, agents: %{}, restart_all: nil, restarts: %{}, restartable: MapSet.new()}

  @impl true
  def handle_call({:request, :all}, _from, state), do: {:reply, :ok, %{state | all: now()}}

  def handle_call({:request, agent}, _from, state),
    do: {:reply, :ok, put_in(state.agents[agent], Map.put(entry(state, agent), "requestedAt", now()))}

  def handle_call({:restart, :all, update}, _from, state) do
    asked = %{"requestedAt" => now(), "update" => update}
    Events.broadcast("global", "agent_restart", %{"agent" => "*", "state" => "asked"})
    {:reply, :ok, %{state | restart_all: asked}}
  end

  def handle_call({:restart, agent, update}, _from, state) do
    restart = restart_entry(state, agent) |> Map.merge(%{"requestedAt" => now(), "update" => update})
    Events.broadcast("global", "agent_restart", %{"agent" => agent, "state" => "asked"})
    {:reply, :ok, put_in(state.restarts[agent], restart)}
  end

  def handle_call({:take, agent, boot}, _from, state) do
    state = if is_binary(boot), do: %{state | restartable: MapSet.put(state.restartable, agent)}, else: state
    {cleanup, state} = take_cleanup(state, agent)
    {restart, state} = take_restart(state, agent, boot)
    {:reply, Map.merge(cleanup, restart), state}
  end

  def handle_call({:done, agent, result}, _from, state) do
    result = Map.put(result, "at", now())
    Events.broadcast("global", "agent_cleanup", %{"agent" => agent, "result" => result})
    {:reply, :ok, put_in(state.agents[agent], Map.put(entry(state, agent), "result", result))}
  end

  def handle_call({:restarting, agent, result}, _from, state) do
    result = Map.put(result, "at", now())

    Events.broadcast("global", "agent_restart", %{
      "agent" => agent,
      "state" => "restarting",
      "result" => result
    })

    {:reply, :ok, put_in(state.restarts[agent], Map.put(restart_entry(state, agent), "result", result))}
  end

  def handle_call(:state, _from, state) do
    names = Enum.uniq(Map.keys(state.agents) ++ Map.keys(state.restarts))

    reply =
      Map.new(names, fn name ->
        e = entry(state, name)
        asked = Enum.max([e["requestedAt"], state.all], &newer?/2, fn -> nil end)
        {name, e |> Map.put("requestedAt", asked) |> Map.put("restart", restart_view(state, name))}
      end)

    {:reply, %{"all" => state.all, "restartAll" => state.restart_all, "agents" => reply}, state}
  end

  def handle_call(:draining, _from, state) do
    names = for name <- state.restartable, match?(%{"state" => "asked"}, restart_view(state, name)), do: name
    {:reply, Enum.sort(names), state}
  end

  def handle_call(:reset, _from, _state), do: {:reply, :ok, empty()}

  defp take_cleanup(state, agent) do
    entry = entry(state, agent)
    asked = Enum.max([entry["requestedAt"], state.all], &newer?/2, fn -> nil end)

    # Asked, and later than what it last took.
    if asked != nil and asked != entry["takenAt"] and newer?(asked, entry["takenAt"]),
      do: {%{"cleanup" => true}, put_in(state.agents[agent], Map.put(entry, "takenAt", asked))},
      else: {%{}, state}
  end

  defp take_restart(state, agent, boot) do
    entry = restart_entry(state, agent)
    {asked, update} = restart_asked(state, entry)

    cond do
      # Asked, later than what it last took: it goes now (from the process `boot` names).
      asked != nil and asked != entry["takenAt"] and newer?(asked, entry["takenAt"]) ->
        entry = Map.merge(entry, %{"takenAt" => asked, "boot" => boot, "backAt" => nil, "result" => nil})
        Events.broadcast("global", "agent_restart", %{"agent" => agent, "state" => "restarting"})
        {%{"restart" => %{"update" => update}}, put_in(state.restarts[agent], entry)}

      # The first request from a new process after it took one: it is back.
      entry["takenAt"] != nil and entry["backAt"] == nil and is_binary(boot) and boot != entry["boot"] ->
        Events.broadcast("global", "agent_restart", %{"agent" => agent, "state" => "back"})
        {%{}, put_in(state.restarts[agent], Map.put(entry, "backAt", now()))}

      true ->
        {%{}, state}
    end
  end

  # The newer of the agent's own request and the one for all.
  defp restart_asked(state, entry) do
    all = state.restart_all

    if all && newer?(all["requestedAt"], entry["requestedAt"]),
      do: {all["requestedAt"], all["update"]},
      else: {entry["requestedAt"], entry["update"] == true}
  end

  defp restart_view(state, name) do
    entry = restart_entry(state, name)

    case restart_asked(state, entry) do
      {nil, _} ->
        nil

      {asked, update} ->
        # A take records the request's own time: a later request is not taken yet.
        phase =
          cond do
            asked != entry["takenAt"] -> "asked"
            entry["backAt"] -> "back"
            true -> "restarting"
          end

        entry
        |> Map.drop(["boot"])
        |> Map.merge(%{"requestedAt" => asked, "update" => update, "state" => phase})
    end
  end

  defp entry(state, agent),
    do: Map.get(state.agents, agent, %{"requestedAt" => nil, "takenAt" => nil, "result" => nil})

  defp restart_entry(state, agent),
    do:
      Map.get(state.restarts, agent, %{
        "requestedAt" => nil,
        "update" => false,
        "takenAt" => nil,
        "boot" => nil,
        "result" => nil,
        "backAt" => nil
      })

  # ISO 8601 times of one format compare as text; nil is older than anything.
  defp newer?(_a, nil), do: true
  defp newer?(nil, _b), do: false
  defp newer?(a, b), do: a >= b

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
