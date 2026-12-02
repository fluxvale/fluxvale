defmodule FluxVale.Seeds.CatalogSeedTest do
  @moduledoc """
  The catalog seed flow (`FluxVale.Seeds.seed_catalog!/1`) against a
  sandboxed DB — the real helpers, not a fixture copy, so drift between
  loader and resources fails here.

  `seed_catalog!/0` (the seeds.exs call) is covered against the shipped
  Forgejo entry (#71); the fixture-driven describes below cover the
  machinery's general shape (update-convergence branches, drift repair)
  beyond what one shipped entry exercises.

  Idempotency assertions query by slug/version, not row counts, so they
  stay valid as the catalog grows.
  """

  # Sync: a seed writes shared rows, so it must not overlap another test.

  use FluxVale.DataCase, async: false

  alias FluxVale.Catalog.App
  alias FluxVale.Catalog.AppVersion
  alias FluxVale.Catalog.Category
  alias FluxVale.Catalog.Types.BackingService
  alias FluxVale.Catalog.Types.EnvVarSpec
  alias FluxVale.Catalog.Types.FirstRunContract
  alias FluxVale.Catalog.Types.OidcWiring
  alias FluxVale.Pricing.Size
  alias FluxVale.Seeds
  alias FluxVale.Seeds.CatalogData

  @fixture Path.join([__DIR__, "../../support/fixtures/catalog_data_with_env_vars.yaml"])

  defp seed_fixture! do
    # The fixture version names `fixture-size` (0.5 CPU / 256 MB — the
    # compute the pin requires, #558) — the seed runner resolves the
    # slug against a seeded row. Get-or-create: some tests re-seed.
    case Size.get_by_slug("fixture-size", authorize?: false) do
      {:ok, _size} ->
        :ok

      {:error, _not_found} ->
        Size.create!(
          %{
            slug: "fixture-size",
            cpu_cores: Decimal.new("0.5"),
            memory_mb: 256,
            monthly_cents: 100
          },
          authorize?: false
        )
    end

    entries = CatalogData.entries(@fixture)
    Seeds.seed_catalog!(entries)
  end

  describe "seed_catalog!/0 (shipped data)" do
    test "seeds the shipped Forgejo entry cleanly (#71)" do
      # Versions reference their priced size (#125) — pricing first.
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("developer-tools", authorize?: false)
      assert category.name == "Developer Tools"

      app = App.get_by_slug!("forgejo", authorize?: false)
      assert app.category_id == category.id
      assert app.tagline == "Git forge with issues, pull requests, and Actions CI"
      # #190: file access is deliberate per app — Forgejo ships without
      assert app.file_access == false

      version =
        "forgejo"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "16.0.5"
      assert version.image == "codeberg.org/forgejo/forgejo:16.0.5"
      assert version.port == 3000
      assert version.healthcheck_path == "/api/healthz"
      assert version.default_storage_gb == 10
      assert version.default_env_vars["FORGEJO__server__DISABLE_SSH"] == "true"
      assert version.recommended_size.slug == "small"
    end

    test "seeds the Forgejo first-run contract (#181, #961, ADR-0034)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      contract = version_for!("forgejo").first_run

      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      # INSTALL_LOCK stays in the contract (its one home). Forgejo
      # 16.0.5 has no site-administration registration switch, so
      # nothing is forbidden anymore: the sign-up key is the owner's
      # deploy-time setting now, with NO default — first boot rides
      # the upstream open default.
      assert contract.env == %{"FORGEJO__security__INSTALL_LOCK" => "true"}
      assert contract.forbidden_env == []
      assert contract.guidance =~ "first account"

      version = version_for!("forgejo")
      assert version.default_env_vars["FORGEJO__security__INSTALL_LOCK"] == nil

      toggle = version.configurable_env_vars["FORGEJO__service__DISABLE_REGISTRATION"]
      assert %EnvVarSpec{} = toggle
      assert toggle.type == :boolean
      # No default: nothing ships at create, sign-up stays open until
      # the owner turns the toggle on.
      assert toggle.default == nil
    end

    test "shipped env-var schema passes the typed cast (issue exit criterion)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      version = version_for!("forgejo")

      # The sign-up toggle IS the deploy-time surface now (#961) — the
      # contract locks nothing (asserted above).
      assert Map.has_key?(version.configurable_env_vars, "FORGEJO__service__DISABLE_REGISTRATION")

      passwd = version.configurable_env_vars["FORGEJO__mailer__PASSWD"]
      assert passwd.type == :string
      assert passwd.secret == true

      smtp_port = version.configurable_env_vars["FORGEJO__mailer__SMTP_PORT"]
      assert smtp_port.type == :integer
      assert smtp_port.default == 587
    end

    test "seeds the shipped Kavita entry and its first-run contract (#189)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("media", authorize?: false)
      assert category.name == "Media & Entertainment"

      app = App.get_by_slug!("kavita", authorize?: false)
      assert app.category_id == category.id
      assert app.source_url == "https://github.com/Kareadita/Kavita"
      # #190: Kavita ships with file access on
      assert app.file_access == true

      # #679: the layout caveat rides the seeded caveats. The count is
      # a deliberate tripwire: a new caveat must be a decision, and the
      # file's hard cap is 6.
      assert length(app.caveats) == 4
      assert Enum.any?(app.caveats, &String.contains?(&1, "subfolders of the library folder"))

      version = version_for!("kavita")
      assert version.version == "0.9.1"
      assert version.image == "ghcr.io/kareadita/kavita:0.9.1"
      assert version.port == 5000
      assert version.healthcheck_path == "/api/health"
      # The mount path is catalog data (#189): Kavita's state survives a
      # pod restart only when the PVC lands under its working dir.
      assert version.storage_mount_path == "/kavita/config"
      assert version.default_storage_gb == 10

      contract = version.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      # Kavita has no env-shaped config surface — nothing to pin, nothing
      # to lock; the contract carries only the posture + guidance.
      assert contract.env == %{}
      assert contract.forbidden_env == []
      assert contract.guidance =~ "first account becomes the admin"
    end

    test "seeds the shipped Vaultwarden entry cleanly (#492)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("security", authorize?: false)
      assert category.name == "Security"

      app = App.get_by_slug!("vaultwarden", authorize?: false)
      assert app.category_id == category.id
      assert app.tagline == "Bitwarden-compatible password server for your own vault"
      assert app.file_access == false

      version =
        "vaultwarden"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "1.37.5"
      assert version.image == "docker.io/vaultwarden/server:1.37.5"
      assert version.port == 80
      assert version.healthcheck_path == "/alive"
      # State on the volume root — the loader default carries.
      assert version.storage_mount_path == "/data"
      assert version.instance_url_env == "DOMAIN"
      # #511: the OIDC callback path lands in the DB row, pinned from
      # upstream's SSO wiki.
      assert version.oidc_callback_path == "/identity/connect/oidc-signin"
      assert version.default_env_vars == %{}
      assert version.first_run == nil
      # The compute class: micro (0.25 / 512, $2.59 at B′) plus the
      # version's own 5 GB storage default ($0.24 per-GB) — the
      # version compute defaults must equal the size's compute (#558)
      # (ValidateSizeMatchesAllocation enforces it at write time; this
      # asserts the shipped pairing).
      assert version.recommended_size.slug == "micro"

      # #492 gate, from DB rows: the admin panel stays disabled — no
      # ADMIN_TOKEN in any shipped layer, any casing (downcase-compared).
      layer_keys =
        Map.keys(version.default_env_vars) ++
          Map.keys(version.configurable_env_vars)

      refute Enum.any?(layer_keys, &admin_token_key?/1)

      # The single deploy-time setting casts through the typed schema.
      whitelist = version.configurable_env_vars["SIGNUPS_DOMAINS_WHITELIST"]
      assert %EnvVarSpec{} = whitelist
      assert whitelist.type == :string
      assert whitelist.secret != true

      # #511: the SSO wiring casts through the typed schema — the
      # toggle defaults off, the client secret rides as a secret.
      enabled = version.configurable_env_vars["SSO_ENABLED"]
      assert %EnvVarSpec{} = enabled
      assert enabled.type == :boolean
      assert enabled.default == false

      secret = version.configurable_env_vars["SSO_CLIENT_SECRET"]
      assert %EnvVarSpec{} = secret
      assert secret.type == :string
      assert secret.secret == true

      # #597: the wiring recipe lands typed on the row — presence =
      # this version offers automatic Pocket ID wiring, names ⊆ the
      # SSO_* inputs above (ValidateOidcWiringEnv enforced it).
      assert %OidcWiring{} = version.oidc_wiring
      assert version.oidc_wiring.kind == :env
      assert version.oidc_wiring.issuer_env == "SSO_AUTHORITY"
      assert version.oidc_wiring.client_id_env == "SSO_CLIENT_ID"
      assert version.oidc_wiring.client_secret_env == "SSO_CLIENT_SECRET"
      assert version.oidc_wiring.enabled_env == "SSO_ENABLED"
      assert version.oidc_wiring.pkce == true
    end

    test "seeds the shipped Pocket ID entry and its first-run contract (#492)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("identity", authorize?: false)
      assert category.name == "Identity"

      app = App.get_by_slug!("pocket-id", authorize?: false)
      assert app.category_id == category.id
      assert app.source_url == "https://github.com/pocket-id/pocket-id"

      version =
        "pocket-id"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "2.19.2"
      assert version.image == "ghcr.io/pocket-id/pocket-id:v2.19.2"
      assert version.port == 1411
      assert version.healthcheck_path == "/healthz"
      # All Pocket ID state lives under /app/data (the upstream compose
      # volume); the entrypoint chowns it before dropping to PUID 1000.
      assert version.storage_mount_path == "/app/data"
      assert version.instance_url_env == "APP_URL"
      assert version.default_env_vars == %{"TRUST_PROXY" => "true"}
      # The featherweight compute, kept equal to `micro` by
      # ValidateSizeMatchesAllocation (the seed would refuse a drift).
      assert Decimal.equal?(version.default_cpu_cores, Decimal.new("0.25"))
      assert version.default_memory_mb == 512
      assert version.default_storage_gb == 5
      assert version.recommended_size.slug == "micro"

      # The typed cast round-trips the one deploy-time input: a required
      # secret the owner generates (upstream's only hard boot gate).
      key = version.configurable_env_vars["ENCRYPTION_KEY"]
      assert %EnvVarSpec{} = key
      assert key.required == true
      assert key.secret == true
      assert key.type == :string
      assert is_nil(key.default)

      contract = version.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      # Nothing to pin and nothing to lock: sign-ups default to disabled
      # in the admin UI, and /setup needs no env lever.
      assert contract.env == %{}
      assert contract.forbidden_env == []
      assert contract.guidance =~ "first account is the admin"
    end

    test "seeds the shipped ActualBudget entry and its first-run contract (#492)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("finance", authorize?: false)
      assert category.name == "Finance"

      app = App.get_by_slug!("actualbudget", authorize?: false)
      assert app.category_id == category.id
      assert app.tagline == "Envelope budgeting shared by the whole household"
      assert app.file_access == false

      version =
        "actualbudget"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "26.11.0"
      assert version.image == "ghcr.io/actualbudget/actual-server:26.11.0"
      assert version.port == 5006
      assert version.healthcheck_path == "/health"
      assert version.storage_mount_path == "/data"
      assert version.default_storage_gb == 10
      # #511: the deploy op fills the server hostname (the OpenID
      # redirect target) and the callback path lands in the row.
      assert version.instance_url_env == "ACTUAL_OPENID_SERVER_HOSTNAME"
      assert version.oidc_callback_path == "/openid/callback"
      # The priced unit, pinned by slug like the sibling entries
      # (ValidateSizeMatchesAllocation enforces the pairing at write
      # time; this asserts the shipped one).
      assert version.recommended_size.slug == "small"

      # #511: the OpenID wiring casts through the typed schema — the
      # client secret rides as a secret.
      secret = version.configurable_env_vars["ACTUAL_OPENID_CLIENT_SECRET"]
      assert %EnvVarSpec{} = secret
      assert secret.type == :string
      assert secret.secret == true

      contract = version.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_open_sets_password
      # Nothing to pin; the lock is for the user-env injection path
      # (#482): the two upstream keys whose presence triggers the
      # boot-time OIDC self-claim bootstrap (ADR-0034 Am. 1).
      assert contract.env == %{}

      assert contract.forbidden_env == [
               "ACTUAL_OPENID_DISCOVERY_URL",
               "ACTUAL_OPENID_AUTHORIZATION_ENDPOINT"
             ]

      assert contract.guidance =~ "set the server password"
    end

    test "seeds the shipped Memos entry and its first-run contract (#492)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("productivity", authorize?: false)
      assert category.name == "Productivity"

      app = App.get_by_slug!("memos", authorize?: false)
      assert app.category_id == category.id
      assert app.source_url == "https://github.com/usememos/memos"
      # A note stream ingests nothing from outside; the toggle ships off.
      assert app.file_access == false

      version =
        "memos"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "26.11.0"
      # The canonical upstream image (its own release workflow pushes
      # the same tags to Docker Hub and GHCR), not a mirror.
      assert version.image == "ghcr.io/usememos/memos:26.11.0"
      assert version.port == 5230
      # Upstream's ready endpoint (returns 200 "Service ready.").
      assert version.healthcheck_path == "/healthz"
      # The image's own VOLUME and working directory — the SQLite DB
      # only survives a pod restart when the PVC lands exactly there.
      assert version.storage_mount_path == "/var/opt/memos"
      # The featherweight compute, kept equal to `micro` by
      # ValidateSizeMatchesAllocation (the seed would refuse a drift).
      assert Decimal.equal?(version.default_cpu_cores, Decimal.new("0.25"))
      assert version.default_memory_mb == 512
      assert version.default_storage_gb == 5
      assert version.recommended_size.slug == "micro"

      # SQLite is the upstream driver default; no env ships at boot.
      assert version.default_env_vars == %{}
      assert version.configurable_env_vars == %{}

      contract = version.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      # Nothing to pin and nothing to lock: the first account becomes
      # the host, and closing sign-up afterwards is a stored instance
      # setting with no env override (upstream's tests pin registration
      # open as the default).
      assert contract.env == %{}
      assert contract.forbidden_env == []
      assert contract.guidance =~ "first account becomes the host"
    end

    test "seeds the shipped Vikunja entry and its no-contract posture (#610)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      app = App.get_by_slug!("vikunja", authorize?: false)
      assert app.category_id == Category.get_by_slug!("productivity", authorize?: false).id
      assert app.source_url == "https://github.com/go-vikunja/vikunja"
      # Attachments ride the app's own API — no file-access sidecar.
      assert app.file_access == false

      version =
        "vikunja"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "2.8.0"
      # The canonical upstream image (its own release pipeline pushes
      # GHCR), not a mirror.
      assert version.image == "ghcr.io/go-vikunja/vikunja:2.8.0"
      assert version.port == 3456
      # `GET /health` answers 200 "OK" unauthenticated (verified from
      # the running 2.8.0 image).
      assert version.healthcheck_path == "/health"
      # Single-volume shape: the image presets /db/vikunja.db, so the
      # PVC lands at /db with attachments redirected under it.
      assert version.storage_mount_path == "/db"

      assert version.default_env_vars == %{
               "VIKUNJA_FILES_BASEPATH" => "/db/files",
               "VIKUNJA_SERVICE_PUBLICURL" => "http://localhost:3456/"
             }

      # CORS requires service.publicurl (the ROOT_URL pattern).
      assert version.instance_url_env == "VIKUNJA_SERVICE_PUBLICURL"
      assert version.oidc_callback_path == "/auth/openid/pocketid"
      # The compute class kept equal to `micro` by
      # ValidateSizeMatchesAllocation (the seed would refuse a drift).
      assert Decimal.equal?(version.default_cpu_cores, Decimal.new("0.25"))
      assert version.default_memory_mb == 512
      assert version.default_storage_gb == 5
      assert version.recommended_size.slug == "micro"

      # #610: NO first-run contract — the first registrant is not the
      # admin and every admin-grant path is Pro-gated (verified from
      # the running image: JWT is_admin false), so none of the three
      # known patterns names it. The registration-open posture rides
      # the caveats copy.
      assert version.first_run == nil

      # #610 gate, from DB rows: the registration toggle must not
      # appear in any shipped layer, any casing (downcase-compared) —
      # setting it false bricks a fresh instance with no admin to
      # undo it.
      layer_keys =
        Map.keys(version.default_env_vars) ++
          Map.keys(version.configurable_env_vars)

      refute Enum.any?(
               layer_keys,
               &(String.downcase(&1) == "vikunja_service_enableregistration")
             )

      # The session secret casts through the typed schema (optional,
      # secret-shaped — upstream mints a fresh one per boot when
      # unset, which signs everyone out on every restart).
      secret = version.configurable_env_vars["VIKUNJA_SERVICE_SECRET"]
      assert %EnvVarSpec{} = secret
      assert secret.type == :string
      assert secret.secret == true
      assert secret.required == false

      # #511: the discrete Pocket ID provider envs cast through the
      # typed schema — the toggle defaults off, the display name
      # carries its default, the client secret rides as a secret.
      enabled = version.configurable_env_vars["VIKUNJA_AUTH_OPENID_ENABLED"]
      assert %EnvVarSpec{} = enabled
      assert enabled.type == :boolean
      assert enabled.default == false

      name = version.configurable_env_vars["VIKUNJA_AUTH_OPENID_PROVIDERS_POCKETID_NAME"]
      assert %EnvVarSpec{} = name
      assert name.default == "Pocket ID"

      client_secret =
        version.configurable_env_vars["VIKUNJA_AUTH_OPENID_PROVIDERS_POCKETID_CLIENTSECRET"]

      assert %EnvVarSpec{} = client_secret
      assert client_secret.secret == true

      # #597: the recipe lands typed on the row — presence = this
      # version offers automatic Pocket ID wiring, names ⊆ the inputs
      # above (ValidateOidcWiringEnv enforced it). pkce false, unlike
      # Vaultwarden: the minted Pocket ID client must be created with
      # PKCE off (verified at v2.8.0 — no code_challenge in Vikunja's
      # OpenID client).
      assert %OidcWiring{} = version.oidc_wiring
      assert version.oidc_wiring.kind == :env
      assert version.oidc_wiring.issuer_env == "VIKUNJA_AUTH_OPENID_PROVIDERS_POCKETID_AUTHURL"

      assert version.oidc_wiring.client_id_env ==
               "VIKUNJA_AUTH_OPENID_PROVIDERS_POCKETID_CLIENTID"

      assert version.oidc_wiring.client_secret_env ==
               "VIKUNJA_AUTH_OPENID_PROVIDERS_POCKETID_CLIENTSECRET"

      assert version.oidc_wiring.enabled_env == "VIKUNJA_AUTH_OPENID_ENABLED"
      assert version.oidc_wiring.pkce == false
    end

    test "seeds the shipped Umami entry and its first-run contract (#576; bundled row at #612 S4)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("analytics", authorize?: false)
      assert category.name == "Analytics"

      app = App.get_by_slug!("umami", authorize?: false)
      assert app.category_id == category.id
      assert app.source_url == "https://github.com/umami-software/umami"
      # The state is the owner's PostgreSQL — no file-access sidecar.
      assert app.file_access == false

      versions =
        app
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)

      assert MapSet.new(versions, & &1.version) == MapSet.new(["3.4.1", "3.4.1-bundled"])

      byo = Enum.find(versions, &(&1.version == "3.4.1"))
      bundled = Enum.find(versions, &(&1.version == "3.4.1-bundled"))

      # --- the pinned BYO row, exactly as it shipped at #576 ---
      assert byo.image == "ghcr.io/umami-software/umami:3.4.1"
      assert byo.port == 3000
      # The image's own healthcheck path (unauthenticated 200 ok).
      assert byo.healthcheck_path == "/api/heartbeat"
      # Stateless over an external database: zero storage, so the
      # deployer never mounts a PVC and the mount-path default is moot.
      assert byo.default_storage_gb == 0
      # The compute class kept equal to `micro` by
      # ValidateSizeMatchesAllocation (the seed would refuse a drift).
      assert Decimal.equal?(byo.default_cpu_cores, Decimal.new("0.25"))
      assert byo.default_memory_mb == 512
      assert byo.recommended_size.slug == "micro"
      assert byo.backing_services == []

      # Nothing ships at boot; the owner supplies the database and the
      # secret at deploy time (required inputs, Pocket ID's shape).
      assert byo.default_env_vars == %{}

      database_url = byo.configurable_env_vars["DATABASE_URL"]
      assert %EnvVarSpec{} = database_url
      assert database_url.required == true
      assert database_url.secret == true

      app_secret = byo.configurable_env_vars["APP_SECRET"]
      assert %EnvVarSpec{} = app_secret
      assert app_secret.required == true
      assert app_secret.secret == true

      two_factor = byo.configurable_env_vars["TWO_FACTOR_ENCRYPTION_KEY"]
      assert %EnvVarSpec{} = two_factor
      assert two_factor.required == false
      assert two_factor.secret == true

      contract = byo.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :default_admin_credentials
      # Nothing to pin; the locks keep user env from skipping the boot
      # migration that seeds the default admin (ADR-0034 Am. 2).
      assert contract.env == %{}
      assert contract.forbidden_env == ["SKIP_DB_CHECK", "SKIP_DB_MIGRATION"]
      assert contract.guidance =~ "username admin and password umami"

      # --- the bundled row: the OQ #3 takeover lands on the real
      # seeds (#612 S4) — ValidateBackingServices' every arm accepts
      # it (url_env present, secret, optional, disjoint from the
      # contract's keys and each other, registry major, one service).
      assert bundled.image == "ghcr.io/umami-software/umami:3.4.1"
      assert [%BackingService{} = postgres] = bundled.backing_services
      assert postgres.kind == :postgres
      assert postgres.version == "18"
      assert postgres.url_env == "DATABASE_URL"

      # The takeover's own spec flip: platform-owned on this row —
      # secret kept, required dropped (S1's contract for url_envs).
      bundled_db = bundled.configurable_env_vars["DATABASE_URL"]
      assert %EnvVarSpec{} = bundled_db
      assert bundled_db.required == false
      assert bundled_db.secret == true

      # APP_SECRET stays the owner's required secret on both rows.
      assert bundled.configurable_env_vars["APP_SECRET"].required == true

      # Honest defaults at `medium` (D1/D4/D5): the carve takes
      # 0.10 CPU / 256 MB, the app keeps 0.40 / 768 of the envelope.
      assert Decimal.equal?(bundled.default_cpu_cores, Decimal.new("0.5"))
      assert bundled.default_memory_mb == 1024
      assert bundled.default_storage_gb == 10
      assert bundled.recommended_size.slug == "medium"

      # The first-run contract rides unchanged — the bundled DB moves
      # where the migration runs, not what it does.
      assert bundled.first_run.pattern == :default_admin_credentials
      assert bundled.first_run.forbidden_env == ["SKIP_DB_CHECK", "SKIP_DB_MIGRATION"]
    end

    test "seeds the shipped Docmost entry and its first-run contract (#609)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("knowledge", authorize?: false)
      assert category.name == "Knowledge"

      app = App.get_by_slug!("docmost", authorize?: false)
      assert app.category_id == category.id
      assert app.source_url == "https://github.com/docmost/docmost"
      # Uploads ride the app's own volume — no file-access sidecar.
      assert app.file_access == false

      version =
        "docmost"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "0.97.0"

      assert version.image ==
               "docker.io/docmost/docmost:0.97.0@sha256:40c454d74ffdd9ecb15833e4d96f3a630d59aad862a1869381ae6ee086454419"

      assert version.port == 3000
      # The dependency-aware health path (both backing services must
      # answer for a 200).
      assert version.healthcheck_path == "/api/health"
      assert version.storage_mount_path == "/app/data/storage"
      assert version.default_storage_gb == 5
      # Kept equal to `medium` by ValidateSizeMatchesAllocation.
      assert Decimal.equal?(version.default_cpu_cores, Decimal.new("0.5"))
      assert version.default_memory_mb == 1024
      assert version.recommended_size.slug == "medium"

      # The privacy default ships alone; both backing services and the
      # app secret are the owner's deploy-time inputs (Umami's BYO
      # shape, twice over).
      assert version.default_env_vars == %{"DISABLE_TELEMETRY" => "true"}

      for name <- ["DATABASE_URL", "REDIS_URL", "APP_SECRET"] do
        spec = version.configurable_env_vars[name]
        assert %EnvVarSpec{} = spec
        assert spec.required == true
        assert spec.secret == true
      end

      # The deployer injects the instance URL; no OIDC surface ships.
      assert version.instance_url_env == "APP_URL"
      assert version.oidc_callback_path == nil
      assert version.oidc_wiring == nil

      contract = version.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      # Nothing to pin; the lock keeps user env from flipping upstream
      # into cloud mode, which would hide the setup page and block
      # the owner's claim (ADR-0034, #181's failure mode).
      assert contract.env == %{}
      assert contract.forbidden_env == ["CLOUD"]
      assert contract.guidance =~ "becomes the workspace admin"
    end

    test "seeds the shipped Linkwarden entry and its first-run contract (#827)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      category = Category.get_by_slug!("productivity", authorize?: false)
      assert category.name == "Productivity"

      app = App.get_by_slug!("linkwarden", authorize?: false)
      assert app.category_id == category.id
      assert app.source_url == "https://github.com/linkwarden/linkwarden"
      # Preserved files ride the app's own volume — no file-access sidecar.
      assert app.file_access == false

      version =
        "linkwarden"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert version.version == "2.17.0"
      # The canonical upstream image (its own release pipeline pushes
      # GHCR), not a mirror; tags carry the v prefix.
      assert version.image == "ghcr.io/linkwarden/linkwarden:v2.17.0"
      assert version.port == 3000
      # The image's own healthcheck path (unauthenticated 200 on /).
      assert version.healthcheck_path == "/"
      # STORAGE_FOLDER defaults to `data` joined from /data/apps/web —
      # the upstream compose mount, never /data itself (the app tree).
      assert version.storage_mount_path == "/data/data"
      # The deploy op fills the auth base URL (verified bare-origin).
      assert version.instance_url_env == "NEXTAUTH_URL"
      assert version.oidc_callback_path == nil
      # The compute class kept equal to `medium` by
      # ValidateSizeMatchesAllocation (the seed would refuse a drift).
      assert Decimal.equal?(version.default_cpu_cores, Decimal.new("0.5"))
      assert version.default_memory_mb == 1024
      assert version.default_storage_gb == 10
      assert version.recommended_size.slug == "medium"

      # The bundled-database shape (ADR-0045): one postgres major,
      # DATABASE_URL composed at deploy (ValidateBackingServices'
      # every arm accepts it — url_env present, secret, optional).
      assert [%BackingService{} = postgres] = version.backing_services
      assert postgres.kind == :postgres
      assert postgres.version == "18"
      assert postgres.url_env == "DATABASE_URL"

      # Platform-owned on this row: secret kept, required dropped.
      database_url = version.configurable_env_vars["DATABASE_URL"]
      assert %EnvVarSpec{} = database_url
      assert database_url.required == false
      assert database_url.secret == true

      # The owner's required secret (the Pocket ID ENCRYPTION_KEY
      # shape) and the one registration toggle.
      secret = version.configurable_env_vars["NEXTAUTH_SECRET"]
      assert %EnvVarSpec{} = secret
      assert secret.required == true
      assert secret.secret == true

      toggle = version.configurable_env_vars["NEXT_PUBLIC_DISABLE_REGISTRATION"]
      assert %EnvVarSpec{} = toggle
      assert toggle.type == :boolean
      assert toggle.default == false

      # Nothing ships at boot; the registration key lives in the
      # deploy inputs alone.
      assert version.default_env_vars == %{}

      contract = version.first_run
      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      assert contract.env == %{}
      assert contract.forbidden_env == []
      assert contract.guidance =~ "first account"
      assert contract.guidance =~ "registration toggle"
    end

    test "seeds the OIDC callback paths for the six consumers (#511)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      # The pinned values — Pocket ID is the provider, so its own row
      # carries no callback surface (nil).
      expected = %{
        "forgejo" => "/user/oauth2/PocketID/callback",
        "kavita" => "/signin-oidc",
        "vaultwarden" => "/identity/connect/oidc-signin",
        "actualbudget" => "/openid/callback",
        "memos" => "/auth/callback",
        "vikunja" => "/auth/openid/pocketid",
        "pocket-id" => nil,
        # No SSO surface in this packaging (credentials sign-in only,
        # no provider envs) — the Docmost shape, nil on both counts.
        "linkwarden" => nil
      }

      for {slug, path} <- expected do
        assert version_for!(slug).oidc_callback_path == path
      end
    end

    test "seeds the OIDC wiring recipe for Vaultwarden and Vikunja (#597)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      # D4: v1 wires Vaultwarden end to end; Vikunja joined as the
      # second declared consumer (#610, pkce off — its OpenID client
      # sends no code_challenge). ActualBudget joined under #938 (its
      # own test below). Every other app — Pocket ID included —
      # carries no recipe (nil = no automatic wiring).
      expected = %{
        "vaultwarden" => %{kind: :env, pkce: true},
        "vikunja" => %{kind: :env, pkce: false},
        "actualbudget" => %{kind: :env, pkce: true},
        "forgejo" => nil,
        "kavita" => nil,
        "memos" => nil,
        "pocket-id" => nil,
        "linkwarden" => nil
      }

      for {slug, recipe} <- expected do
        version = version_for!(slug)

        case recipe do
          nil ->
            assert version.oidc_wiring == nil

          shape ->
            assert %OidcWiring{} = version.oidc_wiring
            assert version.oidc_wiring.kind == shape.kind
            assert version.oidc_wiring.pkce == shape.pkce
        end
      end
    end

    test "seeds the OIDC wiring recipe for ActualBudget (#938)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      version = version_for!("actualbudget")

      # The whole OpenID set rides ACTUAL_* env; the discovery URL's
      # presence is the enable (no toggle), PKCE is on, and the claim
      # guard probes the first-open state before wiring may land.
      assert %OidcWiring{} = version.oidc_wiring
      assert version.oidc_wiring.kind == :env
      assert version.oidc_wiring.issuer_env == "ACTUAL_OPENID_DISCOVERY_URL"
      assert version.oidc_wiring.client_id_env == "ACTUAL_OPENID_CLIENT_ID"
      assert version.oidc_wiring.client_secret_env == "ACTUAL_OPENID_CLIENT_SECRET"
      assert version.oidc_wiring.enabled_env == nil
      assert version.oidc_wiring.pkce == true
      assert version.oidc_wiring.claim_probe_path == "/account/needs-bootstrap"

      assert version.oidc_wiring.wired_note ==
               "Your server password keeps working, and the first Pocket ID sign-in creates an admin account. To let every Pocket ID user in, set \"Create users on first sign-in\" to login."

      # The #521 lock survives the seed: both bootstrap triggers stay
      # out of users' hands; the recipe is the discovery key's one
      # writer (the ValidateOidcWiringEnv carve-out let the create
      # through with this contract).
      contract = version.first_run
      assert %FirstRunContract{} = contract

      assert contract.forbidden_env == [
               "ACTUAL_OPENID_DISCOVERY_URL",
               "ACTUAL_OPENID_AUTHORIZATION_ENDPOINT"
             ]
    end

    test "re-seeding the shipped catalog converges without dupes" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()
      assert :ok == Seeds.seed_catalog!()

      app =
        "forgejo"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([:app_versions], authorize?: false)

      assert length(app.app_versions) == 1
      assert hd(app.app_versions).version == "16.0.5"

      kavita =
        "kavita"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([:app_versions], authorize?: false)

      assert length(kavita.app_versions) == 1
      assert hd(kavita.app_versions).version == "0.9.1"

      pocket_id =
        "pocket-id"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([:app_versions], authorize?: false)

      assert length(pocket_id.app_versions) == 1
      assert hd(pocket_id.app_versions).version == "2.19.2"

      actualbudget =
        "actualbudget"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([:app_versions], authorize?: false)

      assert length(actualbudget.app_versions) == 1
      assert hd(actualbudget.app_versions).version == "26.11.0"

      # The recipe survives the second run (update-convergence carries
      # it — not just the create path), still typed.
      vaultwarden = version_for!("vaultwarden")
      assert %OidcWiring{} = vaultwarden.oidc_wiring
      assert vaultwarden.oidc_wiring.issuer_env == "SSO_AUTHORITY"

      # #611: the marketing retro-fill survives the second run too,
      # converged by slug (the update path, not just create).
      assert length(App.get_by_slug!("forgejo", authorize?: false).caveats) == 3
      assert Category.get_by_slug!("identity", authorize?: false).audience != nil
    end

    # #611 S1 retro-fill: every shipped app lands its curated fields,
    # and every category its audience line (plan §7.3, verbatim).
    # umami joined at #587, vikunja at #610, docmost at #609 — the
    # DB-level loop covers every shipped app, not just the
    # retro-fill six.
    test "seeds the marketing retro-fill for every shipped app (#611)" do
      assert :ok == Seeds.seed_pricing!()
      assert :ok == Seeds.seed_catalog!()

      for slug <-
            ~w(forgejo kavita memos vaultwarden pocket-id actualbudget umami vikunja docmost) do
        app = App.get_by_slug!(slug, authorize?: false)
        assert app.caveats != [], "#{slug} carries no caveats"
        assert length(app.caveats) <= 6
        assert app.alternatives != [], "#{slug} carries no alternatives"
        # S7 ships the curated in-action copy: the typed lists read back
        # with the shipped content.
        assert length(app.screenshots) == 2,
               "#{slug} ships #{length(app.screenshots)} screenshots"

        assert length(app.features) == 4, "#{slug} ships #{length(app.features)} features"
        assert app.faq != [], "#{slug} ships no app FAQ"
      end

      assert Category.get_by_slug!("developer-tools", authorize?: false).audience ==
               "A fit for teams that want their own source control and CI without running the servers."

      assert Category.get_by_slug!("media", authorize?: false).audience ==
               "A fit for personal libraries and households that want their own media server."

      assert Category.get_by_slug!("productivity", authorize?: false).audience ==
               "A fit for people who want their notes, tasks, and bookmarks in one place, on their own terms."

      assert Category.get_by_slug!("security", authorize?: false).audience ==
               "A fit for anyone who would rather hold their own passwords and keys."

      assert Category.get_by_slug!("identity", authorize?: false).audience ==
               "A fit for households and teams that want one sign-in they control."

      assert Category.get_by_slug!("finance", authorize?: false).audience ==
               "A fit for households that want their budget data under their own roof."

      assert Category.get_by_slug!("analytics", authorize?: false).audience ==
               "A fit for anyone who wants honest visitor numbers on the sites they run, without cookies or a third party holding the data."

      assert Category.get_by_slug!("knowledge", authorize?: false).audience ==
               "A fit for teams that want their shared knowledge in one place they control."
    end
  end

  describe "seed_catalog!/1 (fixture entries)" do
    test "creates the category with the expected fields" do
      assert :ok == seed_fixture!()

      category = Category.get_by_slug!("test", authorize?: false)

      assert category.name == "Test"
      assert category.description == "Test category"
    end

    test "creates the app linked to the category" do
      assert :ok == seed_fixture!()

      category = Category.get_by_slug!("test", authorize?: false)
      app = App.get_by_slug!("testapp", authorize?: false)

      assert app.name == "TestApp"
      assert app.category_id == category.id
      assert app.tagline == "Test app"
    end

    test "creates the AppVersion with deploy defaults" do
      assert :ok == seed_fixture!()

      version = version_for!("testapp")

      assert version.version == "1.0.0"
      assert version.image == "test/image:1.0"
      assert version.port == 8080
      assert version.default_env_vars == %{}
      assert Decimal.equal?(version.default_cpu_cores, Decimal.new("0.5"))
      assert version.default_memory_mb == 256
      assert version.default_storage_gb == 1
      assert version.published_at == ~U[2026-06-01 00:00:00.000000Z]
    end

    test "seeds the env-var schema through the typed cast (structs in memory)" do
      assert :ok == seed_fixture!()

      version = version_for!("testapp")

      assert %EnvVarSpec{} = version.configurable_env_vars["SMTP_HOST"]

      port = version.configurable_env_vars["SMTP_PORT"]
      assert port.default == 587
      assert port.type == :integer
    end

    test "seeds the first-run contract through the typed cast (#181)" do
      assert :ok == seed_fixture!()

      contract = version_for!("testapp").first_run

      assert %FirstRunContract{} = contract
      assert contract.pattern == :first_registered_user_admin
      assert contract.env == %{"APP__security__INSTALL_LOCK" => "true"}
      assert contract.forbidden_env == ["APP__service__DISABLE_REGISTRATION"]
      assert contract.guidance == "Register first; you become admin."
    end

    # #611: the fixture's marketing fields ride the real write path —
    # loader pass-through, typed cast at create, jsonb round-trip on
    # read. The shipped YAML carries no typed lists until S7, so this
    # is the seed-level proof the types hold end to end.
    test "seeds the marketing metadata through the typed cast (#611)" do
      assert :ok == seed_fixture!()

      assert Category.get_by_slug!("test", authorize?: false).audience ==
               "A fit for fixture apps that prove the loader passes audience through."

      app = App.get_by_slug!("testapp", authorize?: false)

      assert app.caveats == [
               "Fixture caveat one, long enough for the twenty char floor.",
               "Fixture caveat two, also past the twenty char floor."
             ]

      assert app.alternatives == ["FixtureAlt", "OtherAlt"]
      assert app.in_action_intro == "A fixture intro line under the heading."
      assert app.community_url == "https://community.example.com"

      assert app.screenshots == [
               %{
                 src: "/images/catalog/testapp/one.webp",
                 alt: "The fixture app's main screen",
                 caption: "The dashboard on first open"
               },
               %{
                 src: "/images/catalog/testapp/two.png",
                 alt: "The fixture app's settings screen",
                 caption: nil
               }
             ]

      assert app.features == [
               %{
                 icon: "hero-archive-box",
                 title: "Repositories",
                 body: "Host your own fixture repositories with full control."
               },
               %{
                 icon: "hero-bolt",
                 title: "Fast by default",
                 body: "The fixture app starts in well under a second every time."
               }
             ]

      assert app.faq == [
               %{
                 question: "Does the fixture app support SSH?",
                 answer: "No. The fixture app speaks HTTPS only, on every instance."
               }
             ]
    end

    test "converges drifted marketing metadata back to the YAML (#611)" do
      assert :ok == seed_fixture!()

      app = App.get_by_slug!("testapp", authorize?: false)

      App.update!(
        app,
        %{caveats: ["Stale caveat that still clears the length floor."], screenshots: []},
        authorize?: false
      )

      category = Category.get_by_slug!("test", authorize?: false)
      Ash.update!(category, %{audience: "stale"}, authorize?: false)

      assert :ok == seed_fixture!()

      converged = App.get_by_slug!("testapp", authorize?: false)

      assert converged.caveats == [
               "Fixture caveat one, long enough for the twenty char floor.",
               "Fixture caveat two, also past the twenty char floor."
             ]

      assert length(converged.screenshots) == 2

      assert Category.get_by_slug!("test", authorize?: false).audience ==
               "A fit for fixture apps that prove the loader passes audience through."
    end
  end

  describe "idempotency" do
    test "running twice produces no duplicate records" do
      assert :ok == seed_fixture!()
      assert :ok == seed_fixture!()

      assert Category.get_by_slug!("test", authorize?: false).slug == "test"

      app =
        "testapp"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([:app_versions], authorize?: false)

      assert length(app.app_versions) == 1
      assert hd(app.app_versions).version == "1.0.0"
    end

    test "preserves the original published_at across re-runs" do
      assert :ok == seed_fixture!()
      original = version_for!("testapp").published_at

      assert :ok == seed_fixture!()

      assert version_for!("testapp").published_at == original
    end

    test "converges drifted AppVersion data back to the YAML (update branch)" do
      assert :ok == seed_fixture!()

      # Simulate stale data — re-seeding must overwrite it.
      version = version_for!("testapp")
      AppVersion.update!(version, %{image: "stale/image:old"}, authorize?: false)

      assert :ok == seed_fixture!()

      assert version_for!("testapp").image == "test/image:1.0"
    end

    test "converges a dropped first-run contract back to the YAML (#181)" do
      assert :ok == seed_fixture!()

      version = version_for!("testapp")
      AppVersion.update!(version, %{first_run: nil}, authorize?: false)

      assert :ok == seed_fixture!()

      assert version_for!("testapp").first_run.pattern == :first_registered_user_admin
    end

    test "converges a drifted OIDC callback path back to the YAML (#511)" do
      assert :ok = seed_fixture!()

      # The fixture names no callback path, so the shipped shape is nil
      # — the same drift-to-nil the Pocket ID provider row exercises
      # against the shipped data.
      version = version_for!("testapp")
      AppVersion.update!(version, %{oidc_callback_path: "/stale/path"}, authorize?: false)

      assert :ok = seed_fixture!()

      assert version_for!("testapp").oidc_callback_path == nil
    end

    test "seeds a key-less version as [] and converges drifted declarations back to it (#612)" do
      assert :ok == seed_fixture!()

      # The fixture names no backing_services — the create branch lands
      # the resource default's [] (no shipped entry declares any yet).
      assert version_for!("testapp").backing_services == []

      # Drift through a VALID declaration (the update path validates it
      # for real — a secret, non-required, declared input).
      registry = Application.fetch_env!(:flux_vale, :backing_services)
      pg_entries = Keyword.fetch!(registry, :postgres)
      pg_major = hd(Map.keys(pg_entries))

      version = version_for!("testapp")

      AppVersion.update!(
        version,
        %{
          backing_services: [
            %{"kind" => "postgres", "version" => pg_major, "url_env" => "SMTP_PASSWORD"}
          ]
        },
        authorize?: false
      )

      assert :ok == seed_fixture!()

      assert version_for!("testapp").backing_services == []
    end

    test "converges drifted category and app data too (symmetric convergence)" do
      assert :ok == seed_fixture!()

      category = Category.get_by_slug!("test", authorize?: false)
      Ash.update!(category, %{description: "stale"}, authorize?: false)

      app = App.get_by_slug!("testapp", authorize?: false)
      Ash.update!(app, %{tagline: "stale"}, authorize?: false)

      assert :ok == seed_fixture!()

      assert Category.get_by_slug!("test", authorize?: false).description == "Test category"
      assert App.get_by_slug!("testapp", authorize?: false).tagline == "Test app"
    end

    test "heals a drifted absolute icon_url back to the YAML path (#718)" do
      assert :ok == seed_fixture!()

      app = App.get_by_slug!("testapp", authorize?: false)

      # Repo.update_all bypasses the type: the only way to plant a row
      # the old contract accepted, and exactly the legacy shape this
      # heals.
      plant =
        from(a in App,
          where: a.id == ^app.id,
          update: [set: [icon_url: "https://hotlink.example/legacy.svg"]]
        )

      {1, _result} = Repo.update_all(plant, [])

      # The lenient read keeps the pre-contract row visible.
      assert App.get_by_slug!("testapp", authorize?: false).icon_url ==
               "https://hotlink.example/legacy.svg"

      assert :ok == seed_fixture!()

      assert App.get_by_slug!("testapp", authorize?: false).icon_url ==
               "/images/catalog/forgejo/icon.svg"
    end

    test "heals a legacy nil-size version on re-seed (#125)" do
      assert :ok == seed_fixture!()

      version = version_for!("testapp")

      # States neither actions (the validations reject it) nor Ash.Seed
      # (create-only; the identity blocks a duplicate row) can produce:
      # the pre-#125 shape — an existing row with its size detached.
      # Forced precondition, same posture as InstanceFixtures.pin!.
      detach =
        from(v in AppVersion,
          where: v.id == ^version.id,
          update: [set: [recommended_size_id: nil]]
        )

      {1, _result} = Repo.update_all(detach, [])

      assert :ok == seed_fixture!()

      healed =
        "testapp"
        |> App.get_by_slug!(authorize?: false)
        |> Ash.load!([app_versions: :recommended_size], authorize?: false)
        |> Map.fetch!(:app_versions)
        |> hd()

      assert healed.recommended_size.slug == "fixture-size"
    end
  end

  describe "recommended-size resolution (#125)" do
    test "raises naming the slug when the version references an unknown size" do
      entries = CatalogData.entries(@fixture)

      assert_raise RuntimeError,
                   ~r/unknown pricing size "fixture-size".*seed_pricing!/,
                   fn -> Seeds.seed_catalog!(entries) end
    end
  end

  # Fetches the single AppVersion for an app slug; raises if there isn't
  # exactly one.
  defp version_for!(slug) do
    slug
    |> App.get_by_slug!(authorize?: false)
    |> Ash.load!([:app_versions], authorize?: false)
    |> Map.fetch!(:app_versions)
    |> hd()
  end

  # The #492 gate check: downcase-compared, so any casing fails the pin
  # (String.equivalent?/2 would not — it is canonical equivalence, not
  # case-folding).
  defp admin_token_key?(key), do: String.downcase(key) == "admin_token"
end
