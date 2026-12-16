# Security policy

This action reads your dependency manifests on your own runner, beside your credentials, and sends
Visiblaze either the package list or the findings a scanner produced. It never uploads source code
or lockfiles.

## Reporting a vulnerability

Please report privately, not in a public issue.

Use **[GitHub private vulnerability reporting](https://github.com/Visiblaze/visiblaze-sca-scan/security/advisories/new)**
on this repository. If that is unavailable to you, email **security@visiblaze.com**.

Include the commit SHA of the action you ran, the versions in the job log, and a **minimal synthetic**
repository that reproduces the issue. Do not send real source, real findings or real credentials.

| | |
|---|---|
| Acknowledgement | within 3 business days |
| Initial assessment | within 10 business days |
| Fix or mitigation plan | communicated with the assessment |

## Scope

In scope: anything in this repository and anything it downloads and executes, in particular

- source code or lockfile contents leaving the runner;
- the OIDC token, or any other credential in the job, being logged, written outside the action's
  private temporary directory, or sent anywhere but the Visiblaze endpoint it was minted for;
- a token minted for one Visiblaze audience being accepted for another;
- command injection through inputs or repository-controlled data (file names, branch names);
- any way to run an unpinned, unverified or substituted binary (digest or signature bypass);
- reading outside the checkout;
- a failed or partial scan reported as successful or complete;
- data attributed to the wrong tenant or repository.

Out of scope here (report them through the same channels anyway): the Visiblaze platform and its
APIs, vulnerabilities inside Trivy itself, GitHub Actions itself, and attacks that need an attacker
who already controls the runner.

## Supported versions

Pin to a commit SHA. Only the latest commit on `main` receives fixes.
