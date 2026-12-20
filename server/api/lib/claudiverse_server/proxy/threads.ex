defmodule ClaudiverseServer.Proxy.Threads do
  @moduledoc """
  Which pool account holds each server-side conversation thread a pooled seat
  opened (Claude Code's `/v1/messages/threads/<id>/messages`, Request.endpoint/2).

  A thread lives at Anthropic under the account that created it: a thread made
  on account A does not exist on account B. Pooled seats get a lease per
  request and move between accounts on a 429, so ProxyPlug pins each thread to
  the account that first answered it 2xx (a create, or a continue the proxy had
  no pin for), and sends every later request on it to that account, or to
  none: a pinned thread is never failed over.

  ASSUMED, not measured (no real thread request has been seen; 2.1.352 gates
  them off): that thread ids are account-scoped, and that Anthropic expires
  threads, so Claude Code must already recover from an unknown or expired one
  by creating a new thread with the whole history. That recovery is what the
  proxy's 404 for an unavailable account relies on.

  The pins are in ETS only: a restart forgets them, and an unpinned continue
  goes to the current lease as before threads existed. A pin lives
  `@ttl_ms` (24 h) from its last use; at most `@max` are kept, the oldest
  dropped first.

  Also here: whether a thread request is worth telling the operator about
  (`notice?/0`): the first one per boot, then at most once a day.
  """
  use GenServer

  @table __MODULE__
  @ttl_ms :timer.hours(24)
  @notice_every_ms :timer.hours(24)
  @max 20_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
    {:ok, %{noticed_at: nil}}
  end

  @doc "Pin `thread_id` to the account `auth_id` (`label` for logs and the seat's error)."
  def pin(thread_id, auth_id, label) when is_binary(thread_id) do
    safe(fn ->
      :ets.insert(@table, {thread_id, auth_id, label, now_ms() + @ttl_ms})
      if :ets.info(@table, :size) > @max, do: GenServer.cast(__MODULE__, :trim)
    end)

    :ok
  end

  @doc "`{:ok, %{auth_id, label}}` for a pinned thread (its life restarts), else `:none`."
  def lookup(thread_id) when is_binary(thread_id) do
    case safe(fn -> :ets.lookup(@table, thread_id) end) do
      [{^thread_id, auth_id, label, until}] ->
        if until > now_ms() do
          safe(fn -> :ets.update_element(@table, thread_id, {4, now_ms() + @ttl_ms}) end)
          {:ok, %{auth_id: auth_id, label: label}}
        else
          safe(fn -> :ets.delete(@table, thread_id) end)
          :none
        end

      _ ->
        :none
    end
  end

  def lookup(_), do: :none

  @doc "Forget one pin (its account refused it, so the thread is gone for the proxy)."
  def unpin(thread_id), do: safe(fn -> :ets.delete(@table, thread_id) end)

  @doc """
  True for the first thread request this boot, then once a day at most: the
  caller logs and tells the operator. Serialised, so two requests at once do
  not both report.
  """
  def notice? do
    GenServer.call(__MODULE__, :notice?)
  catch
    :exit, _ -> false
  end

  @doc false
  # Tests: forget every pin. The notice stays DISARMED unless `notice: true`:
  # its broadcast reaches the shared Notifications.Router, which reads the
  # database, and one handled after its test ended failed a later test on
  # sandbox ownership (measured 2026-12-18: 2 of ~10 runs). Only the test of the
  # notice itself arms it, and waits for the router to finish.
  def reset(opts \\ []) do
    safe(fn -> :ets.delete_all_objects(@table) end)
    GenServer.call(__MODULE__, {:reset, Keyword.get(opts, :notice, false)})
  end

  @impl true
  def handle_call(:notice?, _from, %{noticed_at: at} = state) do
    now = now_ms()

    if at == nil or now - at >= @notice_every_ms,
      do: {:reply, true, %{state | noticed_at: now}},
      else: {:reply, false, state}
  end

  def handle_call({:reset, armed?}, _from, state),
    do: {:reply, :ok, %{state | noticed_at: if(armed?, do: nil, else: now_ms())}}

  # Over the cap: the expired go, then the oldest until a tenth is free.
  @impl true
  def handle_cast(:trim, state) do
    now = now_ms()
    :ets.select_delete(@table, [{{:_, :_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    over = :ets.info(@table, :size) - div(@max * 9, 10)

    if over > 0 do
      :ets.tab2list(@table)
      |> Enum.sort_by(&elem(&1, 3))
      |> Enum.take(over)
      |> Enum.each(&:ets.delete(@table, elem(&1, 0)))
    end

    {:noreply, state}
  end

  defp safe(fun) do
    fun.()
  rescue
    ArgumentError -> nil
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
