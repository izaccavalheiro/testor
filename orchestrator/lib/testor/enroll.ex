defmodule Testor.Enroll do
  @moduledoc """
  Machines joining as agents (docs/jobs.md, "Agents on other machines"). An admin makes a
  one-time join code (`POST /api/v1/agents/codes`, `task testor:join`); on the new machine
  `agent-install.ps1` trades it (`POST /api/v1/enroll`, no other credentials) for an agent user
  of its own and that user's token, then sets the agent up. The agent renews its token before it
  expires (`POST /api/v1/agent/token`).

  Codes are kept hashed in `<secrets>/enroll.json` and work once, until they expire
  (`hours`, 24 by default, a week at most). A failed redemption counts against the address as a
  failed sign-in does (`Testor.Auth.Guard`). The agent user gets a random password nobody knows:
  it signs in with its token only. Joining again with a new code renews the same agent user;
  a name an admin or another role holds is refused.
  """
  alias Testor.{Audit, Auth}
  alias Testor.Auth.{Guard, Password}

  @max_hours 168

  def file, do: Path.join(Testor.Config.secrets_dir(), "enroll.json")

  @doc "A new join code made by `by`, valid `hours`: `{:ok, %{\"code\", \"expiresAt\"}}` or `{:error, message}`."
  def create(by, hours \\ 24) do
    cond do
      not Auth.enabled?() ->
        {:error, "authentication is off: agents need it (add a user first)"}

      not (is_number(hours) and hours > 0 and hours <= @max_hours) ->
        {:error, "hours is a number from 1 to #{@max_hours}"}

      true ->
        code = :crypto.strong_rand_bytes(18) |> Base.url_encode64(padding: false)
        expires = System.os_time(:second) + round(hours * 3600)
        update(&Map.put(&1, digest(code), %{"by" => by, "expires" => expires}))
        Audit.record("join_code", %{"by" => by, "hours" => hours})
        {:ok, %{"code" => code, "expiresAt" => iso(expires)}}
    end
  end

  @doc """
  Trades `code` for the agent user `name` and a token, from `address`:
  `{:ok, %{"agent", "token", "expiresIn"}}`, or `{:error, status, message}`.
  """
  def redeem(code, name, address) do
    with :ok <- unblocked(address),
         :ok <- valid(code, name),
         {:ok, entry} <- take(code) do
      settings = Auth.settings()

      case settings.users[name] do
        %{role: role} when role != "agent" ->
          {:error, 409, "#{name} is a user already; join with another name"}

        _ ->
          password = :crypto.strong_rand_bytes(24) |> Base.url_encode64()

          Auth.update_raw(fn raw ->
            users = Map.get(raw, "users", %{})

            entry =
              Map.merge(Map.get(users, name, %{}), %{"password" => Password.hash(password), "role" => "agent"})

            Map.put(raw, "users", Map.put(users, name, entry))
          end)

          # Its token works at once, not after the next reload of auth.json.
          Auth.reload()
          Audit.record("agent_joined", %{"agent" => name, "from" => address, "code_by" => entry["by"]})
          {:ok, token(name, Auth.settings())}
      end
    else
      {:error, :blocked, seconds} ->
        {:error, 429, "too many failed attempts; try again in #{seconds} s"}

      {:error, :code} ->
        Guard.failed(address)
        {:error, 403, "the join code is not valid (wrong, used or expired)"}

      {:error, message} ->
        {:error, 400, message}
    end
  end

  @doc "A new token for the agent user `name` (its current one still valid)."
  def renew(name), do: token(name, Auth.settings())

  defp token(name, settings) do
    minted = Auth.mint(name, ["agent"], settings.max_ttl, settings)
    %{"agent" => name, "token" => minted["access_token"], "expiresIn" => minted["expires_in"]}
  end

  defp unblocked(address) do
    case Guard.check(address) do
      :ok -> :ok
      {:blocked, seconds} -> {:error, :blocked, seconds}
    end
  end

  defp valid(code, name) do
    cond do
      not is_binary(code) or code == "" -> {:error, :code}
      not Auth.valid_name?(name) -> {:error, "name is 1 to 64 letters, digits, or _ . @ -"}
      true -> :ok
    end
  end

  # Used up as it is taken; an expired one is dropped too.
  defp take(code) do
    key = digest(code)
    now = System.os_time(:second)

    found =
      update(fn codes ->
        {Map.get(codes, key), codes |> Map.delete(key) |> Map.reject(fn {_, c} -> c["expires"] <= now end)}
      end)

    case found do
      %{"expires" => expires} = entry when expires > now -> {:ok, entry}
      _ -> {:error, :code}
    end
  end

  # One change at a time: codes are read, changed and written whole.
  defp update(fun) do
    :global.trans({__MODULE__, self()}, fn ->
      codes =
        with {:ok, text} <- File.read(file()),
             {:ok, %{} = map} <- JSON.decode(text) do
          map
        else
          _ -> %{}
        end

      {result, codes} =
        case fun.(codes) do
          {result, %{} = codes} -> {result, codes}
          %{} = codes -> {:ok, codes}
        end

      File.mkdir_p!(Path.dirname(file()))
      tmp = file() <> ".tmp"
      File.write!(tmp, JSON.encode!(codes))
      _ = File.chmod(tmp, 0o600)
      File.rename!(tmp, file())
      result
    end)
  end

  defp digest(code), do: :crypto.hash(:sha256, code) |> Base.encode16(case: :lower)
  defp iso(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
