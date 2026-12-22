defmodule Testor.LoadTest do
  @moduledoc "Who takes a job: labels first, then free CPU (execution.overload), then the first idle agent."
  use ExUnit.Case, async: false
  alias Testor.{Config, Jobs, Load, Nodes, Views}

  @config Path.join(Config.data_dir(), "config.json")

  setup do
    Jobs.reset()
    Nodes.reset()
    config(%{"cpu" => 85, "memory" => 90, "seconds" => 60})

    on_exit(fn ->
      File.rm(@config)
      Jobs.reset()
      Nodes.reset()
    end)

    :ok
  end

  defp any, do: fn _project -> true end

  defp config(overload, standby \\ 5),
    do:
      File.write!(
        @config,
        JSON.encode!(%{
          "execution" => %{"enabled" => true, "overload" => overload, "standbySeconds" => standby}
        })
      )

  defp now(offset), do: DateTime.utc_now() |> DateTime.add(offset, :second) |> DateTime.to_iso8601()

  # A node's machine at `cpu` percent and `used` percent of its memory, sampled `ago` seconds back.
  defp busy(node, cpu, used \\ 10, ago \\ 0) do
    Nodes.report(node, %{
      "static" => %{"memory" => %{"total" => 100}},
      "sample" => %{"at" => now(-ago), "cpu" => cpu, "memory" => %{"available" => 100 - used}}
    })
  end

  defp job(project \\ "app", labels \\ []) do
    {:ok, job} = Jobs.enqueue(%{"project" => project, "kind" => "test", "labels" => labels}, "ada")
    job
  end

  describe "settings and checks" do
    test "off until execution.overload names a CPU or memory limit" do
      config(nil)
      assert Load.settings() == nil
      assert Load.check("a", nil) == {false, nil}
      config(%{"cpu" => 0, "memory" => "high"})
      assert Load.settings() == nil
      config(%{"memory" => 90})
      assert %{"memory" => 90} = Load.settings()
    end

    test "the average of the last seconds decides; older points and points without a time do not count" do
      busy("box", 95)
      busy("box", 85)
      assert Load.check("box", nil) == {true, %{"cpu" => 90.0, "memory" => 10.0}}

      Nodes.reset()
      busy("box", 99, 10, 120)
      assert Load.check("box", nil) == {false, %{"cpu" => nil, "memory" => nil}}

      assert Load.average([%{"t" => "not a time", "cpu" => 99}, %{"cpu" => 99}], 60) ==
               %{"cpu" => nil, "memory" => nil}
    end

    test "memory alone can overload a machine" do
      busy("box", 5, 95)
      assert {true, %{"memory" => 95.0}} = Load.check("box", nil)
    end

    test "an agent on testor's own machine is judged by testor's device history" do
      # The machine running the tests is real: a limit it cannot reach.
      config(%{"cpu" => 101})
      assert {false, %{}} = Load.check("local-agent", String.upcase(Views.host()))
      assert {false, %{"cpu" => nil}} = Load.check("elsewhere", "some-other-host")
    end
  end

  describe "leasing" do
    test "an overloaded agent leaves the job to an idle one, which records where it came from" do
      busy("busy", 97)
      assert Jobs.lease("idle", [], any(), nil, projects: ["app"]) == :none
      %{"id" => id} = job()

      assert Jobs.lease("busy", [], any(), nil, projects: ["app"]) == :none

      assert {:ok, %{"id" => ^id, "agent" => "idle", "offloadedFrom" => from}} =
               Jobs.lease("idle", [], any(), nil, projects: ["app"])

      assert from == %{"agent" => "busy", "cpu" => 97.0, "memory" => 10.0}
    end

    test "with no idle agent that has CPU free, the first idle one takes it at once" do
      busy("busy", 97)
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "busy"} = taken} = Jobs.lease("busy", [], any())
      refute Map.has_key?(taken, "offloadedFrom")
      assert [%{"status" => "leased"} = leased] = Jobs.queue()["jobs"]
      refute Map.has_key?(leased, "waiting")
    end

    test "an idle agent that is overloaded too, or runs other projects, is no way out" do
      busy("busy", 97)
      busy("also-busy", 99)
      assert Jobs.lease("also-busy", [], any()) == :none
      assert Jobs.lease("other-projects", [], any(), nil, projects: ["web"]) == :none
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "busy"}} = Jobs.lease("busy", [], any())
    end

    test "a job with labels goes straight to an agent that has them: overloaded, standby or not" do
      busy("busy", 97)
      assert Jobs.lease("idle-mac", ["mac"], any()) == :none
      %{"id" => id} = job("app", ["mac"])
      assert {:ok, %{"id" => ^id, "agent" => "busy"} = taken} = Jobs.lease("busy", ["mac"], any())
      refute Map.has_key?(taken, "offloadedFrom")

      # Another project: the first one's job is still running.
      %{"id" => id} = job("web", ["mac"])

      assert {:ok, %{"id" => ^id, "agent" => "spare"}} =
               Jobs.lease("spare", ["mac"], any(), nil, standby: true)
    end

    test "an idle agent that names no projects may take any; a job passed on and taken back keeps no mark" do
      busy("busy", 97)
      assert Jobs.lease("anything", [], any()) == :none
      %{"id" => id} = job()
      assert Jobs.lease("busy", [], any()) == :none
      assert [%{"waiting" => "passed on by busy, which has less than 15% CPU free"}] = Jobs.queue()["jobs"]
      # The idle agent went away: the busy one takes the job back at once.
      :ets.delete(:testor_jobs_warm, {:seen, "anything"})
      :ets.delete(:testor_jobs_warm, {:offload, id})
      assert {:ok, %{"id" => ^id, "agent" => "busy"} = taken} = Jobs.lease("busy", [], any())
      refute Map.has_key?(taken, "offloadedFrom")
    end

    test "a standby agent leaves a fresh job to the others, and takes one that waited" do
      %{"id" => id} = job()
      assert Jobs.lease("spare", [], any(), nil, standby: true) == :none
      config(%{"cpu" => 85}, 0)
      assert {:ok, %{"id" => ^id, "agent" => "spare"}} = Jobs.lease("spare", [], any(), nil, standby: true)
    end

    test "a standby agent takes at once what an overloaded agent passed on" do
      busy("busy", 97)
      assert Jobs.lease("spare", [], any(), nil, standby: true, projects: ["app"]) == :none
      %{"id" => id} = job()
      assert Jobs.lease("busy", [], any()) == :none

      assert {:ok, %{"id" => ^id, "agent" => "spare", "offloadedFrom" => %{"agent" => "busy"}}} =
               Jobs.lease("spare", [], any(), nil, standby: true, projects: ["app"])
    end

    test "the queue lists the agents seen lately with their load, and a job waiting for a free one" do
      busy("busy", 97)
      Jobs.seen("busy", ["windows"], 2, 1)
      Jobs.seen("quiet", [], 1, 0)
      assert Jobs.lease("busy", ["windows"], any()) == :none
      %{"id" => id} = job("app", ["mac"])

      assert %{"jobs" => [%{"id" => ^id} = waiting], "agents" => [busy, quiet]} = Jobs.queue()
      refute Map.has_key?(waiting, "waiting")

      assert %{"name" => "busy", "overloaded" => true, "slots" => 2, "busy" => 1, "load" => %{"cpu" => 97.0}} =
               busy

      assert %{"name" => "quiet", "overloaded" => false, "load" => nil} = quiet
    end

    test "a load noted over a minute ago is no one's load: the Queue and the others' choices drop it" do
      busy("busy", 97)
      Jobs.seen("busy", [], 1, 0)
      assert Jobs.lease("busy", [], any()) == :none
      assert %{"agents" => [%{"name" => "busy", "overloaded" => true}]} = Jobs.queue()

      # Its last reading, two minutes old: the agent asked no more, or asked without leasing.
      age = fn who ->
        [{key, over, load, at}] = :ets.lookup(:testor_jobs_warm, {:load, who})
        :ets.insert(:testor_jobs_warm, {key, over, load, at - 120})
      end

      age.("busy")
      assert %{"agents" => [%{"name" => "busy", "overloaded" => false, "load" => nil}]} = Jobs.queue()

      # An idle agent whose overloaded reading is stale is a way out for a busy one.
      assert Jobs.lease("idle", [], any(), nil, projects: ["app"]) == :none
      :ets.insert(:testor_jobs_warm, {{:load, "idle"}, true, %{"cpu" => 99.0}, System.os_time(:second)})
      age.("idle")
      %{"id" => id} = job()
      assert Jobs.lease("busy", [], any(), nil, projects: ["app"]) == :none

      assert {:ok, %{"id" => ^id, "agent" => "idle", "offloadedFrom" => %{"agent" => "busy"}}} =
               Jobs.lease("idle", [], any(), nil, projects: ["app"])
    end

    test "the dashboard and the API serve the queue" do
      job()
      opts = Testor.Web.Router.init([])

      for path <- ["/api/queue", "/api/v1/queue"] do
        conn = Plug.Test.conn(:get, path) |> Testor.Web.Router.call(opts)
        assert %{status: 200} = conn
        assert %{"jobs" => [%{"project" => "app"}], "agents" => _} = JSON.decode!(conn.resp_body)
      end
    end

    test "an agent on testor's machine is named <agent>/<host> in a lease" do
      config(%{"cpu" => 101})
      assert {false, %{}} = Load.check("local-agent", "local-agent/" <> Views.host())
    end

    test "off: an overloaded machine takes its jobs as before" do
      config(nil)
      busy("busy", 99)
      assert Jobs.lease("idle", [], any()) == :none
      %{"id" => id} = job()
      assert {:ok, %{"id" => ^id, "agent" => "busy"}} = Jobs.lease("busy", [], any())
    end
  end
end
