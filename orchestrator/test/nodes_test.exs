defmodule Testor.NodesTest do
  @moduledoc "Agents' machines: device stats they report, kept per node and served to the dashboard and API."
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  alias Testor.{Events, Nodes, Views}
  alias Testor.Auth.{Guard, Password}
  alias Testor.Web.Router

  @password "correct horse battery"
  @opts Router.init([])

  @static %{
    "host" => "mac",
    "platform" => "macos",
    "os" => %{"name" => "macOS 15.5"},
    "memory" => %{"total" => 8_000}
  }

  defp sample(at, extra \\ %{}) do
    Map.merge(
      %{
        "full" => false,
        "at" => at,
        "cpu" => 12.5,
        "memory" => %{"available" => 2_000},
        "disk" => %{"read" => nil, "write" => nil, "io" => 10, "active" => nil},
        "network" => [%{"name" => "en0", "rx" => 100, "tx" => 50}, %{"name" => "en1", "rx" => nil}]
      },
      extra
    )
  end

  setup do
    Guard.reset()
    Nodes.reset()
    hash = Password.hash(@password, 1000)

    Application.put_env(:testor, :auth, %{
      "users" => %{
        "ada" => %{"password" => hash, "role" => "viewer"},
        "mac-agent" => %{"password" => hash, "role" => "agent"}
      }
    })

    on_exit(fn ->
      Nodes.reset()
      Application.delete_env(:testor, :auth)
    end)

    :ok
  end

  defp call(method, path, body, user) do
    conn(method, path, if(body, do: JSON.encode!(body), else: ""))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Basic " <> Base.encode64("#{user}:#{@password}"))
    |> Router.call(@opts)
  end

  defp body(conn), do: JSON.decode!(conn.resp_body)

  test "an agent reports its machine; it is kept as a node, with a history, and broadcast" do
    Events.subscribe("global")

    put = call(:put, "/api/v1/agent/device", %{"static" => @static, "sample" => sample("t1")}, "mac-agent")
    # Someone watches (this test subscribes to "global"): full samples, every 3 s.
    assert %{status: 200} = put
    assert body(put) == %{"full" => true, "intervalMs" => 3_000}

    assert_receive {:event, "node_static", %{"node" => "mac-agent", "static" => %{"type" => "static"}}}
    assert_receive {:event, "node_device", %{"node" => "mac-agent", "point" => point}}
    assert point["cpu"] == 12.5
    assert point["mem"] == 75.0
    assert point["netRx"] == 100 and point["netTx"] == 50
    assert point["diskActive"] == nil and point["gpu"] == nil

    # A full sample, then a light one: the light one keeps what only full samples read.
    full =
      sample("t2", %{
        "full" => true,
        "gpu" => %{"util" => 40},
        "top" => [%{"pid" => 1}],
        "jobs" => %{"j1" => %{}}
      })

    assert %{status: 200} = call(:put, "/api/v1/agent/device", %{"sample" => full}, "mac-agent")
    assert %{status: 200} = call(:put, "/api/v1/agent/device", %{"sample" => sample("t3")}, "mac-agent")

    node = Nodes.get("mac-agent")
    assert node["sample"]["fullAt"] == "t2"
    assert node["sample"]["jobs"] == %{"j1" => %{}}
    assert node["sample"]["top"] == [%{"pid" => 1}]
    assert Enum.map(node["history"], & &1["t"]) == ["t1", "t2", "t3"]
    assert Enum.map(node["history"], & &1["gpu"]) == [nil, 40, nil]
    assert node["online"] and node["static"]["platform"] == "macos"

    # The dashboard's snapshot carries every node.
    assert %{"mac-agent" => %{"history" => [_, _, _]}} = Views.state()["nodes"]
  end

  test "nobody watching: light samples every 15 s; a node testor has no static of is asked for it" do
    assert body(call(:put, "/api/v1/agent/device", %{"sample" => sample("t1")}, "mac-agent")) ==
             %{"full" => false, "intervalMs" => 15_000, "static" => true}

    assert body(call(:put, "/api/v1/agent/device", %{"static" => @static}, "mac-agent")) ==
             %{"full" => false, "intervalMs" => 15_000}
  end

  test "what an agent sends is read with care: values that are not what they should be count as none" do
    odd = %{
      "at" => "t1",
      "cpu" => "lots",
      "memory" => "full",
      "disk" => 3,
      "gpu" => [1],
      "network" => [1, "x"]
    }

    assert %{status: 200} =
             call(:put, "/api/v1/agent/device", %{"static" => %{"memory" => 1}, "sample" => odd}, "mac-agent")

    assert %{status: 200} =
             call(:put, "/api/v1/agent/device", %{"static" => "no", "sample" => "no"}, "mac-agent")

    assert %{status: 200} = call(:put, "/api/v1/agent/device", nil, "mac-agent")

    [point] = Nodes.get("mac-agent")["history"]

    assert point == %{
             "t" => "t1",
             "cpu" => nil,
             "mem" => nil,
             "gpu" => nil,
             "diskRead" => nil,
             "diskWrite" => nil,
             "diskActive" => nil,
             "netRx" => 0,
             "netTx" => 0
           }

    # A body over the limit, or not a JSON object, is refused.
    assert %{status: 400} = call(:put, "/api/v1/agent/device", [1], "mac-agent")

    assert %{status: 413} =
             call(:put, "/api/v1/agent/device", %{"x" => String.duplicate("a", 1_100_000)}, "mac-agent")
  end

  test "only agents report, and only signed in" do
    assert %{status: 403} = call(:put, "/api/v1/agent/device", %{"sample" => sample("t")}, "ada")
    Application.delete_env(:testor, :auth)

    assert %{status: 403} =
             conn(:put, "/api/v1/agent/device", JSON.encode!(%{"sample" => sample("t")}))
             |> put_req_header("content-type", "application/json")
             |> Router.call(@opts)

    assert Nodes.list() == []
  end

  test "the API lists testor's machine first, then the nodes; one node by name" do
    call(:put, "/api/v1/agent/device", %{"static" => @static, "sample" => sample("t1")}, "mac-agent")

    assert [
             %{"local" => true, "name" => here, "online" => true},
             %{"local" => false, "name" => "mac-agent", "online" => true}
           ] =
             body(call(:get, "/api/v1/nodes", nil, "ada"))["data"]

    assert here == Views.host()
    assert %{"local" => true, "history" => _} = body(call(:get, "/api/v1/nodes/#{here}", nil, "ada"))
    assert %{"local" => false, "history" => [_]} = body(call(:get, "/api/v1/nodes/mac-agent", nil, "ada"))
    assert %{status: 404} = call(:get, "/api/v1/nodes/nowhere", nil, "ada")
  end

  test "a node silent for two minutes is offline; for a day, forgotten" do
    call(:put, "/api/v1/agent/device", %{"sample" => sample("t1")}, "mac-agent")
    Nodes.age("mac-agent", 121)
    assert [%{"name" => "mac-agent", "online" => false}] = Nodes.list()
    assert %{"online" => false} = Nodes.snapshot()["mac-agent"]

    Nodes.age("mac-agent", 86_400)
    assert Nodes.list() == []
    assert Nodes.get("mac-agent") == nil
    assert Nodes.snapshot() == %{}
  end

  test "the history keeps the last 360 points" do
    for i <- 1..365, do: Nodes.report("mac-agent", %{"sample" => sample("t#{i}")})
    history = Nodes.get("mac-agent")["history"]
    assert length(history) == 360
    assert hd(history)["t"] == "t6" and List.last(history)["t"] == "t365"
  end

  test "a light sample with nothing before it is kept as it is" do
    assert Nodes.merge_light(%{"full" => false, "cpu" => 1}, nil) == %{"full" => false, "cpu" => 1}
  end
end
