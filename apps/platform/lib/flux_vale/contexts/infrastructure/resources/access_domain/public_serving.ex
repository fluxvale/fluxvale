defmodule FluxVale.Infrastructure.AccessDomain.PublicServing do
  @moduledoc """
  Whether the domain currently serves on the public internet: the row is
  a `:custom` row in a routable state (`:verified`/`:needs_attention`)
  and at least one of its hostnames belongs to a `:public` instance —
  the domain-level mirror of the public arm's liveness rule
  (`InstanceEnvDerived.public_live_row?/2`). No pairing, no gateway, no
  claim: a public instance's custom address serves with no gateway at
  all (ADR-0040 Amendment 8).
  """

  use Ash.Resource.Calculation

  @impl Ash.Resource.Calculation
  def load(_query, _opts, _context) do
    # Calculations load strictly (the strict_loads? default): a bare
    # `[instance_hostnames: :instance]` would leave the instance's
    # attributes unloaded, and the arm below reads `exposure` — so
    # name it.
    [instance_hostnames: [instance: [:exposure]]]
  end

  @impl Ash.Resource.Calculation
  def calculate(records, _opts, _context) do
    Enum.map(records, fn domain ->
      routable?(domain) and public_instance_serving?(domain)
    end)
  end

  defp routable?(domain) do
    domain.kind == :custom and domain.state in [:verified, :needs_attention]
  end

  defp public_instance_serving?(domain) do
    Enum.any?(domain.instance_hostnames, &(&1.instance.exposure == :public))
  end
end
