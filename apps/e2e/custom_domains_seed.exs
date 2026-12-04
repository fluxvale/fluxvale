# Dev-only capture setup for #997 slice 1 (the read-only Custom domains
# card). One user with a verified email and four team orgs — domains are
# org-scoped (`list_for_org`), so each state needs its own org to be
# captured alone: pending, verified, failed, needs_attention, each with
# one instance. The verified org's instance also carries a custom
# hostname, so its page doubles as the public host-record capture.
# Prints the session token and the per-state instance ids.
#
# Run from apps/platform: mix run ../e2e/custom_domains_seed.exs

alias FluxVale.Accounts
alias FluxVale.Billing
alias FluxVale.Catalog.App
alias FluxVale.Catalog.AppVersion
alias FluxVale.Catalog.Category
alias FluxVale.Identity.User
alias FluxVale.Identity.UserEmail
alias FluxVale.Infrastructure.AccessDomain
alias FluxVale.Infrastructure.Instance
alias FluxVale.Infrastructure.InstanceHostname
alias FluxVale.Pricing.Size

require Ash.Query

# Random, not unique_integer: separate `mix run` processes restart the
# counter, and the dev DB keeps rows across runs — the emails, the
# domains, and the slugs must stay collision-free on their own.
suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

address = "capture-domains-#{suffix}@fluxvale.test"
user = User.create!(address, %{}, authorize?: false)

existing =
  UserEmail
  |> Ash.Query.filter(address == ^address)
  |> Ash.read!(authorize?: false)

row =
  case existing do
    [row | _] ->
      row

    [] ->
      {:ok, added} = UserEmail.add(address, %{user: user}, authorize?: false)
      added
  end

{:ok, verified_email} = UserEmail.mark_verified(row, authorize?: false)
{:ok, _primary} = UserEmail.set_primary(verified_email, actor: user)

# The first-run flow's stamp: without it the post-sign-in "/" redirect
# walks the capture run into /onboarding instead of the instance page.
Ash.update!(user, %{}, action: :finish_onboarding, authorize?: false)

# The catalog chain every instance deploys from (the fixtures' shape —
# one shared chain, dev screenshot data, authorize?: false).
category =
  Category.create!(%{name: "Domains #{suffix}", slug: "domains-#{suffix}"},
    authorize?: false
  )

app =
  App.create!(
    %{
      name: "Domains App #{suffix}",
      slug: "domains-#{suffix}",
      tagline: "capture app",
      description: "capture app",
      file_access: false,
      category_id: category.id
    },
    authorize?: false
  )

size =
  Size.create!(
    %{
      slug: "capture-domains-#{suffix}",
      cpu_cores: Decimal.new("0.5"),
      memory_mb: 256,
      monthly_cents: 100
    },
    authorize?: false
  )

version =
  AppVersion.create!(
    %{
      version: "1.0.0",
      image: "registry.example.com/domains:1.0.0",
      port: 3000,
      default_cpu_cores: Decimal.new("0.5"),
      default_memory_mb: 256,
      default_storage_gb: 10,
      app_id: app.id,
      recommended_size_id: size.id,
      published_at: DateTime.utc_now()
    },
    authorize?: false
  )

# One org per state — the card lists the org's domains, so states must
# not share an org or every capture would show all four rows. Each org
# gets a wallet with credits: the funded gate is on Instance create.
stage_org = fn name, slug ->
  {:ok, org} =
    Accounts.create_organization(user, %{
      name: name,
      slug: "#{slug}-#{suffix}"
    })

  {:ok, wallet} = Billing.ensure_wallet(org)
  {:ok, _grant} = Billing.grant_credits(wallet, 10_000, reason: :adjustment)
  org
end

# Ash.Seed.seed!, not register: the register action's Certificate mint
# needs an in-cluster kubeconfig no dev run has (the tests stub the
# cluster, `mix run` cannot) — the paid_gate_seed.exs exception. The
# dns_records calculation derives from the name at read time, so the
# seeded rows read exactly like registered ones. The promoted states
# carry the cert ref the verify pass records (the only shape it makes).
stage_domain = fn org, name, state ->
  attrs = %{
    organization_id: org.id,
    domain: name,
    kind: :custom,
    state: state
  }

  attrs =
    if state in [:verified, :needs_attention] do
      Map.put(attrs, :cert_secret_ref, "cert-secret-#{suffix}-#{name}")
    else
      attrs
    end

  Ash.Seed.seed!(AccessDomain, attrs)
end

stage_instance = fn org ->
  Instance.create!(
    %{
      name: "Domains #{org.name}",
      app_version_id: version.id,
      organization_id: org.id
    },
    actor: user
  )
end

orgs = %{
  pending: stage_org.("Domain Pending", "dpend"),
  verified: stage_org.("Domain Verified", "dver"),
  failed: stage_org.("Domain Failed", "dfail"),
  renewing: stage_org.("Domain Renewing", "drenew")
}

instances =
  orgs
  |> Enum.map(fn {key, org} -> {key, stage_instance.(org)} end)
  |> Map.new()

domain_name = fn prefix -> "#{prefix}-#{suffix}.test" end

stage_domain.(orgs.pending, domain_name.("docs"), :pending)
stage_domain.(orgs.verified, domain_name.("apps"), :verified)
stage_domain.(orgs.failed, domain_name.("blog"), :failed)
stage_domain.(orgs.renewing, domain_name.("git"), :needs_attention)

# The verified org's instance also carries a custom address, so its
# public page shows the host-record line (the record-only system mint —
# no edge apply without a deployed instance).
verified_domain =
  AccessDomain
  |> Ash.Query.filter(organization_id == ^orgs.verified.id and kind == :custom)
  |> Ash.read_one!(authorize?: false)

InstanceHostname.mint!(
  %{
    instance_id: instances.verified.id,
    access_domain_id: verified_domain.id,
    label: "git"
  },
  authorize?: false
)

{:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

IO.puts("FV_TOKEN=#{token}")
IO.puts("FV_INSTANCE_PENDING=#{instances.pending.id}")
IO.puts("FV_INSTANCE_VERIFIED=#{instances.verified.id}")
IO.puts("FV_INSTANCE_FAILED=#{instances.failed.id}")
IO.puts("FV_INSTANCE_RENEWING=#{instances.renewing.id}")
IO.puts("FV_BASE_URL=http://localhost:4000/instances")
