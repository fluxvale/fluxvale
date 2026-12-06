defmodule FluxVale.Billing.LedgerEntryPubSubTest do
  @moduledoc false

  # The #996 slice 4 broadcast contract: every committed posting lands on
  # the wallet's own topic (`wallets:<wallet_id>`) — the balance is the
  # live sum over these rows, so a posting IS the wallet-changed event.
  # The emission is Ash's native one (review round): emitted immediately
  # when no Ash transaction is open (the bare webhook credits), queued
  # and flushed at the outermost Ash-started commit when one is (the
  # settle/reverse/goodwill action transactions wrapping their nested
  # postings). Both arms pinned, plus the replay non-emission and the
  # topic scoping.

  use FluxVale.DataCase, async: true

  alias FluxVale.Billing
  alias FluxVale.Billing.LedgerEntry
  alias FluxVale.TestSupport.BillingFixtures

  setup do
    {_org, wallet} = BillingFixtures.funded_wallet!(balance_cents: 0)
    %{wallet: wallet}
  end

  # The subscription is a LITERAL string on purpose: the pinned literal is
  # what proves the DSL output and FluxVale.Events' builders agree (the
  # family's stance, instance_pub_sub_test's shape).
  test "grant_credits publishes the created entry on the wallet's topic", %{wallet: wallet} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "wallets:#{wallet.id}")

    {:ok, entry} = Billing.grant_credits(wallet, 5_000, authorize?: false)

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :create}}
    assert notified.id == entry.id
    assert notified.wallet_id == wallet.id

    # Exactly one broadcast per posting — the double-emission guard.
    refute_received %Ash.Notifier.Notification{}
  end

  # The nested path (the production shape — the settle/reverse/goodwill
  # action transactions wrap their postings): inside an ASH-started
  # transaction the create's notification queues in the process dict and
  # flushes at the OUTERMOST commit, so it arrives only after the block
  # returns. The wrapper's own Ecto lock transaction is emission-
  # invisible; a bare caller-managed Ecto transaction with no Ash
  # transaction anywhere is a test-only shape where Ash refuses the
  # in-transaction send (nothing is delivered there).
  test "a debit inside an Ash transaction publishes at that transaction's commit", %{
    wallet: wallet
  } do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "wallets:#{wallet.id}")

    assert {:ok, {:ok, entry}} =
             Ash.transaction([LedgerEntry, Billing.Wallet], fn ->
               Billing.debit_wallet(wallet, 10_000, authorize?: false)
             end)

    # Post-commit by construction: the flush runs after the block
    # returns, and this process's fresh read already sees the debit (the
    # 1¢ debit landed against the zero wallet).
    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :create}}
    assert notified.id == entry.id
    assert notified.wallet_id == wallet.id

    assert {:ok, -1} = Billing.balance(wallet, authorize?: false)

    # Exactly one broadcast per posting — the double-emission guard.
    refute_received %Ash.Notifier.Notification{}
  end

  # The real nested path once: the admin :reverse manual action's own
  # transaction wraps the compensating posting (the settle's action
  # transaction's class), and the notification flushes at that action's
  # commit. authorize?: false — the pin is the action-transaction queue
  # flush, not the policy (the policy suite lives in
  # ledger_entry_test.exs; driving with an admin actor would add another
  # concurrent creator of the shared admin row).
  test "the admin :reverse action publishes its posting post-action", %{wallet: wallet} do
    {:ok, original} = Billing.credit_wallet(wallet, 2_500)

    # Subscribe AFTER the original posts: only the reversal's
    # notification can land in this mailbox.
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "wallets:#{wallet.id}")

    assert {:ok, reversal} = LedgerEntry.reverse(original.id, authorize?: false)

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :create}}
    assert notified.id == reversal.id
    assert notified.reverses_id == original.id
    assert notified.wallet_id == wallet.id

    # Exactly one broadcast for the action's posting.
    refute_received %Ash.Notifier.Notification{}
  end

  # The idempotent-replay non-emission: a retried webhook replays to the
  # same entry — no create, no broadcast, or open pages would count a
  # posting that never happened twice.
  test "an idempotent replay publishes nothing", %{wallet: wallet} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "wallets:#{wallet.id}")

    {:ok, first} = Billing.credit_wallet(wallet, 100, idempotency_key: "polar_pay_1")
    assert_received %Ash.Notifier.Notification{action: %{name: :create}}

    {:ok, replay} = Billing.credit_wallet(wallet, 100, idempotency_key: "polar_pay_1")

    assert replay.id == first.id
    refute_received %Ash.Notifier.Notification{}
  end

  # The topic-scoping proof: delivery is wallet-scoped by topic, and
  # local PubSub delivery is synchronous to the mailbox, so absence after
  # the foreign wallet's posting is a deterministic no-sleep refute.
  test "a posting on another wallet does not reach this wallet's topic" do
    {_org, wallet} = BillingFixtures.funded_wallet!(balance_cents: 0)
    {_other_org, other} = BillingFixtures.funded_wallet!(balance_cents: 0)

    Phoenix.PubSub.subscribe(FluxVale.PubSub, "wallets:#{wallet.id}")

    {:ok, _entry} = Billing.grant_credits(other, 5_000, authorize?: false)

    refute_received %Ash.Notifier.Notification{}
  end
end
