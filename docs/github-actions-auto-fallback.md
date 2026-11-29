# GitHub Actions runner fallback

The private repositories in `lime985340` call the reusable runner selector in
`.github/workflows/ci-runner-routing.yml`. The selector reads the organization’s
current-month GitHub-hosted Linux Actions usage and returns either
`ubuntu-latest` or the `oci-ci` runner scale set.

The selector changes jobs to OCI at 1,850 hosted minutes. The 150-minute buffer
protects against delayed billing updates and several builds that start at the
same time. If GitHub cannot return a readable usage total, the workflow chooses
OCI to avoid silently sending more work to a paid runner. Pull requests from
forks always stay on GitHub-hosted runners so untrusted fork code does not run
on the OCI runner.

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

The routing workflow reads this payload once per run through GitHub OIDC. It
uses a dedicated service account, `github-actions-runner-router`, with access
to this secret only. The GitHub App private key is not copied into GitHub
repository or organization secrets. The GitOps sealing workflow converts it to
a namespaced SealedSecret for Actions Runner Controller.

Create a separate Workload Identity Federation provider for this router. Its
attribute condition must allow only calls to the shared routing workflow from
the `lime985340` organization. The provider uses the existing
`github-actions` workload identity pool and is named `github-oci-runner`:

```text
assertion.repository_owner == 'lime985340' &&
assertion.job_workflow_ref == 'lime985340/platform-gitops/.github/workflows/ci-runner-routing.yml@refs/heads/main'
```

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
it project-wide Secret Manager access. The GitOps sealing workflow uses the
existing `gitops-secret-reader` account, so grant that account secret-level
access to this one secret as well. It remains separate from the router account,
which cannot read the workload bundles.

```sh
gcloud secrets add-iam-policy-binding github-actions-oci-runner-app \
  --project=lime985340 \
  --role=roles/secretmanager.secretAccessor \
  --member=serviceAccount:github-actions-runner-router@lime985340.iam.gserviceaccount.com

gcloud secrets add-iam-policy-binding github-actions-oci-runner-app \
  --project=lime985340 \
  --role=roles/secretmanager.secretAccessor \
  --member=serviceAccount:gitops-secret-reader@lime985340.iam.gserviceaccount.com
```

The `oci-ci` runner group is limited to these private repositories:
`q-interior-client`, `q-interior-api`, `neople-game-analytics-web`,
`neople-game-analytics-api`, `ontology-asal-agent-api`,
`ontology-asal-agent-web`, `chegamcody-api`, `chegamcody-client`, and
`chegamcody`. Require approval for workflow runs from outside collaborators
before allowing their pull requests to use self-hosted runners.

Secret Manager access operations are shared across projects on the same
billing account. This setup adds one access operation per routed workflow run.
The current six workload bundles remain unchanged; this adds one active secret
version, which may be billable if the billing account already uses its six
free active versions.

The chart version is pinned to `0.15.1`. Update it only after checking the
official ARC release notes and values for that version.
