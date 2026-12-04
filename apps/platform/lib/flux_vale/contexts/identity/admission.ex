defmodule FluxVale.Identity.Admission do
  @moduledoc """
  One admission predicate for both sign-in doors (#982): the email-code
  arm (`VerifyAuthCode`) and the Google arm (`SignInWithGoogle`) ask the
  same question before JIT-provisioning a genuinely new address, so the
  rule lives here once instead of as private twins in each operation.

  The `:open_sign_up` flag is the open lever, fail-closed: a missing
  flag row means invitation-only — the behavior every environment
  ships with by default.
  """

  alias FluxVale.Ops.FeatureFlags

  # Retires the operation twins (VerifyAuthCode's and SignInWithGoogle's
  # private @team_domain + team_address?/1 — their "edit both, once"
  # comment pointed here): the company's own domain creates freely, no
  # invitation and nothing to manage.
  @team_domain "fluxvale.com"

  @doc """
  Case-insensitive exact-suffix match — a subdomain or a lookalike
  suffix is not the team.
  """
  @spec team_address?(String.t() | Ash.CiString.t()) :: boolean()
  def team_address?(address) do
    downcased =
      address
      |> to_string()
      |> String.downcase()

    String.ends_with?(downcased, "@" <> @team_domain)
  end

  @doc """
  May a genuinely new address provision an account right now? A team
  address always may; any other address rides the `:open_sign_up` flag.
  Plain flag read, no rescue — the calling operations read the same
  database around it, so a read blip behaves like every other read
  there.
  """
  @spec provisioning_open?(String.t() | Ash.CiString.t()) :: boolean()
  def provisioning_open?(email) do
    team_address?(email) or FeatureFlags.enabled?(:open_sign_up)
  end
end
