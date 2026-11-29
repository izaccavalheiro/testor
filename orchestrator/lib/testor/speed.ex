defmodule Testor.Speed do
  @moduledoc """
  Which agent finishes a job first (`docs/jobs.md`, "Speed"). Machines differ: the same suite
  can take 20 s on one and 90 s on another. From each agent's last jobs of a project's task, the
  queue knows how long it takes there, and an agent that asks for a job leaves it to another that
  would be done sooner, counting what that one still has to finish first.

  An estimate is the median time from lease to end of an agent's last #{10} full jobs of the
  task (passed or failed, not scoped, not a shard, not an exec job), so dependency installs and
  snapshot writes count as they do for whoever waits. It needs `minRuns` (3) of them; an agent
  without that many takes jobs as before, which is how it gets them.

      {"execution": {"speed": {"enabled": true, "margin": 0.25, "minRuns": 3, "maxHoldSeconds": 120}}}

  An agent holds back a job when another one able to take it (labels, projects, not overloaded,
  seen in the last minute) would finish it in less than its own estimate divided by
  `1 + margin`: at once when that one is polling, after its running job (by its own estimate)
  when it is busy. A job is held at most `maxHoldSeconds` after it was queued; then whoever asks
  takes it.

  The durations live in an ETS table of `Testor.Jobs` (made in its `init`, so it is there while
  the queue is), loaded from the stored jobs when testor starts and kept up to date as jobs end.
  """
  alias Testor.Config

  @table :testor_speed
  @history 10
  @defaults %{"enabled" => true, "margin" => 0.25, "minRuns" => 3, "maxHoldSeconds" => 120}

  @doc "The settings in force: `execution.speed` over the defaults."
  def settings do
    case Config.retention()["execution"]["speed"] do
      %{} = s -> Map.merge(@defaults, s)
      false -> Map.put(@defaults, "enabled", false)
      _ -> @defaults
    end
  end

  @doc "Creates the table (once) and loads the durations of `jobs`."
  def init(jobs \\ []) do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public])

    jobs
    |> Enum.filter(&sample?/1)
    |> Enum.sort_by(& &1["endedAt"])
    |> Enum.each(&record/1)

    :ok
  end

  @doc "Forgets every duration."
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc "Keeps the duration of a job that ended, when it is one to learn from."
  def record(job) do
    with true <- sample?(job), ms when is_integer(ms) <- duration_ms(job) do
      key = {job["project"], job["kind"], job["agent"]}

      last =
        case :ets.lookup(@table, key) do
          [{_, list}] -> list
          [] -> []
        end

      :ets.insert(@table, {key, Enum.take([ms | last], @history)})
    end

    :ok
  end

  @doc "How long `agent` takes for `project`'s `kind`, in ms: the median, or nil with too few runs."
  def estimate(project, kind, agent) do
    with [{_, list}] <- :ets.lookup(@table, {project, kind, agent}),
         true <- length(list) >= settings()["minRuns"] do
      median(list)
    else
      _ -> nil
    end
  end

  @doc "Every estimate: `[%{project, kind, agent, p50Ms, runs}]`, by project, task and speed."
  def estimates do
    min = settings()["minRuns"]

    for {{project, kind, agent}, list} <- :ets.tab2list(@table), length(list) >= min do
      %{
        "project" => project,
        "kind" => kind,
        "agent" => agent,
        "p50Ms" => median(list),
        "runs" => length(list)
      }
    end
    |> Enum.sort_by(&{&1["project"], &1["kind"], &1["p50Ms"]})
  end

  @doc """
  The agent to leave a job to, given the asking agent's estimate (`mine`, ms) and the others as
  `%{"agent", "finishMs"}` (when each would be done with it): `{agent, finish_ms}` when one beats
  `mine` by `margin` (0.25: a quarter), otherwise nil.
  """
  def faster(mine, others, margin) when is_integer(mine) do
    others
    |> Enum.filter(&is_integer(&1["finishMs"]))
    |> Enum.min_by(& &1["finishMs"], fn -> nil end)
    |> case do
      %{"agent" => agent, "finishMs" => finish} when finish * (1 + margin) < mine -> {agent, finish}
      _ -> nil
    end
  end

  @doc "What an agent still has to do, in ms, of the jobs it is running: nil when unknown."
  def remaining_ms(active_jobs, agent, now \\ DateTime.utc_now()) do
    left =
      for job <- active_jobs do
        with est when is_integer(est) <- estimate(job["project"], job["kind"], agent),
             {:ok, leased, _} <- DateTime.from_iso8601("#{job["leasedAt"]}") do
          max(est - DateTime.diff(now, leased, :millisecond), 0)
        else
          _ -> nil
        end
      end

    cond do
      left == [] -> nil
      nil in left -> nil
      true -> Enum.min(left)
    end
  end

  # A job to learn from: it ran the whole task on one agent and ended on its own.
  defp sample?(job) do
    job["status"] in ["passed", "failed"] and is_binary(job["agent"]) and is_binary(job["project"]) and
      is_binary(job["kind"]) and job["shard"] == nil and job["argv"] == nil and job["watch"] != true and
      job["cached"] != true and not scoped?(job["select"])
  end

  defp scoped?(%{} = select),
    do:
      select["files"] not in [nil, []] or select["names"] not in [nil, []] or
        select["affected"] not in [nil, false]

  defp scoped?(_), do: false

  defp duration_ms(job) do
    with {:ok, from, _} <- DateTime.from_iso8601("#{job["leasedAt"]}"),
         {:ok, to, _} <- DateTime.from_iso8601("#{job["endedAt"]}"),
         ms when ms > 0 <- DateTime.diff(to, from, :millisecond) do
      ms
    else
      _ -> nil
    end
  end

  defp median(list) do
    sorted = Enum.sort(list)
    n = length(sorted)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, div(n, 2)),
      else: div(Enum.at(sorted, div(n, 2) - 1) + Enum.at(sorted, div(n, 2)), 2)
  end
end
