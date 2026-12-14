defmodule Testor.Web.ApiV1 do
  @moduledoc """
  The versioned API, `/api/v1`: stable paths and shapes for scripts, CI and other programs,
  described by `GET /api/v1/openapi.json` (OpenAPI 3.1). Collections answer
  `{"data": [...]}` (with `"next"` where they page), errors `{"error": {"code", "message"}}`,
  except the token endpoint, which answers errors as OAuth 2.0 does (RFC 6749, 5.2).

  The dashboard keeps its own routes (`/api/*`, `/events`); both read the same data.
  """
  use Plug.Router
  import Testor.Web.Reply
  alias Testor.{Auth, Device, Janitor, Jobs, Maintenance, Nodes, Query, Remote, Sessions, Stats, Views}
  alias Testor.Web.{Actions, OpenAPI, SSE}

  plug(:match)
  plug(:dispatch)

  get "/health" do
    json(conn, 200, Views.health(conn.assigns[:principal]))
  end

  get "/openapi.json" do
    json(conn, 200, OpenAPI.spec())
  end

  # --- authentication ------------------------------------------------------------------------

  # The OAuth 2.0 client credentials grant (RFC 6749, 4.4) with the user's Basic credentials.
  post "/auth/token" do
    settings = Auth.settings()

    with true <- settings.enabled || {:off, conn},
         {:ok, params, conn} <- body_params(conn),
         true <- params["grant_type"] in [nil, "client_credentials"] || {:grant, conn} do
      case Auth.issue_token(conn.assigns.principal, params, settings) do
        {:ok, token} ->
          conn |> put_resp_header("pragma", "no-cache") |> json(200, token)

        {:error, :invalid_client} ->
          conn
          |> put_resp_header("www-authenticate", ~s(Basic realm="testor", charset="UTF-8"))
          |> oauth_error(
            401,
            "invalid_client",
            "a token is obtained with Basic credentials, not with a token"
          )

        {:error, :invalid_scope} ->
          oauth_error(conn, 400, "invalid_scope", "scope must be a non-empty subset of the user's scopes")

        {:error, :invalid_request} ->
          oauth_error(conn, 400, "invalid_request", "expires_in must be a number of seconds, 60 or more")
      end
    else
      {:off, conn} ->
        oauth_error(conn, 400, "invalid_request", "authentication is off: there are no tokens")

      {:grant, conn} ->
        oauth_error(conn, 400, "unsupported_grant_type", "only client_credentials is supported")

      {:error, conn} ->
        conn
    end
  end

  get "/auth/me" do
    principal = conn.assigns.principal

    json(conn, 200, %{
      "authEnabled" => principal.via != :none,
      "user" => principal.sub,
      "via" => to_string(principal.via),
      "scopes" => principal.scopes,
      # The projects this principal may see; null for every project.
      "projects" => Testor.Access.projects(principal),
      # A role per project, when the user has one: {"web*": "operator"}.
      "projectRoles" =>
        case Testor.Access.project_roles(principal) do
          nil -> nil
          roles -> Map.new(roles, &{&1.pattern, &1.role})
        end,
      "expiresAt" => principal[:exp]
    })
  end

  # --- runs ----------------------------------------------------------------------------------

  get "/runs" do
    conn = fetch_query_params(conn)

    case run_filters(conn.query_params) do
      {:ok, opts} ->
        principal = conn.assigns.principal
        {runs, next} = Query.runs(Map.put(opts, :allow, &Testor.Access.allowed?(principal, &1)))
        json(conn, 200, %{"data" => runs, "next" => next})

      {:error, message} ->
        error(conn, 400, "bad_request", message)
    end
  end

  get "/runs/:id" do
    with_id(conn, id, fn conn ->
      case Views.run_snapshot(id) do
        nil ->
          error(conn, 404, "not_found", "no such run")

        snapshot ->
          snapshot = snapshot |> Map.drop(["log", "truncated"]) |> Map.update!("run", &Query.compact/1)
          json(conn, 200, snapshot)
      end
    end)
  end

  # ?by=agent: the attestation the agent that ran it signed (runs from other machines).
  get "/runs/:id/report.junit.xml" do
    export(conn, id, "application/xml", &Testor.Reports.Export.junit/2)
  end

  get "/runs/:id/report.ctrf.json" do
    export(conn, id, "application/json", &(&1 |> Testor.Reports.Export.ctrf(&2) |> JSON.encode!()))
  end

  get "/runs/:id/attestation" do
    with_id(conn, id, fn conn ->
      conn = fetch_query_params(conn)
      Testor.Storage.local(id)

      file =
        if conn.query_params["by"] == "agent", do: Remote.agent_file(id), else: Testor.Attestation.file(id)

      case Testor.Files.read_json(file) do
        {:ok, envelope} ->
          json(conn, 200, envelope)

        :error ->
          error(
            conn,
            404,
            "not_found",
            "no attestation: the run is unknown, still running, or not signed yet"
          )
      end
    end)
  end

  # The spec files that fail, take and retry most (Testor.Query.hotspots/3).
  get "/projects/:project/hotspots" do
    conn = fetch_query_params(conn)
    limit = int(conn.query_params["limit"], 200, 1, 1000)
    json(conn, 200, %{"data" => Query.hotspots(project, conn.query_params["kind"], limit)})
  end

  get "/projects/:project/flaky" do
    conn = fetch_query_params(conn)
    json(conn, 200, %{"data" => Query.flaky(project, conn.query_params["kind"])})
  end

  # The latest result as an SVG badge (Testor.Badge); public for config.json's publicBadges.
  get "/projects/:project/badge.svg" do
    conn = fetch_query_params(conn)

    conn
    |> put_resp_content_type("image/svg+xml")
    # Badges are fetched through caching proxies (GitHub's camo): always ask again.
    |> put_resp_header("cache-control", "no-cache, max-age=0")
    |> put_resp_header("content-security-policy", "default-src 'none'; style-src 'unsafe-inline'")
    |> send_resp(200, Testor.Badge.svg(project, conn.query_params["kind"], conn.query_params["metric"]))
  end

  # DORA's four metrics of the runs of the task that delivers the project (Testor.Dora).
  get "/projects/:project/dora" do
    conn = fetch_query_params(conn)
    kind = conn.query_params["kind"] || "deploy"
    days = int(conn.query_params["days"], 30, 1, 365)
    json(conn, 200, Testor.Dora.metrics(project, kind, days))
  end

  get "/audit" do
    conn = fetch_query_params(conn)
    limit = int(conn.query_params["limit"], 100, 1, 1000)
    # Entries first: reading them waits for those still being written, so the check below
    # covers the same file.
    entries = Testor.Audit.tail(limit)
    {public, _} = Testor.Attestation.keypair()

    verified =
      case Testor.Audit.verify(public) do
        {:ok, entries} -> %{"ok" => true, "entries" => entries}
        {:error, line, reason} -> %{"ok" => false, "line" => line, "reason" => to_string(reason)}
      end

    json(conn, 200, %{"entries" => entries, "verified" => verified})
  end

  # A one-time code for a machine to join as an agent (Testor.Enroll), with the command that
  # does it there.
  post "/agents/codes" do
    with {:ok, params, conn} <- body_params(conn) do
      case Testor.Enroll.create(Testor.Auth.who(conn.assigns.principal), params["hours"] || 24) do
        {:ok, made} ->
          url = params["server"] || "#{conn.scheme}://#{conn.host}:#{conn.port}"
          json(conn, 201, Map.put(made, "command", install_command(url, made["code"])))

        {:error, message} ->
          error(conn, 400, "bad_request", message)
      end
    else
      {:error, conn} -> conn
    end
  end

  # Without credentials: the code is the credential (Testor.Web.Auth.public?/1).
  post "/enroll" do
    with {:ok, params, conn} <- body_params(conn) do
      address = conn.remote_ip |> :inet.ntoa() |> to_string()

      case Testor.Enroll.redeem(params["code"], params["name"], address) do
        {:ok, joined} ->
          json(conn, 201, joined)

        {:error, status, message} ->
          error(conn, status, if(status == 429, do: "rate_limited", else: "forbidden"), message)
      end
    else
      {:error, conn} -> conn
    end
  end

  # Space cleanup on the machines (Testor.AgentCommands, Testor.Maintenance.clean_now/1): one
  # agent ("agent"), testor's own machine ("testor": true), or all of them ("all": true).
  post "/agents/cleanup" do
    with {:ok, params, conn} <- body_params(conn) do
      by = Testor.Auth.who(conn.assigns.principal)
      all = params["all"] == true
      agent = params["agent"]

      cond do
        not all and params["testor"] != true and not is_binary(agent) ->
          error(conn, 400, "bad_request", "name an agent, \"testor\": true or \"all\": true")

        is_binary(agent) and not Testor.Auth.valid_name?(agent) ->
          error(conn, 400, "bad_request", "bad agent name")

        true ->
          if all, do: Testor.AgentCommands.request_cleanup(:all)
          if is_binary(agent), do: Testor.AgentCommands.request_cleanup(agent)

          testor =
            if all or params["testor"] == true,
              do: if(match?({:ok, _}, Testor.Maintenance.clean_now(by)), do: "started", else: "busy")

          Testor.Audit.record("cleanup_requested", %{"by" => by, "agent" => agent, "all" => all})
          json(conn, 202, %{"agents" => if(all, do: "all", else: agent), "testor" => testor})
      end
    else
      {:error, conn} -> conn
    end
  end

  # The Machines panel: each agent's cleanup and restart (Testor.AgentCommands.state/0), the
  # agents seen lately included, and testor's own last cleanup.
  get "/agents/cleanup" do
    json(conn, 200, %{
      "agents" => Testor.AgentCommands.Views.agents(),
      "testor" => Testor.Maintenance.state()["lastClean"]
    })
  end

  # Restarts an agent ("agent") or all of them ("all": true) once it has no job running; with
  # "update": true it replaces its scripts with testor's first.
  post "/agents/restart" do
    with {:ok, params, conn} <- body_params(conn) do
      by = Testor.Auth.who(conn.assigns.principal)

      case Testor.AgentCommands.Views.restart(params, by) do
        {:ok, answer} -> json(conn, 202, answer)
        {:error, message} -> error(conn, 400, "bad_request", message)
      end
    else
      {:error, conn} -> conn
    end
  end

  # What the dashboard asked this agent to do (polled while it waits for work). `boot` names the
  # agent's process, so testor sees it come back after a restart.
  get "/agent/commands" do
    case signed_in(conn) do
      {:ok, agent} ->
        boot = fetch_query_params(conn).query_params["boot"]
        boot = if is_binary(boot) and byte_size(boot) <= 64, do: boot
        json(conn, 200, Testor.AgentCommands.take(agent, boot))

      {:error, conn} ->
        conn
    end
  end

  post "/agent/restart" do
    with {:ok, agent} <- signed_in(conn),
         {:ok, params, conn} <- body_params(conn) do
      Testor.AgentCommands.restarting(agent, Map.take(params, ["updated", "errors"]))
      json(conn, 200, %{"ok" => true})
    else
      {:error, conn} -> conn
    end
  end

  post "/agent/cleanup" do
    with {:ok, agent} <- signed_in(conn),
         {:ok, params, conn} <- body_params(conn) do
      Testor.AgentCommands.done(agent, Map.take(params, ["removed", "freed", "errors"]))
      json(conn, 200, %{"ok" => true})
    else
      {:error, conn} -> conn
    end
  end

  # An agent's next token, before its current one expires.
  post "/agent/token" do
    case signed_in(conn) do
      {:ok, agent} -> json(conn, 200, Testor.Enroll.renew(agent))
      {:error, conn} -> conn
    end
  end

  # The agent's scripts, to install and to update (Testor.Scripts).
  get "/agent/scripts" do
    json(conn, 200, Testor.Scripts.manifest())
  end

  get "/agent/scripts/:name" do
    case Testor.Scripts.path(name) do
      nil -> error(conn, 404, "not_found", "no script #{name}")
      file -> conn |> put_resp_content_type("text/plain") |> send_file(200, file)
    end
  end

  get "/agents" do
    json(conn, 200, %{
      "data" => Testor.AgentKeys.all() |> Enum.map(fn {name, key} -> Map.put(key, "agent", name) end)
    })
  end

  put "/agent/jobs/:id/attestation" do
    with_agent(conn, id, fn conn, agent ->
      case body_params(conn, 1_048_576) do
        {:ok, envelope, conn} -> id |> Remote.attest(agent, envelope) |> remote_reply(conn)
        {:error, conn} -> conn
      end
    end)
  end

  get "/attestation/key" do
    json(conn, 200, Testor.Attestation.public_key())
  end

  # One character per line of the log, `o` (stdout) or `e` (stderr): how a client replays it.
  get "/runs/:id/streams" do
    with_id(conn, id, fn conn ->
      conn = fetch_query_params(conn)
      from_offset(conn, streams_file(id))
    end)
  end

  get "/runs/:id/digest" do
    with_id(conn, id, fn conn ->
      conn = fetch_query_params(conn)

      case Testor.Digest.get(id) do
        nil ->
          error(conn, 404, "not_found", "no such run")

        digest ->
          if conn.query_params["format"] == "text",
            do: conn |> put_resp_content_type("text/plain") |> send_resp(200, Testor.Digest.text(digest)),
            else: json(conn, 200, digest)
      end
    end)
  end

  # With ?offset= (bytes), the log from there as it is: what a client following the run reads
  # next; else its tail, or the lines matching ?grep=.
  get "/runs/:id/log" do
    with_id(conn, id, fn conn ->
      conn = fetch_query_params(conn)
      params = conn.query_params

      if Map.has_key?(params, "offset") do
        from_offset(conn, Testor.Config.log_file(id))
      else
        tail = int(params["tail"], 512 * 1024, 1, Testor.Query.max_tail())
        context = int(params["context"], 0, 0, 20)
        log = Query.log(id, tail, params["grep"], context)

        conn
        |> put_resp_header("x-log-size", to_string(log.size))
        |> put_resp_header("x-log-truncated", to_string(log.truncated))
        |> then(&if(log.matches, do: put_resp_header(&1, "x-log-matches", to_string(log.matches)), else: &1))
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_content_type("text/plain")
        |> send_resp(200, log.text)
      end
    end)
  end

  get "/runs/:id/events" do
    with_id(conn, id, &SSE.run(&1, id))
  end

  post "/runs/:id/cancel" do
    with_id(conn, id, &reply(&1, Actions.cancel(id), 200))
  end

  delete "/runs/:id" do
    with_id(conn, id, &reply(&1, Actions.delete(id), 200))
  end

  # --- the rest ------------------------------------------------------------------------------

  get "/events" do
    SSE.global(conn)
  end

  get "/projects" do
    json(conn, 200, %{"data" => Testor.Access.filter(Query.projects(), conn.assigns.principal)})
  end

  get "/sessions" do
    json(conn, 200, %{"data" => Sessions.list()})
  end

  get "/stats" do
    json(conn, 200, Stats.get())
  end

  get "/device" do
    json(conn, 200, Device.snapshot())
  end

  get "/queue" do
    queue = Testor.Jobs.queue()
    json(conn, 200, %{queue | "jobs" => Testor.Access.filter(queue["jobs"], conn.assigns[:principal])})
  end

  # The machines runs happen on: testor's own (`local`) and those agents report from.
  get "/nodes" do
    local = Device.snapshot()

    here = %{
      "name" => Views.host(),
      "local" => true,
      "static" => local["static"],
      "sample" => local["sample"],
      "online" => true
    }

    json(conn, 200, %{"data" => [here | Enum.map(Nodes.list(), &Map.put(&1, "local", false))]})
  end

  get "/nodes/:name" do
    cond do
      name == Views.host() -> json(conn, 200, Map.put(Device.snapshot(), "local", true))
      node = Nodes.get(name) -> json(conn, 200, Map.put(node, "local", false))
      true -> error(conn, 404, "not_found", "no such node")
    end
  end

  get "/screenshots" do
    json(conn, 200, %{"data" => Testor.Access.filter(Views.screenshots_all(), conn.assigns.principal)})
  end

  get "/artifacts" do
    json(conn, 200, %{"data" => Testor.Access.filter(Views.artifacts_all(), conn.assigns.principal)})
  end

  post "/cleanup" do
    json(conn, 200, Janitor.run("api"))
  end

  get "/maintenance" do
    json(conn, 200, Maintenance.state())
  end

  post "/maintenance/scan" do
    json(conn, 202, Maintenance.scan())
  end

  post "/maintenance/clean" do
    case body_params(conn) do
      {:ok, params, conn} -> reply(conn, Actions.maintenance_clean(params), 202)
      {:error, conn} -> conn
    end
  end

  # --- jobs and agents (Testor.Jobs) ---------------------------------------------------------

  get "/jobs" do
    conn = fetch_query_params(conn)
    status = conn.query_params["status"]

    if status in [nil | Jobs.statuses()],
      do: json(conn, 200, %{"data" => Testor.Access.filter(Jobs.list(status), conn.assigns.principal)}),
      else: error(conn, 400, "bad_request", "status is one of #{Enum.join(Jobs.statuses(), ", ")}")
  end

  get "/jobs/:id" do
    with_id(conn, id, fn conn ->
      case Jobs.get(id) do
        nil -> error(conn, 404, "not_found", "no such job")
        job -> json(conn, 200, job)
      end
    end)
  end

  # Approvals of what AI agents ask for (Testor.Approvals).
  get "/approvals" do
    conn = fetch_query_params(conn)
    list = Testor.Approvals.list(conn.query_params["status"])
    json(conn, 200, %{"data" => Testor.Access.filter(list, conn.assigns.principal)})
  end

  get "/approvals/:id" do
    case Testor.Approvals.get(id) do
      %{} = approval ->
        if Testor.Access.allowed?(conn.assigns.principal, approval["project"]),
          do: json(conn, 200, approval),
          else: error(conn, 404, "not_found", "no approval #{id}")

      nil ->
        error(conn, 404, "not_found", "no approval #{id}")
    end
  end

  post "/approvals/:id/:decision" when decision in ["approve", "deny"] do
    case Testor.Approvals.decide(
           id,
           conn.assigns.principal,
           if(decision == "approve", do: :approve, else: :deny)
         ) do
      {:ok, approval} ->
        json(conn, 200, approval)

      {:error, :not_found} ->
        error(conn, 404, "not_found", "no approval #{id}")

      {:error, :decided} ->
        error(conn, 409, "decided", "this approval is no longer pending")

      {:error, :own} ->
        error(conn, 403, "own_request", "someone other than who asked must decide")

      {:error, {:forbidden, scope}} ->
        error(conn, 403, "forbidden", "deciding needs the #{scope} scope on its project")
    end
  end

  # The board of other testors (Testor.Hub), each with the projects one may see.
  get "/hub" do
    conn = fetch_query_params(conn)

    case Testor.Hub.board(conn.query_params["label"]) do
      nil ->
        error(conn, 404, "not_found", "no hub: list testors in hub.json")

      testors ->
        principal = conn.assigns.principal

        data =
          Enum.map(
            testors,
            &Map.update!(&1, "projects", fn list -> Testor.Access.filter(list, principal) end)
          )

        json(conn, 200, %{"data" => data})
    end
  end

  # Release gates (Testor.Gates): whether a commit may ship, from signed results.
  get "/gates" do
    json(conn, 200, %{"data" => Testor.Access.filter(Testor.Gates.list(), conn.assigns.principal)})
  end

  get "/gates/:name" do
    conn = fetch_query_params(conn)

    with {:ok, gate} <- Testor.Gates.get(name),
         true <- Testor.Access.allowed?(conn.assigns.principal, gate["project"]) || {:error, :not_found},
         {:ok, result} <- Testor.Gates.evaluate(gate, conn.query_params["commit"]) do
      json(conn, 200, result)
    else
      {:error, :not_found} -> error(conn, 404, "not_found", "no gate #{name}")
      {:error, why} -> error(conn, 400, "bad_request", why)
    end
  end

  # config.json's schedules (Testor.Schedules), each with its next time, of the projects one sees.
  get "/schedules" do
    json(conn, 200, %{"data" => Testor.Access.filter(Testor.Schedules.list(), conn.assigns.principal)})
  end

  post "/jobs" do
    with {:ok, who} <- signed_in(conn),
         {:ok, params, conn} <- body_params(conn) do
      principal = conn.assigns.principal

      outcome =
        cond do
          not Testor.Access.permits?(principal, params["project"], "execute") ->
            {:error, :not_allowed}

          params["argv"] != nil and not Testor.Access.permits?(principal, params["project"], "exec") ->
            {:error, :no_exec}

          true ->
            Jobs.enqueue(params, who)
        end

      case outcome do
        {:error, :not_allowed} ->
          error(conn, 403, "forbidden", "#{who} has no access to that project")

        {:error, :no_exec} ->
          error(conn, 403, "forbidden", "a job with argv (exec mode) needs the exec scope on its project")

        {:ok, %{"argv" => argv} = job} ->
          Testor.Audit.record("exec", %{
            "who" => who,
            "job" => job["id"],
            "project" => job["project"],
            "argv" => argv
          })

          json(conn, 201, job)

        {:ok, job} ->
          json(conn, 201, job)

        {:error, :disabled} ->
          error(conn, 403, "execution_disabled", "jobs are off: set execution.enabled in config.json")

        {:error, :queue_unavailable} ->
          conn
          |> put_resp_header("retry-after", "10")
          |> error(503, "queue_unavailable", "the job queue's broker did not take the job; try again")

        {:error, message} ->
          error(conn, 400, "bad_request", message)
      end
    else
      {:error, conn} -> conn
    end
  end

  post "/jobs/:id/cancel" do
    with_id(conn, id, fn conn ->
      case Jobs.cancel(id) do
        {:ok, job} -> json(conn, 200, job)
        {:error, :not_found} -> error(conn, 404, "not_found", "no such job")
        {:error, :ended} -> error(conn, 409, "ended", "the job has ended")
      end
    end)
  end

  # An agent waits up to `wait` seconds (25 at most) for a job it can take: 200 with the job,
  # or 204 when there is none.
  post "/agent/lease" do
    with {:ok, agent} <- signed_in(conn),
         {:ok, params, conn} <- body_params(conn),
         :ok <- pin_key(conn, agent, params["key"]) do
      labels = if is_list(params["labels"]), do: Enum.filter(params["labels"], &is_binary/1), else: []
      wait = if is_integer(params["wait"]), do: params["wait"] |> max(0) |> min(25), else: 0
      deadline = System.monotonic_time(:millisecond) + wait * 1000

      # Pods that share an agent user tell themselves apart by name (the queue's warm hint).
      instance =
        if is_binary(params["instance"]), do: agent <> "/" <> String.slice(params["instance"], 0, 100)

      # What it says of itself, for get_capacity: its slots and how many are busy.
      slots = if is_integer(params["slots"]) and params["slots"] in 1..256, do: params["slots"], else: 1

      busy =
        if is_integer(params["busy"]) and params["busy"] in 0..256, do: min(params["busy"], slots), else: 0

      Jobs.seen(instance || agent, labels, slots, busy)

      # The projects it runs (agent.json), so an overloaded agent leaves a job only to one that can.
      projects =
        if is_list(params["projects"]), do: Enum.filter(params["projects"], &is_binary/1)

      # A standby agent (overflow) takes what waited, or what an overloaded agent passed on.
      # An agent that gives each job of a workspace a copy of its own ("copies", 0.23.0) may take
      # one whose workspace is busy; `only` limits it to the exclusive kinds it may add now.
      opts = [
        projects: projects,
        standby: params["standby"] == true,
        copies: is_integer(params["copies"]) and params["copies"] >= 1,
        only: only_kinds(params["only"])
      ]

      # Asked to restart: no new job until it has (its running jobs end; it restarts idle).
      lease =
        if Testor.AgentCommands.draining?(agent) do
          Jobs.draining(instance || agent)
          Process.sleep(max(deadline - System.monotonic_time(:millisecond), 0))
          :none
        else
          wait_for_job(agent, labels, deadline, conn.assigns.principal, instance, opts)
        end

      case lease do
        {:ok, job} -> json(conn, 200, job)
        :none -> send_resp(conn, 204, "")
      end
    else
      {:error, conn} -> conn
    end
  end

  # The agent's machine: its device stats (runner/device.ps1); the answer says how to sample next.
  put "/agent/device" do
    with {:ok, agent} <- signed_in(conn),
         {:ok, params, conn} <- body_params(conn, 1_048_576) do
      json(conn, 200, Nodes.report(agent, params))
    else
      {:error, conn} -> conn
    end
  end

  post "/agent/jobs/:id/heartbeat" do
    with_agent(conn, id, fn conn, agent -> Jobs.heartbeat(id, agent) |> agent_reply(conn) end)
  end

  post "/agent/jobs/:id/finish" do
    with_agent(conn, id, fn conn, agent ->
      case body_params(conn) do
        {:ok, params, conn} -> Jobs.finish(id, agent, params) |> agent_reply(conn)
        {:error, conn} -> conn
      end
    end)
  end

  # An identity token for the job (Testor.Auth.JobTokens), to trade for cloud credentials.
  post "/agent/jobs/:id/token" do
    with_agent(conn, id, fn conn, agent ->
      with {:ok, params, conn} <- body_params(conn),
           {:ok, job} <- Jobs.held(id, agent) do
        case Testor.Auth.JobTokens.issue(Testor.Auth.settings(), job, agent, params["audience"]) do
          {:ok, token} ->
            json(conn, 200, token)

          {:error, :audience} ->
            error(conn, 400, "audience", "the audience is not one of jobTokens.audiences")

          {:error, :off} ->
            error(conn, 404, "off", "testor issues no job tokens (jobTokens in auth.json)")
        end
      else
        {:error, %Plug.Conn{} = conn} -> conn
        error -> agent_reply(error, conn)
      end
    end)
  end

  # A remote agent's run (Testor.Remote): its record, its log in chunks, its files.
  put "/agent/jobs/:id/run" do
    with_agent(conn, id, fn conn, agent ->
      case body_params(conn) do
        {:ok, params, conn} -> id |> Remote.record(agent, params) |> remote_reply(conn)
        {:error, conn} -> conn
      end
    end)
  end

  post "/agent/jobs/:id/log" do
    with_agent(conn, id, fn conn, agent ->
      conn = fetch_query_params(conn)

      offset =
        case Integer.parse(conn.query_params["offset"] || "") do
          {n, ""} when n >= 0 -> n
          _ -> nil
        end

      case read_body(conn, length: Application.get_env(:testor, :remote_chunk_max, 1_048_576)) do
        {:ok, data, conn} when is_integer(offset) ->
          case Remote.append_log(id, agent, offset, data) do
            {:ok, size} -> json(conn, 200, %{"size" => size})
            error -> remote_reply(error, conn)
          end

        {:ok, _data, conn} ->
          error(conn, 400, "bad_request", "offset is the size of the log before this chunk")

        {_, _data, conn} ->
          error(conn, 413, "too_large", "a log chunk is 1 MB at most")
      end
    end)
  end

  put "/agent/jobs/:id/files/:area/*path" do
    with_agent(conn, id, fn conn, agent ->
      case read_body(conn, length: Application.get_env(:testor, :remote_file_max, 64 * 1024 * 1024)) do
        {:ok, data, conn} ->
          case Remote.put_file(id, agent, area, path, data) do
            {:ok, bytes} -> json(conn, 200, %{"bytes" => bytes})
            error -> remote_reply(error, conn)
          end

        {_, _data, conn} ->
          error(conn, 413, "too_large", "a file is 64 MB at most")
      end
    end)
  end

  # Spec files ranked for a change (Testor.Impact).
  post "/projects/:project/impact" do
    with {:ok, params, conn} <- body_params(conn, 1_048_576),
         :ok <- project_name(conn, project) do
      limit = if is_integer(params["limit"]) and params["limit"] in 1..2000, do: params["limit"], else: 50

      case Testor.Impact.changed(params["changed"]) do
        {:ok, changed} -> json(conn, 200, %{"data" => Testor.Impact.rank(project, changed, limit)})
        {:error, message} -> error(conn, 400, "bad_request", message)
      end
    else
      {:error, conn} -> conn
    end
  end

  # --- watch sessions (docs/handoff.md) -------------------------------------------------------
  # A job that stays leased while its client sends the snapshots of its working tree.

  post "/watches" do
    with {:ok, who} <- signed_in(conn),
         {:ok, params, conn} <- body_params(conn) do
      params = Map.merge(params, %{"watch" => true, "kind" => params["kind"] || "watch"})

      case Testor.Access.permits?(conn.assigns.principal, params["project"], "execute") &&
             Jobs.enqueue(params, who) do
        false ->
          error(conn, 403, "forbidden", "#{who} has no access to that project")

        {:ok, job} ->
          json(conn, 201, job)

        {:error, :disabled} ->
          error(conn, 403, "execution_disabled", "jobs are off: set execution.enabled in config.json")

        {:error, message} ->
          error(conn, 400, "bad_request", "#{message}")
      end
    else
      {:error, conn} -> conn
    end
  end

  post "/watches/:id/changes" do
    with_id(conn, id, fn conn ->
      case body_params(conn) do
        {:ok, %{"snapshot" => snapshot}, conn} when is_binary(snapshot) ->
          with {:ok, hex} <- Testor.Snapshots.parse_id(snapshot),
               %{"project" => project} <- Jobs.stored(id),
               {:ok, _} <- Testor.Snapshots.manifest(project, hex) do
            id |> Jobs.watch_change(snapshot) |> watch_reply(conn)
          else
            _ -> error(conn, 400, "bad_request", "snapshot is a stored snapshot of the session's project")
          end

        {:ok, _, conn} ->
          error(conn, 400, "bad_request", "{snapshot}: the working tree's new snapshot")

        {:error, conn} ->
          conn
      end
    end)
  end

  post "/watches/:id/heartbeat" do
    with_id(conn, id, fn conn -> id |> Jobs.watch_seen() |> watch_reply(conn) end)
  end

  delete "/watches/:id" do
    with_id(conn, id, fn conn ->
      case Jobs.cancel(id) do
        {:ok, job} -> json(conn, 200, job)
        _ -> error(conn, 404, "not_found", "no such session, or it has ended")
      end
    end)
  end

  # The agent of a watch session waits (?wait=, 25 s at most) for a change after ?after=.
  get "/agent/jobs/:id/changes" do
    with_agent(conn, id, fn conn, agent ->
      conn = fetch_query_params(conn)
      after_seq = int(conn.query_params["after"], 0, 0, 1_000_000_000)
      deadline = System.monotonic_time(:millisecond) + int(conn.query_params["wait"], 0, 0, 25) * 1000

      case wait_for_change(id, agent, after_seq, deadline) do
        {:ok, job} -> json(conn, 200, %{"seq" => job["seq"], "snapshot" => job["snapshot"]})
        :none -> send_resp(conn, 204, "")
        error -> agent_reply(error, conn)
      end
    end)
  end

  post "/agent/jobs/:id/streams" do
    with_agent(conn, id, fn conn, agent ->
      conn = fetch_query_params(conn)
      offset = int(conn.query_params["offset"], -1, -1, 1_000_000_000_000)

      with {:ok, data, conn} <- read_body(conn, length: 262_144) |> whole_body(262_144),
           true <-
             offset >= 0 || {:error, error(conn, 400, "bad_request", "offset is the size before this chunk")} do
        case Remote.append_streams(id, agent, offset, data) do
          {:ok, size} -> json(conn, 200, %{"size" => size})
          error -> remote_reply(error, conn)
        end
      else
        {:error, conn} -> conn
      end
    end)
  end

  # --- snapshots and incremental state (Testor.Snapshots, Testor.States) ---------------------
  # Sent by who may execute jobs (scope execute); read by agents, under /agent (scope agent).

  post "/projects/:project/snapshots" do
    with {:ok, _who} <- signed_in(conn),
         :ok <- project_name(conn, project),
         {:ok, params, conn} <- body_params(conn, 32 * 1_048_576) do
      case Testor.Snapshots.offer(project, params) do
        {:ok, %{"stored" => true} = answer} -> json(conn, 201, answer)
        {:ok, answer} -> json(conn, 200, answer)
        {:error, {:store, _}} -> unavailable(conn)
        {:error, message} -> error(conn, 400, "bad_request", message)
      end
    else
      {:error, conn} -> conn
    end
  end

  put "/blobs/:digest" do
    with {:ok, _who} <- signed_in(conn),
         {:ok, hex} <- Testor.Snapshots.parse_id(digest) |> found(conn),
         {:ok, path, conn} <- receive_file(conn, Testor.Snapshots.settings()["maxFileMB"] * 1_048_576) do
      try do
        case Testor.Snapshots.put_blob(hex, path) do
          :ok -> json(conn, 201, %{"id" => digest})
          {:error, :digest} -> error(conn, 400, "digest", "the body's SHA-256 is not #{digest}")
          {:error, _} -> unavailable(conn)
        end
      after
        File.rm(path)
      end
    else
      {:error, conn} -> conn
    end
  end

  get "/projects/:project/state/:name" do
    conn = fetch_query_params(conn)

    with {:ok, _who} <- signed_in(conn),
         :ok <- project_name(conn, project) do
      read_state(conn, project, name, conn.query_params["branch"])
    else
      {:error, conn} -> conn
    end
  end

  get "/agent/projects/:project/snapshots/:id" do
    with {:ok, who} <- signed_in(conn),
         :ok <- agent_project(conn, project, who),
         {:ok, hex} <- Testor.Snapshots.parse_id(id) |> found(conn),
         {:ok, manifest} <- Testor.Snapshots.manifest(project, hex) |> found(conn) do
      json(conn, 200, manifest)
    else
      {:error, conn} -> conn
    end
  end

  get "/agent/blobs/:digest" do
    with {:ok, _who} <- signed_in(conn),
         {:ok, hex} <- Testor.Snapshots.parse_id(digest) |> found(conn) do
      case Testor.Snapshots.blob(hex) do
        {:redirect, url} ->
          conn |> put_resp_header("location", url) |> send_resp(302, "")

        {:file, path} ->
          conn |> put_resp_content_type("application/octet-stream") |> send_file(200, path) |> drop(path)

        :not_found ->
          error(conn, 404, "not_found", "no such content")
      end
    else
      {:error, conn} -> conn
    end
  end

  get "/agent/projects/:project/state/:name" do
    conn = fetch_query_params(conn)

    with {:ok, who} <- signed_in(conn),
         :ok <- agent_project(conn, project, who) do
      read_state(conn, project, name, conn.query_params["branch"])
    else
      {:error, conn} -> conn
    end
  end

  # Written by the agent holding a job of the project, after its run.
  put "/agent/projects/:project/state/:name" do
    conn = fetch_query_params(conn)
    branch = conn.query_params["branch"]
    max = Testor.States.settings()["maxMB"] * 1_048_576

    with {:ok, agent} <- signed_in(conn),
         :ok <- agent_project(conn, project, agent),
         :ok <- state_name(conn, name, branch),
         {:ok, _job} <- state_job(conn, project, conn.query_params["job"], agent),
         {:ok, data, conn} <- read_body(conn, length: max) |> whole_body(max) do
      case Testor.States.put(project, branch || Testor.States.settings()["defaultBranch"], name, data) do
        :ok -> json(conn, 200, %{"bytes" => byte_size(data)})
        {:error, _} -> unavailable(conn)
      end
    else
      {:error, conn} -> conn
    end
  end

  match _ do
    error(
      conn,
      404,
      "not_found",
      "no such endpoint: #{conn.method} /api/v1/#{Enum.join(conn.path_info, "/")}"
    )
  end

  # --- helpers -------------------------------------------------------------------------------

  defp streams_file(id), do: Path.join(Testor.Config.logs_dir(), id <> ".streams")

  # A file from ?offset= (bytes), with its size in X-Log-Size; empty past its end.
  defp from_offset(conn, path) do
    offset = int(conn.query_params["offset"], 0, 0, 1_000_000_000_000)
    size = Testor.Files.size(path)

    data =
      with true <- offset < size,
           {:ok, file} <- File.open(path, [:read, :binary]) do
        {:ok, bytes} = :file.pread(file, offset, min(size - offset, 4 * 1_048_576))
        File.close(file)
        bytes
      else
        _ -> ""
      end

    conn
    |> put_resp_header("x-log-size", to_string(size))
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/octet-stream")
    |> send_resp(200, data)
  end

  defp wait_for_change(id, agent, after_seq, deadline) do
    with {:ok, job} <- Jobs.held(id, agent) do
      cond do
        (job["seq"] || 0) > after_seq ->
          {:ok, job}

        System.monotonic_time(:millisecond) >= deadline ->
          :none

        true ->
          Process.sleep(Application.get_env(:testor, :lease_poll_ms, 500))
          wait_for_change(id, agent, after_seq, deadline)
      end
    end
  end

  defp watch_reply({:ok, job}, conn),
    do: json(conn, 200, %{"id" => job["id"], "seq" => job["seq"], "status" => job["status"]})

  defp watch_reply({:error, :ended}, conn), do: error(conn, 409, "ended", "the session has ended")
  defp watch_reply({:error, :not_found}, conn), do: error(conn, 404, "not_found", "no such session")

  defp project_name(conn, project) do
    if Regex.match?(~r/^[A-Za-z0-9_.-]{1,100}$/, project) and String.trim(project, ".") != "",
      do: :ok,
      else: {:error, error(conn, 400, "bad_request", "a project is a name: letters, digits, _ . -")}
  end

  # An agent restricted to projects (or with roles per project) reads only theirs.
  defp agent_project(conn, project, who) do
    with :ok <- project_name(conn, project) do
      if Testor.Access.permits?(conn.assigns.principal, project, "agent"),
        do: :ok,
        else: {:error, error(conn, 403, "forbidden", "#{who} takes no jobs of #{project}")}
    end
  end

  defp read_state(conn, project, name, branch) do
    with :ok <- state_name(conn, name, branch),
         {:ok, data, from} <- Testor.States.get(project, branch, name) |> found(conn) do
      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header("x-testor-state-branch", from)
      |> send_resp(200, data)
    else
      {:error, conn} -> conn
    end
  end

  defp found(:error, conn), do: {:error, error(conn, 404, "not_found", "no such snapshot or content")}
  defp found(:not_found, conn), do: {:error, error(conn, 404, "not_found", "not found")}
  defp found(ok, _conn), do: ok

  defp state_name(conn, name, branch) do
    if Testor.States.name?(name) and (branch == nil or Jobs.ref?(branch)),
      do: :ok,
      else:
        {:error,
         error(conn, 400, "bad_request", "a state is a name (letters, digits, _ . -) and branch a git branch")}
  end

  defp state_job(conn, project, id, agent) do
    case valid_id?(id) && Jobs.held(id, agent) do
      {:ok, %{"project" => ^project} = job} ->
        {:ok, job}

      _ ->
        {:error,
         error(conn, 403, "forbidden", "state is written by the agent running a job of #{project} (job=<id>)")}
    end
  end

  defp whole_body({:ok, data, conn}, _max), do: {:ok, data, conn}
  defp whole_body({_, _, conn}, max), do: {:error, error(conn, 413, "too_large", "over #{max} bytes")}

  # The request's body, streamed to a temporary file of at most `max` bytes.
  defp receive_file(conn, max) do
    dir = Path.join(Testor.Config.data_dir(), "tmp")
    File.mkdir_p!(dir)
    path = Path.join(dir, "upload-#{System.unique_integer([:positive])}")
    {:ok, file} = File.open(path, [:write, :binary])
    received = receive_chunks(conn, file, max)
    File.close(file)

    case received do
      {:ok, conn} ->
        {:ok, path, conn}

      {:error, conn} ->
        File.rm(path)
        {:error, conn}
    end
  end

  defp receive_chunks(conn, file, left) do
    case read_body(conn, length: 1_048_576) do
      {status, data, conn} when status in [:ok, :more] and byte_size(data) <= left ->
        IO.binwrite(file, data)
        if status == :ok, do: {:ok, conn}, else: receive_chunks(conn, file, left - byte_size(data))

      {_, _, conn} ->
        {:error, error(conn, 413, "too_large", "a content is snapshots.maxFileMB at most")}
    end
  end

  # A content fetched from the bucket to be sent is not kept: the bucket is the store.
  defp drop(conn, path) do
    if Testor.Storage.s3?(), do: File.rm(path)
    conn
  end

  defp unavailable(conn) do
    conn
    |> put_resp_header("retry-after", "5")
    |> error(503, "storage_unavailable", "the store cannot be reached now: try again")
  end

  defp reply(conn, {:ok, data}, status), do: json(conn, status, data)
  defp reply(conn, {:error, status, code, message}, _), do: error(conn, status, code, message)

  defp with_id(conn, id, fun) do
    if valid_id?(id), do: fun.(conn), else: error(conn, 400, "bad_request", "bad id")
  end

  @doc false
  # What joins a machine: PowerShell 7 downloads the installer from testor and runs it.
  def install_command(url, code),
    do:
      "pwsh -NoProfile -Command \"irm #{url}/agent-install.ps1 -OutFile agent-install.ps1; ./agent-install.ps1 -Server #{url} -Code #{code}\""

  # Jobs are asked for and taken by someone: never anonymously, even with authentication off.
  defp signed_in(conn) do
    case conn.assigns.principal do
      %{sub: sub} when is_binary(sub) -> {:ok, sub}
      _ -> {:error, error(conn, 403, "authentication_required", "jobs need authentication: add users first")}
    end
  end

  # An agent presents its public key with each lease; the first one is pinned to it.
  defp pin_key(_conn, _agent, nil), do: :ok

  defp pin_key(conn, agent, pem) do
    case Testor.AgentKeys.pin(agent, pem) do
      :ok ->
        :ok

      {:error, :mismatch} ->
        {:error,
         error(
           conn,
           403,
           "key_mismatch",
           "#{agent} has another key pinned: forget it (Testor.Auth.CLI.forget_agent_key) if the agent was rebuilt"
         )}

      {:error, :bad_key} ->
        {:error, error(conn, 400, "bad_key", "key is the SPKI PEM of an ECDSA P-256 public key")}
    end
  end

  defp with_agent(conn, id, fun) do
    with_id(conn, id, fn conn ->
      case signed_in(conn) do
        {:ok, agent} -> fun.(conn, agent)
        {:error, conn} -> conn
      end
    end)
  end

  # A lease's `only`: the {project, kind} pairs an agent takes now ([{"project", "kind"}], 256 at
  # most), or nil for any; entries that are not two strings are dropped.
  defp only_kinds(only) when is_list(only) do
    for %{"project" => project, "kind" => kind} <- Enum.take(only, 256),
        is_binary(project) and is_binary(kind),
        do: {project, kind}
  end

  defp only_kinds(_), do: nil

  defp wait_for_job(agent, labels, deadline, principal, instance, opts) do
    case Jobs.lease(agent, labels, &Testor.Access.permits?(principal, &1, "agent"), instance, opts) do
      {:ok, job} ->
        {:ok, job}

      :none ->
        if System.monotonic_time(:millisecond) >= deadline do
          :none
        else
          Process.sleep(Application.get_env(:testor, :lease_poll_ms, 500))
          wait_for_job(agent, labels, deadline, principal, instance, opts)
        end
    end
  end

  # A finished run's spec table as a report for another tool (Testor.Reports.Export).
  defp export(conn, id, type, render) do
    with_id(conn, id, fn conn ->
      case Testor.Store.get(id) do
        nil ->
          error(conn, 404, "not_found", "no such run")

        run ->
          Testor.Storage.local(id)

          conn
          |> put_resp_content_type(type)
          |> put_resp_header(
            "content-disposition",
            ~s(attachment; filename="#{id}.#{if type =~ "xml", do: "junit.xml", else: "ctrf.json"}")
          )
          |> send_resp(200, render.(run, Testor.Reports.run_specs(id)))
      end
    end)
  end

  defp remote_reply({:ok, data}, conn), do: json(conn, 200, data)

  defp remote_reply({:error, :final}, conn),
    do: error(conn, 409, "final", "the run has ended: it cannot change")

  defp remote_reply({:error, :other_run}, conn), do: error(conn, 409, "other_run", "the job has another run")
  defp remote_reply({:error, :no_run}, conn), do: error(conn, 409, "no_run", "send the run's record first")
  defp remote_reply({:error, :too_large}, conn), do: error(conn, 413, "too_large", "over the run's limit")

  defp remote_reply({:error, :too_many}, conn),
    do: error(conn, 409, "too_many", "a run keeps #{Testor.Reports.max_files()} reports at most")

  defp remote_reply({:error, {:offset, size}}, conn) do
    conn
    |> put_resp_header("x-log-size", to_string(size))
    |> error(409, "offset", "the log has #{size} bytes: send from there")
  end

  defp remote_reply({:error, :no_key}, conn),
    do: error(conn, 409, "no_key", "no key is pinned to this agent: lease with it first")

  defp remote_reply({:error, :signature}, conn),
    do: error(conn, 400, "signature", "the signature is not the agent's pinned key's")

  defp remote_reply({:error, :files_differ}, conn),
    do: error(conn, 409, "files_differ", "the attestation's files are not the ones testor received")

  defp remote_reply({:error, reason}, conn)
       when reason in [:bad_run_id, :bad_status, :bad_path, :not_an_image, :malformed, :not_this_run],
       do: error(conn, 400, "bad_request", "not accepted: #{reason}")

  # The bucket refused or could not be reached (Testor.Storage): the agent sends it again.
  defp remote_reply({:error, why}, conn) when is_binary(why) do
    conn
    |> put_resp_header("retry-after", "5")
    |> error(503, "storage_unavailable", "the run's files cannot be stored now: try again")
  end

  defp remote_reply(error, conn), do: agent_reply(error, conn)

  defp agent_reply({:ok, data}, conn), do: json(conn, 200, data)
  defp agent_reply({:error, :not_found}, conn), do: error(conn, 404, "not_found", "no such job")

  defp agent_reply({:error, :not_yours}, conn),
    do: error(conn, 409, "not_yours", "another agent holds this job")

  defp agent_reply({:error, :ended}, conn),
    do: error(conn, 409, "ended", "the job has ended or its lease expired")

  defp oauth_error(conn, status, code, description) do
    json(conn, status, %{"error" => code, "error_description" => description})
  end

  defp run_filters(params) do
    statuses = Query.statuses()

    cond do
      params["status"] not in [nil | statuses] ->
        {:error, "status is one of #{Enum.join(statuses, ", ")}"}

      params["before"] != nil and not valid_id?(params["before"]) ->
        {:error, "before is a run id"}

      true ->
        {:ok,
         %{
           status: params["status"],
           project: params["project"],
           kind: params["kind"],
           job: params["job"],
           q: blank_to_nil(params["q"]),
           before: params["before"],
           limit: int(params["limit"], 50, 1, 500)
         }}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value) when is_binary(value), do: value
  defp blank_to_nil(_), do: nil

  defp int(value, default, low, high) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n |> max(low) |> min(high)
      _ -> default
    end
  end

  defp int(_value, default, _low, _high), do: default
end
