//! The MCP surface: the [`FluxValeMcp`] handler — the read tools and
//! the write tools (deploy through destroy, resize, the access
//! gateway, custom domains, and Pocket ID sign-in wiring; the
//! destructive pair elicitation-gated), the initialize gate (GET /me,
//! protocol-refuse a dead token), and the scope-filtered tools/list
//! (/me's `meta.scopes`, one upstream read). Descriptions are
//! agent-facing copy in the retiring Elixir server's register.

use rmcp::{
    ErrorData, RoleServer, ServerHandler,
    handler::server::{
        tool::{InputResponses as ConfirmResponses, RequestState as SealedState, ToolRouter},
        wrapper::Parameters,
    },
    model::{
        CallToolResponse, CallToolResult, ContentBlock, DiscoverResult, ErrorCode,
        InitializeRequestParams, InitializeResult, ListToolsResult, PaginatedRequestParams,
        ServerCapabilities, ServerConfig, Tool,
    },
    service::RequestContext,
    tool, tool_handler, tool_router,
};
use std::{borrow::Cow, sync::Arc};

use crate::{auth::McpAuth, elicit, scopes, upstream};
use fluxvale_api::Token;
use serde_json::Value;

/// The agent-facing instructions: who this server serves, and that
/// the token decides what appears in tools/list.
const INSTRUCTIONS: &str = "FluxVale as tools for AI agents: reads over your \
account — your identity, the deployable app catalog, your instances' \
lifecycle, backups, and wallet — plus the write verbs, deploy through \
destroy, resize, the access gateway, custom domains, and Pocket ID \
sign-in wiring. Policies are enforced exactly as over the HTTP API: you \
only ever see your own data, tools/list only ever offers what your \
token's scopes cover, and the destructive pair (instances_destroy, \
backups_restore) asks a yes/no confirmation before it acts — answer \
it, or use the panel.";

pub(crate) struct FluxValeMcp {
    /// The platform origin every tool call rides to. The server holds
    /// nothing else — no token, no session state.
    api_base_url: Arc<str>,
    tool_router: ToolRouter<FluxValeMcp>,
}

/// `apps_show`'s input.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct AppsShowParams {
    /// The app's URL slug (from `apps_list`).
    pub slug: String,
}

/// `instances_status`'s input — no id means the verbose list.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct InstanceStatusParams {
    /// The instance's id (from `instances_list`). Omit for the verbose
    /// list of all your instances.
    pub id: Option<String>,
}

/// `instances_list`'s input — an organization narrows the list (#770).
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct InstanceListParams {
    /// Your organization's id or slug (from `whoami`/`onboarding_status`).
    /// Omit for every instance you can see.
    pub organization: Option<String>,
}

/// `instances_deploy`'s input — the CLI's deploy flags, with `name`
/// required: the platform's create refuses a nameless body (the
/// attribute is allow_nil?-false and nothing derives it — there is no
/// "the app's name by default" on this wire).
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct DeployParams {
    /// The app's URL slug (from `apps_list`).
    pub app: String,
    /// A name for the new instance — you name it; the wire requires
    /// one.
    pub name: String,
    /// CPU cores as the wire's decimal string, e.g. "0.5".
    pub cpu: Option<String>,
    /// Memory in megabytes.
    pub memory_mb: Option<i64>,
    /// Storage in gigabytes.
    pub storage_gb: Option<i64>,
    /// An exact app version id; omit to deploy the newest version
    /// (the versions route's own newest-first order — there is no
    /// published filter).
    pub version: Option<String>,
    /// Env vars for the instance: a name → value map. Write-only —
    /// the API never echoes the values, and this server never logs
    /// them.
    pub env: Option<std::collections::BTreeMap<String, String>>,
    /// The organization to deploy into — its id or slug (from
    /// `whoami`/`onboarding_status`). Omit only when the account has a
    /// sole organization; several memberships without a name refuse,
    /// listing them.
    pub organization: Option<String>,
}

/// `instances_configure`'s input: the merge verb's `set` + `remove`.
/// Values are write-only; only key names ever ride a response.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct ConfigureEnvParams {
    /// The instance's id (from `instances_list`).
    pub id: String,
    /// Env vars to add or replace. Values are write-only.
    pub set: Option<std::collections::BTreeMap<String, String>>,
    /// Env var names to remove. An empty string is a value, not a
    /// removal — use this list.
    pub remove: Option<Vec<String>>,
}

/// `pricing_quote`'s input (#770) — the deploy flags' allocation
/// shape, priced by the platform.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct PricingQuoteParams {
    /// CPU cores as a decimal string, e.g. "0.5" (the deploy flag's
    /// own shape).
    pub cpu: String,
    /// Memory in megabytes.
    pub memory_mb: i64,
    /// Storage in gigabytes (0 is legal — config-only apps).
    pub storage_gb: i64,
}

/// `organizations_create`'s input (#770).
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct OrganizationCreateParams {
    /// The organization's display name (at most 100 characters).
    pub name: String,
    /// The URL slug — lowercase letters, digits, and hyphens
    /// (at most 39 characters); the platform's reserved words refuse.
    pub slug: String,
}

/// `onboarding_status`'s input (#770) — an organization to report on.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct OnboardingParams {
    /// Your organization's id or slug. Omit to fall back to your sole
    /// organization; several memberships answer `choose_org`.
    pub organization: Option<String>,
}

/// The one-id tools' input (`instances_stop`, `instances_start`,
/// `instances_restart`, `instances_destroy`).
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct InstanceIdParams {
    /// The instance's id (from `instances_list`).
    pub id: String,
}

/// `instances_resize`'s input — at least one dimension; omitted ones
/// keep the row's value.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct ResizeParams {
    /// The instance's id (from `instances_list`).
    pub id: String,
    /// CPU cores as the wire's decimal string, e.g. "2".
    pub cpu: Option<String>,
    /// Memory in megabytes.
    pub memory_mb: Option<i64>,
    /// Storage in gigabytes. Up-only — the server names both figures
    /// on a shrink.
    pub storage_gb: Option<i64>,
}

/// `gateway`'s input — the org's one access gateway.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct GatewayParams {
    /// `status` (the default), `attach`, or `detach`.
    pub action: Option<upstream::GatewayAction>,
    /// The organization's id or slug (from `whoami`). Omit only for a
    /// sole membership.
    pub organization: Option<String>,
    /// The instance to pair/unpair — required for `attach`/`detach`.
    pub instance_id: Option<String>,
}

/// `custom_domain`'s input.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct CustomDomainParams {
    /// `list` (the default), `create`, `verify`, or `delete`.
    pub action: Option<upstream::CustomDomainAction>,
    /// The organization's id or slug (from `whoami`) — used by `list`
    /// and `create` only; verify/delete act by id and ignore it. Omit
    /// only for a sole membership on the actions that use it.
    pub organization: Option<String>,
    /// The domain row's id — required for `verify` and `delete`.
    pub id: Option<String>,
    /// The domain to register (e.g. `apps.customer.com`) — required
    /// for `create`.
    pub domain: Option<String>,
}

/// `sso`'s input.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct SsoParams {
    /// `status` (the default) or `connect`.
    pub action: Option<upstream::SsoAction>,
    /// The app instance to wire (from `instances_list`).
    pub instance_id: String,
    /// The org's Pocket ID instance id — required for `connect`.
    pub pocket_id_instance_id: Option<String>,
}

/// `backups_configure`'s input — identifiers only: the write-only
/// secret args (#503) are never parameters of this surface.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct ConfigureBackupsParams {
    /// The instance's id (from `instances_list`).
    pub instance_id: String,
    /// The S3 endpoint: http(s):// host[:port], no path.
    pub endpoint: String,
    /// The S3 bucket name.
    pub bucket: String,
    /// An optional key prefix inside the bucket (no leading/trailing
    /// slash).
    pub prefix: Option<String>,
    /// The S3 access key's id — an identifier; the secret is set in
    /// the panel.
    pub access_key_id: String,
    /// How many snapshots to keep (2-30; the server's default is 7).
    pub retention_keep: Option<u8>,
    /// `false` pauses backups (`true` by default).
    pub enabled: Option<bool>,
}

/// `backups_status`'s input.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct BackupInstanceParams {
    /// The instance's id (from `instances_list`).
    pub instance_id: String,
}

/// `backups_restore`'s input.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct RestoreParams {
    /// The instance's id (from `instances_list`).
    pub instance_id: String,
    /// The backup run to restore from — the newest successful one
    /// (find it with `backups_status`).
    pub backup_run_id: String,
}

/// The wallet reads' input — the org id `whoami` reports.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct OrgParams {
    /// The organization's id (from `whoami`).
    pub organization_id: String,
}

/// `terraform_import_bundle`'s input — the org whose live estate to
/// render. `whoami` lists every membership's slug and id.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct TerraformImportParams {
    /// The organization's slug or id (from `whoami`).
    pub organization: String,
    /// The platform origin to pin in `versions.tf`, e.g.
    /// `https://staging.fluxvale.com`. Omit for production (the
    /// provider's default). The server's upstream URL may be an
    /// in-cluster service name, so it is not used implicitly.
    pub api_url: Option<String>,
}

/// `wallet_ledger`'s input.
#[derive(Debug, serde::Deserialize, schemars::JsonSchema)]
pub(crate) struct LedgerParams {
    /// The organization's id (from `whoami`).
    pub organization_id: String,
    /// The previous response's `next_cursor`, to page.
    pub cursor: Option<String>,
    /// The page size (1-100; 25 by default).
    pub limit: Option<u32>,
}

#[tool_router]
impl FluxValeMcp {
    pub(crate) fn new(api_base_url: Arc<str>) -> Self {
        Self {
            api_base_url,
            tool_router: Self::tool_router(),
        }
    }

    /// The request's own bearer, lifted by the middleware (rmcp's
    /// documented pattern: the injected HTTP parts carry axum
    /// extensions). Per-request by design — the server stores nothing.
    fn token(&self, context: &RequestContext<RoleServer>) -> Result<Token, ErrorData> {
        let parts = context.extensions.get::<axum::http::request::Parts>();
        let auth =
            parts.and_then(|parts| parts.extensions.get::<McpAuth>().map(|auth| &auth.token));
        token_from_parts(parts, auth)
    }

    /// The OAuth scope list the middleware cached, `None` for the
    /// legacy PAT path (whose handlers keep their existing `/me` gates).
    fn scopes(
        &self,
        context: &RequestContext<RoleServer>,
    ) -> Result<Option<Vec<String>>, ErrorData> {
        context
            .extensions
            .get::<axum::http::request::Parts>()
            .and_then(|parts| parts.extensions.get::<McpAuth>())
            .map(|auth| auth.scopes.clone())
            .ok_or_else(|| auth_error("no bearer token in the request context".to_string()))
    }

    #[tool(
        description = "The identity this token carries: user id, email, platform \
role, username, and the organizations the user belongs to (id, slug and \
name each). Use it first to see who you are and to learn the ids the \
other tools take.",
        annotations(read_only_hint = true)
    )]
    async fn whoami(
        &self,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::whoami(self.api_base_url.clone(), token).await)
    }

    #[tool(
        description = "Create a team organization with you as its owner: `name` and \
`slug` (lowercase letters, digits, hyphens; at most 39 characters). The \
platform's reserved words (www, app, api, admin, docs, billing, settings, \
organizations, …) refuse, and the per-user org cap applies. Returns the \
new org's id, slug and name — the values `instances_deploy` and \
`onboarding_status` take as `organization`.",
        annotations(destructive_hint = false)
    )]
    async fn organizations_create(
        &self,
        Parameters(OrganizationCreateParams { name, slug }): Parameters<OrganizationCreateParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::organizations_create(self.api_base_url.clone(), token, name, slug).await,
        )
    }

    #[tool(
        description = "Where this account stands right now, composed from reads: the \
identity (email, verified), every organization (id/slug/name), the chosen \
org's wallet balance and runway, the instance count, and the next step — \
`choose_org` (several orgs, none named), `fund` (the org wallet has no \
balance), `deploy` (no instances yet), or `connect_domain` (deployed); \
`funding_url` is the chosen org's own top-up page. \
Pass `organization` (id or slug) to report on one; omit to fall back to \
your sole organization. No new state is written.",
        annotations(read_only_hint = true)
    )]
    async fn onboarding_status(
        &self,
        Parameters(OnboardingParams { organization }): Parameters<OnboardingParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::onboarding_status(self.api_base_url.clone(), token, organization).await,
        )
    }

    #[tool(
        description = "The deployable app catalog: one entry per app — id, name, \
slug, tagline, description, icon/source/docs URLs, file-access flag, \
category id. Slugs from here are what `apps_show` takes.",
        annotations(read_only_hint = true)
    )]
    async fn apps_list(
        &self,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::apps_list(self.api_base_url.clone(), token).await)
    }

    #[tool(
        description = "One catalog app by its URL slug: the marketing fields, `versions` \
(each with the default CPU/memory/storage allocation and `monthly_cents`, \
the recommended running rate — quote that before deploying), and \
`version`, the newest version's agent manual: `configurable_env_vars` \
(each key is the env name; label, description, type, required, secret and \
the catalog default — never an instance's value), the `first_run` contract \
(pattern, guaranteed env, forbidden keys, guidance), bundled \
`backing_services`, the OIDC wiring env names, and the server-computed \
default-size monthly and stopped price. Get the slug from `apps_list`. \
Errors when no app carries the slug.",
        annotations(read_only_hint = true)
    )]
    async fn apps_show(
        &self,
        Parameters(AppsShowParams { slug }): Parameters<AppsShowParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::apps_show(self.api_base_url.clone(), token, slug).await)
    }

    #[tool(
        description = "Price any allocation before you deploy it: cpu (CPU cores as a \
decimal string, e.g. \"0.5\"), memory_mb, and storage_gb in, the monthly \
and stopped rates out — monthly_cents/stopped_monthly_cents plus the \
display strings. The platform computes the cents through the ledger's \
own pricing operation: a custom allocation prices by the same curve \
the ledger charges, while a deploy at the app's recommended size \
bills the manual's default-size quote (a size row an admin reprice \
can move independently). The app manual \
(`apps_show`) already carries the newest version's default-size quote; \
use this for custom sizes.",
        annotations(read_only_hint = true)
    )]
    async fn pricing_quote(
        &self,
        Parameters(PricingQuoteParams {
            cpu,
            memory_mb,
            storage_gb,
        }): Parameters<PricingQuoteParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::pricing_quote(self.api_base_url.clone(), token, cpu, memory_mb, storage_gb)
                .await,
        )
    }

    #[tool(
        description = "Your instances: one entry per deployed app — id, name, slug, \
namespace, lifecycle status, exposure, always-on flag, deployed-at. Pass \
`organization` (id or slug) to list just that org's instances; omit for \
every instance you can see. The ids are what `instances_status` takes.",
        annotations(read_only_hint = true)
    )]
    async fn instances_list(
        &self,
        Parameters(InstanceListParams { organization }): Parameters<InstanceListParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::instances_list(self.api_base_url.clone(), token, organization).await)
    }

    #[tool(
        description = "One instance's full detail by id: lifecycle status, exposure, \
allocation (cpu/memory/storage), image, port, healthcheck path, \
file-access flag, deployed-at. Get the id from `instances_list`. Omit \
the id to get the verbose list of all your instances instead. Errors \
when the id is not one of your instances.",
        annotations(read_only_hint = true)
    )]
    async fn instances_status(
        &self,
        Parameters(InstanceStatusParams { id }): Parameters<InstanceStatusParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::instances_status(self.api_base_url.clone(), token, id).await)
    }

    #[tool(
        description = "Render a Terraform import scaffold for an organization: \
versions.tf, imports.tf (one import block per live instance, backup \
setting, access gateway, custom domain, and PocketID SSO wiring), and \
README.md with the adoption steps. Read-only — returns the file \
contents and writes nothing. Addresses come from slugs/names; the \
resource bodies are left to `tofu plan -generate-config-out`. Pass \
`api_url` for a non-production platform (e.g. staging); omit it for \
production.",
        annotations(read_only_hint = true)
    )]
    async fn terraform_import_bundle(
        &self,
        Parameters(TerraformImportParams {
            organization,
            api_url,
        }): Parameters<TerraformImportParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::terraform_import_bundle(
                self.api_base_url.clone(),
                token,
                organization,
                api_url,
            )
            .await,
        )
    }

    #[tool(
        description = "The organization's access gateway: `action` is `status` (the \
default), `attach`, or `detach`. Status returns the gateway row (state, \
hostname, tailnet domain, price). Attach pairs a private instance to the \
gateway and returns the pairing row; detach unpairs it (idempotent) and \
returns the detach result. Both pairing actions carry the gateway's \
re-read status, with any status-read failure in `status_error` beside \
the committed result. The org resolves by id or slug, or falls back to a \
sole membership. Reads need `gateways:read`; attach/detach need \
`gateways:write` — the platform's 403 names the missing scope.",
        annotations(destructive_hint = false)
    )]
    async fn gateway(
        &self,
        Parameters(GatewayParams {
            action,
            organization,
            instance_id,
        }): Parameters<GatewayParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::gateway(
                self.api_base_url.clone(),
                token,
                action.unwrap_or(upstream::GatewayAction::Status),
                organization,
                instance_id,
            )
            .await,
        )
    }

    #[tool(
        description = "Custom domains for the org, serving on both planes: a public \
instance's custom address serves on the public internet (one proxied \
Cloudflare host record at the platform origin), a private instance's on \
the tailnet through the gateway's claim. `action` is \
`list` (the default), `create`, `verify`, or `delete`. Create registers \
a domain (pending until certificate issuance); verify re-reads one \
domain's state (issuance is the only verifier and this action triggers \
nothing); delete removes the row (the server refuses a domain still \
serving hostnames). Every row carries `live` (an address under the \
domain serves right now — a public instance's address on the public \
internet, or an attached private instance's on the tailnet through the \
gateway's active claim), \
`healthy` (the certificate/registration is untroubled — `live` is what \
says it serves), and a machine-readable `serving.reason_code`: `platform`, \
`pending`, `failed`, `needs_attention`, `suspended`, `no_gateway`, \
`no_api_token`, `unclaimed`, `claimed`, `public_serving`, \
`no_serving_addresses`, `gateway_not_serving`, \
`removed`, or `unknown`. `no_serving_addresses` means the domain is \
verified and claimed but no instance holds a live address under it \
yet — the next step is to add an address on an instance. \
A domain whose addresses are all private is never reported live \
without the claim — claiming is not a self-serve surface yet; \
`needs_attention` is live while either plane carries it (the cert \
still serves, `healthy` stays false). \
A gateway status-read failure rides as `serving_error` and never hides \
a committed registration. Verify/delete act by id; `organization` is \
only for list/create. Reads need `gateways:read`; create/delete need \
`gateways:write`.",
        annotations(destructive_hint = false)
    )]
    async fn custom_domain(
        &self,
        Parameters(CustomDomainParams {
            action,
            organization,
            id,
            domain,
        }): Parameters<CustomDomainParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::custom_domain(
                self.api_base_url.clone(),
                token,
                action.unwrap_or(upstream::CustomDomainAction::List),
                organization,
                id,
                domain,
            )
            .await,
        )
    }

    #[tool(
        description = "An instance's Pocket ID sign-in wiring: `action` is `status` (the \
default) or `connect`. Connect takes `instance_id` and the org's \
Pocket ID instance id (`pocket_id_instance_id`) and mints the OIDC \
client + env wiring, then reads the durable wiring row back. The \
committed connect row is the answer even when the read-back fails — a \
non-404 failure rides as `status_error` beside it (a 404 is an invisible \
row, not an error), and a retry would re-mint. \
Status answers `wired: false` for an unwired instance after proving the \
instance is visible. Identifier fields only — client id, secret id, \
timestamps. The minted client secret lives in the instance's env and is \
never returned or logged by this tool. Needs `instances:read` for \
status; connect is an `instances:write` call.",
        annotations(destructive_hint = false)
    )]
    async fn sso(
        &self,
        Parameters(SsoParams {
            action,
            instance_id,
            pocket_id_instance_id,
        }): Parameters<SsoParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::sso(
                self.api_base_url.clone(),
                token,
                action.unwrap_or(upstream::SsoAction::Status),
                instance_id,
                pocket_id_instance_id,
            )
            .await,
        )
    }

    #[tool(
        description = "Deploy an app as a new instance: resolves the app by its URL slug \
(from `apps_list`), picks the newest version (or the exact version id \
you pass), creates the instance, and enqueues the deploy. You name \
the instance (required); cpu/memory_mb/storage_gb optionally override \
the version's defaults, and `env` sets env vars at create (values are \
write-only — never echoed or logged). `organization` (id or slug from \
`whoami`) picks the org; omit only when the account has a sole \
organization — several memberships without a name refuse, listing them. \
The org wallet must be funded — a 403 refuses until it is; \
`onboarding_status` returns that org's `funding_url`. NOT \
idempotent: every call deploys a new instance.",
        annotations(destructive_hint = false)
    )]
    async fn instances_deploy(
        &self,
        Parameters(DeployParams {
            app,
            name,
            cpu,
            memory_mb,
            storage_gb,
            version,
            env,
            organization,
        }): Parameters<DeployParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::instances_deploy(
                self.api_base_url.clone(),
                token,
                upstream::DeployWire {
                    app,
                    name,
                    cpu,
                    memory_mb,
                    storage_gb,
                    version,
                    env,
                    organization,
                },
            )
            .await,
        )
    }

    #[tool(
        description = "Merge env vars on an existing instance: `set` adds or replaces \
keys, `remove` deletes them, and everything else stays. Values are \
write-only — the response and this server never echo them. A deployed \
instance gets the change in place (a running app rolls once); \
platform-managed keys refuse with their names. Use this instead of \
destroy-and-redeploy when an app needs a new credential or setting.",
        annotations(destructive_hint = false)
    )]
    async fn instances_configure(
        &self,
        Parameters(ConfigureEnvParams { id, set, remove }): Parameters<ConfigureEnvParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::instances_configure(self.api_base_url.clone(), token, id, set, remove).await,
        )
    }

    #[tool(
        description = "Stop an instance — scale its app to zero (the pause). The running \
rate stops accruing; storage keeps accruing (the volume persists). \
Refuses unless the instance is running. Reverse with `instances_start`.",
        annotations(destructive_hint = false)
    )]
    async fn instances_stop(
        &self,
        Parameters(InstanceIdParams { id }): Parameters<InstanceIdParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::instances_lifecycle(self.api_base_url.clone(), token, id, "stop").await,
        )
    }

    #[tool(
        description = "Start a stopped or sleeping instance back up — lands starting, and \
the reconciler confirms readiness. Needs a positive wallet balance \
(the funded gate's 403 names the top-up path). The app bills hourly \
once running.",
        annotations(destructive_hint = false)
    )]
    async fn instances_start(
        &self,
        Parameters(InstanceIdParams { id }): Parameters<InstanceIdParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::instances_lifecycle(self.api_base_url.clone(), token, id, "start").await,
        )
    }

    #[tool(
        description = "Restart an instance's app in place. The old pod is replaced one at \
a time within the existing quota, so expect a few seconds of \
unavailability and no stop or start. Nothing is charged. \
Refuses unless the instance is running.",
        annotations(destructive_hint = false)
    )]
    async fn instances_restart(
        &self,
        Parameters(InstanceIdParams { id }): Parameters<InstanceIdParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::instances_lifecycle(self.api_base_url.clone(), token, id, "restart").await,
        )
    }

    #[tool(
        description = "Resize an instance in place (the stopped-first sequence): a running \
instance is stopped, the new allocation is applied while stopped, then \
the instance is started again. Pass at least one of `cpu` (decimal \
string, e.g. \"2\"), `memory_mb`, `storage_gb`; omitted dimensions keep \
the current value. CPU and memory move both ways; storage only grows. \
The response carries the step reached, the instance's actual state, the \
previous/new allocation, and the platform's price quote (USD, monthly, \
billed hourly). A resize failure restarts the instance only when this \
call stopped it and reports both the failure and the final state \
(isError true, `ok: false`, `step`, `steps`); an already-stopped row \
stays exactly as it was. Never a silently stranded instance this call \
stopped. Only running/stopped rows resize; a no-op allocation or a \
storage shrink is refused before anything is stopped, and a sleeping \
row must be woken with `instances_start` (wait for running) first.",
        annotations(destructive_hint = false)
    )]
    async fn instances_resize(
        &self,
        Parameters(ResizeParams {
            id,
            cpu,
            memory_mb,
            storage_gb,
        }): Parameters<ResizeParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        resize_result(
            upstream::instances_resize(
                self.api_base_url.clone(),
                token,
                id,
                cpu,
                memory_mb,
                storage_gb,
            )
            .await,
        )
    }

    #[tool(
        description = "DESTROY an instance: deletes the volume data and tears down all its \
Kubernetes resources, and the row goes with them. Asks first — the \
call returns a confirm question naming the instance, and the teardown \
only starts after a \"yes\". On a client that cannot confirm (no \
elicitation support) the tool refuses without touching anything — use \
the panel instead.",
        annotations(destructive_hint = true)
    )]
    async fn instances_destroy(
        &self,
        context: RequestContext<RoleServer>,
        Parameters(InstanceIdParams { id }): Parameters<InstanceIdParams>,
        SealedState(sealed): SealedState,
        ConfirmResponses(responses): ConfirmResponses,
    ) -> Result<CallToolResponse, ErrorData> {
        let token = self.token(&context)?;
        let Some(sealed) = sealed else {
            // First round: an incapable client never reaches the
            // question, and the verb never runs.
            if !elicit::confirm_capable(&context) {
                return Ok(text_error(elicit::honest_error("instances_destroy")).into());
            }
            // The scope check lands BEFORE the question (Elixir
            // parity: require_scope before ask_confirm) — a read-only
            // token gets its refusal without a human decision first.
            // The confirm round doesn't re-check: the seal already
            // proves this round passed it.
            let granted = match self.granted_scopes(&context, &token).await {
                Ok(granted) => granted,
                Err(err) => return Err(err),
            };

            if let Err(message) = require_domain_scope(&granted, "instances:write") {
                return Ok(text_error(message).into());
            }
            // Resolve first — the not-found posture surfaces BEFORE
            // the question (the Elixir server's own order).
            let instance = match upstream::instances_status(
                self.api_base_url.clone(),
                token.clone(),
                Some(id.clone()),
            )
            .await
            {
                Ok(row) => row,
                Err(message) => return Ok(text_error(message).into()),
            };
            let name = field(&instance, "name").unwrap_or_else(|| id.clone());
            let slug = field(&instance, "slug").unwrap_or_else(|| id.clone());
            let question =
                format!("destroy instance {name} ({slug}). All data is deleted. Confirm?");
            let pending = elicit::Pending::DestroyInstance { instance_id: id };
            let sealed = match elicit::seal(&token, &pending) {
                Ok(sealed) => sealed,
                Err(message) => return Ok(text_error(message).into()),
            };
            return Ok(elicit::input_required(question, sealed).into());
        };

        // The confirm round: the target that runs is the sealed one —
        // a re-sent confirm cannot steer a different id.
        match elicit::open(&token, &sealed) {
            Ok(elicit::Pending::DestroyInstance { instance_id }) => {
                match elicit::confirm_answer(&responses) {
                    elicit::ConfirmAnswer::Yes => {
                        let row = upstream::instances_destroy(
                            self.api_base_url.clone(),
                            token,
                            instance_id,
                        )
                        .await;
                        Ok(value_or_error(row).into())
                    }
                    elicit::ConfirmAnswer::Cancelled => Ok(text(elicit::CANCELLED).into()),
                }
            }
            Ok(elicit::Pending::RestoreBackup { .. }) => {
                Ok(text_error(elicit::WRONG_TOOL.to_string()).into())
            }
            Err(message) => Ok(text_error(message).into()),
        }
    }

    #[tool(
        description = "Save an instance's backup destination: S3 endpoint, bucket, prefix, \
access key id, retention, enabled — creating the settings row or \
updating the existing one, whichever applies. Identifiers only: the \
secret key and restic password are write-only and live in the \
instance's namespace Secret — set them in the panel, and backups \
cannot run until they exist.",
        annotations(destructive_hint = false)
    )]
    async fn backups_configure(
        &self,
        Parameters(ConfigureBackupsParams {
            instance_id,
            endpoint,
            bucket,
            prefix,
            access_key_id,
            retention_keep,
            enabled,
        }): Parameters<ConfigureBackupsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::backups_configure(
                self.api_base_url.clone(),
                token,
                upstream::ConfigureBackupWire {
                    instance: instance_id,
                    endpoint,
                    bucket,
                    prefix,
                    access_key_id,
                    retention_keep,
                    enabled,
                },
            )
            .await,
        )
    }

    #[tool(
        description = "An instance's backup state: the settings row (or null when backups \
aren't configured) plus the latest run (kind, status, snapshot id, \
error summary, timestamps). Errors when the instance is not one of \
yours.",
        annotations(read_only_hint = true)
    )]
    async fn backups_status(
        &self,
        Parameters(BackupInstanceParams { instance_id }): Parameters<BackupInstanceParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::backups_status(self.api_base_url.clone(), token, instance_id).await)
    }

    #[tool(
        description = "Run a backup now: one snapshot to the instance's configured \
destination. Needs backups configured and enabled, the app deployed, \
no run already in flight, and a positive wallet balance — refusals \
surface the operation's own words. Returns the run row (it starts \
running; `backups_status` tracks the finish).",
        annotations(destructive_hint = false)
    )]
    async fn backups_run(
        &self,
        Parameters(BackupInstanceParams { instance_id }): Parameters<BackupInstanceParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(upstream::backups_run(self.api_base_url.clone(), token, instance_id).await)
    }

    #[tool(
        description = "RESTORE an instance's volume from a backup run — OVERWRITES the \
current volume state with the snapshot's. The run must be the newest \
successful backup. Asks first: the call returns a confirm question \
naming the run and the instance, and the restore only starts after a \
\"yes\". On a client that cannot confirm (no elicitation support) the \
tool refuses without touching anything — use the panel instead.",
        annotations(destructive_hint = true)
    )]
    async fn backups_restore(
        &self,
        context: RequestContext<RoleServer>,
        Parameters(RestoreParams {
            instance_id,
            backup_run_id,
        }): Parameters<RestoreParams>,
        SealedState(sealed): SealedState,
        ConfirmResponses(responses): ConfirmResponses,
    ) -> Result<CallToolResponse, ErrorData> {
        let token = self.token(&context)?;
        // The uuid fence (the Elixir schema's own pattern): a garbage
        // run id refuses BEFORE the question — a confirm round trip
        // for an unrestorable id is wasted work for the human.
        if !elicit::valid_run_id(&backup_run_id) {
            return Ok(text_error(format!(
                "invalid backup_run_id {backup_run_id}: must be a backup run id (a uuid, from backups_status)"
            ))
            .into());
        }
        let Some(sealed) = sealed else {
            if !elicit::confirm_capable(&context) {
                return Ok(text_error(elicit::honest_error("backups_restore")).into());
            }
            // The scope check before the question (Elixir parity:
            // require_scope before ask_confirm); the confirm round
            // doesn't re-check.
            let granted = match self.granted_scopes(&context, &token).await {
                Ok(granted) => granted,
                Err(err) => return Err(err),
            };

            if let Err(message) = require_domain_scope(&granted, "backups:write") {
                return Ok(text_error(message).into());
            }
            let instance = match upstream::instances_status(
                self.api_base_url.clone(),
                token.clone(),
                Some(instance_id.clone()),
            )
            .await
            {
                Ok(row) => row,
                Err(message) => return Ok(text_error(message).into()),
            };
            let name = field(&instance, "name").unwrap_or_else(|| instance_id.clone());
            let slug = field(&instance, "slug").unwrap_or_else(|| instance_id.clone());
            let question = format!(
                "restore snapshot {backup_run_id} onto instance {name} ({slug}). \
                 The current volume state is OVERWRITTEN. Confirm?"
            );
            let pending = elicit::Pending::RestoreBackup {
                instance_id,
                backup_run_id,
            };
            let sealed = match elicit::seal(&token, &pending) {
                Ok(sealed) => sealed,
                Err(message) => return Ok(text_error(message).into()),
            };
            return Ok(elicit::input_required(question, sealed).into());
        };

        match elicit::open(&token, &sealed) {
            Ok(elicit::Pending::RestoreBackup {
                instance_id,
                backup_run_id,
            }) => match elicit::confirm_answer(&responses) {
                elicit::ConfirmAnswer::Yes => {
                    let row = upstream::backups_restore(
                        self.api_base_url.clone(),
                        token,
                        instance_id,
                        backup_run_id,
                    )
                    .await;
                    Ok(value_or_error(row).into())
                }
                elicit::ConfirmAnswer::Cancelled => Ok(text(elicit::CANCELLED).into()),
            },
            Ok(elicit::Pending::DestroyInstance { .. }) => {
                Ok(text_error(elicit::WRONG_TOOL.to_string()).into())
            }
            Err(message) => Ok(text_error(message).into()),
        }
    }

    #[tool(
        description = "The organization's wallet: balance in whole cents, the paywall \
waiver flag. Takes the organization id `whoami` reports.",
        annotations(read_only_hint = true)
    )]
    async fn wallet_balance(
        &self,
        Parameters(OrgParams { organization_id }): Parameters<OrgParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::wallet_balance(self.api_base_url.clone(), token, organization_id).await,
        )
    }

    #[tool(
        description = "The organization's wallet runway projection: the balance, the current \
burn rate (micro-cents per hour), and the hours left at that rate — \
the string \"infinity\" when nothing accrues. Takes the organization \
id `whoami` reports.",
        annotations(read_only_hint = true)
    )]
    async fn wallet_runway(
        &self,
        Parameters(OrgParams { organization_id }): Parameters<OrgParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::wallet_runway(self.api_base_url.clone(), token, organization_id).await,
        )
    }

    #[tool(
        description = "The organization's ledger history, newest first, one entry per \
credit/debit: signed amount in whole cents, type, reason, the tax \
facts. Keyset-paginated: while a next page exists the answer carries \
`next_cursor` — pass it as `cursor` to page. Takes the organization \
id `whoami` reports.",
        annotations(read_only_hint = true)
    )]
    async fn wallet_ledger(
        &self,
        Parameters(LedgerParams {
            organization_id,
            cursor,
            limit,
        }): Parameters<LedgerParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let token = self.token(&context)?;
        tool_result(
            upstream::wallet_ledger(
                self.api_base_url.clone(),
                token,
                organization_id,
                cursor,
                limit,
            )
            .await,
        )
    }

    #[tool(
        description = "The panel's top-up URL for the org wallet — hand it to the human. \
No API call is made; the tool is a pointer, not a verb. Any live \
token may call it.",
        annotations(read_only_hint = true)
    )]
    async fn topup(
        &self,
        _context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        tool_result(Ok(
            serde_json::json!({ "url": upstream::topup_url(&self.api_base_url) }),
        ))
    }
}

/// [`FluxValeMcp::token`]'s arms, pure over the pieces the transport
/// hands the handler. The None arms are defense in depth — the
/// middleware guarantees both in the served shape.
fn token_from_parts(
    parts: Option<&axum::http::request::Parts>,
    auth: Option<&Token>,
) -> Result<Token, ErrorData> {
    parts.ok_or_else(|| {
        ErrorData::internal_error(
            "no HTTP context on the request — the bearer middleware did not run",
            None,
        )
    })?;
    auth.cloned().ok_or_else(|| {
        auth_error(
            "no bearer token on the request — configure this MCP \
             server's Authorization header"
                .to_string(),
        )
    })
}

/// A read's row(s) as structured content; any upstream refusal is a
/// TOOL error carrying the message verbatim — never a protocol error,
/// never scrubbed.
fn tool_result(row: Result<serde_json::Value, String>) -> Result<CallToolResult, ErrorData> {
    Ok(value_or_error(row))
}

/// The resize's answer: a partial failure still carries its structured
/// state (`step`, `steps`, the actual instance), but `isError` must
/// say failure — a client keying off the flag must not read a failed
/// sequence as a success.
fn resize_result(row: Result<Value, String>) -> Result<CallToolResult, ErrorData> {
    match row {
        Ok(value) if value.get("ok").and_then(Value::as_bool) == Some(false) => {
            Ok(CallToolResult::structured_error(value))
        }
        other => tool_result(other),
    }
}

/// [`tool_result`]'s two arms as a bare result — the gated verbs'
/// final answers (they return `CallToolResponse`).
fn value_or_error(row: Result<Value, String>) -> CallToolResult {
    match row {
        Ok(value) => CallToolResult::structured(value),
        Err(message) => CallToolResult::error(vec![ContentBlock::text(message)]),
    }
}

/// A one-line text success (the cancelled arm's answer).
fn text(message: &str) -> CallToolResult {
    CallToolResult::success(vec![ContentBlock::text(message)])
}

/// A one-line TOOL error (the honest no-capability refusal, the seal
/// refusals) — same shape as [`value_or_error`]'s Err arm.
fn text_error(message: String) -> CallToolResult {
    CallToolResult::error(vec![ContentBlock::text(message)])
}

/// A string field off a flat row — the confirm question names the
/// target by its own fields (name/slug), never the bare id.
fn field(row: &Value, name: &str) -> Option<String> {
    row.get(name).and_then(Value::as_str).map(str::to_owned)
}

/// The destructive pair's first-round scope check: /me's exact scope
/// list (one read) against the domain's write scope. A read-only
/// token gets the scope refusal BEFORE the human decision — the
/// Elixir server's order (require_scope before ask_confirm). The
/// refusal copy is its line too; anything /me itself fails with
/// surfaces as-is.
impl FluxValeMcp {
    /// The destructive verbs' pre-check source: the cached OAuth scopes
    /// or, for a PAT, the existing `/me` read.
    async fn granted_scopes(
        &self,
        context: &RequestContext<RoleServer>,
        token: &Token,
    ) -> Result<Vec<String>, ErrorData> {
        match self.scopes(context)? {
            Some(scopes) => Ok(scopes),
            // PAT path: the /me failure keeps its own words — a 401 is
            // auth, a 5xx is upstream. Never a false "lacks scope".
            None => upstream::me_scopes(self.api_base_url.clone(), token.clone())
                .await
                .map_err(|err| match err {
                    upstream::ScopeError::Auth(message) => auth_error(message),
                    upstream::ScopeError::Shape(message) => {
                        ErrorData::internal_error(message, None)
                    }
                    upstream::ScopeError::Upstream(message) => upstream_error(message),
                }),
        }
    }
}

fn require_domain_scope(granted: &[String], required: &'static str) -> Result<(), String> {
    if scopes::grants(granted, required) {
        Ok(())
    } else {
        Err(format!("this token lacks the {required} scope"))
    }
}

/// Upstream is transiently unusable (429, 5xx, transport) — a protocol
/// error, verbatim line inside, no retries.
fn upstream_error(message: String) -> ErrorData {
    ErrorData::internal_error(format!("the FluxVale API is unavailable: {message}"), None)
}

/// The PAT path's /me gate (initialize and discover): 401/403 are AUTH —
/// the client must reconfigure its token; anything else is upstream,
/// verbatim. OAuth tokens are validated by the middleware instead.
fn gate_error(err: fluxvale_api::ApiError) -> ErrorData {
    match err {
        err @ (fluxvale_api::ApiError::Unauthorized | fluxvale_api::ApiError::Forbidden(_)) => {
            auth_error(err.to_string())
        }
        other => upstream_error(other.to_string()),
    }
}

/// The protocol-level authentication error: the client must
/// reconfigure its token. The API's own words ride inside.
fn auth_error(message: String) -> ErrorData {
    ErrorData::new(
        ErrorCode::INVALID_REQUEST,
        Cow::Owned(format!("authentication failed: {message}")),
        None,
    )
}

#[tool_handler]
impl ServerHandler for FluxValeMcp {
    fn get_info(&self) -> ServerConfig {
        let mut info = InitializeResult::new(ServerCapabilities::builder().enable_tools().build());
        info.server_info = rmcp::model::Implementation::new("FluxVale", env!("CARGO_PKG_VERSION"));
        info.instructions = Some(INSTRUCTIONS.to_string());
        info
    }

    /// The initialize gate: GET /me with the request's bearer. 401/403
    /// refuse the protocol handshake — the client must reconfigure its
    /// token. Anything else surfaces verbatim. (The handshake revs'
    /// entry point; the 2026-07-28 flow's is [`Self::discover`].)
    async fn initialize(
        &self,
        request: InitializeRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<InitializeResult, ErrorData> {
        let token = self.token(&context)?;

        if self.scopes(&context)?.is_none() {
            upstream::check_me(self.api_base_url.clone(), token)
                .await
                .map_err(gate_error)?;
        }

        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    /// The discovery answer — the 2026-07-28 rev's handshake
    /// replacement. The middleware already proved the bearer against
    /// /me before this server answered anything.
    async fn discover(
        &self,
        context: RequestContext<RoleServer>,
    ) -> Result<DiscoverResult, ErrorData> {
        let token = self.token(&context)?;

        if self.scopes(&context)?.is_none() {
            upstream::check_me(self.api_base_url.clone(), token)
                .await
                .map_err(gate_error)?;
        }

        Ok(DiscoverResult::from_server_info(
            self.supported_protocol_versions().into_owned(),
            self.get_info(),
        ))
    }

    /// The scope filter (the settled decision): /me fresh on EVERY
    /// tools/list — no caching; the stateless posture makes every
    /// request independent anyway. W2b's swap: the calling token's
    /// EXACT scope list (`meta.scopes`, #585) is the coverage — one
    /// upstream read, down from W2a's three boundary probes (the
    /// write domains were never probeable). The platform's own 403s
    /// are the real enforcement; this list is what the token may call.
    async fn list_tools(
        &self,
        _request: Option<PaginatedRequestParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, ErrorData> {
        let token = self.token(&context)?;

        let granted = match self.scopes(&context)? {
            Some(scopes) => scopes,
            None => upstream::me_scopes(self.api_base_url.clone(), token)
                .await
                .map_err(|err| match err {
                    upstream::ScopeError::Auth(message) => auth_error(message),
                    upstream::ScopeError::Shape(message) => {
                        ErrorData::internal_error(message, None)
                    }
                    upstream::ScopeError::Upstream(message) => upstream_error(message),
                })?,
        };

        let tools: Vec<Tool> = self
            .tool_router
            .list_all()
            .into_iter()
            .filter(|tool| scopes::tool_visible(&tool.name, &granted))
            .collect();
        Ok(ListToolsResult::with_all_items(tools))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testapi::{self, CannedApi};
    use axum::{Router, body::Body, http::Method, http::Request, http::StatusCode};
    use serde_json::{Value, json};
    use tower::ServiceExt;

    /// A bare `http::request::Parts` (no transport needed).
    fn bare_parts() -> axum::http::request::Parts {
        axum::http::Request::builder()
            .body(())
            .unwrap()
            .into_parts()
            .0
    }

    #[test]
    fn the_token_arms_refuse_without_the_transport_guarantees() {
        // No HTTP context at all — the middleware never ran.
        let err = token_from_parts(None, None).unwrap_err();
        assert_eq!(err.code, ErrorCode::INTERNAL_ERROR);
        assert!(err.message.contains("no HTTP context"), "err: {err}");

        // A request context, but no credential in it — the shape that
        // would mean the middleware was bypassed.
        let parts = bare_parts();
        let err = token_from_parts(Some(&parts), None).unwrap_err();
        assert_eq!(err.code, ErrorCode::INVALID_REQUEST);
        assert!(err.message.contains("no bearer token"), "err: {err}");

        // The served shape: both present.
        let token = token_from_parts(Some(&parts), Some(&Token::new("fvpat_t"))).unwrap();
        assert_eq!(token.expose(), "fvpat_t");
    }

    const PAT_FULL: &str = "fvpat_full_scope";
    const PAT_CATALOG: &str = "fvpat_catalog_only";
    const PAT_DEAD: &str = "fvpat_revoked";

    // ---- drivers: a JSON-RPC POST through the real router

    fn app(server: &CannedApi) -> Router {
        crate::build_router(&server.base_url, &[])
    }

    async fn mcp(app: &Router, body: Value, bearer: Option<&str>) -> (StatusCode, Value) {
        let method = body["method"].as_str().unwrap_or_default().to_string();
        // The header must agree with the body's own per-request version
        // when one rides _meta (rmcp's mismatch check).
        let version = body["params"]["_meta"]["io.modelcontextprotocol/protocolVersion"]
            .as_str()
            .unwrap_or("2025-11-25")
            .to_string();
        let mut builder = Request::builder()
            .method(Method::POST)
            .uri("/mcp")
            // rmcp's DNS-rebinding guard validates the Host header
            // (loopback allowlist default) — real clients always send
            // one; the router oneshot doesn't, so name it here.
            .header("host", "localhost:4600")
            .header("content-type", "application/json")
            .header("accept", "application/json, text/event-stream")
            // The standard headers naming the method (SEP-2243); the
            // per-request protocol version header names a handshake
            // rev, so no per-request _meta is demanded of these. On
            // the stateless rev a tools/call also names its tool
            // (Mcp-Name is REQUIRED there, validated against the body).
            .header("mcp-protocol-version", version)
            .header("mcp-method", method.clone());
        if method == "tools/call"
            && let Some(name) = body["params"]["name"].as_str()
        {
            builder = builder.header("mcp-name", name);
        }
        if let Some(bearer) = bearer {
            builder = builder.header("authorization", format!("Bearer {bearer}"));
        }
        let request = builder.body(Body::from(body.to_string())).unwrap();
        let response = app.clone().oneshot(request).await.unwrap();
        let status = response.status();
        let bytes = http_body_util::BodyExt::collect(response.into_body())
            .await
            .unwrap()
            .to_bytes();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    async fn initialize(app: &Router, bearer: &str) -> (StatusCode, Value) {
        initialize_at(app, bearer, "2025-11-25").await
    }

    async fn initialize_at(app: &Router, bearer: &str, version: &str) -> (StatusCode, Value) {
        // A handshake-rev client: the version rides the BODY (no
        // per-request protocol header — that's the 2026-07-28 shape).
        let mut builder = Request::builder()
            .method(Method::POST)
            .uri("/mcp")
            .header("host", "localhost:4600")
            .header("content-type", "application/json")
            .header("accept", "application/json, text/event-stream")
            .header("mcp-method", "initialize");
        builder = builder.header("authorization", format!("Bearer {bearer}"));
        let request = builder
            .body(Body::from(
                json!({
                    "jsonrpc": "2.0", "id": 1, "method": "initialize",
                    "params": {
                        "protocolVersion": version,
                        "capabilities": {},
                        "clientInfo": {"name": "w2a-test", "version": "0.0.0"}
                    }
                })
                .to_string(),
            ))
            .unwrap();
        let response = app.clone().oneshot(request).await.unwrap();
        let status = response.status();
        let bytes = http_body_util::BodyExt::collect(response.into_body())
            .await
            .unwrap()
            .to_bytes();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    /// The 2026-07-28 flow's discovery POST: server/discover with the
    /// standard header naming its method (SEP-2243 validation).
    async fn discover(app: &Router, bearer: Option<&str>) -> (StatusCode, Value) {
        let mut builder = Request::builder()
            .method(Method::POST)
            .uri("/mcp")
            .header("host", "localhost:4600")
            .header("content-type", "application/json")
            .header("accept", "application/json, text/event-stream")
            .header("mcp-protocol-version", "2026-07-28")
            .header("mcp-method", "server/discover");
        if let Some(bearer) = bearer {
            builder = builder.header("authorization", format!("Bearer {bearer}"));
        }
        let request = builder
            .body(Body::from(
                json!({"jsonrpc": "2.0", "id": 1, "method": "server/discover",
                "params": {"_meta": {
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": {}
                }}})
                .to_string(),
            ))
            .unwrap();
        let response = app.clone().oneshot(request).await.unwrap();
        let status = response.status();
        let bytes = http_body_util::BodyExt::collect(response.into_body())
            .await
            .unwrap()
            .to_bytes();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    async fn tools_list(app: &Router, bearer: &str) -> (StatusCode, Value) {
        mcp(
            app,
            json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
            Some(bearer),
        )
        .await
    }

    async fn tools_call(
        app: &Router,
        bearer: &str,
        name: &str,
        arguments: Value,
    ) -> (StatusCode, Value) {
        mcp(
            app,
            json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                   "params": {"name": name, "arguments": arguments}}),
            Some(bearer),
        )
        .await
    }

    fn result(body: &Value) -> &Value {
        body.get("result").expect("a JSON-RPC result")
    }

    fn rpc_error(body: &Value) -> (&Value, &Value) {
        let error = body.get("error").expect("a JSON-RPC error");
        (&error["code"], &error["message"])
    }

    fn tool_names(body: &Value) -> Vec<&str> {
        result(body)["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .map(|tool| tool["name"].as_str().expect("tool name"))
            .collect()
    }

    // ---- fixture: the upstream's answer per token

    /// The full-scope grant list every domain's tools need.
    const ALL_SCOPES: [&str; 10] = [
        "catalog:read",
        "instances:read",
        "instances:write",
        "backups:read",
        "backups:write",
        "gateways:read",
        "gateways:write",
        "organizations:read",
        "organizations:write",
        "wallet:read",
    ];

    fn terraform_upstream() -> CannedApi {
        testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/instances?fields[instance]=id,name,slug,organization_id,status",
                200,
                json!({"data": [{
                    "type": "instance", "id": "i1",
                    "attributes": {"name": "web", "slug": "web-a1b2",
                                   "status": "running", "organization_id": "01JORG1"}
                }]})
                .to_string(),
            ),
            (
                "/api/v1/organizations/01JORG1/access-domains",
                200,
                json!({"data": []}).to_string(),
            ),
        ])
    }

    fn full_scope_upstream() -> CannedApi {
        testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/apps", 200, apps_doc()),
            ("/api/v1/apps/wordpress", 200, app_doc()),
            ("/api/v1/apps/1/versions", 200, versions_doc()),
            ("/api/v1/app-versions/v2/quote", 200, quote_doc()),
            (
                "/api/v1/pricing/quote?cpu_cores=0.5&memory_mb=512&storage_gb=10",
                200,
                quote_doc(),
            ),
            ("/api/v1/instances", 200, instances_doc()),
            ("/api/v1/instances/i1", 200, instance_doc()),
            ("/api/v1/instances/i1/stop", 200, instance_doc()),
            ("/api/v1/instances/i1/start", 200, instance_doc()),
        ])
    }

    /// /me's document for a PAT caller — top-level meta.scopes carries
    /// the calling token's exact list (#585's shape).
    fn me_doc(scopes: &[&str]) -> String {
        json!({
            "data": {"type": "user", "id": "01H",
                     "attributes": {"email": "me@example.com",
                                    "platform_role": "user", "username": "me"}},
            "meta": {
                "scopes": scopes,
                "resource": "http://localhost:4600/mcp"
            }
        })
        .to_string()
    }

    /// The tools a token's scope list leaves visible, in tools/list
    /// order (rmcp sorts by name) — the filter's whole matrix.
    async fn listed_tools(server: &CannedApi, bearer: &str) -> Vec<String> {
        let (_, body) = tools_list(&app(server), bearer).await;
        tool_names(&body).into_iter().map(str::to_owned).collect()
    }

    fn orgs_doc() -> String {
        json!({"data": [
            {"type": "organization", "id": "01JORG1",
             "attributes": {"slug": "personal", "name": "Personal"}}
        ]})
        .to_string()
    }

    fn apps_doc() -> String {
        json!({"data": [
            {"type": "app", "id": "1", "attributes": {"name": "WordPress", "slug": "wordpress"}},
            {"type": "app", "id": "2", "attributes": {"name": "Kavita", "slug": "kavita"}}
        ]})
        .to_string()
    }

    fn app_doc() -> String {
        json!({"data": {"type": "app", "id": "1",
                        "attributes": {"name": "WordPress", "slug": "wordpress",
                                       "tagline": "Blogging", "file_access": true}}})
        .to_string()
    }

    fn instances_doc() -> String {
        json!({"data": [
            {"type": "instance", "id": "i1",
             "attributes": {"name": "web", "slug": "web-a1b2", "status": "running",
                            "always_on": true, "deployed_at": "2026-11-04T21:00:00Z"}}
        ]})
        .to_string()
    }

    fn instance_doc() -> String {
        json!({"data": {"type": "instance", "id": "i1",
                        "attributes": {"name": "web", "slug": "web-a1b2",
                                       "status": "running", "cpu_cores": "0.5"}}})
        .to_string()
    }

    // ---- initialize

    #[tokio::test]
    async fn initialize_with_a_live_token_negotiates_the_newest_handshake_rev() {
        let server = full_scope_upstream();
        let (status, body) = initialize(&app(&server), PAT_FULL).await;
        assert_eq!(status, StatusCode::OK);
        let result = result(&body);
        // The newest rev that still has an initialize handshake (the
        // 2026-07-28 rev replaced the handshake with server/discover).
        assert_eq!(result["protocolVersion"], "2025-11-25");
        assert_eq!(result["serverInfo"]["name"], "FluxVale");
        assert_eq!(result["serverInfo"]["version"], env!("CARGO_PKG_VERSION"));
        assert!(result["capabilities"]["tools"].is_object());
        // The gate rode upstream with the request's bearer.
        assert!(
            server
                .head(0)
                .to_lowercase()
                .contains(&format!("authorization: bearer {PAT_FULL}"))
        );
    }

    #[tokio::test]
    async fn the_stateless_discovery_flow_answers_the_gate_too() {
        // The 2026-07-28 rev: server/discover instead of initialize.
        let server = full_scope_upstream();
        let (_, body) = discover(&app(&server), Some(PAT_FULL)).await;
        let result = result(&body);
        // Server info rides the discovery's _meta; the supported
        // versions span the handshake revs and the stateless one.
        assert_eq!(
            result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"],
            "FluxVale"
        );
        assert!(
            result["supportedVersions"]
                .as_array()
                .expect("versions")
                .len()
                > 1
        );

        // And a dead token refuses discovery at the same gate.
        let dead = testapi::serve(&[("/api/v1/me", 401, unauthorized_doc())]);
        let (_, body) = discover(&app(&dead), Some(PAT_DEAD)).await;
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32600);
        assert!(
            message.as_str().unwrap().contains("revoke"),
            "message: {message}"
        );
    }

    #[tokio::test]
    async fn initialize_with_a_revoked_token_is_a_protocol_auth_error() {
        let server = testapi::serve(&[("/api/v1/me", 401, unauthorized_doc())]);
        let (status, body) = initialize(&app(&server), PAT_DEAD).await;
        assert_eq!(status, StatusCode::OK); // protocol-level: HTTP 200, JSON-RPC error
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32600);
        assert!(
            message
                .as_str()
                .unwrap()
                .contains("not signed in or token revoked"),
            "message: {message}"
        );
    }

    #[tokio::test]
    async fn initialize_with_a_forbidden_account_is_a_protocol_auth_error() {
        let server =
            testapi::serve(&[("/api/v1/me", 403, forbidden_doc("this account is refused"))]);
        let (_, body) = initialize(&app(&server), PAT_FULL).await;
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32600);
        assert!(
            message
                .as_str()
                .unwrap()
                .contains("this account is refused"),
            "message: {message}"
        );
    }

    #[tokio::test]
    async fn initialize_against_a_dead_platform_is_a_verbatim_protocol_error() {
        // Not auth — the platform is unreachable. The gate says so,
        // with the transport line inside.
        let app = crate::build_router("http://127.0.0.1:1", &[]);
        let (_, body) = initialize(&app, PAT_FULL).await;
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32603);
        assert!(
            message
                .as_str()
                .unwrap()
                .contains("the FluxVale API is unavailable"),
            "message: {message}"
        );
    }

    // ---- the /me scope source's fail-loud arms: the one read that
    // answers tools/list either renders the calling token's list or
    // fails the WHOLE list — there is no per-domain hiding anymore
    // (that was the probes' job; the list is exact now).

    #[tokio::test]
    async fn a_me_without_meta_scopes_fails_tools_list_with_its_own_line() {
        // A session-shaped /me answer is a shape mismatch, not an
        // outage — its own error line, never a silent "no tools",
        // never a silent "all tools", never "the API is unavailable".
        let session_shaped = json!({
            "data": {"type": "user", "id": "01H", "attributes": {}}
        })
        .to_string();
        let server = testapi::serve(&[("/api/v1/me", 200, session_shaped)]);
        let (_, body) = tools_list(&app(&server), PAT_FULL).await;
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32603);
        let message = message.as_str().unwrap();
        assert!(
            message.contains("unexpected /me answer: no meta.scopes"),
            "message: {message}"
        );
        assert!(
            message.contains("not a PAT caller, or the platform predates #585"),
            "message: {message}"
        );
        assert!(
            !message.contains("the FluxVale API is unavailable"),
            "a shape mismatch is not an outage: {message}"
        );
    }

    fn unauthorized_doc() -> String {
        json!({"errors": [{"status": "401", "title": "Unauthorized"}]}).to_string()
    }

    fn forbidden_doc(detail: &str) -> String {
        json!({"errors": [{"status": "403", "title": "Forbidden", "detail": detail}]}).to_string()
    }

    #[tokio::test]
    async fn a_request_without_a_bearer_is_an_http_challenge() {
        let server = full_scope_upstream();
        let (status, body) = mcp(
            &app(&server),
            json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}),
            None,
        )
        .await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
        assert_eq!(body, Value::Null); // plain-text challenge, not JSON-RPC
    }

    // ---- tools/list: the scope filter

    #[tokio::test]
    async fn the_2026_rev_lists_tools_with_per_request_metadata() {
        // The 2026-07-28 shape: protocol version + client capabilities
        // ride EVERY request's _meta (the handshake is gone).
        let server = full_scope_upstream();
        let (_, body) = mcp(
            &app(&server),
            json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list",
            "params": {"_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {}
            }}}),
            Some(PAT_FULL),
        )
        .await;
        // The full-scope list, same as the handshake rev's — and one
        // upstream read either way (the driver asserts the count in
        // the filter matrix tests above).
        assert_eq!(tool_names(&body).len(), 27);
        assert!(tool_names(&body).contains(&"instances_deploy"));
        assert!(tool_names(&body).contains(&"instances_resize"));
        assert!(tool_names(&body).contains(&"gateway"));
        assert!(tool_names(&body).contains(&"custom_domain"));
        assert!(tool_names(&body).contains(&"sso"));
        assert!(tool_names(&body).contains(&"pricing_quote"));
        assert!(tool_names(&body).contains(&"topup"));
    }

    #[tokio::test]
    async fn a_full_scope_token_sees_all_twenty_seven_tools() {
        let server = full_scope_upstream();
        assert_eq!(
            listed_tools(&server, PAT_FULL).await,
            [
                "apps_list",
                "apps_show",
                "backups_configure",
                "backups_restore",
                "backups_run",
                "backups_status",
                "custom_domain",
                "gateway",
                "instances_configure",
                "instances_deploy",
                "instances_destroy",
                "instances_list",
                "instances_resize",
                "instances_restart",
                "instances_start",
                "instances_status",
                "instances_stop",
                "onboarding_status",
                "organizations_create",
                "pricing_quote",
                "sso",
                "terraform_import_bundle",
                "topup",
                "wallet_balance",
                "wallet_ledger",
                "wallet_runway",
                "whoami",
            ]
        );
        // W2b's swap: ONE upstream read per tools/list — /me itself.
        assert_eq!(server.head_count(), 1);
        assert!(server.head(0).to_lowercase().starts_with("get /api/v1/me"));
    }

    #[tokio::test]
    async fn a_catalog_only_token_sees_the_apps_pair_and_the_scopeless_pair() {
        let server = testapi::serve(&[("/api/v1/me", 200, me_doc(&["catalog:read"]))]);
        assert_eq!(
            listed_tools(&server, PAT_CATALOG).await,
            ["apps_list", "apps_show", "pricing_quote", "topup", "whoami"]
        );
    }

    #[tokio::test]
    async fn write_implies_read_on_the_exact_list() {
        // The token's list says instances:write only — the write verbs
        // appear AND the instances reads ride along (write implies
        // read, Scopes.grants?), while every other domain stays hidden.
        let server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&["instances:write"])),
            ("/api/v1/instances", 200, instances_doc()),
            ("/api/v1/instances/i1", 200, instance_doc()),
        ]);
        assert_eq!(
            listed_tools(&server, "fvpat_instances_write").await,
            [
                "instances_configure",
                "instances_deploy",
                "instances_destroy",
                "instances_list",
                "instances_resize",
                "instances_restart",
                "instances_start",
                "instances_status",
                "instances_stop",
                "sso",
                "terraform_import_bundle",
                "topup",
                "whoami",
            ]
        );
    }

    #[tokio::test]
    async fn a_zero_scope_token_still_gets_the_scopeless_pair() {
        // The protocol stays; tools/list just omits what it can't
        // call. /me renders the empty list for a zero-scope PAT —
        // that is a minted fact, not an absence.
        let server = testapi::serve(&[("/api/v1/me", 200, me_doc(&[]))]);
        assert_eq!(
            listed_tools(&server, "fvpat_no_domains").await,
            ["topup", "whoami"]
        );
    }

    #[tokio::test]
    async fn an_oauth_token_reads_its_tools_off_the_middleware_scopes() {
        // For an OAuth access token the middleware's per-request /me IS
        // the tools/list scope read — one upstream call, the same matrix
        // the PAT path derives in its handler.
        let server = testapi::serve(&[("/api/v1/me", 200, me_doc(&["catalog:read"]))]);
        assert_eq!(
            listed_tools(&server, "fvoat_catalog").await,
            ["apps_list", "apps_show", "pricing_quote", "topup", "whoami"]
        );
        assert_eq!(server.head_count(), 1);
        assert!(server.head(0).to_lowercase().starts_with("get /api/v1/me"));
    }

    #[tokio::test]
    async fn an_oauth_read_only_token_gets_the_scope_refusal_without_extra_reads() {
        let server = testapi::serve(&[("/api/v1/me", 200, me_doc(&["instances:read"]))]);
        let (_, body) = stateless_tools_call(
            &app(&server),
            "fvoat_instances_read",
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;

        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "this token lacks the instances:write scope"
        );
        // The middleware's /me alone — no deploy sequence, no second read.
        assert_eq!(server.head_count(), 1);
    }

    #[tokio::test]
    async fn tools_list_with_a_dead_token_is_a_protocol_auth_error() {
        let server = testapi::serve(&[("/api/v1/me", 401, unauthorized_doc())]);
        let (_, body) = tools_list(&app(&server), PAT_DEAD).await;
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32600);
        assert!(
            message.as_str().unwrap().contains("revoke"),
            "message: {message}"
        );
    }

    #[tokio::test]
    async fn tools_list_refuses_verbatim_on_a_transient_upstream_failure() {
        let server = testapi::serve(&[("/api/v1/me", 429, r#"{"errors": []}"#.to_string())]);
        let (_, body) = tools_list(&app(&server), PAT_FULL).await;
        let (code, message) = rpc_error(&body);
        assert_eq!(code, -32603);
        assert!(
            message.as_str().unwrap().contains("rate limited"),
            "message: {message}"
        );
    }

    // ---- the five tools' happy paths (structured, flat JSON)

    #[tokio::test]
    async fn whoami_returns_the_flat_identity_row() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(&app(&server), PAT_FULL, "whoami", json!({})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["id"], "01H");
        assert_eq!(structured["email"], "me@example.com");
        assert_eq!(structured["username"], "me");
        assert_eq!(structured["organizations"][0]["id"], "01JORG1");
        assert_eq!(structured["organizations"][0]["slug"], "personal");
        assert_eq!(result(&body)["isError"], false);
    }

    #[tokio::test]
    async fn apps_list_returns_the_catalog_array() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(&app(&server), PAT_FULL, "apps_list", json!({})).await;
        let structured = &result(&body)["structuredContent"];
        // Collections ride a named-key object (the retiring server's
        // shape — the 2025-11-25 schema types structuredContent as an
        // object, so a bare array would break typed clients).
        assert_eq!(structured["apps"][0]["slug"], "wordpress");
        assert_eq!(structured["apps"][0]["id"], "1");
        assert_eq!(structured["apps"][1]["slug"], "kavita");
    }

    #[tokio::test]
    async fn apps_show_returns_one_app_by_slug() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "apps_show",
            json!({"slug": "wordpress"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["id"], "1");
        assert_eq!(structured["slug"], "wordpress");
        assert_eq!(structured["tagline"], "Blogging");
        assert_eq!(structured["versions"][0]["version"], "1.2");

        // #770: the newest version's manual + the default quote.
        let version = &structured["version"];
        assert_eq!(version["id"], "v2");
        assert_eq!(version["default_cpu_cores"], "0.5");
        assert_eq!(version["default_memory_mb"], 512);
        assert_eq!(version["default_storage_gb"], 10);
        assert_eq!(
            version["configurable_env_vars"]["WP_SITE_URL"]["required"],
            false
        );
        assert_eq!(
            version["configurable_env_vars"]["WP_SITE_URL"]["default"],
            "https://example.test"
        );
        assert_eq!(
            version["first_run"]["pattern"],
            "first_registered_user_admin"
        );
        assert_eq!(version["backing_services"][0]["kind"], "postgres");
        assert_eq!(version["oidc_wiring"]["client_id_env"], "OIDC_CLIENT_ID");
        assert_eq!(version["pricing"]["monthly_cents"], 335);
        assert_eq!(version["pricing"]["stopped"], "$0.40 while stopped");
    }

    #[tokio::test]
    async fn pricing_quote_answers_the_platform_cents() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "pricing_quote",
            json!({"cpu": "0.5", "memory_mb": 512, "storage_gb": 10}),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["monthly_cents"], 335);
        assert_eq!(structured["stopped_monthly_cents"], 40);
        assert_eq!(structured["monthly"], "$3.35/mo · billed hourly");
    }

    #[tokio::test]
    async fn organizations_create_answers_the_new_org() {
        let created = json!({"data": {"type": "organization", "id": "01JORG9",
            "attributes": {"slug": "team", "name": "Team"}}});
        let server = testapi::serve(&[("POST /api/v1/organizations", 201, created.to_string())]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "organizations_create",
            json!({"name": "Team", "slug": "team"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["id"], "01JORG9");
        assert_eq!(structured["slug"], "team");
        assert!(
            server
                .head(0)
                .to_lowercase()
                .starts_with("post /api/v1/organizations"),
            "head: {}",
            server.head(0)
        );
    }

    #[tokio::test]
    async fn onboarding_status_answers_the_composed_row() {
        let wallet = json!({"data": {"type": "wallet", "id": "w1",
            "attributes": {"id": "w1", "organization_id": "01JORG1",
                           "balance": 300, "paywall_waived": false}}});
        let server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "GET /api/v1/organizations/01JORG1/wallet",
                200,
                wallet.to_string(),
            ),
            (
                "GET /api/v1/organizations/01JORG1/wallet/runway",
                200,
                r#"{"balance_cents":300,"burn_micro_cents_per_hour":0,"runway_hours":"infinity"}"#
                    .to_string(),
            ),
            (
                "GET /api/v1/organizations/01JORG1/instances",
                200,
                instances_doc(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "onboarding_status", json!({})).await;
        assert_eq!(result(&body)["isError"], false);
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["account"]["email"], "me@example.com");
        assert_eq!(structured["organization"]["slug"], "personal");
        assert_eq!(structured["wallet"]["balance_cents"], 300);
        assert_eq!(structured["instance_count"], 1);
        assert_eq!(structured["next_step"], "connect_domain");
    }

    #[tokio::test]
    async fn instances_list_takes_an_organization() {
        let org_instances = json!({"data": [
            {"type": "instance", "id": "i9",
             "attributes": {"id": "i9", "name": "org app", "status": "running"}}
        ]});
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "GET /api/v1/organizations/01JORG1/instances",
                200,
                org_instances.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_list",
            json!({"organization": "personal"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        assert_eq!(
            result(&body)["structuredContent"]["instances"][0]["id"],
            "i9"
        );
    }

    #[tokio::test]
    async fn an_unsafe_slug_is_a_tool_error_without_reaching_upstream() {
        let server = full_scope_upstream();
        let before = server.head_count();
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "apps_show",
            json!({"slug": "../etc/passwd"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert_eq!(text, "invalid app slug: ../etc/passwd");
        // The fence refused before any upstream call.
        assert_eq!(server.head_count(), before);
    }

    #[tokio::test]
    async fn instances_list_returns_the_rows() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(&app(&server), PAT_FULL, "instances_list", json!({})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["instances"][0]["id"], "i1");
        assert_eq!(structured["instances"][0]["slug"], "web-a1b2");
        assert_eq!(structured["instances"][0]["status"], "running");
    }

    #[tokio::test]
    async fn instances_status_takes_the_detail_and_verbose_arms() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_status",
            json!({"id": "i1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["id"], "i1");
        assert_eq!(structured["cpu_cores"], "0.5");

        let (_, body) = tools_call(&app(&server), PAT_FULL, "instances_status", json!({})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["instances"][0]["id"], "i1");
    }

    #[tokio::test]
    async fn terraform_import_bundle_returns_the_three_files_without_writing() {
        let server = terraform_upstream();
        let before = server.head_count();
        let (status, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "terraform_import_bundle",
            json!({"organization": "personal"}),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["organization"], "personal");
        let files = structured["files"].as_array().unwrap();
        assert_eq!(files.len(), 3);
        assert_eq!(files[0]["path"], "versions.tf");
        let versions = files[0]["content"].as_str().unwrap();
        assert!(versions.contains("required_providers"));
        // The server's upstream URL is not the user's platform origin.
        assert!(!versions.contains("127.0.0.1"));
        assert!(!versions.contains("api_url"));
        assert_eq!(files[1]["path"], "imports.tf");
        let imports = files[1]["content"].as_str().unwrap();
        assert!(imports.contains("to = fluxvale_instance.web_a1b2"));
        assert!(imports.contains("id = \"i1\""));
        assert_eq!(files[2]["path"], "README.md");
        assert!(files[2]["content"].as_str().unwrap().contains("tofu init"));

        // A caller on staging names its public origin explicitly.
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "terraform_import_bundle",
            json!({"organization": "personal", "api_url": "https://staging.fluxvale.com"}),
        )
        .await;
        let versions = result(&body)["structuredContent"]["files"][0]["content"]
            .as_str()
            .unwrap();
        assert!(versions.contains("api_url = \"https://staging.fluxvale.com\""));
        // The read-shaped claim: discovery made GETs, never a write.
        let heads = (before..server.head_count())
            .map(|index| server.head(index))
            .collect::<Vec<_>>();
        assert!(
            heads.iter().all(|head| head.starts_with("GET ")),
            "{heads:?}"
        );
    }

    #[tokio::test]
    async fn terraform_import_bundle_surfaces_an_upstream_refusal_as_a_tool_error() {
        let server = testapi::serve(&[(
            "/api/v1/organizations",
            403,
            forbidden_doc("token lacks the instances:read scope"),
        )]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "terraform_import_bundle",
            json!({"organization": "personal"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert_eq!(text, "403 Forbidden: token lacks the instances:read scope");
    }

    #[tokio::test]
    async fn a_foreign_instance_is_the_friendly_404_line() {
        let server = testapi::serve(&[(
            "/api/v1/instances/ghost",
            404,
            "{\"errors\": []}".to_string(),
        )]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_status",
            json!({"id": "ghost"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert_eq!(text, "no such instance (or it's not yours)");
    }

    // ---- error surfacing

    #[tokio::test]
    async fn an_api_refusal_passes_through_verbatim_as_a_tool_error() {
        // A filtered-out tool called directly: the platform's 403 IS
        // the enforcement, surfaced word-for-word.
        let server = testapi::serve(&[(
            "/api/v1/apps",
            403,
            forbidden_doc("token lacks the catalog:read scope"),
        )]);
        let (_, body) = tools_call(&app(&server), PAT_CATALOG, "apps_list", json!({})).await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert_eq!(text, "403 Forbidden: token lacks the catalog:read scope");
    }

    #[tokio::test]
    async fn a_transient_upstream_failure_is_a_verbatim_tool_error_too() {
        let server = testapi::serve(&[("/api/v1/apps", 500, r#"<html>boom</html>"#.to_string())]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "apps_list", json!({})).await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert_eq!(text, "HTTP 500");
    }

    // ---- the write tools' happy paths (the sequences live in
    // upstream's own tests; these pin the protocol answers)

    fn versions_doc() -> String {
        json!({"data": [
            {"type": "app_version", "id": "v2", "attributes": {
                "version": "1.2",
                "default_cpu_cores": "0.5",
                "default_memory_mb": 512,
                "default_storage_gb": 10,
                "configurable_env_vars": {"WP_SITE_URL": {
                    "label": "Site URL", "description": "The public address.",
                    "type": "string", "required": false, "secret": false,
                    "default": "https://example.test"
                }},
                "first_run": {"pattern": "first_registered_user_admin",
                              "env": {"INSTALL_LOCK": "true"},
                              "forbidden_env": ["DISABLE_REGISTRATION"],
                              "guidance": "Open the instance and register."},
                "backing_services": [{"kind": "postgres", "version": "18",
                                      "url_env": "DATABASE_URL"}],
                "oidc_wiring": {"kind": "env", "issuer_env": "OIDC_ISSUER",
                                "client_id_env": "OIDC_CLIENT_ID",
                                "client_secret_env": "OIDC_CLIENT_SECRET",
                                "pkce": true}
            }},
            {"type": "app_version", "id": "v1", "attributes": {"version": "1.0"}}
        ]})
        .to_string()
    }

    /// The quote route's bare-JSON answer (the generic action's shape).
    fn quote_doc() -> String {
        json!({"cpu_cores": "0.5", "memory_mb": 512, "storage_gb": 10,
               "monthly_cents": 335, "stopped_monthly_cents": 40,
               "monthly": "$3.35/mo · billed hourly",
               "stopped": "$0.40 while stopped"})
        .to_string()
    }

    fn quote_resized_doc() -> String {
        json!({"cpu_cores": "2", "memory_mb": 2048, "storage_gb": 10,
               "monthly_cents": 900, "stopped_monthly_cents": 40,
               "monthly": "$9.00/mo · billed hourly",
               "stopped": "$0.40 while stopped"})
        .to_string()
    }

    fn deploy_upstream() -> CannedApi {
        let created = json!({"data": {"type": "instance", "id": "i2",
            "attributes": {"id": "i2", "name": "new", "slug": "new-a1", "status": "pending"}}});
        let deployed = json!({"data": {"type": "instance", "id": "i2",
            "attributes": {"id": "i2", "name": "new", "slug": "new-a1", "status": "deploying"}}});
        testapi::serve(&[
            ("GET /api/v1/organizations", 200, orgs_doc()),
            ("GET /api/v1/apps/wordpress", 200, app_doc()),
            ("GET /api/v1/apps/1/versions", 200, versions_doc()),
            ("POST /api/v1/instances", 201, created.to_string()),
            (
                "PATCH /api/v1/instances/i2/deploy",
                200,
                deployed.to_string(),
            ),
        ])
    }

    #[tokio::test]
    async fn deploy_answers_the_deployed_row_in_sequence_order() {
        let server = deploy_upstream();
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_deploy",
            json!({"app": "wordpress", "name": "new", "env": {"API_KEY": "server-sentinel"},
                   "organization": "personal"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["id"], "i2");
        assert_eq!(structured["status"], "deploying");
        assert!(
            !body.to_string().contains("server-sentinel"),
            "body: {body}"
        );
        // The five-call sequence, in order (orgs → app → versions →
        // create → deploy). The create BODY (newest version, given
        // flags, resolved org) is pinned in upstream's own tests.
        let heads: Vec<String> = (0..5).map(|n| server.head(n).to_lowercase()).collect();
        assert!(
            heads[0].starts_with("get /api/v1/organizations"),
            "{heads:?}"
        );
        assert!(
            heads[1].starts_with("get /api/v1/apps/wordpress"),
            "{heads:?}"
        );
        assert!(
            heads[2].starts_with("get /api/v1/apps/1/versions"),
            "{heads:?}"
        );
        assert!(heads[3].starts_with("post /api/v1/instances"), "{heads:?}");
        assert!(
            heads[4].starts_with("patch /api/v1/instances/i2/deploy"),
            "{heads:?}"
        );
    }

    #[tokio::test]
    async fn configure_merges_env_and_never_echoes_values() {
        let updated = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2", "status": "running"}}});
        let server =
            testapi::serve(&[("PATCH /api/v1/instances/i1/env", 200, updated.to_string())]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_configure",
            json!({"id": "i1", "set": {"API_KEY": "tool-sentinel"}, "remove": ["OLD"]}),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        assert_eq!(result(&body)["structuredContent"]["status"], "running");
        assert!(!body.to_string().contains("tool-sentinel"), "body: {body}");
        assert!(
            server
                .head(0)
                .to_lowercase()
                .starts_with("patch /api/v1/instances/i1/env"),
            "head: {}",
            server.head(0)
        );
    }

    #[tokio::test]
    async fn configure_refuses_an_empty_patch_without_an_upstream_call() {
        let server = full_scope_upstream();
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_configure",
            json!({"id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "nothing to change — pass at least one env key to set or remove"
        );
        assert_eq!(
            server.head_count(),
            0,
            "no upstream call for an empty patch"
        );
    }

    #[tokio::test]
    async fn deploy_refusals_are_tool_errors_with_their_own_words() {
        // Unknown app — the friendly line (after the org resolve).
        let server = testapi::serve(&[
            ("GET /api/v1/organizations", 200, orgs_doc()),
            ("GET /api/v1/apps/ghost", 404, r#"{"errors": []}"#.into()),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_deploy",
            json!({"app": "ghost", "name": "new"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "no such app (or it's not yours)"
        );

        // The funded gate, VERBATIM — agents hit the same gate as the
        // UI; the 403 says what it says.
        let gate = json!({"errors": [{"status": "403", "title": "Forbidden",
            "detail": "the org wallet needs funds — top up at /billing/topup"}]});
        let server = testapi::serve(&[
            ("GET /api/v1/organizations", 200, orgs_doc()),
            ("GET /api/v1/apps/wordpress", 200, app_doc()),
            ("GET /api/v1/apps/1/versions", 200, versions_doc()),
            ("POST /api/v1/instances", 403, gate.to_string()),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_deploy",
            json!({"app": "wordpress", "name": "new"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "403 Forbidden: the org wallet needs funds — top up at /billing/topup"
        );
    }

    #[tokio::test]
    async fn stop_and_start_answer_the_transition_row() {
        let stopped = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2", "status": "stopped"}}});
        let server =
            testapi::serve(&[("PATCH /api/v1/instances/i1/stop", 200, stopped.to_string())]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_stop",
            json!({"id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["status"], "stopped");
        assert!(
            server
                .head(0)
                .to_lowercase()
                .starts_with("patch /api/v1/instances/i1/stop")
        );

        let started = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "starting"}}});
        let server =
            testapi::serve(&[("PATCH /api/v1/instances/i1/start", 200, started.to_string())]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_start",
            json!({"id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["status"], "starting");
    }

    #[tokio::test]
    async fn instances_restart_restarts_the_instance() {
        let running = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2", "status": "running"}}});
        let server = testapi::serve(&[(
            "PATCH /api/v1/instances/i1/restart",
            200,
            running.to_string(),
        )]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_restart",
            json!({"id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        assert_eq!(result(&body)["structuredContent"]["status"], "running");
        assert!(
            server
                .head(0)
                .to_lowercase()
                .starts_with("patch /api/v1/instances/i1/restart"),
            "head: {}",
            server.head(0)
        );
    }

    fn resize_running_doc() -> String {
        json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2",
                           "status": "running", "cpu_cores": "0.5",
                           "memory_mb": 512, "storage_gb": 10}}})
        .to_string()
    }

    fn resize_stopped_doc() -> String {
        json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2",
                           "status": "stopped", "cpu_cores": "0.5",
                           "memory_mb": 512, "storage_gb": 10}}})
        .to_string()
    }

    fn resize_resized_doc() -> String {
        json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2",
                           "status": "stopped", "cpu_cores": "2",
                           "memory_mb": 2048, "storage_gb": 10}}})
        .to_string()
    }

    fn resize_starting_doc() -> String {
        json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "name": "web", "slug": "web-a1b2",
                           "status": "starting", "cpu_cores": "2",
                           "memory_mb": 2048, "storage_gb": 10}}})
        .to_string()
    }

    #[tokio::test]
    async fn resize_runs_stop_resize_quote_start_and_reports_the_allocation() {
        let quote = json!({"cpu_cores": "2", "memory_mb": 2048, "storage_gb": 10,
            "monthly_cents": 900, "stopped_monthly_cents": 40,
            "monthly": "$9.00/mo · billed hourly",
            "stopped": "$0.40 while stopped"})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                200,
                resize_resized_doc(),
            ),
            (
                "GET /api/v1/pricing/quote?cpu_cores=2&memory_mb=2048&storage_gb=10",
                200,
                quote,
            ),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "2", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], true);
        assert_eq!(structured["step"], "start");
        assert_eq!(structured["steps"]["stop"], "done");
        assert_eq!(structured["steps"]["resize"], "done");
        assert_eq!(structured["steps"]["start"], "done");
        assert_eq!(structured["previous_allocation"]["memory_mb"], 512);
        assert_eq!(structured["new_allocation"]["cpu_cores"], "2");
        assert_eq!(structured["new_allocation"]["memory_mb"], 2048);
        assert_eq!(structured["price"]["monthly_cents"], 900);
        assert_eq!(structured["price_currency"], "USD");
        assert_eq!(structured["price_period"], "monthly · billed hourly");

        let heads: Vec<String> = (0..server.head_count())
            .map(|n| server.head(n).to_lowercase())
            .collect();
        assert!(
            heads[0].starts_with("get /api/v1/instances/i1"),
            "{heads:?}"
        );
        assert!(
            heads[1].starts_with("patch /api/v1/instances/i1/stop"),
            "{heads:?}"
        );
        assert!(
            heads[2].starts_with("patch /api/v1/instances/i1/resize"),
            "{heads:?}"
        );
        assert!(
            heads[3].starts_with("patch /api/v1/instances/i1/start"),
            "{heads:?}"
        );
        assert!(
            heads[4].starts_with("get /api/v1/pricing/quote"),
            "{heads:?}"
        );
    }

    #[tokio::test]
    async fn resize_of_a_stopped_instance_skips_the_stop() {
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                200,
                resize_resized_doc(),
            ),
            (
                "GET /api/v1/pricing/quote?cpu_cores=2&memory_mb=2048&storage_gb=10",
                200,
                quote_resized_doc(),
            ),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], true);
        assert_eq!(structured["steps"]["stop"], "skipped");
        assert_eq!(structured["new_allocation"]["memory_mb"], 2048);
        assert_eq!(structured["price"]["monthly_cents"], 900);
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .all(|head| !head.starts_with("patch /api/v1/instances/i1/stop"))
        );
    }

    #[tokio::test]
    async fn a_resize_refusal_surfaces_verbatim_and_leaves_a_sleeping_row_asleep() {
        let sleeping = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "sleeping",
                           "cpu_cores": "0.5", "memory_mb": 512, "storage_gb": 10}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, sleeping),
            (
                "PATCH /api/v1/instances/i1/resize",
                400,
                r#"{"errors":[{"status":"400","title":"Invalid",
                    "detail":"cannot resize instance in sleeping state (must be stopped)"}]}"#
                    .to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "resize");
        assert_eq!(structured["steps"]["start"], "not_attempted");
        assert_eq!(
            structured["error"],
            "400 Invalid: cannot resize instance in sleeping state (must be stopped)"
        );
        assert_eq!(structured["instance"]["status"], "sleeping");
        // No start attempt on a row that never reached stopped.
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .all(|head| !head.starts_with("patch /api/v1/instances/i1/start"))
        );
    }

    #[tokio::test]
    async fn a_sleeping_state_refusal_wins_over_the_local_no_op_check() {
        // The request is a no-op allocation, but the platform checks
        // state first — the sleeping line is the actionable one.
        let sleeping = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "sleeping",
                           "cpu_cores": "0.5", "memory_mb": 512, "storage_gb": 10}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, sleeping),
            (
                "PATCH /api/v1/instances/i1/resize",
                400,
                r#"{"errors":[{"status":"400","title":"Invalid",
                    "detail":"cannot resize instance in sleeping state (must be stopped)"}]}"#
                    .to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 512}),
        )
        .await;
        assert_eq!(
            result(&body)["structuredContent"]["error"],
            "400 Invalid: cannot resize instance in sleeping state (must be stopped)"
        );
    }

    #[tokio::test]
    async fn a_resize_refusal_after_the_stop_restarts_the_instance() {
        let stopped = resize_stopped_doc();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, stopped.clone()),
            (
                "PATCH /api/v1/instances/i1/resize",
                400,
                r#"{"errors":[{"status":"400","title":"Invalid",
                    "detail":"storage can't be expanded on this cluster yet"}]}"#
                    .to_string(),
            ),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "storage_gb": 20}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "resize");
        assert_eq!(structured["steps"]["start"], "done");
        assert_eq!(
            structured["error"],
            "400 Invalid: storage can't be expanded on this cluster yet"
        );
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .any(|head| head.starts_with("patch /api/v1/instances/i1/start"))
        );
    }

    #[tokio::test]
    async fn a_no_op_resize_is_refused_before_the_stop() {
        let server = testapi::serve(&[("GET /api/v1/instances/i1", 200, resize_running_doc())]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 512}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "400 Invalid: allocation is unchanged"
        );
        // Only the pre-flight read rode; nothing was stopped.
        assert_eq!(server.head_count(), 1);
    }

    #[tokio::test]
    async fn a_storage_shrink_is_refused_before_the_stop() {
        let server = testapi::serve(&[("GET /api/v1/instances/i1", 200, resize_running_doc())]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "storage_gb": 5}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "400 Invalid: storage can never shrink (from 10 GB to 5 GB)"
        );
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .all(|head| !head.starts_with("patch /api/v1/instances/i1/stop"))
        );
    }

    #[tokio::test]
    async fn a_failed_resize_of_a_pre_stopped_row_does_not_start_it() {
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                400,
                r#"{"errors":[{"status":"400","title":"Invalid",
                    "detail":"storage can't be expanded on this cluster yet"}]}"#
                    .to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "storage_gb": 20}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["steps"]["start"], "not_attempted");
        assert_eq!(structured["instance"]["status"], "stopped");
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .all(|head| !head.starts_with("patch /api/v1/instances/i1/start"))
        );
    }

    #[tokio::test]
    async fn a_failed_resize_whose_restart_lands_error_reports_it() {
        let start_error = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "error"}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                400,
                r#"{"errors":[{"status":"400","title":"Invalid",
                    "detail":"storage can't be expanded on this cluster yet"}]}"#
                    .to_string(),
            ),
            ("PATCH /api/v1/instances/i1/start", 200, start_error),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "storage_gb": 20}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["steps"]["start"], "failed");
        assert_eq!(structured["started"], false);
        assert_eq!(
            structured["start_error"],
            "start landed error — the instance needs attention"
        );
    }

    #[tokio::test]
    async fn an_incomplete_resize_allocation_reports_a_price_error_not_a_failure() {
        let incomplete = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "stopped", "cpu_cores": "2"}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_stopped_doc()),
            ("PATCH /api/v1/instances/i1/resize", 200, incomplete),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "2"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], true);
        assert!(
            structured["price"]["error"]
                .as_str()
                .unwrap()
                .contains("did not carry a complete allocation"),
            "price: {}",
            structured["price"]
        );

        // A malformed cpu in the response never reaches the query.
        let malformed = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "stopped", "cpu_cores": "2&x",
                           "memory_mb": 512, "storage_gb": 10}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_stopped_doc()),
            ("PATCH /api/v1/instances/i1/resize", 200, malformed),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "2"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], true);
        assert_eq!(
            structured["price"]["error"],
            "invalid cpu cores in the resize response: 2&x"
        );
    }

    #[tokio::test]
    async fn a_resize_answering_many_resources_restarts_and_refuses() {
        let many = json!({"data": [
            {"type": "instance", "id": "i1", "attributes": {"id": "i1", "status": "stopped"}},
            {"type": "instance", "id": "i2", "attributes": {"id": "i2", "status": "stopped"}}
        ]})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, resize_stopped_doc()),
            ("PATCH /api/v1/instances/i1/resize", 200, many),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "resize");
        assert_eq!(structured["steps"]["start"], "done");
        assert!(
            structured["error"]
                .as_str()
                .unwrap()
                .contains("2 instance resources"),
            "error: {}",
            structured["error"]
        );
        assert_eq!(structured["new_allocation"], Value::Null);
        assert_eq!(structured["price"], Value::Null);
    }

    fn gateway_doc() -> String {
        json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "organization_id": "01JORG1",
                           "hostname": "fv-b995995e", "provider": "tailscale",
                           "state": "active", "status_message": "Connected to your tailnet",
                           "monthly_cents": 200, "api_token_set": true,
                           "claimed_domains": ["apps.fluxvale.com"]}}})
        .to_string()
    }

    #[tokio::test]
    async fn gateway_status_attach_and_detach_read_the_status_back() {
        let route =
            json!({"gateway_id": "g1", "instance_id": "i1", "route_key": "8443"}).to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
            (
                "POST /api/v1/access-gateways/g1/attachments",
                201,
                route.clone(),
            ),
            (
                "DELETE /api/v1/access-gateways/g1/attachments/i1",
                200,
                r#"{"success":true}"#.to_string(),
            ),
        ]);

        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "gateway",
            json!({"action": "status"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["gateway"]["state"], "active");

        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "gateway",
            json!({"action": "attach", "instance_id": "i1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["attachment"]["route_key"], "8443");
        assert_eq!(structured["gateway"]["state"], "active");

        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "gateway",
            json!({"action": "detach", "instance_id": "i1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["detached"], true);
        assert_eq!(structured["result"]["success"], true);
    }

    #[tokio::test]
    async fn gateway_status_without_a_gateway_is_an_honest_absence() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                404,
                r#"{"errors":[]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "gateway", json!({})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["gateway"], Value::Null);
        assert!(
            structured["message"]
                .as_str()
                .unwrap()
                .contains("no access gateway")
        );
    }

    fn domains_doc() -> String {
        json!({"data": [
            {"type": "access_domain", "id": "d1",
             "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                            "kind": "custom", "state": "verified",
                            "organization_id": "01JORG1",
                            "public_serving": false, "private_serving": true}},
            {"type": "access_domain", "id": "d2",
             "attributes": {"id": "d2", "domain": "other.example.com",
                            "kind": "custom", "state": "verified",
                            "organization_id": "01JORG1",
                            "public_serving": false, "private_serving": false}},
            {"type": "access_domain", "id": "d3",
             "attributes": {"id": "d3", "domain": "new.example.com",
                            "kind": "custom", "state": "pending",
                            "organization_id": "01JORG1",
                            "public_serving": false, "private_serving": false}}
        ]})
        .to_string()
    }

    #[tokio::test]
    async fn custom_domain_list_reports_claimed_unclaimed_and_pending_honestly() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-domains",
                200,
                domains_doc(),
            ),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "custom_domain", json!({})).await;
        let domains = result(&body)["structuredContent"]["domains"]
            .as_array()
            .unwrap();
        assert_eq!(domains[0]["live"], true);
        assert_eq!(domains[0]["serving"]["reason_code"], "claimed");
        assert_eq!(domains[1]["live"], false);
        assert_eq!(domains[1]["serving"]["reason_code"], "unclaimed");
        assert_eq!(domains[2]["live"], false);
        assert_eq!(domains[2]["serving"]["reason_code"], "pending");
    }

    #[tokio::test]
    async fn custom_domain_create_posts_the_org_and_reports_pending() {
        let created = json!({"data": {"type": "access_domain", "id": "d4",
            "attributes": {"id": "d4", "domain": "agent.example.com",
                           "kind": "custom", "state": "pending",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("POST /api/v1/access-domains", 201, created),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "create", "domain": "agent.example.com"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["state"], "pending");
        assert_eq!(structured["live"], false);
        assert_eq!(structured["serving"]["reason_code"], "pending");
        let post = server.head(1).to_lowercase();
        assert!(post.starts_with("post /api/v1/access-domains"), "{post}");
        // The create carries an attributes body (the head capture stops
        // before it; the non-zero length is the proof it rode).
        assert!(
            post.lines()
                .any(|line| line.starts_with("content-length:") && line != "content-length: 0"),
            "{post}"
        );
    }

    #[tokio::test]
    async fn custom_domain_verify_reports_the_state_after_the_pass() {
        let verified = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": true}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/access-domains/d1", 200, verified),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["state"], "verified");
        assert_eq!(structured["serving"]["reason_code"], "claimed");
    }

    #[tokio::test]
    async fn custom_domain_verify_flags_a_missing_gateway_and_token() {
        let verified = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();

        // No gateway at all.
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/access-domains/d1", 200, verified.clone()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                404,
                r#"{"errors":[]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        assert_eq!(
            result(&body)["structuredContent"]["serving"]["reason_code"],
            "no_gateway"
        );

        // A gateway that never received the API token.
        let no_token = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": false,
                           "claimed_domains": []}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/access-domains/d1", 200, verified),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                no_token,
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        assert_eq!(
            result(&body)["structuredContent"]["serving"]["reason_code"],
            "no_api_token"
        );
    }

    #[tokio::test]
    async fn custom_domain_delete_reports_the_removed_row() {
        // The generic-action DELETE renders the row flat (no `data`
        // envelope) — the platform's own route test pins that shape.
        let removed = json!({"id": "d1", "domain": "apps.fluxvale.com",
            "kind": "custom", "state": "verified",
            "organization_id": "01JORG1",
            "public_serving": false, "private_serving": false})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("DELETE /api/v1/access-domains/d1", 200, removed),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "delete", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["removed"], true);
        assert_eq!(structured["domain"]["id"], "d1");
        assert_eq!(structured["domain"]["domain"], "apps.fluxvale.com");
        assert_eq!(structured["domain"]["live"], false);
        assert_eq!(structured["domain"]["serving"]["reason_code"], "removed");
        assert_eq!(
            structured["domain"]["serving"]["planes"],
            json!({"public": false, "private": false})
        );
    }

    #[tokio::test]
    async fn custom_domain_list_reports_the_platform_row_as_fleet_served() {
        let domains = json!({"data": [
            {"type": "access_domain", "id": "d1", "attributes": {
                "id": "d1", "domain": "fluxvale.app", "kind": "platform",
                "state": "verified", "organization_id": "01JORG1",
                "public_serving": false, "private_serving": false}},
            {"type": "access_domain", "id": "d2", "attributes": {
                "id": "d2", "domain": "apps.example.com", "kind": "custom",
                "state": "verified", "organization_id": "01JORG1",
                "public_serving": false, "private_serving": false}}
        ]})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/organizations/01JORG1/access-domains", 200, domains),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "custom_domain", json!({})).await;
        let rows = result(&body)["structuredContent"]["domains"]
            .as_array()
            .unwrap();
        assert_eq!(rows[0]["live"], true);
        assert_eq!(rows[0]["serving"]["reason_code"], "platform");
        assert_eq!(rows[1]["live"], false);
        assert_eq!(rows[1]["serving"]["reason_code"], "unclaimed");
    }

    #[tokio::test]
    async fn a_claimed_domain_reads_live_even_when_the_token_stamp_lags() {
        // The claim map is proof the token worked; the derived stamp is
        // nullable and not backfilled.
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": true}}})
        .to_string();
        let gateway = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": false,
                           "claimed_domains": ["apps.fluxvale.com"]}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            ("/api/v1/organizations/01JORG1/access-gateway", 200, gateway),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], true);
        assert_eq!(structured["serving"]["reason_code"], "claimed");
    }

    #[tokio::test]
    async fn a_suspended_gateway_with_a_retained_claim_is_not_live() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let gateway = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "suspended", "api_token_set": true,
                           "claimed_domains": ["apps.fluxvale.com"]}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            ("/api/v1/organizations/01JORG1/access-gateway", 200, gateway),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], false);
        assert_eq!(structured["serving"]["reason_code"], "gateway_not_serving");
    }

    #[tokio::test]
    async fn needs_attention_stays_live_while_its_claim_serves() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "needs_attention",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": true}}})
        .to_string();
        let gateway = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": true,
                           "claimed_domains": ["apps.fluxvale.com"]}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            ("/api/v1/organizations/01JORG1/access-gateway", 200, gateway),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], true);
        assert_eq!(structured["healthy"], false);
        assert_eq!(structured["serving"]["reason_code"], "needs_attention");
    }

    #[tokio::test]
    async fn a_gateway_without_a_claims_array_is_unclaimed_not_a_crash() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let gateway = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": true}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            ("/api/v1/organizations/01JORG1/access-gateway", 200, gateway),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        assert_eq!(
            result(&body)["structuredContent"]["serving"]["reason_code"],
            "unclaimed"
        );
    }

    #[tokio::test]
    async fn a_create_survives_a_gateway_status_outage_and_reports_it() {
        let created = json!({"data": {"type": "access_domain", "id": "d4",
            "attributes": {"id": "d4", "domain": "agent.example.com",
                           "kind": "custom", "state": "pending",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("POST /api/v1/access-domains", 201, created),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                500,
                r#"{"errors":[{"detail":"gateway read exploded"}]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "create", "domain": "agent.example.com"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["id"], "d4");
        assert_eq!(structured["state"], "pending");
        assert!(
            !structured["serving_error"].as_str().unwrap().is_empty(),
            "serving_error: {}",
            structured["serving_error"]
        );
        assert_eq!(structured["serving"]["reason_code"], "pending");
    }

    #[tokio::test]
    async fn a_verified_domain_under_a_gateway_outage_is_unknown_not_live() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                500,
                r#"{"errors":[{"detail":"gateway read exploded"}]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], false);
        assert_eq!(structured["serving"]["reason_code"], "unknown");
        assert!(
            structured["serving_error"]
                .as_str()
                .unwrap()
                .contains("gateway read exploded"),
            "serving_error: {}",
            structured["serving_error"]
        );
    }

    #[tokio::test]
    async fn a_domain_list_survives_a_gateway_outage_with_every_row() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-domains",
                200,
                domains_doc(),
            ),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                500,
                r#"{"errors":[{"detail":"gateway read exploded"}]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "custom_domain", json!({})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["domains"].as_array().unwrap().len(), 3);
        assert!(
            structured["serving_error"]
                .as_str()
                .unwrap()
                .contains("gateway read exploded"),
            "serving_error: {}",
            structured["serving_error"]
        );
        assert_eq!(
            structured["domains"][0]["serving"]["reason_code"],
            "unknown"
        );
        assert_eq!(
            structured["domains"][1]["serving"]["reason_code"],
            "unknown"
        );
        assert_eq!(
            structured["domains"][2]["serving"]["reason_code"],
            "pending"
        );
    }

    #[tokio::test]
    async fn a_public_only_domain_is_live_despite_the_private_lane() {
        // The public plane answers on the internet; the private lane's
        // whole posture — absent, parked, tokenless, unclaimed, or
        // unreadable — must not turn the row dark.
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": true, "private_serving": false}}})
        .to_string();
        let gateways = [
            // No gateway at all.
            (404, r#"{"errors":[]}"#.to_string()),
            // A suspended gateway cannot route its retained claim.
            (
                200,
                json!({"data": {"type": "access_gateway", "id": "g1",
                    "attributes": {"id": "g1", "state": "suspended",
                                   "api_token_set": true,
                                   "claimed_domains": ["apps.fluxvale.com"]}}})
                .to_string(),
            ),
            // Active but tokenless.
            (
                200,
                json!({"data": {"type": "access_gateway", "id": "g1",
                    "attributes": {"id": "g1", "state": "active",
                                   "api_token_set": false,
                                   "claimed_domains": []}}})
                .to_string(),
            ),
            // Active but not claiming the domain.
            (
                200,
                json!({"data": {"type": "access_gateway", "id": "g1",
                    "attributes": {"id": "g1", "state": "active",
                                   "api_token_set": true,
                                   "claimed_domains": ["other.example.com"]}}})
                .to_string(),
            ),
            // The gateway status read is down.
            (
                500,
                r#"{"errors":[{"detail":"gateway read exploded"}]}"#.to_string(),
            ),
        ];
        for (status, gateway) in &gateways {
            let server = testapi::serve(&[
                ("/api/v1/access-domains/d1", 200, domain.clone()),
                (
                    "/api/v1/organizations/01JORG1/access-gateway",
                    *status,
                    gateway.clone(),
                ),
            ]);
            let (_, body) = tools_call(
                &app(&server),
                PAT_FULL,
                "custom_domain",
                json!({"action": "verify", "id": "d1"}),
            )
            .await;
            let structured = &result(&body)["structuredContent"];
            assert_eq!(structured["live"], true, "gateway: {gateway}");
            assert_eq!(
                structured["serving"]["reason_code"], "public_serving",
                "gateway: {gateway}"
            );
            assert_eq!(
                structured["serving"]["planes"],
                json!({"public": true, "private": false}),
                "gateway: {gateway}"
            );
            if *status == 500 {
                assert!(
                    !structured["serving_error"].as_str().unwrap().is_empty(),
                    "serving_error: {}",
                    structured["serving_error"]
                );
            }
        }
    }

    #[tokio::test]
    async fn custom_domain_list_reports_a_public_only_domain_as_live() {
        // d2's public addresses answer; the unclaimed private lane
        // must not darken the row.
        let domains = json!({"data": [
            {"type": "access_domain", "id": "d1",
             "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                            "kind": "custom", "state": "verified",
                            "organization_id": "01JORG1",
                            "public_serving": false, "private_serving": true}},
            {"type": "access_domain", "id": "d2",
             "attributes": {"id": "d2", "domain": "other.example.com",
                            "kind": "custom", "state": "verified",
                            "organization_id": "01JORG1",
                            "public_serving": true, "private_serving": false}},
            {"type": "access_domain", "id": "d3",
             "attributes": {"id": "d3", "domain": "new.example.com",
                            "kind": "custom", "state": "pending",
                            "organization_id": "01JORG1",
                            "public_serving": false, "private_serving": false}}
        ]})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/organizations/01JORG1/access-domains", 200, domains),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "custom_domain", json!({})).await;
        let domains = result(&body)["structuredContent"]["domains"]
            .as_array()
            .unwrap();
        assert_eq!(domains[0]["live"], true);
        assert_eq!(domains[0]["serving"]["reason_code"], "claimed");
        assert_eq!(domains[1]["live"], true);
        assert_eq!(domains[1]["serving"]["reason_code"], "public_serving");
        assert_eq!(domains[2]["live"], false);
        assert_eq!(domains[2]["serving"]["reason_code"], "pending");
    }

    #[tokio::test]
    async fn a_claimed_domain_with_no_serving_addresses_is_not_live() {
        // Claimed but empty: the honest answer names the next step —
        // add an address on an instance — instead of reading live.
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], false);
        assert_eq!(structured["serving"]["reason_code"], "no_serving_addresses");
        assert!(
            structured["serving"]["reason"]
                .as_str()
                .unwrap()
                .contains("no instance holds a live address under it yet"),
            "reason: {}",
            structured["serving"]["reason"]
        );
    }

    #[tokio::test]
    async fn a_claimed_domain_with_only_public_addresses_names_the_public_plane() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1",
                           "public_serving": true, "private_serving": false}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], true);
        assert_eq!(structured["serving"]["reason_code"], "public_serving");
        assert_eq!(
            structured["serving"]["planes"],
            json!({"public": true, "private": false})
        );
    }

    #[tokio::test]
    async fn needs_attention_serves_while_either_plane_carries_it() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "needs_attention",
                           "organization_id": "01JORG1",
                           "public_serving": true, "private_serving": false}}})
        .to_string();
        let gateway = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": true,
                           "claimed_domains": ["other.example.com"]}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            ("/api/v1/organizations/01JORG1/access-gateway", 200, gateway),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], true);
        assert_eq!(structured["healthy"], false);
        assert_eq!(structured["serving"]["reason_code"], "needs_attention");
        assert_eq!(
            structured["serving"]["planes"],
            json!({"public": true, "private": false})
        );
    }

    #[tokio::test]
    async fn a_needs_attention_row_without_serving_keeps_its_own_code() {
        // The healing arm answers before the token stamp and the claim,
        // and its code never renames: a healing row is not "verified",
        // so neither no_api_token nor no_serving_addresses can speak
        // for it.
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "needs_attention",
                           "organization_id": "01JORG1",
                           "public_serving": false, "private_serving": false}}})
        .to_string();

        // Active, tokenless, claiming nothing — not a token verdict.
        let tokenless = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": false,
                           "claimed_domains": []}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain.clone()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                tokenless,
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], false);
        assert_eq!(structured["serving"]["reason_code"], "needs_attention");

        // Active and claiming the domain, yet nothing serves — the
        // "verified and claimed" insertion cannot fire here either.
        let claiming = json!({"data": {"type": "access_gateway", "id": "g1",
            "attributes": {"id": "g1", "state": "active", "api_token_set": true,
                           "claimed_domains": ["apps.fluxvale.com"]}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                claiming,
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], false);
        assert_eq!(structured["serving"]["reason_code"], "needs_attention");
    }

    #[tokio::test]
    async fn a_row_without_the_plane_fields_keeps_the_private_lanes_verdict() {
        // A platform predating the plane fields: the claim alone
        // decides, exactly the private lane's old semantics.
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.fluxvale.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG1"}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["live"], true);
        assert_eq!(structured["serving"]["reason_code"], "claimed");
        assert_eq!(
            structured["serving"]["planes"],
            json!({"public": false, "private": true})
        );
    }

    #[tokio::test]
    async fn a_domain_row_without_an_organization_is_refused() {
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.example.com",
                           "kind": "custom", "state": "verified",
                           "public_serving": false, "private_serving": false}}})
        .to_string();
        let server = testapi::serve(&[("/api/v1/access-domains/d1", 200, domain)]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "the domain row carries no organization_id"
        );
    }

    #[tokio::test]
    async fn custom_domain_verify_uses_the_rows_own_organization() {
        // A multi-org caller passes no organization; the domain names
        // its owner, and that owner's gateway is the claim surface.
        let domain = json!({"data": {"type": "access_domain", "id": "d1",
            "attributes": {"id": "d1", "domain": "apps.other.com",
                           "kind": "custom", "state": "verified",
                           "organization_id": "01JORG2",
                           "public_serving": false, "private_serving": true}}})
        .to_string();
        let gateway = json!({"data": {"type": "access_gateway", "id": "g2",
            "attributes": {"id": "g2", "state": "active", "api_token_set": true,
                           "claimed_domains": ["apps.other.com"]}}})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/access-domains/d1", 200, domain),
            ("/api/v1/organizations/01JORG2/access-gateway", 200, gateway),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "custom_domain",
            json!({"action": "verify", "id": "d1"}),
        )
        .await;
        assert_eq!(
            result(&body)["structuredContent"]["serving"]["reason_code"],
            "claimed"
        );
        let heads: Vec<String> = (0..server.head_count())
            .map(|n| server.head(n).to_lowercase())
            .collect();
        assert!(
            heads
                .iter()
                .any(|head| head.starts_with("get /api/v1/organizations/01jorg2/access-gateway")),
            "{heads:?}"
        );
        assert!(
            heads
                .iter()
                .all(|head| !head.starts_with("get /api/v1/organizations ")),
            "{heads:?}"
        );
    }

    #[tokio::test]
    async fn a_stop_that_lands_running_is_a_failed_stop() {
        let still_running = resize_running_doc();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, still_running),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "stop");
        assert_eq!(
            structured["error"],
            "stop landed running — the resize did not run"
        );
        assert_eq!(structured["instance"]["status"], "running");
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .all(
                    |head| !head.starts_with("patch /api/v1/instances/i1/resize")
                        && !head.starts_with("patch /api/v1/instances/i1/start")
                )
        );
    }

    #[tokio::test]
    async fn a_start_that_lands_error_is_a_failed_start() {
        let start_error = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"id": "i1", "status": "error", "cpu_cores": "2",
                           "memory_mb": 2048, "storage_gb": 10}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                200,
                resize_resized_doc(),
            ),
            (
                "GET /api/v1/pricing/quote?cpu_cores=2&memory_mb=2048&storage_gb=10",
                200,
                quote_resized_doc(),
            ),
            ("PATCH /api/v1/instances/i1/start", 200, start_error),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "2", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "start");
        assert_eq!(
            structured["start_error"],
            "start landed error — the instance needs attention"
        );
        assert_eq!(structured["new_allocation"]["memory_mb"], 2048);
    }

    #[tokio::test]
    async fn a_pairing_re_read_failure_keeps_the_committed_pairing() {
        // Three upstream calls succeed (orgs, gateway, attach); the
        // fourth — the status re-read — hits a refused connection.
        let route =
            json!({"gateway_id": "g1", "instance_id": "i1", "route_key": "8443"}).to_string();
        let server = testapi::serve_n(
            &[
                ("/api/v1/organizations", 200, orgs_doc()),
                (
                    "/api/v1/organizations/01JORG1/access-gateway",
                    200,
                    gateway_doc(),
                ),
                ("POST /api/v1/access-gateways/g1/attachments", 201, route),
            ],
            3,
        );
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "gateway",
            json!({"action": "attach", "instance_id": "i1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["attachment"]["route_key"], "8443");
        assert_eq!(structured["gateway"], Value::Null);
        assert!(
            !structured["status_error"].as_str().unwrap().is_empty(),
            "status_error: {}",
            structured["status_error"]
        );
    }

    #[tokio::test]
    async fn sso_status_is_wired_false_for_an_unwired_instance() {
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            (
                "GET /api/v1/instances/i1/pocket-id-wiring",
                404,
                r#"{"errors":[]}"#.to_string(),
            ),
        ]);
        let (_, body) =
            tools_call(&app(&server), PAT_FULL, "sso", json!({"instance_id": "i1"})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["wired"], false);
        assert_eq!(structured["wiring"], Value::Null);
    }

    #[tokio::test]
    async fn sso_status_does_not_call_a_foreign_instance_unwired() {
        let server = testapi::serve(&[(
            "GET /api/v1/instances/ghost",
            404,
            r#"{"errors":[]}"#.to_string(),
        )]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "sso",
            json!({"instance_id": "ghost"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "no such instance (or it's not yours)"
        );
    }

    #[tokio::test]
    async fn sso_connect_returns_identifiers_only_never_the_secret() {
        // The decoy secret and env map prove the projection, not the
        // wire, is what decides the answer.
        let wiring = json!({"id": "w1", "instance_id": "i1",
            "pocket_id_instance_id": "p1", "pocket_id_client_id": "pid-1",
            "pocket_id_secret_id": "sec-1", "wired_at": "2026-11-14T00:00:00Z",
            "client_secret": "minted-secret-never-echoed",
            "env_vars": {"SSO_CLIENT_SECRET": "minted-secret-never-echoed"}})
        .to_string();
        let read_back = json!({"data": {"type": "pocket_id_wiring", "id": "w1",
            "attributes": {"id": "w1", "instance_id": "i1",
                           "pocket_id_instance_id": "p1",
                           "pocket_id_client_id": "pid-1",
                           "pocket_id_secret_id": "sec-1",
                           "wired_at": "2026-11-14T00:00:00Z"}}})
        .to_string();
        let server = testapi::serve(&[
            ("POST /api/v1/instances/i1/connect-pocketid", 201, wiring),
            ("GET /api/v1/instances/i1/pocket-id-wiring", 200, read_back),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "sso",
            json!({"action": "connect", "instance_id": "i1",
                    "pocket_id_instance_id": "p1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["wired"], true);
        assert_eq!(structured["wiring"]["pocket_id_client_id"], "pid-1");
        assert_eq!(structured["wiring"]["pocket_id_secret_id"], "sec-1");
        assert!(structured["wiring"].get("client_secret").is_none());
        assert!(structured["wiring"].get("env_vars").is_none());
        assert!(
            !body.to_string().contains("minted-secret-never-echoed"),
            "the secret reached the response: {body}"
        );
    }

    // ---- #771's refusal arms: each tool surfaces the platform's
    // scope 403 verbatim.

    #[tokio::test]
    async fn resize_surfaces_a_missing_write_scope_verbatim() {
        // A running row: the stop lands, the resize 403s, and the
        // restart attempt 403s too — both lines surface verbatim.
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                403,
                forbidden_doc("token is missing the required scope instances:write"),
            ),
            (
                "PATCH /api/v1/instances/i1/start",
                403,
                forbidden_doc("token is missing the required scope instances:write"),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            "fvpat_read_only",
            "instances_resize",
            json!({"id": "i1", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "resize");
        assert_eq!(
            structured["error"],
            "403 Forbidden: token is missing the required scope instances:write"
        );
        // The restart was attempted. The canned GET always answers the
        // same row, so the race guard sees "running" here; the
        // start-refusal's own surfacing is unit-tested below against a
        // row that stays stopped.
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .any(|head| head.starts_with("patch /api/v1/instances/i1/start"))
        );
    }

    #[tokio::test]
    async fn gateway_surfaces_a_missing_write_scope_verbatim() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
            (
                "POST /api/v1/access-gateways/g1/attachments",
                403,
                forbidden_doc("token is missing the required scope gateways:write"),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            "fvpat_gateways_read",
            "gateway",
            json!({"action": "attach", "instance_id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "403 Forbidden: token is missing the required scope gateways:write"
        );
    }

    #[tokio::test]
    async fn custom_domain_surfaces_a_missing_write_scope_verbatim() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "POST /api/v1/access-domains",
                403,
                forbidden_doc("token is missing the required scope gateways:write"),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            "fvpat_gateways_read",
            "custom_domain",
            json!({"action": "create", "domain": "agent.example.com"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "403 Forbidden: token is missing the required scope gateways:write"
        );
    }

    #[tokio::test]
    async fn sso_surfaces_a_missing_write_scope_verbatim() {
        let server = testapi::serve(&[(
            "POST /api/v1/instances/i1/connect-pocketid",
            403,
            forbidden_doc("token is missing the required scope instances:write"),
        )]);
        let (_, body) = tools_call(
            &app(&server),
            "fvpat_instances_read",
            "sso",
            json!({"action": "connect", "instance_id": "i1",
                    "pocket_id_instance_id": "p1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "403 Forbidden: token is missing the required scope instances:write"
        );
    }

    #[tokio::test]
    async fn the_gateway_scope_offers_the_two_gateway_tools() {
        let server = testapi::serve(&[("/api/v1/me", 200, me_doc(&["gateways:read"]))]);
        assert_eq!(
            listed_tools(&server, "fvpat_gateways_read").await,
            ["custom_domain", "gateway", "topup", "whoami"]
        );
    }

    #[tokio::test]
    async fn a_start_failure_after_the_resize_reports_both_state_and_new_allocation() {
        let quote = json!({"cpu_cores": "2", "memory_mb": 2048, "storage_gb": 10,
            "monthly_cents": 900, "stopped_monthly_cents": 40,
            "monthly": "$9.00/mo · billed hourly",
            "stopped": "$0.40 while stopped"})
        .to_string();
        let server = testapi::serve(&[
            // The row is already stopped, so the start is the only
            // transition and the canned GET can keep answering the
            // stopped row for the post-failure re-read.
            ("GET /api/v1/instances/i1", 200, resize_stopped_doc()),
            ("PATCH /api/v1/instances/i1/stop", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                200,
                resize_resized_doc(),
            ),
            (
                "GET /api/v1/pricing/quote?cpu_cores=2&memory_mb=2048&storage_gb=10",
                200,
                quote,
            ),
            (
                "PATCH /api/v1/instances/i1/start",
                403,
                forbidden_doc("the org wallet needs funds — top up at /billing/topup"),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "2", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "start");
        assert_eq!(structured["steps"]["resize"], "done");
        assert_eq!(structured["steps"]["start"], "failed");
        assert_eq!(structured["new_allocation"]["memory_mb"], 2048);
        assert_eq!(structured["price"]["monthly_cents"], 900);
        assert_eq!(
            structured["start_error"],
            "403 Forbidden: the org wallet needs funds — top up at /billing/topup"
        );
    }

    #[tokio::test]
    async fn a_stop_failure_reports_the_step_and_actual_state() {
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_running_doc()),
            (
                "PATCH /api/v1/instances/i1/stop",
                403,
                forbidden_doc("the org wallet needs funds — top up at /billing/topup"),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], false);
        assert_eq!(structured["step"], "stop");
        assert_eq!(structured["steps"]["stop"], "failed");
        assert_eq!(structured["instance"]["status"], "running");
        // Neither the resize nor the start rode.
        assert!(
            (0..server.head_count())
                .map(|n| server.head(n).to_lowercase())
                .all(
                    |head| !head.starts_with("patch /api/v1/instances/i1/resize")
                        && !head.starts_with("patch /api/v1/instances/i1/start")
                )
        );
    }

    #[tokio::test]
    async fn resize_survives_a_price_outage_and_a_bad_cpu_shape_is_local() {
        // The quote leg is best-effort: the resize still reports.
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, resize_stopped_doc()),
            (
                "PATCH /api/v1/instances/i1/resize",
                200,
                resize_resized_doc(),
            ),
            (
                "GET /api/v1/pricing/quote?cpu_cores=2&memory_mb=2048&storage_gb=10",
                500,
                r#"{"errors":[{"detail":"pricing exploded"}]}"#.to_string(),
            ),
            (
                "PATCH /api/v1/instances/i1/start",
                200,
                resize_starting_doc(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "2", "memory_mb": 2048}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["ok"], true);
        assert!(
            structured["price"]["error"]
                .as_str()
                .unwrap()
                .contains("pricing exploded"),
            "price: {}",
            structured["price"]
        );

        // A query-shaping cpu never rides the wire.
        let app = crate::build_router("http://127.0.0.1:1", &[]);
        let (_, body) = tools_call(
            &app,
            PAT_FULL,
            "instances_resize",
            json!({"id": "i1", "cpu": "0.5&storage_gb=1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert_eq!(
            result(&body)["content"][0]["text"],
            "invalid cpu cores: 0.5&storage_gb=1"
        );
    }

    #[tokio::test]
    async fn custom_domain_list_names_every_guard_state() {
        let domains = json!({"data": [
            {"type": "access_domain", "id": "d1", "attributes": {
                "id": "d1", "domain": "a.example.com", "kind": "custom",
                "state": "failed", "organization_id": "01JORG1",
                "public_serving": false, "private_serving": false}},
            {"type": "access_domain", "id": "d2", "attributes": {
                "id": "d2", "domain": "b.example.com", "kind": "custom",
                "state": "needs_attention", "organization_id": "01JORG1",
                "public_serving": false, "private_serving": false}},
            {"type": "access_domain", "id": "d3", "attributes": {
                "id": "d3", "domain": "c.example.com", "kind": "custom",
                "state": "suspended", "organization_id": "01JORG1",
                "public_serving": false, "private_serving": false}},
            {"type": "access_domain", "id": "d4", "attributes": {
                "id": "d4", "domain": "d.example.com", "kind": "custom",
                "state": "mystery", "organization_id": "01JORG1",
                "public_serving": false, "private_serving": false}}
        ]})
        .to_string();
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            ("/api/v1/organizations/01JORG1/access-domains", 200, domains),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
        ]);
        let (_, body) = tools_call(&app(&server), PAT_FULL, "custom_domain", json!({})).await;
        let rows = result(&body)["structuredContent"]["domains"]
            .as_array()
            .unwrap();
        let codes: Vec<&str> = rows
            .iter()
            .map(|row| row["serving"]["reason_code"].as_str().unwrap())
            .collect();
        assert_eq!(codes, ["failed", "needs_attention", "suspended", "unknown"]);
        assert!(rows.iter().all(|row| row["live"] == false));
    }

    #[tokio::test]
    async fn sso_status_reads_a_wired_row() {
        let wiring = json!({"data": {"type": "pocket_id_wiring", "id": "w1",
            "attributes": {"id": "w1", "instance_id": "i1",
                           "pocket_id_instance_id": "p1",
                           "pocket_id_client_id": "pid-1",
                           "pocket_id_secret_id": "sec-1",
                           "wired_at": "2026-11-14T00:00:00Z"}}})
        .to_string();
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            ("GET /api/v1/instances/i1/pocket-id-wiring", 200, wiring),
        ]);
        let (_, body) =
            tools_call(&app(&server), PAT_FULL, "sso", json!({"instance_id": "i1"})).await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["wired"], true);
        assert_eq!(structured["wiring"]["pocket_id_client_id"], "pid-1");
    }

    #[tokio::test]
    async fn sso_connect_falls_back_to_the_connect_row_when_the_read_back_misses() {
        let wiring = json!({"id": "w1", "instance_id": "i1",
            "pocket_id_instance_id": "p1", "pocket_id_client_id": "pid-1",
            "pocket_id_secret_id": "sec-1", "wired_at": "2026-11-14T00:00:00Z"})
        .to_string();
        let server = testapi::serve(&[
            ("POST /api/v1/instances/i1/connect-pocketid", 201, wiring),
            (
                "GET /api/v1/instances/i1/pocket-id-wiring",
                404,
                r#"{"errors":[]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "sso",
            json!({"action": "connect", "instance_id": "i1",
                    "pocket_id_instance_id": "p1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["wiring"]["pocket_id_secret_id"], "sec-1");
        assert_eq!(structured["status_error"], Value::Null);
    }

    #[tokio::test]
    async fn sso_connect_keeps_the_committed_row_when_the_read_back_is_empty() {
        let wiring = json!({"id": "w1", "instance_id": "i1",
            "pocket_id_instance_id": "p1", "pocket_id_client_id": "pid-1",
            "pocket_id_secret_id": "sec-1", "wired_at": "2026-11-14T00:00:00Z"})
        .to_string();
        let server = testapi::serve(&[
            ("POST /api/v1/instances/i1/connect-pocketid", 201, wiring),
            (
                "GET /api/v1/instances/i1/pocket-id-wiring",
                200,
                r#"{"data":[]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "sso",
            json!({"action": "connect", "instance_id": "i1",
                    "pocket_id_instance_id": "p1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["wiring"]["pocket_id_secret_id"], "sec-1");
        assert_eq!(
            structured["status_error"],
            "the API returned no pocket id wiring"
        );
    }

    #[tokio::test]
    async fn sso_status_surfaces_a_wiring_read_failure_verbatim() {
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            (
                "GET /api/v1/instances/i1/pocket-id-wiring",
                500,
                r#"{"errors":[{"detail":"wiring read exploded"}]}"#.to_string(),
            ),
        ]);
        let (_, body) =
            tools_call(&app(&server), PAT_FULL, "sso", json!({"instance_id": "i1"})).await;
        assert_eq!(result(&body)["isError"], true);
        assert!(
            result(&body)["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("wiring read exploded"),
            "text: {}",
            result(&body)["content"][0]["text"]
        );
    }

    #[tokio::test]
    async fn sso_connect_keeps_the_committed_row_when_the_read_back_errors() {
        let wiring = json!({"id": "w1", "instance_id": "i1",
            "pocket_id_instance_id": "p1", "pocket_id_client_id": "pid-1",
            "pocket_id_secret_id": "sec-1", "wired_at": "2026-11-14T00:00:00Z"})
        .to_string();
        let server = testapi::serve(&[
            ("POST /api/v1/instances/i1/connect-pocketid", 201, wiring),
            (
                "GET /api/v1/instances/i1/pocket-id-wiring",
                500,
                r#"{"errors":[{"detail":"read back exploded"}]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "sso",
            json!({"action": "connect", "instance_id": "i1",
                    "pocket_id_instance_id": "p1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["wired"], true);
        assert_eq!(structured["wiring"]["pocket_id_secret_id"], "sec-1");
        assert!(
            structured["status_error"]
                .as_str()
                .unwrap()
                .contains("read back exploded"),
            "status_error: {}",
            structured["status_error"]
        );
    }

    #[tokio::test]
    async fn gateway_attach_surfaces_a_non_404_verbatim() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                200,
                gateway_doc(),
            ),
            (
                "POST /api/v1/access-gateways/g1/attachments",
                500,
                r#"{"errors":[{"detail":"pairing exploded"}]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "gateway",
            json!({"action": "attach", "instance_id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert!(
            result(&body)["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("pairing exploded"),
            "text: {}",
            result(&body)["content"][0]["text"]
        );
    }

    #[tokio::test]
    async fn gateway_attach_without_a_gateway_refuses_honestly() {
        let server = testapi::serve(&[
            ("/api/v1/organizations", 200, orgs_doc()),
            (
                "/api/v1/organizations/01JORG1/access-gateway",
                404,
                r#"{"errors":[]}"#.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "gateway",
            json!({"action": "attach", "instance_id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("no access gateway"), "text: {text}");
        assert!(text.contains("Personal (personal)"), "text: {text}");
    }

    #[tokio::test]
    async fn the_parity_tools_refuse_missing_arguments_locally() {
        // A dead origin: reaching the wire would mean the local check
        // did not fire.
        let app = crate::build_router("http://127.0.0.1:1", &[]);
        let cases = [
            (
                "instances_resize",
                json!({"id": "i1"}),
                "nothing to resize — pass at least one of cpu, memory_mb, storage_gb",
            ),
            (
                "gateway",
                json!({"action": "attach"}),
                "instance_id is required for attach and detach",
            ),
            (
                "custom_domain",
                json!({"action": "create"}),
                "domain is required for create",
            ),
            (
                "custom_domain",
                json!({"action": "verify"}),
                "id is required for verify and delete",
            ),
            (
                "sso",
                json!({"action": "connect", "instance_id": "i1"}),
                "pocket_id_instance_id is required for connect",
            ),
        ];
        for (tool, arguments, expected) in cases {
            let (_, body) = tools_call(&app, PAT_FULL, tool, arguments).await;
            assert_eq!(result(&body)["isError"], true, "tool: {tool}");
            assert_eq!(
                result(&body)["content"][0]["text"],
                expected,
                "tool: {tool}"
            );
        }
    }

    #[tokio::test]
    async fn backups_configure_status_and_run_answer_their_rows() {
        // Configure: the create arm (404 read → POST).
        let setting = json!({"data": {"type": "backup_setting", "id": "set1",
            "attributes": {"id": "set1", "instance_id": "i1", "bucket": "b",
                           "endpoint": "https://e.example", "access_key_id": "KEY",
                           "retention_keep": 7, "enabled": true}}});
        let server = testapi::serve(&[
            (
                "GET /api/v1/instances/i1/backup-setting",
                404,
                r#"{"errors": []}"#.into(),
            ),
            (
                "POST /api/v1/instances/i1/backup-setting",
                201,
                setting.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "backups_configure",
            json!({"instance_id": "i1", "endpoint": "https://e.example",
                    "bucket": "b", "access_key_id": "KEY"}),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["bucket"], "b");

        // Status: settings row + latest run.
        let run = json!({"data": [
            {"type": "backup_run", "id": "r9",
             "attributes": {"id": "r9", "kind": "manual", "status": "succeeded",
                            "snapshot_id": "aaaa"}}]});
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            (
                "GET /api/v1/instances/i1/backup-setting",
                200,
                setting.to_string(),
            ),
            (
                "GET /api/v1/instances/i1/backup-runs?limit=1",
                200,
                run.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "backups_status",
            json!({"instance_id": "i1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["backup_setting"]["id"], "set1");
        assert_eq!(structured["latest_run"]["snapshot_id"], "aaaa");

        // Run: the flat row.
        let started_run = r#"{"id":"r10","kind":"manual","status":"running","instance_id":"i1"}"#;
        let server = testapi::serve(&[(
            "POST /api/v1/instances/i1/backup-runs",
            201,
            started_run.to_string(),
        )]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "backups_run",
            json!({"instance_id": "i1"}),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["status"], "running");
    }

    #[tokio::test]
    async fn the_wallet_trio_and_topup_answer() {
        let wallet = json!({"data": {"type": "wallet", "id": "w1",
            "attributes": {"id": "w1", "organization_id": "01JORG1",
                           "balance": 400, "paywall_waived": false}}});
        let server = testapi::serve(&[
            (
                "GET /api/v1/organizations/01JORG1/wallet",
                200,
                wallet.to_string(),
            ),
            (
                "GET /api/v1/organizations/01JORG1/wallet/runway",
                200,
                r#"{"balance_cents":400,"burn_micro_cents_per_hour":0,"runway_hours":"infinity"}"#
                    .to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "wallet_balance",
            json!({"organization_id": "01JORG1"}),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["balance"], 400);

        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "wallet_runway",
            json!({"organization_id": "01JORG1"}),
        )
        .await;
        assert_eq!(
            result(&body)["structuredContent"]["runway_hours"],
            "infinity"
        );

        // Ledger: the keyset page with its next cursor.
        let ledger = json!({
            "data": [{"type": "ledger_entry", "id": "e2",
                      "attributes": {"id": "e2", "amount": -5, "type": "usage"}}],
            "links": {"next":
                "/api/v1/wallets/w1/ledger-entries?page[limit]=25&sort=-id&page[after]=Q1VCUw"}
        });
        let server = testapi::serve(&[
            (
                "GET /api/v1/organizations/01JORG1/wallet",
                200,
                wallet.to_string(),
            ),
            (
                "GET /api/v1/wallets/w1/ledger-entries?page[limit]=25&sort=-id",
                200,
                ledger.to_string(),
            ),
        ]);
        let (_, body) = tools_call(
            &app(&server),
            PAT_FULL,
            "wallet_ledger",
            json!({"organization_id": "01JORG1"}),
        )
        .await;
        let structured = &result(&body)["structuredContent"];
        assert_eq!(structured["entries"][0]["id"], "e2");
        assert_eq!(structured["next_cursor"], "Q1VCUw");

        // Topup: the URL, and no upstream call at all.
        let bare = testapi::serve(&[]);
        let (_, body) = tools_call(&app(&bare), PAT_FULL, "topup", json!({})).await;
        assert_eq!(
            result(&body)["structuredContent"]["url"],
            format!("{}/billing/topup", bare.base_url)
        );
        assert_eq!(bare.head_count(), 0);
    }

    // ---- the elicitation gate (destroy + restore): the MRTR flow
    // over the 2026-07-28 stateless rev, and the honest refusals.

    /// A tools/call POST in the 2026-07-28 stateless shape: the
    /// per-request _meta names the rev and the client's capabilities
    /// (rmcp's `client_capabilities()` reads exactly these); a confirm
    /// round's echo — inputResponses + requestState — rides the
    /// params' top level.
    async fn stateless_tools_call(
        app: &Router,
        bearer: &str,
        name: &str,
        arguments: Value,
        elicitation: bool,
        confirm: Option<(&Value, &str)>,
    ) -> (StatusCode, Value) {
        let mut params = json!({
            "name": name,
            "arguments": arguments,
            "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": if elicitation {
                    json!({"elicitation": {}})
                } else {
                    json!({})
                }
            }
        });
        if let Some((responses, state)) = confirm {
            params["inputResponses"] = responses.clone();
            params["requestState"] = json!(state);
        }
        mcp(
            app,
            json!({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": params}),
            Some(bearer),
        )
        .await
    }

    const PAT_CAPABLE: &str = "fvpat_elicitation_client";

    /// The yes/no confirm response under the `confirm` key.
    fn confirm_response(answer: &str) -> Value {
        json!({"confirm": {"action": "accept", "content": {"confirm": answer}}})
    }

    /// The destructive pair's upstream: /me with the full grant (the
    /// first-round scope check reads it before the resolve), the
    /// resolve read, and the DELETE.
    fn destroy_upstream() -> CannedApi {
        let deleted = r#"{"id":"i1","name":"web","slug":"web-a1b2","status":"deleting"}"#;
        testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            ("DELETE /api/v1/instances/i1", 200, deleted.to_string()),
        ])
    }

    #[tokio::test]
    async fn a_client_without_the_capability_gets_the_honest_error_and_nothing_runs() {
        // The 2025-11-25 handshake-rev shape (no per-request
        // capabilities exist there): the tool refuses, the verb never
        // runs — never a silent no-op, never a protocol crash. Both
        // destructive tools, zero upstream calls: the capability
        // check precedes even the scope read.
        let restore_args = json!({"instance_id": "i1", "backup_run_id": RUN_ID});
        for (tool, arguments) in [
            ("instances_destroy", json!({"id": "i1"})),
            ("backups_restore", restore_args.clone()),
        ] {
            let server = destroy_upstream();
            let (_, body) = tools_call(&app(&server), PAT_FULL, tool, arguments.clone()).await;
            assert_eq!(result(&body)["isError"], true, "tool: {tool}");
            let text = result(&body)["content"][0]["text"].as_str().unwrap();
            assert!(
                text.contains("cannot confirm destructive actions"),
                "tool: {tool}, text: {text}"
            );
            assert!(text.contains(tool), "tool: {tool}, text: {text}");
            assert!(text.contains("panel"), "tool: {tool}, text: {text}");
            assert_eq!(
                server.head_count(),
                0,
                "tool: {tool} — no upstream call may go out"
            );

            // Same posture on the 2026-07-28 rev without the
            // capability declared: the stateless rev carries
            // capabilities per request, and this client declares none.
            let server = destroy_upstream();
            let (_, body) =
                stateless_tools_call(&app(&server), PAT_FULL, tool, arguments, false, None).await;
            assert_eq!(result(&body)["isError"], true, "tool: {tool}");
            assert!(
                result(&body)["content"][0]["text"]
                    .as_str()
                    .unwrap()
                    .contains("cannot confirm destructive actions"),
                "tool: {tool}"
            );
            assert_eq!(server.head_count(), 0, "tool: {tool}");
        }
    }

    #[tokio::test]
    async fn a_capable_clients_first_destroy_round_is_the_question() {
        let server = destroy_upstream();
        let (_, body) = stateless_tools_call(
            &app(&server),
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;
        // The intermediate result: input_required, the confirm
        // question naming the instance (name/slug — the Elixir
        // server's copy), and the sealed state.
        assert_eq!(result(&body)["resultType"], "input_required");
        let question = &result(&body)["inputRequests"]["confirm"];
        assert_eq!(question["method"], "elicitation/create");
        let message = question["params"]["message"].as_str().unwrap();
        assert!(
            message.contains("destroy instance web (web-a1b2)"),
            "message: {message}"
        );
        assert!(
            message.contains("All data is deleted"),
            "message: {message}"
        );
        assert!(
            result(&body)["requestState"]
                .as_str()
                .is_some_and(|s| !s.is_empty()),
            "the sealed state rides: {}",
            result(&body)
        );
        // Only the scope read and the resolve went out — the DELETE
        // waits for the yes. Order pinned: the scope check reads /me
        // BEFORE the resolve (Elixir's require_scope → resolve → ask).
        assert_eq!(server.head_count(), 2);
        assert!(
            server.head(0).to_lowercase().starts_with("get /api/v1/me"),
            "the scope check reads /me first"
        );
        assert!(
            server
                .head(1)
                .to_lowercase()
                .starts_with("get /api/v1/instances/i1")
        );
    }

    #[tokio::test]
    async fn a_read_only_token_gets_the_scope_refusal_before_the_question() {
        // Elixir parity (require_scope before ask_confirm): the
        // domain write scope is checked BEFORE the human is asked —
        // a read-only token never sees a confirm question, and the
        // instance resolve never even runs (one /me read, then the
        // refusal). The confirm-round retry path doesn't re-check.
        let arms = [
            (
                "instances_destroy",
                "instances:read",
                "instances:write",
                json!({"id": "i1"}),
            ),
            (
                "backups_restore",
                "backups:read",
                "backups:write",
                json!({"instance_id": "i1", "backup_run_id": RUN_ID}),
            ),
        ];
        for (tool, granted, required, arguments) in arms {
            let server = testapi::serve(&[
                ("/api/v1/me", 200, me_doc(&[granted])),
                ("GET /api/v1/instances/i1", 200, instance_doc()),
            ]);
            let (_, body) =
                stateless_tools_call(&app(&server), PAT_CAPABLE, tool, arguments, true, None).await;
            assert_eq!(result(&body)["isError"], true, "tool: {tool}");
            assert_eq!(
                result(&body)["content"][0]["text"],
                format!("this token lacks the {required} scope"),
                "tool: {tool}"
            );
            // The /me read alone — no resolve, no question.
            assert_eq!(server.head_count(), 1, "tool: {tool}");
            assert!(
                result(&body)["inputRequests"].is_null(),
                "tool: {tool} — never a question"
            );
        }
    }

    #[tokio::test]
    async fn a_yes_round_runs_the_delete() {
        let server = destroy_upstream();
        let app = app(&server);
        let (_, first) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;
        let sealed = result(&first)["requestState"].as_str().unwrap().to_string();
        let yes = confirm_response("yes");

        let (_, body) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            Some((&yes, &sealed)),
        )
        .await;
        assert_eq!(result(&body)["isError"], false);
        assert_eq!(result(&body)["structuredContent"]["status"], "deleting");
        // The DELETE went out on the confirm round (after the first
        // round's /me + resolve).
        assert!(
            server
                .head(2)
                .to_lowercase()
                .starts_with("delete /api/v1/instances/i1")
        );
    }

    #[tokio::test]
    async fn a_no_or_decline_cancels_without_touching_anything() {
        for answer in [
            confirm_response("no"),
            json!({"confirm": {"action": "decline"}}),
            json!({"confirm": {"action": "cancel"}}),
        ] {
            let server = destroy_upstream();
            let app = app(&server);
            let (_, first) = stateless_tools_call(
                &app,
                PAT_CAPABLE,
                "instances_destroy",
                json!({"id": "i1"}),
                true,
                None,
            )
            .await;
            let sealed = result(&first)["requestState"].as_str().unwrap().to_string();

            let (_, body) = stateless_tools_call(
                &app,
                PAT_CAPABLE,
                "instances_destroy",
                json!({"id": "i1"}),
                true,
                Some((&answer, &sealed)),
            )
            .await;
            assert_eq!(result(&body)["isError"], false);
            assert_eq!(
                result(&body)["content"][0]["text"],
                "cancelled. Nothing was changed"
            );
            // The scope read + resolve alone — the DELETE never went
            // out.
            assert_eq!(server.head_count(), 2, "answer: {answer}");
        }
    }

    #[tokio::test]
    async fn a_resent_confirm_cannot_steer_a_different_instance() {
        // The question named i1; the retry's arguments claim i2. The
        // target that runs is the sealed one — i1.
        let deleted = r#"{"id":"i1","name":"web","slug":"web-a1b2","status":"deleting"}"#;
        let server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            ("DELETE /api/v1/instances/i1", 200, deleted.to_string()),
            // i2 exists on the read side only — a DELETE to i2 would
            // land on the 404 default arm and fail loudly.
            ("GET /api/v1/instances/i2", 200, instance_doc()),
        ]);
        let app = app(&server);
        let (_, first) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;
        let sealed = result(&first)["requestState"].as_str().unwrap().to_string();

        let (_, body) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i2"}), // the steering attempt
            true,
            Some((&confirm_response("yes"), &sealed)),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["id"], "i1");
        assert!(
            server
                .head(2)
                .to_lowercase()
                .starts_with("delete /api/v1/instances/i1"),
            "the target that runs is the sealed one, not the re-sent id"
        );
    }

    #[tokio::test]
    async fn a_tampered_or_cross_tool_or_cross_token_seal_refuses() {
        let server = destroy_upstream();
        let router = app(&server);
        let (_, first) = stateless_tools_call(
            &router,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;
        let sealed = result(&first)["requestState"].as_str().unwrap().to_string();

        // Tampered state: integrity fails, one honest line.
        let tampered = format!("{}x", &sealed[..sealed.len() - 1]);
        let (_, body) = stateless_tools_call(
            &router,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            Some((&confirm_response("yes"), &tampered)),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert!(
            result(&body)["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("invalid, expired, or from another token")
        );

        // A DIFFERENT token cannot spend this client's seal.
        let (_, body) = stateless_tools_call(
            &router,
            "fvpat_someone_else",
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            Some((&confirm_response("yes"), &sealed)),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);

        // A seal from the OTHER destructive tool never opens here.
        let restore_server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("GET /api/v1/instances/i1", 200, instance_doc()),
        ]);
        let (_, restore_first) = stateless_tools_call(
            &app(&restore_server),
            PAT_CAPABLE,
            "backups_restore",
            json!({"instance_id": "i1", "backup_run_id": "11111111-2222-3333-4444-555555555555"}),
            true,
            None,
        )
        .await;
        let restore_seal = result(&restore_first)["requestState"].as_str().unwrap();
        let (_, body) = stateless_tools_call(
            &router,
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            Some((&confirm_response("yes"), restore_seal)),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert!(
            result(&body)["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("another action")
        );
        // No DELETE went out in any of these arms — the first round's
        // /me + resolve are the only calls.
        assert_eq!(server.head_count(), 2);
    }

    #[tokio::test]
    async fn restore_refuses_a_tampered_or_destroy_minted_seal() {
        // The cross-tool DIRECTION the destroy test doesn't pin: a
        // DESTROY-minted seal presented to backups_restore never
        // opens — and neither does a tampered one. Zero upstream
        // calls on these rounds.
        let restore_server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("GET /api/v1/instances/i1", 200, instance_doc()),
        ]);
        let restore_router = app(&restore_server);
        let arguments = json!({"instance_id": "i1", "backup_run_id": RUN_ID});

        // A destroy seal, minted for the same token.
        let (_, destroy_first) = stateless_tools_call(
            &app(&destroy_upstream()),
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;
        let destroy_seal = result(&destroy_first)["requestState"]
            .as_str()
            .unwrap()
            .to_string();

        // Tampered: integrity fails — the single INVALID_SEAL line.
        let tampered = format!("{}x", &destroy_seal[..destroy_seal.len() - 1]);
        let (_, body) = stateless_tools_call(
            &restore_router,
            PAT_CAPABLE,
            "backups_restore",
            arguments.clone(),
            true,
            Some((&confirm_response("yes"), &tampered)),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert!(
            result(&body)["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("invalid, expired, or from another token")
        );

        // Untampered but the other tool's: the WRONG_TOOL line.
        let (_, body) = stateless_tools_call(
            &restore_router,
            PAT_CAPABLE,
            "backups_restore",
            arguments,
            true,
            Some((&confirm_response("yes"), &destroy_seal)),
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        assert!(
            result(&body)["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("another action")
        );
        // Neither confirm round reached the wire — the restore never
        // went out.
        assert_eq!(restore_server.head_count(), 0);
    }

    #[tokio::test]
    async fn a_foreign_instance_404s_before_the_question_on_both_destructive_tools() {
        // The not-found posture surfaces BEFORE the confirm round —
        // no question for an instance that isn't the caller's. The
        // scope check still reads /me first, so it's in the fixture.
        let arguments = [
            ("instances_destroy", json!({"id": "ghost"})),
            (
                "backups_restore",
                json!({"instance_id": "ghost", "backup_run_id": RUN_ID}),
            ),
        ];
        for (tool, arguments) in arguments {
            let server = testapi::serve(&[
                ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
                (
                    "GET /api/v1/instances/ghost",
                    404,
                    r#"{"errors": []}"#.into(),
                ),
            ]);
            let (_, body) =
                stateless_tools_call(&app(&server), PAT_CAPABLE, tool, arguments, true, None).await;
            assert_eq!(result(&body)["isError"], true, "tool: {tool}");
            assert_eq!(
                result(&body)["content"][0]["text"],
                "no such instance (or it's not yours)",
                "tool: {tool}"
            );
            // /me (scope) then the failed resolve — no question.
            assert_eq!(server.head_count(), 2, "tool: {tool}");
        }
    }

    #[tokio::test]
    async fn backups_status_surfaces_a_broken_settings_read_verbatim() {
        // A non-404 failure on the settings read (an upstream 500)
        // surfaces the API's own words — never a silent "not
        // configured" (that answer belongs to 404 alone).
        let server = testapi::serve(&[
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            (
                "GET /api/v1/instances/i1/backup-setting",
                500,
                r#"{"errors": [{"detail": "the settings read exploded"}]}"#.into(),
            ),
        ]);
        let (_, body) = stateless_tools_call(
            &app(&server),
            PAT_CAPABLE,
            "backups_status",
            json!({"instance_id": "i1"}),
            true,
            None,
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("the settings read exploded"), "text: {text}");
    }

    #[tokio::test]
    async fn a_row_without_name_fields_falls_back_to_the_id_in_the_question() {
        // The question always names SOMETHING — a row without name or
        // slug (an unexpected shape) names the id twice rather than
        // panic or blank.
        let bare = json!({"data": {"type": "instance", "id": "i1",
            "attributes": {"status": "running"}}});
        let server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("GET /api/v1/instances/i1", 200, bare.to_string()),
        ]);
        let (_, body) = stateless_tools_call(
            &app(&server),
            PAT_CAPABLE,
            "instances_destroy",
            json!({"id": "i1"}),
            true,
            None,
        )
        .await;
        let message = result(&body)["inputRequests"]["confirm"]["params"]["message"]
            .as_str()
            .unwrap();
        assert_eq!(
            message,
            "destroy instance i1 (i1). All data is deleted. Confirm?"
        );
    }

    const RUN_ID: &str = "11111111-2222-3333-4444-555555555555";

    #[tokio::test]
    async fn restores_run_id_fence_refuses_before_asking() {
        // The Elixir schema's uuid pattern: a garbage run id gets its
        // refusal BEFORE the question — a confirm round trip for an
        // unrestorable id is wasted work for the human.
        let server = testapi::serve(&[]);
        let (_, body) = stateless_tools_call(
            &app(&server),
            PAT_CAPABLE,
            "backups_restore",
            json!({"instance_id": "i1", "backup_run_id": "r9"}),
            true,
            None,
        )
        .await;
        assert_eq!(result(&body)["isError"], true);
        let text = result(&body)["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("invalid backup_run_id r9"), "text: {text}");
        assert_eq!(server.head_count(), 0);
    }

    #[tokio::test]
    async fn restore_asks_then_runs_or_cancels_on_the_answer() {
        let restored = r#"{"id":"r10","kind":"restore","status":"running","instance_id":"i1","restored_from":"running"}"#;
        let server = testapi::serve(&[
            ("/api/v1/me", 200, me_doc(&ALL_SCOPES)),
            ("GET /api/v1/instances/i1", 200, instance_doc()),
            (
                &format!("POST /api/v1/instances/i1/backup-runs/{RUN_ID}/restore"),
                201,
                restored.to_string(),
            ),
        ]);
        let app = app(&server);

        // The question names the run AND the instance.
        let (_, first) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "backups_restore",
            json!({"instance_id": "i1", "backup_run_id": RUN_ID}),
            true,
            None,
        )
        .await;
        assert_eq!(result(&first)["resultType"], "input_required");
        let message = result(&first)["inputRequests"]["confirm"]["params"]["message"]
            .as_str()
            .unwrap();
        assert!(
            message.contains(&format!(
                "restore snapshot {RUN_ID} onto instance web (web-a1b2)"
            )),
            "message: {message}"
        );
        assert!(message.contains("OVERWRITTEN"), "message: {message}");
        assert_eq!(
            server.head_count(),
            2,
            "the scope read and the resolve only — the restore never went out yet"
        );

        // Yes: the restore POST rides.
        let sealed = result(&first)["requestState"].as_str().unwrap().to_string();
        let (_, body) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "backups_restore",
            json!({"instance_id": "i1", "backup_run_id": RUN_ID}),
            true,
            Some((&confirm_response("yes"), &sealed)),
        )
        .await;
        assert_eq!(result(&body)["structuredContent"]["kind"], "restore");
        assert!(server.head(2).to_lowercase().starts_with(&format!(
            "post /api/v1/instances/i1/backup-runs/{run_id}/restore",
            run_id = RUN_ID.to_lowercase()
        )),);

        // No: nothing was changed.
        let (_, first) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "backups_restore",
            json!({"instance_id": "i1", "backup_run_id": RUN_ID}),
            true,
            None,
        )
        .await;
        let sealed = result(&first)["requestState"].as_str().unwrap().to_string();
        let (_, body) = stateless_tools_call(
            &app,
            PAT_CAPABLE,
            "backups_restore",
            json!({"instance_id": "i1", "backup_run_id": RUN_ID}),
            true,
            Some((&confirm_response("no"), &sealed)),
        )
        .await;
        assert_eq!(
            result(&body)["content"][0]["text"],
            "cancelled. Nothing was changed"
        );
        assert_eq!(
            server.head_count(),
            5,
            "two scope+resolve rounds and one restore — the no-arm adds nothing"
        );
    }
}
