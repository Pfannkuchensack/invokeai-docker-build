# invokeai-docker-build

Standalone repo that builds Docker images of [Pfannkuchensack/InvokeAI](https://github.com/Pfannkuchensack/InvokeAI)
and pushes them to GHCR. Kept separate so the workflow file never lands in
feature branches / upstream PRs.

## Images

- `ghcr.io/pfannkuchensack/invokeai:main-cuda` (also `:latest-cuda`)
- `ghcr.io/pfannkuchensack/invokeai:main-cpu`
- `ghcr.io/pfannkuchensack/invokeai:main-rocm`
- `ghcr.io/pfannkuchensack/invokeai:dev-main-cuda`, `:dev-main-rocm` (see below)

## Trigger

- Manually:

```bash
gh workflow run docker.yml \
  -f ref=main \
  -f variants=cuda,cpu,rocm
```

## Usage on remote

```bash
docker pull ghcr.io/pfannkuchensack/invokeai:main-cuda
# then follow docker/README.md in the InvokeAI repo for run.sh / compose
```

## dev-main

`dev-main` is a private integration branch of the fork: upstream `main` plus every open non-draft PR of mine,
rebuilt from scratch on each run. `dev-main/dev-main.sh` builds it locally, because new conflicts need a person;
`dev-main/exclude.txt` lists the PRs that stay out. Recorded resolutions live in `git rerere`, generated API
contracts are regenerated after the merges, and PRs that add a DB migration are skipped.

```bash
dev-main/dev-main.sh status
dev-main/dev-main.sh update   # build, force-push, start the Docker build, deploy locally
```

Images: `ghcr.io/pfannkuchensack/invokeai:dev-main-cuda` and `:dev-main-rocm`.

The script expects two worktrees of the InvokeAI clone: `InvokeAI-devmain-build` on `dev-main-next` and
`InvokeAI-devmain` on `dev-main` with the venvs `.venv` (`--extra cuda`) and `.venv-rocm` (`--extra rocm`).
