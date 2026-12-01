defmodule Testor.SpeedTest do
  @moduledoc "An agent leaves a job to another that would finish it sooner (execution.speed)."
  use ExUnit.Case, async: false
  alias Testor.{AgentCommands, Config, Jobs, Nodes, Speed}

  @config Path.join(Config.data_dir(), "config.json")

  setup do
    Jobs.reset()
    Nodes.reset()
    AgentCommands.reset()
    config(%{})

    on_exit(fn ->
      File.rm(@config)
      Jobs.reset()
      Nodes.reset()
      AgentCommands.reset()
    end)

    :ok
  end

  defp any, do: fn _project -> true end

  defp config(speed),
    do:
      File.write!(
        @config,
        JSON.encode!(%{"execution" => %{"enabled" => true, "warmSeconds" => 0, "speed" => speed}})
      )

  defp iso(offset_ms, now),
    do: now |> DateTime.add(offset_ms, :millisecond) |> DateTime.to_iso8601()

  # `n` jobs of `project`'s test that took `ms` on `agent`.
  defp ran(agent, ms, project \\ "app", n \\ 3, extra \\ %{}) do
    # One instant for both times, so the duration is exactly `ms`.
    now = DateTime.utc_now()

    for i <- 1..n do
      Speed.record(
        Map.merge(
          %{
            "id" => "job-#{agent}-#{project}-#{ms}-#{i}",
            "status" => "passed",
            "agent" => agent,
            "project" => project,
            "kind" => "test",
            "leasedAt" => iso(-ms - 60_000, now),
            "endedAt" => iso(-60_000, now)
          },
          extra
        )
      )
    end
  end

  defp job(project \\ "app") do
    {:ok, job} = Jobs.enqueue(%{"project" => project, "kind" => "test"}, "ada")
    job
  end

  describe "estimates" do
    test "the median of an agent's last full jobs, once it has minRuns of them" do
      ran("fast", 20_000, "app", 2)
      assert Speed.estimate("app", "test", "fast") == nil
      ran("fast", 30_000, "app", 1)
      assert Speed.estimate("app", "test", "fast") == 20_000
      assert [%{"agent" => "fast", "p50Ms" => 20_000, "runs" => 3}] = Speed.estimates()
    end

    test "scoped runs, shards, exec jobs, cached results and cancelled jobs teach nothing" do
      ran("a", 5_000, "app", 3, %{"select" => %{"files" => ["x.test.ts"]}})
      ran("b", 5_000, "app", 3, %{"shard" => %{"index" => 1, "total" => 2}})
      ran("c", 5_000, "app", 3, %{"argv" => ["npm", "test"]})
      ran("d", 5_000, "app", 3, %{"cached" => true})
      ran("e", 5_000, "app", 3, %{"status" => "cancelled"})
      ran("g", 5_000, "app", 3, %{"select" => %{"affected" => true}})
      ran("f", 0, "app", 3)
      assert Speed.estimates() == []
    end

    test "loaded from the stored jobs at start, oldest first, the last ten kept" do
      # One instant for every time, so each duration is exact.
      now = DateTime.utc_now()

      jobs =
        for i <- 1..12,
            do: %{
              "status" => "failed",
              "agent" => "x",
              "project" => "app",
              "kind" => "test",
              "leasedAt" => iso(-1_000 * i - 1_000 * i, now),
              "endedAt" => iso(-1_000 * i, now)
            }

      Speed.init(jobs)
      assert [%{"runs" => 10, "p50Ms" => 5_500}] = Speed.estimates()
    end

    test "faster: the soonest finish, when it beats this agent's estimate by the margin" do
      assert Speed.faster(
               90_000,
               [%{"agent" => "a", "finishMs" => 40_000}, %{"agent" => "b", "finishMs" => 20_000}],
               0.25
             ) ==
               {"b", 20_000}

      assert Speed.faster(90_000, [%{"agent" => "a", "finishMs" => 80_000}], 0.25) == nil
      assert Speed.faster(90_000, [], 0.25) == nil
    end
  end

  describe "leasing" do
    test "a slower agent leaves the job to a faster one polling, and the queue says why" do
      ran("fast", 20_000)
      ran("slow", 90_000)
      Jobs.seen("fast", [], 1, 0)
      assert Jobs.lease("fast", [], any()) == :none
      %{"id" => id} = job()

      assert Jobs.lease("slow", [], any()) == :none
      assert [%{"id" => ^id, "waiting" => waiting}] = Jobs.queue()["jobs"]
      assert waiting == "held for fast, done in about 20 s there against 90 s on slow"
      assert [_, _] = Jobs.queue()["estimates"]

      assert {:ok, %{"id" => ^id, "agent" => "fast"}} = Jobs.lease("fast", [], any())
    end

    test "a busy faster agent is waited for only when it would still be done sooner" do
      ran("fast", 20_000, "app")
      ran("fast", 20_000, "other")
      ran("slow", 90_000, "other")
      Jobs.seen("fast", [], 1, 1)
      job("app")
      assert {:ok, _} = Jobs.lease("fast", [], any())
      %{"id" => id} = job("other")

      # About 20 s left of its job, then 20 s: 40 s against 90 s here.
      assert Jobs.lease("slow", [], any()) == :none

      ran("fast", 70_000, "other", 5)
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())
    end

    test "a busy agent running a task it has no estimate for is not waited for" do
      ran("fast", 20_000, "other")
      ran("slow", 90_000, "other")
      Jobs.seen("fast", [], 1, 1)
      job("new")
      assert {:ok, _} = Jobs.lease("fast", [], any())
      %{"id" => id} = job("other")
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())
    end

    test "long estimates read in minutes" do
      ran("fast", 20_000)
      ran("slow", 180_000)
      Jobs.seen("fast", [], 1, 0)
      assert Jobs.lease("fast", [], any()) == :none
      job()
      assert Jobs.lease("slow", [], any()) == :none

      assert [%{"waiting" => "held for fast, done in about 20 s there against 3.0 min on slow"}] =
               Jobs.queue()["jobs"]
    end

    test "an agent with no estimate, or a faster one gone quiet, takes the job" do
      ran("fast", 20_000)
      Jobs.seen("fast", [], 1, 0)
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "new"}} = Jobs.lease("new", [], any())

      ran("fast", 20_000, "other")
      ran("slow", 90_000, "other")
      %{"id" => id} = job("other")
      # fast is not polling and runs nothing: when it would be done is unknown.
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())
    end

    test "held maxHoldSeconds at most, and off with enabled false" do
      for project <- ["app", "other"], do: {ran("fast", 20_000, project), ran("slow", 90_000, project)}
      Jobs.seen("fast", [], 1, 0)
      assert Jobs.lease("fast", [], any()) == :none
      config(%{"maxHoldSeconds" => 0})
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())

      assert Jobs.lease("fast", [], any()) == :none
      config(false)
      %{"id" => id} = job("other")
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())
    end

    test "a faster agent that does not run the job's project is no reason to wait" do
      ran("fast", 20_000)
      ran("slow", 90_000)
      Jobs.seen("fast", ["macos"], 1, 0)
      assert Jobs.lease("fast", ["macos"], any(), nil, projects: ["web"]) == :none
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())
    end

    test "a faster agent without the job's labels is no reason to wait" do
      ran("fast", 20_000)
      ran("slow", 90_000)
      Jobs.seen("fast", ["linux"], 1, 0)
      assert Jobs.lease("fast", ["linux"], any()) == :none

      {:ok, %{"id" => id}} =
        Jobs.enqueue(%{"project" => "app", "kind" => "test", "labels" => ["macos"]}, "ada")

      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", ["macos"], any())
    end

    test "a job with labels goes straight to whoever has them, faster agent or not" do
      ran("fast", 20_000)
      ran("slow", 90_000)
      Jobs.seen("fast", ["macos"], 1, 0)
      assert Jobs.lease("fast", ["macos"], any()) == :none

      {:ok, %{"id" => id}} =
        Jobs.enqueue(%{"project" => "app", "kind" => "test", "labels" => ["macos"]}, "ada")

      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", ["macos"], any())
    end

    test "a faster agent waiting to restart is no reason to wait: it takes no new job" do
      ran("fast", 20_000)
      ran("slow", 90_000)
      Jobs.seen("fast", [], 1, 0)
      assert Jobs.lease("fast", [], any()) == :none
      AgentCommands.take("fast", "boot1")
      AgentCommands.request_restart("fast", false)
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "slow"}} = Jobs.lease("slow", [], any())
    end

    test "a job's end teaches its agent's estimate" do
      config(%{"minRuns" => 1})
      %{"id" => id} = job()
      {:ok, _} = Jobs.lease("a", [], any())
      # Lease times are kept to the second.
      Process.sleep(1_100)
      {:ok, _} = Jobs.finish(id, "a", %{"exitCode" => 0})
      assert [%{"agent" => "a", "project" => "app", "runs" => 1}] = Speed.estimates()
    end
  end

  test "settings: the defaults for anything but an object or false; init/0 keeps what it has" do
    for value <- [nil, true, "fast"] do
      config(value)

      assert Speed.settings() == %{
               "enabled" => true,
               "margin" => 0.25,
               "minRuns" => 3,
               "maxHoldSeconds" => 120
             }
    end

    ran("mac", 1_000)
    assert Speed.init() == :ok
    assert Speed.estimate("app", "test", "mac") == 1_000
  end
end
