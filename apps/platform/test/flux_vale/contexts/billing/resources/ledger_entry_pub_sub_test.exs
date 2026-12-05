defmodule FluxVale.Billing.LedgerEntryPubSubTest do
  @moduledoc false

  # The #996 slice 4 broadcast contract: every committed posting lands on
  # the wallet's own topic (`wallets:<wallet_id>`) — the balance is the
  # live sum over these rows, so a posting IS the wallet-changed event.
  # Both transaction arms pinned: the bare wrapper (Ash's own transaction
  # commits inside PostEntry; the wrapper emits right after) and the
  # caller-managed transaction (DebitWallet emits after ITS commit). Plus
  # the replay non-emission and the topic scoping.

  use FluxVale.DataCase, async: true

  alias FluxVale.Billing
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

  # The in-transaction arm: DebitWallet owns the Repo.transaction (the
  # settle's serialization lock) and emits only after it returns — the
  # notification is post-commit by construction if THIS process's fresh
  # balance read already sees the debit (the subscriber's re-read
  # correctness; local PubSub delivery is synchronous to the mailbox, so
  # the notification cannot precede the emission in the same process).
  test "debit_wallet publishes after its own transaction commits", %{wallet: wallet} do
    Phoenix.PubSub.subscribe(FluxVale.PubSub, "wallets:#{wallet.id}")

    {:ok, entry} = Billing.debit_wallet(wallet, 10_000, authorize?: false)

    assert_received %Ash.Notifier.Notification{data: notified, action: %{name: :create}}
    assert notified.id == entry.id
    assert notified.wallet_id == wallet.id

    # The re-read sees the committed posting: the balance is the live sum
    # over the ledger, and the 1¢ debit landed against the zero wallet.
    assert {:ok, -1} = Billing.balance(wallet, authorize?: false)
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
