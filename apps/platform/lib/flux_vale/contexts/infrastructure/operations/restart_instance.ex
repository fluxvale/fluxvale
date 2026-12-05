defmodule FluxVale.Infrastructure.Operations.RestartInstance do
  @moduledoc """
  The cluster half of the member restart verb (#998): one rolling
  restart of the instance's app Deployment. No Secret write, no status
  write, no metering anchor. The caller (the `:restart` action) runs
  this inside its row transaction, so a failed roll fails the action,
  rolls `restarted_at` back, and nothing partial exists.

  The env-less branch is the load-bearing guard: the live `app-env`
  Secret is read FIRST, and the roll forks on it. Found, the roll rides
  `InstanceEnvSecret.restart/3` with the delivery stamp (`env_state:`
  naming the exact env the pods will run, which keeps the address-event
  sync's no-op check honest). Not found on a row that expects the
  Secret (env on the row, or bundled backing services whose deploy
  seeds the Secret from the backing URLs alone) is a drifted state, the
  sibling writers' `:missing` stance: refused with redeploy-to-repair
  copy, never rolled bare. Not found on a truly env-less row (no env
  and no backing services: the deploy creates the Secret only when the
  app has env, and env-less deployments are built without the envFrom
  reference) rolls a bare `Deployment.restart/4` with no options.
  Forcing the seam on that shape would add an envFrom pointing at a
  nonexistent Secret, and the pod would fail with
  CreateContainerConfigError at scheduling. Rolling bare on the drifted
  shape would do the same to a Deployment that still carries the
  envFrom reference.
  """

  alias Ash.Error.Changes.InvalidArgument
  alias FluxVale.Clients.K8s
  alias FluxVale.Clients.K8s.Resources.Deployment
  alias FluxVale.Clients.K8s.Resources.Secret
  alias FluxVale.Infrastructure.Instance
  alias FluxVale.Infrastructure.Operations.InstanceEnvSecret
  alias FluxVale.Infrastructure.Operations.InstanceK8s

  require Logger

  @env_secret "app-env"
  @deployment_name "app"

  @doc """
  Rolls `instance`'s app Deployment. `:ok` when the roll landed,
  `{:error, reason}` otherwise (the caller fails the write on it).
  `opts` carry `actor:` for the audit log line.
  """
  @spec call(Instance.t(), keyword()) :: :ok | {:error, term()}
  def call(instance, opts \\ [])

  # `:running` implies a cluster-managed row, but a nil namespace on one
  # is still a broken row. Refuse honestly rather than call K8s with nil
  # (the update_env precedent).
  def call(%Instance{namespace: nil}, _opts) do
    {:error,
     InvalidArgument.exception(
       message: "the instance has no live namespace, retry after a deploy"
     )}
  end

  def call(%Instance{id: id} = instance, opts) do
    with {:ok, kubeconfig} <- resolve_kubeconfig(instance),
         :ok <- roll(kubeconfig, instance) do
      Logger.info("instance restarted instance=#{id} actor=#{actor_id(opts[:actor])}")
      :ok
    end
  end

  defp resolve_kubeconfig(instance) do
    case InstanceK8s.kubeconfig_for(instance) do
      {:ok, kubeconfig} ->
        {:ok, kubeconfig}

      {:error, _reason} ->
        {:error,
         InvalidArgument.exception(
           message: "the cluster is unreachable, nothing was changed, retry"
         )}
    end
  end

  # Read the live Secret first, fork the roll on it. A non-not_found
  # read failure fails the action, never silently rolls bare.
  defp roll(kubeconfig, %Instance{namespace: namespace} = instance) do
    case Secret.get_data(kubeconfig, namespace, @env_secret) do
      {:ok, data} when is_map(data) ->
        restart_env_secret(kubeconfig, namespace, data)

      {:error, %K8s.Error{reason: :not_found}} ->
        # The not_found fork: a drifted Secret on a row that expects
        # one is the sibling writers' `:missing` broken state (the pod
        # replacement would boot with an envFrom pointing at nothing),
        # refused. Only a truly env-less row may roll bare.
        if expects_env_secret?(instance) do
          {:error, drifted_secret_error()}
        else
          restart_bare(kubeconfig, namespace)
        end

      {:error, reason} ->
        {:error, restart_error(reason)}
    end
  end

  # Whether the live `app-env` Secret should already exist (the
  # expect_existing stance). The row's env is the usual answer, and a
  # bundled-backing version's deploy seeds the Secret from the backing
  # URLs alone, so an env-less row with declared services expects one
  # too. Own predicate, not a shared import: this operation owns its
  # guards outright.
  defp expects_env_secret?(%Instance{env_vars: env_vars, backing_services: backing}) do
    env_vars != %{} or backing != []
  end

  defp drifted_secret_error do
    InvalidArgument.exception(
      message: "the instance's live env Secret is missing, redeploy to repair"
    )
  end

  # The env-bearing app: the seam's roll ensures the envFrom reference
  # and stamps the delivered env's hash (the delivery check reads it).
  defp restart_env_secret(kubeconfig, namespace, data) do
    case InstanceEnvSecret.restart(kubeconfig, namespace,
           env_state: InstanceEnvSecret.env_state_hash(data)
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, restart_error(reason)}
    end
  end

  # The env-less app. BARE: no options ride. No ensure_env_from (an
  # envFrom pointing at the missing Secret is a CreateContainerConfigError)
  # and no env-state stamp (there is no delivered env to name).
  defp restart_bare(kubeconfig, namespace) do
    case Deployment.restart(kubeconfig, namespace, @deployment_name, []) do
      {:ok, _deployment} ->
        :ok

      {:error, reason} ->
        {:error, restart_error(reason)}
    end
  end

  defp restart_error(%K8s.Error{status_code: status, reason: reason}) do
    InvalidArgument.exception(
      message:
        "the app could not be restarted (Kubernetes #{status} #{reason}), nothing was changed, retry"
    )
  end

  # Key names only, never values (the env action's logging stance).
  defp actor_id(%{id: id}), do: id
  defp actor_id(_none), do: nil
end
