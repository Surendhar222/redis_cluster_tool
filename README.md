# Redis Cluster Lifecycle Tool

This tool manages the complete lifecycle of a six-node Redis Cluster:

provisioning from scratch, seeding and verifying data, performing a
zero-downtime rolling upgrade, and running post-upgrade health checks.
Every operation is driven through a single CLI called redis-tool, which
orchestrates Ansible playbooks over SSH against containerized nodes.

The infrastructure is intentionally designed to mirror production: six
containers each run a clean Ubuntu 22.04 base with an SSH server, no
Redis pre-installed. Ansible connects from the host, installs Redis from
source, and manages the cluster exactly as it would against real servers.
There is no docker exec, no shortcuts, no manual redis-cli during any
operation.

---

## Infrastructure

### Bringing up the container environment

Six containers simulate the managed nodes. Each runs Ubuntu 22.04 with
OpenSSH. The host machine is the Ansible control node.

```bash
# Step 1: generate the SSH keypair Ansible uses to authenticate
ssh-keygen -t ed25519 -f infra/redis_cluster_key -N ""

# Step 2: build the base image and start all six containers
cd infra/
podman-compose up -d

# Step 3: confirm all six are running before doing anything else
podman ps

# Step 4: return to the submission root for all redis-tool commands
cd ..
```

The tool supports both Podman and Docker. Podman is preferred: it is
fully open source under the Apache 2.0 license, runs daemonless, and
requires no root daemon. Docker Engine requires a privileged background
daemon and carries enterprise licensing considerations. If both are
installed, the tool picks Podman.

### Network layout

Podman runs rootless by default, which means it cannot create routable
network interfaces on the host. The containers live on a private bridge
network (10.10.0.0/24) that the host cannot reach directly. Attempting
to SSH to 10.10.0.11 from the host times out — there is no route to
that subnet from the host's network stack.

The solution is port mapping. Podman forwards localhost ports 2221-2226
into each container's SSH port. Ansible connects to localhost with
different ports per node instead of the container IPs directly. This
is not a workaround — it is the correct pattern for rootless container
environments and mirrors bastion host setups common in production.

```text
Host machine
    |
    | localhost:2221  -->  redis-node-1 (10.10.0.11) :22
    | localhost:2222  -->  redis-node-2 (10.10.0.12) :22
    | localhost:2223  -->  redis-node-3 (10.10.0.13) :22
    | localhost:2224  -->  redis-node-4 (10.10.0.14) :22
    | localhost:2225  -->  redis-node-5 (10.10.0.15) :22
    | localhost:2226  -->  redis-node-6 (10.10.0.16) :22
    |
Podman bridge: infra_redis-net (10.10.0.0/24)
    |
    +-- redis-node-1   10.10.0.11   master
    +-- redis-node-2   10.10.0.12   master
    +-- redis-node-3   10.10.0.13   master
    +-- redis-node-4   10.10.0.14   replica -> node-1
    +-- redis-node-5   10.10.0.15   replica -> node-2
    +-- redis-node-6   10.10.0.16   replica -> node-3
```

Inside the Podman network, nodes communicate over their 10.10.0.x
addresses directly. Redis cluster gossip, replication, and CLUSTER
FAILOVER all happen over these internal IPs. Only the control plane
(Ansible SSH) uses port mapping.

### Prerequisites

#### Automated Setup (Recommended)

The project includes a comprehensive dependency installer that handles
environment preparation across Linux, macOS, and WSL.

```bash
chmod +x install-dependencies.sh redis-tool
./install-dependencies.sh
```

This script detects your OS, installs the appropriate container runtime,
Python, and Ansible, and ensures all paths are correctly configured.

#### Manual Setup

If you prefer manual installation:

```text
Podman (preferred):
    Ubuntu/Debian:  sudo apt-get install podman podman-compose
    Fedora/RHEL:    sudo dnf install podman podman-compose
    Reference:      https://podman.io/docs/installation

Docker (alternative):
    Reference:      https://docs.docker.com/engine/install/

Ansible 2.14+:
    pip install ansible

Python 3.8+:
    Required to run redis-tool itself.
```

---

## Running the tool

Every command runs the prerequisite check first and prints the detected
versions before doing any work. The tool is strictly idempotent: it
verifies existing binary versions and cluster state before execution to
skip redundant downloads, builds, or configurations. Furthermore, every
operation generates a structured JSON log in the logs/ directory, providing
a detailed execution history including timestamps, parameters, and results.

### Phase 1 -- Provision

```bash
./redis-tool provision --version 7.0.15 --masters 3 --replicas-per-master 1
```

Installs the exact specified Redis version from source on all six nodes,
configures each for cluster mode, starts Redis, and forms the cluster.

### Phase 2 -- Seed data

```bash
./redis-tool data seed --keys 1000
```

Generates 1000 key-value pairs and inserts them into the cluster. Values
are deterministic sha256 hashes of the keys.

### Phase 2 -- Verify data

```bash
./redis-tool data verify
```

Reads back all keys from the cluster, recomputes the expected sha256
value, and compares against the actual data.

### Phase 3 -- Status

```bash
./redis-tool status
```

Queries the live cluster and prints a readable topology summary including
version, slot ranges, key counts, and memory usage per node.

### Phase 4 -- Rolling upgrade

```bash
./redis-tool upgrade --target-version 7.2.6 --strategy rolling
```

Performs a zero-downtime upgrade by upgrading replicas first, then
performing controlled failovers to upgrade masters.

### Phase 5 -- Rollback

```bash
./redis-tool rollback --target-version 7.0.15
```

Reverts the cluster to a previous version. This reinstall the specified
version binaries on all nodes while preserving the existing data and
cluster configuration.

### Phase 6 -- Full-checking verification

```bash
./redis-tool verify --full
```

Full-checking verification is performed independently across five
distinct health checks. See the verification section below.

---

## Rolling upgrade strategy

The requirement is zero client-visible downtime. The cluster must remain
in cluster_state:ok and continue serving reads and writes throughout
the entire upgrade.

### Pre-flight checks

* `cluster_state:ok` confirmed via `CLUSTER INFO`.
* Data verify runs to establish a baseline.
* Version mismatch confirmed (skips if already on target).

### Mechanics

1. **Replicas First:** Upgraded while masters stay online. Compile time
   is 3-5 minutes per node.

2. **Controlled Failover:** Masters are upgraded by promoting their
   already-upgraded replicas. `CLUSTER FAILOVER` ensures no data loss.

3. **Atomic Swaps:** Clients receive `MOVED` redirections during the
   brief role swap window, which libraries handle transparently.

---

## Full-checking verification

```bash
./redis-tool verify --full
```

Full-checking is run independently. Each prints its own result so a
partial failure is immediately visible:

```text
[1/5] Data integrity
      Reads all seeded keys, recomputes sha256 for each,
      compares actual vs expected.

[2/5] Version consistency
      Queries all nodes to ensure they report the same version string.

[3/5] Topology health
      Verifies all 16384 slots are assigned and every master
      has at least one replica.

[4/5] Cluster state
      Confirms `cluster_state:ok` from the cluster bus.

[5/5] Replication lag
      Checks `master_link_status` on all replicas to ensure
      real-time synchronization.
```

---

## Troubleshooting

### Connectivity Issues

If Ansible cannot connect to nodes:

* **SSH Key Permissions:** `chmod 600 infra/redis_cluster_key`
* **Manual Test:** `ssh -i infra/redis_cluster_key -p 2221 root@localhost`
* **Port Mapping:** Ensure no other services are using ports 2221-2226.

### Infrastructure Failure

If containers fail to start or behave unexpectedly:

* **Recreate Environment:** `cd infra && podman-compose down && podman-compose up -d --force-recreate`
* **Check Logs:** `podman logs redis-node-1`
* **Check Status:** `podman ps` (All 6 should be "Up")

### Redis Cluster Issues

If `redis-tool status` shows `cluster_state:fail`:

* **Manual Check:** `redis-cli -p 2221 cluster info` (via port mapping)
* **Node Logs:** Logs are stored on-node at `/var/log/redis/redis.log`.

---

## Assumptions and trade-offs

**Source compilation over packages.** The Ubuntu 22.04 apt repositories
do not carry Redis 7.0.15 or 7.2.6 as installable packages. Building
from source is slower but is the only method that guarantees the binary
is exactly what was requested.

**Serial upgrades over parallel.** Upgrading one node at a time is
slower than upgrading multiple nodes in parallel. The trade-off is
correctness: if the cluster enters a degraded state, a serial strategy
catches it immediately.

**No automatic rollback.** The decision was deliberate and conservative.
Automatically rolling back nodes introduces more risk of data format
incompatibilities between versions.

---

## Known limitations

**Compile time.** The initial provision and each upgrade node requires
3-5 minutes of compile time. A full six-node upgrade takes 15-20
minutes.

**Internet access required.** Containers must reach download.redis.io
to fetch source tarballs.

**Manual recovery if a container dies mid-upgrade.** If a container is
killed partway through an upgrade, it must be restarted manually:

```bash
podman start <container-name>
```

---

## Project structure

```text id="xs4hn9"
submission/
|-- redis-tool                      CLI entrypoint (Python 3)
|-- install-dependencies.sh         Automated dependency installer
|-- ansible/
|   |-- ansible.cfg                 inventory path, SSH key,
|   |                               roles_path, SSH pipelining
|   |-- inventory/
|   |   `-- hosts.ini               six nodes via localhost:2221-2226
|   |-- playbooks/
|   |   |-- provision.yml           Phase 1: install and form cluster
|   |   |-- data_seed.yml           Phase 2: insert 1000 sha256 keys
|   |   |-- data_verify.yml         Phase 2: verify all keys correct
|   |   |-- status.yml              Phase 3: topology and health query
|   |   |-- upgrade.yml             Phase 4: rolling upgrade
|   |   |-- rollback.yml            Phase 5: rollback to previous version
|   |   `-- verify.yml              Phase 6: full-checking verification
|   `-- roles/
|       `-- redis/
|           |-- defaults/main.yml   version, paths, cluster settings
|           |-- handlers/main.yml   restart handler
|           |-- tasks/
|           |   |-- main.yml        imports install, configure, service
|           |   |-- install.yml     download, compile, install binaries
|           |   |-- configure.yml   deploy redis.conf from template
|           |   `-- service.yml     start redis, verify responding
|           `-- templates/
|               |-- redis.conf.j2   cluster-mode configuration
|               `-- redis.service.j2
|-- infra/
|   |-- Containerfile               Ubuntu 22.04 + SSH, no Redis
|   `-- compose.yml                 six nodes, static IPs, port mapping
|-- output/
|   |-- provision_output.txt        actual terminal output
|   |-- data_seed_output.txt        actual terminal output
|   |-- status_output.txt           actual terminal output
|   |-- upgrade_output.txt          actual terminal output
|   `-- verify_output.txt           actual terminal output
|-- logs/                           JSON log per command invocation
`-- README.md
```
