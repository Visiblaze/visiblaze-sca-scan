# Visiblaze SCA

Find vulnerable dependencies on your own runner.

```yaml
name: Dependency scan
on: [push, pull_request]

permissions:
  contents: read
  id-token: write        # required — this is how the action authenticates

jobs:
  sca:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
      - uses: Visiblaze/visiblaze-sca-scan@<full 40-character commit sha> # <version>
        with:
          tenant: your-tenant-id
          api-url: https://<the endpoint we give you>
```

Pin the action by **commit SHA**, with the version as a comment. A tag is a movable pointer; a SHA
means the code that runs beside your source and credentials cannot change without you changing it.
The old moving `@v1` tag is no longer updated.

---

## What leaves your network

Your source code is never uploaded. What leaves depends on `mode`:

| mode | what is uploaded | who decides what is vulnerable |
|---|---|---|
| `inventory` (default) | the packages your manifests declare — name, version, ecosystem, manifest | **Visiblaze** |
| `scanner` | the findings Trivy produced on your runner | **your runner** |
| `both` | each of the above, uploaded independently | both, so you can compare them |

Neither mode uploads a lockfile. Run `dry-run: true` first: it prints the exact payload and uploads
nothing.

---

## Inputs

| input | default | notes |
|---|---|---|
| `tenant` | — | required |
| `api-url` | release default, if any | the endpoint your Visiblaze console shows: the origin (`https://host`) or a full Visiblaze ingest URL; the action appends its routes. Required while the release has no default (`DEFAULT_API_ORIGIN` in `pins.env`) |
| `mode` | `inventory` | `inventory`, `scanner` or `both`; anything else is refused |
| `repo-key` | this repository | `github#<numeric id>` |
| `path` | `.` | must stay inside the checkout |
| `fail-on` | *(empty)* | `critical`, `high`, `medium` or `low`; anything else is refused |
| `fail-on-error` | `false` | fail the job if the scan or upload itself fails |
| `dry-run` | `false` | `true`/`false` (also `yes`/`no`, `1`/`0`, `on`/`off`); anything else is refused |

`fail-on` applies in `scanner` and `both`. In `inventory` mode the verdict is reached after this job
ends, so the action reports `policy=not-applied` rather than passing a check that never ran.

When `fail-on` is set (in `scanner` or `both`), a run that cannot evaluate it — Trivy or its
database could not be downloaded, the scan failed, the gate itself failed — **fails the step**
with `policy=not-evaluated`, whatever `fail-on-error` says. A gate never turns itself off quietly.

## Outputs

`status` and `delivery-status` (`sent`, `partial`, `failed`, `dry-run`, written on every path),
`policy` (`pass`, `fail`, `not-applied`, `not-evaluated`), `packages`, `findings`, `database-age-days`,
`scanner-version`.

## Exit codes

| exit | meaning |
|---|---|
| 0 | done, or an availability problem on our side with `fail-on-error: false` |
| 1 | the tool failed: an integrity failure (always), bad input (always), `fail-on` could not be evaluated (always), or an availability problem with `fail-on-error: true` |
| 2 | your findings met `fail-on` |

Integrity failures — a download whose digest or signature does not verify, a pin that is missing, an
`api-url` that is not https or not a Visiblaze endpoint, a `path` outside the checkout — fail the job
whatever `fail-on-error` says.

## Pull requests from forks

GitHub issues no OIDC token to a pull request from a fork. The action then scans on the runner,
enforces `fail-on`, uploads nothing, and says so. The inventory of a pull request is recorded against
the pull request's head commit.

---

## Authentication

GitHub's own OIDC. A token is minted per upload for an audience bound to that upload's route, and is
passed to curl through a header file in a private temporary directory — never on a command line.
Nothing is stored in your repository secrets.

## Verification

Every executable is pinned in [`pins.env`](./pins.env) by exact version and SHA-256, checked before
it runs, and its Sigstore signature is verified with a digest-pinned cosign against a pinned signer
identity: the Visiblaze release workflow for the Visiblaze scanner, and Trivy's own release workflow
for Trivy. Keyless verification needs the runner to reach Sigstore's public services unintercepted.

The one thing not pinned is Trivy's vulnerability database, which must be fresh. Its age is reported,
and a stale or unknown age marks the upload incomplete so it cannot close existing findings.

---

## Licence

Apache-2.0. See [`NOTICE`](./NOTICE) for third-party attributions.
