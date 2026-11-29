defmodule Testor.AgentCommandsTest do
  @moduledoc "Space cleanup from the dashboard: one agent, all of them, testor's own machine."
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
  defp commands(agent), do: call(:get, "/api/v1/agent/commands", nil, agent) |> body()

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
end
