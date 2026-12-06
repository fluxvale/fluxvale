defmodule FluxVale.Billing.Operations.PostEntry do
  @moduledoc """
  The idempotent single-entry poster — the internal seam every posting
  operation (grant/credit/debit/reverse) routes through; the port of v1's
  `Billing.post/5`, split so each verb-named operation owns its semantics
  (defaults, direction, guards) while the replay rule lives in exactly
  one place.

  `amount` is always a magnitude in whole cents — the sign is applied from
  `type`, so a caller cannot invert a posting by passing a negative. With
  `idempotency_key: "..."`, a repeated post returns the existing entry
  unchanged; a truly concurrent duplicate loses to the
  `(wallet_id, idempotency_key)` identity and surfaces as an error — the
  correct failure mode, never a double-post. Keyless posts always insert.

  `fields:` (a map) carries extra accepted ledger attributes onto the
  created row — the tax facts of gate 3 (ADR-0029 Am. 3): charge
  credits get them from CompleteTopup, refund debits copy the original's
  from ReverseEntry. Every other posting stays null.

  The `wallets:<wallet_id>` broadcast (#996) rides ASH'S NATIVE emission —
  PostEntry takes no `return_notifications?` and no caller notifies. Ash's
  decision tree (`Ash.Actions.Helpers.notify/3`): with an Ash-started
  transaction open the notification queues in the process dict and flushes
  at the OUTERMOST Ash-started commit (the settle/reverse/goodwill action
  transactions wrap their nested postings); with none open it emits
  immediately (the bare webhook credits). The one shape where the event is
  NOT delivered: a bare caller-managed Ecto transaction with no Ash
  transaction anywhere — `Ash.Notifier.notify/1` then refuses the
  in-transaction send. That shape is test-only (production callers are
  either bare or inside an Ash action's transaction); the test suites
  driving it ignore the warning (`config :ash, :missed_notifications,
  :ignore` in config/test.exs) and production keeps the default `:warn`.
  A replay hit creates no row, so no notification exists to deliver.

  System operation — runs with `authorize?: false` (the posting machinery;
  actors read the ledger, they never post to it).
  """

  alias FluxVale.Billing.LedgerEntry
  alias FluxVale.Billing.Types.EntryReason
  alias FluxVale.Billing.Types.EntryType
  alias FluxVale.Billing.Wallet

  require Ash.Query

  @spec call(Wallet.t(), EntryType.t(), pos_integer(), EntryReason.t(), keyword()) ::
          {:ok, LedgerEntry.t()} | {:error, term()}
  def call(%Wallet{} = wallet, type, amount, reason, opts \\ [])
      when type in [:credit, :debit] and is_integer(amount) and amount > 0 do
    idempotency_key = Keyword.get(opts, :idempotency_key)
    reverses_id = Keyword.get(opts, :reverses_id)
    fields = Keyword.get(opts, :fields) || %{}

    case existing_for_key(wallet, idempotency_key) do
      :none ->
        create_entry(
          wallet,
          signed_amount(type, amount),
          type,
          reason,
          idempotency_key,
          reverses_id,
          fields
        )

      # A replay hit created no row — no notification exists to deliver.
      {:ok, entry} ->
        {:ok, entry}

      # defensive: DB read failure from existing_for_key — propagates
      # rather than risking a double-post; not simulatable under the
      # sandbox (the same arm existing_for_key excludes)
      # coveralls-ignore-start
      {:error, _reason} = error ->
        error
        # coveralls-ignore-stop
    end
  end

  defp signed_amount(:credit, amount), do: amount
  defp signed_amount(:debit, amount), do: -amount

  # `{:ok, entry}` on an idempotent hit, `:none` when free to post. A read
  # failure propagates rather than risking a double-post.
  defp existing_for_key(_wallet, nil), do: :none

  defp existing_for_key(%Wallet{} = wallet, key) do
    result =
      LedgerEntry
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(wallet_id == ^wallet.id and idempotency_key == ^key)
      |> Ash.Query.limit(1)
      |> Ash.read(authorize?: false)

    case result do
      {:ok, [entry | _rest]} ->
        {:ok, entry}

      {:ok, []} ->
        :none

      # defensive: DB read failure — propagates rather than risking a
      # double-post; not simulatable under the sandbox
      # coveralls-ignore-start
      {:error, _reason} = error ->
        error
        # coveralls-ignore-stop
    end
  end

  defp create_entry(wallet, amount, type, reason, key, reverses_id, fields) do
    params =
      Map.merge(
        %{
          wallet_id: wallet.id,
          amount: amount,
          type: type,
          reason: reason,
          idempotency_key: key,
          reverses_id: reverses_id
        },
        fields
      )

    result =
      LedgerEntry
      |> Ash.Changeset.for_create(:create, params)
      # No return_notifications? — the wallets:<wallet_id> broadcast rides
      # Ash's native emission (#996 review round): queued when an
      # Ash-started transaction is open (the settle/reverse/goodwill
      # action transactions wrap their nested postings) and flushed at the
      # outermost commit; emitted immediately otherwise. Wrapper-level
      # notify calls were wrong — inside an outer transaction
      # Ash.Notifier.notify refuses the send and DROPS it.
      |> Ash.create(authorize?: false)

    case result do
      {:ok, entry} ->
        {:ok, entry}

      # defensive: an insert failure here is a DB failure or the
      # idempotency-identity backstop for an UNLOCKED caller (grant and
      # credit hold no lock — two concurrent same-key credits race, and
      # the loser lands here). True concurrency only: no sequential test
      # can reach it.
      # coveralls-ignore-start
      {:error, _reason} = error ->
        error
        # coveralls-ignore-stop
    end
  end
end
