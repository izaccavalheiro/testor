defmodule Testor.Integration.EnrollTest do
  @moduledoc """
  Machines joining as agents with one-time codes (Testor.Enroll), the scripts testor serves them
  (Testor.Scripts), and token renewal, with users in auth.json as an operator sets them up.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import Plug.Test
  import Plug.Conn
  alias Testor.{Auth, Enroll, Scripts}
  alias Testor.Auth.{CLI, Guard}
  alias Testor.Web.Router

  @password "correct horse battery staple"
  @opts Router.init([])

  setup do
    Guard.reset()
    System.put_env("TESTOR_PASSWORD", @password)

    on_exit(fn ->
      System.delete_env("TESTOR_PASSWORD")

      for file <- [Auth.auth_file(), Auth.key_file(), Auth.TokenKeys.file(), Enroll.file()],
          do: File.rm_rf(file)

      Auth.reload()
      Guard.reset()
    end)
  end

  defp call(method, path, body \\ nil, headers \\ []) do
    conn =
      conn(method, path, if(is_binary(body), do: body, else: if(body, do: JSON.encode!(body), else: "")))
      |> put_req_header("content-type", "application/json")

    headers |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end) |> Router.call(@opts)
  end

  defp admin, do: [{"authorization", "Basic " <> Base.encode64("ada:#{@password}")}]
  defp bearer(token), do: [{"authorization", "Bearer " <> token}]
  defp body(conn), do: JSON.decode!(conn.resp_body)

  defp code(hours \\ 1) do
    assert %{status: 201} = made = call(:post, "/api/v1/agents/codes", %{"hours" => hours}, admin())
    body(made)["code"]
  end

  test "a code joins a machine once; its token reads the scripts and renews itself" do
    # Without authentication there are no agents to join.
    assert Enroll.create("x") == {:error, "authentication is off: agents need it (add a user first)"}

    capture_io(fn -> CLI.user("ada", "admin") end)
    Auth.reload()

    assert %{status: 201} = made = call(:post, "/api/v1/agents/codes", %{"hours" => 2}, admin())
    assert %{"code" => code, "expiresAt" => _, "command" => command} = body(made)
    assert command =~ "irm http://www.example.com:80/agent-install.ps1"
    assert command =~ "-Code #{code}"

    with_server =
      call(:post, "/api/v1/agents/codes", %{"server" => "https://testor.example"}, admin()) |> body()

    assert with_server["command"] =~ "-Server https://testor.example "

    assert %{status: 400} = call(:post, "/api/v1/agents/codes", %{"hours" => 0}, admin())
    assert %{status: 400} = call(:post, "/api/v1/agents/codes", "{not json", admin())
    assert %{status: 401} = call(:post, "/api/v1/agents/codes", %{}, [])

    # The code is the only credential; it works once.
    assert %{status: 201} = joined = call(:post, "/api/v1/enroll", %{"code" => code, "name" => "box-agent"})
    assert %{"agent" => "box-agent", "token" => token, "expiresIn" => days} = body(joined)
    assert days == 30 * 86_400
    assert %{status: 403} = call(:post, "/api/v1/enroll", %{"code" => code, "name" => "box-agent"})

    # The token works at once: the scripts and their hashes.
    assert %{status: 200} = listed = call(:get, "/api/v1/agent/scripts", nil, bearer(token))
    manifest = body(listed)

    for name <- ~w(run.ps1 agent.ps1 device.ps1 agent-install.ps1 sysinfo.ps1),
        do: assert(manifest[name]["sha256"])

    assert %{status: 200} = script = call(:get, "/api/v1/agent/scripts/agent.ps1", nil, bearer(token))

    assert :crypto.hash(:sha256, script.resp_body) |> Base.encode16(case: :lower) ==
             manifest["agent.ps1"]["sha256"]

    assert %{status: 404} = call(:get, "/api/v1/agent/scripts/secrets.json", nil, bearer(token))
    assert File.dir?(Scripts.dir())

    # The installer goes without credentials; what it does needs a code.
    assert %{status: 200, resp_body: installer} = call(:get, "/agent-install.ps1")
    assert installer =~ "agent-install.ps1"

    # Renewal: a new token for the same agent.
    assert %{status: 200} = renewed = call(:post, "/api/v1/agent/token", "{}", bearer(token))
    assert %{"agent" => "box-agent", "token" => new} = body(renewed)
    assert %{status: 200} = call(:get, "/api/v1/agent/scripts", nil, bearer(new))

    # Joining again renews the same agent; a name someone else holds is refused.
    assert %{status: 201} = call(:post, "/api/v1/enroll", %{"code" => code(), "name" => "box-agent"})
    assert %{status: 409} = call(:post, "/api/v1/enroll", %{"code" => code(), "name" => "ada"})
    assert %{status: 400} = call(:post, "/api/v1/enroll", %{"code" => code(), "name" => "no spaces"})
    assert %{status: 400} = call(:post, "/api/v1/enroll", "{not json")

    # An expired code is refused and dropped.
    short = code(0.0002)
    Process.sleep(1_000)
    assert %{status: 403} = call(:post, "/api/v1/enroll", %{"code" => short, "name" => "late-agent"})
  end

  test "wrong codes count as failed attempts: the address is held back" do
    capture_io(fn -> CLI.user("ada", "admin") end)
    Auth.reload()

    statuses =
      for _ <- 1..30, do: call(:post, "/api/v1/enroll", %{"code" => "guess", "name" => "x-agent"}).status

    assert 403 in statuses
    assert 429 in statuses
    assert %{status: 429} = call(:post, "/api/v1/enroll", %{"code" => "", "name" => "x-agent"})
  end

  test "the CLI prints a join code and the command" do
    capture_io(fn -> CLI.user("ada", "admin") end)
    Auth.reload()
    out = capture_io(fn -> CLI.join("http://runner:6767/", 1) end)
    assert out =~ "join code, valid until"
    assert out =~ "-Server http://runner:6767 -Code "
    assert_raise CLI.Error, fn -> CLI.join("http://runner:6767", 0) end
  end

  test "with authentication off, an agent's own requests need a signed-in agent" do
    for {method, path} <- [
          {:post, "/api/v1/agent/token"},
          {:get, "/api/v1/agent/commands"},
          {:post, "/api/v1/agent/cleanup"}
        ] do
      assert %{status: 403} = call(method, path, "{}")
    end
  end
end
