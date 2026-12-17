defmodule ClaudiverseServer.Zai do
  @moduledoc """
  The GLM credentials the proxy may send a GLM request with, shown beside the
  Anthropic accounts: Z.ai Coding Plan keys and their quota, and OpenCode Go
  credentials (`provider` "opencode-go", ClaudiverseServer.OpencodeGo). One
  table, `zai_keys`, so the apps list, order and delete both kinds in one
  place and Proxy.ZaiKeys reads them in one query.

  A Z.ai key is stored encrypted (AnthropicAuths.Vault, its own AAD) and
  checked against Z.ai when added and by Zai.QuotaPoller every few minutes;
  the apps see each window's used, limit, percent and reset, never the key.

  ## Order and models

  The proxy tries a user's credentials by `priority/2`, lower first. Unset, a
  credential takes its kind's default, the operator's order (2026-11-18):
  what is already paid for first, then the flat subscription, then money per
  token:

  | Kind | Default |
  |---|---|
  | Z.ai key, billing "plan" | 10 |
  | omniroute-free (free providers) | 14 |
  | Numes (free models only) | 15 |
  | OpenCode Go | 20 |
  | Mistral, Vibe | 25 |
  | Z.ai key, billing "balance" | 30 |

  A priority may carry `priority_until`: past it, the default applies again
  (a promotion with an end date). `models` limits a credential to some base
  GLM model ids (`serves?/2`); nil or [] serves every GLM model.

  ## Fleets

  `fleets` limits a credential to the seats of some fleets (Proxy.ZaiKeys);
  nil serves every seat. A Numes, Freebuff or omniroute credential always
  names its fleets (`["stadia-fw"]` unless given others): its free pool is
  for those fleets, and nothing else may fall onto it by default.
  """
  import Ecto.Query
  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.OpencodeGo
  alias ClaudiverseServer.Proxy.Numes
  alias ClaudiverseServer.Proxy.Freebuff
  alias ClaudiverseServer.Proxy.Omniroute
  alias ClaudiverseServer.Zai.{Client, Key}

  @aad "zai_keys.v1"
  @label ~r/\A[A-Za-z0-9._ -]{1,64}\z/
  # A Z.ai API key: <32 hex>.<16 alphanumerics>; loose enough for a change of length.
  @secret ~r/\A[A-Za-z0-9._-]{20,200}\z/

  @zai "zai"
  # Mistral's hosted GLM/DeepSeek (Proxy.Mistral) on the Vibe plan's allowance:
  # after the paid-for subscriptions, before the pay-as-you-go balance.
  # Numes (Proxy.Numes) ahead of the subscriptions: its models are free, and
  # its free pool's overload 429s pass the request on at once.
  # omniroute-free (Proxy.Omniroute) just ahead of Numes: both free, but its
  # providers are measured honest, and Numes's pool is ~70% overloaded.
  @defaults %{plan: 10, omniroute: 14, numes: 15, opencode_go: 20, mistral: 25, vibe: 25, balance: 30, freebuff: 28}
  @mistral "mistral"
  @vibe "vibe"
  @numes "numes"
  @freebuff "freebuff"
  # The fleets a new Numes credential serves unless it is given others
  # (operator 2026-12-07: the free pool is for the Stadia firmware fleet).
  @numes_fleets ~w(stadia-fw)
  # A Numes API key: loose, only no whitespace and a sane length.
  @numes_secret ~r/\A\S{8,400}\z/
  # A freebuff bundle: the JSON account object (token + device key), as the
  # CLI's credentials.json + device-key.json make it. Freebuff.bundle?/1 says
  # whether it parses; this only bounds its size.
  @freebuff_secret ~r/\A[\s\S]{80,8000}\z/
  # Like Numes: a freebuff account is a free lane for the fleets it names, and
  # must name them (training-harvesting providers never serve every fleet).
  @freebuff_fleets ~w(stadia-fw)
  @omniroute "omniroute"
  # Free providers again: only the fleets it names, stadia-fw unless told.
  @omniroute_fleets ~w(stadia-fw)
  # A fleet name as seats report it ("stadia-fw", "META").
  @fleet ~r/\A[A-Za-z0-9._:@-]{1,64}\z/
  # The models a new credential serves, by route (measured 2026-12-07 on account 5):
  # - a "mistral" credential with its OWN API key goes straight to Mistral
  #   (Proxy.MistralVibe @hosted), whose API-key scope serves zai-glm-5-4: glm-5.4 is in.
  # - a "mistral" credential without one goes through LiteLLM (deploy/litellm.yaml),
  #   which has no glm-5.4 entry.
  # - a "vibe" credential is refused zai-glm-5-4 by Mistral: 403 "Model zai-glm-5-4 is not
  #   available for API key with scope APIKeyScope.vibe" (code 1912).
  @mistral_models ~w(glm-5.3 glm-5.3-flash deepseek-v4.1-flash)
  @mistral_key_models ~w(glm-5.3 glm-5.3-flash glm-5.4 deepseek-v4.1-flash)

  def list(user_id), do: Repo.all(from k in Key, where: k.user_id == ^user_id, order_by: k.label)
  def list_all, do: Repo.all(Key)
  def get(user_id, id), do: Repo.one(from k in Key, where: k.user_id == ^user_id and k.id == ^id)

  @doc """
  What the upstream reads, for a call to it: a Z.ai key, or an OpenCode Go
  access token. Never for a response or a log.
  """
  def secret(%Key{provider: @zai, key: ct}), do: Vault.decrypt(ct, @aad)
  # A Mistral credential with its OWN API key (2026-11-27) hands that out; one
  # without (the placeholder "litellm") goes through LiteLLM, which holds the
  # server's key.
  def secret(%Key{provider: @mistral} = k) do
    case mistral_own_key(k) do
      nil -> with({_url, key} <- ClaudiverseServer.Proxy.Mistral.upstream(), do: key)
      own -> own
    end
  end

  # A Vibe credential's secret is its encrypted OIDC bundle: never handed out
  # as a bearer credential (Proxy.MistralVibe reads it from the row itself).
  def secret(%Key{provider: @vibe}), do: nil
  def secret(%Key{provider: @numes, key: ct}), do: Vault.decrypt(ct, @aad)

  def secret(%Key{provider: @freebuff, key: ct}), do: Vault.decrypt(ct, @aad)
  def secret(%Key{provider: @omniroute, key: ct}), do: Vault.decrypt(ct, @aad)
  def secret(%Key{} = k), do: OpencodeGo.access_token(k)

  @doc "A mistral credential's own API key, or nil for one that goes through LiteLLM."
  def mistral_own_key(%Key{provider: @mistral, key: ct}) do
    case ct && Vault.decrypt(ct, @aad) do
      k when is_binary(k) and k not in ["", "litellm"] -> k
      _ -> nil
    end
  end

  def mistral_own_key(_), do: nil

  @doc """
  Store the Mistral credential `label`: Mistral's hosted GLM-5.3, GLM-5.3 Flash
  and DeepSeek V4.1 Flash through the LiteLLM gateway (Proxy.Mistral), which
  holds the key. {:ok, key}, or {:error, :vault | :bad_label | :taken}.
  """
  def add_mistral(user_id, label, api_key \\ nil)

  def add_mistral(_user_id, _label, api_key) when api_key != nil and not is_binary(api_key), do: {:error, :bad_key}

  def add_mistral(user_id, label, api_key) do
    label = if is_binary(label), do: String.trim(label), else: ""
    api_key = api_key && String.trim(api_key)

    with :ok <- if(Vault.configured?(), do: :ok, else: {:error, :vault}),
         :ok <- label_free(user_id, label) do
      %Key{
        user_id: user_id,
        label: label,
        provider: @mistral,
        # Its own API key when given: requests then go straight to Mistral
        # (Proxy.MistralVibe's translator) and its allowance is read with it.
        key: Vault.encrypt(if(api_key in [nil, ""], do: "litellm", else: api_key), @aad)
      }
      |> Ecto.Changeset.change(
        models: if(api_key in [nil, ""], do: @mistral_models, else: @mistral_key_models),
        status: "ok",
        last_error: nil,
        checked_at: now()
      )
      |> Repo.insert()
    end
  end

  @doc """
  Store the Vibe credential `label` from the operator's OIDC bundle (the
  mistral-cc-proxy shape: issuer, client_id, refresh_token, id_token,
  id_token_expires_at, tenant): the Vibe session whose requests draw on the
  $300 "Vibe & Studio" allowance (Proxy.MistralVibe; the metadata switch is
  on the request, not here). The bundle is encrypted like a key. {:ok, key},
  or {:error, :vault | :bad_label | :taken | :bad_bundle}.
  """
  def add_vibe(user_id, label, %{"refresh_token" => rt, "id_token" => id_token} = bundle)
      when is_binary(rt) and rt != "" and is_binary(id_token) and id_token != "" do
    label = if is_binary(label), do: String.trim(label), else: ""

    with :ok <- if(Vault.configured?(), do: :ok, else: {:error, :vault}),
         :ok <- label_free(user_id, label) do
      %Key{
        user_id: user_id,
        label: label,
        provider: @vibe,
        # key is NOT NULL: a placeholder like the Mistral credential's, since
        # the bundle is the secret and it lives in oidc.
        key: Vault.encrypt("vibe-oidc", @aad),
        oidc: Vault.encrypt(Jason.encode!(bundle), @aad)
      }
      |> Ecto.Changeset.change(
        models: @mistral_models,
        status: "ok",
        last_error: nil,
        checked_at: now()
      )
      |> Repo.insert()
    end
  end

  def add_vibe(_, _, _), do: {:error, :bad_bundle}

  @doc """
  Store the Numes credential `label` with API key `secret` (Proxy.Numes):
  free models only, for the seats of `opts[:fleets]` (default
  `["stadia-fw"]`; never nil), at `opts[:priority]` (default 15). Its models'
  availability is read at once (`check/1`). {:ok, key}, or {:error, :vault |
  :bad_label | :taken | :bad_key | {field, sentence}}.
  """
  def add_numes(user_id, label, secret, opts \\ []) do
    label = if is_binary(label), do: String.trim(label), else: ""
    secret = if is_binary(secret), do: String.trim(secret), else: ""
    probe = %Key{provider: @numes}

    with :ok <- if(Vault.configured?(), do: :ok, else: {:error, :vault}),
         :ok <- if(Regex.match?(@numes_secret, secret), do: :ok, else: {:error, :bad_key}),
         {:ok, fleets} <- cast_field(probe, "fleets", Keyword.get(opts, :fleets) || @numes_fleets),
         {:ok, priority} <- cast_field(probe, "priority", Keyword.get(opts, :priority)),
         :ok <- label_free(user_id, label),
         {:ok, k} <-
           %Key{user_id: user_id, label: label, provider: @numes, key: Vault.encrypt(secret, @aad)}
           |> Ecto.Changeset.change(
             models: Numes.default_models(),
             fleets: fleets,
             priority: priority,
             windows: %{"windows" => []},
             status: "ok",
             last_error: nil,
             checked_at: now()
           )
           |> Repo.insert() do
      check(k)
    end
  end

  @doc """
  Store the Freebuff account bundle `label`: the JSON the shim reads (the
  CLI account's authToken + device key, as Proxy.Freebuff's moduledoc says;
  built by the operator's fb-poc tooling). The bundle is PROBED (its model
  list read through the shim) before it is stored, so a credential that has
  never answered is refused here. {:ok, key} or {:error, why}.
  """
  def add_freebuff(user_id, label, bundle, opts \\ []) do
    label = if is_binary(label), do: String.trim(label), else: ""
    bundle = if is_binary(bundle), do: String.trim(bundle), else: ""

    with :ok <- if(Vault.configured?(), do: :ok, else: {:error, :vault}),
         :ok <- if(Regex.match?(@freebuff_secret, bundle), do: :ok, else: {:error, :bad_key}),
         {:ok, fleets} <-
           cast_field(%Key{provider: @freebuff}, "fleets", Keyword.get(opts, :fleets) || @freebuff_fleets),
         {:ok, priority} <- cast_field(%Key{provider: @freebuff}, "priority", Keyword.get(opts, :priority)),
         :ok <- label_free(user_id, label),
         {:ok, models} <- Freebuff.models(bundle) do
      %Key{user_id: user_id, label: label, provider: @freebuff, key: Vault.encrypt(bundle, @aad)}
      |> Ecto.Changeset.change(
        models: models,
        fleets: fleets,
        priority: priority,
        windows: %{"windows" => []},
        status: "ok",
        last_error: nil,
        checked_at: now()
      )
      |> Repo.insert()
    else
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, why} -> {:error, why}
    end
  end

  @doc """
  Store the omniroute-free credential `label` with the service's key
  `secret` (Proxy.Omniroute), for the seats of `opts[:fleets]` (default
  `["stadia-fw"]`; never nil) at `opts[:priority]` (default 14). Its models
  are the ones the service lists, read with the key before anything is
  stored: an unreachable service or a refused key is a refused add. {:ok,
  key}, or {:error, :vault | :bad_label | :taken | :bad_key | {field,
  sentence} | sentence}.
  """
  def add_omniroute(user_id, label, secret, opts \\ []) do
    label = if is_binary(label), do: String.trim(label), else: ""
    secret = if is_binary(secret), do: String.trim(secret), else: ""
    probe = %Key{provider: @omniroute}

    with :ok <- if(Vault.configured?(), do: :ok, else: {:error, :vault}),
         :ok <- if(Regex.match?(@numes_secret, secret), do: :ok, else: {:error, :bad_key}),
         {:ok, fleets} <- cast_field(probe, "fleets", Keyword.get(opts, :fleets) || @omniroute_fleets),
         {:ok, priority} <- cast_field(probe, "priority", Keyword.get(opts, :priority)),
         :ok <- label_free(user_id, label),
         {:ok, models} <- Omniroute.models(secret) do
      %Key{user_id: user_id, label: label, provider: @omniroute, key: Vault.encrypt(secret, @aad)}
      |> Ecto.Changeset.change(
        models: models,
        fleets: fleets,
        priority: priority,
        windows: %{"windows" => []},
        status: "ok",
        last_error: nil,
        checked_at: now()
      )
      |> Repo.insert()
    end
  end

  defp cast_field(k, field, value) do
    case cast(k, field, value) do
      {:ok, v} -> {:ok, v}
      {:error, why} -> {:error, {field, why}}
    end
  end

  @doc ":ok, or {:error, :bad_label | :taken}: whether `label` may name a new credential of `user_id`."
  def label_free(user_id, label) do
    cond do
      not (is_binary(label) and Regex.match?(@label, label)) ->
        {:error, :bad_label}

      Repo.exists?(from k in Key, where: k.user_id == ^user_id and k.label == ^label) ->
        {:error, :taken}

      true ->
        :ok
    end
  end

  @doc """
  Check `secret` against Z.ai and store it as `label`: {:ok, key},
  {:error, :vault} (no key: never stored in the clear), :bad_label,
  :bad_key, :taken, or {:error, {:zai, sentence}}.
  """
  def add(user_id, label, secret) do
    label = if is_binary(label), do: String.trim(label), else: ""
    secret = if is_binary(secret), do: String.trim(secret), else: ""

    cond do
      not Vault.configured?() ->
        {:error, :vault}

      not Regex.match?(@label, label) ->
        {:error, :bad_label}

      not Regex.match?(@secret, secret) ->
        {:error, :bad_key}

      Repo.exists?(from k in Key, where: k.user_id == ^user_id and k.label == ^label) ->
        {:error, :taken}

      true ->
        case Client.quota(secret) do
          {:ok, q} ->
            %Key{user_id: user_id, label: label, key: Vault.encrypt(secret, @aad)}
            |> Ecto.Changeset.change(facts(q))
            |> Repo.insert()

          {:error, why} ->
            {:error, {:zai, why}}
        end
    end
  end

  @doc """
  Read the key's quota again and store it, or why it could not be read. An
  OpenCode Go credential is refreshed if it is due and its subscription's
  usage windows read (OpencodeGo.check/1).
  """
  # Nothing to read: Mistral reports no plan windows through the API.
  # The Vibe plan's monthly allowance (Proxy.Mistral.budget/0); a failed read
  # keeps the last windows and says why.
  def check(%Key{provider: @mistral} = k) do
    changes =
      case ClaudiverseServer.Proxy.Mistral.budget(mistral_own_key(k)) do
        {:ok, windows} ->
          %{windows: %{"windows" => windows}, status: "ok", last_error: nil, checked_at: now()}

        {:error, why} ->
          %{status: "error", last_error: why, checked_at: now()}
      end

    k |> Ecto.Changeset.change(changes) |> Repo.update()
  end

  # The Vibe credential: its allowance windows come from Mistral's billing
  # endpoint the same way (both draw on Vibe Pro), and a live ID token says ok.
  def check(%Key{provider: @vibe} = k) do
    # An expired ID token is normal: try the refresh (Proxy.MistralVibe
    # serializes it on the row), not just the freshness test — a stale token
    # must not read as a dead credential.
    base =
      case ClaudiverseServer.Proxy.MistralVibe.id_token(k) do
        {:ok, _} ->
          %{status: "ok", last_error: nil}

        {:error, why} ->
          %{status: "error", last_error: "its Vibe session could not be refreshed: #{why}"}
      end

    changes =
      # Its own session's allowances, not the server's API key's (one account).
      case ClaudiverseServer.Proxy.MistralVibe.budget(k) do
        {:ok, windows} -> Map.merge(base, %{windows: %{"windows" => windows}, checked_at: now()})
        {:error, why} -> Map.merge(base, %{last_error: why, checked_at: now()})
      end

    k |> Ecto.Changeset.change(changes) |> Repo.update()
  end

  # Freebuff: no usage windows (its allowance is the CLI account's day); the
  # check re-reads the shim's model list with the account bundle, which also
  # proves the account still signs in. Before this clause existed the generic
  # Z.ai check ran on it and reported "token expired or incorrect".
  def check(%Key{provider: @freebuff} = k) do
    changes =
      case secret(k) do
        nil ->
          %{status: "error", last_error: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again", checked_at: now()}

        bundle ->
          case Freebuff.models(bundle) do
            {:ok, models} -> %{models: models, status: "ok", last_error: nil, checked_at: now()}
            {:error, why} -> %{status: "error", last_error: "the freebuff shim: #{why}", checked_at: now()}
          end
      end

    k |> Ecto.Changeset.change(changes) |> Repo.update()
  end

  # omniroute-free: no usage windows (its providers are free; a spent one is
  # marked by its own 429 and Retry-After), so the Pool shows no percent. The
  # check re-reads the model list, which also proves the key. A failed read
  # keeps the last models and says why.
  def check(%Key{provider: @omniroute} = k) do
    changes =
      case secret(k) do
        nil ->
          %{status: "error", last_error: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again", checked_at: now()}

        s ->
          case Omniroute.models(s) do
            {:ok, models} -> %{models: models, windows: %{"windows" => []}, status: "ok", last_error: nil, checked_at: now()}
            {:error, why} -> %{status: "error", last_error: why, checked_at: now()}
          end
      end

    k |> Ecto.Changeset.change(changes) |> Repo.update()
  end

  # Numes: no usage windows (its models are free), but whether they still
  # are: each model the credential lists stays served while its `:free` id is
  # listed at price zero (Proxy.Numes.availability/2); the others are kept
  # under "unavailable", which Proxy.ZaiKeys does not serve, until a check
  # finds them again. A failed read keeps the last finding and says why.
  def check(%Key{provider: @numes} = k) do
    models = k.models || Numes.default_models()

    changes =
      case secret(k) do
        nil ->
          %{status: "error", last_error: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again", checked_at: now()}

        s ->
          case Numes.availability(s, models) do
            {:ok, gone} when gone == %{} ->
              %{windows: %{"windows" => [], "unavailable" => []}, status: "ok", last_error: nil, checked_at: now()}

            {:ok, gone} ->
              %{
                windows: %{"windows" => [], "unavailable" => gone |> Map.keys() |> Enum.sort()},
                status: "error",
                last_error: "not served until Numes lists it free again: " <> (gone |> Map.values() |> Enum.sort() |> Enum.join("; ")),
                checked_at: now()
              }

            {:error, why} ->
              %{status: "error", last_error: why, checked_at: now()}
          end
      end

    k |> Ecto.Changeset.change(changes) |> Repo.update()
  end

  def check(%Key{provider: "opencode-go"} = k) do
    case OpencodeGo.check(k) do
      {:ok, k} -> {:ok, k}
      {:error, _} -> {:ok, Repo.get(Key, k.id) || k}
    end
  end

  def check(%Key{} = k) do
    changes =
      case secret(k) do
        nil ->
          %{
            status: "error",
            last_error: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again",
            checked_at: now()
          }

        s ->
          case Client.quota(s) do
            {:ok, q} -> facts(q)
            {:error, why} -> %{status: "error", last_error: why, checked_at: now()}
          end
      end

    k |> Ecto.Changeset.change(changes) |> Repo.update()
  end

  def delete(%Key{} = k), do: Repo.delete(k)

  @doc """
  A key as the apps see it: never the key itself. `priority` is the one in
  force (`priority/2`), `priority_set` the stored one (nil: the default).
  """
  def view(%Key{} = k) do
    zai = k.provider == @zai

    %{
      id: k.id,
      label: k.label,
      # The provider account, as the operator named it; the apps show one
      # block per account (null: on its own).
      account: k.account,
      provider: k.provider,
      level: k.level,
      windows: (k.windows || %{})["windows"] || [],
      status: k.status,
      last_error: k.last_error,
      checked_at: k.checked_at,
      billing: if(zai, do: k.billing),
      priority: priority(k),
      priority_set: k.priority,
      priority_until: k.priority_until,
      models: k.models || [],
      # null: every seat.
      fleets: k.fleets,
      # null: no one; else the fleets whose seats it never serves.
      exclude_fleets: k.exclude_fleets,
      expires_at: if(zai, do: nil, else: k.expires_at)
    }
  end

  @doc """
  The priority `k` is tried at now, lower first: its own while it has one
  and its `priority_until` (if any) is ahead, else its kind's default.
  """
  def priority(%Key{} = k, now \\ DateTime.utc_now()) do
    if is_integer(k.priority) and
         (k.priority_until == nil or DateTime.after?(k.priority_until, now)),
       do: k.priority,
       else: default_priority(k)
  end

  defp default_priority(%Key{provider: @zai, billing: "balance"}), do: @defaults.balance
  defp default_priority(%Key{provider: @zai}), do: @defaults.plan
  defp default_priority(%Key{provider: @mistral}), do: @defaults.mistral
  defp default_priority(%Key{provider: @vibe}), do: @defaults.vibe
  defp default_priority(%Key{provider: @numes}), do: @defaults.numes
  defp default_priority(%Key{provider: @omniroute}), do: @defaults.omniroute
  defp default_priority(%Key{}), do: @defaults.opencode_go

  @doc """
  Whether a credential limited to `models` serves `model`. Matched on the
  base id: `glm-5.3[1m]` is `glm-5.3`, and `glm-5.3-flash` is not.
  """
  # No list means every GLM model, never DeepSeek: Z.ai serves only GLM, and
  # the "coding plan" credential carries an empty list (2026-11-28). A DeepSeek
  # id goes only to a credential that names it.
  def serves?(models, model) when models in [nil, []] and is_binary(model),
    do: String.starts_with?(base_model(model), "glm-")

  def serves?(models, _model) when models in [nil, []], do: true

  def serves?(models, model) when is_list(models) and is_binary(model),
    do: base_model(model) in models

  def serves?(_, _), do: false

  @doc "A GLM model id without Claude Code's `[1m]` suffix."
  def base_model(model), do: Regex.replace(~r/\[1m\]\z/i, model, "")

  @billings ~w(plan balance)
  # A credential's `models` entry: a GLM or DeepSeek id (DeepSeek runs on the
  # OpenCode Go subscription since 2026-11-28, Proxy.OpencodeGo).
  @model ~r/\A(glm|deepseek)-[a-z0-9._-]{1,60}\z/
  # OpenCode Go also serves Meta's Muse models (operator 2026-12-09: Muse
  # Ember free there for a while, for the stadia fleet); no other provider does.
  @opencode_model ~r/\A(glm|deepseek|muse)-[a-z0-9._-]{1,60}\z/

  @doc """
  Change what the apps may set on `k`, from the fields present in `params`
  (absent: unchanged; null: back to the default):

  - `billing`: "plan" or "balance" (Z.ai keys only);
  - `priority`: an integer 0..1000, lower tried first;
  - `priority_until`: an ISO 8601 time, after which the default applies again;
  - `models`: base GLM model ids (`["glm-5.3"]`); [] serves every one. A
    Numes credential takes only models with a free mapping (Proxy.Numes);
  - `fleets`: fleet names (`["stadia-fw"]`) whose seats it serves; null
    serves every seat, which a Numes, Freebuff or omniroute credential may
    never do;
  - `exclude_fleets`: fleet names whose seats it never serves; null excludes
    no one. A seat of no known fleet is served (unlike `fleets`), so it can
    keep one fleet off a credential every other seat shares.

  {:ok, key} or {:error, {field, sentence}}.
  """
  def update(%Key{} = k, params) when is_map(params) do
    fields = Map.take(params, ~w(billing priority priority_until models account fleets exclude_fleets))

    if fields == %{} do
      {:error, {"params", "nothing to change: give billing, priority, priority_until, models, account, fleets or exclude_fleets"}}
    else
      Enum.reduce_while(fields, {:ok, %{}}, fn {f, v}, {:ok, acc} ->
        case cast(k, f, v) do
          {:ok, value} -> {:cont, {:ok, Map.put(acc, String.to_existing_atom(f), value)}}
          {:error, why} -> {:halt, {:error, {f, why}}}
        end
      end)
      |> case do
        {:ok, changes} -> k |> Ecto.Changeset.change(changes) |> Repo.update()
        error -> error
      end
    end
  end

  defp cast(%Key{provider: @zai}, "billing", b) when b in @billings, do: {:ok, b}
  defp cast(%Key{provider: @zai}, "billing", _), do: {:error, "billing is plan or balance"}
  defp cast(%Key{}, "billing", _), do: {:error, "billing applies to Z.ai keys only"}
  # Any printable name up to 128 characters ("@" allowed: an email is the
  # usual one); null or "" clears it.
  defp cast(_, "account", a) when a in [nil, ""], do: {:ok, nil}

  defp cast(_, "account", a) when is_binary(a) do
    a = String.trim(a)
    if a != "" and String.length(a) <= 128 and String.printable?(a) and not String.contains?(a, ["\n", "\r"]),
      do: {:ok, a},
      else: {:error, "account is a name of 1-128 printable characters, or null"}
  end

  defp cast(_, "account", _), do: {:error, "account is a name of 1-128 printable characters, or null"}

  defp cast(_, "priority", nil), do: {:ok, nil}
  defp cast(_, "priority", p) when is_integer(p) and p in 0..1000, do: {:ok, p}

  defp cast(_, "priority", _),
    do: {:error, "priority is an integer from 0 to 1000, or null for the default"}

  defp cast(_, "priority_until", nil), do: {:ok, nil}

  defp cast(_, "priority_until", s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} ->
        {:ok, DateTime.truncate(at, :second)}

      _ ->
        {:error,
         "priority_until is an ISO 8601 time with its offset (2026-11-22T00:00:00Z), or null"}
    end
  end

  defp cast(_, "priority_until", _),
    do:
      {:error,
       "priority_until is an ISO 8601 time with its offset (2026-11-22T00:00:00Z), or null"}

  # Numes serves free models only: a model without a free mapping is refused
  # here, not left for the proxy to skip.
  defp cast(%Key{provider: @numes}, "models", ms) when is_list(ms) do
    bases = for m <- ms, is_binary(m), do: base_model(String.trim(m))

    if bases != [] and length(bases) == length(ms) and Enum.all?(bases, &Numes.free_id/1),
      do: {:ok, Enum.uniq(bases)},
      else: {:error, "a Numes credential serves only its free models: #{Enum.join(Numes.default_models(), ", ")}"}
  end

  defp cast(_, "models", nil), do: {:ok, nil}

  defp cast(%Key{} = k, "models", ms) when is_list(ms) and length(ms) <= 20 do
    bases = for m <- ms, is_binary(m), do: base_model(String.trim(m))
    allowed = if k.provider == "opencode-go", do: @opencode_model, else: @model

    if length(bases) == length(ms) and Enum.all?(bases, &Regex.match?(allowed, &1)),
      do: {:ok, if(bases == [], do: nil, else: Enum.uniq(bases))},
      else: {:error, "models is a list of GLM or DeepSeek model ids (\"glm-5.3\", \"deepseek-v4.1-flash\"), or null for every one"}
  end

  defp cast(_, "models", _),
    do: {:error, "models is a list of GLM or DeepSeek model ids (\"glm-5.3\", \"deepseek-v4.1-flash\"), or null for every one"}

  defp cast(%Key{provider: p}, "fleets", nil) when p in [@numes, @freebuff, @omniroute],
    do: {:error, "a #{p} credential serves only the fleets it names: fleets cannot be null"}

  defp cast(_, "fleets", nil), do: {:ok, nil}

  defp cast(_, "fleets", fs) when is_list(fs) and length(fs) <= 50 do
    names = for f <- fs, is_binary(f), do: String.trim(f)

    if length(names) == length(fs) and Enum.all?(names, &Regex.match?(@fleet, &1)),
      do: {:ok, Enum.uniq(names)},
      else: {:error, "fleets is a list of fleet names (\"stadia-fw\"), or null for every seat"}
  end

  defp cast(_, "fleets", _),
    do: {:error, "fleets is a list of fleet names (\"stadia-fw\"), or null for every seat"}

  defp cast(_, "exclude_fleets", nil), do: {:ok, nil}

  defp cast(_, "exclude_fleets", fs) when is_list(fs) and length(fs) <= 50 do
    names = for f <- fs, is_binary(f), do: String.trim(f)

    cond do
      length(names) != length(fs) or not Enum.all?(names, &Regex.match?(@fleet, &1)) ->
        {:error, "exclude_fleets is a list of fleet names (\"stadia-fw\"), or null to exclude no one"}

      # [] would read as "excludes no one" and be stored as a list: one spelling only.
      names == [] ->
        {:ok, nil}

      true ->
        {:ok, Enum.uniq(names)}
    end
  end

  defp cast(_, "exclude_fleets", _),
    do: {:error, "exclude_fleets is a list of fleet names (\"stadia-fw\"), or null to exclude no one"}

  @doc """
  Set what `key` draws on: "plan" (the Coding Plan's windows) or "balance"
  (the prepaid balance). MEASURED 2026-11-16: with the plan's week spent
  (139,988/140,000) a Standard key on https://api.z.ai/api/anthropic still
  answered glm-5.3 (600 output tokens) and the plan's count did not move, so
  that key bills the balance, while Z.ai's usage endpoint reports the
  account's plan for it all the same.
  """
  def set_billing(%Key{provider: @zai} = k, billing) when billing in @billings,
    do: k |> Ecto.Changeset.change(billing: billing) |> Repo.update()

  def set_billing(_k, _billing), do: {:error, :bad_billing}

  defp facts(%{level: level, windows: windows}),
    do: %{
      level: level,
      windows: %{"windows" => windows},
      status: "ok",
      last_error: nil,
      checked_at: now()
    }

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
