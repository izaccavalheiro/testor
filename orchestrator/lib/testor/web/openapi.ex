defmodule Testor.Web.OpenAPI do
  @moduledoc "The OpenAPI 3.1 description of `/api/v1`, served at `GET /api/v1/openapi.json`."

  def spec do
    %{
      "openapi" => "3.1.0",
      "info" => %{
        "title" => "testor",
        "version" => to_string(Application.spec(:testor, :vsn) || "0.0.0"),
        "description" =>
          "Test runs a testor runner recorded: their status, spec results, output, screenshots and " <>
            "artifacts, the runner's device stats and maintenance. Authentication (when the runner " <>
            "has users): HTTP Basic, or a Bearer token from POST /auth/token. Scopes: read, operate, " <>
            "maintain. State-changing requests without a Bearer token need a JSON body or the " <>
            "header X-Testor: 1.",
        "license" => %{"name" => "MIT", "identifier" => "MIT"}
      },
      "servers" => [%{"url" => "/api/v1"}],
      "security" => [%{"basic" => []}, %{"bearer" => []}],
      "tags" => [
        %{"name" => "auth"},
        %{"name" => "runs"},
        %{"name" => "runner"},
        %{"name" => "maintenance"},
        %{"name" => "jobs"},
        %{"name" => "snapshots"},
        %{"name" => "gates"},
        %{"name" => "approvals"},
        %{"name" => "agents"}
      ],
      "paths" => paths(),
      "components" => %{
        "securitySchemes" => %{
          "basic" => %{"type" => "http", "scheme" => "basic"},
          "bearer" => %{"type" => "http", "scheme" => "bearer", "bearerFormat" => "JWT"}
        },
        "parameters" => %{
          "id" => %{
            "name" => "id",
            "in" => "path",
            "required" => true,
            "description" => "Run id, yyyyMMdd-HHmmss-<6 hex> (UTC)",
            "schema" => %{"type" => "string", "pattern" => "^[\\w.-]+$"}
          }
        },
        "responses" => %{
          "Error" => %{
            "description" => "An error",
            "content" => json_content(ref("Error"))
          }
        },
        "schemas" => schemas()
      }
    }
  end

  defp project_param, do: path_param("project")

  defp path_param(name),
    do: %{"name" => name, "in" => "path", "required" => true, "schema" => %{"type" => "string"}}

  defp paths do
    %{
      "/health" => %{
        "get" =>
          op("runner", "Liveness and versions (details with the read scope)", ref("Health"), security: [%{}])
      },
      "/openapi.json" => %{
        "get" => op("runner", "This document", %{"type" => "object"}, security: [%{}])
      },
      "/auth/token" => %{
        "post" =>
          op(
            "auth",
            "Issue a Bearer token (OAuth 2.0 client credentials, with Basic credentials)",
            ref("Token"),
            security: [%{"basic" => []}],
            body: %{
              "type" => "object",
              "properties" => %{
                "grant_type" => %{"const" => "client_credentials"},
                "scope" => %{
                  "type" => "string",
                  "description" => "space-separated subset of the user's scopes"
                },
                "expires_in" => %{"type" => "integer", "minimum" => 60, "description" => "seconds"}
              }
            },
            form: true
          )
      },
      "/auth/me" => %{
        "get" => op("auth", "Who the request authenticates as, and its scopes", ref("Me"))
      },
      "/runs" => %{
        "get" =>
          op("runs", "Runs, newest first, filtered and paged", page(ref("Run")),
            params: [
              query("status", %{"enum" => Testor.Query.statuses()}),
              query("project", %{"type" => "string"}),
              query("kind", %{"type" => "string"}, "the task's name (test, lint, ...)"),
              query("job", %{"type" => "string"}, "runs of this job"),
              query("q", %{"type" => "string"}, "substring of the project, kind or command"),
              query("before", %{"type" => "string"}, "the next page: the previous answer's `next`"),
              query("limit", %{"type" => "integer", "minimum" => 1, "maximum" => 500, "default" => 50})
            ]
          )
      },
      "/runs/{id}" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "get" => op("runs", "A run, its spec files, screenshots and artifacts", ref("RunDetail")),
        "delete" => op("runs", "Delete a finished run (scope operate)", %{"type" => "object"})
      },
      "/runs/{id}/attestation" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "get" =>
          op(
            "runs",
            "The run's signed attestation: an in-toto statement in a DSSE envelope (Ed25519)",
            %{"type" => "object"}
          )
      },
      "/projects/{project}/flaky" => %{
        "parameters" => [
          %{"name" => "project", "in" => "path", "required" => true, "schema" => %{"type" => "string"}}
        ],
        "get" =>
          op(
            "runs",
            "Spec files that both passed and failed on the same clean commit",
            %{"type" => "object"},
            params: [query("kind", %{"type" => "string"}, "only runs of this task")]
          )
      },
      "/jobs" => %{
        "get" =>
          op("jobs", "Jobs, newest first", %{"type" => "object"},
            params: [query("status", %{"enum" => Testor.Jobs.statuses()}, "only jobs with this status")]
          ),
        "post" =>
          op(
            "jobs",
            "Queue a job (scope execute; off until execution.enabled): {project, kind, labels?, ref? or snapshot?, " <>
              "select?, workspace?, failFast?, cache?, clean?, argv? (scope exec)}",
            %{"type" => "object"}
          )
      },
      "/jobs/{id}" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "get" => op("jobs", "A job", %{"type" => "object"})
      },
      "/jobs/{id}/cancel" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" => op("jobs", "Cancel a job (scope execute)", %{"type" => "object"})
      },
      "/approvals" => %{
        "get" =>
          op("approvals", "What AI agents asked to do and a person must approve (?status=pending)", %{
            "type" => "object"
          })
      },
      "/approvals/{id}" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "get" => op("approvals", "An approval, with the tool's result once done", %{"type" => "object"})
      },
      "/approvals/{id}/approve" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" =>
          op("approvals", "Approve: testor calls the tool as the agent that asked (its tool's scope)", %{
            "type" => "object"
          })
      },
      "/approvals/{id}/deny" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" => op("approvals", "Deny: nothing is done", %{"type" => "object"})
      },
      "/projects/{project}/badge.svg" => %{
        "parameters" => [
          %{"name" => "project", "in" => "path", "required" => true, "schema" => %{"type" => "string"}},
          %{"name" => "kind", "in" => "query", "schema" => %{"type" => "string"}},
          %{
            "name" => "metric",
            "in" => "query",
            "schema" => %{"type" => "string", "enum" => ["mutation", "coverage"]}
          }
        ],
        "get" =>
          op("runs", "The latest result as an SVG badge (public for config.json's publicBadges)", %{
            "type" => "string"
          })
      },
      "/projects/{project}/dora" => %{
        "parameters" => [
          %{"name" => "project", "in" => "path", "required" => true, "schema" => %{"type" => "string"}},
          %{"name" => "kind", "in" => "query", "schema" => %{"type" => "string", "default" => "deploy"}},
          %{"name" => "days", "in" => "query", "schema" => %{"type" => "integer", "default" => 30}}
        ],
        "get" =>
          op("runs", "DORA metrics of the runs of the task that delivers the project, over days", %{
            "type" => "object"
          })
      },
      "/hub" => %{
        "parameters" => [%{"name" => "label", "in" => "query", "schema" => %{"type" => "string"}}],
        "get" =>
          op("runs", "The board of the testors hub.json lists: each one's latest result per project", %{
            "type" => "object"
          })
      },
      "/gates" => %{
        "get" => op("gates", "config.json's release gates, or why one is left out", %{"type" => "object"})
      },
      "/gates/{name}" => %{
        "parameters" => [
          %{"name" => "name", "in" => "path", "required" => true, "schema" => %{"type" => "string"}},
          %{"name" => "commit", "in" => "query", "required" => true, "schema" => %{"type" => "string"}}
        ],
        "get" =>
          op("gates", "Whether a commit passes the gate: each kind's latest signed run of it", %{
            "type" => "object"
          })
      },
      "/schedules" => %{
        "get" =>
          op("jobs", "config.json's schedules, each with its next time (UTC) or why it is left out", %{
            "type" => "object"
          })
      },
      "/projects/{project}/snapshots" => %{
        "parameters" => [project_param()],
        "post" =>
          op(
            "snapshots",
            "Send a manifest {files: [{path, sha256, mode, size}], branch?, commit?} (scope execute): " <>
              "201 once kept, else 200 with the contents to upload",
            %{"type" => "object"}
          )
      },
      "/blobs/{digest}" => %{
        "parameters" => [path_param("digest")],
        "put" =>
          op("snapshots", "Upload a content as sha256:<hex>, checked on receipt (scope execute)", %{
            "type" => "object"
          })
      },
      "/projects/{project}/state/{name}" => %{
        "parameters" => [
          project_param(),
          path_param("name"),
          query("branch", %{"type" => "string"}, "a branch")
        ],
        "get" =>
          op("snapshots", "A state file of the branch, else of state.defaultBranch", %{"type" => "string"})
      },
      "/agents/codes" => %{
        "post" =>
          op(
            "agents",
            "A one-time join code for a machine, and the command that joins it (scope maintain)",
            %{"type" => "object"}
          )
      },
      "/enroll" => %{
        "post" =>
          op("agents", "Trades a join code for an agent user and its token (no credentials)", %{
            "type" => "object"
          })
      },
      "/agents/cleanup" => %{
        "get" =>
          op("agents", "Each agent's last cleanup and restart, and testor's own cleanup", %{
            "type" => "object"
          }),
        "post" =>
          op("agents", "Clean up space on an agent, testor's machine or all (scope maintain)", %{
            "type" => "object"
          })
      },
      "/agent/commands" => %{
        "get" =>
          op("agents", "What the dashboard asked this agent to do (scope agent)", %{"type" => "object"})
      },
      "/agent/cleanup" => %{
        "post" => op("agents", "An agent's answer to a cleanup (scope agent)", %{"type" => "object"})
      },
      "/agents/restart" => %{
        "post" =>
          op(
            "agents",
            "Restart an agent, or all (\"all\": true), once it has no job running; \"update\": true " <>
              "replaces its scripts with testor's first (scope maintain)",
            %{"type" => "object"}
          )
      },
      "/agent/restart" => %{
        "post" =>
          op("agents", "What an agent says just before it restarts (scope agent)", %{"type" => "object"})
      },
      "/agent/token" => %{
        "post" => op("agents", "The agent's next token (scope agent)", %{"type" => "object"})
      },
      "/agent/scripts" => %{
        "get" => op("agents", "The agent's scripts and their SHA-256 (scope agent)", %{"type" => "object"})
      },
      "/agent/scripts/{name}" => %{
        "parameters" => [path_param("name")],
        "get" => op("agents", "One of the agent's scripts (scope agent)", %{"type" => "string"}, text: true)
      },
      "/agent/projects/{project}/snapshots/{id}" => %{
        "parameters" => [project_param(), path_param("id")],
        "get" => op("agents", "A snapshot's manifest (scope agent)", %{"type" => "object"})
      },
      "/agent/blobs/{digest}" => %{
        "parameters" => [path_param("digest")],
        "get" => op("agents", "A content, or a 302 to the bucket (scope agent)", %{"type" => "string"})
      },
      "/agent/projects/{project}/state/{name}" => %{
        "parameters" => [
          project_param(),
          path_param("name"),
          query("branch", %{"type" => "string"}, "a branch")
        ],
        "get" =>
          op("agents", "A state file of the branch, else of state.defaultBranch (scope agent)", %{
            "type" => "string"
          }),
        "put" =>
          op(
            "agents",
            "Write a state file, holding a job of the project: ?job=<id>&branch=b (scope agent)",
            %{
              "type" => "object"
            }
          )
      },
      "/runs/{id}/digest" => %{
        "parameters" => [
          %{"$ref" => "#/components/parameters/id"},
          query("format", %{"enum" => ["json", "text"]}, "text: plain lines")
        ],
        "get" =>
          op("runs", "Counts, each failure with its message, the project's first stack frames", %{
            "type" => "object"
          })
      },
      "/runs/{id}/streams" => %{
        "parameters" => [
          %{"$ref" => "#/components/parameters/id"},
          query("offset", %{"type" => "integer"}, "from this byte")
        ],
        "get" => op("runs", "One character per log line: o (stdout) or e (stderr)", %{"type" => "string"})
      },
      "/projects/{project}/impact" => %{
        "parameters" => [project_param()],
        "post" =>
          op("runs", "Spec files ranked for a change {changed: [paths], limit?}, each with its reasons", %{
            "type" => "object"
          })
      },
      "/watches" => %{
        "post" =>
          op("jobs", "Open a watch session {project, snapshot, labels?, workspace?} (scope execute)", %{
            "type" => "object"
          })
      },
      "/watches/{id}/changes" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" =>
          op("jobs", "The working tree's new snapshot {snapshot} (scope execute)", %{"type" => "object"})
      },
      "/watches/{id}/heartbeat" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" => op("jobs", "Keep the session open (scope execute)", %{"type" => "object"})
      },
      "/watches/{id}" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "delete" => op("jobs", "End the session (scope execute)", %{"type" => "object"})
      },
      "/agent/jobs/{id}/changes" => %{
        "parameters" => [
          %{"$ref" => "#/components/parameters/id"},
          query("after", %{"type" => "integer"}, "the last change seen"),
          query("wait", %{"type" => "integer"}, "seconds to wait, 25 at most")
        ],
        "get" =>
          op("agents", "A watch session's next snapshot: 200, or 204 (scope agent)", %{"type" => "object"})
      },
      "/agent/jobs/{id}/streams" => %{
        "parameters" => [
          %{"$ref" => "#/components/parameters/id"},
          query("offset", %{"type" => "integer"}, "the size before")
        ],
        "post" => op("agents", "Append to the run's stream marks (scope agent)", %{"type" => "object"})
      },
      "/agent/device" => %{
        "put" =>
          op(
            "agents",
            "The agent's machine: its device stats, `static` and `sample` (scope agent); answers `full` and `intervalMs` for the next sample",
            %{"type" => "object"}
          )
      },
      "/agent/lease" => %{
        "post" =>
          op(
            "agents",
            "Take the oldest job this agent can run, waiting up to `wait` seconds (scope agent): 200 or 204",
            %{"type" => "object"}
          )
      },
      "/agent/jobs/{id}/heartbeat" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" =>
          op("agents", "Renew the lease; answers whether to cancel (scope agent)", %{"type" => "object"})
      },
      "/agent/jobs/{id}/token" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" =>
          op("agents", "The held job's identity token for an audience of jobTokens (scope agent)", %{
            "type" => "object"
          })
      },
      "/agent/jobs/{id}/run" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "put" => op("agents", "A remote agent's run record for the job (scope agent)", %{"type" => "object"})
      },
      "/agent/jobs/{id}/log" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" =>
          op("agents", "Append a chunk (1 MB at most) to the job's run log at ?offset= (scope agent)", %{
            "type" => "object"
          })
      },
      "/agent/jobs/{id}/files/{area}/{path}" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "put" =>
          op(
            "agents",
            "A screenshot or artifact of the job's run (area: screenshots, artifacts) (scope agent)",
            %{"type" => "object"}
          )
      },
      "/agent/jobs/{id}/attestation" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "put" =>
          op("agents", "The agent's own signed attestation of the job's run (ECDSA P-256) (scope agent)", %{
            "type" => "object"
          })
      },
      "/agents" => %{
        "get" => op("agents", "Agents and the signing keys pinned to them", %{"type" => "object"})
      },
      "/agent/jobs/{id}/finish" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" =>
          op("agents", "Report the job's end: {exitCode, error?} (scope agent)", %{"type" => "object"})
      },
      "/audit" => %{
        "get" =>
          op(
            "runner",
            "The audit trail's last entries and whether the whole chain verifies (scope maintain)",
            %{"type" => "object"},
            params: [
              query(
                "limit",
                %{"type" => "integer", "minimum" => 1, "maximum" => 1000, "default" => 100},
                "entries"
              )
            ]
          )
      },
      "/attestation/key" => %{
        "get" =>
          op("runs", "The public key attestations are signed with (PEM) and its id", %{
            "type" => "object",
            "properties" => %{
              "algorithm" => %{"const" => "ed25519"},
              "keyid" => %{"type" => "string"},
              "publicKey" => %{"type" => "string"}
            }
          })
      },
      "/runs/{id}/log" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "get" =>
          op("runs", "The end of a run's output, as text", nil,
            text: true,
            params: [
              query(
                "tail",
                %{"type" => "integer", "default" => 524_288, "maximum" => 8_388_608},
                "bytes from the end"
              ),
              query(
                "grep",
                %{"type" => "string"},
                "only the lines containing it (case-insensitive), numbered"
              ),
              query(
                "context",
                %{"type" => "integer", "minimum" => 0, "maximum" => 20},
                "lines around each match"
              )
            ]
          )
      },
      "/runs/{id}/events" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "get" =>
          op("runs", "Server-sent events of one run: snapshot, log, specs, run, screenshots, artifacts", nil,
            sse: true
          )
      },
      "/runs/{id}/cancel" => %{
        "parameters" => [%{"$ref" => "#/components/parameters/id"}],
        "post" => op("runs", "Kill a running run's process tree (scope operate)", ref("Run"))
      },
      "/events" => %{
        "get" =>
          op("runner", "Server-sent events of everything: snapshot, run, live, sessions, stats, device", nil,
            sse: true
          )
      },
      "/projects" => %{
        "get" => op("runs", "The latest run of each project and task", list(ref("Project")))
      },
      "/sessions" => %{
        "get" =>
          op(
            "runner",
            "PowerShell sessions in the workspaces that run.ps1 did not start",
            list(%{"type" => "object"})
          )
      },
      "/stats" => %{
        "get" =>
          op("runner", "Disk space, screenshot and artifact usage, last cleanup", %{"type" => "object"})
      },
      "/device" => %{
        "get" => op("runner", "Device stats: static facts, latest sample, history", %{"type" => "object"})
      },
      "/queue" => %{
        "get" =>
          op(
            "jobs",
            "The queue now: jobs queued (with why one waits), leased and running, and the agents seen in the last minute with their load",
            %{"type" => "object"}
          )
      },
      "/nodes" => %{
        "get" =>
          op(
            "runner",
            "The machines runs happen on: testor's own (local) and each agent's, with its latest device stats",
            list(%{"type" => "object"})
          )
      },
      "/nodes/{name}" => %{
        "get" =>
          op("runner", "A node's device stats: static facts, latest sample, history", %{"type" => "object"})
      },
      "/screenshots" => %{"get" => op("runs", "Every screenshot, newest first", list(%{"type" => "object"}))},
      "/artifacts" => %{
        "get" => op("runs", "Every run that kept artifacts, newest first", list(%{"type" => "object"}))
      },
      "/cleanup" => %{
        "post" => op("maintenance", "Run the retention janitor now (scope operate)", %{"type" => "object"})
      },
      "/maintenance" => %{"get" => op("maintenance", "The last maintenance scan", %{"type" => "object"})},
      "/maintenance/scan" => %{
        "post" =>
          op(
            "maintenance",
            "Measure the maintenance targets, in the background (scope operate)",
            %{"type" => "object"},
            status: "202"
          )
      },
      "/maintenance/clean" => %{
        "post" =>
          op(
            "maintenance",
            "Delete targets of the last scan (scope maintain; maintenance.enabled)",
            %{"type" => "object"},
            status: "202",
            body: %{
              "type" => "object",
              "required" => ["scanId", "targets"],
              "properties" => %{
                "scanId" => %{"type" => "string"},
                "targets" => %{"type" => "array", "minItems" => 1, "items" => %{"type" => "string"}}
              }
            }
          )
      }
    }
  end

  defp schemas do
    %{
      "Error" => %{
        "type" => "object",
        "required" => ["error"],
        "properties" => %{
          "error" => %{
            "type" => "object",
            "properties" => %{"code" => %{"type" => "string"}, "message" => %{"type" => "string"}}
          }
        }
      },
      "Health" => %{
        "type" => "object",
        "properties" => %{
          "ok" => %{"type" => "boolean"},
          "app" => %{"type" => "string"},
          "version" => %{"type" => "string"},
          "auth" => %{"type" => "boolean"}
        }
      },
      "Token" => %{
        "type" => "object",
        "properties" => %{
          "access_token" => %{"type" => "string"},
          "token_type" => %{"const" => "Bearer"},
          "expires_in" => %{"type" => "integer"},
          "scope" => %{"type" => "string"}
        }
      },
      "Me" => %{
        "type" => "object",
        "properties" => %{
          "authEnabled" => %{"type" => "boolean"},
          "user" => %{"type" => ["string", "null"]},
          "via" => %{"enum" => ["none", "basic", "bearer"]},
          "scopes" => %{"type" => "array", "items" => %{"type" => "string"}},
          "expiresAt" => %{"type" => ["integer", "null"]}
        }
      },
      "Summary" => %{
        "type" => ["object", "null"],
        "properties" => Map.new(~w(specs passed failed skipped tests), &{&1, %{"type" => "integer"}})
      },
      "Run" => %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string"},
          "project" => %{"type" => "string"},
          "kind" => %{"type" => "string"},
          "command" => %{"type" => "string"},
          "status" => %{"enum" => Testor.Query.statuses()},
          "exitCode" => %{"type" => ["integer", "null"]},
          "startedAt" => %{"type" => "string", "format" => "date-time"},
          "endedAt" => %{"type" => ["string", "null"], "format" => "date-time"},
          "durationMs" => %{"type" => ["integer", "null"]},
          "summary" => ref("Summary"),
          "warning" => %{"type" => "string"},
          "error" => %{"type" => "string"},
          "screenshots" => %{"type" => "integer"},
          "artifacts" => %{"type" => "integer"},
          "currentSpec" => %{"type" => ["string", "null"]},
          "actor" => %{
            "type" => "object",
            "description" =>
              "who started the run: the runner's account and SSH client address, and who the workstation said it was (informative)",
            "properties" => %{
              "user" => %{"type" => "string"},
              "client" => %{"type" => ["string", "null"]},
              "declared" => %{"type" => ["string", "null"]}
            }
          }
        }
      },
      "Spec" => %{
        "type" => "object",
        "properties" => %{
          "file" => %{"type" => "string"},
          "runner" => %{"type" => "string"},
          "tests" => %{"type" => ["integer", "null"]},
          "failed" => %{"type" => ["integer", "null"]},
          "skipped" => %{"type" => ["integer", "null"]},
          "durationMs" => %{"type" => ["integer", "null"]},
          "status" => %{"type" => "string"}
        }
      },
      "File" => %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "url" => %{"type" => "string", "description" => "a signed link while authentication is on"},
          "bytes" => %{"type" => "integer"},
          "kind" => %{"type" => "string"}
        }
      },
      "RunDetail" => %{
        "type" => "object",
        "properties" => %{
          "run" => ref("Run"),
          "specs" => %{"type" => "array", "items" => ref("Spec")},
          "screenshots" => %{"type" => "array", "items" => ref("File")},
          "artifacts" => %{"type" => "array", "items" => ref("File")},
          "logBytes" => %{"type" => "integer"}
        }
      },
      "Project" => %{
        "type" => "object",
        "properties" => %{
          "project" => %{"type" => "string"},
          "kind" => %{"type" => "string"},
          "runs" => %{"type" => "integer"},
          "latest" => ref("Run"),
          "recent" => %{"type" => "array", "items" => %{"type" => "string"}}
        }
      }
    }
  end

  defp op(tag, summary, schema, opts \\ []) do
    content =
      cond do
        opts[:text] -> %{"text/plain" => %{"schema" => %{"type" => "string"}}}
        opts[:sse] -> %{"text/event-stream" => %{"schema" => %{"type" => "string"}}}
        true -> json_content(schema)
      end

    op = %{
      "tags" => [tag],
      "summary" => summary,
      "responses" => %{
        (opts[:status] || "200") => %{"description" => "OK", "content" => content},
        "default" => %{"$ref" => "#/components/responses/Error"}
      }
    }

    op = if opts[:params], do: Map.put(op, "parameters", opts[:params]), else: op
    op = if opts[:security], do: Map.put(op, "security", opts[:security]), else: op

    case opts[:body] do
      nil ->
        op

      body ->
        content = json_content(body)

        content =
          if opts[:form],
            do: Map.put(content, "application/x-www-form-urlencoded", %{"schema" => body}),
            else: content

        Map.put(op, "requestBody", %{"required" => false, "content" => content})
    end
  end

  defp query(name, schema, description \\ nil) do
    param = %{"name" => name, "in" => "query", "schema" => schema}
    if description, do: Map.put(param, "description", description), else: param
  end

  defp json_content(schema), do: %{"application/json" => %{"schema" => schema}}
  defp ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}

  defp list(item),
    do: %{"type" => "object", "properties" => %{"data" => %{"type" => "array", "items" => item}}}

  defp page(item) do
    %{
      "type" => "object",
      "properties" => %{
        "data" => %{"type" => "array", "items" => item},
        "next" => %{"type" => ["string", "null"]}
      }
    }
  end
end
