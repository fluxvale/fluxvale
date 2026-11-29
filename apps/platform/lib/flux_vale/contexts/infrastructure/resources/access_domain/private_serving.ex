defmodule FluxVale.Infrastructure.AccessDomain.PrivateServing do
  @moduledoc """
  Whether the domain currently serves on the private plane: the same row
  gate as `PublicServing` (a `:custom` row in a routable state) plus at
  least one hostname whose instance is `:private` AND carries a live
  `AccessRoute` pairing — the attached half of
  `InstanceEnvDerived.live_custom_row?/3` lifted to the domain. The
  gateway CLAIM deliberately stays out: the custom_domain tool reads it
  from the gateway row it already fetches; this field answers only the
  instance/hostname/attachment joins.
  """

  use Ash.Resource.Calculation

  alias FluxVale.Infrastructure.AccessRoute

  require Ash.Query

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
    ids =
      records
      |> Enum.filter(&routable?/1)
      |> Enum.flat_map(&private_instance_ids/1)
      |> Enum.uniq()

    attached = attached_ids(ids)

    Enum.map(records, fn domain ->
      routable?(domain) and private_instance_serving?(domain, attached)
    end)
  end

  # ONE pairing read per batch. The system seam (`authorize?: false`):
  # the outer domain read already proved the caller's org membership,
  # and a route row only ever pairs the instance's own org's gateway —
  # the `platform_domain_live?/3` stance in InstanceEnvDerived.
  defp attached_ids([]), do: %{}

  defp attached_ids(ids) do
    query = Ash.Query.filter(AccessRoute, instance_id in ^ids)

    case Ash.read(query, authorize?: false) do
      {:ok, routes} ->
        Map.new(routes, &{&1.instance_id, true})

      # coveralls-ignore-start - defensive: the DB-outage class ExUnit
      # cannot stage (DBConnection reconnects by design). Fail closed —
      # no pairing, no serving (the module family's stance).
      {:error, _read_failed} ->
        %{}
        # coveralls-ignore-stop
    end
  end

  defp routable?(domain) do
    domain.kind == :custom and domain.state in [:verified, :needs_attention]
  end

  defp private_instance_serving?(domain, attached) do
    domain
    |> private_instance_ids()
    |> Enum.any?(&Map.has_key?(attached, &1))
  end

  defp private_instance_ids(domain) do
    for hostname <- domain.instance_hostnames,
        instance = hostname.instance,
        instance.exposure == :private do
      instance.id
    end
  end
end
