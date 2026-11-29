defmodule Testor.AgentCommands do
  @moduledoc """
  Requests the dashboard sends agents, and what they answered. For now one: `cleanup`, which has
  an agent delete the workspaces of `<home>/workspaces` no job is using (`agent.ps1`,
  `Clear-Workspaces`), for one agent or all of them.

  An agent asks `GET /api/v1/agent/commands` while it waits for work and gets a request made
  after its last answer; it answers with `POST /api/v1/agent/cleanup` (what it removed, the
  bytes freed), which is published as `agent_cleanup` on "global". Kept in memory: a request
  that no agent took before a restart is dropped.
  """
  use GenServer
  alias Testor.Events

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Asks `agent` (a user name), or every agent with `:all`, to clean up."
  def request_cleanup(agent), do: GenServer.call(__MODULE__, {:request, agent})

  @doc "What `agent` should do now: `%{\"cleanup\" => true}` or `%{}`. Taking it marks it taken."
  def take(agent), do: GenServer.call(__MODULE__, {:take, agent})

  @doc "Records `agent`'s answer to a cleanup."
  def done(agent, result), do: GenServer.call(__MODULE__, {:done, agent, result})

  @doc "Every agent's last request and answer: `%{name => %{\"requestedAt\", \"takenAt\", \"result\"}}`."
  def state, do: GenServer.call(__MODULE__, :state)

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(nil), do: {:ok, %{all: nil, agents: %{}}}

  @impl true
  def handle_call({:request, :all}, _from, state), do: {:reply, :ok, %{state | all: now()}}

  def handle_call({:request, agent}, _from, state),
    do: {:reply, :ok, put_in(state.agents[agent], Map.put(entry(state, agent), "requestedAt", now()))}

  def handle_call({:take, agent}, _from, state) do
    entry = entry(state, agent)
    asked = Enum.max([entry["requestedAt"], state.all], &newer?/2, fn -> nil end)

    # Asked, and later than what it last took.
    if asked != nil and asked != entry["takenAt"] and newer?(asked, entry["takenAt"]) do
      {:reply, %{"cleanup" => true}, put_in(state.agents[agent], Map.put(entry, "takenAt", asked))}
    else
      {:reply, %{}, state}
    end
  end

  def handle_call({:done, agent, result}, _from, state) do
    result = Map.put(result, "at", now())
    Events.broadcast("global", "agent_cleanup", %{"agent" => agent, "result" => result})
    {:reply, :ok, put_in(state.agents[agent], Map.put(entry(state, agent), "result", result))}
  end

  def handle_call(:state, _from, state) do
    reply =
      Map.new(state.agents, fn {name, e} ->
        {name, Map.put(e, "requestedAt", Enum.max([e["requestedAt"], state.all], &newer?/2, fn -> nil end))}
      end)

    {:reply, %{"all" => state.all, "agents" => reply}, state}
  end

  def handle_call(:reset, _from, _state), do: {:reply, :ok, %{all: nil, agents: %{}}}

  defp entry(state, agent),
    do: Map.get(state.agents, agent, %{"requestedAt" => nil, "takenAt" => nil, "result" => nil})

  # ISO 8601 times of one format compare as text; nil is older than anything.
  defp newer?(_a, nil), do: true
  defp newer?(nil, _b), do: false
  defp newer?(a, b), do: a >= b

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
