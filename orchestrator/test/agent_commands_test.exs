defmodule Testor.AgentCommandsTest do
  @moduledoc "Space cleanup and restarts from the dashboard: one agent, all of them, testor's own machine."
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  import Testor.Test.Helpers
  alias Testor.{AgentCommands, Config, Jobs, Maintenance}
  alias Testor.Auth.{Guard, Password}
  alias Testor.Web.Router

  @password "correct horse battery"
  @opts Router.init([])
  @old System.os_time(:second) - 3_600

  setup do
    Guard.reset()
    AgentCommands.reset()
    Jobs.reset()
    hash = Password.hash(@password, 1000)

    Application.put_env(:testor, :auth, %{
      "users" => %{
        "root" => %{"password" => hash, "role" => "admin"},
        "ada" => %{"password" => hash, "role" => "viewer"},
        "mac-agent" => %{"password" => hash, "role" => "agent"},
        "win-agent" => %{"password" => hash, "role" => "agent"}
      }
    })

    on_exit(fn ->
      AgentCommands.reset()
      Jobs.reset()
      Application.delete_env(:testor, :auth)
    end)

    :ok
  end

  defp call(method, path, body, user) do
    conn(method, path, if(is_binary(body), do: body, else: if(body, do: JSON.encode!(body), else: "")))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Basic " <> Base.encode64("#{user}:#{@password}"))
    |> Router.call(@opts)
  end

  defp body(conn), do: JSON.decode!(conn.resp_body)

  defp commands(agent, boot \\ nil),
    do: call(:get, "/api/v1/agent/commands#{if boot, do: "?boot=#{boot}"}", nil, agent) |> body()

  defp restart_of(agent),
    do: (call(:get, "/api/v1/agents/cleanup", nil, "ada") |> body())["agents"][agent]["restart"]

  test "one agent, then all: each takes a request once and answers it" do
    Jobs.seen("win-agent/win-box", ["windows"], 1, 0)
    assert commands("mac-agent") == %{}

    assert %{status: 202} = asked = call(:post, "/api/v1/agents/cleanup", %{"agent" => "mac-agent"}, "root")
    assert %{"agents" => "mac-agent", "testor" => nil} = body(asked)
    assert commands("mac-agent") == %{"cleanup" => true}
    assert commands("mac-agent") == %{}
    assert commands("win-agent") == %{}

    Testor.Events.subscribe("global")

    assert %{status: 200} =
             call(
               :post,
               "/api/v1/agent/cleanup",
               %{"removed" => ["app@wt-1"], "freed" => 600, "other" => 1},
               "mac-agent"
             )

    assert_receive {:event, "agent_cleanup", %{"agent" => "mac-agent", "result" => %{"freed" => 600}}}

    assert %{status: 202} = call(:post, "/api/v1/agents/cleanup", %{"all" => true}, "root")
    assert commands("win-agent") == %{"cleanup" => true}
    assert commands("mac-agent") == %{"cleanup" => true}
    assert commands("mac-agent") == %{}

    # The dashboard's view: agents seen lately and those that answered.
    assert %{"agents" => %{"mac-agent" => mac, "win-agent" => win}} =
             call(:get, "/api/v1/agents/cleanup", nil, "ada") |> body()

    assert %{"result" => %{"removed" => ["app@wt-1"], "freed" => 600, "at" => _}} = mac
    refute Map.has_key?(mac["result"], "other")
    assert win["requestedAt"] && win["takenAt"]
    wait_until(fn -> Maintenance.state()["cleaning"] == false end, 60_000)
  end

  test "asking is for admins; what is asked must name something" do
    assert %{status: 403} = call(:post, "/api/v1/agents/cleanup", %{"all" => true}, "ada")
    assert %{status: 400} = call(:post, "/api/v1/agents/cleanup", %{}, "root")
    assert %{status: 400} = call(:post, "/api/v1/agents/cleanup", %{"agent" => "a b"}, "root")
    assert %{status: 400} = call(:post, "/api/v1/agents/cleanup", "{not json", "root")
    assert %{status: 400} = call(:post, "/api/v1/agent/cleanup", "{not json", "mac-agent")
  end

  test "testor's own machine: snapshots not used for 10 minutes go now, not while busy" do
    wait_until(
      fn -> Maintenance.state()["scanning"] == false and Maintenance.state()["cleaning"] == false end,
      60_000
    )

    old = Path.join(Config.workspaces(), "now-old")
    File.mkdir_p!(Path.join(old, "node_modules"))
    File.write!(Path.join(old, "node_modules/x.js"), "x")
    File.touch!(old, @old)
    fresh = Path.join(Config.workspaces(), "now-fresh")
    File.mkdir_p!(fresh)

    # A second request while the first runs finds it busy.
    pid = Process.whereis(Maintenance)
    :sys.suspend(pid)

    calls =
      for _ <- 1..2 do
        call =
          Task.async(fn -> call(:post, "/api/v1/agents/cleanup", %{"testor" => true}, "root") |> body() end)

        wait_until(fn -> Process.info(call.pid, :status) == {:status, :waiting} end)
        call
      end

    :sys.resume(pid)
    assert [%{"testor" => "started"}, %{"testor" => "busy"}] = Task.await_many(calls)

    wait_until(fn -> Maintenance.state()["cleaning"] == false end, 60_000)
    assert %{"by" => "root", "targets" => targets} = Maintenance.state()["lastClean"]
    assert "snapshot:now-old" in Enum.map(targets, & &1["id"])
    refute File.exists?(old)
    assert File.exists?(fresh)
    assert %{"scan" => nil} = Maintenance.state()
    assert %{"testor" => %{"by" => "root"}} = call(:get, "/api/v1/agents/cleanup", nil, "ada") |> body()
    File.rm_rf!(fresh)
  end

  test "restart: asked, taken once while idle, answered, back from a new process" do
    Jobs.seen("win-agent/win-box", ["windows"], 1, 0)
    Testor.Events.subscribe("global")
    assert restart_of("win-agent") == nil

    assert %{"machines" => [%{"name" => "win-agent/win-box"}]} =
             (call(:get, "/api/v1/agents/cleanup", nil, "ada") |> body())["agents"]["win-agent"]

    assert %{status: 202} =
             asked =
             call(:post, "/api/v1/agents/restart", %{"agent" => "win-agent", "update" => true}, "root")

    assert %{"agents" => "win-agent", "update" => true, "waiting" => true} = body(asked)
    assert_receive {:event, "agent_restart", %{"agent" => "win-agent", "state" => "asked"}}
    assert %{"state" => "asked", "update" => true} = restart_of("win-agent")

    # The process that takes it goes; asking again from it changes nothing.
    assert commands("win-agent", "boot1") == %{"restart" => %{"update" => true}}
    assert commands("win-agent", "boot1") == %{}
    assert %{"state" => "restarting", "takenAt" => _} = restart_of("win-agent")

    assert %{status: 200} =
             call(
               :post,
               "/api/v1/agent/restart",
               %{"updated" => ["agent.ps1"], "errors" => [], "x" => 1},
               "win-agent"
             )

    assert_receive {:event, "agent_restart",
                    %{"agent" => "win-agent", "state" => "restarting", "result" => _}}

    assert %{"result" => %{"updated" => ["agent.ps1"]} = result} = restart_of("win-agent")
    refute Map.has_key?(result, "x")

    # An agent too old to send its boot never shows as back.
    assert commands("win-agent") == %{}
    assert restart_of("win-agent")["state"] == "restarting"

    assert commands("win-agent", "boot2") == %{}
    assert_receive {:event, "agent_restart", %{"agent" => "win-agent", "state" => "back"}}
    assert %{"state" => "back", "backAt" => _} = restart_of("win-agent")
    refute Map.has_key?(restart_of("win-agent"), "boot")

    # All: each agent takes it once, cleanup and restart together; without update.
    assert %{status: 202} = call(:post, "/api/v1/agents/cleanup", %{"agent" => "mac-agent"}, "root")
    assert %{status: 202} = call(:post, "/api/v1/agents/restart", %{"all" => true}, "root")
    assert %{"state" => "asked", "update" => false} = restart_of("win-agent")
    assert commands("mac-agent", "m1") == %{"cleanup" => true, "restart" => %{"update" => false}}
    assert commands("win-agent", "boot2") == %{"restart" => %{"update" => false}}
    assert commands("win-agent", "boot3") == %{}
    assert restart_of("win-agent")["state"] == "back"
  end

  test "restart: the agent drains, its jobs end, it takes none until it restarts" do
    config = Path.join(Config.data_dir(), "config.json")
    File.write!(config, JSON.encode!(%{"execution" => %{"enabled" => true, "warmSeconds" => 0}}))
    on_exit(fn -> File.rm(config) end)
    lease = fn agent -> call(:post, "/api/v1/agent/lease", %{"instance" => "box", "wait" => 0}, agent) end
    enqueue = fn project -> Jobs.enqueue(%{"project" => project, "kind" => "test"}, "root") end

    # win-agent can restart (it sent a boot id); it runs a job.
    assert commands("win-agent", "w1") == %{}
    {:ok, %{"id" => first}} = enqueue.("app")
    assert %{status: 200} = lease.("win-agent")
    assert AgentCommands.draining() == []

    assert %{status: 202} = asked = call(:post, "/api/v1/agents/restart", %{"agent" => "win-agent"}, "root")
    assert %{"running" => 1, "note" => "the agent takes no new job" <> _} = body(asked)
    assert %{"state" => "asked", "running" => 1} = restart_of("win-agent")
    assert AgentCommands.draining() == ["win-agent"]

    # Asked to restart: another job goes to someone else.
    {:ok, %{"id" => second}} = enqueue.("web")
    assert %{status: 204} = lease.("win-agent")
    assert %{status: 200} = taken = lease.("mac-agent")
    assert %{"id" => ^second} = body(taken)

    # Its job ends; idle, it takes the restart and drains no more.
    {:ok, _} = Jobs.finish(first, "win-agent", %{"exitCode" => 0})
    assert %{"state" => "asked", "running" => 0} = restart_of("win-agent")
    assert commands("win-agent", "w1") == %{"restart" => %{"update" => false}}
    assert AgentCommands.draining() == []
    refute Map.has_key?(restart_of("win-agent"), "running")

    # All: mac-agent never sent a boot id (too old to restart), so it never drains.
    assert %{status: 202} = all = call(:post, "/api/v1/agents/restart", %{"all" => true}, "root")
    assert %{"running" => nil} = body(all)
    assert AgentCommands.draining() == ["win-agent"]
    assert AgentCommands.draining?("win-agent")
    refute AgentCommands.draining?("mac-agent")
  end

  test "restart: a draining agent's load stays current on the Queue" do
    config = Path.join(Config.data_dir(), "config.json")

    execution = %{"enabled" => true, "warmSeconds" => 0, "overload" => %{"cpu" => 85, "seconds" => 60}}
    File.write!(config, JSON.encode!(%{"execution" => execution}))

    on_exit(fn ->
      File.rm(config)
      Testor.Nodes.reset()
    end)

    Testor.Nodes.reset()

    report = fn cpu ->
      at = DateTime.utc_now() |> DateTime.to_iso8601()

      Testor.Nodes.report("win-agent", %{
        "static" => %{"memory" => %{"total" => 100}},
        "sample" => %{"at" => at, "cpu" => cpu, "memory" => %{"available" => 90}}
      })
    end

    lease = fn -> call(:post, "/api/v1/agent/lease", %{"instance" => "box", "wait" => 0}, "win-agent") end
    load = fn -> Enum.find(Jobs.queue()["agents"], &(&1["name"] == "win-agent/box")) end

    # Busy, it takes a job (no one else is idle) and is asked to restart: it drains.
    assert commands("win-agent", "w1") == %{}
    report.(97)
    {:ok, _} = Jobs.enqueue(%{"project" => "app", "kind" => "test"}, "root")
    assert %{status: 200} = lease.()
    assert %{"overloaded" => true, "load" => %{"cpu" => 97.0}} = load.()
    assert %{status: 202} = call(:post, "/api/v1/agents/restart", %{"agent" => "win-agent"}, "root")

    # Its machine goes quiet while it drains: each ask, which leases nothing, notes the load anew
    # (it kept the 97% of its last lease until it restarted, 2026-12-22).
    Testor.Nodes.reset()
    report.(5)
    assert %{status: 204} = lease.()
    assert %{"overloaded" => false, "load" => %{"cpu" => 5.0}} = load.()
  end

  test "restart: asking is for admins and names an agent" do
    assert %{status: 403} = call(:post, "/api/v1/agents/restart", %{"all" => true}, "ada")
    assert %{status: 403} = call(:post, "/api/v1/agents/restart", %{"all" => true}, "mac-agent")
    assert %{status: 400} = call(:post, "/api/v1/agents/restart", %{}, "root")
    assert %{status: 400} = call(:post, "/api/v1/agents/restart", %{"agent" => "a b"}, "root")

    assert %{status: 400} =
             call(:post, "/api/v1/agents/restart", %{"agent" => "x", "update" => "yes"}, "root")

    assert %{status: 400} = call(:post, "/api/v1/agents/restart", "{not json", "root")
    assert %{status: 400} = call(:post, "/api/v1/agent/restart", "{not json", "mac-agent")
    assert %{status: 403} = call(:post, "/api/v1/agent/restart", %{}, "ada")
    # A boot id too long is ignored, not stored.
    assert %{status: 202} = call(:post, "/api/v1/agents/restart", %{"agent" => "mac-agent"}, "root")
    assert commands("mac-agent", String.duplicate("b", 65)) == %{"restart" => %{"update" => false}}
    assert commands("mac-agent", "b1") == %{}
    assert restart_of("mac-agent")["state"] == "back"
  end

  test "restart over MCP: restart_agent needs maintain; list_agents shows it" do
    admin = %{sub: "root", scopes: ["read", "operate", "execute", "maintain"], via: :basic}
    viewer = %{sub: "ada", scopes: ["read"], via: :basic}
    tool = fn name, args, who -> elem(Testor.MCP.Tools.call(name, args, who, "http://testor"), 1) end
    names = fn who -> Enum.map(Testor.MCP.Tools.list(who), & &1["name"]) end

    assert "list_agents" in names.(viewer)
    refute "restart_agent" in names.(viewer)
    assert "restart_agent" in names.(admin)

    assert %{"isError" => true} = tool.("restart_agent", %{"agent" => "mac-agent"}, viewer)
    assert %{"isError" => true} = tool.("restart_agent", %{}, admin)

    assert %{"isError" => false, "structuredContent" => %{"agents" => "mac-agent", "update" => true}} =
             tool.("restart_agent", %{"agent" => "mac-agent", "update" => true}, admin)

    assert %{"structuredContent" => %{"agents" => %{"mac-agent" => %{"restart" => %{"state" => "asked"}}}}} =
             tool.("list_agents", %{}, viewer)
  end
end
