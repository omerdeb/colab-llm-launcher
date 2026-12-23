# Contributing to `colab-llm-launcher`

Thanks for contributing to `colab-llm-launcher`.

## Offline Checks (No Colab Account or GPU Required)

CI runs on every push to `main` and every pull request via `.github/workflows/ci.yml`. Before opening a PR, run the exact same checks locally:

1. **Shell syntax validation:**

   ```bash
   bash -n ./*.sh tests/*.sh
   ```

2. **ShellCheck static analysis:**

   ```bash
   shellcheck ./*.sh tests/*.sh
   ```

3. **Offline smoke tests:**

   ```bash
   bash tests/smoke_test.sh
   ```

   `tests/smoke_test.sh` validates shell syntax across all scripts, unit-tests `is_hard_stop_error` from `launch.sh`, and verifies key safety/regression invariants in `remote_provision.sh` and `tunnel.sh`.

4. **Full offline test suite (matches CI):**

   ```bash
   for t in tests/test_*.sh; do bash "$t"; done
   ```

   Runs all `tests/test_*.sh` scripts: `test_launch.sh`, `test_tunnel.sh`, `test_stop.sh`, `test_api_script.sh`, and `test_smoke.sh` (if present).

## Live API Smoke Test (Optional)

If you are testing end-to-end changes against an active tunneled Colab session, run `./test_api.sh` (supports `--host`, `--port`, and `--timeout`):

```bash
./test_api.sh --port 18100 --timeout 240
```

Never commit `/tmp/glm53-colab-*` runtime files, session logs, SSH keys, or personal session names.

## Shell & Safety Conventions

- Target `#!/usr/bin/env bash` with `set -euo pipefail`.
- Keep loopback-only (`127.0.0.1`) bindings in `remote_provision.sh` and `tunnel.sh`.
- Preserve `COLAB_CLI_ASSIGN_RETRIES=0` and hard-stop protections in `launch.sh` (`is_hard_stop_error`) so auth/rate-limit/quota errors abort without retrying.
- Keep PID tracking and `pkill` cleanups scoped by session and port (`SERVER_PID_PATH`, `BASHPID`, `-s ${SESSION}`).
- Update usage text and `README.md` / `README.tr.md` if you add or change CLI flags or supported model presets.

## Pull Request Conventions

- Branch off `main` with a descriptive prefix (`fix/...`, `feat/...`, `docs/...`, `ci/...`).
- Keep PRs focused and atomic.
- Include a concise summary of what changed, which offline checks (`bash -n`, `shellcheck`, `bash tests/smoke_test.sh`, `for t in tests/test_*.sh; do bash "$t"; done`) ran, and any related issue reference (e.g. `Fixes #123`).
