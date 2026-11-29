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

## One-time GitHub App setup

Create an organization-owned GitHub App and install it on `lime985340` with
only these organization permissions:

- **Administration: read** — read the monthly Actions usage summary.
- **Self-hosted runners: write** — let Actions Runner Controller create short-
  lived runner registration tokens.

Save the App ID, installation ID, and private key as organization Actions
secrets named `OCI_RUNNER_APP_ID`, `OCI_RUNNER_APP_INSTALLATION_ID`, and
`OCI_RUNNER_APP_PRIVATE_KEY`. Share those secrets with `platform-gitops` and
the private repositories that call the reusable workflow. The sealing workflow
converts the credentials to a namespaced SealedSecret before they enter Git.

Restrict the `oci-ci` runner group to these repositories: `q-interior-client`,
`q-interior-api`, `neople-game-analytics-web`, `neople-game-analytics-api`,
`ontology-asal-agent-api`, `ontology-asal-agent-web`, `chegamcody-api`,
`chegamcody-client`, and `chegamcody`. Require approval for workflow runs from
outside collaborators before allowing their pull requests to use self-hosted
runners.

The chart version is pinned to `0.15.1`. Update it only after checking the
official ARC release notes and values for that version.
