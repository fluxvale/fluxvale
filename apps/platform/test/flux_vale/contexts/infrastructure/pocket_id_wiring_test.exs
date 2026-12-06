defmodule FluxVale.Infrastructure.PocketIdWiringTest do
  @moduledoc """
  The wiring row's contract (#597 S4): one ACTIVE row per app instance
  — the identity's teeth; members read their org's wiring, strangers
  read nothing; the write funnels are system-only (the operation's
  member fence is the fence, not the resource's policies).
  """

  # Serialized (async: false): the pub_sub describe enables the shared
  # feature-flag row, whose lock-order cycles against seed_pricing!'s
  # size rows deadlock under full-suite concurrency (40P01 — the S2/S3
  # files' note). One serialized stream keeps the suite deterministic.
  use FluxVale.DataCase, async: false
  use Mimic

  alias FluxVale.Accounts.Membership
  alias FluxVale.Clients.K8s
  alias FluxVale.Clients.K8s.Resources.Deployment
  alias FluxVale.Clients.K8s.Resources.Secret
  alias FluxVale.Infrastructure
  alias FluxVale.Infrastructure.PocketId.ApiClient
  alias FluxVale.Infrastructure.PocketIdCustody
  alias FluxVale.Infrastructure.PocketIdWiring
  alias FluxVale.Ops.FeatureFlags
  alias FluxVale.TestSupport.AccountsFixtures
  alias FluxVale.TestSupport.BillingFixtures
  alias FluxVale.TestSupport.InstanceFixtures

  @held_key "held-key-not-a-real-credential"
  @minted_secret "minted-secret-never-logged"
  @issuer "https://id.example"

  @recipe %{
    "kind" => "env",
    "issuer_env" => "SSO_AUTHORITY",
    "client_id_env" => "SSO_CLIENT_ID",
    "client_secret_env" => "SSO_CLIENT_SECRET",
    "enabled_env" => "SSO_ENABLED",
    "pkce" => true
  }

  @schema %{
    "SSO_AUTHORITY" => %{label: "OIDC issuer URL", type: :string},
    "SSO_CLIENT_ID" => %{label: "OIDC client ID", type: :string},
    "SSO_CLIENT_SECRET" => %{label: "OIDC client secret", type: :string, secret: true},
    "SSO_ENABLED" => %{label: "Enable Pocket ID sign-in", type: :boolean, default: false}
  }

  setup do
    InstanceFixtures.local_cluster!()
    {org, owner} = BillingFixtures.grant_free_org!()
    # Instance create rides the funded-wallet gate (#124).
    BillingFixtures.funded_wallet!(org: org)
    version = InstanceFixtures.app_version!()
    instance = InstanceFixtures.instance!(version, owner)

    {:ok, org: org, owner: owner, instance: instance}
  end

  defp record_wiring!(instance, attrs \\ %{}) do
    base = %{
      instance_id: instance.id,
      pocket_id_instance_id: Ash.UUID.generate(),
      pocket_id_client_id: "client-#{System.unique_integer()}",
      pocket_id_secret_id: "secret-#{System.unique_integer()}"
    }

    merged = Map.merge(base, Map.new(attrs))
    PocketIdWiring.record!(merged, authorize?: false)
  end

  describe "the identity — one active wiring per instance" do
    test "a second row for the same instance is refused", %{instance: instance} do
      record_wiring!(instance)

      assert {:error, %Ash.Error.Invalid{}} =
               PocketIdWiring.record(
                 %{
                   instance_id: instance.id,
                   pocket_id_instance_id: Ash.UUID.generate(),
                   pocket_id_client_id: "c2",
                   pocket_id_secret_id: "s2"
                 },
                 authorize?: false
               )
    end

    test "get_by_instance finds the one row", %{instance: instance} do
      wiring = record_wiring!(instance)

      assert {:ok, found} = PocketIdWiring.get_by_instance(instance.id, authorize?: false)
      assert found.id == wiring.id
      assert %DateTime{} = found.wired_at
    end
  end

  describe "policies" do
    test "a member of the org reads the wiring row", %{org: org, instance: instance} do
      wiring = record_wiring!(instance)

      member = AccountsFixtures.user!()

      Membership.create!(%{organization_id: org.id, user_id: member.id, role: :member},
        authorize?: false
      )

      assert {:ok, found} = PocketIdWiring.get_by_instance(instance.id, actor: member)
      assert found.id == wiring.id
    end

    test "a stranger's read finds nothing — the membership filter reads as not-found", %{
      instance: instance
    } do
      record_wiring!(instance)
      {_other_org, stranger} = BillingFixtures.grant_free_org!()

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} =
               PocketIdWiring.get_by_instance(instance.id, actor: stranger)
    end

    # #644's doctrine: platform admins carry the condition-pair bypass
    # and see/do everything — the system-only stance is pinned against
    # a MEMBER actor (the strongest non-admin denial).
    test "the write funnels are system-only — a member actor call is Forbidden", %{
      instance: instance,
      owner: owner
    } do
      assert {:error, %Ash.Error.Forbidden{}} =
               PocketIdWiring.record(
                 %{
                   instance_id: instance.id,
                   pocket_id_instance_id: Ash.UUID.generate(),
                   pocket_id_client_id: "c",
                   pocket_id_secret_id: "s"
                 },
                 actor: owner
               )
    end
  end

  # The teardown story: the wiring dies with its subject app instance
  # (the custody cascade stance) — the PocketID-side client is S5's
  # best-effort cleanup (D6), and the row must be gone so nothing
  # renders a wiring for a deleted instance.
  test "destroying the app instance cascades the wiring row", %{instance: instance} do
    record_wiring!(instance)

    :ok = Ash.destroy(instance, authorize?: false)

    assert {:error, _none} = PocketIdWiring.get_by_instance(instance.id, authorize?: false)
  end

  # #996: every write action's notification lands on the INSTANCE's
  # topic — the one the show page already subscribes to (the BackupRun
  # precedent). The tests drive the OPERATIONS the API route runs (not
  # bare action calls), pinning the real path including the operation's
  # notify-after-commit contract.
  describe "pub_sub: the wiring's writes ride the instance's topic (#996)" do
    setup %{owner: owner} do
      :ok = FeatureFlags.enable(:pocketid_sso_wiring, actor: AccountsFixtures.platform_admin!())

      stub(K8s, :kubeconfig, fn _ref -> {:ok, %{}} end)

      stub(Secret, :get_data, fn _kc, _ns, _ref ->
        {:ok, %{"POCKETID_API_KEY" => @held_key}}
      end)

      stub(Secret, :upsert, fn _kc, _ns, _n, _d -> {:ok, %{}} end)
      stub(Deployment, :restart, fn _kc, _ns, _n, _opts -> {:ok, %{}} end)

      pocket_id_version =
        InstanceFixtures.app_version!(app_slug: "pocket-id", configurable_env_vars: %{})

      pocket_id =
        pocket_id_version
        |> InstanceFixtures.instance!(owner)
        |> InstanceFixtures.walk_to!(:running)
        |> InstanceFixtures.pin!(namespace: "ns-wiring-pubsub", slug: "pid-pubsub")

      PocketIdCustody.record!(
        %{
          organization_id: pocket_id.organization_id,
          instance_id: pocket_id.id,
          api_key_secret_ref: "fluxvale-pocketid-custody-#{pocket_id.id}",
          verified_at: DateTime.utc_now()
        },
        authorize?: false
      )

      # The recipe-carrying app instance, still :pending — the connect
      # operation's wireable shape.
      version =
        InstanceFixtures.app_version!(
          configurable_env_vars: @schema,
          oidc_wiring: @recipe,
          oidc_callback_path: "/identity/connect/oidc-signin"
        )

      app = InstanceFixtures.instance!(version, owner)

      {:ok, pocket_id: pocket_id, app: app}
    end

    defp green_mint_stubs!(pocket_id) do
      url = pocket_id_url(pocket_id)

      stub(ApiClient, :get_discovery, fn ^url -> {:ok, @issuer} end)

      stub(ApiClient, :create_client, fn ^url, @held_key, _attrs ->
        {:ok, %{client_id: "pid-1", client_name: "n", secret_id: "sec-1", secret: @minted_secret}}
      end)
    end

    defp pocket_id_url(pocket_id) do
      "https://#{pocket_id.slug}.#{Application.fetch_env!(:flux_vale, :instances_base_domain)}"
    end

    test "record publishes on instances:<instance_id> — the operation the API route runs", %{
      owner: owner,
      app: app,
      pocket_id: pocket_id
    } do
      green_mint_stubs!(pocket_id)

      # The LITERAL string — the pin is on the DSL's output, not the
      # grammar module's (a literal in a pinned test proves the two
      # cannot fork).
      Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{app.id}")

      assert {:ok, wiring} = Infrastructure.connect_pocket_id(app, pocket_id.id, actor: owner)

      assert_receive %Ash.Notifier.Notification{
        resource: PocketIdWiring,
        action: %{name: :record},
        data: notified
      }

      assert notified.id == wiring.id
      assert notified.instance_id == app.id
    end

    # The re-wire destroys the old row (inside the record transaction)
    # and records the new one — both sides publish. The destroy is the
    # resource's only destroy action (NAMED `:replace`; `defaults([])`
    # means no generic destroy exists to publish separately).
    test "a re-wire's replace and fresh record both publish on the topic", %{
      owner: owner,
      app: app,
      pocket_id: pocket_id
    } do
      green_mint_stubs!(pocket_id)
      assert {:ok, _first} = Infrastructure.connect_pocket_id(app, pocket_id.id, actor: owner)

      Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{app.id}")

      assert {:ok, second} = Infrastructure.connect_pocket_id(app, pocket_id.id, actor: owner)

      assert_receive %Ash.Notifier.Notification{
        resource: PocketIdWiring,
        action: %{name: :replace},
        data: old
      }

      assert old.instance_id == app.id

      assert_receive %Ash.Notifier.Notification{
        resource: PocketIdWiring,
        action: %{name: :record},
        data: fresh
      }

      assert fresh.id == second.id
      refute fresh.id == old.id
    end

    test "rotate_secret publishes on the topic", %{
      owner: owner,
      app: app,
      pocket_id: pocket_id
    } do
      green_mint_stubs!(pocket_id)

      Phoenix.PubSub.subscribe(FluxVale.PubSub, "instances:#{app.id}")

      assert {:ok, wiring} = Infrastructure.connect_pocket_id(app, pocket_id.id, actor: owner)

      assert_receive %Ash.Notifier.Notification{action: %{name: :record}}

      # Rotation is the running-workload verb: the app must be deployed.
      app =
        app
        |> InstanceFixtures.walk_to!(:running)
        |> InstanceFixtures.pin!(namespace: "ns-wiring-rotate")

      url = pocket_id_url(pocket_id)

      stub(ApiClient, :create_secret, fn ^url, @held_key, "pid-1", _new_secret ->
        {:ok, %{secret_id: "sec-2"}}
      end)

      stub(ApiClient, :delete_secret, fn ^url, @held_key, "pid-1", "sec-1" -> :ok end)

      assert {:ok, rotated} = Infrastructure.rotate_pocket_id_secret(wiring, actor: owner)

      assert_receive %Ash.Notifier.Notification{
        resource: PocketIdWiring,
        action: %{name: :rotate_secret},
        data: notified
      }

      assert notified.instance_id == app.id
      assert notified.id == rotated.id
      assert notified.pocket_id_secret_id == "sec-2"
    end
  end
end
