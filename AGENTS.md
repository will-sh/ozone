## Cursor Cloud specific instructions

- Apache Ozone is built with Maven and run locally through the Docker Compose
  cluster documented in `README.md`, `CONTRIBUTING.md`, and
  `hadoop-ozone/dist/src/main/compose/ozone/README.md`. The source compose
  files contain Maven-filtered placeholders, so build the dist package before
  using compose output from `hadoop-ozone/dist/target/ozone-*/compose/ozone`.
- If Docker is installed but the daemon is unavailable in Cursor Cloud, start
  `dockerd` as root with the repository's Docker-in-Docker settings before
  running compose. The daemon may expose `/var/run/docker.sock` with root-only
  permissions; adjust socket access for the agent user if `docker info` reports
  permission denied.
- For Recon frontend development against the live compose cluster, run the Vite
  server with the `start` script so it proxies to the compose Recon backend on
  port 9888. The `dev` script starts its own mock API on port 9888, which
  conflicts with the live Recon service unless that compose service is stopped.
