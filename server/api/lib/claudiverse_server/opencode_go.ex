defmodule ClaudiverseServer.OpencodeGo do
  @moduledoc """
  OpenCode Go credentials: the second GLM provider the proxy sends a GLM
  request to (Proxy.ZaiKeys picks, Proxy.OpencodeGo shapes the request). A
  row of `zai_keys` with provider "opencode-go", beside the Z.ai keys, so the
  apps list, order and delete both kinds in one place (ClaudiverseServer.Zai).

  ## What is stored

  OpenCode Go has no static API key. Its credential is the console CLI's OAuth
  sign-in (`npx @opencode/console login`, credential.json):

      {type: "oauth", server: "https://opencode.ai/console", access: "st_…",
       refresh: "rt_…", expires: <ms epoch>, accountID, email, orgID, orgName}

  Of it the row keeps, encrypted under its own AAD (a Z.ai key's ciphertext
  cannot be read as one of these, nor the reverse): `access`, `refresh`,
  `expires`, `server`, `client_id` and, when given, `org_id`. The access
  token's expiry is also kept in clear (`expires_at`), so the apps and the
  refresh check read it without decrypting. Email and account id are not
  kept: nothing here needs them.

  ## Refresh

  MEASURED 2026-11-18: an access token lives ~30 days. It is refreshed when it
  has less than `refresh_before_s/0` (24 h) left:

  - before the proxy uses it (`access/1`): only when the lease says it is due,
    so a request on a fresh token never touches the database;
  - by Zai.QuotaPoller every five minutes (`check/1`), so a credential nobody
    uses does not lapse past its refresh window;
  - after OpenCode answered 401/403 (`after_refusal/2`): once, whatever the
    clock says, as AnthropicAuths.report_unauthorized/1 does.

  🔴 The refresh token ROTATES: each refresh hands back a new one and the old
  one is dead. So every refresh runs under AnthropicAuths.RefreshLock (keyed
  "opencode-go:<id>"), re-reads the row INSIDE the lock (a caller that waited
  finds it already fresh and refreshes nothing) and stores the rotated
  credential in one UPDATE before the new access token is used. Two
  concurrent refreshes would leave one holder with a refresh token the other
  had already spent. The lock is per BEAM node; blue/green is safe because
  only the live copy serves the proxy and runs the poller (ClaudiverseServer.Active).

  A refresh token the console refuses (400 invalid_grant) needs a person:
  the row goes "unauthorized" with `last_error`, and `@glm` hears of it once
  (Notifications.Router). Its access token is still used until it expires;
  nothing tries to refresh it again until it is added anew. Any other refresh
  failure is recorded in `last_error` and tried again next time, and the
  current access token is used while it lasts.

  Nothing here logs or returns a token.
  """
  import Ecto.Query
  require Logger

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.AnthropicAuths.{RefreshLock, Vault}
  alias ClaudiverseServer.Notifications.Router
  alias ClaudiverseServer.OpencodeGo.Client
  alias ClaudiverseServer.Proxy.ZaiKeys
  alias ClaudiverseServer.Zai
  alias ClaudiverseServer.Zai.Key

  @provider "opencode-go"
  @aad "zai_keys.opencode-go.v1"
  # The console CLI's own client id (`Io` in chunk-y2a9ybh3.js).
  @client_id "opencode-console-cli"
  @console "https://opencode.ai/console"
  @refresh_before_s 24 * 3600
  # A token as the console issues them (st_…, rt_…), loose about its length.
  @token ~r/\A[A-Za-z0-9._~+\/=-]{16,4096}\z/
  @client ~r/\A[A-Za-z0-9._-]{1,100}\z/

  def provider, do: @provider

  @doc "Refresh an access token with less than this many seconds left (`:opencode_go_refresh_before_s`)."
  def refresh_before_s,
    do: Application.get_env(:claudiverse_server, :opencode_go_refresh_before_s, @refresh_before_s)

  defp console_url, do: Application.get_env(:claudiverse_server, :opencode_console_url, @console)

  # --- adding ----------------------------------------------------------------

  @doc """
  Store `params` (credential.json's fields) as `label`: {:ok, key}, or
  {:error, :vault | :bad_label | :taken | {:bad_credential, sentence}}. The
  credential is not tried first: a try would be a model request or a refresh,
  and either costs something. The proxy's first use (or the poller, within
  24 h of its expiry) tries it.
  """
  def add(user_id, label, params) do
    label = if is_binary(label), do: String.trim(label), else: ""

    with :ok <- if(Vault.configured?(), do: :ok, else: {:error, :vault}),
         :ok <- Zai.label_free(user_id, label),
         {:ok, cred} <- validate(params) do
      %Key{user_id: user_id, label: label, provider: @provider, key: encrypt(cred)}
      |> Ecto.Changeset.change(
        expires_at: expires_at(cred),
        status: "ok",
        last_error: nil,
        checked_at: now()
      )
      |> Repo.insert()
    end
  end

  @doc """
  The credential to store from credential.json's fields, or
  {:error, {:bad_credential, sentence}}. The sentence names a field, never
  its value.
  """
  def validate(%{} = p) do
    with :ok <- check(p["type"] in [nil, "oauth"], "type must be \"oauth\""),
         :ok <-
           check(
             is_binary(p["access"]) and Regex.match?(@token, p["access"]),
             "access is missing or is not a token"
           ),
         :ok <-
           check(
             is_binary(p["refresh"]) and Regex.match?(@token, p["refresh"]),
             "refresh is missing or is not a token"
           ),
         :ok <-
           check(
             is_integer(p["expires"]) and p["expires"] > 0,
             "expires must be the access token's expiry in milliseconds since the epoch"
           ),
         {:ok, server} <- server(p["server"] || console_url()),
         client_id = p["client_id"] || @client_id,
         :ok <-
           check(
             is_binary(client_id) and Regex.match?(@client, client_id),
             "client_id is not a client id"
           ) do
      cred = %{
        "access" => p["access"],
        "refresh" => p["refresh"],
        "expires" => p["expires"],
        "server" => server,
        "client_id" => client_id
      }

      org = p["orgID"] || p["org_id"]
      {:ok, if(is_binary(org) and org != "", do: Map.put(cred, "org_id", org), else: cred)}
    end
  end

  def validate(_), do: {:error, {:bad_credential, "the credential is not an object"}}

  defp check(true, _), do: :ok
  defp check(_, why), do: {:error, {:bad_credential, why}}

  # The refresh token goes to this server: https only, or plain http to this
  # machine (a test's stand-in), as the CLI's own normalizeServer allows.
  defp server(s) when is_binary(s) do
    case URI.parse(s) do
      %URI{scheme: scheme, host: host, query: nil, fragment: nil, userinfo: nil} = u
      when is_binary(host) and host != "" and
             (scheme == "https" or
                (scheme == "http" and host in ["localhost", "127.0.0.1", "::1"])) ->
        {:ok, String.trim_trailing(URI.to_string(%{u | path: u.path || ""}), "/")}

      _ ->
        {:error, {:bad_credential, "server must be an https URL"}}
    end
  end

  defp server(_), do: {:error, {:bad_credential, "server must be an https URL"}}

  # --- reading -----------------------------------------------------------------

  @doc "The decrypted credential, or nil. Never for a response or a log."
  def credential(%Key{key: ct}) do
    with plain when is_binary(plain) <- Vault.decrypt(ct, @aad),
         {:ok, %{"access" => _, "refresh" => _} = cred} <- Jason.decode(plain) do
      cred
    else
      _ -> nil
    end
  end

  @doc "The access token, or nil (what Zai.secret/1 hands the proxy)."
  def access_token(%Key{} = k), do: with(%{"access" => a} <- credential(k), do: a)

  @doc "Whether an access token expiring at `at` is to be refreshed now (unknown: yes)."
  def due?(at, now \\ DateTime.utc_now())
  def due?(%DateTime{} = at, now), do: DateTime.diff(at, now) < refresh_before_s()
  def due?(_, _), do: true

  # --- using -------------------------------------------------------------------

  @doc """
  The access token the proxy sends for `lease` (Proxy.ZaiKeys: %{id, secret,
  expires_at}): `{:ok, token}` or `{:error, sentence}`. Refreshes first when
  the token is due; a token with time left is used even when its refresh
  failed.
  """
  def access(%{id: id, secret: secret, expires_at: at}) do
    if due?(at) do
      locked(id, fn row ->
        cond do
          row.status == "unauthorized" ->
            still_valid(row, "its refresh token was refused; sign in again and add it anew")

          not due?(row.expires_at) ->
            {:ok, access_token(row)}

          true ->
            with({:error, why} <- refresh(row), do: still_valid(row, why))
        end
      end)
    else
      {:ok, secret}
    end
  end

  @doc """
  OpenCode refused `failed` (401/403): one refresh, whatever the clock says,
  unless another request has refreshed the credential since. `{:ok, token}`
  (a token other than `failed`) or `{:error, sentence}`.
  """
  def after_refusal(%{id: id}, failed) do
    locked(id, fn row ->
      current = access_token(row)

      cond do
        current == nil ->
          {:error, undecryptable()}

        current != failed ->
          {:ok, current}

        row.status == "unauthorized" ->
          {:error, "its refresh token was refused; sign in again and add it anew"}

        true ->
          refresh(row)
      end
    end)
  end

  @doc """
  Refresh `row` if it is due (Zai.QuotaPoller, and the apps' check), then
  read the subscription's usage windows (Client.usage/1) for the apps: {:ok,
  row as stored now} or {:error, sentence}. A usage read that fails keeps the
  last windows and is logged: it says nothing of the credential.
  """
  def check(%Key{id: id}) do
    with {:ok, row} <-
           locked(id, fn row ->
             if row.status != "unauthorized" and due?(row.expires_at), do: refresh(row)
             {:ok, Repo.get!(Key, id)}
           end) do
      {:ok, read_usage(row)}
    end
  end

  defp read_usage(row) do
    with access when is_binary(access) <- access_token(row),
         {:ok, windows} <- Client.usage(access) do
      row |> Ecto.Changeset.change(windows: %{"windows" => windows}, checked_at: now()) |> Repo.update!()
    else
      {:error, why} ->
        Logger.warning("[opencode-go] #{inspect(row.label)}: usage not read (#{why})")
        row

      _ ->
        row
    end
  end

  defp still_valid(row, why) do
    if DateTime.after?(row.expires_at || DateTime.utc_now(), DateTime.utc_now()) do
      Logger.warning(
        "[opencode-go] #{inspect(row.label)}: not refreshed (#{why}); its access token is used until #{row.expires_at}"
      )

      {:ok, access_token(row)}
    else
      {:error, why}
    end
  end

  defp locked(id, fun) do
    RefreshLock.with_lock("opencode-go:#{id}", fn ->
      case Repo.one(from k in Key, where: k.id == ^id and k.provider == @provider) do
        nil -> {:error, "the credential is no longer stored"}
        row -> fun.(row)
      end
    end)
    |> case do
      {:error, why} when not is_binary(why) ->
        {:error, "the refresh did not finish (#{inspect(why)})"}

      other ->
        other
    end
  end

  # --- refreshing ----------------------------------------------------------------

  # Only ever called under the lock, on the row as read inside it.
  defp refresh(row) do
    case credential(row) do
      nil ->
        record(row, undecryptable())

      cred ->
        case Client.refresh(cred) do
          {:ok, t} -> rotate(row, cred, t)
          {:error, :invalid_grant} -> signed_out(row)
          {:error, why} -> record(row, why)
        end
    end
  end

  defp rotate(row, cred, t) do
    new =
      %{
        cred
        | "access" => t.access,
          "refresh" => t.refresh,
          "expires" => System.os_time(:millisecond) + t.expires_in * 1000
      }
      |> then(&if(t.org_id, do: Map.put(&1, "org_id", t.org_id), else: &1))

    # The old refresh token is spent from here on: store the new one before
    # anything uses the new access token.
    try do
      row
      |> Ecto.Changeset.change(
        key: encrypt(new),
        expires_at: expires_at(new),
        status: "ok",
        last_error: nil,
        checked_at: now()
      )
      |> Repo.update!()

      Logger.info(
        "[opencode-go] #{inspect(row.label)}: refreshed; access token valid until #{expires_at(new)}"
      )
    rescue
      e ->
        # Nothing to retry with: the refresh token this row still holds was
        # spent by the refresh that just succeeded.
        Logger.error(
          "[opencode-go] #{inspect(row.label)}: refreshed, but the rotated credential could NOT be stored " <>
            "(#{Exception.message(e) |> String.slice(0, 200)}); it will need signing in again once this access token expires"
        )
    end

    ZaiKeys.forget(row.user_id)
    {:ok, new["access"]}
  end

  defp signed_out(row) do
    why =
      "OpenCode's console refused the refresh token (invalid_grant): sign in again (npx @opencode/console login) and add the new credential in the app"

    row
    |> Ecto.Changeset.change(status: "unauthorized", last_error: why, checked_at: now())
    |> Repo.update!()

    ZaiKeys.forget(row.user_id)
    Logger.warning("[opencode-go] #{inspect(row.label)}: #{why}")

    if row.status != "unauthorized" do
      Router.glm(
        row.user_id,
        "OpenCode Go credential #{inspect(row.label)} can no longer be refreshed: #{why}. " <>
          "Until then it is used only while its access token lasts (until #{row.expires_at})."
      )
    end

    {:error, why}
  end

  defp record(row, why) do
    row |> Ecto.Changeset.change(last_error: why, checked_at: now()) |> Repo.update!()
    Logger.warning("[opencode-go] #{inspect(row.label)}: refresh failed: #{why}")
    {:error, why}
  end

  defp undecryptable, do: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again"

  defp encrypt(cred), do: Vault.encrypt(Jason.encode!(cred), @aad)

  defp expires_at(%{"expires" => ms}),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
