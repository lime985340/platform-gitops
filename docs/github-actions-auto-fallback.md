# GitHub Actions runner fallback

The private repositories in `lime985340` call the reusable runner selector in
`.github/workflows/ci-runner-routing.yml`. The selector reads the organization’s
current-month GitHub-hosted Linux Actions usage and returns either
`ubuntu-latest` or the `oci-ci` runner scale set.

The selector reads the organization's Actions Linux usage summary and
compares its gross minute count with 1,850. The 150-minute buffer protects
against delayed billing updates and several builds that start at the same time.
If GitHub cannot return a readable usage total, the workflow chooses OCI to
avoid silently sending more work to a paid runner. The billing summary API is
currently in public preview and requires the organization to have enhanced
billing enabled. Fork pull-request build jobs stay on GitHub-hosted runners.

Jobs are routed before they start; a running job is never moved midway. This
quota routing cannot recover if the OCI cluster or its network is unavailable.

Actions Runner Controller runs in `arc-systems`. The organization runner set
uses the `oci-ci` runner group, `minRunners: 0`, and `maxRunners: 1`, so it starts only for queued jobs and
processes one job across the organization at a time. Runner pods are discarded
after each job. The runner uses Docker-in-Docker for image builds; its Docker
daemon needs a privileged container. The runner has no Kubernetes API token,
and its CPU and memory are limited in the pod template.

## GitHub App credentials

Create an organization-owned GitHub App and install it on `lime985340` with
only these organization permissions:

- **Administration: read** — read the monthly Actions usage summary.
- **Self-hosted runners: write** — let Actions Runner Controller create short-
  lived runner registration tokens.

Keep the App ID, installation ID, and private key together in a JSON payload in
the Google Secret Manager secret `github-actions-oci-runner-app`:

```json
{
  "app_id": "5976449",
  "installation_id": "187081758",
  "private_key": "-----BEGIN RSA PRIVATE KEY-----\n...\n-----END RSA PRIVATE KEY-----\n"
}
```

The routing and sealing workflows read this payload through GitHub OIDC
using the dedicated `github-actions-runner-router` service account. That
account can read this secret only; it cannot read the workload bundles. The
GitHub App private key is not copied into GitHub repository or organization
secrets. The sealing workflow converts it to a namespaced SealedSecret for
Actions Runner Controller.

Use two Workload Identity Federation providers in the existing
`github-actions` pool. The router provider is named `github-oci-runner` and
allows only the shared workflow in this repository:

```text
assertion.repository_owner == 'lime985340' &&
assertion.job_workflow_ref == 'lime985340/platform-gitops/.github/workflows/ci-runner-routing.yml@refs/heads/main'
```

The sealing provider is named `github-oci-runner-seal` and allows only a manual
run of the sealing workflow from this repository:

```text
assertion.repository_owner == 'lime985340' &&
assertion.workflow_ref == 'lime985340/platform-gitops/.github/workflows/seal-oci-runner-app.yml@refs/heads/main' &&
assertion.event_name == 'workflow_dispatch'
```

Both providers map `attribute.repository_owner` and use the same dedicated
service account. The existing `github` provider remains restricted to the
separate `reseal-secrets.yml` workflow.

Create the dedicated service account and provider, then grant this provider's
organization identity permission to use that account:

```sh
gcloud iam service-accounts create github-actions-runner-router \
  --project=lime985340

gcloud iam workload-identity-pools providers create-oidc github-oci-runner \
  --project=lime985340 \
  --location=global \
  --workload-identity-pool=github-actions \
  --issuer-uri=https://token.actions.githubusercontent.com \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner=assertion.repository_owner,attribute.job_workflow_ref=assertion.job_workflow_ref" \
  --attribute-condition="assertion.repository_owner == 'lime985340' && assertion.job_workflow_ref == 'lime985340/platform-gitops/.github/workflows/ci-runner-routing.yml@refs/heads/main'"

gcloud iam service-accounts add-iam-policy-binding \
  github-actions-runner-router@lime985340.iam.gserviceaccount.com \
  --project=lime985340 \
  --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/projects/1063564279744/locations/global/workloadIdentityPools/github-actions/attribute.repository_owner/lime985340"
```

Create `github-actions-oci-runner-app` in Secret Manager and add the JSON
payload shown above as its first version. Grant
`roles/secretmanager.secretAccessor` on that secret only to
`github-actions-runner-router@lime985340.iam.gserviceaccount.com`. Do not grant
it project-wide Secret Manager access. Grant secret-level access to the router service account only:

```sh
gcloud secrets add-iam-policy-binding github-actions-oci-runner-app \
  --project=lime985340 \
  --role=roles/secretmanager.secretAccessor \
  --member=serviceAccount:github-actions-runner-router@lime985340.iam.gserviceaccount.com
```

The `oci-ci` runner group is limited to these private repositories:
`q-interior-client`, `q-interior-api`, `neople-game-analytics-web`,
`neople-game-analytics-api`, `ontology-asal-agent-api`,
`ontology-asal-agent-web`, `chegamcody-api`, `chegamcody-client`, and
`chegamcody`. Require approval for workflow runs from outside collaborators
before allowing their pull requests to use self-hosted runners.

Secret Manager provides six active secret versions for free per billing
account. Both `ENABLED` and `DISABLED` versions count; destroyed versions
are free. Each automatically replicated version above the free allowance costs
$0.000082192 per hour (about $0.06 for a full month).

On 2026-11-29, the `lime985340` billing account had one linked project and 15
active, single-location versions. That is nine above the free allowance, or
about $0.54 per full month if the count stays unchanged. The runner App secret
accounts for one version (about $0.06 per full month). The current month's
charge is prorated by active hours, and billing reports can be delayed.

Secret Manager access operations are shared across projects on the same
billing account. This setup adds one access operation per routed workflow run.

The chart version is pinned to `0.15.1`. Update it only after checking the
official ARC release notes and values for that version.
