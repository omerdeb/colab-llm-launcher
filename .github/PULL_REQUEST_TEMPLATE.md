## Summary

<!-- Briefly describe what this PR changes and why. -->

Fixes #

## Verification

```bash
bash -n ./*.sh tests/*.sh
bash tests/smoke_test.sh
```

<!-- Optional: shellcheck or sanitized live Colab test notes (never commit runtime files or keys). -->

## Checklist

- [ ] I have starred this repository (required by [`.github/workflows/star-check.yml`](.github/workflows/star-check.yml))
- [ ] Changes target `main` and stay focused on a single issue or improvement
- [ ] `bash -n ./*.sh tests/*.sh` and `bash tests/smoke_test.sh` pass
- [ ] Loopback-only (`127.0.0.1`) bindings, `COLAB_CLI_ASSIGN_RETRIES=0`, and hard-stop guards remain intact
