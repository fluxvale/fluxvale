defmodule FluxVale.Identity.AdmissionTest do
  @moduledoc """
  The shared admission predicate's contract (#982), pinned directly:
  the team-domain match and the flag lever, both flag states. The
  operations' suites drive the same arms through both doors.
  """

  use FluxVale.DataCase, async: true

  alias FluxVale.Identity.Admission
  alias FluxVale.Ops.FeatureFlags
  alias FluxVale.TestSupport.AccountsFixtures

  describe "team_address?/1" do
    test "the exact suffix matches, case-insensitively" do
      assert Admission.team_address?("someone@fluxvale.com")
      assert Admission.team_address?("SOMEONE@FLUXVALE.COM")

      # the operations hand CiStrings around (the CiString identity)
      address = Ash.CiString.new("someone@fluxvale.com")
      assert Admission.team_address?(address)
    end

    test "lookalikes never inherit it" do
      refute Admission.team_address?("someone@mail.fluxvale.com")
      refute Admission.team_address?("someone@notfluxvale.com")
      refute Admission.team_address?("someone@fluxvale.com.evil.example")
      refute Admission.team_address?("someone@partner.example")
    end
  end

  describe "provisioning_open?/1" do
    test "a team address is admitted with no flag row" do
      assert Admission.provisioning_open?("someone@fluxvale.com")
    end

    test "a non-team address rides the flag — missing row is invitation-only" do
      refute Admission.provisioning_open?("someone@partner.example")
    end

    # The honest mutation path — the row rides the admin-gated enable
    # action (the sandbox rolls it back, so no other test sees it)
    test "the flag on admits a non-team address" do
      :ok = FeatureFlags.enable(:open_sign_up, actor: AccountsFixtures.platform_admin!())

      assert Admission.provisioning_open?("someone@partner.example")
    end
  end
end
