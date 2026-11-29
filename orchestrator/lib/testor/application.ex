defmodule Testor.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    base = [
      {Registry, keys: :duplicate, name: Testor.EventRegistry},
      {Registry, keys: :unique, name: Testor.TrackerRegistry},
      # One entry per open event stream, under its user or address (Testor.Web.SSE's limits).
      {Registry, keys: :duplicate, name: Testor.StreamRegistry},
      {Task.Supervisor, name: Testor.TaskSupervisor},
      Testor.Auth.Guard
    ]

    # The tests start the server themselves (server/0), once they have chosen their folders.
    server = if Application.get_env(:testor, :start_server, true), do: server(), else: []
    Supervisor.start_link(base ++ server, strategy: :one_for_one, name: Testor.Supervisor)
  end

  @doc "The processes that follow the runs and serve them, in start order."
  def server do
    [
      {DynamicSupervisor, name: Testor.TrackerSupervisor, strategy: :one_for_one}
    ] ++
      if(Testor.Jobs.Postgres.enabled?(), do: [Testor.Jobs.Postgres], else: []) ++
      [
        Testor.Cluster,
        # Where runs are kept (the home, or a bucket), before the store that reads them.
        Testor.Storage,
        Testor.Storage.Shared,
        Testor.Store,
        Testor.Jobs,
        # What MCP tools that queue work may spend (mcp.jobBudget).
        Testor.Budget,
        Testor.Schedules,
        Testor.Approvals,
        Testor.Hub,
        Testor.Sessions,
        Testor.Stats,
        Testor.Janitor,
        Testor.Device,
        # Device stats agents send from their machines (runner/device.ps1).
        Testor.Nodes,
        Testor.AgentCommands,
        Testor.Maintenance,
        Testor.Audit,
        # Certificates from ACME (tls.acme in config.json): the renewer, and the plain-HTTP
        # listener of its challenges when httpPort is set.
        Testor.Acme
      ] ++ List.wrap(Testor.Acme.http_child()) ++ [{Bandit, bandit_options()}]
  end

  @doc """
  The HTTP server's options. With `TESTOR_TLS_CERT` and `TESTOR_TLS_KEY` (PEM files) it speaks
  HTTPS only, with Plug's strong cipher suite (TLS 1.2 and 1.3): a reverse proxy is optional.
  With `tls.acme` in config.json instead, it speaks HTTPS with certificates from an ACME CA
  (`Testor.Acme`).
  """
  def bandit_options(port \\ Application.fetch_env!(:testor, :port)) do
    base = [plug: Testor.Web.Router, ip: Application.get_env(:testor, :ip, {0, 0, 0, 0}), port: port]

    case {Application.get_env(:testor, :tls_cert), Application.get_env(:testor, :tls_key)} do
      {cert, key} when is_binary(cert) and is_binary(key) ->
        base ++ [scheme: :https, certfile: cert, keyfile: key, cipher_suite: :strong]

      _ ->
        # With tls.acme, HTTPS from the certificates Testor.Acme orders.
        base ++ (Testor.Acme.tls_options() || [])
    end
  end
end
