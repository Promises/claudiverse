defmodule ClaudiverseServer.Forge do
  @moduledoc """
  The operator's Forgejo and Gitea tokens, and what seats watch there (`fj:`
  titles, Forge.Poller). Apart from GitHub: a forge is any server speaking
  Gitea's API (`/api/v1`), named by its base URL (scheme, host and port).

  A token is optional: a public repository reads without one. A token is
  checked when it is added, and on request: its account (`GET /api/v1/user`)
  and the server's version (`GET /api/v1/version`). A 401 stores nothing.

  Stored encrypted (Vault, "forge_tokens.v1": a GitHub or pool ciphertext
  does not decrypt as one); never logged, never returned by any API.
  """
  import Ecto.Query

  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.Forge.{Client, Cursor, Events, Token}
  alias ClaudiverseServer.Notifications.Router
  alias ClaudiverseServer.Repo

  @aad "forge_tokens.v1"
  @label ~r/\A[A-Za-z0-9._ -]{1,64}\z/
  # Forgejo and Gitea make 40 hexadecimal characters; allow any plain token shape.
  @secret ~r/\A[A-Za-z0-9_]{20,255}\z/

  def list(user_id), do: Repo.all(from t in Token, where: t.user_id == ^user_id, order_by: [t.base_url, t.label])

  def get(user_id, id), do: Repo.one(from t in Token, where: t.user_id == ^user_id and t.id == ^id)

  @doc "The plaintext token, for a call to the forge. Never for a response or a log."
  def secret(%Token{token: ct}), do: Vault.decrypt(ct, @aad)

  @doc """
  `url` as a forge's base URL: `scheme://host[:port]`, the host lowercased, a
  default port dropped, no trailing slash. {:ok, base} or :error (not http or
  https, no host, or a path, query, fragment or user part).
  """
  def normalize_base_url(url) when is_binary(url) do
    uri = url |> String.trim() |> String.trim_trailing("/") |> URI.parse()

    with true <- uri.scheme in ["http", "https"],
         host when is_binary(host) and host != "" <- uri.host,
         true <- Regex.match?(~r/\A[A-Za-z0-9.-]{1,253}\z/, host),
         true <- uri.path in [nil, ""] and uri.query == nil and uri.fragment == nil and uri.userinfo == nil do
      default? = uri.port == URI.default_port(uri.scheme)
      {:ok, "#{uri.scheme}://#{String.downcase(host)}#{if default?, do: "", else: ":#{uri.port}"}"}
    else
      _ -> :error
    end
  end

  def normalize_base_url(_), do: :error

  @doc ~S|The host a base URL names, as a watch title spells it: "host" or "host:port".|
  def host_of(base_url) do
    uri = URI.parse(base_url)
    if uri.port == URI.default_port(uri.scheme), do: uri.host, else: "#{uri.host}:#{uri.port}"
  end

  @doc """
  Check `secret` against the forge at `base_url` and store it as `label`.
  {:ok, token}, {:error, :vault} (no key: never stored in the clear),
  {:error, :bad_base_url}, {:error, :bad_label}, {:error, :bad_token},
  {:error, :taken}, or {:error, {:forge, sentence}} (refused, or unreachable).
  """
  def add(user_id, base_url, label, secret) do
    label = if is_binary(label), do: String.trim(label), else: ""
    secret = if is_binary(secret), do: String.trim(secret), else: ""

    with true <- Vault.configured?() || {:error, :vault},
         {:ok, base} <- normalize_base_url(base_url) |> ok_or(:bad_base_url),
         true <- Regex.match?(@label, label) || {:error, :bad_label},
         true <- Regex.match?(@secret, secret) || {:error, :bad_token},
         false <- Repo.exists?(from t in Token, where: t.user_id == ^user_id and t.base_url == ^base and t.label == ^label) && {:error, :taken} do
      case inspect_token(base, secret) do
        {:ok, facts} ->
          now = DateTime.utc_now() |> DateTime.truncate(:second)

          %Token{user_id: user_id, base_url: base, label: label, token: Vault.encrypt(secret, @aad)}
          |> Ecto.Changeset.change(Map.merge(facts, %{status: "ok", last_error: nil, checked_at: now}))
          |> Ecto.Changeset.unique_constraint([:user_id, :base_url, :label])
          |> Repo.insert()
          |> case do
            {:ok, t} -> {:ok, t}
            {:error, _} -> {:error, :taken}
          end

        {:error, {:forge, why, _status}} ->
          {:error, {:forge, why}}
      end
    end
  end

  defp ok_or({:ok, v}, _), do: {:ok, v}
  defp ok_or(_, why), do: {:error, why}

  @doc "Check a stored token again: its account and the server's version, or why the forge refused it."
  def check(%Token{} = t) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    changes =
      case secret(t) do
        nil -> %{status: "error", last_error: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again"}
        secret ->
          case inspect_token(t.base_url, secret) do
            {:ok, facts} -> Map.merge(facts, %{status: "ok", last_error: nil})
            {:error, {:forge, why, status}} -> %{status: status, last_error: why}
          end
      end

    t |> Ecto.Changeset.change(Map.put(changes, :checked_at, now)) |> Repo.update()
  end

  def delete(%Token{} = t), do: Repo.delete(t)

  @doc "Record what a read found about `t`: its status and why."
  def mark(%Token{} = t, status, why) do
    t |> Ecto.Changeset.change(status: status, last_error: why, checked_at: DateTime.utc_now() |> DateTime.truncate(:second)) |> Repo.update()
  end

  @doc """
  The base URL a watched `host` is read at: a stored token's for that host (so
  a forge on plain http, or on a port, is reached as its token was added),
  else `https://<host>`.
  """
  def base_url_for(tokens, host) do
    case Enum.find(tokens, &(host_of(&1.base_url) == host)) do
      %Token{base_url: base} -> base
      nil -> "https://" <> host
    end
  end

  @doc "The token `host` is read with: the user's first usable one for it (by id), or nil (read without one)."
  def reader(tokens, host) do
    tokens
    |> Enum.filter(&(host_of(&1.base_url) == host and &1.status != "unauthorized"))
    |> Enum.min_by(& &1.id, fn -> nil end)
  end

  @doc """
  What `user_id`'s seats watch of forges: one entry per title (`fj:…`,
  `@forge`) with the seats watching it; for a repository, its host, the base
  URL it is read at, the token it is read with (nil: none, so only a public
  repository reads) and when it was last read.
  """
  def subscriptions(user_id) do
    tokens = list(user_id)

    by_title =
      for {seat, titles} <- Router.watchers(user_id), t <- titles, String.starts_with?(t, "fj:") or t == "@forge", reduce: %{} do
        acc -> Map.update(acc, t, [seat], &[seat | &1])
      end

    for {title, seats} <- Enum.sort(by_title) do
      case Events.repo_watch(title) do
        {host, repo} ->
          token = reader(tokens, host)

          %{title: title, seats: Enum.sort(seats), host: host, repo: repo, base_url: base_url_for(tokens, host),
            token: token && %{id: token.id, label: token.label},
            last_read_at: Cursor.read_at(user_id, Events.key(host, repo))}

        nil ->
          %{title: title, seats: Enum.sort(seats), host: nil, repo: nil, base_url: nil, token: nil, last_read_at: nil}
      end
    end
  end

  # --- asking the forge ---------------------------------------------------------------

  defp inspect_token(base_url, secret) do
    case Client.get(base_url, secret, "/user") do
      {:ok, %{status: 200, body: %{"login" => login}}} when is_binary(login) ->
        {:ok, %{login: String.slice(login, 0, 255), version: version(base_url, secret)}}

      {:ok, %{status: 401}} ->
        {:error, {:forge, "the forge refused the token (401): it is wrong, expired or revoked", "unauthorized"}}

      {:ok, %{status: status, body: body}} ->
        {:error, {:forge, "the forge answered #{status}#{message(body)}", "error"}}

      {:error, why} ->
        {:error, {:forge, "the forge could not be reached: #{why}", "error"}}
    end
  end

  defp version(base_url, secret) do
    case Client.get(base_url, secret, "/version") do
      {:ok, %{status: 200, body: %{"version" => v}}} when is_binary(v) -> String.slice(v, 0, 100)
      _ -> nil
    end
  end

  defp message(%{"message" => m}) when is_binary(m), do: ": " <> String.slice(m, 0, 200)
  defp message(_), do: ""
end
