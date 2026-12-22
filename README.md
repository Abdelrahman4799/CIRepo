# CIRepo

Trial repo for the CI/CD project (Linear P-ENS-36), milestones M1 (Branch & Merge Rules) and M2 (PR Gate).
It mirrors the `enspct/platform` layout: Nx + pnpm, `apps/api` (.NET 10) and `apps/web` (Vite + TypeScript).

## Run locally

```sh
pnpm install --frozen-lockfile
pnpm nx run-many -t build lint test
```

Pinned toolchain: Node from `.nvmrc`, pnpm from `packageManager`, .NET SDK from `apps/api/global.json`.
