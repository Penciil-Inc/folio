# Running Folio locally

Upstream's own guide is [`docs/docs/developers/set-up-with-docker.md`](../docs/docs/developers/set-up-with-docker.md)
and it is correct — follow it. This file only records the things that cost time
the first time, and the Penciil-specific bootstrap.

## Setup

```bash
git clone https://github.com/Penciil-Inc/folio.git
cd folio
git remote add upstream https://github.com/MarkUsProject/Markus.git
```

**1. Match the container UID to yours.** The images default to `UID=1001`
([`.dockerfiles/Dockerfile:11`](../.dockerfiles/Dockerfile#L11)). If `id -u`
prints anything else, create `compose.override.yaml` (gitignored) setting
`build.args.UID` for every service that builds — `app`, `deps-updater`,
`rails`, `ssh`, `resque`, `resque-scheduler`, `webpack`. Skipping this gives
root-owned files in your working tree.

**2. Build, then install dependencies, then start.** The order matters:

```bash
docker compose build rails
docker compose run --rm -T deps-updater     # note the -T
docker compose up -d
```

Gems, `node_modules` and the Python venv live in **named volumes**, not in the
image, so they are empty on a fresh clone. Starting before `deps-updater` makes
`rails`, `resque` and `webpack` exit `127` (`bundler: command not found: rails`,
`node_modules/.bin/webpack: not found`). Running `deps-updater` and then
`docker compose up -d` fixes it; nothing needs rebuilding.

**`-T` is required when there is no TTY** (CI, or any non-interactive shell).
The service sets `tty: true`, so without `-T` the run exits `1` and prints
nothing at all, which looks exactly like a hang or a silent success.

`deps-updater` may exit `1` on its last steps — the `requirements-scanner.txt`
install (it pulls Torch) and `playwright install chromium`. Neither is needed to
run the app or the API. Check what actually matters before chasing it:

```bash
docker compose run --rm -T --no-deps --entrypoint bash rails -c \
  'bundle check; ls node_modules/.bin/webpack; ls venv/bin/python3.13'
```

## Where it serves

The dev stack sets `RAILS_RELATIVE_URL_ROOT=/csc108`, so the app is at
**`http://localhost:3000/csc108`** and `http://localhost:3000/` is a 404. The
API is under `http://localhost:3000/csc108/api`. Postgres is on `35432`, the
repository SSH host on `2222`.

The dev database arrives seeded with a `csc108` course, ~220 users and
assignments `A0`–`A5`, `Quiz1`, `Quiz2` — enough to exercise the API without
creating anything.

## Logging in

Open **`http://localhost:3000/csc108`** and use the username/password form.

**Any password works.** `config/settings/development.yml` points `validate_file`
at [`config/dummy_validate.sh`](../config/dummy_validate.sh), which ignores
what it is given and always `exit 0`. Only the username has to be real, so a
wrong username looks like a wrong password: MarkUs re-renders the login page
with "login failed".

Seeded accounts in `csc108`:

| Role | Usernames |
| --- | --- |
| Instructor | `instructor`, `reid` |
| TA | `c6conley`, `c6gehwol`, `c9varoqu`, `c9rada` |
| Student | `c8mahler`, `c9magnar`, `c6scriab`, `g8butter`, … (217) |
| MarkUs admin (`/csc108/admin`) | `.admin` |

**Do not click the "Log in with …" button.** Dev sets
`remote_auth_login_url: https://www.example.com`, so it redirects off to a
placeholder. That button is the hook Penciil login will eventually hang on
(see [`api-coverage.md`](api-coverage.md)), but in dev it goes nowhere.

If you are scripting a login, the form posts to the **app root**, not to
`/main/login` — there is no `POST /main/login` route, and posting there silently
lands in the catch-all `page_not_found` with a 302 that looks like a successful
redirect:

```bash
curl -c j -s 'http://localhost:3000/csc108/' \
  | grep -oP 'name="authenticity_token"[^>]*value="\K[^"]+' | head -1   # token
curl -b j -c j -X POST 'http://localhost:3000/csc108/' \
  -d authenticity_token=<token> -d user_login=instructor -d user_password=x
```

## Penciil service account

Penciil talks to Folio as a single service `AdminUser`. There is no API to mint
its key, so:

```bash
docker compose run --rm -T --no-deps --entrypoint bash rails -c \
  'bundle exec rails runner penciil/scripts/mint_service_api_key.rb'
```

It prints `api_key=…`; Penciil sends it as `Authorization: MarkUsAuth <key>`.
Re-running rotates the key and invalidates the old one. See
[`api-coverage.md`](api-coverage.md) for why it must be an admin and what the
key can do.

## Running commands in the stack

`docker compose exec` has been unreliable here — it can return a non-zero exit
with no output. `run` is dependable:

```bash
docker compose run --rm -T --no-deps --entrypoint bash rails -c '<command>'
```

`--no-deps` keeps it from starting a second copy of the dependency services.

## Keeping up with upstream

```bash
git fetch upstream
git log --oneline HEAD..upstream/master      # what is new
git rev-list --left-right --count upstream/master...HEAD
```

As of this writing the fork is identical to upstream — zero commits either way —
so the first Penciil commits are also the first thing a sync can conflict with.
Keep to the rule in the plan: **add files, don't edit MarkUs's**. Everything
Penciil owns lives in this `penciil/` directory, in a theme stylesheet, and in
deployment config.

The fork inherits one workflow, `.github/workflows/test_ci.yml`, which runs on
pushes to `master` and on pull requests. That is what the planned weekly sync
action needs: a clean merge pushed to `master` gets tested, and a conflict
raised as a PR gets tested too.
