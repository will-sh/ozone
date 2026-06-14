# AGENTS.md

## Cursor Cloud specific instructions

Apache Ozone is a large Maven multi-module Java project (JDK 21, Maven 3.8) with
a React/Vite web UI for the **Recon** service. The startup update script already
pre-fetches Maven dependencies (`dependency:go-offline`) and installs the Recon
frontend dependencies (`pnpm install --frozen-lockfile`). The notes below cover
only non-obvious caveats; standard commands live in `README.md`,
`CONTRIBUTING.md` and `hadoop-ozone/dev-support/checks/`.

### Services / products

A full Ozone cluster is made of these processes (all run from a single built
distribution): **SCM** (Storage Container Manager), **OM** (Ozone Manager),
**Datanode(s)**, **S3 Gateway** (S3-compatible API), **Recon** (cluster
monitoring + React web UI) and **httpfs**. They are normally run together via
Docker Compose against the built distribution.

### Building

- Full distribution: `mvn clean install -DskipTests -DskipDocs -Pdist -Dmaven.javadoc.skip=true --no-transfer-progress`
  (~6 min). The exploded dist lands in `hadoop-ozone/dist/target/ozone-<version>/`.
- The Maven build downloads its **own** Node (v20.18.2, from `<nodejs.version>`
  in the root `pom.xml`) into the Recon module's `target/` and runs
  `pnpm install` + `pnpm run build` for the web UI — you do **not** need a
  matching system Node just to build.
- Useful flags: `-DskipRecon` (skip web UI, ~2 min faster), `-DskipShade`
  (skip shaded FS jar).

### Running the application (pseudo-cluster)

Docker is installed but the daemon is **not** started automatically. Start it
once per VM session:

```bash
sudo dockerd > /tmp/dockerd.log 2>&1 &   # wait until `docker info` works
sudo chmod 666 /var/run/docker.sock      # let the ubuntu user use docker without sudo
```

Then start the cluster from the built distribution:

```bash
cd hadoop-ozone/dist/target/ozone-*/compose/ozone
OZONE_DATANODES=1 ./run.sh -d            # use OZONE_DATANODES=3 for replication
```

- `run.sh` sources `compose_v2_compatibility.sh`, which shims `docker-compose`
  onto `docker compose` v2 (standalone `docker-compose` v1 is not installed).
- **Gotcha:** the first `./run.sh` right after starting a fresh `dockerd` can
  fail with `failed to create task ... file exists` (stale containerd state from
  the daemon's previous run). Fix: `docker compose down --remove-orphans` then
  re-run `./run.sh -d`.
- After startup the cluster is briefly in SCM safe mode; wait until
  `docker compose exec scm ozone admin safemode status` reports out of safe mode
  before writing data.
- Web UIs: OM `http://localhost:9874`, SCM `http://localhost:9876`,
  Recon `http://localhost:9888`, S3 Gateway `http://localhost:9878` (S3 root
  returns HTTP 403 without auth — that is expected, the gateway is up).
- Smoke test (native + S3):
  ```bash
  docker compose exec scm ozone sh volume create /vol1
  docker compose exec scm ozone sh bucket create /vol1/bucket1
  # S3: any access/secret works on the unsecured cluster
  docker compose exec s3g bash -c 'AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=y aws s3api --endpoint http://localhost:9878 create-bucket --bucket b1'
  ```

### Lint / test

- **Checkstyle** is the canonical Java lint:
  `hadoop-ozone/dev-support/checks/checkstyle.sh` (or
  `mvn checkstyle:check -pl <module>` for a single module). PMD/SpotBugs/RAT
  checks also live under `hadoop-ozone/dev-support/checks/`.
- Java tests: `hadoop-ozone/dev-support/checks/unit.sh` (pure unit tests) and
  `integration.sh` (mini-cluster, slow). Per-module: `mvn test -pl <module>`.
- Acceptance tests (`hadoop-ozone/dev-support/checks/acceptance.sh`) require a
  built `-Pdist` distribution and Docker.

### Frontend (Recon web UI) — `hadoop-ozone/recon/src/main/resources/webapps/recon/ozone-recon-web`

- Supported Node version is **20.x** (20.18.2). The VM's default `node` on PATH
  is v22 (`/exec-daemon/node`, which precedes nvm). For frontend dev, select
  Node 20 first: `nvm install 20.18.2 && nvm use 20.18.2` and prepend its bin to
  PATH so it wins over `/exec-daemon/node`.
- Dev server: `pnpm dev` (Vite on port 3000 + a json-server mock API on 9888);
  `pnpm run build` is what CI/Maven actually runs.
- **Known pre-existing issue:** `pnpm test` (vitest) currently fails for many
  tests with `DataCloneError` (axios/msw request not structured-cloneable across
  vitest worker threads). This is **not** run by the Maven build or CI (Maven
  only runs `install` + `run build`), so do not treat these vitest failures as a
  regression introduced by your changes. `pnpm run lint` also reports
  pre-existing warnings/errors on `master`.
