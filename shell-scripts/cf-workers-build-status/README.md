# Workers Build status for a commit

After a push to `main`, Cloudflare Workers Builds starts its own build for that commit. This directory waits for that build and exits 0 when `build_outcome` is `success`.

It uses the Cloudflare CLI [`cf` 1.0.0](https://developers.cloudflare.com/cf/). The commands below were checked against that release (`cf builds list --help`, `cf schema builds list`, and `--dry-run`). Nothing here deploys a Worker or calls the API unless you set a token.

## Answer

Yes. `cf` can list builds for one Worker and read one build.

```sh
cf builds list --worker <SCRIPT_TAG> --page 1 --per-page 100
cf builds get <BUILD_UUID>
```

`--worker` is the Worker **script tag** (the API calls it `external_script_id`), not the Worker name. `cf builds list --help` describes it as "Script tag of the Worker." `--external-script-id` is not a flag in cf 1.0.0.

There is no commit or branch option. `cf builds list --commit-hash …` and `--branch …` exit 1 with `Unknown argument`. The API query parameters are `page` and `per_page` only:

`GET /accounts/{account_id}/builds/workers/{external_script_id}/builds`

Filter the JSON yourself:

| What you want | Field |
| --- | --- |
| Commit | `.build_trigger_metadata.commit_hash` |
| Branch | `.build_trigger_metadata.branch` |
| In progress or finished | `.status`: `queued`, `initializing`, `running`, `stopped` |
| Result | `.build_outcome`: `success`, `fail`, `skipped`, `cancelled`, `terminated` (null while the build is still running) |
| Id for `cf builds get` | `.build_uuid` |

The list endpoint does not document sort order and does not return builds older than 90 days. This script scans pages and keeps the matching build with the latest `created_on`.

One build:

`GET /accounts/{account_id}/builds/builds/{build_uuid}`

```sh
cf builds get <BUILD_UUID>
```

`cf` 1.0.0 has no `cf builds latest` command. The REST call for the newest build of a script, which is still not filtered by commit, is:

`GET /accounts/{account_id}/builds/builds/latest?external_script_ids=<SCRIPT_TAG>`

Resolve a Worker name to a script tag with:

```sh
cf workers scripts search --name <WORKER_NAME>
```

`GET /accounts/{account_id}/workers/scripts-search?name=<WORKER_NAME>`

That search is partial. Use the object whose `script_name` or `service_name` is exactly the Worker name. Its `id` is the script tag.

## Output

`cf` prints pretty-printed JSON on stdout. It unwraps the API envelope: `cf builds list` prints a JSON array, and `cf builds get` prints one build object. There is no `--json` flag. Pagination is a `result_info: {…}` line on stderr. `--quiet` hides the JSON result in cf 1.0.0, so leave it off when a script reads stdout.

Colors are added only when stdout is a terminal. A pipe, including the command substitution in `wait-for-build.sh`, receives plain JSON.

`--dry-run` prints the request and does not call the API. Without `CLOUDFLARE_ACCOUNT_ID` the URL contains the placeholder `<account-id>`.

## Auth

In CI, `cf auth login` is not usable. Set:

| Variable | Role |
| --- | --- |
| `CLOUDFLARE_API_TOKEN` | Bearer token. Overrides a saved login. |
| `CLOUDFLARE_ACCOUNT_ID` | Account id. Required in CI when the token can see more than one account, because `cf` will not prompt. |

Token permission, at least one, for list and get:

- `Workers CI Read` (use this when you already know the script tag)
- `Workers Metadata Read-Only`
- `Workers CI Write`

`cf workers scripts search` accepts `Workers Scripts Read` or `Workers Metadata Read-Only`. `Workers Metadata Read-Only` is also accepted by builds list and get, so that single permission covers a name lookup and the build status. When the script tag is already known, `Workers CI Read` is enough for list and get.

This example does not create tokens, connect a repository, or deploy.

## Run locally

The fixture tests need `bash` and `jq` only:

```sh
cd shell-scripts/cf-workers-build-status
./test.sh
```

To ask Cloudflare, install the pinned CLI (Node `^22.23.0`, `^24.22.0`, or `^26.12.0`) and export the variables above:

```sh
corepack enable
corepack prepare pnpm@10.34.9 --activate
pnpm install --frozen-lockfile
export PATH="$PWD/node_modules/.bin:$PATH"
export CLOUDFLARE_API_TOKEN=…
export CLOUDFLARE_ACCOUNT_ID=…
./wait-for-build.sh --script-tag <SCRIPT_TAG> --commit "$(git rev-parse HEAD)" --branch main
```

`--worker-name <NAME>` can be used instead of `--script-tag`. `--any-branch` turns off the branch filter. The defaults are a 15 minute timeout and a 15 second interval.

Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | `status` is `stopped` and `build_outcome` is `success` |
| 1 | The build finished with another outcome, or the arguments or `cf` failed |
| 2 | No finished build for that commit before the timeout |

A commit matches when the hashes are equal, or when both are at least 12 hex digits and one is a prefix of the other (full SHA-1 is 40, full SHA-256 is 64). When several builds match, the newest `created_on` wins, including a later retry of the same commit.

## GitHub Actions

[`.github/workflows/cf-workers-build-status.yml`](../../.github/workflows/cf-workers-build-status.yml) is the copy of [`workflow.yml`](workflow.yml) that GitHub runs.

- On every pull request, and on every push to `main`, `script-tests` runs `./test.sh`. That job does not use Cloudflare credentials.
- `actions/checkout@v7.0.1` is pinned because a repository on this account may use SHA-256 git objects. `actions/setup-node@v7.2.0` pins Node `22.24.0`. pnpm `10.34.9` is installed with corepack. `cf` stays at `1.0.0` in `package.json`.
- The job that calls Cloudflare runs on `workflow_dispatch`, and on a push to `main` only when the repository variable `WAIT_FOR_WORKERS_BUILD` is `true`. This repository is a collection of examples and has no Worker, so the live job stays off until you opt in. In a Worker repository, delete that `vars` condition if a missing secret should fail the push.

Repository secrets:

| Secret | Value |
| --- | --- |
| `CLOUDFLARE_API_TOKEN` | Token from the previous section |
| `CLOUDFLARE_ACCOUNT_ID` | Account id |
| `WORKER_SCRIPT_TAG` | Script tag. Optional when `WORKER_NAME` is set. |

Repository variables:

| Variable | Value |
| --- | --- |
| `WAIT_FOR_WORKERS_BUILD` | `true` to poll on each push to `main` |
| `WORKER_NAME` | Worker name, used only when `WORKER_SCRIPT_TAG` is empty |

The live step runs:

```sh
./wait-for-build.sh --commit "${{ github.sha }}" --branch main
```

`github.sha` is the commit Workers Builds records for that push. The workflow permission is `contents: read`.

## What still needs a token

These were run here without an account: `cf --version` (`1.0.0`), `cf builds --help`, `cf builds list --help`, `cf builds get --help`, `cf builds versions get --help`, `cf workers scripts search --help`, `cf schema builds list`, `cf schema builds get`, unknown flags, and `--dry-run` for list, get, and scripts search.

These were not run, because they send `Authorization` to `api.cloudflare.com`:

```sh
cf builds list --worker <SCRIPT_TAG>
cf builds get <BUILD_UUID>
cf workers scripts search --name <WORKER_NAME>
./wait-for-build.sh    # against a real account
```

To run that check, provide:

1. API token with `Workers CI Read`, or `Workers Metadata Read-Only` if the script should look up the Worker by name.
2. Account id in `CLOUDFLARE_ACCOUNT_ID`.
3. The Worker script tag, or the Worker name. The Worker must already be connected to Workers Builds. This directory does not connect a repository or deploy.
