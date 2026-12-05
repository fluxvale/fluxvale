defmodule FluxVale.Billing.Operations.CreditWallet do
  @moduledoc """
  Posts externally funded `:credit` (reason `:purchase`) — the M6 payment
  webhook's posting surface (ADR-0029). Pass `idempotency_key:` derived
  from the payment id: a retried webhook replays to the same entry, never
  a double credit. System operation, `authorize?: false`.
  """

  alias FluxVale.Accounts.Organization
  alias FluxVale.Billing.LedgerEntry
  alias FluxVale.Billing.Operations.PostEntry
  alias FluxVale.Billing.Operations.ResolveWallet
  alias FluxVale.Billing.Wallet

  @reason_default :purchase

  @spec call(Wallet.t() | Organization.t(), pos_integer(), keyword()) ::
          {:ok, LedgerEntry.t()} | {:error, term()}
  # defguard is a compile-time macro — the line never runs (cover artifact)
  # coveralls-ignore-next-line
  defguard is_positive(amount) when is_integer(amount) and amount > 0

  def call(target, amount_cents, opts \\ []) when is_positive(amount_cents) do
    with {:ok, wallet} <- ResolveWallet.call(target) do
      # The wallets:<wallet_id> broadcast rides Ash's native emission
      # (#996 review round): no transaction is open on this bare path, so
      # the create's notification emits immediately inside PostEntry.
      # Wrapper-level notify calls were wrong — inside an outer
      # transaction (the goodwill grant's action) Ash.Notifier.notify
      # refuses the send and DROPS it.
      PostEntry.call(
        wallet,
        :credit,
        amount_cents,
        Keyword.get(opts, :reason, @reason_default),
        opts
      )
    end
  end
end
