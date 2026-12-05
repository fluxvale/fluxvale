import { expect, test } from "@playwright/test";
import { waitForLiveViewJoin } from "./helpers/live-view";
import { runtimeFor } from "./helpers/runtime";
import { signIn } from "./helpers/sign-in";
import { TestInbox } from "./helpers/test-inbox";

// #996 slice 1: Terence's case end to end — a dashboard open in a
// browser while an instance arrives through the member API (the MCP
// server's exact two-call sequence, apps/mcp/src/upstream.rs
// instances_deploy: POST /api/v1/instances, then PATCH …/deploy).
// The create rides the org's collection topic (no open session holds
// the new row's per-instance topic); the dashboard re-reads under the
// actor and re-streams the row — no reload, no navigation. The deploy
// PATCH rides the per-instance topic the create handler took. The
// assertion is the row's live presence, not its progress: no wait for
// Running.
//
// Runs wherever TestInbox is reachable — local and staging (ADR-0024);
// never production (sign-in sends a real email and JIT-provisions a
// user — not a read-only action).

const testInboxToken = process.env.E2E_TESTINBOX_TOKEN;
const runId = process.env.E2E_RUN_ID ?? `run${Date.now()}`;
const runtime = runtimeFor(process.env.BASE_URL);

// #887 failure-safe cleanup: armed the moment the create answers, so a
// failed assertion never leaks the row — the delete rides the machine
// API with the very PAT the spec minted (the onboarding pattern). A
// never-deployed row hard-deletes synchronously; a deployed row tears
// down; either way the stack sheds it and every step swallows itself.
let liveInstance: { id: string; token: string } | null = null;

test.afterEach(async ({ request }) => {
  const target = liveInstance;
  liveInstance = null;

  if (!target) return;

  await request
    .delete(`/api/v1/instances/${target.id}`, {
      headers: { authorization: `Bearer ${target.token}` },
    })
    .catch(() => null);
});

test.skip(
  runtime === "production",
  "sign-in sends a real email and JIT-provisions a user — not a read-only action (ADR-0024)",
);

test.skip(
  !testInboxToken,
  "E2E_TESTINBOX_TOKEN not set — bootstrap the stack first (apps/e2e/README.md)",
);

test(
  "an instance created through the API appears on the open dashboard without a reload (#996)",
  async ({ page, request }) => {
    // Sign-in, mint, three API calls, two dashboard loads: seconds each
    // but they add up through a real edge — above the 30s default.
    test.setTimeout(2 * 60_000);

    const email = `test+dash-live-${runId}-r${test.info().retry}@fluxvale.com`;
    await signIn(page, new TestInbox(request, testInboxToken!), email);

    // Machine credential with the TWO scopes the sequence needs:
    // catalog:read resolves the app + version, instances:write creates,
    // deploys, and (cleanup) destroys. The grouped picker's two clicks,
    // one reveal — the onboarding spec's mint steps.
    await page.goto("/settings/developer#api-tokens");
    await waitForLiveViewJoin(page);
    await page.getByTestId("api-token-name-input").fill("dashboard-live-create");
    await page.getByTestId("api-token-scope-catalog-read").click();
    await page.getByTestId("api-token-scope-instances-write").click();
    await page.getByTestId("api-token-create").click();
    const patToken =
      (await page.getByTestId("api-token-reveal-value").textContent()) ?? "";
    await page.getByTestId("api-token-reveal-done").click();

    // The dashboard that must hear the create: mounted here, LEFT OPEN
    // through every API call below.
    await page.goto("/");
    await waitForLiveViewJoin(page);
    await expect(page.getByText("No instances yet")).toBeVisible();

    const headers = {
      authorization: `Bearer ${patToken.trim()}`,
      "content-type": "application/vnd.api+json",
    };

    // The MCP sequence's exact calls: resolve the app by slug, take the
    // newest version (the route's own newest-first order), POST the
    // create with no organization_id (a fresh user's sole org is the
    // default), then PATCH the deploy with the empty attributes body.
    const appsResponse = await request.get("/api/v1/apps/memos", { headers });
    expect(appsResponse.status()).toBe(200);
    const app = (await appsResponse.json()).data;

    const versionsResponse = await request.get(
      `/api/v1/apps/${app.id}/versions`,
      { headers },
    );
    expect(versionsResponse.status()).toBe(200);
    const version = (await versionsResponse.json()).data[0];

    const createResponse = await request.post("/api/v1/instances", {
      headers,
      data: {
        data: {
          type: "instance",
          attributes: {
            name: `e2e-dash-${runId}-r${test.info().retry}`,
            app_version_id: version.id,
          },
        },
      },
    });
    expect(createResponse.status()).toBe(201);
    const instance = (await createResponse.json()).data;

    // Arm the failure-safe cleanup now that the row exists.
    liveInstance = { id: instance.id, token: patToken.trim() };

    // THE assertion — no reload, no navigation, nothing but waiting:
    // the org topic's create notification re-streams the row into the
    // open dashboard.
    const row = page.getByTestId("instance-row");
    await expect(row).toHaveCount(1, { timeout: 30_000 });
    await expect(row).toContainText(instance.attributes.name);

    // The sequence's second call; the row's live presence above is the
    // proof, the write's 2xx is all this step asserts.
    const deployResponse = await request.patch(
      `/api/v1/instances/${instance.id}/deploy`,
      {
        headers,
        data: {
          data: { type: "instance", id: instance.id, attributes: {} },
        },
      },
    );
    expect(deployResponse.status()).toBe(200);
  },
);
