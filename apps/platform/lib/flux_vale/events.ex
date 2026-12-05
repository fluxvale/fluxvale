defmodule FluxVale.Events do
  @moduledoc """
  The PubSub topic grammar for live change events (#996): one owner
  so the resource DSL's topic strings and the LiveViews'
  subscriptions cannot fork. Every payload is an
  Ash.Notifier.Notification and stays a hint — no subscriber renders
  from it; every subscriber re-reads under its own actor (the
  tenant boundary).

  Grammar: `instances:<id>` is the per-row topic (status writers,
  backup runs — unchanged, #74/#222); `instances:org:<org_id>` is
  the org's collection topic (instance creates — the one change a
  list cannot see); `wallets:<wallet_id>` is the wallet's own topic
  (every ledger posting — the balance is the live sum over those
  rows, so a posting IS the wallet-changed event, #996);
  `access_gateways:<org_id>` and `storage_requests:queue` predate
  this module and stay raw.
  """

  @spec instance_topic(String.t()) :: String.t()
  def instance_topic(id), do: "instances:#{id}"

  @spec instance_org_topic(String.t()) :: String.t()
  def instance_org_topic(org_id), do: "instances:org:#{org_id}"

  @spec wallet_topic(String.t()) :: String.t()
  def wallet_topic(wallet_id), do: "wallets:#{wallet_id}"
end
